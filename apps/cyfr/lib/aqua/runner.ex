# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Runner do
  @moduledoc """
  The process that owns a thread's turns.

  One runner per thread, started on demand under
  `Aqua.RunnerSupervisor` and found through `Aqua.RunnerRegistry`. A
  browser session never owns a turn: the runner admits a send, accepts
  it on the tape with the turn it opens, runs the loop in a worker of
  its own (`Aqua.Loop`, the process that holds the turn's slot, which
  dies with the runner — `Aqua.Loop.Worker`), and keeps what a viewer
  joining now needs — whether a turn runs, the tool activity, the usage.
  Every row is the tape's; every viewer reads the same topic.

  ## Admission

  A send is held to, in order: the text and its size; the sender's
  standing; the addressing (`Aqua.Runner.Admission`), which names the
  agent whose turn it is; then Aqua's own files seeded
  (`Aqua.Files.Seed`, `:not_provisioned`, nothing written) and the queue
  having room (`:busy`). The reagent worker is not asked: a step that
  runs a reagent meets it when it runs and fails as that step. Only
  then is the message accepted, atomically with the turn — or attached
  to the running or paused turn as a steer (`steer?/2`), or queued behind
  it as a turn of its own.
  A `client_id` the thread already accepted answers the same identity.

  A send the crew's delivery consumer makes carries its receipt, which
  lands in the acceptance's own transaction, and a reply the requests it
  answers (`Aqua.Tape.accept/3`).

  ## Turns

  One turn runs at a time. The loop ends the turn itself on every
  outcome but a pause; a turn paused on an uncertain outcome waits for
  what continues it — the tape tells the runner — and
  continues as the person who sent it
  (`Sanctum.Tenancy.continuation/5`), or ends uncertain when the athanor
  is no longer that person's. A runner whose one turn waits so on its
  sender's line, with nothing else to do, stops on its idle clock as an
  idle runner does, its ticket of the opening going back; the line starts
  a runner again, which finds the turn on the tape. A loop that dies without an answer is aborted
  from here (`Aqua.Loop.abort/4`) and its turn ended uncertain, or
  cancelled when a cancel asked for it. A turn whose end could not be
  written is settled as a loop's that died: ended uncertain and, when
  that cannot be written either, left as it stands by a runner that
  stops, with nothing behind it started, to the next start's recovery. An
  end the runner writes on a loop's behalf presents the fence that loop
  acquired, which the runner keeps from the turn's acceptance or
  recovery, never one read again: a turn taken meanwhile is its taker's.

  A turn continued from its rows — a paused turn picked up again, or a
  turn recovered after a restart — continues under the origin its row
  stores (`Prima.Origin`), never one guessed from the person it runs
  as: a programmatic turn resumes as `programmatic`. A turn whose row
  stores an origin outside the vocabulary, damage a hand-edited or
  restored row can carry, is cancelled with that reason and never resumed.

  ## A turn's budget, lease and runs

  A turn's steps run ten at a time at most, as many of its calls as the
  gate admits at once (`Prima.TurnStep.in_flight/0`); the rest wait their
  turn. Its lease
  is its own: the runner its row names (`turns.runner_id`) and the
  opening's lease, which recovery reads (`Aqua.RunnerRecovery`). A
  model's call is a run of its brain naming its turn and step, a root of
  its own under the brain's grant, as a hand's run is under its reagent's.
  A program brain's turn starts its program by the program's own row.

  ## A page's calls

  A call a page in Aqua's browser made (`Aqua.PageCalls`) is held here
  until it is a step: while a turn of the thread runs, it is proposed
  into that turn (`Aqua.Tape.propose_call/3`) and the loop is told; while
  the turn is paused on an uncertain outcome, it waits, and is proposed once the turn runs again or opens work of its
  own once the turn ends; with no turn, it opens a turn that asks no
  model, which runs as the person whose turn put the page, under that
  turn's origin, and is queued as any turn. At most `@queue_max` wait; past that a call is
  refused `:busy`, and a stop drops those waiting as it drops the queue.
  Its answer is its step's `page_result` row, heard on the thread's
  topic and handed back through `Opus.Browser.answer/6`. An invoke that
  carries the page's event token has each event of its run, which it
  names as it is heard, handed to the page from the moment the call is
  taken (`Opus.Browser.event/6`), in the run's commit order, and every
  event its run wrote before the answer goes; a call whose
  turn ended without answering it is answered as cancelled. A call whose
  request ended, or whose browser is gone, which the runner monitors from
  the moment it takes a call of it, is dropped while it waits here; once
  it has a row, the row records the end (`Aqua.Tape.end_call/4`), so no
  step of it is recorded or dispatched after, however far it had got,
  and its step still proposed is skipped. A runner
  that recovers a thread's turns holds no call of its predecessor, whose
  requests were answered unavailable when it died: their steps still
  proposed are skipped, and a turn one opened that never ran is
  cancelled.

  ## Recovery

  A runner starts only for an opening of its CYFR that acts now
  (`Arca.ControlPlane.owner?/2`) — started on demand or restarted after a
  crash alike — holds that instance, and acts only while its activation
  is still the one that acts; and only for a thread the row says nobody
  else is running. A runner of an ended opening is never handed out as
  the next one's: `ensure/3` stops it, and the
  runner started in its place takes its turns over through the thread
  claim, which raises their fence, so nothing the ended one still had in
  flight settles them. Finding no local runner is not finding no runner: the thread
  row is read, and a thread whose claim belongs to a turn another live
  opening of the CYFR holds is that opening's, so no runner is started
  for it, nothing is
  recovered and no recovery is counted against it.

  A runner that does start finds the thread's open turns and does what
  their rows say (`Aqua.Runner.RecoveryTable`), taking a turn only from
  the fence it read it with and only through the thread claim, which is
  taken in the same transaction as the recovery count. A turn another
  process on this boot still holds (`Aqua.Loop.holder/2`) — the loop of a
  runner that just died, until its kill lands — is not taken: the runner
  waits for that process to end, holds the turns behind it, and recovers
  the turn then, while this opening still holds its slot.

  Every loop result, notification and timer asks again whether its
  activation still acts. If it does not, the runner stops its loop and
  exits without changing the tape or advancing queued turns. A holding runner recovers
  the open work from its durable rows.

  ## Broadcasts — `Cyfr.Bus.ThreadEvent` on `Cyfr.Bus.thread/2`

  The rows from the tape (`:message`, `:turn_finished`), and from here
  `:turn_starting`, `:turn_started`, `:turn_paused` and `:queued`; the
  loop announces `:usage`, `:tool_activity`, `:intents`,
  the running loop's `:turn_fence`, a chat step's streamed text as
  `:delta` and its withdrawal as `:delta_abandoned` (`Aqua.Loop.Stream`),
  which the runner keeps for the running turn's current fence until each
  step's answer lands or is withdrawn, and the turn's list of calls, kept
  the same way until the turn ends. `Cyfr.Bus.ThreadEvent` says what each
  kind's `data` is.

  A `:turn_finished` the runner hears, from whichever process wrote it,
  has it read again the turns it holds: one another writer ended
  under a raised fence (the person's stop of a workspace thread, a
  deletion or an archive of its room, each committed in storage first
  and announced on the thread after) is stopped here then, as
  `stop_cancelled/2` stops it in the writer's own process
  (`ended_elsewhere/1`).
  """

  use GenServer, restart: :transient
  use Prima.InstanceParticipant

  require Logger

  alias Aqua.Runner.{Admission, RecoveryTable}
  alias Aqua.Tape
  alias Cyfr.Bus.{Notify, ScheduleTurnDue, ThreadEvent}
  alias Cyfr.Instances.Gate
  alias Sanctum.Context
  alias Sanctum.Tenancy.{Athanors, Users}

  @registry Aqua.RunnerRegistry
  @supervisor Aqua.RunnerSupervisor
  @aqua Prima.AgentRef.soul_name()
  @person Admission.person()
  # Turns waiting behind the running one; beyond it a sender is told `:busy`.
  @queue_max 8
  # A runner with nothing to do, or whose turn waits on its sender's line
  # alone, for this long stops; the next send starts it again.
  @idle_ms :timer.minutes(15)
  # How long a runner asked to stop at a close (`quiesce/1`) may take to
  # stop its loop: the loop worker's own confirmed stop, and a margin.
  @quiesce_ms 10_000
  @resume_retry_ms 5_000
  # A write refused for one of these found the turn another's, or over.
  @taken [:superseded, :not_open, :already_finished]
  @unwritten "the turn's terminal write did not land"
  @orphaned "the page's request ended with the runner that held it"
  # The boot's recovery scan, retried while the database cannot answer.
  @recovery_backoff_ms [1_000, 4_000, 16_000]

  @type send_result :: %{
          accepted: true,
          message_id: String.t(),
          seq: non_neg_integer(),
          turn_id: String.t() | nil,
          replayed: boolean(),
          admitted: :turn | :steer | :content
        }

  # ---------------------------------------------------------------------------
  # Lifecycle
  # ---------------------------------------------------------------------------

  @doc false
  # Registered under its CYFR's id and its thread with the instance it
  # acts for as the value, so `ensure/3` tells a runner of an ended opening
  # from this one's and a lookup answers only for its own CYFR.
  # A thread that has its runner already starts none: a caller's start may reach
  # the supervisor before the end of the one that died, whose own restart then
  # finds it. An error there is tried again until the supervisor gives up, and
  # every thread's runner ends with it.
  def start_link({%Prima.Instance{} = instance, thread_id, athanor_id}) do
    name = {:via, Registry, {@registry, {instance.id, thread_id}, instance}}

    case GenServer.start_link(__MODULE__, {instance, thread_id, athanor_id}, name: name) do
      {:error, {:already_started, _pid}} -> :ignore
      started -> started
    end
  end

  @doc """
  The runner for a thread of `instance`'s CYFR, started if it is not
  running. With `instance`'s opening not acting none starts (`{:error, :control_plane_lost}`), nor
  with it closing, its gate refusing the runner a ticket (`{:error, :closing}`), and neither does
  one whose thread row says another live opening is running a turn there
  (`{:error, :held_elsewhere}`). A runner of an ended opening is stopped,
  never answered: the one started in its place takes the thread's turns
  over.
  """
  @spec ensure(Prima.Instance.t(), String.t(), String.t()) :: {:ok, pid()} | {:error, term()}
  def ensure(%Prima.Instance{} = instance, thread_id, athanor_id)
      when is_binary(thread_id) and is_binary(athanor_id) do
    case Registry.lookup(@registry, {instance.id, thread_id}) do
      [{pid, held}] ->
        # The runner's own opening still acts: it is the thread's, and a
        # caller of an ended opening is told so rather than handed it.
        cond do
          acting(held) != :ok -> replace(pid, instance, thread_id, athanor_id)
          Prima.Instance.same?(held, instance) -> {:ok, pid}
          true -> {:error, :control_plane_lost}
        end

      [] ->
        start_new(instance, thread_id, athanor_id)
    end
  end

  # The runner of an ended opening is killed, not asked to stop: it acts
  # for nothing now, and whatever it was doing (a suspended handler, a
  # loop result on its way) must not reach the tape. Its registration
  # goes with it.
  defp replace(pid, instance, thread_id, athanor_id) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end

    start_new(instance, thread_id, athanor_id)
  end

  defp start_new(instance, thread_id, athanor_id) do
    with :ok <- acting(instance),
         :ok <- not_a_peers(instance, thread_id, athanor_id),
         do: start_runner(instance, thread_id, athanor_id)
  end

  # Does this opening of its CYFR still act (`Arca.ControlPlane.owner?/2`),
  # a term read? Asked on every entry, and again on every loop result,
  # notification, timer and write of a runner, for the instance it was
  # started for.
  defp acting(%Prima.Instance{activation: activation} = instance),
    do:
      if(Arca.ControlPlane.owner?(instance, activation),
        do: :ok,
        else: {:error, :control_plane_lost}
      )

  defp acting(%{instance: %Prima.Instance{} = instance}), do: acting(instance)

  # The rule that makes a join harmless to a running turn. An opening that
  # finds no runner in the registry has found NOTHING: absence from a
  # registry is never evidence that there is no holder. It reads the
  # thread row instead, and a thread whose claim is held by another live
  # opening's turn is that opening's: this one starts no runner for it, so
  # it recovers nothing, counts no recovery against it and does not fence
  # out a turn that is running perfectly well. A thread the row says
  # nobody holds is this opening's to pick up.
  #
  # A store that cannot answer admits nothing: the claim is the authority
  # and an unread authority is not a free one.
  defp not_a_peers(instance, thread_id, athanor_id) do
    case Tape.claim_holder(internal_context(instance, athanor_id), thread_id) do
      {:ok, %{live_peer?: false}} -> :ok
      {:ok, %{live_peer?: true}} -> {:error, :held_elsewhere}
      {:error, :not_found} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp internal_context(instance, athanor_id),
    do:
      Sanctum.Context.internal(instance,
        via: :system,
        user_id: "_threads",
        athanor_id: athanor_id,
        scope: :athanor
      )

  # A runner that declines to start answers why: its opening is closing
  # (`:closing`) or ended in between, or the thread is not an active
  # athanor's.
  defp start_runner(instance, thread_id, athanor_id) do
    case DynamicSupervisor.start_child(
           @supervisor,
           {__MODULE__, {instance, thread_id, athanor_id}}
         ) do
      {:ok, pid} -> {:ok, pid}
      :ignore -> already(whereis(instance, thread_id), instance)
      {:error, reason} -> {:error, reason}
    end
  end

  defp already(nil, instance), do: declined(instance)
  defp already(pid, _instance), do: {:ok, pid}

  defp declined(instance) do
    case Gate.state(instance) do
      :closing -> {:error, :closing}
      :closed -> {:error, :control_plane_lost}
      :open -> with :ok <- acting(instance), do: {:error, :not_found}
    end
  end

  @doc "The runner's pid when one of `instance`'s opening is running."
  @spec whereis(Prima.Instance.t(), String.t()) :: pid() | nil
  def whereis(%Prima.Instance{} = instance, thread_id) do
    case Registry.lookup(@registry, {instance.id, thread_id}) do
      [{pid, held}] -> if Prima.Instance.same?(held, instance), do: pid
      [] -> nil
    end
  end

  @doc """
  Whether a turn is running in this thread right now, for a viewer of its
  athanor.

  No local runner is not "no turn": the thread row is asked, and a claim
  another live opening's turn holds is a turn that is running, there.
  """
  @spec turn_running?(Context.t(), String.t()) :: boolean()
  def turn_running?(%Context{athanor_id: athanor_id} = ctx, thread_id) do
    case whereis(ctx.instance, thread_id) do
      nil ->
        match?({:ok, %{live_peer?: true}}, Tape.claim_holder(ctx, thread_id))

      pid ->
        answer = GenServer.call(pid, :state)
        answer.running == true and answer.athanor_id == athanor_id
    end
  catch
    :exit, _ -> false
  end

  @doc """
  At an operator's close of the opening `instance`
  (`Prima.InstanceParticipant`), stop every runner of that opening, and
  of no other opening of its CYFR, and answer once each has ended. A
  runner stops as one whose opening no longer acts does: its loop is
  stopped and confirmed gone, and nothing is written, so its turns stay
  on the tape as they stand, running, paused or queued, and the next
  opening's recovery takes them up (`Aqua.RunnerRecovery`). Every runner
  is asked at once, and every one that has not ended within ten seconds
  of the ask is ended through its supervisor, killed outright and not
  started again, so many stragglers take that one deadline, not one each.
  """
  @impl Prima.InstanceParticipant
  def quiesce(%Prima.Instance{} = instance), do: quiesce(instance, @quiesce_ms)

  @doc false
  # `quiesce/1` with the stragglers' deadline `wait_ms`, for a test.
  @spec quiesce(Prima.Instance.t(), non_neg_integer()) :: :ok
  def quiesce(%Prima.Instance{id: id} = instance, wait_ms) do
    deadline = now() + wait_ms

    # None once the registry has stopped, as the server stops.
    runners =
      if Process.whereis(@registry),
        do: Registry.select(@registry, [{{{id, :_}, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}]),
        else: []

    asked =
      runners
      |> Enum.flat_map(fn {pid, held} ->
        if Prima.Instance.same?(held, instance), do: [pid], else: []
      end)
      |> Enum.map(fn pid ->
        ref = Process.monitor(pid)
        send(pid, :quiesce)
        {pid, ref}
      end)

    stragglers = Enum.reject(asked, fn {pid, ref} -> ended?(pid, ref, deadline) end)

    # The supervisor stops its children one call at a time, each given its
    # graceful stop's whole timeout, and a runner killed while it is still
    # linked to its supervisor is started again. So each straggler is put
    # to its supervisor at once and killed as soon as the supervisor has
    # let go of its link to stop it: the supervisor counts it stopped, and
    # the next one's stop starts.
    supervisor = Process.whereis(@supervisor)

    stops =
      for {pid, _ref} <- stragglers,
          do: Task.async(fn -> DynamicSupervisor.terminate_child(@supervisor, pid) end)

    :ok = kill_released(stragglers, supervisor)
    Enum.each(stops, &Task.await(&1, :infinity))
  end

  defp kill_released(stragglers, supervisor) do
    case Enum.reject(stragglers, fn {pid, ref} -> ended?(pid, ref, now()) end) do
      [] ->
        :ok

      left ->
        for {pid, _ref} <- left, not linked?(pid, supervisor), do: Process.exit(pid, :kill)

        # sleep-ok: the supervisor lets go of a straggler's link in its own turn, announced to no one
        Process.sleep(10)
        kill_released(left, supervisor)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp linked?(pid, supervisor) do
    case Process.info(pid, :links) do
      {:links, links} -> supervisor in links
      nil -> false
    end
  end

  # Whether the runner ended by `deadline`, its monitor's message taken.
  defp ended?(pid, ref, deadline) do
    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> true
    after
      max(deadline - now(), 0) -> false
    end
  end

  @doc """
  At the committed end of a close of the opening `instance`
  (`Prima.InstanceParticipant`), stop every runner of that opening still
  running, an idle one's included, as `quiesce/1` stops them: nothing is
  written, and no runner of another opening or CYFR is touched.
  """
  @impl Prima.InstanceParticipant
  def close(%Prima.Instance{} = instance), do: quiesce(instance)

  @doc """
  When the CYFR of the opening `instance` must open again for its turns
  (`Prima.InstanceParticipant`): now while its file holds a turn running,
  paused or queued that moves without its sender, which a close leaves
  for the next opening's recovery (`Aqua.RunnerRecovery`), and nil when
  it holds none. A turn that waits on its sender's line alone
  (`Aqua.Runner.RecoveryTable.waits_on_sender?/2`) asks no wake: that
  line is a request, which opens the CYFR. A file that cannot say is read
  as holding one: a wake that finds nothing costs an opening, a missed
  one strands a turn.
  """
  @impl Prima.InstanceParticipant
  def wake_at(%Prima.Instance{} = instance) do
    with {:ok, true} <- Tape.open_turn?(instance),
         {:ok, threads} <- Tape.with_open_turns(instance) do
      if Enum.any?(threads, &moves?(instance, &1)), do: DateTime.utc_now()
    else
      {:ok, false} -> nil
      {:error, :unavailable} -> DateTime.utc_now()
    end
  end

  # Whether a thread holds an open turn that moves without its sender's
  # line. One whose turns cannot be read is taken as one that does.
  defp moves?(instance, {athanor_id, thread_id}) do
    ctx = internal_context(instance, athanor_id)

    case Tape.open_turns(ctx, thread_id) do
      {:ok, turns} -> not Enum.all?(turns, &RecoveryTable.waits_on_sender?(ctx, &1))
      {:error, _unread} -> true
    end
  end

  @doc "Subscribe the calling process to a thread's broadcasts."
  @spec subscribe(Prima.Instance.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def subscribe(%Prima.Instance{} = instance, thread_id, athanor_id) do
    actor = Prima.Actor.in_athanor(instance, athanor_id)
    Cyfr.Bus.subscribe(actor, Cyfr.Bus.thread(actor, thread_id))
  end

  # ---------------------------------------------------------------------------
  # API — every call carries the caller's context
  # ---------------------------------------------------------------------------

  @doc """
  The live part of the thread for a viewer joining now, who subscribed
  first: `state/3`, with a turn whose end the runner heard (`over`) no
  longer running. Its end is told as its row is written and the runner
  holds it until its loop returns, so a viewer who subscribed between the
  two would hear of no other end.
  """
  @spec joined(Prima.Instance.t(), String.t(), String.t()) :: map() | {:error, term()}
  def joined(%Prima.Instance{} = instance, thread_id, athanor_id) do
    case state(instance, thread_id, athanor_id) do
      %{over: true} = live ->
        %{
          live
          | running: false,
            turn_id: nil,
            turn_user: nil,
            partials: Aqua.Loop.Stream.new()
        }

      other ->
        other
    end
  end

  @doc """
  What the runner holds of the thread: a turn is `running` until its loop
  returns, and `over` once the runner heard its end.
  """
  @spec state(Prima.Instance.t(), String.t(), String.t()) :: map() | {:error, term()}
  def state(%Prima.Instance{} = instance, thread_id, athanor_id) do
    with {:ok, pid} <- ensure(instance, thread_id, athanor_id), do: safe_call(pid, :state)
  end

  @doc """
  Send a message: accepted on the tape and shown to every viewer; a turn
  is opened when it addresses an agent. `reach` is stated at every send,
  never defaulted (`t:Aqua.Tape.reach/0`): `{:beside, room}`, the shared thread the
  question or the work it continues was asked beside (`%{"shared_thread_id",
  "title"}`), bound into the turn's options and read back by
  `Aqua.Tape.asked_beside/1`; or `:no_chat`, only where that is true: a
  person's own message typed outside any chat, and work whose stored
  cause was itself beside no chat (`Aqua.Tape.reach/2`). A send stating
  neither matches no clause and writes nothing. `opts`: `:id` (a
  pre-minted message id), `:client_id`, `:attachments` (refs), `:model`,
  `:time_zone` (the zone the message was written in, kept on its row for
  the model to be told, `Aqua.Reader`; one that is no zone is none).

  The crew's delivery consumer (`Aqua.Crew`) sends with `:sent_by` (the
  sender's name; `"person"` when absent), `:request` (the request row a
  delivery carries into its member's child thread) with `:crew`
  (`%{options}`, the brain options for the turn it opens), `:reply` (`%{request,
  outcome, answers}` for a member's reply), `:payload` (merged into the
  row's) and `:receipt` (its receipt, written in the acceptance).

  The same consumer delivers a workspace thread's opening with
  `:opening` (the opening row its transaction wrote, on which the turn
  opens, in place of a new row), which never steers a turn already
  there.

  It delivers a thread's canvas acts with `:batch` (`%{rows, quiet,
  person_id, origin}`, the acts it tells, judged in the acceptance) and
  `:standing`, as the person who sent under their session's origin: a
  post of theirs in all it may do, written in the server's voice, that
  never acknowledges a turn paused on an uncertain call and waits behind
  it, as a line of the server's does. It delivers a page's notice with
  `:nudge` (what it tells, judged in the acceptance) and its receipt, or,
  for a shared thread's, which has none, with `:claim` (`%{claim, slot}`,
  the sending job's claim and this server's slot, judged there too).

  A schedule's turn consumer (`Aqua.ScheduleTurns`) sends with
  `:schedule` (`%{schedule_id, occurrence_id}`) and the schedule's name
  as `:payload`'s `"schedule"`, as the schedule's person under the
  `schedule` origin, into a daily thread or the workspace thread the
  schedule names, which it sends with `:standing` (an archived one
  refuses it, `Arca.TurnStorage.accept_message/3`): the send is a turn of Aqua
  whatever its line names, it never steers a turn already there, its line
  is written in the server's voice, so the person's count counts it, and
  the turn it opens carries the schedule and the occurrence on its
  options, which its start reads as the schedule's fire (`Aqua.Loop`). No other
  caller passes it: the console and the thread tool build their options
  by name.

  `Aqua.ScheduleTurns` hands over what a schedule's run came to with
  `:schedule_end` (its occurrence's id), as the schedule's line is sent but
  for the occurrence to start; the acceptance takes it
  (`Arca.ScheduleOccurrences.handed!/2`). It opens a turn only where no turn runs or
  waits and the thread's program began nothing by itself; anywhere else it
  is refused `:busy`, and its sender hears once the thread is at rest, so
  what waits is the newest end and never a turn that holds an older one.
  """
  @spec send_message(Context.t(), String.t(), String.t(), Tape.reach(), keyword()) ::
          {:ok, send_result()} | {:error, term()}
  def send_message(%Context{} = ctx, thread_id, text, reach, opts) when is_list(opts) do
    room = room!(reach)
    opts = Keyword.put(opts, :room, room)
    with :ok <- acting(ctx.instance), do: call(ctx, thread_id, {:send, ctx, text, opts})
  end

  # The room a reach binds into the turn's options; any other value is
  # no reach and raises before anything is written.
  defp room!(:no_chat), do: nil

  defp room!({:beside, %{"shared_thread_id" => id} = room}) when is_binary(id) and id != "",
    do: Map.take(room, ["shared_thread_id", "title"])

  @doc """
  The server's nudge of a quiet workspace thread (`Aqua.Nudge`), as the
  context's person under its origin, which are the thread's current
  work's (`attrs`: `:content`, `:options`, `:work`, `:quiet`, `:most`, `:claim`),
  bound to `reach` as a send is (`send_message/5`). It is
  decided and accepted in storage under the thread's lock
  (`Aqua.Tape.nudge/3`): it joins the turn that holds the thread when that
  turn is Aqua's and asks a model, whose next model round reads it from
  storage, or with no turn open there opens one, which this runner starts.
  It never acknowledges a stopped turn for its person, never queues, and
  carries no authority of its own. A thread whose turn another live opening holds
  is joined there in storage alone, since that turn reads it from storage
  wherever it runs.
  """
  @spec nudge(Context.t(), String.t(), Tape.reach(), map()) :: {:ok, map()} | {:error, term()}
  def nudge(%Context{} = ctx, thread_id, reach, %{options: options} = attrs)
      when is_map(options) do
    attrs =
      case room!(reach) do
        nil -> %{attrs | options: Map.delete(options, "room")}
        room -> %{attrs | options: Map.put(options, "room", room)}
      end

    with :ok <- acting(ctx.instance) do
      case call(ctx, thread_id, {:nudge, ctx, attrs}) do
        {:error, :held_elsewhere} -> Tape.nudge(ctx, thread_id, Map.put(attrs, :join_only, true))
        answer -> answer
      end
    end
  end

  @doc """
  Hand a page's call to the thread's runner (moduledoc): `call` is
  `%{request, name, arguments, user_id, put_turn_id, browser}`, the call
  a model would make for it, the browser's person, the turn that put the
  page and the browser's holder (`Opus.Browser.held/4`). Answers the
  runner that holds it, or why it was refused.
  """
  @spec page_call(Prima.Instance.t(), String.t(), String.t(), map()) ::
          {:ok, pid()} | {:error, term()}
  def page_call(%Prima.Instance{} = instance, thread_id, athanor_id, %{request: _} = call)
      when is_binary(thread_id) and is_binary(athanor_id) do
    with :ok <- open?(instance, athanor_id),
         {:ok, pid} <- ensure(instance, thread_id, athanor_id) do
      case safe_call(pid, {:page_call, call}) do
        :ok -> {:ok, pid}
        {:error, _} = error -> error
      end
    end
  end

  @doc "A page's call whose request ended unanswered: what of it waits runs nothing."
  @spec page_call_ended(Prima.Instance.t(), String.t(), String.t(), String.t()) :: :ok
  def page_call_ended(%Prima.Instance{} = instance, thread_id, _athanor_id, request)
      when is_binary(thread_id) and is_binary(request) do
    with pid when is_pid(pid) <- whereis(instance, thread_id),
         do: safe_call(pid, {:page_call_ended, request})

    :ok
  end

  @doc """
  The person's stop: cancel the current running, paused or held turn and
  the turns and a page's calls queued behind it. In a workspace thread it
  stops all of the thread's work, its crew members' included, in one
  transaction (`Aqua.Tape.stop_work/2`): the thread's runner stops what
  it holds of it and refuses a page's calls queued there, and the crew
  threads' runners stop theirs after (`stop_cancelled/2`). In a crew
  member's thread it ends the jobs it stops there as that stop does:
  the requests they answer end with them, so their replies wake nobody.
  What a program has running between two turns ends with the work
  (`Opus.Brain`, "Waiting").
  """
  @spec stop_turn(Context.t(), String.t()) :: :ok | {:error, term()}
  def stop_turn(%Context{} = ctx, thread_id) do
    with {said, elsewhere} when is_list(elsewhere) <- call(ctx, thread_id, {:stop, ctx}),
         :ok <- stop_cancelled(ctx.instance, elsewhere),
         :ok <- said,
         do: stop_behind(ctx, thread_id)
  end

  # What a program has running between two turns in the crew threads under a
  # workspace thread, which its stop ends too.
  defp stop_behind(ctx, thread_id) do
    with {:ok, %{kind: "workspace"}} <- Tape.thread(ctx, thread_id) do
      ctx
      |> Tape.children(thread_id)
      |> Enum.reject(&(Tape.behind(&1) == []))
      |> Enum.find_value(:ok, &with({:error, _} = refused <- stop_turn(ctx, &1.id), do: refused))
    else
      {:ok, _no_room_of_work} -> :ok
      {:error, _reason} = refused -> refused
    end
  end

  @doc """
  Stop what still runs of turns storage cancelled with their thread, as
  a thread's deletion (`Aqua.Tape.delete_thread/3`) answers them: `%{turn_id, thread_id,
  steps, settled}`. The thread's runner on this boot aborts each through
  the path a cancel takes for an ended turn — its loop and every worker
  under it, then each dispatched step's child execution and catalog
  handler (`Aqua.Loop.abort_ended/4`) — and stops once its thread is gone.
  A turn another opening holds was taken from it by the cancellation's
  fence and released claim, as a takeover takes one. Then the
  descendants each turn's end settled are stopped
  (`Opus.descendants_settled/2`), and the step questions it closed
  announced (`Opus.questions_closed/3`). A descendant's attempt may have read its
  row ended and answered a worker waiting on it before that: the worker's
  turn has ended, so what it does then writes nothing a person or a later
  turn reads.

  A runner that does not answer that it stopped them — none on this
  boot, one that died before the call, one an earlier turn's finish
  stopped first when it found the thread gone, or one whose stop failed
  — leaves its turns to the caller, which stops what may still run of
  each itself, with the steps the end answered (`Aqua.Loop.abort_ended/4`).
  Answers `{:error, {:not_stopped, turn_ids}}` naming each turn neither
  stopped, never counted as stopped.
  """
  @spec stop_cancelled(Prima.Instance.t(), [
          %{
            :turn_id => String.t(),
            :thread_id => String.t(),
            :athanor_id => String.t(),
            :steps => [map()],
            optional(:settled) => [map()],
            optional(:closed_questions) => [map()],
            optional(atom()) => term()
          }
        ]) ::
          :ok | {:error, {:not_stopped, [String.t()]}}
  def stop_cancelled(%Prima.Instance{} = instance, cancelled) when is_list(cancelled) do
    not_stopped =
      cancelled
      |> Enum.group_by(& &1.thread_id)
      |> Enum.flat_map(fn {thread_id, entries} ->
        held =
          if pid = whereis(instance, thread_id),
            do: safe_call(pid, {:stop_cancelled, entries}),
            else: :no_runner

        if held == :ok,
          do: [],
          else: for(entry <- entries, not stopped_here?(instance, entry), do: entry.turn_id)
      end)

    ends_settled(instance, cancelled)
    if not_stopped == [], do: :ok, else: {:error, {:not_stopped, not_stopped}}
  end

  # What may still run of an ended turn its runner did not stop, stopped
  # in the caller's process: its harness, its loop if one still lives,
  # and each step's child execution and catalog handler.
  defp stopped_here?(instance, %{turn_id: id, athanor_id: athanor_id, steps: steps}),
    do: Aqua.Loop.abort_ended(internal_context(instance, athanor_id), id, steps) == :ok

  # After the cancels committed: the descendants each turn's end settled
  # are stopped, and the step questions it closed announced.
  defp ends_settled(instance, cancelled) do
    Opus.descendants_settled(instance, Enum.flat_map(cancelled, &Map.get(&1, :settled, [])))

    Enum.each(
      cancelled,
      &Opus.questions_closed(instance, &1.athanor_id, Map.get(&1, :closed_questions, []))
    )

    # A program's questions to its person ended with the work: each
    # thread's viewers are told.
    Enum.each(cancelled, fn cancel ->
      Aqua.Tape.questions_ended(
        instance,
        cancel.athanor_id,
        cancel.thread_id,
        Map.get(cancel, :ended_questions, [])
      )
    end)
  end

  @doc """
  Start a runner for every thread holding an open turn that moves without
  its sender's line, or what a program left running in the opening before,
  for `instance`'s opening, while it is the one that acts
  (`Arca.ControlPlane.owner?/2`); a thread whose turns wait on their sender
  alone gets its runner from that line.
  `:not_owner`, with nothing scanned, when it is not: an opening that has
  not yet won its lease or passed its checks, or one that has ended.

  A scan the database cannot answer is tried again after each wait of
  `@recovery_backoff_ms`; once the last retry fails too, the recovery is
  abandoned with a log line and `[:cyfr, :aqua, :recovery, :abandoned]`.
  It answers `:ok` either way and never exits abnormally: it runs in a
  process linked to `Aqua.RunnerRecovery`, and a crash would take that
  process, and the openings it waits to hear, with it.
  """
  @spec recover_all(Prima.Instance.t()) :: :ok | :not_owner
  def recover_all(instance), do: recover_all(instance, &Process.sleep/1)

  @doc false
  # `wait` spends each wait of `@recovery_backoff_ms`, so a test can
  # observe the waits without sleeping through them.
  @spec recover_all(Prima.Instance.t(), (non_neg_integer() -> term())) ::
          :ok | :not_owner
  def recover_all(%Prima.Instance{} = instance, wait) when is_function(wait, 1) do
    if acting(instance) == :ok do
      recover_open(instance, @recovery_backoff_ms, wait, 1)
      :ok
    else
      :not_owner
    end
  end

  defp recover_open(instance, backoff_ms, wait, attempt) do
    # What a program had running ended with the opening that ran it, which its
    # thread says (`recover/1`).
    with {:ok, open} <- Tape.with_open_turns(instance),
         {:ok, left} <- Tape.kept_behind(instance) do
      for {athanor_id, thread_id} <- left ++ Enum.filter(open, &moves?(instance, &1)),
          do: ensure(instance, thread_id, athanor_id)
    else
      {:error, :unavailable} ->
        case backoff_ms do
          [ms | rest] ->
            wait.(ms)
            recover_open(instance, rest, wait, attempt + 1)

          [] ->
            abandon_recovery(attempt)
        end
    end
  end

  defp abandon_recovery(attempts) do
    Logger.error(
      "[Aqua.Runner] recovery abandoned: the open-turn scan could not read " <>
        "the database in #{attempts} attempts; no runner was recovered in this opening"
    )

    :telemetry.execute([:cyfr, :aqua, :recovery, :abandoned], %{attempts: attempts}, %{})
  end

  defp call(%Context{} = ctx, thread_id, request) do
    with {:ok, thread} <- Tape.thread(ctx, thread_id),
         :ok <- open?(ctx.instance, thread.athanor_id),
         {:ok, pid} <- ensure(ctx.instance, thread.id, thread.athanor_id) do
      safe_call(pid, request)
    end
  end

  defp safe_call(pid, request, timeout \\ 30_000) do
    GenServer.call(pid, request, timeout)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp open?(instance, athanor_id),
    do: if(Athanors.active?(instance, athanor_id), do: :ok, else: {:error, :archived})

  # ---------------------------------------------------------------------------
  # GenServer
  # ---------------------------------------------------------------------------

  # A runner of an opening that no longer acts does not start, a restart
  # after a crash included: it recovers nothing, and the supervisor drops
  # the child rather than retrying it. Nor does one its opening's gate
  # refuses a ticket (`Cyfr.Instances.Gate`), which a runner holds for its
  # whole life, an idle one's included: it is taken here, first, before
  # `start_child/2` answers the caller, whose own ticket is still out, so
  # no close counts the opening's tickets between the two.
  @impl true
  def init({instance, thread_id, athanor_id}) do
    Process.flag(:trap_exit, true)

    ctx = internal_context(instance, athanor_id)

    with {:ok, _ticket} <- Gate.admit(instance),
         :ok <- acting(instance),
         {:ok, thread} <- Tape.thread(ctx, thread_id),
         {:ok, %{status: "active"}} <- Athanors.get(instance, athanor_id) do
      actor = Prima.Actor.in_athanor(instance, athanor_id)
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.notify(actor))
      :ok = subscribe(instance, thread.id, athanor_id)

      state =
        touch(%{
          id: thread.id,
          athanor_id: athanor_id,
          # The opening this runner acts for, and only while it acts.
          instance: instance,
          ctx: ctx,
          # What admission reads of the thread: its kind, room and member.
          thread: Map.take(thread, [:id, :kind, :parent_id, :agent]),
          # The running loop: its turn, task, sender and agent.
          live: nil,
          # A turn paused on an uncertain call, waiting here.
          paused: nil,
          # Turns accepted behind the running one, oldest first.
          queue: [],
          # Open turns another process on this boot still holds: turn id =>
          # its holder and monitor, or nil while a recovery retries.
          held: %{},
          # The thread's program, as its holder last told of it (`heard/3`),
          # and what its viewers are shown it has running, which the row
          # says of one that ended with its runner.
          program: nil,
          behind: Tape.behind(thread),
          # What the latest turn used, as the rows store it.
          usage: Tape.usage(ctx, thread.id),
          # What the running turn shows live, its streamed answers and
          # calls (`Aqua.Loop.Stream`).
          partials: Aqua.Loop.Stream.new(),
          agent: thread.agent,
          idle_ref: nil,
          # A page's calls waiting to become steps, oldest first.
          pages: [],
          # Whether a schedule's end was refused here while a turn ran or waited: its
          # sender hears once none does (`touch/1`).
          end_waits: false,
          # Every page's call handed here and not yet answered: its
          # request => the browser's person, whom the answer goes to, and
          # the monitor of the browser that holds its request.
          answering: %{}
        })

      # What the rows hold is known before the first send is admitted; a
      # runner that cannot read them admits nothing.
      case recover(state) do
        {:ok, state} -> {:ok, state}
        refused -> {:stop, {:unavailable, elem(refused, 1)}}
      end
    else
      _ -> :ignore
    end
  end

  @impl true
  def handle_call(:state, _from, state), do: {:reply, public_state(state), state}

  def handle_call(request, from, state) do
    if acting(state) == :ok,
      do: handle_owned_call(request, from, state),
      else: {:stop, :normal, {:error, :control_plane_lost}, retire_runtime(state)}
  end

  defp handle_owned_call({:send, ctx, text, opts}, _from, state) do
    with {:ok, {:turn, name}, text} <-
           Admission.check(ctx, state.athanor_id, state.thread, text, opts) do
      admit_turn(state, ctx, name, text, opts)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp handle_owned_call({:nudge, ctx, attrs}, _from, state) do
    with :ok <- line_admitted(ctx),
         {:ok, accepted} <- Tape.nudge(ctx, state.id, attrs) do
      state = if accepted.turn, do: admitted(state, ctx, accepted.turn), else: state
      {:reply, {:ok, accepted}, touch(state)}
    else
      {:error, _} = refused -> {:reply, refused, state}
    end
  end

  defp handle_owned_call({:page_call, call}, _from, state) do
    cond do
      length(state.pages) >= @queue_max ->
        {:reply, {:error, :busy}, state}

      busy?(state) ->
        state = %{state | pages: state.pages ++ [call]} |> answering(call) |> propose()
        {:reply, :ok, touch(state)}

      true ->
        case open_call(answering(state, call), call) do
          {:ok, state} -> {:reply, :ok, touch(state)}
          {:error, reason, state} -> {:reply, {:error, reason}, unanswering(state, call.request)}
        end
    end
  end

  defp handle_owned_call({:page_call_ended, request}, _from, state),
    do: {:reply, :ok, ended_call(state, request)}

  defp handle_owned_call({:stop, ctx}, _from, state) do
    case Admission.standing(ctx, state.athanor_id) do
      :ok when state.thread.kind in ["workspace", "crew"] ->
        stop_work(state, ctx)

      :ok ->
        by = %{"stopped_by" => ctx.user_id}

        case cancel_work(state, Tape.stopped(), :person, by) do
          {:ok, state} -> stop_program(state, [])
          {:error, reason, state} -> {:stop, :normal, {:error, reason}, retire_runtime(state)}
        end

      refusal ->
        {:reply, refusal, state}
    end
  end

  # The running turn's loop has pinned its brain, the program of the row `row`
  # or none, and asks it nothing yet: another program of the thread ends first.
  defp handle_owned_call({:brain, row}, _from, state) do
    another? = state.program != nil and state.program.row != row

    case if(another?, do: end_program(state, :another_brain), else: {:ok, state}) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  # The turns are ended in storage already: what is left is the runtime.
  defp handle_owned_call({:stop_cancelled, entries}, _from, state) do
    entries
    |> Enum.reduce_while({:ok, state}, fn %{turn_id: id, steps: steps}, {:ok, state} ->
      case stop_ended(state, id, steps) do
        :ok -> {:cont, {:ok, retire_turn(state, id)}}
        {:error, reason} -> {:halt, {:error, reason, state}}
      end
    end)
    |> case do
      {:ok, state} ->
        case Tape.thread(state.ctx, state.id) do
          {:error, :not_found} -> {:stop, :normal, :ok, state}
          _ -> {:reply, :ok, start_next(state)}
        end

      {:error, reason, state} ->
        {:stop, :normal, {:error, reason}, retire_runtime(state)}
    end
  end

  # ---------------------------------------------------------------------------
  # Admitting a turn
  # ---------------------------------------------------------------------------

  defp admit_turn(state, ctx, name, text, opts) do
    cond do
      opened_before?(state, ctx, opts) ->
        accept_turn(state, ctx, name, text, opts)

      Keyword.has_key?(opts, :schedule_end) and at_work?(state) ->
        {:reply, {:error, :busy}, %{state | end_waits: true}}

      # A schedule's fire and an opening are each a turn of their own,
      # never a steer of another.
      not own_turn?(opts) and steer?(state, ctx, name, opts) ->
        steer(state, ctx, name, text, opts)

      Aqua.Files.Seed.ensure(ctx) != :ok ->
        {:reply, {:error, :not_provisioned}, state}

      busy?(state) and length(state.queue) >= @queue_max ->
        {:reply, {:error, :busy}, state}

      true ->
        accept_turn(state, ctx, name, text, opts)
    end
  end

  defp own_turn?(opts), do: Enum.any?([:schedule, :opening], &Keyword.has_key?(opts, &1))

  # A turn runs or waits here, or is owed to what the thread's program
  # began. What the program merely left running is no turn.
  defp at_work?(%{queue: [], pages: [], program: program} = state),
    do: busy?(state) or match?(%{woke: woke} when woke != false, program)

  defp at_work?(_state), do: true

  # A `client_id` that already opened a turn is offered as that turn's
  # opener again, never as a steer of it or a turn behind it: the tape
  # answers the identity it accepted, while the turn runs or after.
  defp opened_before?(state, ctx, opts) do
    case Keyword.get(opts, :client_id) do
      client_id when is_binary(client_id) ->
        match?(
          {:ok, %{message: %{id: id}, turn: %{message_id: id}}},
          Tape.accepted(ctx, state.id, client_id)
        )

      _ ->
        false
    end
  end

  defp steer?(%{live: %{} = live}, ctx, name, opts), do: steer?(live, send_of(ctx, name, opts))

  # A turn paused on an uncertain call goes on at its sender's next line,
  # which acknowledges it (`acknowledge/2`); a line the server writes never
  # acknowledges one, so it is a turn of its own behind it.
  defp steer?(%{live: nil, paused: %{} = paused}, ctx, name, opts) do
    not servers?(opts) and steer?(paused, send_of(ctx, name, opts))
  end

  defp steer?(_state, _ctx, _name, _opts), do: false

  defp send_of(%Context{} = ctx, name, opts) do
    %{
      user_id: ctx.user_id,
      sent_by: Keyword.get(opts, :sent_by, @person),
      agent: name,
      origin: ctx.origin,
      job: job(Keyword.get(opts, :crew), Keyword.get(opts, :room))
    }
  end

  @doc """
  Whether a send steers `turn`, the running or paused turn as the runner
  holds it from its row: the user, sender, agent, origin and job (its
  options and the chat it was asked beside) all match. Each job Aqua
  hands over opens its own turn, and a question asked beside another
  chat, or beside none, is a turn of its own, never part of one bound to
  another chat. A paused or recovered turn uses the same rule.
  """
  @spec steer?(map(), %{
          user_id: String.t(),
          sent_by: String.t(),
          agent: String.t(),
          origin: atom(),
          job: job()
        }) ::
          boolean()
  def steer?(
        %{user_id: user_id, sent_by: sent_by, agent: agent, job: job} = turn,
        %{user_id: user_id, sent_by: sent_by, agent: agent, origin: origin, job: job}
      )
      when is_binary(sent_by) and (sent_by != @aqua or agent == @aqua),
      do: same_origin?(origin, turn)

  def steer?(_turn, _send), do: false

  @typedoc """
  What a turn was asked to work under beyond its agent: the brain options
  a crew request set, and the shared thread its question was asked beside
  (`room`, its id, `Aqua.Tape.asked_beside/1`). Every member is offered
  the same tools on every job (`Aqua.Offered`).
  """
  @type job :: %{options: map(), room: String.t() | nil}

  # The job a send carries, or a turn's row names in its options.
  defp job(crew, room), do: %{options: (crew || %{})[:options] || %{}, room: room_id(room)}

  defp room_id(%{"shared_thread_id" => id}) when is_binary(id), do: id
  defp room_id(_none), do: nil

  defp job_of(%{options: json} = turn) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = options} ->
        %{options: options["brain_options"] || %{}, room: room_id(Tape.asked_beside(turn))}

      _ ->
        job(nil, nil)
    end
  end

  defp job_of(_turn), do: job(nil, nil)

  # Whether a line's admission origin is the one the turn's row records
  # (its wire spelling). A context with no origin drives nothing.
  defp same_origin?(%Context{origin: origin}, turn), do: same_origin?(origin, turn)

  defp same_origin?(origin, %{origin: stored}) when is_binary(stored),
    do: Prima.Origin.origin?(origin) and Prima.Origin.to_wire(origin) == stored

  defp same_origin?(_origin, _turn), do: false

  defp busy?(%{live: nil, paused: nil, held: held}) when map_size(held) == 0, do: false
  defp busy?(_state), do: true

  defp steer(state, ctx, name, text, opts) do
    %{turn_id: turn_id} = state.live || state.paused
    attrs = crew_attrs(%{message: message(ctx, text, opts, name), steer_turn_id: turn_id}, opts)

    case Tape.accept(ctx, state.id, attrs) do
      # A crew member's answer to a request the person's stop ended: a
      # row that joins no turn (`Arca.TurnStorage.accept_message/3`).
      {:ok, %{message: row, turn: nil, replayed: replayed}} ->
        {:reply, {:ok, result(row, nil, replayed, :content)}, touch(state)}

      # A replay answers the turn its first acceptance joined, which may
      # be a turn that has ended since.
      {:ok, %{message: row, turn: turn, replayed: true}} ->
        {:reply, {:ok, result(row, turn.id, true, :steer)}, touch(acknowledge(state, ctx))}

      {:ok, %{message: row, replayed: replayed}} ->
        {:reply, {:ok, result(row, turn_id, replayed, :steer)}, touch(acknowledge(state, ctx))}

      # The turn ended before its end reached this process: the line opens
      # the next turn, queued behind the end.
      {:error, :turn_over} ->
        accept_turn(state, ctx, name, text, opts)

      {:error, :not_owner} ->
        lost(state)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # The acceptance's own transaction found this opening's slot lost: the
  # runner writes nothing more and retires, as at any act once its
  # opening no longer acts.
  defp lost(state),
    do: {:stop, :normal, {:error, :control_plane_lost}, retire_runtime(state)}

  # A turn stopped on a call whose outcome is unknown continues on its
  # sender's next line — the one past the boundary the stop moved, sent
  # under the origin the turn records; a replayed earlier line is not
  # that, and neither is a line of another origin.
  defp acknowledge(
         %{live: nil, paused: %{turn_id: turn_id} = paused} = state,
         ctx
       ) do
    with true <- same_origin?(ctx, paused),
         {:ok, %{status: "paused"} = turn} <- Tape.turn(state.ctx, turn_id),
         true <- Tape.steer_pending?(state.ctx, turn) do
      continue(%{state | paused: nil}, entry_of(paused), :resume)
    else
      _ -> state
    end
  end

  defp acknowledge(state, _ctx), do: state

  defp entry_of(paused),
    do:
      paused
      |> Map.take([:turn_id, :user_id, :sent_by, :agent, :origin, :job, :fence])
      |> Map.put(:ctx, nil)

  defp accept_turn(state, ctx, name, text, opts) do
    attrs =
      %{
        message: message(ctx, text, opts, name),
        turn: %{
          agent: name,
          requested_by: ctx.user_id,
          model: Keyword.get(opts, :model),
          options: options(name, opts)
        }
      }
      |> crew_attrs(opts)
      |> put_present(:opening_id, opts |> Keyword.get(:opening) |> opening_id())

    case Tape.accept(ctx, state.id, attrs) do
      {:ok, %{message: row, turn: turn, replayed: true}} ->
        {:reply, {:ok, result(row, turn && turn.id, true, :turn)}, touch(state)}

      # A crew member's answer to a request the person's stop ended: a
      # row, and no turn (`Arca.TurnStorage.accept_message/3`).
      {:ok, %{message: row, turn: nil}} ->
        {:reply, {:ok, result(row, nil, false, :content)}, touch(state)}

      {:ok, %{message: row, turn: turn}} ->
        state = admitted(%{state | agent: name}, ctx, turn)
        {:reply, {:ok, result(row, turn.id, false, :turn)}, touch(state)}

      {:error, :not_owner} ->
        lost(state)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # A turn accepted for this thread, started now or queued behind the one
  # that runs.
  defp admitted(state, ctx, turn) do
    told = length(state.queue)
    state = %{state | queue: state.queue ++ [entry(ctx, turn)]}
    if busy?(state), do: count_told(state, told), else: start_next(state, told)
  end

  defp count_told(state, told) do
    count = length(state.queue)
    if count != told, do: broadcast(state, :queued, count)
    state
  end

  defp entry(ctx, turn),
    do: %{
      turn_id: turn.id,
      user_id: turn.requested_by,
      sent_by: turn.sent_by,
      job: job_of(turn),
      ctx: ctx,
      agent: turn.agent,
      # What a continuation of this turn resumes under: the origin its
      # row stores, never the context's as it stands later.
      origin: turn.origin,
      # What an end written on its loop's behalf presents.
      fence: turn.fence
    }

  # What a server's line asks before it opens a turn: Aqua's own files
  # seeded, as a send's turn asks (`admit_turn/5`). A step that runs a
  # reagent meets the worker when it runs, and fails as that step.
  defp line_admitted(ctx) do
    if Aqua.Files.Seed.ensure(ctx) == :ok, do: :ok, else: {:error, :not_provisioned}
  end

  # A person's line is theirs; anything an agent sends is the agent's; a
  # schedule's line or run's end, sent for its person, and any other the server writes
  # for them (`servers?/1`) are in the server's voice.
  defp message(ctx, text, opts, addressee) do
    sent_by = Keyword.get(opts, :sent_by, Admission.person())
    reply = Keyword.get(opts, :reply)

    %{
      author: author(ctx, sent_by, opts),
      sent_by: sent_by,
      addressee: addressee,
      reply_to: reply && reply.request.id,
      outcome: reply && reply.outcome,
      content: text,
      id: Keyword.get(opts, :id),
      client_id: Keyword.get(opts, :client_id),
      payload: payload(opts)
    }
  end

  defp author(ctx, sent_by, opts) do
    cond do
      Enum.any?([:schedule, :schedule_end], &Keyword.has_key?(opts, &1)) or servers?(opts) ->
        Prima.Author.system()

      sent_by == Admission.person() ->
        ctx.user_id

      true ->
        Prima.Author.agent()
    end
  end

  # A line the server writes: a canvas's message or a page's nudge, which
  # it sends as the person. Each is one the acceptance judges (`if batch`,
  # `if nudge`), so the voice and their check go together.
  defp servers?(opts),
    do: Enum.any?([:batch, :nudge], &(Keyword.get(opts, &1) not in [nil, false]))

  defp payload(opts) do
    attachments =
      case Keyword.get(opts, :attachments, []) do
        [] -> %{}
        refs -> %{"attachments" => refs}
      end

    zone = Keyword.get(opts, :time_zone)
    written = if Aqua.Day.zone?(zone), do: %{"time_zone" => zone}, else: %{}

    case attachments |> Map.merge(written) |> Map.merge(Keyword.get(opts, :payload, %{})) do
      empty when map_size(empty) == 0 -> nil
      payload -> payload
    end
  end

  # What a delivery adds to an acceptance: the reply address of the turn a
  # delivered request opens, the requests a reply answers, the consumer's
  # receipt or its job's claim, and the canvas acts a canvas's message
  # tells.
  defp crew_attrs(attrs, opts) do
    attrs
    |> put_present(:standing, Keyword.get(opts, :standing))
    |> put_present(:receipt, Keyword.get(opts, :receipt))
    |> put_present(:schedule_end, Keyword.get(opts, :schedule_end))
    |> put_present(:claim, Keyword.get(opts, :claim))
    |> put_present(:answers, opts |> Keyword.get(:reply) |> answers())
    |> put_present(:reply_address, opts |> Keyword.get(:request) |> reply_address())
    |> put_present(:batch, Keyword.get(opts, :batch))
    |> put_present(:nudge, Keyword.get(opts, :nudge))
  end

  defp answers(%{answers: [_ | _] = ids}), do: ids
  defp answers(_reply), do: nil

  defp reply_address(%{id: request_id, thread_id: room}),
    do: %{asking_thread_id: room, request_id: request_id}

  defp reply_address(_request), do: nil

  defp opening_id(%{id: id}), do: id
  defp opening_id(nil), do: nil

  defp put_present(attrs, _key, nil), do: attrs
  defp put_present(attrs, key, value), do: Map.put(attrs, key, value)

  # The turn's options: its agent, the shared thread its question was asked
  # beside, and for a delivered request the brain options it sets.
  defp options(name, opts) do
    crew = Keyword.get(opts, :crew, %{})

    %{
      "agent" => name,
      "room" => Keyword.get(opts, :room),
      "brain_options" => Map.get(crew, :options),
      "schedule" => Keyword.get(opts, :schedule)
    }
    |> Aqua.AgentConfig.stringify_deep()
    |> Map.reject(fn {_k, v} -> is_nil(v) or v == %{} end)
  end

  defp result(row, turn_id, replayed?, admitted) do
    %{
      accepted: true,
      message_id: row.id,
      seq: row.seq,
      turn_id: turn_id,
      replayed: replayed?,
      admitted: admitted
    }
  end

  # ---------------------------------------------------------------------------
  # Running the loop
  # ---------------------------------------------------------------------------

  defp start(state, %{turn_id: turn_id, ctx: ctx} = entry) do
    runner = self()
    brain = &safe_call(runner, {:brain, &1})
    run(state, entry, fn -> Aqua.Loop.run(ctx: ctx, turn_id: turn_id, brain: brain) end)
  end

  # The door a turn continued from its rows comes in by (`Prima.Via`): a
  # schedule's when its stored origin is a schedule's, else Aqua's own.
  defp door("schedule"), do: :schedule
  defp door(_origin), do: :assistant

  # A turn continued from its rows runs as its sender under the origin its
  # row stores. A row whose stored origin is outside the vocabulary is
  # cancelled with that reason: it is never resumed under an origin guessed
  # from the sender.
  defp continue(state, %{turn_id: turn_id} = entry, mode) do
    case continuing(state, entry.user_id, entry.origin) do
      {:ok, actor} ->
        run(state, %{entry | ctx: actor}, fn ->
          Aqua.Loop.run_nested(ctx: actor, turn_id: turn_id, mode: mode)
        end)

      {:error, :no_origin} ->
        state
        |> end_turn(entry, "cancelled", unresumable(:no_origin), :recovery)
        |> start_next()

      {:error, reason} ->
        state
        |> end_turn(entry, "uncertain", unresumable(reason))
        |> start_next()
    end
  end

  # Why a turn cannot continue from its rows.
  defp unresumable(:no_origin),
    do: "the turn's stored origin is outside the vocabulary, nothing to resume under (no_origin)"

  defp unresumable(reason), do: "the athanor is no longer the sender's (#{reason})"

  # Viewers hear the turn start before the loop can announce anything of it.
  # The loop is a worker of this process: it, and every worker under it,
  # is killed when the runner ends.
  defp run(state, entry, fun) do
    broadcast(state, :turn_starting, entry.user_id)
    broadcast(state, :turn_started, entry.turn_id)
    task = Aqua.Loop.Worker.async(fun)

    state = %{
      state
      | live: Map.merge(entry, %{task: task}),
        paused: nil,
        usage: %{input: 0, output: 0},
        partials: Aqua.Loop.Stream.new()
    }

    touch(state)
  end

  # What waits here goes first, and its turn takes all its program holds. With
  # nothing waiting, what the program began that no turn has had is given one,
  # once: a turn that did not take it leaves it to nobody. The count of the
  # queued, `told` last, goes out after the next turn has started, so a viewer
  # never hears a moment with no turn running and none queued between the two.
  defp start_next(state, told \\ nil) do
    told = told || length(state.queue)

    case state |> answer_ended() |> reread() |> settled() do
      %{queue: [], pages: [], program: %{woke: true}} = state -> open_begun(state)
      %{queue: [], pages: [], program: %{woke: :given}} = state -> dropped(state, :exited)
      state -> next(state)
    end
    |> count_told(told)
  end

  defp next(%{queue: [], pages: []} = state), do: touch(state)

  # The call is still waiting when the ended turn's calls are answered,
  # so that end does not answer it.
  defp next(%{queue: [], pages: [call | pages]} = state) do
    case open_call(%{state | pages: pages}, call) do
      {:ok, state} -> touch(state)
      {:error, reason, state} -> state |> refuse_call(call, reason) |> start_next()
    end
  end

  defp next(%{queue: [entry | rest]} = state) do
    state = %{state | queue: rest}

    cond do
      not Users.own_athanor?(state.instance, entry.user_id, state.athanor_id) ->
        state
        |> end_turn(
          entry,
          "cancelled",
          "the athanor is no longer the sender's",
          :recovery
        )
        |> start_next()

      # Queued from its row by a recovery: it runs as its sender's continuation.
      is_nil(entry.ctx) ->
        recovered_start(state, entry)

      true ->
        start(state, entry)
    end
  end

  # ---------------------------------------------------------------------------
  # What the loop answers
  # ---------------------------------------------------------------------------

  @impl true
  def handle_info(message, state) do
    if acting(state) == :ok do
      handle_owned_info(message, state)
    else
      # Stop local work without aborting or settling its durable turn. The
      # owning boot recovers those rows; process exit retires subscriptions,
      # held monitors and timers addressed to this runner.
      {:stop, :normal, retire_runtime(state)}
    end
  end

  defp handle_owned_info(
         {ref, result},
         %{live: %{task: %Aqua.Loop.Worker.Handle{ref: ref}}} = state
       ) do
    Process.demonitor(ref, [:flush])

    case Aqua.Loop.Worker.stop(state.live.task.pid) do
      :ok -> returned(state, result)
      {:error, _} -> {:stop, :normal, retire_runtime(state)}
    end
  end

  defp handle_owned_info(
         {:DOWN, ref, :process, _pid, reason},
         %{live: %{task: %Aqua.Loop.Worker.Handle{ref: ref}}} = state
       ) do
    case Aqua.Loop.Worker.stop(state.live.task.pid) do
      :ok -> crashed(state, reason)
      {:error, _} -> {:stop, :normal, retire_runtime(state)}
    end
  end

  defp handle_owned_info(
         {:DOWN, watch, :process, _pid, _reason},
         %{program: %{watch: watch, brain: brain}} = state
       ),
       do: handle_owned_info({Opus.Brain, brain, {:ended, :exited}}, state)

  # The browser that holds a page's call is gone: the call's request
  # ended. The process that held a turn is gone: the turn is recovered now.
  defp handle_owned_info({:DOWN, ref, :process, _pid, _reason} = msg, state) do
    with nil <- Enum.find(state.answering, &match?({_request, %{monitor: ^ref}}, &1)),
         nil <- Enum.find(state.held, fn {_turn_id, held} -> match?(%{ref: ^ref}, held) end) do
      Prima.LoggerContext.unexpected(__MODULE__, msg)
      {:noreply, state}
    else
      {request, %{monitor: ^ref}} ->
        {:noreply, ended_call(state, request)}

      {turn_id, %{pid: holder}} ->
        case Aqua.Loop.Worker.stop(holder) do
          :ok -> {:noreply, recover_held(state, turn_id)}
          {:error, _} -> {:stop, :normal, retire_runtime(state)}
        end
    end
  end

  defp handle_owned_info(%ThreadEvent{kind: :usage, data: usage}, state),
    do: {:noreply, %{state | usage: usage}}

  defp handle_owned_info(
         %ThreadEvent{kind: :tool_activity, data: %{turn_id: turn_id} = update},
         %{live: %{turn_id: turn_id}} = state
       ),
       do: {:noreply, %{state | partials: Aqua.Loop.Stream.put_activity(state.partials, update)}}

  # The loop announces its fence as it starts: a page's call waiting here
  # becomes a step now.
  defp handle_owned_info(
         %ThreadEvent{kind: :turn_fence, data: %{turn_id: turn_id, fence: fence}},
         %{live: %{turn_id: turn_id}} = state
       ),
       do:
         {:noreply, propose(%{state | partials: Aqua.Loop.Stream.advance(state.partials, fence)})}

  defp handle_owned_info(
         %ThreadEvent{kind: :delta_abandoned, data: %{turn_id: turn_id} = marker},
         %{live: %{turn_id: turn_id}} = state
       ),
       do: {:noreply, %{state | partials: Aqua.Loop.Stream.abandoned(state.partials, marker)}}

  defp handle_owned_info(
         %ThreadEvent{kind: :delta, data: %{turn_id: turn_id} = delta},
         %{live: %{turn_id: turn_id}} = state
       ),
       do: {:noreply, %{state | partials: Aqua.Loop.Stream.add(state.partials, delta)}}

  defp handle_owned_info(%ThreadEvent{kind: :message, data: %{kind: "page_result"} = row}, state),
    do: {:noreply, answer(state, row)}

  defp handle_owned_info(%Cyfr.Bus.ExecutionEvent{execution_id: id} = live, state) do
    case hearing(state, id) do
      {request, held} ->
        {:noreply, hand_event(state, request, held, Cyfr.Bus.ExecutionEvent.event(live))}

      nil ->
        {:noreply, state}
    end
  end

  defp handle_owned_info(%ThreadEvent{kind: :message, data: row}, state) do
    told(state)
    {:noreply, %{state | partials: Aqua.Loop.Stream.landed(state.partials, row)}}
  end

  defp handle_owned_info(%ThreadEvent{kind: :turn_finished}, state) do
    case ended_elsewhere(state) do
      {:gone, state} -> {:stop, :normal, state}
      {:stopped, state} -> {:noreply, start_next(state)}
      {:kept, state} -> {:noreply, state}
    end
  end

  defp handle_owned_info(%ThreadEvent{}, state), do: {:noreply, state}

  defp handle_owned_info({:recover, turn_id}, %{held: held} = state)
       when is_map_key(held, turn_id) and :erlang.map_get(turn_id, held) == nil,
       do: {:noreply, recover_held(state, turn_id)}

  defp handle_owned_info({:recover, _turn_id}, state), do: {:noreply, state}

  # The athanor changed: an archive ends the runner, its turns cut.
  defp handle_owned_info(%Notify{kind: :athanor_changed}, state) do
    case Athanors.get(state.instance, state.athanor_id) do
      {:ok, %{status: "archived"}} ->
        with {:ok, cut} <- cancel_work(state, "the athanor was archived", :person),
             do: end_program(cut, :archived)

        {:stop, :normal, retire_runtime(state)}

      _ ->
        {:noreply, state}
    end
  end

  defp handle_owned_info(%Notify{}, state), do: {:noreply, state}
  defp handle_owned_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # The thread's program, as its holder tells of it (`Opus.Brain`, "Waiting"):
  # what is said while a turn is on is acted on after it.
  defp handle_owned_info({Opus.Brain, brain, word}, state) do
    state = heard(state, brain, word)
    {:noreply, if(busy?(state), do: state, else: start_next(state))}
  end

  defp handle_owned_info(:quiesce, state), do: {:stop, :normal, retire_runtime(state)}

  # A runner stays while its thread's program does, which it shows and stops.
  defp handle_owned_info(:idle, %{program: %{}} = state), do: {:noreply, touch(state)}

  defp handle_owned_info(:idle, %{live: nil, paused: nil, queue: [], held: held} = state)
       when map_size(held) == 0,
       do: {:stop, :normal, state}

  # A turn paused on an unknown outcome waits for its sender's line alone:
  # with nothing else here, the runner stops and its ticket goes back, and
  # that line starts a runner that recovers the turn from its rows.
  defp handle_owned_info(
         :idle,
         %{
           live: nil,
           paused: %{},
           queue: [],
           held: held,
           pages: [],
           answering: answering
         } = state
       )
       when map_size(held) == 0 and map_size(answering) == 0,
       do: {:stop, :normal, state}

  defp handle_owned_info(:idle, state), do: {:noreply, touch(state)}

  defp handle_owned_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  defp retry_timer(timer, state) do
    Process.send_after(self(), timer, @resume_retry_ms)
    state
  end

  # A turn's end that could not be written, by its loop or here for the
  # refusal it answered, is settled as a loop's that died.
  defp returned(state, {:unwritten, _result}), do: unwritten(state)

  defp returned(%{live: live} = state, {:error, reason} = refused) when reason != :held do
    Logger.warning("[Aqua.Runner] turn #{live.turn_id} did not run: #{inspect(reason)}")

    case write_end(state, live, "failed", describe(reason), nil, Aqua.Loop.unrun_line(reason)) do
      :ok -> {:noreply, after_loop(state, refused)}
      {:error, _unwritten} -> unwritten(state)
    end
  end

  defp returned(state, result), do: {:noreply, after_loop(state, result)}

  defp unwritten(%{live: live} = state),
    do: died(state, Tape.turn(state.ctx, live.turn_id), @unwritten, "uncertain")

  defp after_loop(%{live: live} = state, result) do
    state = recount(%{state | live: nil})

    case result do
      {:paused, :uncertain} ->
        state = %{state | paused: Map.drop(live, [:ctx, :task, :over])}
        broadcast(state, :turn_paused, %{turn_id: live.turn_id})
        settle_paused(state)

      {:error, :held} ->
        hold_back(state, live.turn_id)

      _ended ->
        start_next(state)
    end
  end

  # The loop died without answering. A turn the rows already show paused
  # committed its stop before the process went: it is picked up as
  # paused and its local cleanup finished here. Otherwise what it left
  # is settled from the rows, the turn ended cancelled when a cancel
  # asked for it and uncertain otherwise. The turn's slot went with the
  # process.
  defp crashed(%{live: live} = state, reason) do
    Logger.warning(
      "[Aqua.Runner] turn #{live.turn_id} stopped without an answer: " <>
        Prima.LogFilter.inspect_reason(reason)
    )

    case Tape.turn(state.ctx, live.turn_id) do
      {:ok, %{status: "paused"} = turn} ->
        paused = %{Map.drop(live, [:ctx, :task, :over]) | origin: turn.origin}
        state = %{state | live: nil, paused: paused}
        broadcast(state, :turn_paused, %{turn_id: live.turn_id})
        {:noreply, settle_paused(state)}

      read ->
        status = if match?({:cancel_requested, _}, reason), do: "cancelled", else: "uncertain"
        died(state, read, describe(reason), status)
    end
  end

  # Ended under the fence the loop acquired, not the one just read. When
  # that is not written the runner stops and starts nothing behind it.
  defp died(%{live: live} = state, read, reason, status) do
    cancelled =
      with {:ok, turn} <- read,
           do: cancel_turn(state, %{turn | fence: live.fence}, reason, status)

    case cancelled do
      :ok -> {:noreply, state |> retire_turn(live.turn_id) |> start_next()}
      {:error, _reason} -> {:stop, :normal, retire_runtime(state)}
    end
  end

  # A turn ended, by its own loop (`after_loop/2`) or by a stop, a cancel
  # or a crash (`retire_turn/2`): what the latest turn used is told as the
  # rows store it, which a program that counted nothing leaves unknown,
  # never zero. The loop's own counts reached this process before its end
  # did (both sent from the loop's process), so only a usage they did not
  # tell is told again.
  defp recount(state) do
    usage = Tape.usage(state.ctx, state.id)
    if usage != state.usage, do: broadcast(state, :usage, usage)
    %{state | usage: usage}
  end

  # A paused turn, stopped on a call whose outcome is unknown, waits for
  # its sender's next line, unless one is already on the tape past the
  # stop.
  defp settle_paused(%{paused: %{turn_id: turn_id} = paused} = state) do
    case Tape.turn(state.ctx, turn_id) do
      {:ok, %{status: "paused"} = turn} ->
        if Tape.steer_pending?(state.ctx, turn),
          do: continue(%{state | paused: nil}, entry_of(paused), :resume),
          else: touch(state)

      _ ->
        # Ended meanwhile (a failed pin, a stop): nothing to continue.
        start_next(%{state | paused: nil})
    end
  end

  # ---------------------------------------------------------------------------
  # Cutting turns short
  # ---------------------------------------------------------------------------

  # A workspace thread's or a crew member's thread's work stopped in
  # storage first, all of it at once (`Aqua.Tape.stop_work/2`); then what
  # this runner holds of it, and a page's calls queued here, which the
  # stop refuses, and the descendants its turns' ends settled. Whatever came of
  # that, the answer names the turns the store ended in the crew threads under
  # it, which the caller stops (`stop_cancelled/2`).
  defp stop_work(state, ctx) do
    case Tape.stop_work(ctx, state.id) do
      {:ok, %{cancelled: cancelled}} ->
        {own, elsewhere} = Enum.split_with(cancelled, &(&1.thread_id == state.id))

        case stop_entries(state, own) |> settled_after(state.instance, own) do
          {:ok, stopped} ->
            stopped |> drop_pages(Tape.stopped()) |> stop_program(elsewhere)

          # A runtime that could not stop what it held retires.
          {:error, reason, held} ->
            {:stop, :normal, {{:error, reason}, elsewhere}, retire_runtime(held)}
        end

      # So does one whose opening lost its slot while the stop ran, which wrote
      # none of it; any other stop storage refused leaves the runner as it was.
      {:error, :not_owner} ->
        lost(state)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # What the thread's program has running goes last: its turns' stop refused, it
  # is as it was; its own refused, it runs on and the Stop is pressed again.
  defp stop_program(state, elsewhere) do
    case end_program(state, :stopped) do
      {:ok, over} -> {:reply, {:ok, elsewhere}, over}
      {:error, reason, state} -> {:reply, {{:error, reason}, elsewhere}, state}
    end
  end

  defp settled_after(stopped, instance, entries) do
    ends_settled(instance, entries)
    stopped
  end

  defp stop_entries(state, entries) do
    Enum.reduce_while(entries, {:ok, state}, fn %{turn_id: id, steps: steps}, {:ok, state} ->
      case stop_ended(state, id, steps) do
        :ok -> {:cont, {:ok, retire_turn(state, id)}}
        {:error, reason} -> {:halt, {:error, reason, state}}
      end
    end)
  end

  # The turns this runner holds that another writer ended, stopped here
  # as `stop_cancelled/2` stops them: each the store reads ended, or
  # gone with its thread, whose end this runner did not write. The
  # running turn's own loop ends it under the fence it announced, and its
  # result retires it, so the running turn is another's only when the
  # store's fence passed the loop's; a paused or queued turn this runner
  # ends it retires in the handler that ends it, before any announcement
  # of the end reaches it. Answers whether the thread is gone, and
  # whether anything was stopped.
  defp ended_elsewhere(state) do
    stopped =
      Enum.reduce(open_turns(state), state, fn id, state ->
        case Tape.turn(state.ctx, id) do
          {:ok, turn} ->
            if another_end?(state, turn),
              do: stop_another(state, turn),
              else: heard_end(state, turn)

          {:error, :not_found} ->
            stop_another(state, %{id: id, steps: []})

          {:error, _unread} ->
            state
        end
      end)

    cond do
      match?({:error, :not_found}, Tape.thread(stopped.ctx, stopped.id)) -> {:gone, stopped}
      open_turns(stopped) == open_turns(state) -> {:kept, stopped}
      true -> {:stopped, stopped}
    end
  end

  # The running turn's own end, told before its loop returns: kept, for a
  # viewer who joins before it has (`joined/3`).
  defp heard_end(%{live: %{turn_id: id}} = state, %{id: id} = turn),
    do: if(Tape.terminal?(turn), do: put_in(state.live[:over], true), else: state)

  defp heard_end(state, _turn), do: state

  # A stop, a deletion or an archive ends a turn `cancelled`, under a
  # raised fence. The running turn's own loop ends it any other way,
  # before or after announcing its fence: it halts cancelled only on a
  # fence that moved, under which its end never lands. A held turn's
  # holder may end it too, and its exit retires it here.
  defp another_end?(state, turn) do
    cond do
      not Tape.terminal?(turn) -> false
      live?(state, turn.id) -> turn.status == "cancelled" and fence_passed?(state, turn)
      Map.has_key?(state.held, turn.id) -> turn.status == "cancelled"
      true -> true
    end
  end

  defp live?(%{live: %{turn_id: id}}, id), do: true
  defp live?(_state, _id), do: false

  # The loop announces its fence as it starts; a cancel before any
  # announcement is another writer's.
  defp fence_passed?(%{partials: %{fence: fence}}, turn) when is_integer(fence),
    do: turn.fence > fence

  defp fence_passed?(_state, _turn), do: true

  # What the runner holds of a turn the store ended: its loop and every
  # worker under it, then the child execution and catalog handler of each
  # step the end cancel-marked; a turn gone with its thread has no steps
  # left to read.
  defp stop_another(state, %{steps: []} = gone) do
    case stop_ended(state, gone.id, []) do
      :ok -> retire_turn(state, gone.id)
      {:error, _reason} -> state
    end
  end

  defp stop_another(state, turn) do
    with {:ok, steps} <- Tape.steps(state.ctx, turn),
         :ok <- stop_ended(state, turn.id, Enum.filter(steps, & &1.cancel_requested_at)) do
      retire_turn(state, turn.id)
    else
      _not_stopped -> state
    end
  end

  # The target set belongs to this handler invocation. Retire each local
  # entry only after its durable cancellation succeeds; a later send is
  # processed after this call and opens new work. `by` is who cancelled
  # the turns, which their end names (`Arca.TurnStorage.finish/4`); `said`
  # what each one's aborted mark says beside the reason
  # (`Aqua.Tape.aborted_line/2`).
  defp cancel_work(state, reason, by, said \\ %{}) do
    Enum.reduce_while(Enum.uniq(open_turns(state)), {:ok, state}, fn id, {:ok, state} ->
      cancelled =
        with :ok <- acting(state),
             {:ok, turn} <- Tape.turn(state.ctx, id),
             do: cancel_turn(state, turn, reason, "cancelled", by, said)

      case cancelled do
        :ok -> {:cont, {:ok, retire_turn(state, id)}}
        {:error, error} -> {:halt, {:error, error, state}}
      end
    end)
    |> case do
      {:ok, state} -> {:ok, drop_pages(state, reason)}
      error -> error
    end
  end

  defp cancel_turn(state, %{id: id} = turn, reason, status, by \\ nil, said \\ %{}) do
    if Tape.terminal?(turn) do
      with {:ok, steps} <- Tape.steps(state.ctx, turn),
           do: stop_ended(state, id, Enum.filter(steps, & &1.cancel_requested_at))
    else
      with {:ok, aborted} <-
             Aqua.Loop.abort(
               state.ctx,
               turn,
               reason,
               fn -> Aqua.Loop.Worker.stop(local_holder(state, id)) end,
               state.instance.activation
             ),
           :ok <- acting(state),
           {:ok, _} <- Tape.finish(state.ctx, aborted, status, aborted_end(reason, by, said)) do
        :ok
      else
        {:error, :not_open} -> terminal_target(state, id)
        error -> error
      end
    end
  end

  defp ended(reason, nil), do: %{error: reason}
  defp ended(reason, by), do: %{error: reason, ended_by: by}

  # The end of an aborted turn, which writes its aborted mark: the line
  # that says why it ended, in the end's own transaction.
  defp aborted_end(reason, by, said),
    do: Map.put(ended(reason, by), :line, Tape.aborted_line(reason, said))

  # A turn whose end storage has written, by a cancellation of its thread
  # or a concurrent completion: its loop and every worker under it, then
  # the child execution and catalog handler of each step it had dispatched
  # and storage cancel-marked.
  defp stop_ended(state, id, steps) do
    Aqua.Loop.abort_ended(state.ctx, id, steps, fn ->
      Aqua.Loop.Worker.stop(local_holder(state, id))
    end)
  end

  # A concurrent ordinary completion is already settled. A fence loss is
  # never handled here and never followed by a write under a reread fence.
  defp terminal_target(state, id) do
    case Tape.turn(state.ctx, id) do
      {:ok, turn} ->
        if Tape.terminal?(turn), do: :ok, else: {:error, :not_open}

      error ->
        error
    end
  end

  # Every turn this runner answers for: the running and the paused one, those
  # another process on this boot holds, and the queued. A stop cancels each
  # (`cancel_work/3`); a viewer offers Stop while any is (`public_state/1`).
  defp open_turns(state) do
    Enum.flat_map([state.live, state.paused], fn
      nil -> []
      entry -> [entry.turn_id]
    end) ++ Map.keys(state.held) ++ Enum.map(state.queue, & &1.turn_id)
  end

  defp local_holder(%{live: %{turn_id: id, task: task}}, id), do: task.pid
  defp local_holder(state, id), do: get_in(state.held, [id, :pid])

  defp retire_turn(state, id) do
    if match?(%{turn_id: ^id}, state.live), do: Aqua.Loop.Worker.forget(state.live.task)

    if held = state.held[id], do: Process.demonitor(held.ref, [:flush])

    state = %{
      state
      | live: if(match?(%{turn_id: ^id}, state.live), do: nil, else: state.live),
        paused: if(match?(%{turn_id: ^id}, state.paused), do: nil, else: state.paused),
        held: Map.delete(state.held, id),
        queue: Enum.reject(state.queue, &(&1.turn_id == id))
    }

    broadcast(state, :queued, length(state.queue))
    state |> recount() |> touch()
  end

  defp retire_runtime(state) do
    if state.live, do: Aqua.Loop.Worker.stop(state.live.task.pid)
    state
  end

  # `by` names who cancelled it: `:recovery` for a turn the server can
  # neither resume nor start for its sender, which its workspace thread
  # reads as an error.
  defp end_turn(state, entry, status, error, by \\ nil) do
    _ = write_end(state, entry, status, error, by)
    touch(state)
  end

  # The entry's fence is the loop's: only a take raises one, and a turn
  # taken since is its taker's to end. `line` is the line that says why
  # it ended, which the end writes (`Aqua.Loop.unrun_line/1`), or nil.
  defp write_end(state, %{turn_id: id, fence: fence}, status, error, by, line \\ nil) do
    turn = %{id: id, thread_id: state.id, fence: fence}

    case Tape.finish(state.ctx, turn, status, Map.put(ended(error, by), :line, line)) do
      {:error, reason} when reason not in @taken ->
        Logger.warning("[Aqua.Runner] turn #{id} not ended: #{inspect(reason)}")
        {:error, reason}

      _ended_or_anothers ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Recovery
  # ---------------------------------------------------------------------------

  defp recover(state) do
    # What a program had running ended with the runner that kept it.
    with {:ok, state} <- said_over(state, :restarted),
         {:ok, actions} <- RecoveryTable.plan(state.ctx, state.id) do
      {:ok, Enum.reduce(actions, state, &recover_one/2)}
    end
  end

  # ---------------------------------------------------------------------------
  # What the thread's program goes on with between two turns
  # ---------------------------------------------------------------------------

  # A thread has one program at a time: a word is its own, or the next one's
  # once it ended, which is said first. What a turn was opened for stays given
  # to it until the program says it was taken.
  defp heard(%{program: nil} = state, {pid, _ref} = brain, {:standing, standing}) do
    program = Map.merge(standing, %{brain: brain, watch: Process.monitor(pid), ended: nil})
    %{state | program: program}
  end

  defp heard(%{program: %{brain: brain} = program} = state, brain, {:standing, standing}) do
    given? = program.woke == :given and standing.woke
    program = Map.merge(program, standing)
    %{state | program: if(given?, do: %{program | woke: :given}, else: program)}
  end

  defp heard(%{program: %{ended: why}} = state, brain, {:standing, _} = word) when why != nil,
    do: state |> settled() |> heard(brain, word)

  defp heard(%{program: %{brain: brain} = program} = state, brain, {:ended, why}) do
    Process.demonitor(program.watch, [:flush])
    %{state | program: %{program | ended: why}}
  end

  defp heard(state, _another, _word), do: state

  # An answer keeps what ran as its turn went idle, which may be neither what was
  # shown before it nor what runs now.
  defp reread(state) do
    with %{} <- state.program,
         {:ok, thread} <- Tape.thread(state.ctx, state.id) do
      shown(state, Tape.behind(thread))
    else
      _none_or_unread -> state
    end
  end

  # What it has running is kept with the thread and shown to its viewers, and
  # the thread says how it ended. What cannot be saved leaves the thread saying
  # what is not so: the runner ends, and the next start's recovery says it.
  defp settled(%{program: %{ended: nil, on: on}} = state) when on != state.behind,
    do: state |> kept(on) |> saved!()

  defp settled(%{program: %{ended: why}} = state) when why != nil,
    do: %{saved!(said_over(state, why)) | program: nil}

  defp settled(state), do: state

  defp saved!({:ok, state}), do: state
  defp saved!({:error, _unsaved, state}), do: throw({:stop, :normal, retire_runtime(state)})

  defp kept(state, on, line \\ fn _kept -> nil end) do
    case Tape.keep_behind(state.ctx, state.id, on, line) do
      :ok ->
        {:ok, shown(state, on)}

      {:error, reason} ->
        Logger.warning("[Aqua.Runner] what ran in the background: #{inspect(reason)}")
        {:error, :background_unsaved, state}
    end
  end

  defp shown(state, on) do
    if on != state.behind, do: broadcast(state, :background, on)
    %{state | behind: on}
  end

  # The end of what the program said it has running, or with none of what is
  # kept, is written with its line. What a turn was opened for is that turn's.
  defp said_over(%{program: nil, behind: []} = state, _why), do: {:ok, state}

  defp said_over(%{program: program} = state, why) do
    begun? = match?(%{woke: true}, program)
    kept(state, [], &behind_line(if(program, do: program.on, else: &1), begun?, why))
  end

  # The one way to end the thread's program: what its holder has sent so far is
  # taken in, its end is written, then it is closed, and what it still says is
  # nobody's. An end that cannot be saved ends nothing.
  defp end_program(state, why) do
    with {:ok, state} <- state |> caught_up() |> said_over(why) do
      with %{brain: brain, watch: watch} <- state.program do
        Opus.Brain.close(brain)
        Process.demonitor(watch, [:flush])
      end

      {:ok, %{caught_up(state) | program: nil}}
    end
  end

  defp caught_up(state) do
    receive do
      {Opus.Brain, brain, word} -> state |> heard(brain, word) |> caught_up()
    after
      0 -> state
    end
  end

  defp dropped(state, why), do: state |> end_program(why) |> saved!() |> next()

  # A turn of what the program began by itself: of its holder's three
  # (`Opus.Brain`, "Waiting"), on the brain and with the options of the last
  # turn there. The holder gives it what was begun (`Opus.Brain.open/2`).
  defp open_begun(%{program: program} = state) do
    with {:ok, last} <- Tape.turn(state.ctx, program.turn),
         {:ok, actor} <- continuing(state, last.requested_by, program.origin),
         :ok <- line_admitted(actor),
         message = %{kind: "woke", content: "#{last.agent} went on by itself."},
         own = %{sent_by: last.sent_by, program: last.program},
         attrs = put_present(%{standing: true}, :reply_address, program.request),
         {:ok, %{turn: turn}} <- accept_from(state, actor, last, message, own, attrs) do
      start(%{state | program: %{program | woke: :given}}, entry(actor, turn))
    else
      {:error, reason} -> dropped(state, {:refused, reason})
    end
  end

  defp continuing(state, user_id, origin),
    do:
      Sanctum.Tenancy.continuation(
        state.instance,
        user_id,
        state.athanor_id,
        origin,
        door(origin)
      )

  # What the thread says of that end, once: why, and what ran.
  defp behind_line([], false, _why), do: nil

  defp behind_line([], true, why),
    do: "What the program went on with by itself #{ended_as(why)} before it said anything."

  defp behind_line(on, _begun?, why),
    do: "What still ran in the background #{ended_as(why)}: #{Enum.join(on, ", ")}."

  defp ended_as(:stopped), do: "was stopped"
  defp ended_as(:outlasted), do: "was stopped after four hours without a word"
  defp ended_as(:restarted), do: "ended with a restart"
  defp ended_as(:another_brain), do: "ended as another brain took the thread over"

  defp ended_as(why) when why in [:changed, :row_changed],
    do: "ended as the program's sign-in or settings changed"

  defp ended_as({:ended_by, _cause}), do: "ended as the memory ran out"
  defp ended_as({:refused, reason}), do: "ended (#{describe(reason)})"
  defp ended_as(_ended), do: "ended with the program"

  defp recover_one(action, state) do
    case orphaned(action, state) do
      {:skip, state} -> state
      state -> recovered(action, state)
    end
  end

  # What a predecessor runner held of a page's calls died with it.
  defp orphaned({:queue, turn}, state) do
    if opened_on_call?(state, turn),
      do:
        {:skip, end_turn(state, %{turn_id: turn.id, fence: turn.fence}, "cancelled", @orphaned)},
      else: state
  end

  defp orphaned({mode, turn}, state) when mode in [:wait, :continue, :adopt] do
    with {:ok, steps} <- Tape.steps(state.ctx, turn),
         [_ | _] = ids <-
           for(%{purpose: "page", dispatch_state: "proposed", id: id} <- steps, do: id) do
      _ = Tape.skip_steps(state.ctx, turn, @orphaned, ids)
    end

    state
  end

  defp orphaned(_action, state), do: state

  defp opened_on_call?(state, %{message_id: id}) when is_binary(id),
    do: match?({:ok, %{kind: "page_call"}}, Tape.message(state.ctx, id))

  defp opened_on_call?(_state, _turn), do: false

  defp recovered(action, state) do
    case action do
      {:queue, turn} ->
        recovered_start(state, entry(nil, turn))

      {:wait, turn} ->
        settle_paused(%{state | paused: nil |> entry(turn) |> Map.delete(:ctx)})

      {:continue, turn} ->
        entry = entry(nil, turn)

        if busy?(state),
          do: %{state | queue: state.queue ++ [entry]},
          else: continue(state, entry, :resume)

      {:adopt, turn} ->
        entry = entry(nil, turn)

        if busy?(state),
          do: %{state | queue: state.queue ++ [entry]},
          else: continue(state, entry, :adopt)

      {:held, turn, holder} ->
        %{
          state
          | held: Map.put(state.held, turn.id, %{pid: holder, ref: Process.monitor(holder)})
        }

      {:uncertain, turn, why} ->
        give_up(state, turn, why)
    end
  end

  # A turn recovery cannot continue is aborted from the fence it was read
  # with and ended under the fence the abort raised. A fence that moved in
  # between belongs to whoever moved it, and the turn is left to them.
  defp give_up(state, turn, why) do
    with {:ok, aborted} <-
           Aqua.Loop.abort(state.ctx, turn, why, fn -> :ok end, state.instance.activation),
         {:ok, _ended} <- Tape.finish(state.ctx, aborted, "uncertain", aborted_end(why, nil, %{})) do
      touch(state)
    else
      {:error, reason} ->
        Logger.warning("[Aqua.Runner] turn #{turn.id} not ended: #{inspect(reason)}")
        touch(state)
    end
  end

  # A loop refused a turn another process on this boot holds: the turn
  # waits for that holder like one found at start.
  defp hold_back(state, turn_id) do
    case Aqua.Loop.holder(state.instance, turn_id) do
      nil ->
        recover_held(%{state | held: Map.put(state.held, turn_id, nil)}, turn_id)

      holder ->
        %{
          state
          | held: Map.put(state.held, turn_id, %{pid: holder, ref: Process.monitor(holder)})
        }
    end
  end

  # A held turn whose holder is gone, planned again from its row. When the
  # rows cannot be read, retry later and keep the turns behind it waiting.
  defp recover_held(state, turn_id) do
    state = %{state | held: Map.put(state.held, turn_id, nil)}

    case RecoveryTable.plan_turn(state.ctx, state.id, turn_id) do
      {:ok, actions} ->
        state = %{state | held: Map.delete(state.held, turn_id)}
        state = Enum.reduce(actions, state, &recover_one/2)
        if busy?(state), do: touch(state), else: start_next(state)

      _unreadable ->
        retry_timer({:recover, turn_id}, state)
    end
  end

  # A queued turn recovered from its row runs as its sender's
  # continuation, under the origin its row stores; one that cannot is
  # cancelled with its reason, and the turns behind it go on.
  defp recovered_start(state, entry) do
    if busy?(state) do
      %{state | queue: state.queue ++ [entry]}
    else
      case continuing(state, entry.user_id, entry.origin) do
        {:ok, actor} ->
          start(state, %{entry | ctx: actor})

        {:error, reason} ->
          state
          |> end_turn(entry, "cancelled", unresumable(reason), :recovery)
          |> start_next()
      end
    end
  end

  # ---------------------------------------------------------------------------
  # A page's calls
  # ---------------------------------------------------------------------------

  defp answering(state, call) do
    answering =
      %{user_id: call.user_id, monitor: Process.monitor(call.browser)}
      |> Map.merge(heard(state, call))

    %{state | answering: Map.put(state.answering, call.request, answering)}
  end

  # An invoke whose page hears its run: the run's events are heard from
  # before it is dispatched, so none is missed.
  defp heard(state, %{ev: ev, execution_id: id}) when is_binary(ev) and is_binary(id) do
    :ok = Opus.subscribe_events(id, events_scope(state))
    %{ev: ev, execution_id: id, cursor: {0, 0}}
  end

  defp heard(_state, _call), do: %{}

  defp events_scope(state), do: Prima.Actor.in_athanor(state.instance, state.athanor_id)

  defp unanswering(state, request) do
    case Map.pop(state.answering, request) do
      {nil, _answering} ->
        state

      {%{monitor: monitor} = held, answering} ->
        Process.demonitor(monitor, [:flush])
        unheard(state, held)
        %{state | answering: answering}
    end
  end

  defp unheard(state, %{execution_id: id}), do: Opus.unsubscribe_events(id, events_scope(state))
  defp unheard(_state, _held), do: :ok

  # One event of a run whose page hears it, handed on in the order its
  # run committed it: the next one goes straight out, one already handed
  # on is dropped, and anything else, which a notification overtook, has
  # every event after the cursor read from the store in its place
  # (`Opus.events_since/4`). The cursor is where the page is.
  defp hand_event(state, request, %{cursor: {durable, n} = cursor} = held, event) do
    cond do
      behind?(event, cursor) -> state
      next?(event, durable, n) -> handed(state, request, held, [event])
      true -> handed(state, request, held, since(state, held))
    end
  end

  defp since(state, %{execution_id: id, cursor: cursor}),
    do: Opus.events_since(state.instance, id, cursor, state.athanor_id)

  defp handed(state, request, held, events) do
    held =
      Enum.reduce(events, held, fn event, held ->
        if behind?(event, held.cursor) do
          held
        else
          :ok =
            Opus.Browser.event(
              state.instance,
              state.athanor_id,
              held.user_id,
              request,
              held.ev,
              event
            )

          %{held | cursor: cursor_after(event)}
        end
      end)

    %{state | answering: Map.put(state.answering, request, held)}
  end

  defp behind?(%{durable: d, delta: nil}, {durable, _n}), do: d <= durable

  defp behind?(%{durable: d, delta: delta}, {durable, n}),
    do: d < durable or (d == durable and delta <= n)

  defp next?(%{durable: d, delta: nil}, durable, _n), do: d == durable + 1
  defp next?(%{durable: d, delta: delta}, durable, n), do: d == durable and delta == n + 1

  defp cursor_after(%{durable: d, delta: nil}), do: {d, 0}
  defp cursor_after(%{durable: d, delta: delta}), do: {d, delta}

  # The page's call whose run `id` is.
  defp hearing(state, id) do
    Enum.find(state.answering, fn {_request, held} -> Map.get(held, :execution_id) == id end)
  end

  # A page's call whose request ended, or whose browser is gone: dropped
  # while it waits, its step withdrawn while still proposed.
  defp ended_call(state, request) do
    case Enum.split_with(state.pages, &(&1.request == request)) do
      {[_ended], pages} ->
        unanswering(%{state | pages: pages}, request)

      {[], _pages} ->
        state =
          if Map.has_key?(state.answering, request), do: withdraw(state, request), else: state

        unanswering(state, request)
    end
  end

  # The waiting calls become steps of the running turn, in order, and its
  # loop is told. A turn that is not running takes none, nor one whose
  # loop has not announced its fence yet: they wait. A step is written
  # under the fence the loop announced, never one read since, so a turn
  # another holder took writes none.
  defp propose(%{live: %{turn_id: turn_id}, partials: %{fence: fence}, pages: [_ | _]} = state)
       when is_integer(fence) do
    with {:ok, %{status: "running"} = turn} <- Tape.turn(state.ctx, turn_id) do
      {pages, proposed?, state} = propose_all(state, %{turn | fence: fence}, state.pages, false)

      if proposed?, do: moved(state, turn.id)

      %{state | pages: pages}
    else
      _not_running -> state
    end
  end

  defp propose(state), do: state

  # The thread moved: the loop of every turn this runner runs, waits on or
  # finds held by another process on this boot is told, and says to its
  # harness what it is owed (`Aqua.Loop`).
  defp told(state) do
    for %{turn_id: turn_id} <- [state.live, state.paused],
        is_binary(turn_id),
        do: moved(state, turn_id)

    for {turn_id, _holder} <- state.held, do: moved(state, turn_id)
    :ok
  end

  defp moved(state, turn_id) do
    with pid when is_pid(pid) <- Aqua.Loop.holder(state.instance, turn_id),
         do: send(pid, {:moved, turn_id})
  end

  defp propose_all(state, _turn, [], proposed?), do: {[], proposed?, state}

  defp propose_all(state, turn, [call | rest] = pages, proposed?) do
    proposal = Aqua.PageCalls.proposal(turn, Aqua.PageCalls.row(call))

    case Tape.propose_call(state.ctx, turn, proposal) do
      {:ok, _step} -> propose_all(state, turn, rest, true)
      {:error, :illegal_transition} -> {pages, proposed?, state}
      {:error, reason} -> state |> refuse_call(call, reason) |> propose_all(turn, rest, proposed?)
    end
  end

  # A turn of its own for a call with no turn to join: it asks no model,
  # and runs as the person whose turn put the page, under that turn's
  # origin.
  defp open_call(state, call) do
    with {:ok, put} <- Tape.turn(state.ctx, call.put_turn_id),
         {:ok, actor} <- continuing(state, put.requested_by, put.origin),
         message = %{
           kind: "page_call",
           content: call.name,
           payload: Aqua.PageCalls.row(call),
           client_id: call.request
         },
         {:ok, %{turn: turn}} <- accept_from(state, actor, put, message) do
      {:ok, start(state, entry(actor, turn))}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  # A turn nobody sent, on the terms of the turn `from`, for its person.
  defp accept_from(state, actor, from, message, turn \\ %{}, attrs \\ %{}) do
    terms = %{
      agent: from.agent,
      requested_by: from.requested_by,
      model: from.model,
      options: from |> options_of() |> Map.delete("schedule")
    }

    message = Map.merge(message, %{author: Prima.Author.agent(), sent_by: from.agent})
    attrs = Map.merge(attrs, %{message: message, turn: Map.merge(terms, turn)})
    Tape.accept(actor, state.id, attrs)
  end

  defp options_of(%{options: json}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = options} -> options
      _ -> %{}
    end
  end

  defp options_of(_turn), do: %{}

  # A page's calls waiting here are queued work like any turn: what cuts
  # the turns drops them, each answered with its reason.
  defp drop_pages(state, reason),
    do: %{Enum.reduce(state.pages, state, &refuse_call(&2, &1, reason)) | pages: []}

  defp refuse_call(state, call, reason) do
    {status, body} =
      Aqua.PageCalls.answered(%{content: describe(reason), payload: %{"skipped" => true}})

    Opus.Browser.answer(
      state.instance,
      state.athanor_id,
      call.user_id,
      call.request,
      status,
      body
    )

    unanswering(state, call.request)
  end

  defp answer(state, row) do
    payload = Tape.payload(row)
    request = payload["tool_call_id"]

    case Map.fetch(state.answering, request) do
      {:ok, %{user_id: user_id} = held} ->
        # Every event the run wrote goes before its answer.
        state =
          if Map.has_key?(held, :ev),
            do: handed(state, request, held, since(state, held)),
            else: state

        {status, body} = Aqua.PageCalls.answered(%{content: row.content, payload: payload})
        Opus.Browser.answer(state.instance, state.athanor_id, user_id, request, status, body)
        unanswering(state, request)

      :error ->
        state
    end
  end

  # A turn ended: a call it held that no row answered is answered as
  # cancelled; the calls still waiting here are not its.
  defp answer_ended(state) do
    waiting = MapSet.new(state.pages, & &1.request)

    Enum.reduce(state.answering, state, fn {request, %{user_id: user_id}}, state ->
      if MapSet.member?(waiting, request) or state.paused != nil do
        state
      else
        refuse_call(
          state,
          %{request: request, user_id: user_id},
          "the turn ended before the call ran"
        )
      end
    end)
  end

  # A request that ended: no step of it is recorded or dispatched from
  # now on, and its step still proposed is skipped, which the tape
  # announces to no runner: a paused turn whose step it skipped is
  # settled here.
  defp withdraw(state, request) do
    with {:ok, %{turn_id: turn_id, skipped: [_ | _]}} <-
           Tape.end_call(state.ctx, state.id, request, "the page's request ended"),
         %{paused: %{turn_id: ^turn_id}} <- state do
      settle_paused(state)
    else
      _ -> state
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp public_state(state) do
    current = state.live || state.paused

    # A turn another process on this boot holds runs, and its loop
    # announces its end: running, paused and queued together are
    # `open_turns/1`, what Stop ends.
    %{
      running: state.live != nil or state.held != %{},
      over: match?(%{over: true}, state.live),
      paused: state.paused != nil,
      athanor_id: state.athanor_id,
      turn_id: current && current.turn_id,
      # A viewer joining draws what a live pane draws, which clears a
      # turn's text and calls when it hears the turn end or pause.
      partials: if(state.live, do: state.partials, else: Aqua.Loop.Stream.new()),
      usage: state.usage,
      agent: state.agent && %{"name" => state.agent, "title" => state.agent},
      turn_user: current && current.user_id,
      queued: length(state.queue),
      background: state.behind
    }
  end

  defp broadcast(state, kind, data), do: Tape.announce(state.ctx, state.id, kind, data)

  # Every act here ends in this, so it is where the thread is seen to have
  # come to rest, whatever brought it there: an end refused meanwhile can be
  # handed over, and its sender is woken to look.
  defp touch(%{end_waits: true} = state) do
    if at_work?(state) do
      idle_later(state)
    else
      due = state.ctx |> Context.actor() |> ScheduleTurnDue.new()
      _ = Cyfr.Bus.broadcast_global(state.instance, Cyfr.Bus.schedule_turns(), due)

      idle_later(%{state | end_waits: false})
    end
  end

  defp touch(state), do: idle_later(state)

  defp idle_later(state) do
    if state.idle_ref, do: Process.cancel_timer(state.idle_ref)
    %{state | idle_ref: Process.send_after(self(), :idle, @idle_ms)}
  end

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: Aqua.Ops.render_refusal(reason)
end
