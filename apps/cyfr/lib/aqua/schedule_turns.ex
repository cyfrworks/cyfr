# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ScheduleTurns do
  @moduledoc """
  What a schedule says to Aqua, each a turn of Aqua as the schedule's
  person, in the workspace thread the schedule names, or else in their
  daily thread current then: a line for Aqua, at each fire, and, of a
  reagent's schedule an agent set, what each run came to. No thread is made
  for a schedule.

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

  On a wake-up, at each opening and on a tick, under a ticket of the
  CYFR's opening (`Cyfr.Instances.Gate.held/2`; refused, while the CYFR
  closes or once it has, it does nothing until the next), this consumer
  reads the
  occurrences of Aqua lines the open activation holds still `claimed`
  (`Arca.CronSchedule.aqua_claims/2`): only the activation that holds a
  claim starts its turn, so the turn's start, which starts the
  occurrence only for the claiming activation (`Arca.TurnStorage.start/3`),
  can succeed, and a claim an ended opening left waits for the
  scheduler's recovery. A claim the
  scheduler's recovery takes over is the taker's from then on, and its
  own consumer starts it.

  Each is sent through the thread's runner (`Aqua.Runner.send_message/5`), beside the chat the schedule was
  made beside, which its row keeps (`Arca.CronSchedule.reach/1`)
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
  occurrence, and its start records the fire's decision and starts the
  occurrence (`Aqua.Loop`).

  ## What a run came to

  The end of a run waits on its occurrence for the agent that set the
  schedule (`Arca.ScheduleOccurrences.waiting_for_agents/1`), and each drain
  hands it over as it sends a line: the same person, origin, thread and
  chat, with no occurrence to start, since that run ended. The words are
  this module's (`told/2`): the answer as text, cut at 4,000 characters,
  read from the run that gave it. The message is accepted only while that
  end still waits, and takes it (`Arca.ScheduleOccurrences.handed!/2`), so a
  delete, an edit or a newer end that came first wins and none is handed
  twice. The end itself and the thread's runner, once a thread too busy for
  it is at rest, wake this consumer. Refused for good, it is said on its
  occurrence (`Opus.schedule_end_refused/4`); refused otherwise, it waits.

  ## Which thread

  A schedule that names a workspace thread fires there, and a claim sent
  again lands in that same thread. One archived since the schedule was set
  is not taken out of the archive: the fire lands nothing and its
  occurrence ends failed saying so. One that names none joins a daily
  thread, as below.

  A claim is sent again at every drain until its turn starts the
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
  as the turn's row says. A pause or a delete of the schedule ends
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
  alias Cyfr.Instances.Gate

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

  # The longest answer handed over, in characters, before the line that
  # says it was cut.
  @max_answer 4000

  @typedoc "What became of one claim, or of one run's end, in a drain."
  @type outcome :: :sent | :waiting | :moved | {:ended, String.t()} | {:wait, term()}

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
    # Each opening drains as the first one does: this process lives across
    # them, and an occurrence claimed by an ended opening is the new one's
    # once the scheduler has taken it over. Subscribed to the host's
    # openings before the open ones are read, so none is missed.
    :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())
    Enum.each(Cyfr.Instances.open_instances(), &subscribe/1)
    send(self(), :drain)
    {:ok, %{tick_ms: Keyword.get(opts, :tick_ms, @tick_ms)}}
  end

  @impl true
  def handle_info(%ScheduleTurnDue{instance: %Prima.Instance{} = instance}, state) do
    _ = Gate.held(instance, fn -> drain(instance) end)
    {:noreply, state}
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{kind: :opened, instance: instance}, state) do
    :ok = subscribe(instance)
    _ = Gate.held(instance, fn -> drain(instance) end)
    {:noreply, state}
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{kind: :closed, instance: instance}, state) do
    :ok = Cyfr.Bus.unsubscribe_global(instance, Cyfr.Bus.schedule_turns())
    {:noreply, state}
  end

  def handle_info(%Cyfr.Bus.InstanceEvent{}, state), do: {:noreply, state}

  def handle_info(:drain, state) do
    Enum.each(Cyfr.Instances.open_instances(), fn instance ->
      Gate.held(instance, fn -> drain(instance) end)
    end)

    Process.send_after(self(), :drain, state.tick_ms)
    {:noreply, state}
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  defp subscribe(instance), do: Cyfr.Bus.subscribe_global(instance, Cyfr.Bus.schedule_turns())

  @doc """
  Start or end every claim `instance`'s opening holds of an Aqua line,
  oldest due first, and then hand over the ends that wait, while it is the
  one that acts (`Arca.ControlPlane.owner?/2`, read at each drain). Answers
  each occurrence's outcome by its id;
  nothing for an opening that does not act. Never raises.
  """
  @spec drain(Prima.Instance.t()) :: %{String.t() => outcome()}
  def drain(%Prima.Instance{activation: activation} = instance) do
    with true <- Arca.ControlPlane.owner?(instance, activation),
         {:ok, claims} <- Arca.CronSchedule.aqua_claims(instance, activation),
         {:ok, ends} <- Arca.ScheduleOccurrences.waiting_for_agents(instance) do
      Map.new(claims, &{&1.id, guarded(&1, fn -> work(instance, &1) end)})
      |> Map.merge(Map.new(ends, &{&1.id, guarded(&1, fn -> hand_over(instance, &1) end)}))
    else
      false ->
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

  # A claim or an end that raises waits for the next drain, and keeps none
  # of the others from theirs.
  defp guarded(claim, work) do
    work.()
  catch
    kind, reason ->
      Logger.warning(
        "[Aqua.ScheduleTurns] #{claim.id} not worked: " <>
          Prima.LogFilter.format_exception(kind, reason)
      )

      {:wait, :crashed}
  end

  defp work(instance, claim) do
    with {:ok, ctx} <- person(instance, claim),
         {:ok, line} <- line(claim),
         {:ok, thread_id} <- thread(ctx, claim) do
      ctx
      |> send_for(claim, thread_id, Opus.schedule_fire_text(claim.maker, line),
        client_id: client_id(claim),
        schedule: %{schedule_id: claim.schedule_id, occurrence_id: claim.id},
        payload: %{"schedule" => %{"id" => claim.schedule_id, "name" => claim.name}}
      )
      |> then(&sent(instance, &1, ctx, thread_id, claim))
    else
      {:error, reason} -> refused(instance, claim, reason)
    end
  end

  # ---- one run's end -----------------------------------------------------------

  # The row's text is what the run came to alone; who set the schedule, which
  # it is and how the run ended stand in its payload (`Aqua.Reader`).
  defp hand_over(instance, ended) do
    actor = Prima.Actor.in_athanor(instance, ended.athanor_id)

    with {:ok, came_to} <- Opus.schedule_answer(actor, ended),
         {how, text} = told(came_to, ended.execution_id),
         {:ok, ctx} <- person(instance, ended),
         {:ok, thread_id} <- thread_now(ctx, ended),
         {:ok, _accepted} <-
           send_for(ctx, ended, thread_id, text,
             schedule_end: ended.id,
             payload: %{
               "schedule" => %{
                 "id" => ended.schedule_id,
                 "name" => ended.name,
                 "maker" => ended.maker,
                 "ended" => how
               }
             }
           ) do
      Opus.schedule_end_handed(actor, ended.schedule_id)
      :sent
    else
      {:error, :end_moved} -> :moved
      {:error, reason} -> end_refused(actor, ended, reason)
    end
  end

  defp told({:answer, _value} = answer, run), do: {"answer", cut(answer, run)}
  defp told({:error_answer, _error} = error, run), do: {"error", cut(error, run)}
  defp told(none, run), do: {"failed", cut(none, run)}

  defp cut(came_to, run) do
    text = Opus.schedule_answer_text(came_to)

    if String.length(text) > @max_answer,
      do:
        String.slice(text, 0, @max_answer) <>
          "\n\n[Cut here: the answer is longer. The person can read the whole of it in the run " <>
          "#{run}, on their Executions page.]",
      else: text
  end

  defp end_refused(actor, ended, reason) do
    with {:ok, said} <- for_good(reason),
         said = "Aqua was not told how its last run ended: " <> said,
         :ok <- Opus.schedule_end_refused(actor, ended.schedule_id, ended.id, said) do
      {:ended, said}
    else
      :may_pass -> {:wait, reason}
      {:error, :end_moved} -> :moved
      {:error, unsaid} -> {:wait, unsaid}
    end
  end

  defp send_for(ctx, schedule, thread_id, text, opts) do
    with {:ok, reach} <- Arca.CronSchedule.reach(schedule.beside) do
      Runner.send_message(
        ctx,
        thread_id,
        text,
        reach,
        [standing: is_binary(schedule.thread_id)] ++ opts
      )
    end
  end

  # One turn per claim: a send of the same claim answers the turn its
  # first send opened, and a claim the scheduler's recovery took over to
  # another activation is that activation's own, opening a turn of its
  # own while the first one, refused at its admission, ends failed in the
  # thread.
  defp client_id(claim), do: "#{claim.id}:#{claim.claimed_by}"

  defp person(instance, %{user_id: user_id, athanor_id: athanor_id}),
    do: Sanctum.Tenancy.continuation(instance, user_id, athanor_id, "schedule", :schedule)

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
        thread_now(ctx, claim)

      {:error, _} = unread ->
        unread
    end
  end

  defp thread_now(_ctx, %{thread_id: thread_id}) when is_binary(thread_id), do: {:ok, thread_id}

  defp thread_now(ctx, _daily),
    do: with({:ok, thread} <- Aqua.Day.current(ctx), do: {:ok, thread.id})

  # A new turn waits for its start; a turn this occurrence opened before is
  # either still to start or has ended without starting the occurrence,
  # since a turn that started it ended it on its own end.
  defp sent(_instance, {:ok, %{replayed: false}}, _ctx, _thread_id, _claim), do: :sent

  defp sent(instance, {:ok, %{replayed: true, turn_id: turn_id}}, ctx, _thread_id, claim)
       when is_binary(turn_id) do
    case Tape.turn(ctx, turn_id) do
      {:ok, %{status: status} = turn} when status in @terminal ->
        if Tape.schedule_of(turn) == %{schedule_id: claim.schedule_id, occurrence_id: claim.id},
          do: ended(instance, claim, turn.error || "the turn ended before it started"),
          else: ended(instance, claim, "its message was taken by another")

      {:ok, _open} ->
        :waiting

      {:error, reason} ->
        {:wait, reason}
    end
  end

  defp sent(instance, {:ok, %{replayed: true}}, _ctx, _thread_id, claim),
    do: ended(instance, claim, "its message was taken by another")

  defp sent(instance, {:error, reason}, _ctx, _thread_id, claim),
    do: refused(instance, claim, reason)

  defp refused(instance, claim, reason) do
    case for_good(reason) do
      {:ok, said} -> ended(instance, claim, said)
      :may_pass -> {:wait, reason}
    end
  end

  # What a person reads of a turn refused for a reason no later send
  # changes, or `:may_pass`.
  defp for_good(:no_line), do: {:ok, "the schedule holds no line for Aqua"}

  # The row states no chat its line was made beside: its fire reaches
  # nothing, never every chat.
  defp for_good(:no_cause), do: {:ok, "the schedule names no chat it was made beside"}

  # The workspace thread the schedule names was archived since it was set:
  # the fire lands nothing there and leaves it archived.
  defp for_good(:thread_archived),
    do: {:ok, "its workspace thread was archived since the schedule was set"}

  # Another message of the thread holds the occurrence's id: the fire's own
  # line can never land under it.
  defp for_good(:client_id_reused), do: {:ok, "its message was taken by another"}

  defp for_good({:limit_reached, _cap, _value} = reason),
    do: {:ok, Aqua.Ops.render_refusal(reason)}

  defp for_good(reason) when reason in @for_good, do: {:ok, Aqua.Ops.render_refusal(reason)}
  defp for_good(_reason), do: :may_pass

  # A claim whose turn will never start ends failed, as this opening's.
  defp ended(instance, claim, reason) when is_binary(reason) do
    actor = Prima.Actor.in_athanor(instance, claim.athanor_id)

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
