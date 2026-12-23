# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SchedulePermissions do
  @moduledoc """
  What CYFR would ask a person as a schedule's reagent runs, asked on the
  Schedules form instead: each line the reagent's manifest reaches
  (`Prima.Question.Line.reached_by/1`) and each action it declares, with
  the choices its card has. "Always" is the person's standing answer for
  this schedule alone (`question.set`, its caller `schedule:<id>`); "One
  time" is the same answer for its next run alone
  (`Prima.Question.Caller.one_run/2`), so the run after it asks again.
  Nothing is chosen for the person: a line left as it is asks in the run,
  which ends there, nobody watching it, and what they answer then is for
  the runs after it.

  A line that names its host by a pattern has no answer to give ahead,
  since the run names the host, and neither does what another reagent it
  runs reaches: both ask in the run.
  """

  use Phoenix.Component

  import PrismWeb.CoreComponents, only: [field_class: 0, field_refusal: 1, local_time: 1]
  import PrismWeb.Ops, only: [call_tool: 3]

  alias Prima.Question.Caller

  @always "always"
  @once "once"

  @type t :: %{publisher: String.t(), name: String.t(), rows: [map()]}

  @doc """
  The lines of the reagent `entry` (`entry.inspect`'s answer), for
  the schedule `schedule_id`, nil for one not made yet; or why they could
  not be read.
  """
  @spec read(Phoenix.LiveView.Socket.t(), map(), String.t() | nil) ::
          {:ok, t()} | {:error, term()}
  def read(socket, %{"entry_ref" => ref} = entry, schedule_id) do
    with {:ok, %{namespace: publisher, name: name}} <- Prima.EntryRef.parse(ref),
         {:ok, manifest} <- Prima.Manifest.decode_strict(entry["manifest"]),
         {:ok, rows} <- Opus.schedule_asks(socket.assigns.context, ref, manifest, schedule_id) do
      {:ok, %{publisher: publisher, name: name, rows: rows}}
    end
  end

  @doc """
  What the form's choices are refused for, by line: a line allowed whose
  key is not named, when more than one fits.
  """
  @spec refusals(t() | nil, map()) :: %{String.t() => String.t()}
  def refusals(nil, _params), do: %{}

  def refusals(%{rows: rows}, params) do
    for row <- rows,
        chosen(row, params) != nil,
        is_list(row.entries),
        entry(row, params) == nil,
        into: %{},
        do: {row.key, "Choose which key it may use."}
  end

  @doc """
  Write the choices of the form `params` as the person's answers for the
  schedule `made` (`schedule.create`'s or `schedule.update`'s answer).
  Answers what could not be written, in words, one for each line.
  """
  @spec give(Phoenix.LiveView.Socket.t(), t() | nil, map(), map()) :: [String.t()]
  def give(_socket, nil, _made, _params), do: []

  def give(socket, %{rows: rows} = permissions, made, params) do
    schedule = Caller.encode({:schedule, made.schedule_id})

    for row <- rows, lasts = chosen(row, params), reduce: [] do
      refused ->
        caller = if lasts == @once, do: Caller.one_run(schedule), else: schedule

        args = %{
          "publisher" => permissions.publisher,
          "name" => permissions.name,
          "line" => row.line,
          "declaration_digest" => row.digest,
          "standing" => %{"effect" => "allow", "until" => nil, "caller" => caller}
        }

        named = if entry = entry(row, params), do: Map.put(args, "entry", entry), else: args

        case call_tool(socket, "question.set", named) do
          {:ok, _permission} ->
            refused

          {:error, reason} ->
            refused ++
              [
                "Not allowed yet, to #{row.words}: #{Sanctum.Refusals.render(reason)}. " <>
                  "Its run will ask you."
              ]
        end
    end
  end

  defp chosen(%{stands: nil, key: key} = row, params) do
    case params["permit"] do
      %{^key => lasts} when lasts in [@always, @once] and row.entries != [] -> lasts
      _left_to_the_run -> nil
    end
  end

  defp chosen(_settled, _params), do: nil

  # The entry an answer names: the one that fits, or of several the one
  # the person chose.
  defp entry(%{entries: nil}, _params), do: nil
  defp entry(%{entries: [only]}, _params), do: identity(only)

  defp entry(%{entries: entries, key: key}, params) do
    with %{^key => value} <- params["entry"],
         %{} = entry <- Enum.find(entries, &(value(&1) == value)),
         do: identity(entry),
         else: (_none -> nil)
  end

  defp identity(%{source: "share", share_id: id}), do: %{"share_id" => id}
  defp identity(%{source: "own", entry_id: id}), do: %{"vault_entry_id" => id}

  defp value(entry), do: entry |> identity() |> Enum.map_join(fn {_kind, id} -> id end)

  attr :permissions, :map, required: true
  attr :params, :map, required: true
  attr :refused, :map, required: true

  @doc "The form's part: each line, how it stands, and its choice."
  def permissions(assigns) do
    ~H"""
    <fieldset
      :if={@permissions.rows != []}
      class="space-y-3 rounded-lg border border-border-default px-4 py-3"
      data-test="schedule-permissions"
    >
      <legend class="px-1 text-note font-semibold text-text-primary">What it may do</legend>
      <p class="max-w-prose-line text-note text-text-muted">
        CYFR asks you before {@permissions.name} does any of these. A run that has to ask ends there,
        and your answer counts for the runs after it. Answer here, and it need not ask. One time
        covers its next run alone.
      </p>
      <div
        :for={row <- @permissions.rows}
        class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2"
        data-test="schedule-permission"
        data-line={row.line}
      >
        <label
          for={"permit-" <> row.key}
          class="min-w-0 text-note text-text-primary [overflow-wrap:anywhere]"
        >
          To {row.words}<span :if={key = only_key(row)}>, with {key}</span>
          <span :if={optional?(row)} class="block text-text-muted">Optional: {row.need.reason}</span>
        </label>
        <p
          :if={said(row)}
          class="text-note text-text-secondary"
          data-test="schedule-permission-stands"
        >
          {said(row)}<.local_time :if={is_map(row.stands)} at={row.stands.until} />
        </p>
        <div :if={!said(row)} class="flex flex-wrap items-center gap-2">
          <select
            :if={row.entries != nil and length(row.entries) > 1}
            name={"entry[" <> row.key <> "]"}
            aria-label={"The key to " <> row.words}
            class={[field_class(), "w-auto"]}
          >
            <option value="">Which key…</option>
            <option
              :for={entry <- row.entries}
              value={value(entry)}
              selected={get_in(@params, ["entry", row.key]) == value(entry)}
            >
              {entry.name}
            </option>
          </select>
          <select
            id={"permit-" <> row.key}
            name={"permit[" <> row.key <> "]"}
            class={[field_class(), "w-auto"]}
          >
            <option value="ask">Ask me in the run</option>
            <option
              :for={{value, words} <- choices()}
              value={value}
              selected={get_in(@params, ["permit", row.key]) == value}
            >
              {words}
            </option>
          </select>
        </div>
        <.field_refusal :if={@refused[row.key]} id={"permit-" <> row.key <> "-refusal"}>
          {@refused[row.key]}
        </.field_refusal>
      </div>
    </fieldset>
    """
  end

  defp choices, do: [{@always, "Always, for this schedule"}, {@once, "One time"}]

  # The one key that fits, which an answer here lets it use.
  defp only_key(%{entries: [only]}), do: only.name
  defp only_key(_row), do: nil

  # A key the reagent's manifest says it can do without.
  defp optional?(%{need: %{required: false}}), do: true
  defp optional?(_row), do: false

  defp said(%{stands: %{effect: effect, until: until, one_run: one_run}}) do
    case {if(effect == "allow", do: "Allowed", else: "Not allowed"), until, one_run} do
      {verb, _until, true} -> verb <> " in its next run"
      {verb, nil, false} -> verb <> ", always"
      {verb, _until, false} -> verb <> " until "
    end
  end

  defp said(%{stands: :in_run}), do: "Asked in the run, by the host it names"

  defp said(%{entries: []} = row),
    do: "No key in your vault fits" <> if(optional?(row), do: "", else: "; asked in the run")

  defp said(_row), do: nil
end
