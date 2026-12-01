# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ScheduleTurns do
  @moduledoc """
  A schedule that holds a line for Aqua: each of its fires becomes a turn
  of Aqua, as the schedule's person, in the workspace thread the schedule
  names, or else in their daily thread current when it fires. No thread
  is made for a schedule.

  ## Who can make, change and fire one

  The schedule's person makes a schedule hold a line for Aqua, or changes
  the line, in their own signed-in session or through a turn of theirs,
  the soul's or a crew member's alike (`Opus.Schedules.Provider`); a key
  and a tincture's frame are refused. One a turn made records the turn's
  agent (`maker`) and, when the turn works under a workspace thread, that
  thread (`thread_id`). The scheduler fires it as it fires any schedule,
  and never calls Aqua: the occurrence its claim writes is the record of
  the fire, and the claim wakes this consumer
  (`Cyfr.Bus.schedule_turns/0`).

  ## Starting a fire's turn

  On a wake-up, at each opening and on a tick, this consumer reads the
  occurrences of Aqua lines the open activation holds still `claimed`
  (`Arca.CronSchedule.aqua_claims/1`): only the activation that holds a
  claim starts its turn, so the root's admission, which starts the
  occurrence only for the claiming activation (`Arca.Execution.admit/2`),
  can succeed, and a claim an ended opening left waits for the
  scheduler's recovery. A claim the
  scheduler's recovery takes over is the taker's from then on, and its
  own consumer starts it.

  Each is sent through the thread's runner (`Aqua.Runner.send_message/4`)
  as the schedule's person under the `schedule` origin
  (`Sanctum.Tenancy.continuation/3`), with the occurrence's id and its
  claimant as the message's `client_id`: a second send of the same claim
  answers the turn the first opened, so one claim opens one turn however
  often it is read. It is an ordinary turn of that thread, queued behind
  whatever runs there, its message the schedule's line in the server's
  voice, its payload naming the schedule by id and name, which the
  person's count counts. A schedule a turn made opens its line with
  "`<maker>` set this schedule:" (`Opus.schedule_fire_text/2`, the
  wording the schedule tool bounds at every write), so the soul hands that member
  the job again (`crew.ask`); the name is a label and the line does not say it. The turn carries the schedule and the
  occurrence, and its root's admission starts the occurrence
  (`Opus.TurnRoot`).

  ## Which thread

  A schedule that names a workspace thread fires there, and a claim sent
  again lands in that same thread. One archived since the schedule was set
  is not taken out of the archive: the fire lands nothing and its
  occurrence ends failed saying so. One that names none joins a daily
  thread, as below.

  A claim is sent again at every drain until its turn's root starts the
  occurrence, and an acceptance is found again only in the thread it is
  looked up in. So before today's thread is chosen, the claim's client id
  is looked up in every daily thread of the athanor
  (`Arca.ThreadStorage.daily_message/2`): a claim accepted behind busy work
  before midnight is sent again into the thread that accepted it, which
  answers the turn its first send opened. Only a claim with no such
  message joins the daily thread current when it is sent (`Aqua.Day`).
  Nothing is stored for it: the message is the record.

  ## What the turn may do

  What any turn of Aqua's may do (`Aqua.Loop.Policy`): every tool Aqua is
  offered, each call decided by the gate, which refuses a schedule's turn
  what only the person's own session may do, writing a scroll among it.
  A refused call is no question, so the turn goes on without it
  (`Aqua.Loop`).

  ## Its end

  A turn's end ends its occurrence through the scheduler's one ending
  (`Opus.end_schedule_turn/4`, called from `Aqua.Tape.finish/4`),
  as the turn's root row says. A pause or a delete of the schedule ends
  every claim of it not yet started itself, in its own transaction
  (`Arca.CronSchedule.update/4`, `soft_delete/2`), so no claim read here
  is of a stopped schedule, and a turn its line already opened is refused
  at its admission. Here, a claim whose turn will never start
  ends `failed` with the reason: its person or athanor no longer standing,
  a line that does not read, a thread or a turn refused for good, or a
  turn that ended before it started its occurrence. A refusal that may pass (`:busy`, a peer
  holding the thread, the store or the engine unavailable) waits for the
  next drain, and so does an athanor still being prepared.

  `:schedule_turns_enabled` false leaves it unstarted: under the test
  sandbox a drain on a tick would work another test's claims on the
  connection that test lent, so the suite turns it off and its tests
  drain by hand.
  """

  use GenServer

  require Logger
  require Prima.TestSeam

  alias Aqua.{Runner, Tape}
  alias Cyfr.Bus.ScheduleTurnDue

  @tick_ms 30_000
  @terminal ~w(completed failed cancelled uncertain)
  # Refusals no later drain changes: the claim ends failed with them.
  @for_good [
    # The workspace thread a schedule names is gone.
    :not_found,
    :archived,
    :denied,
    :not_member,
    :no_origin,
    :not_addressable,
    :empty,
    :message_too_long
  ]

  @typedoc "What became of one claim in a drain."
  @type outcome :: :sent | :waiting | {:ended, String.t()} | {:wait, term()}

  @doc false
  def start_link(opts \\ []) do
    if Prima.TestSeam.value(true, fn ->
         Application.get_env(:cyfr, :schedule_turns_enabled, true)
       end) do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @impl true
  def init(opts) do
    :ok = Cyfr.Bus.subscribe_global(Cyfr.Bus.schedule_turns())
    # Each opening drains as the first one does: this process lives across
    # them, and an occurrence claimed by an ended opening is the new one's
    # once the scheduler has taken it over.
    :ok = Cyfr.Bus.subscribe_global(Cyfr.Bus.instances())
    send(self(), :drain)
    {:ok, %{tick_ms: Keyword.get(opts, :tick_ms, @tick_ms)}}
  end

  @impl true
  def handle_info(%ScheduleTurnDue{}, state) do
    _ = drain()
    {:noreply, state}
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{kind: :opened}, state) do
    _ = drain()
    {:noreply, state}
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{}, state), do: {:noreply, state}

  def handle_info(:drain, state) do
    _ = drain()
    Process.send_after(self(), :drain, state.tick_ms)
    {:noreply, state}
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @doc """
  Start or end every claim the opening that holds the lease holds of an
  Aqua line (its activation, `Arca.ControlPlane.owner/0`, read at each
  drain), oldest due first, while it holds its slot. Answers each
  occurrence's outcome by id. Never raises.
  """
  @spec drain() :: %{String.t() => outcome()}
  def drain do
    with true <- Arca.ControlPlane.held?(),
         {:ok, activation} <- Arca.ControlPlane.owner(),
         {:ok, claims} <- Arca.CronSchedule.aqua_claims(activation) do
      Map.new(claims, &{&1.id, guarded(&1)})
    else
      not_held when not_held in [false, :none] ->
        %{}

      {:error, reason} ->
        Logger.warning("[Aqua.ScheduleTurns] claims not read: #{inspect(reason)}")
        %{}
    end
  catch
    # The tick runs with no caller to answer to: a read that raises here
    # must not take the consumer down, since one restarted by its
    # supervisor drains again at once.
    kind, reason ->
      Logger.warning(
        "[Aqua.ScheduleTurns] claims not drained: " <>
          Prima.LogFilter.format_exception(kind, reason)
      )

      %{}
  end

  # ---- one claim --------------------------------------------------------------

  # One claim that raises waits for the next drain, and keeps none of the
  # others from theirs.
  defp guarded(claim) do
    work(claim)
  catch
    kind, reason ->
      Logger.warning(
        "[Aqua.ScheduleTurns] occurrence #{claim.id} not worked: " <>
          Prima.LogFilter.format_exception(kind, reason)
      )

      {:wait, :crashed}
  end

  defp work(claim) do
    with {:ok, ctx} <- person(claim),
         {:ok, line} <- line(claim),
         {:ok, thread_id} <- thread(ctx, claim) do
      ctx
      |> Runner.send_message(thread_id, Opus.schedule_fire_text(claim.maker, line),
        standing: is_binary(claim.thread_id),
        client_id: client_id(claim),
        schedule: %{schedule_id: claim.schedule_id, occurrence_id: claim.id},
        payload: %{"schedule" => %{"id" => claim.schedule_id, "name" => claim.name}}
      )
      |> sent(ctx, thread_id, claim)
    else
      {:error, reason} -> refused(claim, reason)
    end
  end

  # One turn per claim: a send of the same claim answers the turn its
  # first send opened, and a claim the scheduler's recovery took over to
  # another activation is that activation's own, opening a turn of its
  # own while the first one, refused at its admission, ends failed in the
  # thread.
  defp client_id(claim), do: "#{claim.id}:#{claim.claimed_by}"

  defp person(claim) do
    Sanctum.Tenancy.continuation(claim.user_id, claim.athanor_id, "schedule")
  end

  # The line is the schedule's input, `{"line": text}` as the row stores it.
  defp line(%{input: input}) when is_binary(input) do
    case Jason.decode(input) do
      {:ok, %{"line" => line}} when is_binary(line) -> {:ok, line}
      _unreadable -> {:error, :no_line}
    end
  end

  defp line(_claim), do: {:error, :no_line}

  # The workspace thread the schedule names; else the daily thread that
  # already holds this claim's message, else the one current now.
  defp thread(_ctx, %{thread_id: thread_id}) when is_binary(thread_id), do: {:ok, thread_id}

  defp thread(ctx, claim) do
    case Arca.ThreadStorage.daily_message(Sanctum.Context.actor(ctx), client_id(claim)) do
      {:ok, %{thread_id: thread_id}} ->
        {:ok, thread_id}

      {:error, :not_found} ->
        with {:ok, thread} <- Aqua.Day.current(ctx), do: {:ok, thread.id}

      {:error, _} = unread ->
        unread
    end
  end

  # A new turn waits for its root; a turn this occurrence opened before is
  # either still to start or has ended without starting the occurrence,
  # since a turn that started it ended it on its own end.
  defp sent({:ok, %{replayed: false}}, _ctx, _thread_id, _claim), do: :sent

  defp sent({:ok, %{replayed: true, turn_id: turn_id}}, ctx, _thread_id, claim)
       when is_binary(turn_id) do
    case Tape.turn(ctx, turn_id) do
      {:ok, %{status: status} = turn} when status in @terminal ->
        if Tape.schedule_of(turn) == %{schedule_id: claim.schedule_id, occurrence_id: claim.id},
          do: ended(claim, turn.error || "the turn ended before it started"),
          else: ended(claim, "its message was taken by another")

      {:ok, _open} ->
        :waiting

      {:error, reason} ->
        {:wait, reason}
    end
  end

  defp sent({:ok, %{replayed: true}}, _ctx, _thread_id, claim),
    do: ended(claim, "its message was taken by another")

  defp sent({:error, reason}, _ctx, _thread_id, claim), do: refused(claim, reason)

  defp refused(claim, :no_line), do: ended(claim, "the schedule holds no line for Aqua")

  # The workspace thread the schedule names was archived since it was set:
  # the fire lands nothing there and leaves it archived.
  defp refused(claim, :thread_archived),
    do: ended(claim, "its workspace thread was archived since the schedule was set")

  # Another message of the thread holds the occurrence's id: the fire's own
  # line can never land under it.
  defp refused(claim, :client_id_reused), do: ended(claim, "its message was taken by another")

  defp refused(claim, reason) do
    if for_good?(reason),
      do: ended(claim, Aqua.Ops.render_refusal(reason)),
      else: {:wait, reason}
  end

  defp for_good?(reason) when reason in @for_good, do: true
  defp for_good?({:limit_reached, _cap, _value}), do: true
  defp for_good?(_reason), do: false

  # A claim whose turn will never start ends failed, as this opening's.
  defp ended(claim, reason) when is_binary(reason) do
    actor = Prima.Actor.in_athanor(claim.athanor_id)

    case Opus.end_schedule_turn(actor, claim.id, nil, reason) do
      {:ok, _state} ->
        {:ended, reason}

      {:error, refused} ->
        Logger.warning(
          "[Aqua.ScheduleTurns] occurrence #{claim.id} of #{claim.schedule_id} not ended: " <>
            inspect(refused)
        )

        {:wait, refused}
    end
  end
end
