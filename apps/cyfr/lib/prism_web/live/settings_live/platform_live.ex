# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.PlatformLive do
  @moduledoc """
  Settings' Platform page, the platform administrator's: this CYFR's
  platform settings (`settings.list`, `settings.set`, `settings.reset`),
  and the gate's decisions no athanor holds (`decision.list_global`), each
  opened whole (`decision.get_global`).

  The settings stand in the parts `settings.list` names, each by its name
  with one field in the unit a person reads.

  A form is what it was read as, until the person asks for it again. The
  page reads the settings once, when it is drawn: every value, the unit
  each field shows it in, and one store revision. That reading is held
  here, on the server's side of the page, and is what a field is measured
  against to tell a change, the unit a field's words are sent in, and the
  revision every write goes against. Nothing heard from elsewhere changes
  any of the three. The page's own successful writes move its revision
  forward and set the row they wrote; nothing else does.

  One button saves: only the fields that differ from the reading are
  sent, in the page's order, each against the revision the one before it
  answered. Every write carries the revision, a value, a reset from a
  row's own control and a reset from an emptied field alike, so another
  administrator's write since the reading makes each the owner's stale
  refusal. Each row says in its place whether it was saved or why not,
  the refusal under its field (`form_field/1`), where it stands until
  that field is changed or the form is sent again; once one is refused
  the rest are not sent, and say so.

  A change made elsewhere is told in one line at the Save bar, with the
  button that reads everything again and drops what was typed, which it
  says. A setting pinned by the server's environment is shown and not
  changed here. One switch at the page's head shows every setting's key
  and variable under its name, for the visit.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  import PrismWeb.SettingsLive.Page, only: [page: 1, read: 2, unread: 4]

  @not_sent "Not saved: a change before it was refused."
  @elsewhere "These settings were changed elsewhere."
  @moved "Not saved: these settings were changed elsewhere."

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) and socket.assigns.context.platform_admin do
      Cyfr.Bus.subscribe_global(socket.assigns.context.instance, Cyfr.Bus.settings_changed())
      send(self(), :load)
    end

    {:ok,
     socket
     |> assign(:page_title, "Platform")
     |> assign(:active_nav, "platform")
     |> assign(:loading, true)
     |> assign(:unread, %{})
     |> assign(:platform_settings, [])
     |> assign(:setting_groups, [])
     |> assign(:settings_revision, nil)
     # What the person typed in a field and has not saved, by key, and
     # what the last press answered in each row.
     |> assign(:typed, %{})
     |> assign(:answers, %{})
     # A change from elsewhere was heard, or a write was refused for one,
     # since the reading.
     |> assign(:elsewhere, false)
     |> assign(:own_names, false)
     |> assign(:host_decisions, [])
     |> assign(:host_decision, nil)}
  end

  @impl true
  def handle_event("host_decision", %{"id" => call_id}, socket) do
    case call_tool(socket, "decision.get_global", %{"call_id" => call_id}) do
      {:ok, %{decision: decision}} -> {:noreply, assign(socket, :host_decision, decision)}
      {:error, reason} -> {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("host_decision_close", _params, socket),
    do: {:noreply, assign(socket, :host_decision, nil)}

  def handle_event("own_names", _params, socket),
    do: {:noreply, update(socket, :own_names, &(not &1))}

  # A field changed: a refusal of what it held before is no longer about it.
  def handle_event("settings_changed", params, socket) do
    typed = typed(socket.assigns.platform_settings, params)
    was = socket.assigns.typed

    answers =
      Map.reject(socket.assigns.answers, fn {key, answer} ->
        answer.kind == :refused and typed[key] != was[key]
      end)

    {:noreply, assign(socket, typed: typed, answers: answers)}
  end

  def handle_event("settings_save", params, socket) do
    typed = typed(socket.assigns.platform_settings, params)

    {socket, answers, _ended} =
      for %{key: key} = setting <- socket.assigns.platform_settings,
          Map.has_key?(typed, key),
          reduce: {socket, %{}, :sending} do
        {socket, answers, :refused} ->
          {socket, Map.put(answers, key, %{kind: :refused, lines: [@not_sent]}), :refused}

        {socket, answers, :moved} ->
          {socket, Map.put(answers, key, %{kind: :refused, lines: [@moved]}), :moved}

        {socket, answers, :sending} ->
          case write(socket, setting, typed[key]) do
            {:ok, socket} ->
              {socket, Map.put(answers, key, %{kind: :said, lines: [saved(typed[key])]}),
               :sending}

            {:error, reason} ->
              ended = if moved?(reason), do: :moved, else: :refused
              line = refusal(setting, reason)
              {socket, Map.put(answers, key, %{kind: :refused, lines: [line]}), ended}
          end
      end

    # What was saved is its row's reading now; what was not keeps the
    # person's words in its field.
    kept = Map.filter(typed, fn {key, _text} -> answers[key].kind == :refused end)
    told = Enum.any?(answers, fn {_key, answer} -> answer.lines == [@moved] end)

    {:noreply,
     socket
     |> assign(typed: kept, answers: answers)
     |> update(:elsewhere, &(&1 or told))}
  end

  def handle_event("setting_reset", %{"key" => key}, socket) do
    setting = Enum.find(socket.assigns.platform_settings, &(&1.key == key))
    said = fn kind, line -> %{key => %{kind: kind, lines: [line]}} end

    case setting && write(socket, setting, "") do
      {:ok, socket} ->
        {:noreply,
         socket
         |> update(:typed, &Map.delete(&1, key))
         |> assign(:answers, said.(:said, "Back to its default."))}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:answers, said.(:refused, refusal(setting, reason)))
         |> update(:elsewhere, &(&1 or moved?(reason)))}

      nil ->
        {:noreply, assign(socket, :answers, said.(:refused, "That setting is no longer here."))}
    end
  end

  # Everything read again, at the person's word: what was typed goes.
  def handle_event("settings_read", _params, socket),
    do: {:noreply, socket |> assign(typed: %{}, answers: %{}) |> load_settings()}

  @impl true
  def handle_info(:load, socket),
    do: {:noreply, socket |> load_settings() |> load_host_decisions() |> assign(:loading, false)}

  # A change the page did not make is told, never taken in: its own
  # writes have already moved its revision to theirs when their word comes.
  def handle_info(%Cyfr.Bus.SettingsChanged{kind: :changed, revision: revision}, socket) do
    held = socket.assigns.settings_revision

    if is_integer(held) and revision > held,
      do: {:noreply, assign(socket, :elsewhere, true)},
      else: {:noreply, socket}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The owner's refusal of a write another came before, by its class.
  defp moved?(reason), do: Sanctum.Refusals.classify(reason).class in [:conflict, :stale]

  # The fields whose words differ from the reading, by key: the only ones
  # a save sends. A pinned setting has no field.
  defp typed(settings, params) do
    values = Map.get(params, "value", %{})

    for %{key: key} = setting <- settings,
        is_binary(values[key]),
        text = String.trim(values[key]),
        text != field_text(setting),
        into: %{},
        do: {key, text}
  end

  # One write, against the revision the page holds and in the unit the
  # field was read in: an emptied field is a reset, anything else a value.
  # A write that was made moves the page's revision to its own and sets
  # its row's reading to what was written, as the field now says it.
  defp write(socket, %{key: key} = setting, text) do
    revision = socket.assigns.settings_revision

    call =
      if text == "" do
        call_tool(socket, "settings.reset", %{"key" => key, "revision" => revision})
      else
        args = %{"key" => key, "value" => text, "revision" => revision}
        unit = setting.shown_unit
        call_tool(socket, "settings.set", if(unit, do: Map.put(args, "unit", unit), else: args))
      end

    with {:ok, %{value: value, revision: next}} <- call do
      row =
        if text == "",
          do: %{setting | value: value, shown_value: back(setting), source: "default"},
          else: %{setting | value: value, shown_value: text, source: "administrator"}

      rows = Enum.map(socket.assigns.platform_settings, &if(&1.key == key, do: row, else: &1))
      {:ok, assign(socket, platform_settings: rows, settings_revision: next)}
    end
  end

  # What a row reads once it is back on its default, in the unit it was
  # read in: the default as its placeholder says it, and nothing for none.
  defp back(%{default: nil}), do: nil
  defp back(%{empty: empty}), do: String.replace(empty, ",", "")

  defp saved(""), do: "Back to its default."
  defp saved(_text), do: "Saved."

  # The owner's refusal names the setting by its key: the row already
  # says which it is, so the page says the rest. A write another one came
  # before is the owner's `conflict`, read by its class.
  defp refusal(%{key: key}, reason) do
    message = error_message(reason)

    cond do
      moved?(reason) ->
        @moved

      String.starts_with?(message, key <> " ") ->
        "Not saved: it " <> String.replace_prefix(message, key <> " ", "") <> "."

      true ->
        "Not saved: " <> message
    end
  end

  defp load_settings(%{assigns: %{context: %{platform_admin: true}}} = socket) do
    case call_tool(socket, "settings.list", %{}) do
      {:ok, %{settings: settings, groups: groups} = listing} ->
        # In the page's order, part by part: the order a save sends them.
        place = groups |> Enum.with_index() |> Map.new(fn {group, at} -> {group.group, at} end)

        socket
        |> read(:settings)
        |> assign(:platform_settings, Enum.sort_by(settings, &place[&1.group]))
        |> assign(:setting_groups, groups)
        |> assign(:settings_revision, listing.revision)
        |> assign(:elsewhere, false)

      # Nothing read now is current: no revision is kept to save against.
      unread ->
        socket
        |> unread(:settings, "The platform settings", unread)
        |> assign(platform_settings: [], setting_groups: [], settings_revision: nil)
    end
  end

  defp load_settings(socket), do: socket |> read(:settings) |> assign(:platform_settings, [])

  # The host's own decisions, the newest first: the administrator's.
  defp load_host_decisions(%{assigns: %{context: %{platform_admin: true}}} = socket) do
    case call_tool(socket, "decision.list_global", %{"limit" => 20}) do
      {:ok, %{decisions: decisions}} ->
        socket |> read(:decisions) |> assign(:host_decisions, decisions)

      unread ->
        socket
        |> unread(:decisions, "The decisions about the host", unread)
        |> assign(:host_decisions, [])
    end
  end

  defp load_host_decisions(socket),
    do: socket |> read(:decisions) |> assign(:host_decisions, [])

  defp decision_outcome(%{"admission" => "refused"} = d),
    do: "refused: " <> (d["reason"] || d["refusal_class"] || "no reason recorded")

  defp decision_outcome(%{"completion" => completion}) when is_binary(completion), do: completion
  defp decision_outcome(_admitted), do: "admitted"

  # A field's words as the page draws them: the value in force in the unit
  # a person reads, and nothing for none.
  defp field_text(%{shown_value: nil}), do: ""
  defp field_text(%{shown_value: value}), do: to_string(value)

  defp in_group(settings, group), do: Enum.filter(settings, &(&1.group == group))

  defp changed?(typed), do: map_size(typed) > 0

  defp elsewhere_words, do: @elsewhere

  attr :setting, :map, required: true
  attr :typed, :map, required: true
  attr :answer, :map, default: nil
  attr :own_names, :boolean, required: true

  # One setting: its name, its one field with the unit beside it, its
  # sentence, what the last press answered, and its names behind Details.
  defp setting_row(assigns) do
    assigns =
      assign(assigns,
        pinned: assigns.setting.source == "environment",
        field: "setting-" <> assigns.setting.key
      )

    ~H"""
    <li id={"row-" <> @setting.key} data-test="setting" data-key={@setting.key} class="py-4">
      <.form_field
        setting
        label={@setting.label}
        for={@field}
        hint={@setting.help}
        refusal={@answer && @answer.kind == :refused && hd(@answer.lines)}
      >
        <div class="flex flex-wrap items-center gap-2">
          <p :if={@pinned} id={@field} class="text-read text-text-primary" data-test="setting-value">
            {if field_text(@setting) == "", do: "None", else: field_text(@setting)}
          </p>
          <div :if={not @pinned} class="w-32 shrink-0">
            <.input
              id={@field}
              name={"value[#{@setting.key}]"}
              value={Map.get(@typed, @setting.key, field_text(@setting))}
              placeholder={@setting.empty}
            />
          </div>
          <span
            :if={@setting.shown_unit}
            class="text-note text-text-secondary"
            data-test="setting-unit"
          >
            {@setting.shown_unit}
          </span>
          <span
            :if={@setting.source == "administrator" and @setting.value != @setting.default}
            data-test="setting-changed"
          >
            <.badge color="blue">Changed</.badge>
          </span>
          <span :if={@pinned} data-test="setting-pinned">
            <.badge color="yellow">Set on the server</.badge>
          </span>
          <.button
            :if={@setting.source == "administrator"}
            variant="ghost"
            size="sm"
            phx-click="setting_reset"
            phx-value-key={@setting.key}
            data-test="setting-reset"
          >
            Back to default
          </.button>
        </div>
      </.form_field>
      <div :if={@answer && @answer.kind != :refused} class="mt-1.5">
        <.row_answer answer={@answer} />
      </div>
      <p
        :if={@own_names}
        class="mt-1.5 font-mono text-note text-text-muted [overflow-wrap:anywhere]"
        data-test="setting-own-name"
      >
        {@setting.key} · {@setting.variable}{if @setting.unit, do: " · in " <> @setting.unit}
      </p>
    </li>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page
      title="Platform"
      explain="Limits and timings for everyone on this CYFR. A change applies to new work at once, not to work already running."
      context={@context}
      loading={@loading}
      refused={not @context.platform_admin}
    >
      <p :if={@unread[:settings]} class="text-read" role="alert" data-test="settings-unread">
        {@unread[:settings]}
      </p>
      <div :if={@platform_settings != []}>
        <.button
          variant="ghost"
          size="sm"
          phx-click="own_names"
          aria-pressed={to_string(@own_names)}
          data-test="settings-own-names"
        >
          {if @own_names, do: "Hide each setting's own name", else: "Show each setting's own name"}
        </.button>
      </div>
      <form
        :if={@platform_settings != []}
        id="platform-settings"
        phx-change="settings_changed"
        phx-submit="settings_save"
        class="space-y-6"
      >
        <%= for %{group: group, title: title} <- @setting_groups do %>
          <.part :if={group != "advanced"} id={"settings-" <> group} title={title}>
            <ul class="-my-4 divide-y divide-border-default">
              <.setting_row
                :for={setting <- in_group(@platform_settings, group)}
                setting={setting}
                typed={@typed}
                answer={@answers[setting.key]}
                own_names={@own_names}
              />
            </ul>
          </.part>
          <.details_fold
            :if={group == "advanced"}
            id="settings-advanced"
            summary={title}
            open={
              Enum.any?(in_group(@platform_settings, group), &(@typed[&1.key] || @answers[&1.key]))
            }
            class="rounded-lg border border-border-default bg-surface-raised p-5"
          >
            <ul class="-my-4 divide-y divide-border-default">
              <.setting_row
                :for={setting <- in_group(@platform_settings, group)}
                setting={setting}
                typed={@typed}
                answer={@answers[setting.key]}
                own_names={@own_names}
              />
            </ul>
          </.details_fold>
        <% end %>
        <%!-- A bar with its own ground and upper edge. Its ground reaches
              down over the column's own padding under it, so nothing of the
              card it crosses shows beneath; it stands in the form's flow, so
              at the foot it lies under the last card, never over it. --%>
        <div
          :if={changed?(@typed) or @elsewhere}
          class="sticky bottom-0 z-10 -mx-1 flex flex-wrap items-center gap-x-3 gap-y-2 border-t border-border-default bg-surface-base px-1 py-3 shadow-[0_2rem_0_0_var(--color-surface-base)]"
          data-test="settings-save-bar"
        >
          <.button :if={changed?(@typed)} type="submit" data-test="settings-save">
            Save changes
          </.button>
          <span
            :if={changed?(@typed)}
            class="text-note text-text-secondary"
            data-test="settings-changed-count"
          >
            {map_size(@typed)} changed
          </span>
          <p
            :if={@elsewhere}
            role="status"
            class="flex flex-wrap items-center gap-x-2 gap-y-1 text-note text-text-primary"
            data-test="settings-elsewhere"
          >
            <span>{elsewhere_words()}</span>
            <.button
              variant="secondary"
              size="sm"
              phx-click="settings_read"
              data-test="settings-read"
            >
              Show them as they are now
            </.button>
            <span :if={changed?(@typed)} class="text-text-secondary" data-test="settings-read-loses">
              Your unsaved changes here will be lost.
            </span>
          </p>
        </div>
      </form>

      <.part
        id="host-decisions"
        title="Decisions about the host"
        explain="What CYFR allowed or refused that belongs to no one person, such as setup. Each person's own decisions are theirs alone to read."
      >
        <p :if={@unread[:decisions]} class="text-read py-2" role="alert" data-test="decisions-unread">
          {@unread[:decisions]}
        </p>
        <div :if={@host_decisions == [] and is_nil(@unread[:decisions])} class="py-2">
          <.empty_state message="No decisions about the host yet" />
        </div>
        <.table :if={@host_decisions != []} id="host-decision-rows" rows={@host_decisions}>
          <:col :let={d} label="When"><.local_time at={d["inserted_at"] || ""} /></:col>
          <:col :let={d} label="Call">{d["tool"]}{if d["action"], do: "." <> d["action"]}</:col>
          <:col :let={d} label="Outcome">{decision_outcome(d)}</:col>
          <:col :let={d} label="Actions">
            <.button variant="ghost" phx-click="host_decision" phx-value-id={d["call_id"]}>
              Details
            </.button>
          </:col>
        </.table>
        <div :if={@host_decision} id="host-decision" class="mt-4 space-y-2">
          <dl class="grid grid-cols-2 gap-x-4 gap-y-1 text-note">
            <%= for {field, value} <- Enum.sort(@host_decision), not is_nil(value) do %>
              <dt class="text-text-muted">{field}</dt>
              <dd class="text-text-primary break-all">{to_string(value)}</dd>
            <% end %>
          </dl>
          <.button variant="ghost" phx-click="host_decision_close">Close</.button>
        </div>
      </.part>
    </.page>
    """
  end
end
