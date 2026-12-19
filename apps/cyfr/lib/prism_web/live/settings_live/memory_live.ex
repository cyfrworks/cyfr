# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.MemoryLive do
  @moduledoc """
  Settings' Memory page, the platform administrator's: who used what
  memory on this CYFR, and where each person's programs run, both from one
  read (`Opus.memory/2`, `:everyone`), read again every poll
  (`Prima.LocusPool.poll_ms/0`) and before more days are shown, so a mark
  taken away shows nothing more. It is everyone's memory, by person; a
  person's own, with the way to stop a program of theirs, is the Programs
  page's, which this page's sentence links to. Memory use comes first and
  where programs run last, its commands folded under Details.

    * **Memory use** — each machine's numbers, with how much
      of its use the holders' rows account for where they account for
      less, and what holds it now, in order of person,
      kind and name, then each UTC day's use by person, kind and name, as
      its average over the time measured, its most at once and that time,
      its processor time, and how often it was ended for memory (`PrismWeb.MemoryWords.used/1`,
      `ended/1`), the newest seven days first and seven more at a time,
      never a thread or content; a narrow window stacks each day's row.
      It is read again every poll
      (`Prima.LocusPool.poll_ms/0`) and before more days are shown, so a
      mark taken away shows nothing more. The endpoints that have not
      answered are said under the machines in one sentence, each as the
      service it is, never as a machine; a read that
      fails says memory use cannot be read, never that nothing reported.
    * **Where each person's programs run** — one of four sentences
      (`Opus.Memory`'s `programs_wall`): a small computer of their own, as
      the programs' machine's keeper decided at its start; a space of
      their own because it lacks what that needs, or because a first one
      does not fit its memory; or, while that machine has not answered
      within the record's bound, that CYFR has not heard from it and
      takes the programs to run in a space of their own. With no programs
      service there is no section.
  """

  use PrismWeb, :live_view

  @behaviour PrismWeb.SystemLayer.Hook
  on_mount PrismWeb.SystemLayer.Hook

  import PrismWeb.SettingsLive.Page, only: [page: 1]

  alias PrismWeb.MemoryWords

  # How many of the record's days the memory table shows at once, and adds each time.
  @memory_days 7

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) and socket.assigns.context.platform_admin, do: send(self(), :memory)

    {:ok,
     socket
     |> assign(:page_title, "Memory")
     |> assign(:active_nav, "memory")
     # `:unread` until the first read answers, `:unreadable` when the last
     # failed; and how many of its days the table shows.
     |> assign(:memory, :unread)
     |> assign(:memory_shown, @memory_days)}
  end

  @impl true
  # More days are shown only from a read that answers now: the
  # administrator's standing is read again with it.
  def handle_event("memory_more", _params, socket) do
    socket = read_memory(socket)

    if is_map(socket.assigns.memory),
      do: {:noreply, update(socket, :memory_shown, &(&1 + @memory_days))},
      else: {:noreply, socket}
  end

  @impl true
  # Who used what is read again as often as CYFR asks for it.
  def handle_info(:memory, socket) do
    Process.send_after(self(), :memory, Prima.LocusPool.poll_ms())
    {:noreply, read_memory(socket)}
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # The record as the administrator reads it now. A read that fails, a
  # person who no longer administers among them, keeps nothing of it.
  defp read_memory(socket) do
    case Opus.memory(socket.assigns.context, :everyone) do
      {:ok, %{machines: _, unanswered: _, days: _} = read} -> assign(socket, :memory, read)
      {:error, _not_read} -> assign(socket, :memory, :unreadable)
    end
  end

  # Where each person's programs run, in a person's words: the wall the
  # programs' machine's keeper decided at its start (`Opus.Memory`'s
  # `programs_wall`), and, until that machine has answered within the
  # record's bound, spaces, never the wall. Each line is its parts, a
  # command `{:code, text}`.
  defp wall_words(:given),
    do: [["Each person's programs run in a small computer of their own on this machine."]]

  defp wall_words(:lacking),
    do: [
      [
        "Each person's programs run in a space of their own on this machine, not in a small " <>
          "computer of their own."
      ],
      [
        "On a machine that can run virtual machines, ",
        {:code, "cyfr update"},
        " turns that on, and says first what it removes. If it has and this still shows, the ",
        {:code, "locus"},
        " log says why where it starts."
      ]
    ]

  defp wall_words(:no_room),
    do: [
      [
        "Each person's programs run in a space of their own on this machine, not in a small " <>
          "computer of their own: the machine has too little memory for one beside CYFR."
      ]
    ]

  defp wall_words(:unknown),
    do: [
      [
        "CYFR has not heard from this machine yet. Until it has, take each person's programs " <>
          "to run in a space of their own here, not in a small computer of their own."
      ]
    ]

  attr :part, :any, required: true

  defp wall_part(%{part: {:code, text}} = assigns) do
    assigns = assign(assigns, :text, text)
    ~H"<code>{@text}</code>"
  end

  defp wall_part(assigns), do: ~H"{@part}"

  # A machine's numbers: what is in use of what work may use, how much of
  # it the rows below account for, and what is kept ready for the next
  # run beside it. "In use" is what the machine charges its work, which
  # can exceed what the rows read for reasons the record does not carry
  # (a start's allowance, a reading gone stale, a spare runner of no
  # person's), so the page says how much the rows account for and never
  # why. Rows that account for all of it, or none (the line below says
  # so), or more (the services are asked a moment apart) add nothing.
  defp machine_use(%{used: used, work: work, floor: floor, holders: holders}) do
    listed = Enum.sum_by(holders, & &1.bytes)

    IO.iodata_to_binary([
      "In use: #{MemoryWords.in_use(%{used: used, work: work})}",
      if(holders != [] and used > listed,
        do: ", of which the work listed below uses #{MemoryWords.size(listed)} now",
        else: []
      ),
      if(floor > 0,
        do: "; #{MemoryWords.size(floor)} more is kept ready for the next run",
        else: []
      ),
      "."
    ])
  end

  defp person_name(%{name: name}) when is_binary(name), do: "@" <> name
  defp person_name(%{athanor: athanor}), do: athanor

  # The newest `shown` days of the record, every row of each.
  defp shown_days(days, shown) do
    kept = days |> Enum.map(& &1.day) |> Enum.uniq() |> Enum.take(shown) |> MapSet.new()
    Enum.filter(days, &MapSet.member?(kept, &1.day))
  end

  defp more_days?(days, shown), do: days |> Enum.map(& &1.day) |> Enum.uniq() |> length() > shown

  defp more_days_words, do: "Show #{@memory_days} more days"

  @impl true
  def render(assigns) do
    ~H"""
    <.page
      title="Memory"
      explain="Everyone's memory on this CYFR, by person. An administrator alone reads it."
      context={@context}
      refused={not @context.platform_admin}
    >
      <div data-test="memory-use">
        <.part id="memory-use" wide title="Memory use">
          <p class="max-w-prose-line text-note text-text-secondary" data-test="memory-whose">
            Each person's runs, builds and programs, by name and UTC day. No thread or content
            is kept. Your own programs, with the way to stop one, are on <.link
              navigate={PrismWeb.Focus.path(assigns[:athanor_route], "/programs")}
              class="underline hover:text-text-primary"
            >Programs</.link>.
          </p>
          <div class="mt-4 space-y-4">
            <p :if={@memory == :unreadable} class="text-read text-text-secondary">
              Memory use cannot be read right now.
            </p>
            <div
              :if={is_map(@memory) and @memory.machines == [] and @memory.unanswered == []}
              class="py-2"
            >
              <.empty_state message="Nothing has reported its memory yet" />
            </div>
            <div
              :for={machine <- if(is_map(@memory), do: @memory.machines, else: [])}
              class="space-y-2"
              data-test="memory-machine"
            >
              <h4
                :if={MemoryWords.heading(@memory, machine.machine)}
                class="text-label font-medium uppercase text-text-muted"
              >
                {MemoryWords.heading(@memory, machine.machine)}
              </h4>
              <p class="text-read text-text-primary" data-test="memory-in-use">
                {machine_use(machine)}
              </p>
              <p :if={machine.holders == []} class="text-read text-text-secondary">
                {if MemoryWords.heading(@memory, machine.machine),
                  do: "No person's work uses memory on it now.",
                  else: "No person's work uses memory now."}
              </p>
              <.table
                :if={machine.holders != []}
                id={"memory-holders-" <> machine.machine}
                rows={MemoryWords.rows(machine.holders)}
              >
                <:col :let={h} label="Person">{person_name(h.person)}</:col>
                <:col :let={h} label="What">{MemoryWords.kind(h.kind)}</:col>
                <:col :let={h} label="Name">{h.name || "—"}</:col>
                <:col :let={h} label="Uses">{MemoryWords.size(h.bytes)}</:col>
              </.table>
              <p class="text-note text-text-muted">{MemoryWords.counted(machine)}</p>
            </div>
            <p
              :if={is_map(@memory) and MemoryWords.silent(@memory.unanswered)}
              class="text-note text-text-muted"
              data-test="memory-unanswered"
            >
              <.timed words={MemoryWords.silent(@memory.unanswered)} />
            </p>
            <%!-- The shared table (`CoreComponents.table/1`): four columns
                   while the page holds them, every cell's words wrapping inside
                   the card; narrower, each row stacks its cells under their
                   labels. Nothing scrolls sideways. --%>
            <div :if={is_map(@memory) and @memory.days != []} id="memory-days">
              <h4 class="mb-2 text-label font-medium uppercase text-text-muted">By day</h4>
              <.table id="memory-day-rows" rows={shown_days(@memory.days, @memory_shown)}>
                <:col :let={d} label="Day (UTC)">
                  <span class="whitespace-nowrap">{Date.to_iso8601(d.day)}</span>
                </:col>
                <:col :let={d} label="Person">{person_name(d.person)}</:col>
                <:col :let={d} label="What">
                  <span :if={d.name} class="block">{d.name}</span>
                  <span class={["block", d.name && "text-note text-text-muted"]}>
                    {MemoryWords.kind(d.kind)}
                  </span>
                </:col>
                <:col :let={d} label="Used">
                  <span
                    :for={{line, at} <- Enum.with_index(MemoryWords.used(d))}
                    class={["block", at > 0 && "text-note text-text-muted"]}
                  >
                    {line}
                  </span>
                  <span
                    :if={MemoryWords.ended(d.ended) != []}
                    class="block text-note text-status-warning"
                  >
                    Ended for memory: {Enum.join(MemoryWords.ended(d.ended), "; ")}
                  </span>
                </:col>
              </.table>
            </div>
            <.button
              :if={is_map(@memory) and more_days?(@memory.days, @memory_shown)}
              variant="secondary"
              phx-click="memory_more"
              data-test="memory-more"
            >
              {more_days_words()}
            </.button>
          </div>
        </.part>
      </div>

      <div :if={is_map(@memory) and @memory.programs_wall != nil} data-test="programs-wall">
        <.part id="programs-wall" title="Where each person's programs run">
          <p class="max-w-prose-line text-read text-text-secondary">
            <.wall_part :for={part <- hd(wall_words(@memory.programs_wall))} part={part} />
          </p>
          <.details_fold
            :if={tl(wall_words(@memory.programs_wall)) != []}
            id="programs-wall-more"
            class="mt-3"
          >
            <p :for={line <- tl(wall_words(@memory.programs_wall))} class="max-w-prose-line">
              <.wall_part :for={part <- line} part={part} />
            </p>
          </.details_fold>
        </.part>
      </div>
    </.page>
    """
  end
end
