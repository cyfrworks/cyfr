# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop do
  @moduledoc """
  The agent loop: one turn, run by the process that holds its slot.

  The loop decides and runs every call of a turn: each is decided
  (`Aqua.Loop.Policy`), a refusal is closed as its own result, reads run
  beside each other and everything else alone, each in a worker of its
  own. Under the soul's `tools_mode` `manual` a call asks its person
  first, where it runs: the `tool <key>` question of its step
  (`Sanctum.Questions.ask_step/3`), a standing always or no answering it
  at once. A watched turn's call waits for the answer, as a call that
  waits does, until it is answered or the turn is stopped; an unwatched
  turn's question is left, and the turn stops at it. A step's call runs
  once, so "this time" covers that call. A turn runs under the mode it
  began with, as under the tools: a switch holds from the next turn. A
  launch stands on its
  reagent's own manifest: `Aqua.Launch` runs it as the turn's person
  while the turn holds its slot, so the application takes a root of its
  own, held to what the decision read, and the turn goes on when it
  ends.

  A turn is no execution. It takes its slot (`Aqua.Slots`), captures its
  athanor's standing and starts under it (`Arca.TurnStorage`'s "The
  turn's standing"), and is offered exactly what its soul's tool list
  names, asking first under `manual`; CYFR decides each call it makes by
  its person's own rights (`Sanctum.Gate.call_in_turn/4`): toward CYFR
  the caller is Aqua, and the member whose turn it is stays the worker
  the turn's row, its posts and its usage name. Each reagent it runs, a
  hand, a model's call or describe, is a root of its own on the
  reagent's own manifest, naming the turn and its step; a catalog or
  outside call goes through the gate with the turn's lineage.

  Every write goes through `Aqua.Tape` under the actor's guest-planed
  context; the loop process never runs a child on itself. A loop writes
  only under the fence it acquired: it never reads the fence again from
  the turn's row, and each row it writes, a failure's sentence among them,
  presents that fence in the transaction that writes it, so a loop whose
  turn was taken writes nothing: it is cancelled, or refused its resume.

  ## A turn's harness

  Every turn but one a page's call opened is answered by its harness
  (`Aqua.Harness`): the model's through its brain reagent, or a program's. The
  loop opens it, through its own start when it asks for one, decided as
  any call is, holds its handle in this process's registration, says
  that the rows moved whenever the thread moves (`{:moved, turn_id}`, from
  the runner) or the loop waits, decides and runs what it asks, and waits
  on what it says. The loop never asks which harness it holds. It
  lives while a loop holds the turn, a launch's wait and a steer at the
  finish included: whatever way the loop returns, an end or a pause, it
  is stopped first (`c:Aqua.Harness.stop/2`), and told whether the turn
  completed; the session of one that did not is closed, and that close
  waited on. A close that was not answered is Opus's: it owes it and
  retries it, and the next start is admitted or refused on what is true
  then. Aqua knows nothing else of a process.

  ## A scheduled turn

  A turn a schedule's line started (origin `schedule`, `Aqua.ScheduleTurns`)
  runs as any turn of its member. A refused call is no question, so the
  turn goes on without it; under `manual` a call whose question nobody
  answered yet stops the turn, the question left on its person's screens
  (`Sanctum.Questions`).

  ## A schedule of a reagent

  A turn's own `schedule.create` of a reagent is answered here, never
  dispatched: the Schedules page's New Schedule form, filled in with what
  the call asked (`PrismWeb.SchedulesLive`'s `?new`), is offered to the
  turn's sender as
  a `navigate` intent: the link every `ui.navigate` makes under their
  chat. The person's own Create
  makes the schedule through their session. Nothing waits: a sender who is
  not on the thread now sees no form and no link. The ask is read first,
  and one the form cannot hold exactly is refused, naming what it holds: a
  field it has not (`at`, since a reagent's schedule made there recurs,
  `metadata`, `concurrency`), a value not as the form takes it (a line
  break or other control character in a single line field among them), an
  input that is not a call (`Prima.Call`), or an address longer than a
  listener reads (`:max_request_line_length`). Nothing is dropped or
  defaulted. A line for Aqua, and a page's call, are dispatched as any
  call.

  ## The turn's read threads

  Every way a turn reads a thread's posts joins that thread to the turn's
  read threads (`turns.read_threads`) before they are read, so deleting a
  thread finds every turn that read it. A request's rows, and what a
  program is given, go through the one rule before they are worded
  (`Aqua.Reader.join/5`, `Arca.TurnStorage.join_read/3`), which reads
  them again as they stand, says which the turn is handed, and records
  the threads those depend on. A call's result closes with the threads
  it carries (`Aqua.Loop.Policy.threads_of/3`).

  A model, hand or launched child's read threads join its turn when its
  step closes, before anything of its answer is used — a model's before
  its reply, its calls, a kept note or a summary is written, a hand's and
  a launch's in the transaction that writes the step's result. They
  arrive by the first carrier that holds them: the completion result's
  `read_threads`, as the child's terminal write left them; else the
  child's row, read by the id the loop minted for it. A row no longer held
  or unreadable adds none. A join that cannot be written leaves the answer
  unused.

  `Aqua.Launch` seeds a launched root with the turn's read threads as its
  row holds them when the launch is dispatched.
  """

  require Logger
  require Prima.TestSeam

  alias Aqua.Loop.Binding
  alias Aqua.Loop.Binding.Call
  alias Aqua.Loop.{Policy, Turn}
  alias Aqua.{Reader, Tape}
  alias Sanctum.Context

  # A turn's holder on this boot registers here under its CYFR's id
  # and the turn's (`holder/2`): two CYFRs' turns of one id are two holds.
  @holders Aqua.RunnerRegistry
  @aborted_content "a call's outcome is unknown; tools may have partially executed"
  # What a harness tells of its work that any of the loop's waits takes
  # (`harness_event/2`); an ask and an end wait for the harness's own wait.
  @told [:took, :usage, :activity, :text]
  # A write refused for one of these found the turn taken or over: whoever
  # took it says what became of it.
  @taken [:superseded, :not_open, :already_finished]
  @refused_key "authentication"
  # A note flush's step runs `notes.keep` alone (`Aqua.Loop.Policy.flush_call/0`),
  # each note this large at most.
  @flush_call Aqua.Loop.Policy.flush_call()
  @flush_name Prima.OperationName.name(elem(@flush_call, 0), elem(@flush_call, 1))
  @flush_note_max_bytes 64 * 1024
  # A step's question under `manual` is read again this often while the
  # turn waits on it, and can be answered for this long.
  @ask_poll_ms 1_000
  @ask_deadline_s 24 * 60 * 60
  # A turn's schedule of a reagent: what the Schedules form holds, and the
  # answer once it is offered (`schedule_form/2`).
  @aqua_line Arca.CronSchedule.aqua_line()
  @schedule_form_args ~w(name cron_expression reference input quiet missed_runs catch_up_limit)
  @schedule_form_holds "The person's Schedules form holds name, cron_expression, reference, " <>
                         "input {\"function\": name, \"args\": {…}}, quiet, and missed_runs " <>
                         "(skip, or catch_up with a whole catch_up_limit)"
  @schedule_form_once "A reagent's schedule made through the person's Schedules form recurs by " <>
                        "cron_expression: a run at one time (at) is not on the form"
  @schedule_form_long "The arguments are too long for the person's Schedules form to open with " <>
                        "them: the person can make this schedule on the Schedules page themself"
  @schedule_form_offered "The New Schedule form, filled in with this, is linked under the chat. " <>
                           "Nothing is scheduled until the person opens it and presses Create."
  @no_thread_shown "ui.thread.show: no thread or chat of the person's by that id is open to " <>
                     "them, so nothing is shown: it may be gone or archived, or not theirs"

  defmodule State do
    @moduledoc false
    @type t :: %__MODULE__{}
    defstruct [
      :spec,
      # The turn's slot (`Aqua.Slots`), held from the start to every end;
      # nil once an uncertain pause gave it back.
      :slot,
      :turn,
      activity: [],
      # The places in `activity` of a program brain's own tools still shown
      # running, by the harness's id for each run (`own_activity/5`),
      # settled when its native turn or its session ends (`settle_own/1`).
      own: %{},
      # A call's outcome is unknown: only replay-safe reads run from here.
      restricted?: false,
      # The turn's harness (`Aqua.Harness`), `{module, handle}`, and this
      # loop's monitor of it, from its open to the loop's return.
      harness: nil,
      watch: nil,
      # What the engine reads of the turn's harness, from its pin
      # (`Aqua.Harness.facts/1`), set as the turn's spec is built.
      facts: nil,
      # A write on the turn's path failed (`:unkept`), or was refused for a
      # moved fence (`:taken`): the loop returns, and its return is an end
      # that could not be written, or cancelled, whatever it was
      # (`conclude/2`).
      unkept: nil,
      # The line that says why the turn ends, which its end writes in the
      # end's own transaction (`conclude/2`, `Aqua.Tape.end_line/1`).
      end_line: nil,
      # What its program has running still (`t:Aqua.Harness.finish/0`), which
      # the end keeps with it.
      behind: nil
    ]
  end

  @type result ::
          :completed
          | {:paused, :uncertain}
          | {:failed, term()}
          | :cancelled
          | {:cancelled, reason :: String.t()}
          | {:uncertain, term()}
          | {:unwritten, result()}

  # ---------------------------------------------------------------------------
  # Entry points
  # ---------------------------------------------------------------------------

  @doc """
  Run an accepted turn: take its slot on this process, start the turn
  with its pins under its athanor's standing, and loop. `opts`: `:ctx` (the actor's
  external-plane context), `:turn_id`, and `:brain`, told the program's row the
  turn is pinned to, or nil, before that is asked anything: it ends another
  brain's program in the thread, or refuses. Ends the turn itself on every
  outcome but a pause: `{:unwritten, result}` is an end that could not be
  written, which its caller settles as a loop's that died. A turn another
  process on this boot holds is
  refused `{:error, :held}` before anything is read (`holder/2`).
  """
  @spec run(keyword()) :: result() | {:error, term()}
  def run(opts) do
    ctx = Keyword.fetch!(opts, :ctx)
    turn_id = Keyword.fetch!(opts, :turn_id)

    hold(ctx, turn_id, fn ->
      with {:ok, turn} <- Tape.turn(ctx, turn_id) do
        case claim_and_start(ctx, turn) do
          {:ok, state} ->
            Aqua.Loop.Stream.announce_fence(state.spec.guest, state.turn)

            opened = with :ok <- brain_taken(state, opts[:brain]), do: open_call(state)

            case opened do
              {:ok, state} -> conclude(state, loop(state))
              {:halt, result, state} -> conclude(state, {result, state})
              {:error, :superseded} -> conclude(state, {:cancelled, state})
              {:error, reason} -> conclude(state, {{:failed, reason}, state})
            end

          {:error, {:after_slot, slot, turn, reason}} ->
            never_ran(ctx, slot, turn, reason)

          {:error, reason} ->
            refused(ctx, turn, reason)
        end
      end
    end)
  end

  defp brain_taken(%State{spec: spec, turn: turn} = state, take) do
    with true <- take != nil and asks_model?(spec.opening),
         {:error, reason} <- take.(turn.program) do
      harness_ended(state, reason)
    else
      _taken -> :ok
    end
  end

  # A turn refused before it took its slot ends failed, saying why where
  # the person can act on it (`unrun_line/1`).
  defp refused(ctx, turn, reason) do
    finish = Tape.finish(ctx, turn, "failed", unrun_end(reason))
    unrun(turn, {:failed, reason}, finish)
  end

  # Why the member's file was not read, as the person can act on it: a
  # crew member resolves under the soul's file, so a soul's file still
  # holding the retired `tool_policy`, naming a brain of its own, or
  # holding a `tools` entry that names no one action, gets its line.
  defp unread_file(ctx, reason) do
    case Aqua.AgentConfig.roster_and_soul(ctx) do
      {:ok, _roster, refused} -> if soul_line?(refused), do: refused, else: reason
      _other -> reason
    end
  end

  defp soul_line?(:tool_policy_retired), do: true
  defp soul_line?(:seat_has_brain), do: true
  defp soul_line?({:tools_invalid_entry, _entry}), do: true
  defp soul_line?(_refused), do: false

  # The slot is held but the turn never ran: ended with the actor's own
  # context, since no spec was built to carry it, and the slot given back.
  # A brain not set up is said as the brain's own state
  # (`Aqua.Loop.Turn`), a line that points at the Aqua page.
  defp never_ran(ctx, slot, turn, reason), do: end_unrun(ctx, slot, turn, reason)

  # The end of a turn that never ran: failed with its reason's words, and
  # the line that says why where it has one (`unrun_line/1`).
  defp unrun_end(reason), do: %{error: turn_words(reason), line: unrun_line(reason)}

  @doc false
  # The line a turn that never ran hands its end, saying why in the thread
  # where the person can act on it (`Aqua.Runner` ends a continued turn
  # its spec refused with it too): a brain whose provider refused its key,
  # in the provider's words, a member whose file still holds the retired
  # `tool_policy` or a `tools` entry that names no one action, and a
  # soul's file that names a brain of its own, in the sentence that says
  # what to change, and Aqua whose crew member does not stand, or a
  # program brain whose row does not, in the sentence the Aqua page says.
  # Any other reason has no line, and its end is said as its error.
  @spec unrun_line(term()) :: map() | nil
  def unrun_line({:model_refused, _release, %{"kind" => @refused_key} = error}),
    do: Tape.end_line(Prima.Refusal.message({:model_key_refused, error["message"]}))

  def unrun_line(:tool_policy_retired), do: Tape.end_line(Prima.AgentRef.tool_policy_retired())
  def unrun_line(:seat_has_brain), do: Tape.end_line(Prima.AgentRef.seat_has_brain())

  # Aqua whose crew member does not stand, and a brain that is a program
  # whose row does not, in the sentence the Aqua page says too.
  def unrun_line({:aqua_runs_on, _state, _member} = reason),
    do: Tape.end_line(turn_words(reason))

  def unrun_line({:crew_unready, _member, _state} = reason),
    do: Tape.end_line(turn_words(reason))

  def unrun_line({:thread_runs_on, _member, _state} = reason),
    do: Tape.end_line(turn_words(reason))

  def unrun_line({:tools_invalid_entry, _entry} = reason),
    do: Tape.end_line(turn_words(reason))

  # The member's pinned settings moved while its start read its servers.
  def unrun_line(:agent_moved), do: Tape.end_line(turn_words(:agent_moved))

  def unrun_line(_reason), do: nil

  defp end_unrun(ctx, slot, turn, reason) do
    finish = Tape.finish(ctx, turn, "failed", unrun_end(reason))
    ended = unrun(turn, {:failed, reason}, finish)
    Aqua.Slots.give_back(slot)
    ended
  end

  # A turn that never ran answers why, whoever wrote its end: only an end
  # that could not be written is answered as one.
  defp unrun(_turn, result, {:error, reason}) when reason in @taken, do: result
  defp unrun(turn, result, finish), do: finished(turn, "failed", result, finish)

  @doc """
  Continue a turn on this process, its slot taken first: `:resume` a
  paused turn (a refusal leaves it paused), or `:adopt` a running
  turn a takeover already moved to this runner. `opts`: `:ctx`,
  `:turn_id`, `:mode`. Open steps are settled before the loop goes on. A
  turn another process on this boot holds is refused `{:error, :held}`
  before anything is read (`holder/2`).
  """
  @spec run_nested(keyword()) :: result() | {:error, term()}
  def run_nested(opts) do
    ctx = Keyword.fetch!(opts, :ctx)
    mode = Keyword.get(opts, :mode, :resume)
    turn_id = Keyword.fetch!(opts, :turn_id)

    hold(ctx, turn_id, fn ->
      with {:ok, turn} <- Tape.turn(ctx, turn_id),
           {:ok, slot, turn} <- reclaim(ctx, turn, mode),
           {:ok, spec} <- rebuilt(ctx, slot, turn) do
        turn = spec.turn

        state = %State{
          spec: spec,
          facts: Aqua.Harness.facts(spec),
          slot: slot,
          turn: turn
        }

        Aqua.Loop.Stream.announce_fence(spec.guest, turn)

        case settle(state) do
          {:continue, state} -> conclude(state, loop(state))
          {:halt, result, state} -> conclude(state, {result, state})
        end
      end
    end)
  end

  # The spec of a continued turn, built from its row alone: its offer
  # again from the soul's list at the pinned digest (`Turn.build/3`). A
  # spec that cannot be built gives the slot back, and the runner ends the
  # turn with its refusal, said as a turn that never ran says it
  # (`unrun_line/1`).
  defp rebuilt(ctx, slot, turn) do
    case Turn.build(ctx, turn) do
      {:ok, spec} ->
        {:ok, spec}

      refused ->
        Aqua.Slots.give_back(slot)
        refused
    end
  end

  @doc """
  The process on this boot that holds `instance`'s turn `turn_id`,
  or nil; a turn of the same id in another CYFR is never answered. A
  loop holds its turn from the moment `run/1` or `run_nested/1` is entered
  until it returns or its process ends; the pid answered may already be
  exiting, and a monitor on it says when it has.
  """
  @spec holder(Prima.Instance.t(), String.t()) :: pid() | nil
  def holder(%Prima.Instance{} = instance, turn_id) when is_binary(turn_id) do
    case Registry.lookup(@holders, held(instance, turn_id)) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  # The hold is let go before the result is returned, so the process that
  # awaits this loop can start the turn's next loop at once. Its
  # registration holds the turn's harness once one is open (`Aqua.Harness`),
  # which lives while this loop holds the turn: it is stopped before the
  # loop returns, and one whose loop died stops by itself.
  defp hold(%Context{instance: instance}, turn_id, fun) do
    key = held(instance, turn_id)

    case Registry.register(@holders, key, nil) do
      {:ok, _} ->
        try do
          result = fun.()
          # A turn completed lets go of its harness; every other end stops it.
          if result == :completed, do: :ok = stop_harness(instance, turn_id, :done)
          result
        after
          :ok = stop_harness(instance, turn_id, :ended)
          Registry.unregister(@holders, key)
        end

      {:error, {:already_registered, _holder}} ->
        {:error, :held}
    end
  end

  defp held(%Prima.Instance{id: id}, turn_id), do: {:turn, id, turn_id}

  # The harness this process holds for `turn_id`, if one is open.
  defp held_harness(instance, turn_id) do
    case Registry.lookup(@holders, held(instance, turn_id)) do
      [{_pid, {module, handle}}] -> {module, handle}
      _none -> nil
    end
  end

  # The turn's harness on this boot is stopped (`c:Aqua.Harness.stop/2`),
  # its writes first: `:done` for a turn completed, `:ended` for any other.
  defp stop_harness(instance, turn_id, how) do
    case held_harness(instance, turn_id) do
      {module, handle} -> module.stop(handle, how)
      nil -> :ok
    end
  end

  @doc """
  Abort a turn from outside its process: the fence of the turn is raised;
  the turn's harness is stopped, so that it writes nothing more;
  then `stop` is called, with which the caller stops the turn's process if
  one still runs, and with it every worker under it
  (`Aqua.Loop.Worker`); then the dispatched steps of the turn are
  cancel-marked, every child execution and every in-process catalog
  handler is cancelled, dispatched steps settle by
  `Prima.TurnStep.unresolved/1` — a call whose effect is unknown is
  marked `uncertain`, since a cancel does not prove the effect never
  happened — and unstarted steps are skipped. The caller then ends the
  turn, handing its end the aborted mark (`Aqua.Tape.aborted_line/2`),
  which the end writes in its own transaction.

  `stop` runs after the fence is raised and before any child is cancelled,
  since a cancelled child answers the call waiting on it. The local holder
  and its workers are confirmed stopped before settlement. A failed fence,
  shutdown or storage transition is returned to the caller.

  `activation` is the opening of the context's CYFR the abort acts for,
  the runner's own (`Aqua.Runner`), by default the context's own: each
  write of the abort is taken only while that opening still acts
  (`Arca.ControlPlane.owner?/2`), `{:error, :control_plane_lost}`
  otherwise.
  """
  @spec abort(
          Context.t(),
          Tape.turn(),
          String.t(),
          (-> term()),
          Prima.Instance.activation() | nil
        ) ::
          {:ok, Tape.turn()} | {:error, term()}
  def abort(%Context{} = ctx, turn, reason, stop \\ fn -> :ok end),
    do: abort(ctx, turn, reason, stop, ctx.instance.activation)

  def abort(%Context{} = ctx, turn, reason, stop, activation) when is_function(stop, 0) do
    guest = Context.enter_guest(ctx)
    holder = holder(ctx.instance, turn.id)

    with :ok <- acting(ctx, activation),
         {:ok, superseded} <- Tape.supersede(guest, turn),
         :ok <- stop_harness(ctx.instance, turn.id, :ended),
         :ok <- stop_aborted(stop, holder),
         :ok <- acting(ctx, activation),
         :ok <- settle_aborted(ctx, superseded, reason, activation) do
      {:ok, superseded}
    end
  end

  @doc """
  Stop what still runs of a turn storage has already ended, as an archive
  or a room's deletion ends it (`Arca.TurnStorage.cancel_open!/4`): `stop`
  and the turn's holder on this boot as `abort/4` stops them, then the
  child execution and the in-process catalog handler of each step in
  `steps`, the ones it had dispatched. Storage settled those steps and
  wrote the end; nothing here writes the turn. Each is stopped on its
  own, whatever the one before answered: a holder whose stop cannot be
  confirmed skips no step's handler, and a step's child that cannot be
  cancelled skips not its handler. A stop that exits (a server's call
  timing out) is a failure answered, never the caller's exit. The first
  failure is answered after every part was tried.
  """
  @spec abort_ended(Context.t(), String.t(), [map()], (-> term())) :: :ok | {:error, term()}
  def abort_ended(%Context{} = ctx, turn_id, steps, stop \\ fn -> :ok end)
      when is_binary(turn_id) and is_list(steps) and is_function(stop, 0) do
    parts =
      [
        fn -> stop_harness(ctx.instance, turn_id, :ended) end,
        fn -> stop_aborted(stop, holder(ctx.instance, turn_id)) end
      ] ++
        Enum.flat_map(steps, fn step ->
          [
            fn -> cancel_aborted_child(ctx, cancellable(step)) end,
            fn -> cancel_handler(ctx, %{id: turn_id}, step) end
          ]
        end)

    Enum.reduce(parts, :ok, fn part, result ->
      case stopped_part(part) do
        :ok -> result
        error -> if result == :ok, do: error, else: result
      end
    end)
  end

  defp stopped_part(part) do
    part.()
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp cancel_handler(ctx, turn, step) do
    Aqua.Ops.cancel_call(ctx.instance, handle(turn, step))
    :ok
  end

  defp stop_aborted(stop, holder) do
    case stop.() do
      {:error, _} = error -> error
      _ -> Aqua.Loop.Worker.stop(holder)
    end
  end

  defp settle_aborted(ctx, turn, reason, activation) do
    guest = Context.enter_guest(ctx)

    with :ok <- acting(ctx, activation),
         {:ok, steps} <- Tape.steps(guest, turn),
         :ok <- settle_aborted_steps(ctx, turn, steps, reason, activation),
         {:ok, _} <- Tape.skip_steps(guest, turn, reason) do
      :ok
    end
  end

  defp settle_aborted_steps(ctx, turn, steps, reason, activation) do
    steps
    |> Enum.filter(&(&1.dispatch_state == "dispatched"))
    |> Enum.reduce_while(:ok, fn step, :ok ->
      with :ok <- acting(ctx, activation),
           :ok <- cancel_dispatched(ctx, turn, step) do
        guest = Context.enter_guest(ctx)

        result =
          case Prima.TurnStep.unresolved(step) do
            :uncertain -> Tape.mark_uncertain(guest, turn, step, reason)
            :unknown -> Tape.close_aborted_step(guest, turn, step, "uncertain", %{error: reason})
            _ -> Tape.close_aborted_step(guest, turn, step, "error", %{error: reason})
          end

        case result do
          {:ok, _} -> {:cont, :ok}
          error -> {:halt, error}
        end
      else
        error -> {:halt, error}
      end
    end)
  end

  # The child a stopped or settled step's run is cancelled by. A launched
  # app is a root of its own, run as the turn's person: its row carries
  # the step's id so the step's close can read its read threads, and the
  # turn's end cancels nothing it started.
  defp cancellable(%{kind: "launch"}), do: nil
  defp cancellable(%{child_execution_id: id}), do: id

  # What runs for a dispatched step outside the turn's own process: its
  # child execution and its in-process catalog handler.
  defp cancel_dispatched(ctx, turn, step) do
    with :ok <- cancel_aborted_child(ctx, cancellable(step)) do
      Aqua.Ops.cancel_call(ctx.instance, handle(turn, step))
      :ok
    end
  end

  defp cancel_aborted_child(_ctx, nil), do: :ok

  defp cancel_aborted_child(ctx, id) do
    case Opus.cancel(ctx, id) do
      {:ok, _} -> :ok
      {:error, reason} when reason in [:not_found, :not_cancellable] -> :ok
      error -> error
    end
  end

  # ---------------------------------------------------------------------------
  # Starting
  # ---------------------------------------------------------------------------

  defp claim_and_start(ctx, turn) do
    with {:ok, slot} <- Aqua.Slots.take(ctx) do
      with {:ok, snapshot} <- snapshot(ctx, turn),
           # The list's servers read once for the turn's start, before its
           # pins: what it hands and the revisions its calls stand on are of
           # that one reading, and an edit made while they are read moves
           # the pinned digest, which the build refuses.
           reading = Turn.read_servers(ctx, snapshot.agent.tools),
           # A server's line that no longer stands as its turn first starts
           # asks no model: the turn ends with nothing run. A store that
           # cannot say ends it as any store failure after the slot does.
           {:ok, stands?} <- Tape.line_stands(ctx, turn),
           {:ok, opening} <- Turn.opening(ctx, turn),
           # The brain's own grant is on the turn's row from its start, so
           # no runner's death leaves a started turn whose recovery could
           # choose a brain grant: a turn that asks no model pins none and
           # loads none.
           {:ok, brain} <-
             Turn.brain_pin(ctx, turn, snapshot.agent, stands? and asks_model?(opening)),
           # The athanor's standing now is the turn's admission: every write
           # that carries its effect verifies it again.
           {:ok, grant} <- Sanctum.ExecutionStanding.capture(ctx),
           {:ok, started} <-
             fired(ctx, turn, fn ->
               Tape.start_turn(
                 ctx,
                 turn,
                 Map.merge(brain, %{
                   agent_revision_digest: snapshot.revision_digest,
                   agent_capability_digest: snapshot.capability_digest,
                   member: if(snapshot.agent.of_thread, do: snapshot.agent.member),
                   recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts(),
                   grant: grant
                 })
               )
             end),
           {:ok, spec} <- Turn.build(ctx, started, reading: reading, opening: {:ok, opening}) do
        {:ok,
         %State{
           facts: Aqua.Harness.facts(spec),
           spec: spec,
           slot: slot,
           turn: spec.turn
         }}
      else
        {:error, reason} -> {:error, {:after_slot, slot, turn, reason}}
      end
    end
  end

  # The member's file as the turn pins it; a refusal says the soul's line
  # where the soul's file is the cause (`unread_file/2`).
  defp snapshot(ctx, turn) do
    with {:ok, member} <- Tape.thread_member(ctx, turn.thread_id),
         {:ok, snapshot} <- Aqua.Files.Index.snapshot(ctx, turn.agent, member) do
      {:ok, snapshot}
    else
      {:error, reason} -> {:error, unread_file(ctx, reason)}
    end
  end

  # A schedule's turn is that schedule's fire: the fire's one admission
  # decision (tool `schedule`, action `fire`, its input naming the schedule
  # and the occurrence) is opened before the turn starts and closed with
  # the start's answer, and the start moves the claimed occurrence to
  # `started` with the turn (`Arca.TurnStorage.start/3`). So the record of
  # why a turn with nobody present started is one line from the turn back
  # to the fire. Any other turn starts with no decision of its own.
  defp fired(ctx, turn, start) do
    case Tape.schedule_of(turn) do
      %{schedule_id: schedule_id, occurrence_id: occurrence_id} ->
        decided(ctx, turn, schedule_id, occurrence_id, start)

      nil ->
        start.()
    end
  end

  defp decided(ctx, turn, schedule_id, occurrence_id, start) do
    call_id = Prima.UUID7.generate_id("call")
    ctx = %{ctx | request_id: ctx.request_id || Prima.UUID7.request_id(), call_id: call_id}

    Sanctum.Decisions.open(
      ctx,
      Prima.Decision.new(
        call_id: call_id,
        request_id: ctx.request_id,
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        plane: :external,
        tool: "schedule",
        action: "fire",
        inserted_at: DateTime.utc_now(),
        admission: :admitted
      ),
      %{input: %{schedule_id: schedule_id, occurrence_id: occurrence_id, turn_id: turn.id}}
    )

    began = System.monotonic_time()
    answer = start.()

    Sanctum.Decisions.close(ctx, call_id, %{
      result:
        case answer do
          {:ok, started} -> {:ok, %{turn_id: started.id}}
          {:error, _} = refused -> refused
        end,
      duration_ms:
        System.convert_time_unit(System.monotonic_time() - began, :native, :millisecond),
      routed_to: "aqua"
    })

    answer
  end

  # A continued turn takes its slot first: `:resume` then moves a paused
  # turn's rows under its stored standing (a refusal leaves it paused and
  # gives the slot back), `:adopt` takes a turn a takeover already moved.
  defp reclaim(ctx, turn, mode) do
    with {:ok, slot} <- Aqua.Slots.take(ctx) do
      case continued(ctx, turn, mode) do
        {:ok, turn} ->
          {:ok, slot, turn}

        {:error, _} = error ->
          Aqua.Slots.give_back(slot)
          error
      end
    end
  end

  defp continued(ctx, turn, :resume), do: Tape.resume(ctx, turn)
  defp continued(_ctx, turn, :adopt), do: {:ok, turn}

  # ---------------------------------------------------------------------------
  # Ending
  # ---------------------------------------------------------------------------

  # The one terminal transaction, then the local cleanup — from this
  # process, which holds the slot. A paused turn already let it go. Every
  # return of the loop comes here,
  # and here alone decides what a write on the turn's path that was not
  # kept makes of it (`kept/2`). Public for the proof that no reason ends a
  # turn as its atom (`Aqua.RunnerTest`), which ends turns here.
  @doc false
  @spec conclude(State.t(), {result() | :stopped, State.t()}) :: result()
  def conclude(%State{} = state, {result, ended}) do
    case kept(result, ended) do
      {:paused, _} = result ->
        unwatch(ended)
        result

      # The turn's harness was stopped by its Stop (`abort/4`,
      # `abort_ended/4`), which moved the turn's fence or ended it in
      # storage first: whatever this loop wrote would be refused, so it
      # writes nothing and leaves the turn to the Stop, as a loop the Stop
      # killed would. Nothing of it can then be stopped in a write.
      :stopped ->
        unwatch(ended)
        release(ended)
        :cancelled

      # A write on the turn's path that failed is never dropped: the runner
      # settles the turn as a loop's that died (`Aqua.Runner`).
      {:unwritten, _} = result ->
        unwatch(ended)
        release(ended)
        result

      result ->
        {status, error} = terminal(result)
        if status != "completed", do: skip_pages(ended)

        behind = if status == "completed", do: ended.behind
        attrs = %{error: error, line: ended.end_line, behind: behind}

        case Tape.finish(ctx(state), ended.turn, status, attrs) do
          # A steer landed while the last answer was written: the turn goes
          # on to answer it.
          {:error, :steer_pending} ->
            conclude(state, loop(ended))

          # A page's call was proposed after the last look: the turn goes
          # on to dispatch it.
          {:error, :call_pending} ->
            conclude(state, loop(ended))

          finish ->
            final = finished(ended.turn, status, result, finish)
            unwatch(ended)
            release(ended)
            final
        end
    end
  end

  # A turn that ends otherwise than completed runs none of the page's
  # calls still proposed in it: each is skipped, and its result row
  # answers the page.
  defp skip_pages(%State{} = state) do
    with {:ok, steps} <- Tape.steps(guest(state), state.turn) do
      case for(
             %{purpose: purpose, dispatch_state: "proposed", id: id} <- steps,
             purpose in ["page", "brain"],
             do: id
           ) do
        [] ->
          :ok

        ids ->
          Tape.skip_steps(guest(state), state.turn, "the turn ended before the call ran", ids)
      end
    end
  end

  defp finished(turn, status, result, finish) do
    case finish do
      {:ok, _} ->
        result

      # A moved fence wins: the loop is cancelled.
      {:error, reason} when reason in @taken ->
        :cancelled

      other ->
        # Saying "completed" while the row still says "running" puts the
        # runtime and the rows in disagreement, and the runner would take
        # the next message believing this one had landed. The runner
        # settles it as a loop's that died (`Aqua.Runner`).
        Logger.error(
          "[Aqua.Loop] turn #{turn.id} could not be finished as #{status}: " <>
            "#{inspect(other)}"
        )

        {:unwritten, result}
    end
  end

  defp terminal(:completed), do: {"completed", nil}
  defp terminal(:cancelled), do: {"cancelled", "stopped"}
  defp terminal({:cancelled, reason}), do: {"cancelled", reason}
  defp terminal({:failed, reason}), do: {"failed", turn_words(reason)}
  defp terminal({:uncertain, reason}), do: {"uncertain", turn_words(reason)}

  # The loop waits on its harness no more, whose end is now its own stop.
  defp unwatch(%State{watch: watch}) when is_reference(watch),
    do: Process.demonitor(watch, [:flush])

  defp unwatch(%State{}), do: :ok

  # The turn's slot goes back on every end; a paused turn gave it back
  # with its pause.
  defp release(%State{slot: slot}), do: Aqua.Slots.give_back(slot)

  # ---------------------------------------------------------------------------
  # The loop
  # ---------------------------------------------------------------------------

  # What the loop returns once a write on its turn's path was not kept,
  # whichever way it returns, an end or a pause: a write refused for a
  # moved fence leaves the turn to whoever took it, this loop cancelled,
  # and any other is an end that could not be written, which the runner
  # settles as a loop's that died (`Aqua.Runner`).
  defp kept(:stopped, %State{}), do: :stopped
  defp kept(result, %State{unkept: nil}), do: result
  defp kept(_result, %State{unkept: :taken}), do: :cancelled
  defp kept({:unwritten, _} = result, %State{unkept: :unkept}), do: result
  defp kept(result, %State{unkept: :unkept}), do: {:unwritten, result}

  @doc false
  def loop(%State{} = state) do
    case step(state) do
      {:continue, %State{unkept: nil} = state} -> loop(state)
      # A write on the turn's path was not kept: the loop goes no further.
      {:continue, state} -> {{:failed, :write_failed}, state}
      {:halt, result, state} -> {result, state}
    end
  end

  # One step for every turn: a page's calls and what was asked, then the
  # turn's harness.
  defp step(%State{} = state) do
    case page_round(state) do
      {:continue, %State{unkept: nil} = state} -> harness_round(state)
      continued_or_halt -> continued_or_halt
    end
  end

  # The harness's round: once its handle is held, the turn waits on it
  # (`harness_wait/1`). Until then the rows say how it opens: first, with
  # nothing admitted; again, with the start it was admitted (a turn that
  # goes on in another process); or not at all, for a turn a page's call
  # opened, which ends with what its steps did. A start that failed says
  # why in the thread's own line, as an end after the hand-over does: the
  # start's result is a step's, which the thread never draws as a post.
  defp harness_round(%State{harness: {_module, _handle}} = state), do: harness_wait(owe(state))

  defp harness_round(%State{} = state) do
    case admission(state) do
      {:ok, nil} ->
        if asks_model?(state.spec.opening),
          do: opened_round(state, opened(state, nil)),
          else: {:halt, :completed, state}

      {:ok, %{dispatch_state: "closed", outcome: "ok"} = start} ->
        opened_round(state, opened(state, start))

      {:ok, %{dispatch_state: "closed", error: error}} when is_binary(error) ->
        harness_failed(state, error)

      {:ok, _unstarted} ->
        harness_ended(state, harness_reason(state, {:start_failed, :unstarted}))

      {:error, _unread} ->
        unkept(state)
    end
  end

  # An open that asked for its start goes round, so the step that decides
  # every call decides it (`page_round/1`).
  defp opened_round(_state, {:ok, %State{harness: nil} = state}), do: {:continue, state}
  defp opened_round(_state, {:ok, %State{} = state}), do: harness_round(state)
  defp opened_round(_state, {:end, %State{} = state, finish}), do: harness_end(state, finish)
  defp opened_round(%State{} = state, {:error, reason}), do: {:halt, {:failed, reason}, state}

  defp harness_reason(%State{} = state, kind), do: {:harness, title(state), kind}

  defp harness_ended(%State{} = state, reason),
    do: harness_failed(state, Prima.Refusal.message(reason))

  # Nothing of a turn the engine ends is left proposed or dispatched: what
  # its harness left open is settled first with its true outcome, as an
  # abort settles it (`settle_aborted/4`); a settling not kept is an end
  # that could not be written, and one refused for a moved fence leaves
  # the turn to whoever took it, this loop cancelled. The sentence is the
  # line the turn's end writes in its own transaction (`conclude/2`).
  defp harness_failed(%State{} = state, sentence, afresh \\ nil) do
    case settle_aborted(ctx(state), state.turn, sentence, ctx(state).instance.activation) do
      :ok -> {:halt, {:failed, sentence}, %{state | end_line: Tape.end_line(sentence, afresh)}}
      {:error, reason} when reason in @taken -> {:halt, :cancelled, state}
      {:error, _unkept} -> {:halt, {:unwritten, {:failed, sentence}}, state}
    end
  end

  # The session a program neither gave nor said is gone stays the thread's:
  # going on without it is its person's to choose, at the generation it has,
  # told where a post of theirs would be handed over again. One not known
  # not to have been taken is said as taken.
  defp afresh(state, {:harness, _member, {:start_failed, :uncertain, _again}}) do
    case Tape.brain(ctx(state), state.turn.thread_id) do
      {:ok, %{session: session, generation: generation}} when is_binary(session) ->
        taken = Tape.brain_unanswered(ctx(state), state.turn.thread_id) != {:ok, false}
        %{"afresh" => generation, "taken" => taken}

      _none_or_unread ->
        nil
    end
  end

  defp afresh(_state, _reason), do: nil

  # The store did not keep a write of the turn's, or did not answer a read
  # of it, the fence unmoved: the loop writes nothing more, neither a line
  # nor an end, and returns unwritten (`conclude/2`), which the runner
  # settles as a loop that died, whose recovery takes up what is open.
  defp unkept(%State{} = state),
    do: {:halt, {:failed, :write_failed}, %{state | unkept: :unkept}}

  # How the harness's work ended (`t:Aqua.Harness.finish/0`), whenever it
  # ends, at its open too. A start not yet taken closes with the end: as
  # started for work done, with the end's sentence for any other. A
  # harness the store did not answer ends unwritten, as the loop does.
  defp harness_end(%State{} = state, {:lost, {:harness, _member, :write_failed}}),
    do: unkept(state)

  # Its program had nothing of its own for the turn any more: it failed at
  # nothing, and ends stopped, saying so.
  defp harness_end(%State{} = state, {:lost, {:harness, _member, :unheard} = reason}) do
    with {:halt, {:failed, said}, state} <- harness_end(state, {:refused, reason}),
         do: {:halt, {:cancelled, said}, state}
  end

  defp harness_end(%State{} = state, {:done, behind}),
    do: harness_end(%{state | behind: behind}, :done)

  defp harness_end(%State{} = state, :done) do
    case admission(state) do
      {:ok, %{dispatch_state: "dispatched"} = start} ->
        case close(state, start, nil, {:ok, "#{title(state)} started"}) do
          {:ok, _} -> {:halt, :completed, state}
          {:error, taken} when taken in @taken -> {:halt, :cancelled, state}
          _unkept -> {:halt, {:unwritten, :completed}, state}
        end

      {:ok, _taken_or_none} ->
        {:halt, :completed, state}

      {:error, _unread} ->
        {:halt, {:unwritten, :completed}, state}
    end
  end

  defp harness_end(%State{} = state, {_refused_or_lost, reason}) do
    sentence = Prima.Refusal.message(Turn.refused(state.spec.agent, reason))

    case admission(state) do
      {:ok, %{dispatch_state: "dispatched"} = start} ->
        case Tape.close_step(guest(state), state.turn, start, "error", %{error: sentence}) do
          {:ok, _} -> harness_failed(state, sentence, afresh(state, reason))
          {:error, taken} when taken in @taken -> {:halt, :cancelled, state}
          _unkept -> {:halt, {:unwritten, {:failed, sentence}}, state}
        end

      {:ok, _taken_or_none} ->
        harness_failed(state, sentence, afresh(state, reason))

      {:error, _unread} ->
        {:halt, {:unwritten, {:failed, sentence}}, state}
    end
  end

  # The harness opened with its admitted start (`c:Aqua.Harness.open/1`):
  # its handle goes in this loop's registration, where a Stop finds it, and
  # is watched from here to the loop's return, through the calls between.
  # One that ends, whenever it does, ends the turn's wait and is never
  # replaced, as the harness's job is over with it.
  defp opened(%State{} = state, start) do
    module = Aqua.Harness.of(state.spec)
    take_open(state, module, module.open(work(state, start)))
  end

  @doc false
  # A harness's answer to its open (`c:Aqua.Harness.open/1`), every one
  # 2.3 names: its handle, published in this loop's registration before the
  # harness is said anything, so it holds nothing a Stop cannot find; its
  # own start, proposed for the loop to decide; or its end.
  @spec take_open(State.t(), module(), term()) ::
          {:ok, State.t()} | {:end, State.t(), Aqua.Harness.finish()} | {:error, term()}
  def take_open(%State{} = state, module, {:ok, handle, facts}) do
    {_, _} =
      Registry.update_value(@holders, held(ctx(state).instance, state.turn.id), fn _ ->
        {module, handle}
      end)

    {:ok, %{state | harness: {module, handle}, watch: Process.monitor(handle), facts: facts}}
  end

  # The step that admits a harness's start is the engine's, by the key the
  # engine gives it (`Aqua.Tape.admission_key/1`), and a turn has one: a
  # harness that asks again leaves its start as the rows hold it.
  def take_open(%State{} = state, _module, {:admit, proposal}) do
    proposal = Map.put(proposal, :idempotency_key, Tape.admission_key(state.turn.id))

    case admission(state) do
      {:ok, nil} ->
        with {:ok, _step} <- Tape.propose_call(guest(state), state.turn, proposal),
             do: {:ok, state}

      {:ok, _admitted} ->
        {:ok, state}

      {:error, _unread} = unread ->
        unread
    end
  end

  def take_open(%State{} = state, _module, {:end, finish}), do: {:end, state, finish}

  # The one wait on the harness: what the thread's movement and the
  # harness say, until a page's or the harness's call is proposed, or its
  # work ends. What it tells of its own work is taken here and while a
  # call runs (`harness_event/2`).
  # The thread's movement goes round again, which says it to the harness
  # once (`harness_round/1`), and an event whose write was not kept ends
  # the wait (`loop/1`).
  defp harness_wait(%State{watch: watch} = state) do
    turn_id = state.turn.id

    receive do
      {:moved, ^turn_id} ->
        {:continue, state}

      {Aqua.Harness, ^turn_id, {:ask, _steps}} ->
        {:continue, state}

      {Aqua.Harness, ^turn_id, {:end, _finish}} = ended ->
        harness_over(state, ended)

      {Aqua.Harness, ^turn_id, event} ->
        case harness_event(state, event) do
          %State{unkept: nil} = state -> harness_wait(state)
          unkept -> {:continue, unkept}
        end

      {:DOWN, ^watch, :process, _pid, _reason} = ended ->
        harness_over(state, ended)
    end
  end

  # The harness's end, read where the loop waits on it or while calls that
  # wait ran (`harness_gone/5`).
  defp harness_over(%State{} = state, {Aqua.Harness, _turn_id, {:end, finish}}),
    do: harness_end(state, finish)

  # Stopped on purpose: Stop stops the harness before it stops the turn,
  # which says nothing more in the thread (`conclude/2`).
  defp harness_over(%State{} = state, {:DOWN, _watch, :process, _pid, :normal}),
    do: {:halt, :stopped, state}

  defp harness_over(%State{} = state, {:DOWN, _watch, :process, _pid, _reason}),
    do: harness_ended(state, harness_reason(state, :ended))

  # What the harness tells of its work, whichever wait takes it: its start
  # taken, its usage, its own tools and its text, which committed already.
  # A start's close that could not be written, or read, is never dropped:
  # the loop returns at its next step, an end that could not be written
  # (`conclude/2`).
  defp harness_event(%State{} = state, {:took, taken}) do
    Enum.reduce(taken, state, fn {id, how}, state ->
      case admission(state) do
        {:ok, %{id: ^id, dispatch_state: "dispatched"} = start} ->
          word = if how == :started, do: "started", else: "went on"

          case close(state, start, nil, {:ok, "#{title(state)} #{word}"}) do
            {:ok, _} -> state
            {:error, taken} when taken in @taken -> %{state | unkept: :taken}
            _unkept -> %{state | unkept: :unkept}
          end

        {:ok, _closed_or_none} ->
          state

        {:error, _unread} ->
          %{state | unkept: :unkept}
      end
    end)
  end

  defp harness_event(%State{} = state, {:usage, _usage}) do
    announce(state, :usage, Tape.usage(guest(state), state.turn.thread_id))
    state
  end

  defp harness_event(%State{} = state, {:activity, activity}), do: native(state, activity)
  defp harness_event(%State{} = state, _text_or_ask), do: state

  # The harness is told that the turn's rows moved, once for each time the
  # loop is woken or waits again: it reads what it is owed from the rows
  # itself (`c:Aqua.Harness.moved/1`).
  defp owe(%State{harness: {module, handle}} = state) do
    :ok = module.moved(handle)
    state
  end

  defp owe(%State{} = state), do: state

  # The step that admits the turn's harness, if one was proposed.
  defp admission(%State{} = state) do
    key = Tape.admission_key(state.turn.id)

    case Tape.steps(guest(state), state.turn) do
      {:ok, steps} -> {:ok, Enum.find(steps, &(&1.idempotency_key == key))}
      {:error, _} = unread -> unread
    end
  end

  # What the harness is handed of the turn (`t:Aqua.Harness.work/0`): its
  # contexts, the turn as built and as this loop holds it, whose fence is
  # the one it acquired, the admitted step, what the work runs with and the
  # turn's rows as it reads them.
  defp work(%State{spec: spec} = state, admitted) do
    %{
      ctx: spec.ctx,
      guest: spec.guest,
      spec: spec,
      turn: state.turn,
      admitted: admitted,
      program: spec.program,
      agent: state.turn.agent,
      title: title(state),
      config: config(spec),
      system: spec.system,
      facts: spec.facts,
      tools: spec.tools,
      history: history(spec, state.turn),
      own?: match?(%{kind: "woke"}, spec.opening)
    }
  end

  # The turn's rows `keep?` keeps, and `handed`, rows to hand over beside
  # them, joined to the turn in one join before they are read
  # (`Aqua.Reader.join/5`), with their reading, which holds the zone the
  # turn's facts name.
  defp history(%Turn{guest: guest, zone: zone}, turn) do
    fn keep?, handed ->
      with {:ok, rows} <- Tape.projection(guest, turn),
           {:ok, joined} <- Reader.join(guest, turn, handed ++ Enum.filter(rows, keep?)),
           do: {:ok, %{rows: joined.rows, reading: %{joined.reading | zone: zone}}}
    end
  end

  defp title(%State{spec: spec}),
    do: spec.agent["title"] || spec.agent["name"]

  # The whole configuration the harness runs with: the agent's model and
  # every option its file and the turn name, none dropped, so a narrowing
  # option reaches the turn's start, which refuses, before writing, one the
  # wire does not take. An absent member is the harness's default.
  defp config(spec) do
    spec.brain_options
    |> Map.put("model", spec.model)
    |> Enum.reject(fn {_member, value} -> is_nil(value) or value == "" end)
    |> Map.new()
  end

  @doc false
  # What a step records of a call as it was bound, a model's (`ask/4`) or a
  # page's (`Aqua.PageCalls.proposal/3`): one recording, so a page's call is
  # recorded as Aqua's call of its kind is.
  @spec recorded(String.t(), {:ok, Call.t()} | {:error, term()}) :: map()
  def recorded(name, call) do
    {tool, action, kind, recovery, child, step_kind} =
      case call do
        {:ok, %Call{} = call} ->
          {call.tool, call.action, kind_of(call), recovery_of(call), child_id_for(call),
           step_kind(call)}

        {:error, _} ->
          {name, nil, "unknown", nil, nil, "tool"}
      end

    %{
      tool: tool,
      action: action,
      kind: kind,
      recovery: recovery,
      child_execution_id: child,
      step_kind: step_kind
    }
  end

  defp kind_of(%Call{kind: :hand, tool: tool, action: action}),
    do: to_string(Aqua.Kinds.kind_for(tool, action) || "unknown")

  defp kind_of(%Call{kind: :catalog, tool: tool, action: action}),
    do: to_string(Aqua.Kinds.kind_for(tool, action) || "unknown")

  defp kind_of(%Call{kind: :external}), do: "external"
  defp kind_of(%Call{kind: :launch}), do: "execute"
  defp kind_of(%Call{kind: kind}), do: to_string(kind)

  defp recovery_of(%Call{} = call), do: if(replay_safe?(call), do: "replay_safe", else: nil)

  defp child_id_for(%Call{kind: kind}) when kind in [:hand, :launch, :external],
    do: Prima.UUID7.execution_id()

  defp child_id_for(_call), do: nil

  defp step_kind(%Call{kind: :launch}), do: "launch"
  defp step_kind(%Call{kind: :ui}), do: "ui"
  defp step_kind(_call), do: "tool"

  # A child's read threads read from its row by the id the loop minted for
  # it. A row no longer held — retention prunes a terminal child while its
  # turn still runs — or one that cannot be read adds none.
  defp read_threads(state, child_id) when is_binary(child_id) do
    case Opus.read_threads(ctx(state), child_id) do
      {:ok, threads} -> threads
      {:error, _gone_or_unreadable} -> []
    end
  end

  defp read_threads(_state, _no_id), do: []

  # ---------------------------------------------------------------------------
  # Dispatch
  # ---------------------------------------------------------------------------

  # The runnable steps in source order; a group of reads runs beside
  # itself, everything else alone; a steer that arrived skips what has
  # not started.
  defp dispatch(%State{} = state, items) do
    {runnable, state} =
      Enum.reduce(items, {[], state}, fn item, acc -> decide(item, acc) end)

    case run_groups(state, Policy.group(Enum.reverse(runnable))) do
      {:halt, result, state} ->
        {:halt, result, state}

      {:ok, state} ->
        {:continue, state}
    end
  end

  # An ask names a tool its harness was handed, by the whole name it asked
  # by, or it is refused before anything else reads it: before it resolves,
  # so an unhanded ask that would not resolve is refused as unhanded too.
  # The refusal names the tool as the person's list does, by the key an
  # outside name spells (`Binding.host_name/1`), any other as it was asked.
  defp decide(%{step: step} = item, {_runnable, state} = acc) do
    name = Map.get(item, :asked)

    if unhanded?(state, step, name) do
      close(
        state,
        step,
        resolved(item),
        {:error, {:denied, "#{listed_as(name)} is not one of the tools this work has"}}
      )

      acc
    else
      decide_handed(state, item, acc)
    end
  end

  # A restricted turn runs replay-safe reads and nothing else — before the
  # policy can say otherwise.
  defp decide_handed(
         %State{restricted?: true},
         %{step: step, call: {:ok, %Call{} = call}} = item,
         {_runnable, state} = acc
       ) do
    if Policy.replay_safe?(call) do
      decide_open(item, acc)
    else
      close(
        state,
        step,
        call,
        {:error,
         {:denied,
          "#{Policy.label(call)} may not run: an earlier call's outcome is unknown, " <>
            "and until a new turn starts only replay-safe reads run"}}
      )

      acc
    end
  end

  defp decide_handed(_state, item, acc), do: decide_open(item, acc)

  defp listed_as(name) do
    case Binding.host_name(name) do
      {:ok, key} -> key
      :error -> name
    end
  end

  defp resolved(%{call: {:ok, %Call{} = call}}), do: call
  defp resolved(_item), do: nil

  # A call refused as it resolved never ran: it closes denied, as the
  # policy closes a call it refuses, in the refusal's sentence, and a page
  # is answered the refusal's class (`Aqua.PageCalls.answer/3`).
  defp decide_open(%{step: step, call: {:error, reason}}, {runnable, state}) do
    close(state, step, nil, {:error, {:denied, reason}})
    {runnable, state}
  end

  defp decide_open(%{step: step, call: {:ok, %Call{} = call}} = item, {runnable, state}) do
    decision =
      cond do
        refusal = flush_refusal(step, call) ->
          {:deny, refusal}

        true ->
          Policy.decide(call, state.spec.offered, place(state, step))
      end

    case decision do
      # A call that asks its person first runs once allowed: the question
      # is asked where it runs (`run_one/2`, `run_launch/2`).
      {:ask, _key, then} ->
        {[runnable_as(item, then) | runnable], state}

      {refused, message} when refused in [:deny, :refuse] ->
        close(state, step, call, {:error, {:denied, message}})
        {runnable, state}

      then ->
        {[runnable_as(item, then) | runnable], state}
    end
  end

  # A launch carries what its decision read to its dispatch, which holds
  # the run to it (`Aqua.Launch.run/3`).
  defp runnable_as(item, :run), do: item
  defp runnable_as(item, {:run, decided}), do: Map.put(item, :decided, decided)

  # Every group's outcome rides out: a group that stopped the turn on an
  # unknown outcome halts the dispatch with the pause it established.
  defp run_groups(%State{} = state, groups) do
    Enum.reduce_while(groups, {:ok, state}, fn group, {:ok, state} ->
      cond do
        steered?(state) ->
          _ = Tape.skip_steps(guest(state), state.turn, "a newer message arrived")
          {:halt, {:ok, state}}

        true ->
          case run_group(state, group) do
            {:ok, state} -> {:cont, {:ok, state}}
            {:halt, _result, _state} = halt -> {:halt, halt}
          end
      end
    end)
  end

  defp run_group(%State{} = state, {:launch, item}), do: run_launch(state, item)

  defp run_group(%State{} = state, {:exclusive, %{step: step} = item}) do
    if admission?(state, step), do: admit(state, item), else: run_exclusive(state, item)
  end

  defp run_group(%State{} = state, {:concurrent, items}) do
    state = activity(state, items, :running)
    cap = Prima.TurnStep.in_flight()
    {outcome, state} = run_concurrent(state, items, min(length(items), cap))
    state = activity(state, items, :done)

    case outcome do
      {:uncertain, step, reason, rest} -> stop_uncertain(state, step, reason, rest)
      {:left, key, rest} -> stop_left(state, key, rest)
      {:ended, ended} -> harness_over(state, ended)
      :ok -> {:ok, state}
    end
  end

  # The harness's own start, decided as any call is (`Aqua.Harness`):
  # dispatched here, in the loop's process, which holds the harness it
  # opens. Its step closes when the harness takes the work
  # (`harness_event/2`), or with the reason it could not open.
  defp admit(%State{} = state, %{step: step} = item) do
    state = activity(state, [item], :running)

    case Tape.mark_dispatched(guest(state), state.turn, step) do
      {:ok, step} ->
        case opened(state, step) do
          {:ok, state} ->
            {:ok, activity(state, [item], :done)}

          {:error, reason} ->
            {:halt, {:failed, reason}, state}

          {:end, state, done} when done == :done or elem(done, 0) == :done ->
            harness_end(state, done)

          {:end, state, {_refused_or_lost, reason}} ->
            sentence = Prima.Refusal.message(reason)

            case close(state, step, unwrap(item.call), {:error, sentence}) do
              {:ok, _} -> {:ok, activity(state, [item], :done)}
              {:error, taken} when taken in @taken -> {:halt, :cancelled, state}
              _unkept -> {:halt, {:unwritten, {:failed, sentence}}, state}
            end
        end

      {:error, :not_proposed} ->
        {:ok, activity(state, [item], :done)}

      {:error, reason} ->
        {:halt, {:failed, reason}, state}
    end
  end

  defp run_exclusive(%State{} = state, item) do
    state = activity(state, [item], :running)
    {answer, state} = worker(state, fn -> run_one(state, item) end)

    outcome =
      case answer do
        {:ok, {:uncertain, step, reason}} -> {:uncertain, step, reason}
        {:ok, {:left, _step, key}} -> {:left, key}
        {:ok, _} -> :ok
        {:exit, reason} -> settle_dead(state, item, reason)
      end

    state = activity(state, [item], :done)

    case outcome do
      {:left, key} ->
        stop_left(state, key, [])

      # A note's unknown outcome is recorded on it, and neither stops nor
      # restricts the turn.
      {:uncertain, %{purpose: "flush"} = step, reason} ->
        _ =
          close(
            state,
            step,
            unwrap(item.call),
            {:unknown, "the note's outcome is unknown: #{reason}"}
          )

        {:ok, state}

      {:uncertain, step, reason} ->
        stop_uncertain(state, step, reason, [])

      _ ->
        {:ok, state}
    end
  end

  # The reads of a group run beside each other, at most `cap` at once,
  # each in a worker of its own, waited for as `worker/2` waits: every
  # answer and death is attributed to its step as it arrives. The first
  # unknown outcome stops
  # the group — nothing more is started, and what still runs is handed
  # back to be cancelled once the turn's stop is durable.
  defp run_concurrent(%State{} = state, items, cap) do
    collect(state, items, %{}, cap)
  end

  defp collect(state, [], running, _cap) when map_size(running) == 0, do: {:ok, state}

  # A call that waits, with a post its turn has not read as it starts
  # (`early?/2`), is woken at once: the gate decides it first, and answers
  # it early only once its handler waits (`Aqua.Ops.wake_call/1`).
  defp collect(state, pending, running, cap) when map_size(running) < cap and pending != [] do
    [item | rest] = pending
    task = Aqua.Loop.Worker.async(fn -> run_one(state, item) end)
    if early?(state, item), do: Aqua.Ops.wake_call(task.pid)
    collect(state, rest, Map.put(running, task.ref, %{item: item, task: task}), cap)
  end

  defp collect(state, pending, running, cap) do
    turn_id = state.turn.id
    watch = state.watch
    # A call that waits ends only by its answer, so the harness's end is
    # taken while one runs: it ends every one, and is read again where the
    # loop waits on the harness, which ends the turn saying why.
    waiting? = Enum.any?(running, fn {_ref, %{item: item}} -> waits?(item) end)

    receive do
      {ref, result} when is_map_key(running, ref) ->
        Process.demonitor(ref, [:flush])
        {%{item: item}, running} = Map.pop(running, ref)

        case result do
          {:uncertain, step, reason} ->
            {{:uncertain, step, reason, Map.values(running) ++ pending_items(pending)}, state}

          {:left, _step, key} ->
            {{:left, key, Map.values(running) ++ pending_items(pending)}, state}

          _ ->
            collect(state, pending, running, cap)
        end
        |> tap(fn _ -> item end)

      {:DOWN, ref, :process, _pid, reason} when is_map_key(running, ref) ->
        {%{item: item}, running} = Map.pop(running, ref)

        case settle_dead(state, item, reason) do
          {:uncertain, step, why} ->
            {{:uncertain, step, why, Map.values(running) ++ pending_items(pending)}, state}

          _ ->
            collect(state, pending, running, cap)
        end

      {:moved, ^turn_id} ->
        for {_ref, %{item: item, task: task}} <- running,
            early?(state, item),
            do: Aqua.Ops.wake_call(task.pid)

        state |> owe() |> collect(pending, running, cap)

      {Aqua.Harness, ^turn_id, {:end, _finish}} = ended when waiting? ->
        harness_gone(state, ended, pending, running, cap)

      {:DOWN, ^watch, :process, _pid, _reason} = ended when waiting? ->
        harness_gone(state, ended, pending, running, cap)

      {Aqua.Harness, ^turn_id, {kind, _} = event} when kind in @told ->
        state |> harness_event(event) |> collect(pending, running, cap)
    end
  end

  defp pending_items(pending), do: Enum.map(pending, &%{item: &1, task: nil})

  # The harness ended while calls that wait ran: each is stopped and its
  # step closed once, as a call that did not finish, and the turn ends
  # saying why (`harness_over/2`) once what else runs has answered. A call
  # not yet started is never started: it is left proposed, which the
  # turn's end settles, so no call starts after the end is read.
  defp harness_gone(state, ended, pending, running, cap) do
    running
    |> Enum.reduce_while({:ok, running}, fn {ref, %{item: item, task: task}}, {:ok, left} ->
      if waits?(item) do
        case stopped(state, task, item) do
          {:uncertain, step, why} -> {:halt, {:uncertain, step, why, Map.delete(left, ref)}}
          _answered -> {:cont, {:ok, Map.delete(left, ref)}}
        end
      else
        {:cont, {:ok, left}}
      end
    end)
    |> case do
      {:ok, running} ->
        case collect(state, [], running, cap) do
          {:ok, state} -> {{:ended, ended}, state}
          uncertain -> uncertain
        end

      {:uncertain, step, why, running} ->
        {{:uncertain, step, why, Map.values(running) ++ pending_items(pending)}, state}
    end
  end

  # In a worker: the step is dispatched, run, and closed with what it
  # answered. A step that is no longer proposed (skipped, superseded)
  # runs nothing. An outcome that cannot be known is not closed here: it
  # is reported, and the loop stops the turn on it.
  defp run_one(%State{} = state, %{step: step, call: {:ok, %Call{} = call}} = item) do
    case still_offered(state, item, call) do
      :ok -> dispatch_one(state, step, call)
      {:ask, key} -> asked_then(state, step, call, key, fn -> dispatch_one(state, step, call) end)
      {:denied, message} -> settle_denied(state, step, call, message)
    end
  end

  # A call under `manual` runs once its person allowed its step's
  # `tool <key>` question; refused, it closes denied as a refused call
  # does. An unwatched turn's question is left: the step closes refused
  # in the gate's words for a call with no answer, and the turn stops at
  # it (`{:left, step, key}`).
  defp asked_then(%State{} = state, step, call, key, run) do
    case asked(state, step, call, key) do
      :allowed ->
        run.()

      :left ->
        case settle_denied(state, step, call, ask_words(:left, key)) do
          :ok -> {:left, step, key}
          uncertain -> uncertain
        end

      refused ->
        settle_denied(state, step, call, ask_words(refused, key))
    end
  end

  # What a call its person did not allow closes with.
  defp ask_words(:denied, key), do: "Its person said no to #{key}, so it did not run."
  defp ask_words(:left, key), do: turn_words({:tool_unanswered, key})
  defp ask_words({:refused, reason}, _key), do: turn_words(reason)

  @doc """
  How long a call that waits on its person may wait for the answer, in
  milliseconds: a watched turn's step question (`asked/4`), and a program's
  own question to its person in any turn (`Aqua.Harness.Program`). They
  part on an unwatched turn: its step question is left on its person's
  screens and the turn stops at once, since the question outlives the turn
  and is answered there; a program's question dies with the session that
  asked it, so it cannot be left, and waits instead, the thread reading
  Needs you.
  """
  @spec ask_wait_ms() :: pos_integer()
  def ask_wait_ms do
    Prima.TestSeam.value(@ask_deadline_s * 1_000, fn ->
      Application.get_env(:cyfr, :ask_wait_ms, @ask_deadline_s * 1_000)
    end)
  end

  # The step's question, asked by the soul with the person's Aqua as its
  # caller of the turn's person, watched as the turn's origin says
  # (`Sanctum.Questions.ask_step/3`). One that opens is read again every
  # `@ask_poll_ms` until it is answered, while the turn waits on it;
  # a Stop ends the worker that waits. Past its deadline it can no longer
  # be answered, and is taken as left.
  defp asked(%State{} = state, step, call, key) do
    deadline = DateTime.add(DateTime.utc_now(), ask_wait_ms(), :millisecond)

    request = %{
      line: {:tool, key},
      summary: summary_text(state.spec.agent["title"] || "Aqua", key),
      operation: operation_text(key, call.args),
      masked: false,
      # The same key and arguments, rebuilt on a resume, take the same
      # digest, so the step is answered by the question it asked already.
      request_digest:
        :sha256
        |> :crypto.hash(:erlang.term_to_binary({key, call.args}, [:deterministic]))
        |> Base.encode16(case: :lower)
    }

    ctx(state)
    |> Sanctum.Questions.ask_step(
      %{turn_id: state.turn.id, step_id: step.id, deadline: deadline},
      request
    )
    |> answered(ctx(state), deadline)
  end

  defp answered({:answer, :allowed}, _ctx, _deadline), do: :allowed
  defp answered({:answer, {:allowed, _entry}}, _ctx, _deadline), do: :allowed
  defp answered({:answer, :denied}, _ctx, _deadline), do: :denied
  defp answered({:answer, :asked}, _ctx, _deadline), do: :left
  defp answered({:answer, {:none, reason}}, _ctx, _deadline), do: {:refused, {:none, reason}}

  defp answered({:pending, ref}, ctx, deadline) do
    if DateTime.compare(DateTime.utc_now(), deadline) == :lt do
      Process.sleep(@ask_poll_ms)
      answered(Sanctum.Questions.decision(ctx, ref), ctx, deadline)
    else
      :left
    end
  end

  # What the card says: the member asks to call the key. A card's words
  # are written to the question's own rule (`Sanctum.Questions.text_rule/0`),
  # so every call asks: a character the rule refuses is shown as its JSON
  # escape, a backslash, `u` and four hexadecimal digits, so the person
  # sees it is there, and a summary over the rule's length keeps the key
  # whole and shortens the member's title, or itself, to an ellipsis.
  defp summary_text(title, key) do
    %{summary_max: limit, summary_refuses: refuses} = Sanctum.Questions.text_rule()
    tail = " asks to call " <> escaped(key, refuses)
    room = max(limit - length(String.codepoints(tail)), 1)
    shortened(shortened(escaped(title, refuses), room) <> tail, limit)
  end

  # What the card shows of the call: its key, then its arguments as the
  # model wrote them.
  defp operation_text(key, args) do
    %{operation_refuses: refuses} = Sanctum.Questions.text_rule()

    text =
      case Jason.encode(args, pretty: true) do
        {:ok, json} -> key <> "\n" <> json
        {:error, _not_json} -> key
      end

    escaped(text, refuses)
  end

  defp escaped(text, refused), do: Regex.replace(refused, text, &escape/1)

  # One character as JSON writes it escaped: a pair of UTF-16 halves
  # past the first plane.
  defp escape(<<point::utf8>>) when point > 0xFFFF do
    over = point - 0x10000
    escape_unit(0xD800 + Bitwise.bsr(over, 10)) <> escape_unit(0xDC00 + Bitwise.band(over, 0x3FF))
  end

  defp escape(<<point::utf8>>), do: escape_unit(point)

  defp escape_unit(unit),
    do: "\\u" <> String.pad_leading(Integer.to_string(unit, 16), 4, "0")

  # At most `limit` characters, as the rule counts them (code points),
  # the last an ellipsis when any were cut.
  defp shortened(text, limit) do
    points = String.codepoints(text)

    if length(points) <= limit,
      do: text,
      else: Enum.join(Enum.take(points, limit - 1)) <> "…"
  end

  # The loop decides from a snapshot `Turn.build/3` took. The person's
  # browser setting is live, and reaches no loop already running — so the
  # window between a response landing and its calls dispatching, and the
  # window while an earlier call of the same response runs, belonged to a
  # setting that may have gone. Every call is decided again as it
  # dispatches, on the offered set as it stands now.
  defp still_offered(%State{spec: spec} = state, item, %Call{} = call) do
    case Policy.decide(call, Turn.current_offered(spec), place(state, item.step)) do
      :run -> :ok
      {:run, _decided} -> :ok
      {:ask, key, _then} -> {:ask, key}
      {_refused, message} -> {:denied, message}
    end
  end

  # Where a call is made (`Aqua.Loop.Policy.decide/3`): the member's title
  # a refusal names and the soul's `tools_mode`, as the turn's pinned
  # agent holds it. The host's `program.start` of a program brain is the
  # brain's own start, not a call of its job, so no offered set refuses it
  # and it asks nothing.
  defp place(%State{} = state, step) do
    if admission?(state, step),
      do: Keyword.put(place(state), :host_start, true),
      else: place(state)
  end

  defp place(%State{spec: spec}),
    do: [
      title: spec.agent["title"],
      tools_mode: spec.agent["tools_mode"]
    ]

  # The harness's own start (`Aqua.Harness`), a rule about the step: the
  # turn's admission, by its key.
  defp admission?(%State{turn: turn}, %{idempotency_key: key}),
    do: key == Tape.admission_key(turn.id)

  defp admission?(_state, _step), do: false

  # An ask is decided only if the whole name it asked by is one of the
  # tools the engine handed its harness at its open (`work.tools`),
  # whatever the harness was started with: checked each time it is decided,
  # first. A page's call is no ask, the admission is the harness's own
  # start, and a call whose row names nothing is answered as it resolves.
  defp unhanded?(%State{spec: spec} = state, %{purpose: purpose} = step, name)
       when purpose != "page" and is_binary(name) do
    not admission?(state, step) and not Enum.any?(spec.tools, &(&1["name"] == name))
  end

  defp unhanded?(_state, _step, _name), do: false

  # An ask of a note flush's step (`Aqua.Harness.Api`) runs `notes.keep`
  # alone, a note this large at most: a rule of the asking step's purpose.
  defp flush_refusal(
         %{purpose: "flush"},
         %Call{kind: :catalog, tool: tool, action: action} = call
       )
       when {tool, action} == @flush_call do
    content = call.args["content"]

    if is_binary(content) and byte_size(content) > @flush_note_max_bytes,
      do: "a note kept before a summary holds at most #{@flush_note_max_bytes} bytes"
  end

  defp flush_refusal(%{purpose: "flush"}, %Call{}),
    do: "only #{@flush_name} runs while the thread is summarized"

  defp flush_refusal(_step, _call), do: nil

  defp settle_denied(%State{} = state, step, %Call{} = call, message) do
    case close(state, step, call, {:error, {:denied, message}}) do
      {:ok, _closed} -> :ok
      other -> {:uncertain, step, describe({:result_lost, other})}
    end
  end

  defp dispatch_one(%State{} = state, step, %Call{} = call) do
    case Tape.mark_dispatched(guest(state), state.turn, step) do
      {:ok, step} ->
        case normalise(execute(state, step, call)) do
          # A hand's child read what its row holds whatever its outcome: an
          # unknown one joins it too, as a dead worker's does.
          {:uncertain, reason} ->
            _ = Tape.join_threads(guest(state), state.turn, unknown_threads(state, step, call))
            {:uncertain, step, describe(reason)}

          result ->
            case close(state, step, call, result, result_threads(state, step, call, result)) do
              {:ok, _closed} ->
                :ok

              other ->
                # The canonical result is what the next round reads. Without
                # it the step stays dispatched, the model is handed a
                # synthetic "outcome is unknown", and the turn finishes as
                # though the call had answered. That is the uncertain path,
                # and it stops the turn.
                {:uncertain, step, describe({:result_lost, other})}
            end
        end

      {:error, :not_proposed} ->
        :skipped

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp execute(%State{} = state, _step, %Call{kind: :ui, args: args}) do
    with {:ok, intent} <- Aqua.Intents.validate(args),
         :ok <- showable(ctx(state), intent) do
      announce(state, :intents, %{
        intents: [intent],
        user_id: ctx(state).user_id,
        message_id: state.turn.message_id
      })

      {:ok, "done"}
    end
  end

  defp execute(
         %State{} = state,
         %{purpose: purpose},
         %Call{
           kind: :catalog,
           tool: "schedule",
           action: "create",
           args: %{"reference" => reference} = args
         }
       )
       when purpose != "page" and reference != @aqua_line,
       do: schedule_form(state, args)

  # A member's listing names the tools its turn was handed and nothing
  # else (`Aqua.Loop.Request.tools/2`): what a model is shown is Aqua's to
  # control, so the gate is never asked for the catalog's.
  defp execute(
         %State{spec: spec},
         _step,
         %Call{kind: :catalog, tool: "tools", action: "list"} = call
       ) do
    case Map.delete(call.args, "action") do
      empty when map_size(empty) == 0 ->
        {:ok, %{tools: Enum.map(spec.tools, &listed/1)}}

      # The caller's mistake, refused as the gate refuses an argument an
      # operation does not declare.
      _args ->
        reason =
          {:invalid_argument,
           "tools.list takes no arguments: it lists the tools this member is offered"}

        {:error, %{Sanctum.Refusals.classify(reason) | stage: :admission}}
    end
  end

  defp execute(%State{} = state, step, %Call{} = call), do: dispatch_call(state, step, call)

  # A handed tool as MCP's Tool object, the shape `tools.list` answers.
  defp listed(%{"name" => name, "description" => description, "parameters" => schema}),
    do: %{"name" => name, "description" => description, "inputSchema" => schema}

  # A thread's link names a thread the turn's person may open as their
  # press would: one of their athanor's not archived, or a chat they sit
  # in that neither they nor its people archived, read through their own
  # seat. Any other is
  # refused in one sentence, the same for one that is gone, archived or
  # another person's, so the refusal tells nothing of whose it is.
  defp showable(ctx, %{thread: "sth_" <> _ = id}) do
    case Sanctum.SharedThreads.get(ctx.instance, ctx.user_id, id) do
      {:ok, %{status: "active", archived_by_you: false}} -> :ok
      _gone -> {:error, {:invalid_argument, @no_thread_shown}}
    end
  end

  defp showable(ctx, %{thread: id}) do
    case Tape.thread(ctx, id) do
      {:ok, %{archived_at: nil}} -> :ok
      _gone -> {:error, {:invalid_argument, @no_thread_shown}}
    end
  end

  defp showable(_ctx, _intent), do: :ok

  # A reagent's schedule asked by the turn, offered to the sender as the
  # form they press Create on: a link, as any page pointed at is.
  defp schedule_form(%State{} = state, args) do
    with :ok <- form_holds(args),
         path = "/schedules?" <> URI.encode_query(form_query(state, args), :www_form),
         :ok <- form_fits(state, path),
         {:ok, link} <- Aqua.Intents.validate(%{"kind" => "ui.navigate", "path" => path}) do
      announce(state, :intents, %{intents: [link], user_id: ctx(state).user_id})

      {:ok, @schedule_form_offered}
    end
  end

  defp form_holds(%{"at" => _}), do: {:error, @schedule_form_once}

  defp form_holds(args) do
    case Map.keys(args) -- @schedule_form_args do
      [] ->
        # In the form's order, so one ask is always refused for the same field.
        Enum.find_value(@schedule_form_args, :ok, fn key ->
          case is_map_key(args, key) && form_value(key, args[key], args) do
            {:error, said} -> {:error, "#{@schedule_form_holds}; #{said}"}
            _held -> nil
          end
        end)

      unheld ->
        {:error, "#{@schedule_form_holds}, not #{Enum.join(Enum.sort(unheld), ", ")}"}
    end
  end

  # Whether one asked value is as the form takes it: nil when it is, else
  # what is wrong with it.
  defp form_value("input", %{"function" => function, "args" => call_args} = input, _args)
       when map_size(input) == 2 do
    case Prima.Call.new(function, call_args) do
      {:ok, _call} -> nil
      {:error, :function} -> {:error, "input's function is a canonical name, as api#fetch"}
      {:error, :args} -> {:error, "input's args are a JSON object"}
    end
  end

  defp form_value("input", _input, _args),
    do: {:error, "input must be exactly {\"function\": name, \"args\": {…}}"}

  defp form_value("quiet", value, _args) when is_boolean(value), do: nil
  defp form_value("quiet", _value, _args), do: {:error, "quiet is true or false"}

  defp form_value("missed_runs", value, _args) when value in ["skip", "catch_up"], do: nil
  defp form_value("missed_runs", _value, _args), do: {:error, "missed_runs is skip or catch_up"}

  defp form_value("catch_up_limit", limit, %{"missed_runs" => "catch_up"})
       when is_integer(limit),
       do: nil

  defp form_value("catch_up_limit", _limit, _args),
    do: {:error, "catch_up_limit is a whole number, with missed_runs catch_up"}

  # Every field but the arguments is a single line input, which drops a
  # line break; no control character is shown as asked.
  defp form_value(key, value, _args) when is_binary(value) do
    if String.match?(value, ~r/\p{Cc}/u),
      do: {:error, "#{key} is one line, with no line break or other control character"}
  end

  defp form_value(key, _value, _args), do: {:error, "#{key} is text"}

  # The form's query for an ask `form_holds/1` passed, each value as the
  # form shows it, and the turn that asks, whose thread and agent the
  # schedule is made for (`Opus.Schedules.Provider`).
  defp form_query(%State{turn: turn}, args) do
    input = Map.get(args, "input", %{})

    [
      {"new", ""},
      {"asked_by_turn", turn.id},
      {"name", args["name"]},
      {"cron_expression", args["cron_expression"]},
      {"reference", args["reference"]},
      {"function", input["function"]},
      {"args", input["args"] && Jason.encode!(input["args"])},
      {"quiet", if(is_boolean(args["quiet"]), do: to_string(args["quiet"]))},
      {"missed_runs", args["missed_runs"]},
      {"catch_up_limit", args["catch_up_limit"] && Integer.to_string(args["catch_up_limit"])}
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  # The request line a browser sends to open the address, under the
  # athanor's route as the console spells it (`PrismWeb.Focus.path/2`),
  # read in whole by a listener only up to its bound.
  defp form_fits(%State{} = state, path) do
    ctx = ctx(state)

    with {:ok, athanor} <- Sanctum.Tenancy.Athanors.get(ctx.instance, ctx.athanor_id) do
      line =
        "GET /a/" <> Sanctum.Tenancy.Athanors.route_slug(athanor) <> path <> " HTTP/1.1\r\n"

      if byte_size(line) <= Application.fetch_env!(:cyfr, :max_request_line_length),
        do: :ok,
        else: {:error, @schedule_form_long}
    end
  end

  defp dispatch_call(%State{spec: spec} = state, step, %Call{} = call) do
    Binding.dispatch(call, %{
      ctx: guest(state),
      root_ctx: ctx(state),
      servers: spec.servers,
      turn: state.turn,
      playground: Aqua.Hands.playground_folder(spec.thread),
      # A page's call is the page's, not the turn's own: the gate stamps it,
      # and a hand a tincture's page runs is that tincture's.
      called_by_page: step.purpose == "page",
      page_tincture: page_tincture(state, step),
      execution_id: step.child_execution_id,
      step: %{id: step.id, generation: step.generation},
      cancel_handle: handle(state, step)
    })
  end

  # The tincture whose page made a page's call, as its row names it
  # (`Aqua.PageCalls.row/1`), or nil: a plain page's, and any other step.
  defp page_tincture(state, %{purpose: "page", message_id: id}) when is_binary(id) do
    with {:ok, row} <- Tape.message(guest(state), id),
         reference when is_binary(reference) <- Tape.payload(row)["tincture"],
         {:ok, %{kind: "t", namespace: publisher, name: name}} <- Prima.EntryRef.parse(reference) do
      %{publisher: publisher, name: name}
    else
      _plain_or_unread -> nil
    end
  end

  defp page_tincture(_state, _step), do: nil

  # The threads a dispatched call's result joins to its turn.
  defp result_threads(state, step, call, result),
    do: Policy.threads_of(call, result, guest(state)) ++ unread_threads(state, step, call, result)

  # A hand's child read threads its answer does not carry
  # (`Policy.threads_of/3` joins carried ones): read from the child's row,
  # none when the row is gone or unreadable. A refusal made before any
  # attempt existed reads nothing.
  defp unread_threads(state, step, %Call{kind: :hand}, result) do
    case Policy.child_threads(result) do
      :unknown -> read_threads(state, step.child_execution_id)
      _carried_or_nothing_ran -> []
    end
  end

  defp unread_threads(_state, _step, %Call{}, _result), do: []

  defp unknown_threads(state, step, %Call{kind: :hand}),
    do: read_threads(state, step.child_execution_id)

  defp unknown_threads(_state, _step, %Call{}), do: []

  # One outcome vocabulary at the loop's boundary: an effect that may
  # have happened with no result (`uncertain`), one that happened whose
  # result could not be kept (`result_lost`), one whose ending could not
  # be recorded (`not_recorded`) — all unknown outcomes to the turn.
  defp normalise({:error, {:uncertain, reason}}), do: {:uncertain, reason}
  defp normalise({:error, {:result_lost, reason}}), do: {:uncertain, reason}
  defp normalise({:error, {:not_recorded, reason}}), do: {:uncertain, reason}
  defp normalise(other), do: other

  # The step's result row and outcome: `ok`, `error`, `denied` for a
  # refusal by the policy, the chain or an outside server's owner,
  # `skipped` for a call not started,
  # or `uncertain` for a call closed with its outcome unknown — with the
  # threads the result carries, joined in the same transaction.
  defp close(%State{} = state, step, call, result, threads \\ []) do
    {outcome, text, error?} =
      case result do
        {:unknown, message} ->
          {"uncertain", message, true}

        {:skipped, message} ->
          {"skipped", message, true}

        {:error, {:denied, reason}} ->
          {"denied", describe(reason), true}

        # A run's authority denied the call, answered by its admission, or
        # the gate refused it a place among the turn's calls: the step
        # closes `denied`, in the table's sentence for it.
        {:error, {:invoke_denied, _reason} = denied} ->
          {"denied", Prima.Refusal.message(denied), true}

        {:error, %Prima.Refusal{stage: :admission, reason: {:invoke_denied, _}} = refusal} ->
          {"denied", refusal.message, true}

        # An outside server that moved since the turn read its tools: its
        # call is refused before anything reaches the server, in the
        # table's sentence, never as the server's own failure.
        {:error, %Prima.Refusal{reason: {:server_moved, _}} = refusal} ->
          {"denied", refusal.message, true}

        {:error, {:server_moved, _} = moved} ->
          {"denied", Prima.Refusal.message(moved), true}

        {:error, {:launch, reason}} ->
          {"error", describe(reason), true}

        {:error, message} when is_binary(message) ->
          {"error", message, true}

        {:error, %Prima.Refusal{stage: :admission, reason: message}} when is_binary(message) ->
          {"error", message, true}

        {:ok, text} when is_binary(text) ->
          {"ok", text, false}

        other ->
          %{text: text, is_error: error?} = render(call, other)
          {if(error?, do: "error", else: "ok"), text, error?}
      end

    Tape.close_step(guest(state), state.turn, step, outcome, %{
      result:
        result_row(
          state,
          step,
          call,
          outcome,
          page_value(call, result),
          text,
          proposed(call, result, %{
            "tool_call_id" => call && call.tool_call_id,
            "name" => call && call.model_name,
            "is_error" => error?
          })
        ),
      execution_id: step.child_execution_id,
      error: if(error?, do: step_error(result, text), else: nil),
      threads: threads
    })
  end

  # A step's error is the refusal's sentence: what a page's box says is in
  # its result alone, as what a read of the page answers is.
  defp step_error({:error, %Prima.Refusal{reason: {:page_box, _}} = refusal}, _text),
    do: refusal.message

  defp step_error(_result, text), do: text

  # A page's call is answered in the wire's shape (`Aqua.PageCalls.answer/3`):
  # its result row is the answer the page is handed. A page is no model:
  # its answer holds no frame, and no thread's mark. A model's result row
  # keeps the answer as it came and the frame it reads in (`frame/3`),
  # which the reader draws (`Aqua.Reader.result/2`), and a pack or a share
  # a chain offered keeps the offer its thread shows the person.
  defp result_row(state, %{purpose: "page"}, _call, outcome, result, text, payload) do
    {status, body} = Aqua.PageCalls.answer(outcome, result, text)
    mark = Reader.mark(ctx(state).instance, state.turn.thread_id)

    with_status(%{
      content: Reader.unmarked(body, mark),
      payload: Map.put(payload, "status", status)
    })
  end

  defp result_row(_state, _step, call, outcome, result, text, payload) do
    row =
      case frame(call, outcome, result) do
        nil -> %{content: text, payload: payload}
        {nil, frame} -> %{content: text, payload: Map.put(payload, "frame", frame)}
        {answer, frame} -> %{content: answer, payload: Map.put(payload, "frame", frame)}
      end

    with_status(row)
  end

  # A result that offers a pack or a share is `proposed`, the status the
  # thread finds its card by.
  defp with_status(%{payload: %{"proposal" => %{}}} = row),
    do: Map.put(row, :status, "proposed")

  defp with_status(row), do: row

  # The frame a model's result reads in, by what the answer is
  # (`Aqua.Loop.Policy.answer_of/1`) and who wrote it: a scroll read, as
  # its body and its files' names, in a scroll's frame; another file of
  # its pack read by its path, and an outside answer,
  # and an outside source's own words for why it failed
  # (`Prima.Refusal.outside?/1`), in the outside frame, as is an answer of
  # CYFR's own that holds outside words. CYFR's own answers else,
  # and every refusal, skip and unknown outcome CYFR wrote, are unframed.
  defp frame(nil, _outcome, _result), do: nil

  defp frame(%Call{} = call, outcome, result) do
    case {Policy.answer_of(call), outcome, result} do
      # One file of a scroll's pack, read by its path: only a scroll's
      # `SKILL.md` is instructions, so any other file is outside material.
      {:scroll, "ok", {:ok, %{path: path}}} when is_binary(path) ->
        {nil, %{"kind" => "outside", "name" => call.model_name}}

      {:scroll, "ok", {:ok, %{"path" => path}}} when is_binary(path) ->
        {nil, %{"kind" => "outside", "name" => call.model_name}}

      {:scroll, "ok", {:ok, %{} = answer}} ->
        %{name: name, body: body, files: files, revision: revision} = scroll_of(answer)

        {body,
         %{"kind" => "scroll", "name" => name, "files" => files, "content_digest" => revision}}

      {:outside, "ok", _answer} ->
        {nil, %{"kind" => "outside", "name" => call.model_name}}

      # A thread's posts with what a schedule's run came to among them.
      {:own, "ok", {:ok, %{} = answer}} ->
        posts = List.wrap(answer[:messages] || answer[:results])

        if Enum.any?(posts, &match?(%{outside: true}, &1)),
          do: {nil, %{"kind" => "outside", "name" => call.model_name}}

      {:outside, "error", {:error, reason}} ->
        if Prima.Refusal.outside?(reason),
          do: {nil, %{"kind" => "outside", "name" => call.model_name}}

      _unframed ->
        nil
    end
  end

  defp scroll_of(answer) do
    answer = answer |> Jason.encode!() |> Jason.decode!()

    %{
      name: answer["name"] || "",
      body: answer["content"] || "",
      files: List.wrap(answer["resources"]),
      revision: answer["content_digest"]
    }
  end

  # A pack a chain's `aqua.skill_pack` offered from a GitHub repository,
  # kept on its result row from the call's own arguments, which the
  # provider held to the offer's grammar before it answered: the
  # repository, ref and folder the person's Read its sheet composes the
  # one archive address from, and the pack's name. A proposal that holds
  # `repo` is a pack offer; it holds no address.
  defp proposed(
         %Call{
           kind: :catalog,
           tool: "aqua",
           action: "skill_pack",
           args: %{
             "name" => name,
             "owner" => owner,
             "repo" => repo,
             "ref" => ref,
             "folder" => folder
           }
         },
         {:ok, %{}},
         payload
       ) do
    Map.put(payload, "proposal", %{
      "pack" => name,
      "owner" => owner,
      "repo" => repo,
      "ref" => ref,
      "folder" => folder
    })
  end

  # A share of one of the person's tinctures with a shared thread, or with
  # everyone on this CYFR when the answer names no thread, which a chain's
  # `aqua.share_offer` offered, kept on its result row from the provider's
  # answer: the tincture by its publisher and name, and the thread, if
  # any, which the person's own sheet shares it with on their confirm.
  defp proposed(
         %Call{kind: :catalog, tool: "aqua", action: "share_offer"},
         {:ok, %{} = answer},
         payload
       ) do
    case answer |> Jason.encode!() |> Jason.decode!() do
      %{"offered" => tincture, "thread" => thread}
      when is_binary(tincture) and is_binary(thread) ->
        Map.put(payload, "proposal", %{"share" => %{"tincture" => tincture, "thread" => thread}})

      %{"offered" => tincture} = everyone
      when is_binary(tincture) and not is_map_key(everyone, "thread") ->
        Map.put(payload, "proposal", %{"share" => %{"tincture" => tincture}})

      _not_offered ->
        payload
    end
  end

  defp proposed(_call, _result, payload), do: payload

  # A page is handed a hand's result as a page's call of a reagent is
  # handed it: the result itself (`Aqua.PageCalls.answer/3`).
  defp page_value(%Call{kind: :hand}, {:ok, %{output: output}}), do: {:ok, output}
  defp page_value(_call, result), do: result

  defp render(nil, {:error, reason}), do: %{text: describe(reason), is_error: true}
  defp render(%Call{} = call, result), do: Binding.render(call, result)

  # A worker that died: a step it never dispatched is
  # skipped; a dispatched one has what it started stopped, then settles by
  # `Prima.TurnStep.unresolved/1` — one safe to run again closes as an
  # error the model may retry, a flush's closes with its outcome unknown, and one whose effect is unknown is reported
  # (`:report`, the default) so the loop stops the turn on it, or marked in
  # place (`:mark`) once the turn's stop already covers it.
  defp settle_dead(%State{} = state, %{step: step, call: call}, reason, mode \\ :report) do
    guest = guest(state)

    case Tape.step(guest, step.id) do
      {:ok, %{dispatch_state: "proposed"} = fresh} ->
        _ =
          Tape.close_step(guest, state.turn, fresh, "skipped", %{
            result: %{content: "the call was not started", payload: %{"skipped" => true}}
          })

        :ok

      {:ok, %{dispatch_state: "dispatched"} = fresh} ->
        # What the step started stops before the step settles: its child
        # execution, and the in-process handler the gate runs under the
        # step's handle. The handler also stops with the worker that
        # claimed it (`Sanctum.RunningTasks`), on that server's own
        # schedule; the cancel here orders its stop before the settlement.
        # The handle is the dead worker's own generation's, so a successor
        # generation's call is untouched.
        if id = cancellable(fresh), do: Opus.cancel(ctx(state), id)
        Aqua.Ops.cancel_call(ctx(state).instance, handle(state, step))

        why = describe(reason)
        # A dead waiter handed back no completion result, so what its run
        # read comes from the child's row.
        threads = read_threads(state, fresh.child_execution_id)

        case Prima.TurnStep.unresolved(fresh) do
          :uncertain ->
            _ = Tape.join_threads(guest, state.turn, threads)
            unknown(state, fresh, why, mode)

          :unknown ->
            _ =
              close(
                state,
                fresh,
                unwrap(call),
                {:unknown, "the outcome is unknown: #{why}"},
                threads
              )

            :ok

          _replay ->
            _ =
              close(
                state,
                fresh,
                unwrap(call),
                {:error, "the call did not finish: #{why}"},
                threads
              )

            :ok
        end

      _ ->
        :ok
    end
  end

  defp unknown(_state, step, reason, :report), do: {:uncertain, step, reason}

  defp unknown(%State{} = state, step, reason, :mark) do
    _ = Tape.mark_uncertain(guest(state), state.turn, step, reason)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Stopping on an unknown outcome
  # ---------------------------------------------------------------------------

  # The one sequence for every path: the durable stop first
  # — the step's mark, the cancel-marks, the skips, the covering aborted
  # row and the pause in one transaction — then the siblings still
  # running are cancelled and settled against it, and the pause rides out
  # of the dispatch.
  # The turn's harness is stopped first: a call it runs is stopped and its
  # step closed before the pause is written (`c:Aqua.Harness.stop/2`).
  defp stop_uncertain(%State{} = state, step, reason, rest) do
    :ok = stop_harness(ctx(state).instance, state.turn.id, :ended)

    case pause_uncertain(state, step, reason) do
      {:ok, state} ->
        cancel_rest(state, rest)
        {:halt, {:paused, :uncertain}, %{state | restricted?: true}}

      {:error, error} ->
        {:halt, {:failed, error}, state}
    end
  end

  # An unwatched turn's call whose question was left: the turn stops at
  # it. What else of the response still runs is cancelled, what has not
  # started is skipped, and the turn ends saying its person has not
  # answered, the question waiting on their screens: its end tells its
  # thread in one line, since nobody watched it.
  defp stop_left(%State{} = state, key, rest) do
    cancel_rest(state, rest)
    _ = Tape.skip_steps(guest(state), state.turn, "the turn stopped at a question to its person")
    line = Tape.end_line("Aqua " <> Prima.Question.Line.stopped("it", {:tool, key}))
    {:halt, {:failed, {:tool_unanswered, key}}, %{state | end_line: line}}
  end

  # The step's mark, the covering aborted row and the pause are one
  # transaction; the slot goes back once the rows moved. A move that fails
  # keeps the slot: the turn still runs.
  defp pause_uncertain(%State{} = state, step, reason) do
    case Tape.pause_uncertain(guest(state), state.turn, %{
           step_id: step.id,
           generation: step.generation,
           reason: reason,
           content: @aborted_content
         }) do
      {:ok, %{turn: paused}} ->
        release(state)
        {:ok, %{state | turn: paused, slot: nil}}

      {:error, _} = error ->
        error
    end
  end

  # What the group still had in flight when it stopped: each worker killed
  # before its child execution is cancelled, since a cancelled child answers
  # the worker waiting on it; each nested handler stopped by its handle;
  # then the step settled against the boundary.
  defp cancel_rest(%State{} = state, rest) do
    Enum.each(rest, fn %{item: %{step: step} = item, task: task} ->
      if task, do: Aqua.Loop.Worker.shutdown(task)
      if id = cancellable(step), do: Opus.cancel(ctx(state), id)
      Aqua.Ops.cancel_call(ctx(state).instance, handle(state, step))
      _ = settle_dead(state, item, :cancelled, :mark)
      Aqua.Ops.release_call(ctx(state).instance, handle(state, step))
    end)
  end

  # The caller-owned name of one in-chain call, for cancelling its
  # handler without the request id the loop does not hold.
  defp handle(%State{} = state, step), do: handle(state.turn, step)
  defp handle(%{id: turn_id}, step), do: {turn_id, step.id, step.generation}

  # ---------------------------------------------------------------------------
  # Launches: the application's own root, while the turn holds its slot
  # ---------------------------------------------------------------------------

  # A launch is decided again as it dispatches, as every call is
  # (`still_offered/3`): one no longer offered runs nothing.
  defp run_launch(%State{} = state, %{step: step, call: {:ok, %Call{} = launch}} = item) do
    case still_offered(state, item, launch) do
      :ok ->
        launch_within(state, item)

      # Asked in a worker, as a call's question is, while the loop takes
      # what the harness tells.
      {:ask, key} ->
        case worker(state, fn -> asked(state, step, launch, key) end) do
          {{:ok, :allowed}, state} -> launch_within(state, item)
          {{:ok, :left}, state} -> launch_refused(state, step, launch, :left, key)
          {{:ok, refused}, state} -> launch_refused(state, step, launch, refused, key)
          {{:exit, reason}, state} -> launch_refused(state, step, launch, {:refused, reason}, key)
        end

      {:denied, message} ->
        case settle_denied(state, step, launch, message) do
          :ok -> {:ok, state}
          {:uncertain, step, reason} -> stop_uncertain(state, step, reason, [])
        end
    end
  end

  defp run_launch(%State{} = state, item), do: launch_within(state, item)

  # A launch its person did not allow closes refused; one whose question
  # was left stops the turn there.
  defp launch_refused(state, step, launch, answer, key) do
    case {settle_denied(state, step, launch, ask_words(answer, key)), answer} do
      {:ok, :left} -> stop_left(state, key, [])
      {:ok, _refused} -> {:ok, state}
      {{:uncertain, step, reason}, _answer} -> stop_uncertain(state, step, reason, [])
    end
  end

  # What a launch's decision read rides to `Aqua.Launch`, which holds the
  # run to it. The launch runs in a worker while the turn holds its slot,
  # and the turn goes on once its step is closed.
  defp launch_within(%State{} = state, %{step: step, call: call} = item) do
    decided = Map.get(item, :decided)

    case Tape.mark_dispatched(guest(state), state.turn, step) do
      {:ok, step} ->
        {answer, state} = worker(state, fn -> Aqua.Launch.run(ctx(state), step, decided) end)

        case answer do
          {:ok, {:ok, %{execution_id: id, result: result}}} ->
            state |> close_launch(step, unwrap(call), {:ok, id, result}) |> landed()

          {:ok, {:refused, reason}} ->
            state |> close_launch(step, unwrap(call), {:refused, reason}) |> landed()

          # The application's run ended with its outcome unknown: the turn
          # stops here as it does on a launch whose start is not known.
          {:ok, {:error, reason}} ->
            case normalise({:error, reason}) do
              {:uncertain, why} ->
                launch_unknown(state, step, why)

              _failed ->
                state |> close_launch(step, unwrap(call), {:error, reason}) |> landed()
            end

          # Whether the application started is not known: the turn stops
          # here.
          {:exit, reason} ->
            launch_unknown(state, step, reason)
        end

      {:error, :not_proposed} ->
        {:ok, state}

      {:error, taken} when taken in @taken ->
        {:halt, :cancelled, %{state | unkept: :taken}}

      {:error, _unkept} ->
        unkept(state)
    end
  end

  # A launch whose outcome is unknown: what its tree read joins the turn,
  # from its root's row, and the turn stops on the step.
  defp launch_unknown(%State{} = state, step, reason) do
    _ = Tape.join_threads(guest(state), state.turn, read_threads(state, step.child_execution_id))
    stop_uncertain(state, step, describe(reason), [])
  end

  # The launched tree's read threads join the turn in the transaction that
  # writes the step's result: on success as its completion result carries
  # them (`execution.run`'s `read_threads`), else read from its root's row;
  # on a failure read from the root's row by the id its launch was stamped
  # with. A launch refused before its run was asked for joins nothing.
  defp close_launch(state, step, call, {:ok, id, result}) do
    text = Jason.encode!(result, pretty: true)

    closed =
      Tape.close_step(guest(state), state.turn, step, "ok", %{
        result:
          result_row(
            state,
            step,
            call,
            "ok",
            {:ok, output(result)},
            text,
            %{
              "tool_call_id" => call && call.tool_call_id,
              "name" => call && call.model_name,
              "is_error" => false
            }
          ),
        execution_id: id,
        threads: launched_threads(state, step, id, result)
      })

    {closed, state}
  end

  defp close_launch(state, step, call, {:refused, reason}),
    do: failed_launch(state, step, call, reason, [])

  defp close_launch(state, step, call, {:error, reason}),
    do: failed_launch(state, step, call, reason, read_threads(state, step.child_execution_id))

  # A launch that did not run is closed in its sentence, its reason kept
  # for a page's answer.
  defp failed_launch(state, step, call, reason, threads),
    do: {close(state, step, call, {:error, {:launch, reason}}, threads), state}

  # What the launched reagent answered, which a page's call is handed
  # as the endpoint hands a frame's.
  defp output(%{result: output}), do: output
  defp output(result), do: result

  defp launched_threads(state, step, id, %{} = result) do
    case Map.get(result, :read_threads) do
      threads when is_list(threads) -> threads
      _not_carried -> read_threads(state, id || step.child_execution_id)
    end
  end

  defp launched_threads(state, step, id, _result),
    do: read_threads(state, id || step.child_execution_id)

  defp unwrap({:ok, %Call{} = call}), do: call
  defp unwrap(_), do: nil

  # The launch's step is closed and the group goes on. A launch's result
  # the store did not keep ends the loop unwritten.
  defp landed({{:ok, _closed}, %State{} = state}), do: {:ok, state}

  defp landed({{:error, taken}, %State{} = state}) when taken in @taken,
    do: {:halt, :cancelled, %{state | unkept: :taken}}

  defp landed({{:error, _unkept}, %State{} = state}), do: unkept(state)

  # ---------------------------------------------------------------------------
  # A page's calls: steps the host proposed
  # ---------------------------------------------------------------------------

  # A call a page in Aqua's browser made is a step the runner proposed
  # into the running turn (`Aqua.PageCalls`), with its call in a row of
  # its own, and the runner tells this process of it (`{:moved,
  # turn_id}`): the notice only wakes the loop, and the rows decide what
  # runs. Each is decided and dispatched as a model's call is, by the same
  # code. They run before each model round (`page_round/1`), and while the
  # model answers (`model_wait/5`). A turn with a page's call still
  # proposed does not complete: storage refuses it (`:call_pending`, which
  # covers a call proposed after the last look) and the loop goes round
  # again. A turn opened on a page's call asks no model (`open_call/1`).

  # A turn opened on a page's call records that call as its first step,
  # now that the turn runs, and opens no harness (`harness_round/1`). A
  # call whose request ended is recorded as no step, and the turn ends
  # with nothing run. Every other turn's harness opens at its first round.
  defp open_call(%State{spec: %{opening: %{kind: "page_call"} = row}} = state) do
    proposal = Aqua.PageCalls.proposal(state.turn, Tape.payload(row), message_id: row.id)

    case Tape.propose_call(guest(state), state.turn, proposal) do
      {:ok, _step} -> {:ok, state}
      {:error, :call_ended} -> {:ok, state}
      {:error, reason} -> {:error, reason}
    end
  end

  defp open_call(%State{} = state), do: {:ok, state}

  # A turn opened on a page's call asks no model, so its start pins no
  # brain grant (`Turn.brain_pin/5`).
  defp asks_model?(opening), do: not match?(%{kind: "page_call"}, opening)

  # The calls proposed in the turn are decided and run, and those proposed
  # while they ran after them, each once a round: a launch the rows
  # deferred waits for the next round (`launch_within/2`).
  defp page_round(%State{} = state, taken \\ []) do
    drain_notices(state.turn.id)

    case proposed_calls(state) do
      {:ok, items} ->
        case Enum.reject(items, &(&1.step.id in taken)) do
          [] ->
            {:continue, state}

          fresh ->
            case dispatch(state, fresh) do
              {:continue, %State{unkept: nil} = state} ->
                page_round(state, taken ++ Enum.map(fresh, & &1.step.id))

              continued_or_halt ->
                continued_or_halt
            end
        end

      # A harness waits on the answer to what it asked, so a failed read
      # of that is never read as nothing asked.
      {:error, _unread} ->
        unkept(state)
    end
  end

  defp drain_notices(turn_id) do
    receive do
      {:moved, ^turn_id} -> drain_notices(turn_id)
    after
      0 -> :ok
    end
  end

  # The calls still proposed in the turn, a page's and what its harness
  # asked, in the order the rows hold them.
  defp proposed_calls(%State{} = state) do
    with {:ok, steps} <- Tape.steps(guest(state), state.turn) do
      {:ok,
       for(
         %{kind: kind, dispatch_state: "proposed"} = step <- steps,
         kind not in ["model", "input"],
         do: item(state, step)
       )}
    end
  end

  # ---------------------------------------------------------------------------
  # Settling open steps on a continuation
  # ---------------------------------------------------------------------------

  # A step found open has what it started stopped (`interrupted/2`), then
  # settles by `Prima.TurnStep.unresolved/1`: a model step without its
  # response closes as an error (its request cannot be rebuilt); a
  # dispatched call that is safe to run again is opened afresh;
  # a flush's dispatched call closes with its outcome unknown and its
  # unstarted ones are skipped; a dispatched call whose effect is unknown
  # stops the turn on it — a person continues, never a replay; an
  # unstarted step is decided and dispatched once; a steer that arrived while a
  # model's turn was away skips them all (`steered?/1`).
  defp settle(%State{} = state) do
    guest = guest(state)

    with {:ok, steps} <- Tape.steps(guest, state.turn) do
      {open, unkept} =
        Enum.reduce(steps, {[], nil}, fn
          # A write of the settling that was not kept settles no more.
          _step, {_open, unkept} = acc when unkept != nil ->
            acc

          # A delivery to a program brain is reconciled by its attendant
          # with what the resumed transcript holds (`Aqua.Harness.Program`), before
          # any of this, and never read as an uncertain call.
          %{dispatch_state: "dispatched", kind: "input"}, acc ->
            acc

          %{dispatch_state: "dispatched"} = step, {open, nil} ->
            interrupted(state, step)

            case Prima.TurnStep.unresolved(step) do
              :unanswered ->
                guest
                |> Tape.close_step(state.turn, step, "error", %{error: "not reproducible"})
                |> settled(open)

              # A call that runs a child runs a new one; any other, a
              # catalog read among them, has none, so its charge has no
              # admission deadline, as at its first dispatch.
              :replay ->
                guest
                |> Tape.next_generation(
                  state.turn,
                  step,
                  step.child_execution_id && Prima.UUID7.execution_id()
                )
                |> settled(open)

              :unknown ->
                state
                |> close(
                  step,
                  unwrap(recall(state, step)),
                  {:unknown, "the turn was interrupted"}
                )
                |> settled(open)

              :uncertain ->
                {[step | open], nil}
            end

          %{dispatch_state: "proposed", purpose: "flush"} = step, {open, nil} ->
            state
            |> close(step, unwrap(recall(state, step)), {:skipped, "the turn was interrupted"})
            |> settled(open)

          _step, acc ->
            acc
        end)

      open = Enum.reverse(open)

      state = %{state | restricted?: open != [] or Tape.restricted?(guest, state.turn)}

      cond do
        # A write of the settling that was not kept is never dropped: the
        # loop returns, and its return says so (`conclude/2`).
        unkept != nil ->
          {:halt, {:failed, :write_failed}, %{state | unkept: unkept}}

        open != [] ->
          [first | others] = open
          rest = Enum.map(others, &%{item: item(state, &1), task: nil})
          stop_uncertain(state, first, "the turn was interrupted", rest)

        steered?(state) ->
          _ = Tape.skip_steps(guest, state.turn, "a newer message arrived")
          {:continue, state}

        true ->
          case proposed_items(state) do
            [] -> {:continue, state}
            items -> dispatch(state, items)
          end
      end
    else
      {:error, reason} -> {:halt, {:failed, reason}, state}
    end
  end

  # A settling write, kept or not (`settle/1`).
  defp settled({:ok, _written}, open), do: {open, nil}
  defp settled({:error, taken}, open) when taken in @taken, do: {open, :taken}
  defp settled({:error, _unkept}, open), do: {open, :unkept}

  # What an interrupted step started stops before the step is settled,
  # advanced or closed: its child execution, and the in-process handler
  # the gate runs under the step's handle, if one still runs (it stops
  # with the worker that claimed it, `Sanctum.RunningTasks`). The handle
  # names the step's own generation, so no other turn's call or successor
  # generation is touched.
  defp interrupted(%State{} = state, step) do
    if id = cancellable(step), do: Opus.cancel(ctx(state), id)
    Aqua.Ops.cancel_call(ctx(state).instance, handle(state, step))
    Aqua.Ops.release_call(ctx(state).instance, handle(state, step))
  end

  defp proposed_items(%State{} = state) do
    guest = guest(state)

    with {:ok, steps} <- Tape.steps(guest, state.turn) do
      # A page's call waits for the next page round, after what was
      # decided has run: decided now, a launch would stamp the turn's read
      # threads before an earlier launch's join them, and find them stale.
      for %{dispatch_state: "proposed", kind: kind} = step <- steps,
          kind not in ["model", "input"],
          step.purpose != "page" do
        item(state, step)
      end
    else
      _ -> []
    end
  end

  # A proposed step as the loop decides it: the step, the name its call
  # was asked by and what that name resolves to.
  defp item(%State{} = state, step) do
    {name, call} = asked(state, step)
    %{step: step, asked: name, call: call}
  end

  defp recall(%State{} = state, step), do: state |> asked(step) |> elem(1)

  # The call a proposed step was recorded for, from its tool_call row: the
  # name it was asked by, and the call that name resolves to.
  defp asked(%State{} = state, %{message_id: message_id}) when is_binary(message_id) do
    case Tape.message(guest(state), message_id) do
      {:ok, row} ->
        payload = Tape.payload(row)

        {payload["name"],
         Binding.resolve(payload["name"] || "", payload["arguments"] || %{},
           tool_call_id: payload["tool_call_id"]
         )}

      _ ->
        {nil, {:error, "the call's row is gone"}}
    end
  end

  defp asked(_state, _step), do: {nil, {:error, "the step names no call"}}

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp replay_safe?(%Call{} = call), do: Policy.replay_safe?(call)

  # A post no step carried yet skips what a model turn had not run, since
  # the model answers the newer message instead; one a round took in before
  # it died is such a post, so the round is run again (`settle/1`). A
  # harness a newer post does not supersede (`Aqua.Harness`) is handed it
  # as it works, so none skips a step of it.
  defp steered?(%State{facts: %{supersedes?: false}}), do: false
  defp steered?(%State{} = state), do: Tape.steer_pending?(guest(state), state.turn)

  # A turn does not sit in a call that waits (`waits: true`,
  # `Aqua.Loop.Policy.waits?/1`) while its model has a post it has not
  # read, on either harness: one no step carried yet, or one a program
  # was handed while one of its asks was open, which it reads only with
  # its asks' results (P9), so it counts until every ask open then has
  # answered. Such a call has no effect to undo and is woken: the gate
  # answers it early once its handler waits (`Aqua.Ops.wake_call/1`). A
  # call that does work is never woken, whatever arrives.
  defp early?(%State{} = state, item),
    do: waits?(item) and (Tape.steer_pending?(guest(state), state.turn) or unread_post?(state))

  defp waits?(%{call: {:ok, %Call{} = call}}), do: Policy.waits?(call)
  defp waits?(_item), do: false

  # A post a program was handed while one of its asks was open, and that
  # it has not read: since it was handed, in the order the turn's steps
  # were made, the asks open have never all been answered (each answer
  # handed over is an `answer` delivery, `Aqua.Harness.Program`), since a
  # program reads a post only with the answers to every ask open then
  # (P9). A post handed while none was open is read at its next request.
  defp unread_post?(%State{} = state) do
    case Tape.steps(guest(state), state.turn) do
      {:ok, steps} ->
        answering =
          for %{result_message_id: result, id: id} = step <- steps,
              ask?(state, step) and is_binary(result),
              into: %{},
              do: {result, id}

        steps
        |> Enum.reduce({MapSet.new(), false}, fn step, {open, unread?} ->
          case step do
            %{kind: "input", action: "answer", message_id: result} ->
              open = MapSet.delete(open, Map.get(answering, result))
              {open, unread? and MapSet.size(open) > 0}

            %{kind: "input", action: "post"} ->
              {open, unread? or MapSet.size(open) > 0}

            step ->
              if ask?(state, step),
                do: {MapSet.put(open, step.id), unread?},
                else: {open, unread?}
          end
        end)
        |> elem(1)

      {:error, _unread} ->
        false
    end
  end

  # An ask the harness answers: a brain's call (`purpose: "brain"`), its
  # start apart. A page's step, or any other the harness hands no answer
  # for, is never an open ask.
  defp ask?(state, %{purpose: "brain", kind: kind} = step),
    do: kind not in ["model", "input"] and not admission?(state, step)

  defp ask?(_state, _step), do: false

  # A waiting worker the loop stopped, which stops the handler the gate
  # runs for it however far it got (`Sanctum.RunningTasks` stops a handler
  # with its claimer). Its slot and its charge's row come back by their
  # owner, the guard that watches the worker as their holder
  # (`Sanctum.Authority.BudgetGuard`), as a worker that dies by itself
  # gives them back. A worker that answered first keeps its answer; any
  # other step is closed as a call whose session ended.
  defp stopped(%State{} = state, task, item) do
    case Aqua.Loop.Worker.shutdown(task) do
      {:ok, answered} -> answered
      _stopped_or_exited -> settle_dead(state, item, "its session ended")
    end
  end

  # Each entry names the call's tool and the sentence a person reads for
  # it, from the one table a kept step is worded by too (`Aqua.Steps`).
  defp activity(%State{} = state, items, status) do
    named =
      Enum.map(items, fn %{call: call} = item ->
        purpose = item[:step] && item.step.purpose

        case call do
          {:ok, call} ->
            {label(state, item, call), Aqua.Steps.sentence(call.tool, call.action, purpose)}

          _unbound ->
            {"tool", Aqua.Steps.sentence(nil, nil, purpose)}
        end
      end)

    activity =
      case status do
        :running ->
          state.activity ++
            Enum.map(named, fn {tool, sentence} ->
              %{tool: tool, sentence: sentence, status: :running, details: []}
            end)

        :done ->
          Enum.reduce(named, state.activity, &mark_done(&2, &1, cyfr?(state)))
      end

    shown(state, activity)
  end

  # An entry's label is its call's tool, but for a program brain's host
  # start, which ends once the program has taken the work: it is labelled
  # as that hand-over, so its end reads true while the program works.
  defp label(state, %{step: %{} = step}, call) do
    if admission?(state, step),
      do: "Work handed to #{title(state)}",
      else: call.model_name
  end

  defp label(_state, _item, call), do: call.model_name

  # What a program brain's attendant tells of the open work while the
  # turn waits on it or on a call (`Aqua.Harness.Program`): its own tools as they
  # start and end, and the native turn's end and the session's, after
  # either of which none of them runs.
  defp native(%State{} = state, {:own, call, name, kind, phase, detail}),
    do: own_activity(state, call, name, kind, phase, detail)

  defp native(%State{} = state, :idle), do: settle_own(state)
  defp native(%State{} = state, :session_ended), do: settle_own(state)

  # A program brain's own tool, by the name its attendant gives, running
  # from its start to the end of the same run, its `call`: an entry of the
  # same list, worded by the kind its driver read it as, since no step is
  # kept of it (`Aqua.Harness.Program`, `Aqua.Steps.own_sentence/1`), with
  # what the harness said the run does and then what it changed. An end of
  # no run still shown running is late, after the native turn that ran it
  # ended, and shows nothing.
  defp own_activity(%State{} = state, call, name, kind, "start", detail) do
    entry = %{
      tool: name,
      sentence: Aqua.Steps.own_sentence(kind),
      status: :running,
      details: List.wrap(detail)
    }

    state = %{state | own: Map.put(state.own, call, length(state.activity))}
    shown(state, state.activity ++ [entry])
  end

  defp own_activity(%State{own: own} = state, call, _name, _kind, "end", detail)
       when is_map_key(own, call) do
    {place, own} = Map.pop!(own, call)

    activity =
      List.update_at(state.activity, place, fn entry ->
        %{entry | status: :done, details: entry.details ++ List.wrap(detail)}
      end)

    shown(%{state | own: own}, activity)
  end

  defp own_activity(%State{} = state, _call, _name, _kind, "end", _detail), do: state

  # The program brain's native turn or its session ended: none of its own
  # tools runs any more, and each still shown running is done.
  defp settle_own(%State{own: own} = state) when map_size(own) == 0, do: state

  defp settle_own(%State{own: own} = state) do
    activity =
      Enum.reduce(Map.values(own), state.activity, fn place, activity ->
        List.update_at(activity, place, &%{&1 | status: :done})
      end)

    shown(%{state | own: %{}}, activity)
  end

  # The turn's list as it now stands, announced under the turn and its
  # fence, so a viewer keeps only the running turn's under the fence it
  # holds (`Aqua.Loop.Stream.put_activity/2`).
  defp shown(%State{turn: turn} = state, activity) do
    announce(state, :tool_activity, %{turn_id: turn.id, fence: turn.fence, entries: activity})
    %{state | activity: activity}
  end

  # The places of the list that are CYFR's calls, not a program's own tools.
  defp cyfr?(%State{own: own}) do
    own = own |> Map.values() |> MapSet.new()
    &(not MapSet.member?(own, &1))
  end

  # The newest running entry for `tool` at a place `among?` takes is done;
  # none running adds a done one.
  defp mark_done(activity, {tool, sentence}, among?) do
    place =
      activity
      |> Enum.with_index()
      |> Enum.reverse()
      |> Enum.find_value(fn {entry, i} ->
        entry.tool == tool and entry.status == :running and among?.(i) and i
      end)

    case place do
      nil -> activity ++ [%{tool: tool, sentence: sentence, status: :done, details: []}]
      i -> List.update_at(activity, i, &%{&1 | status: :done})
    end
  end

  defp announce(%State{} = state, kind, data),
    do: Tape.announce(guest(state), state.turn.thread_id, kind, data)

  # A worker is waited for until it answers or dies, with no clock of the
  # loop's over it, since what it runs is bounded where it runs. A
  # reagent's run, a hand's, a brain's or a launched root's, ends at the
  # deadline admission gave it (`Opus.Admission`), which the worker
  # service enforces and reports, so its expiry closes the run lost and
  # costs the athanor nothing (`Opus.Attempt`), where a waiter stopped by
  # a clock here would be a kill counted against it; a worker service
  # that stops answering is lapsed (`Opus.WorkerWatch`), and a run whose
  # exit is never reported is stopped once its lease expires
  # (`Opus.Sweeper`). A catalog or external call's handler is answered by
  # the gate's own bound (`Sanctum.Dispatch`, "A handler that does not
  # answer"). The `ui` event and the step's own rows are host calls under
  # the store's bounds. A person's cancel stops the holder at once
  # (`abort/4`), and the holder's death stops its workers
  # (`Aqua.Loop.Worker`). What the turn's harness tells of its work
  # meanwhile (`harness_event/2`) is taken while the call runs, and the
  # state answered goes on with it.
  defp worker(%State{} = state, fun), do: awaiting(state, Aqua.Loop.Worker.async(fun))

  defp awaiting(%State{} = state, %Aqua.Loop.Worker.Handle{ref: ref} = task) do
    turn_id = state.turn.id

    receive do
      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        {{:ok, result}, state}

      {:DOWN, ^ref, :process, _pid, reason} ->
        {{:exit, reason}, state}

      {:moved, ^turn_id} ->
        state |> owe() |> awaiting(task)

      {Aqua.Harness, ^turn_id, {kind, _} = event} when kind in @told ->
        state |> harness_event(event) |> awaiting(task)
    end
  end

  @doc false
  # What a reason reads as in the turn's error and its line, for the loop
  # and its harnesses.
  @spec describe(term()) :: String.t()
  def describe({:model_refused, _release, %{"message" => message}}) when is_binary(message),
    do: "The model could not be described: #{message}"

  def describe({:not_a_brain, ref}) when is_binary(ref),
    do:
      "#{ref} is not one of Aqua's brains, so it cannot answer. On the Aqua page, choose " <>
        Enum.join(Aqua.Models.brains(), " or ") <> "."

  def describe({:not_a_brain, nil}), do: "The agent names no brain"

  def describe({:brain_not_installed, ref}),
    do: "#{ref} is not installed here, so it cannot answer"

  def describe({:describe_failed, :misfit}),
    do: "The brain's answer to describe was not model:chat's, so the model could not be described"

  # A describe run that broke reads as CYFR's own sentence for it: a brain
  # exporting no model:chat is refused by the runtime at the call's function.
  def describe({:describe_failed, message}) when is_binary(message),
    do: "The model could not be described: #{message}"

  def describe({:describe_failed, %Prima.Refusal{message: message}}),
    do: describe({:describe_failed, message})

  def describe(:misfit), do: "The brain's answer was not model:chat's, so it was not used"

  def describe({:unknown_model, model}), do: "#{model} is not a model its brain knows"

  def describe(:tool_policy_retired), do: Prima.AgentRef.tool_policy_retired()

  def describe(:seat_has_brain), do: Prima.AgentRef.seat_has_brain()

  def describe({:aqua_runs_on, _state, _member} = reason), do: Prima.Refusal.message(reason)

  def describe({:crew_unready, _member, _state} = reason), do: Prima.Refusal.message(reason)

  def describe({:thread_runs_on, _member, _state} = reason), do: Prima.Refusal.message(reason)

  def describe({:tools_invalid_entry, entry}),
    do: Prima.AgentRef.tools_entry_invalid(entry)

  def describe(:no_model), do: "The agent names no model"

  # A schedule's turn whose fire another turn already took up: on another
  # server after a takeover, or by the turn that started it first.
  # The occurrence is no longer claimed: its schedule's pause or delete
  # ended it before the turn came to start, or another turn took it up.
  def describe(:occurrence_not_claimed),
    do:
      "This scheduled run was stopped, or taken up by another turn, before it started, so this one did not run."

  def describe(:read_threads_unrecorded),
    do: "What the model read could not be recorded on the turn, so its answer was not used"

  def describe(reason) when is_binary(reason), do: reason

  # A refusal for ownership (this server has not won its slot, or has lost
  # it), or an entry index still catching up with its files, reads as
  # its declared sentence, which says to retry: the turn did not run on,
  # and the message can be sent again.
  def describe(reason)
      when reason in [:not_owner, :control_plane_lost, :slot_not_held, :projection_unavailable],
      do: Prima.Refusal.message(reason)

  def describe(reason) when is_atom(reason), do: Atom.to_string(reason)
  def describe(reason), do: Aqua.Ops.render_refusal(reason)

  @doc false
  # What a turn's end and its line say: what `describe/1` says, but never
  # a reason's atom, which reads as its row's sentence (`Prima.Refusal`),
  # one the table does not know as an outcome that could not be confirmed.
  @spec turn_words(term()) :: String.t()
  def turn_words(reason) when is_atom(reason) do
    said = describe(reason)
    if said == Atom.to_string(reason), do: Prima.Refusal.message(reason), else: said
  end

  def turn_words(reason), do: describe(reason)

  # The opening of the context's CYFR the abort acts for still acts. Asked
  # again at each point of the abort that would write, never once for the
  # whole of it: an opening that ended between two writes must not take
  # the second, and the rows are the holder's to settle.
  defp acting(_ctx, nil), do: {:error, :control_plane_lost}

  defp acting(%Context{instance: instance}, activation),
    do:
      if(Arca.ControlPlane.owner?(instance, activation),
        do: :ok,
        else: {:error, :control_plane_lost}
      )

  defp guest(%State{spec: %Turn{guest: guest}}), do: guest
  defp ctx(%State{spec: %Turn{ctx: ctx}}), do: ctx
end
