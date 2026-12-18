# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.PlatformLive do
  @moduledoc """
  Settings' Platform page, the platform administrator's: this CYFR's
  platform settings (`settings.list`, `settings.set`, `settings.reset`),
  and the gate's decisions no athanor holds (`decision.list_global`), each
  opened whole (`decision.get_global`).

  The settings stand in the parts `settings.list` names, each by its name
  with one field in the unit a person reads, which is the value in force.
  One form holds them and one button saves it: only the fields that differ
  from what was drawn are sent, in the page's order, each against the
  store revision the one before it answered, the first against the
  revision the form was drawn at, so another administrator's save since is
  not overwritten. While a draft stands the form is not drawn again for a
  change made elsewhere: the draft goes against the revision, and in the
  unit, it was typed under, the owner refuses it as stale, and the page
  then shows what is stored, its drafts gone. An emptied field is a reset. Each row says in its place
  whether it was saved or why not; once one is refused the rest are not
  sent, and say so, the refusal under its field (`form_field/1`), where it
  stands until that field is changed or the form is sent again; a save another administrator's write came before
  (the owner's `conflict`) says so in the page's own sentence, the
  settings being shown as they are now. A setting pinned by the server's
  environment is shown and not changed here. One switch at the page's
  head shows every setting's key and variable under its name, for the
  visit.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  import PrismWeb.SettingsLive.Page, only: [page: 1, read: 2, unread: 4]

  @not_sent "Not saved: a change before it was refused."
  @moved "Not saved: the settings changed since this page was drawn. They are shown as " <>
           "they are now; make your change again."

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
     # A change from elsewhere was heard while a draft stood, and not read.
     |> assign(:moved, false)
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

  # A field changed: a refusal of what it held before is no longer about
  # it. With the last draft gone, a change heard while one stood is read.
  def handle_event("settings_changed", params, socket) do
    typed = typed(socket.assigns.platform_settings, params)
    was = socket.assigns.typed

    answers =
      Map.reject(socket.assigns.answers, fn {key, answer} ->
        answer.kind == :refused and typed[key] != was[key]
      end)

    socket = assign(socket, typed: typed, answers: answers)

    if typed == %{} and socket.assigns.moved,
      do: {:noreply, load_settings(socket)},
      else: {:noreply, socket}
  end

  def handle_event("settings_save", params, socket) do
    settings = socket.assigns.platform_settings
    typed = typed(settings, params)
    units = Map.get(params, "unit", %{})
    drawn = drawn(params)

    {answers, ended} =
      for %{key: key} = setting <- settings,
          Map.has_key?(typed, key),
          reduce: {%{}, {:at, drawn}} do
        {answers, {:refused, _at} = ended} ->
          {Map.put(answers, key, %{kind: :refused, lines: [@not_sent]}), ended}

        {answers, :moved} ->
          {Map.put(answers, key, %{kind: :refused, lines: [@moved]}), :moved}

        {answers, {:at, revision}} ->
          case write(socket, setting, typed[key], units[key], revision) do
            {:ok, %{revision: next}} ->
              {Map.put(answers, key, %{kind: :said, lines: [saved(typed[key])]}), {:at, next}}

            {:error, reason} ->
              line = refusal(setting, reason)
              ended = if moved?(reason), do: :moved, else: {:refused, revision}
              {Map.put(answers, key, %{kind: :refused, lines: [line]}), ended}
          end
      end

    case ended do
      # Another write came first: nothing of this page's drafts stands
      # against what is stored now, so they go, and the fields show it.
      :moved ->
        {:noreply, socket |> load_settings() |> assign(typed: %{}, answers: answers)}

      # What was saved is the value in force now; what was not keeps the
      # person's words in its field, still against the revision this
      # page's own writes reached, never one it has only heard of.
      {_how, revision} ->
        kept = Map.filter(typed, fn {key, _text} -> answers[key].kind == :refused end)

        {:noreply,
         socket |> load_settings() |> standing(kept, revision) |> assign(:answers, answers)}
    end
  end

  def handle_event("setting_reset", %{"key" => key} = params, socket) do
    setting = Enum.find(socket.assigns.platform_settings, &(&1.key == key))
    said = fn kind, line -> %{key => %{kind: kind, lines: [line]}} end

    case setting && reset(socket, key, drawn(params)) do
      {:ok, %{revision: revision}} ->
        kept = Map.delete(socket.assigns.typed, key)

        {:noreply,
         socket
         |> load_settings()
         |> standing(kept, revision)
         |> assign(:answers, said.(:said, "Back to its default."))}

      {:error, reason} ->
        socket = assign(socket, :answers, said.(:refused, refusal(setting, reason)))

        if moved?(reason),
          do: {:noreply, socket |> load_settings() |> assign(:typed, %{})},
          else: {:noreply, socket}

      nil ->
        {:noreply, assign(socket, :answers, said.(:refused, "That setting is no longer here."))}
    end
  end

  @impl true
  def handle_info(:load, socket),
    do: {:noreply, socket |> load_settings() |> load_host_decisions() |> assign(:loading, false)}

  # A change from elsewhere is read at once while the page holds no draft.
  # While it holds one, the form stays as it was drawn, its revision and
  # each field's unit with it: a draft is sent against the revision and in
  # the unit it was typed under, and the owner refuses it as stale.
  def handle_info(%Cyfr.Bus.SettingsChanged{kind: :changed}, socket) do
    if socket.assigns.typed == %{},
      do: {:noreply, load_settings(socket)},
      else: {:noreply, assign(socket, :moved, true)}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The revision the form was drawn at, as it sent it; none sent is none
  # named, which the owner refuses.
  defp drawn(%{"revision" => revision}) when is_binary(revision) do
    case Integer.parse(revision) do
      {number, ""} -> number
      _not_a_revision -> revision
    end
  end

  defp drawn(_params), do: nil

  # The drafts left standing after this page's own write, sent next
  # against the revision that write reached: the listing just read may
  # already hold a later one, another administrator's, which a draft
  # typed before it must not be saved over.
  defp standing(socket, kept, _revision) when kept == %{}, do: assign(socket, :typed, %{})

  defp standing(socket, kept, revision) when is_integer(revision),
    do: assign(socket, typed: kept, settings_revision: revision)

  defp standing(socket, kept, _no_revision), do: assign(socket, :typed, kept)

  # The owner's refusal of a write another came before, by its class.
  defp moved?(reason), do: Sanctum.Refusals.classify(reason).class in [:conflict, :stale]

  # The fields whose words differ from what the page drew, by key: the
  # only ones a save sends. A pinned setting has no field.
  defp typed(settings, params) do
    values = Map.get(params, "value", %{})

    for %{key: key} = setting <- settings,
        is_binary(values[key]),
        text = String.trim(values[key]),
        text != field_text(setting),
        into: %{},
        do: {key, text}
  end

  # An emptied field is the default again, which a setting already on its
  # default is: nothing is written for it.
  defp write(socket, %{key: key, source: source}, "", _unit, revision) do
    if source == "administrator",
      do: reset(socket, key, revision),
      else: {:ok, %{revision: revision}}
  end

  defp write(socket, %{key: key}, text, unit, revision) do
    args = %{"key" => key, "value" => text, "revision" => revision}
    args = if is_binary(unit) and unit != "", do: Map.put(args, "unit", unit), else: args
    call_tool(socket, "settings.set", revised(args))
  end

  defp reset(socket, key, revision),
    do: call_tool(socket, "settings.reset", revised(%{"key" => key, "revision" => revision}))

  defp saved(""), do: "Back to its default."
  defp saved(_text), do: "Saved."

  defp revised(%{"revision" => nil} = args), do: Map.delete(args, "revision")
  defp revised(args), do: args

  # The owner's refusal names the setting by its key: the row already
  # says which it is, so the page says the rest.
  # A write another one came before is the owner's `conflict`, read by
  # its class: the page lists again after every save, so it says that.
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
        |> assign(:moved, false)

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

  attr :setting, :map, required: true
  attr :typed, :map, required: true
  attr :answer, :map, default: nil
  attr :revision, :any, required: true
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
            <input
              :if={@setting.shown_unit}
              type="hidden"
              name={"unit[#{@setting.key}]"}
              value={@setting.shown_unit}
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
            phx-value-revision={@revision}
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
        <input type="hidden" name="revision" value={@settings_revision} />
        <%= for %{group: group, title: title} <- @setting_groups do %>
          <.part :if={group != "advanced"} id={"settings-" <> group} title={title}>
            <ul class="-my-4 divide-y divide-border-default">
              <.setting_row
                :for={setting <- in_group(@platform_settings, group)}
                setting={setting}
                typed={@typed}
                answer={@answers[setting.key]}
                revision={@settings_revision}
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
                revision={@settings_revision}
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
          :if={changed?(@typed)}
          class="sticky bottom-0 z-10 -mx-1 flex items-center gap-3 border-t border-border-default bg-surface-base px-1 py-3 shadow-[0_2rem_0_0_var(--color-surface-base)]"
          data-test="settings-save-bar"
        >
          <.button type="submit" data-test="settings-save">Save changes</.button>
          <span class="text-note text-text-secondary" data-test="settings-changed-count">
            {map_size(@typed)} changed
          </span>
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
