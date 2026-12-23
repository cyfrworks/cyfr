# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Tape do
  @moduledoc """
  The one persistence port of the runner and the loop: every row a turn
  writes — messages, turns, steps, events — goes through here,
  and nothing under `Aqua.Runner` or `Aqua.Loop` names a storage module.

  Each write is one storage transaction (`Arca.TurnStorage`), fenced on
  the turn's `fence`: a runner whose fence moved is refused
  `{:error, :superseded}`. The rows a person sees are broadcast on the
  thread's topic AFTER the transaction commits, as plain maps in
  `Cyfr.Bus.ThreadEvent`s of kind `:message`, and after the same commits
  a thread's place in its person's list (`Aqua.ThreadList`) and a crew
  member's job beginning and ending (`Aqua.Crew.Activity`). A
  guest-planed context writes here unchanged: the tape is a narrow
  interface, not a plane, and the tenant is the context's.

  A turn's pause on an unknown outcome (`pause_uncertain/3`) and its
  resume (`resume/2`) are the loop's, which holds the turn's slot
  (`Aqua.Slots`) and gives it back with the pause.

  ## The thread's claim

  Which turn may run at all is `threads.active_turn_id`, not a process on
  any member. `start_turn/3` takes it, `finish/4` gives it up,
  `bump_recovery/2` takes it from a turn whose holder is not a live
  member, and `claim_holder/2` reads it. A pause keeps it.
  """

  require Logger

  alias Aqua.Crew.Activity
  alias Aqua.ThreadList
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage
  alias Sanctum.Context

  # The rows `Arca.TurnStorage` and `Arca.ThreadStorage` answer, each a
  # plain map of the row's columns.
  @type turn :: %{required(:id) => String.t(), optional(atom()) => term()}
  @type step :: %{required(:id) => String.t(), optional(atom()) => term()}
  @type row :: %{required(:id) => String.t(), optional(atom()) => term()}

  @doc "Whether the turn has a terminal status in the durable lifecycle."
  @spec terminal?(turn()) :: boolean()
  def terminal?(%{status: status}), do: Prima.TurnState.terminal?(status)

  # ---------------------------------------------------------------------------
  # Acceptance
  # ---------------------------------------------------------------------------

  @doc """
  Accept a message atomically with the work it opens. `attrs`:
  `:message` (`:author`, `:sent_by`, `:content`, `:payload`, optional
  `:id`, `:client_id`, `:addressee`, `:reply_to`, `:outcome`, `:status`),
  and one of `:turn` (`%{agent, requested_by, model, options}`) or
  `:steer_turn_id`, or neither for room content; and the crew members of
  `TurnStorage.accept_message/3` as they stand: `:reply_address`,
  `:request`, `:answers` and `:receipt`. A request recorded wakes the crew's delivery consumer
  (`Cyfr.Bus.crew_deliveries/0`) after the commit.

  A turn opened here is recorded with the origin `ctx` carries
  (`Prima.Origin`), which the admission entry that built the context
  set, so a turn recovered after a restart resumes under it; an origin
  named in `:turn` is not read. A turn asked for under a context that
  carries none is refused `{:error, :no_origin}` with nothing written.

  A `client_id` this thread already accepted answers the existing
  acceptance as `replayed: true` when it is the same send — the same
  actor, text, attachments, and the same work: the agent, model and room
  of the turn it opened, or the turn it steered — and
  `{:error, :client_id_reused}` when it is not. A message `id` already
  taken is answered the same way through its `client_id`, and refused
  `{:error, :message_id_reused}` without one or under another's.
  """
  @spec accept(Context.t(), String.t(), map()) ::
          {:ok, %{message: row(), turn: turn() | nil, replayed: boolean()}} | {:error, term()}
  def accept(%Context{} = ctx, thread_id, attrs) when is_map(attrs) do
    attrs = with_origin(attrs, ctx)

    case TurnStorage.accept_message(Sanctum.Context.actor(ctx), thread_id, attrs) do
      {:ok, %{message: message, turn: turn}} ->
        announce_lists(ctx, thread_id, turn && {:started, turn})
        broadcast(ctx, thread_id, row_kind(message), message)
        if Map.get(attrs, :request), do: wake_crew(ctx)
        {:ok, %{message: message, turn: turn, replayed: false}}

      {:error, reason} when reason in [:duplicate_client_id, :message_id_reused] ->
        replay(ctx, thread_id, attrs, reason)

      other ->
        other
    end
  end

  # The turn takes its context's origin, whatever the caller put in it.
  defp with_origin(%{turn: %{} = turn} = attrs, %Context{origin: origin}),
    do: %{attrs | turn: Map.put(turn, :origin, origin)}

  defp with_origin(attrs, _ctx), do: attrs

  # The identity offered again — by client id, or by a message id already
  # taken — answers what was accepted when it is the same send; the
  # client id is what names the accepted row, so an id offered without one
  # is another send's.
  defp replay(ctx, thread_id, attrs, reason) do
    case get_in(attrs, [:message, :client_id]) do
      client_id when is_binary(client_id) ->
        case TurnStorage.accepted(Sanctum.Context.actor(ctx), thread_id, client_id) do
          {:ok, %{message: message, turn: turn}} ->
            if same_send?(message, turn, attrs),
              do: {:ok, %{message: message, turn: turn, replayed: true}},
              else: {:error, reused(reason)}

          {:error, :not_found} ->
            {:error, reused(reason)}

          {:error, _} = error ->
            error
        end

      _ ->
        {:error, reused(reason)}
    end
  end

  defp reused(:duplicate_client_id), do: :client_id_reused
  defp reused(:message_id_reused), do: :message_id_reused

  @doc """
  The server's nudge of a quiet workspace thread, accepted under the
  thread's lock where it is decided afresh
  (`Arca.TurnStorage.nudge/3`): it joins the turn that holds the thread
  when that turn is Aqua's and asks a model, or opens one as the
  context's person under its origin with the `:options` of the work it is
  bound to (`:work`, the turn the binding was read from). `attrs`:
  `:content`, `:options`, `:work`, `:quiet`, `:most`, `:claim`,
  `:slot`, `:join_only`. The row is broadcast after the commit, and a turn it
  opened announced as an acceptance's is.
  """
  @spec nudge(Context.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def nudge(%Context{} = ctx, thread_id, attrs) when is_map(attrs) do
    storage = %{
      message: %{content: Map.fetch!(attrs, :content)},
      turn: line_turn(ctx, Map.get(attrs, :options, %{})),
      work: Map.fetch!(attrs, :work),
      quiet: Map.fetch!(attrs, :quiet),
      most: Map.fetch!(attrs, :most),
      claim: Map.fetch!(attrs, :claim),
      slot: Map.fetch!(attrs, :slot),
      join_only: Map.get(attrs, :join_only, false)
    }

    case TurnStorage.nudge(Sanctum.Context.actor(ctx), thread_id, storage) do
      {:ok, %{message: message, turn: turn} = accepted} ->
        announce_lists(ctx, thread_id, turn && {:started, turn})
        broadcast(ctx, thread_id, :message, message)
        {:ok, accepted}

      other ->
        other
    end
  end

  # The turn a server's line opens: Aqua's, as the context's person under
  # its origin, with the options of the work it is bound to.
  defp line_turn(%Context{} = ctx, options) do
    soul = Prima.AgentRef.soul_name()

    %{
      agent: soul,
      requested_by: ctx.user_id,
      model: nil,
      options: Map.put(options, "agent", soul),
      origin: ctx.origin
    }
  end

  @doc """
  As a turn a server's line opened first starts, whether its line still
  stands to be answered (`Arca.TurnStorage.line_stands/2`); any other
  turn's line stands. A store that cannot answer is `{:error, _}`.
  """
  @spec line_stands(Context.t(), turn()) :: {:ok, boolean()} | {:error, term()}
  def line_stands(%Context{} = ctx, turn),
    do: TurnStorage.line_stands(Sanctum.Context.actor(ctx), turn)

  @doc """
  The acceptance a `client_id` already produced in this thread:
  its message and, when the row opened or steered a turn, that turn.
  `{:error, :not_found}` for a `client_id` never accepted.
  """
  @spec accepted(Context.t(), String.t(), String.t()) ::
          {:ok, %{message: row(), turn: turn() | nil}} | {:error, term()}
  def accepted(%Context{} = ctx, thread_id, client_id) when is_binary(client_id),
    do: TurnStorage.accepted(Sanctum.Context.actor(ctx), thread_id, client_id)

  @doc """
  Append one row outside a turn's step machinery (a system note, a
  compaction, an aborted mark). `attrs` name `:sent_by` as every row does.
  """
  @spec append(Context.t(), String.t(), map()) :: {:ok, row()} | {:error, term()}
  def append(%Context{} = ctx, thread_id, attrs) when is_map(attrs) do
    with {:ok, row} <- Threads.append(Sanctum.Context.actor(ctx), thread_id, attrs) do
      broadcast(ctx, thread_id, :message, row)
      {:ok, row}
    end
  end

  @doc """
  The `turn_aborted` system row: tools may have partially executed.
  `said` is what the row says beside its reason of who ended the turn:
  `%{"restarted" => true}` when the server's restart did.
  """
  @spec append_aborted(Context.t(), turn(), String.t(), map()) ::
          {:ok, row()} | {:error, term()}
  def append_aborted(%Context{} = ctx, turn, reason, said \\ %{}),
    do: turn_row(ctx, turn, Map.put(aborted_line(reason, said), :author, Prima.Author.system()))

  @doc """
  A line in the server's voice that a turn writes in its thread while it
  goes on, under the fence `turn` holds: a loop whose turn was taken
  writes none (`{:error, :superseded}`), and a turn that is over takes
  none (`{:error, :not_open}`). A line that says the turn's end is handed
  to the end instead (`end_line/1`, `finish/4`).
  """
  @spec append_line(Context.t(), turn(), String.t()) :: {:ok, row()} | {:error, term()}
  def append_line(%Context{} = ctx, turn, text),
    do: turn_row(ctx, turn, Map.put(end_line(text), :author, Prima.Author.system()))

  @doc """
  A line in the server's voice, as a turn's end takes it (`finish/4`'s
  `:line`): written in the end's own transaction, it says the end, and a
  workspace thread's own turn ended in error gets no report beside it.
  `offer` is what its person may do about it there: `"afresh"`, the session
  generation they may let go of (`start_afresh/3`), and `"taken"`, whether
  the program may have worked on a post that a new session is given again
  (`Arca.TurnStorage.brain_unanswered/2`); nil where the end offers nothing.
  """
  @spec end_line(String.t(), map() | nil) :: map()
  def end_line(text, offer \\ nil)

  def end_line(text, nil) when is_binary(text), do: %{kind: "system", content: text}

  def end_line(text, %{"afresh" => _, "taken" => _} = offer) when is_binary(text),
    do: %{kind: "system", content: text, payload: offer}

  @doc """
  The `turn_aborted` mark as a turn's end takes it (`finish/4`'s
  `:line`), its reason and what it says beside it (`append_aborted/4`).
  """
  @spec aborted_line(String.t(), map()) :: map()
  def aborted_line(reason, said \\ %{}) when is_binary(reason) and is_map(said) do
    line = %{kind: "turn_aborted", content: reason}
    if said == %{}, do: line, else: Map.put(line, :payload, said)
  end

  # A row the turn owns, written inside its fence. Each changes what
  # the next request reads, so a runner whose fence has moved must not be
  # able to add one — the generic `append/3` asks the thread and would
  # have let a superseded loop rewrite its successor's projection.
  defp turn_row(%Context{} = ctx, turn, attrs) do
    attrs = Map.put(attrs, :fence, turn.fence)

    with {:ok, row} <- TurnStorage.append_turn_row(Sanctum.Context.actor(ctx), turn.id, attrs) do
      broadcast(ctx, turn.thread_id, :message, row)
      {:ok, row}
    end
  end

  @doc """
  The compaction row: `first_kept_seq` (inclusive), `summarized_through_seq`
  and the summary the projection reads in place of the rows before it.
  """
  @spec append_compaction(Context.t(), turn(), map()) :: {:ok, row()} | {:error, term()}
  def append_compaction(%Context{} = ctx, turn, attrs) when is_map(attrs) do
    turn_row(ctx, turn, %{
      author: Prima.Author.system(),
      kind: "compaction",
      content: Map.get(attrs, :summary, ""),
      payload: %{
        "first_kept_seq" => Map.fetch!(attrs, :first_kept_seq),
        "summarized_through_seq" => Map.fetch!(attrs, :summarized_through_seq),
        "step_id" => Map.get(attrs, :step_id)
      }
    })
  end

  # ---------------------------------------------------------------------------
  # Lifecycle
  # ---------------------------------------------------------------------------

  @doc """
  Start an accepted turn with its pins (`TurnStorage.start/3`) under
  `attrs.grant`, its athanor's standing the caller captured
  (`Sanctum.ExecutionStanding.capture/1`), which the start verifies and
  stores as the turn's own, taking the thread's claim with it and storing
  the recovery limit the caller's policy names (`:recovery_limit`), which
  the turn is held to from then on. A schedule's turn moves its claimed
  occurrence to `started` with it.

  The claim names the consumed sequence read here, a moment before the
  statement that compares it: that read and that write are the
  compare-and-set which decides, between two members planning from the
  same thread, whose turn runs. A sequence that moved under the read is
  not a refusal — a peer accepted the next message, which changes nothing
  about this turn's right to run — so the thread is read again, a bounded
  number of times. A thread another turn holds is
  `{:error, {:held_elsewhere, turn_id}}` and is the caller's to queue
  behind.
  """
  @spec start_turn(Context.t(), turn(), map()) :: {:ok, turn()} | {:error, term()}
  def start_turn(%Context{} = ctx, turn, attrs) when is_map(attrs) do
    with {:ok, started} <- start_turn(ctx, turn, attrs, 3) do
      announce_lists(ctx, started.thread_id, {:started, started})
      {:ok, started}
    end
  end

  defp start_turn(_ctx, _turn, _attrs, 0), do: {:error, :stale}

  defp start_turn(%Context{} = ctx, turn, attrs, tries) do
    actor = Sanctum.Context.actor(ctx)

    attrs =
      case Threads.get(actor, turn.thread_id) do
        {:ok, thread} -> Map.put(attrs, :turn_seq, thread.turn_seq || 0)
        {:error, _} -> attrs
      end

    attrs =
      attrs
      |> Map.put_new(:fence, turn.fence)
      |> Map.put(:verify, &Sanctum.ExecutionStanding.verify(ctx.instance, &1))
      |> occurrence(turn)

    case TurnStorage.start(actor, turn.id, attrs) do
      {:error, :stale} -> start_turn(ctx, turn, Map.delete(attrs, :turn_seq), tries - 1)
      other -> other
    end
  end

  @doc """
  Which turn holds the thread, and whether a live peer runs it
  (`Arca.ThreadStorage.claim_holder/2`) — the row's answer to "is anybody
  working this thread", which a local registry cannot give.
  """
  @spec claim_holder(Context.t(), String.t()) ::
          {:ok, %{turn_id: String.t() | nil, runner_id: String.t() | nil, live_peer?: boolean()}}
          | {:error, term()}
  def claim_holder(%Context{} = ctx, thread_id),
    do: Threads.claim_holder(Sanctum.Context.actor(ctx), thread_id)

  @doc """
  End a turn: the one terminal transaction (`TurnStorage.finish/4`),
  under the stamp the turn stores, which cancels every run of the turn
  still open and closes its open step questions; once it commits, Opus
  stops the runs (`Opus.descendants_settled/2`) and announces the
  questions (`Opus.questions_closed/3`). Every program session the
  turn started ends with it (`Opus.end_turn_programs/2`). A completion needs that
  grant to stand; a turn that fails, is cancelled or ends uncertain
  retires work and needs only the stored stamp. A turn with a reply
  address recorded its reply there, and the crew's delivery consumer is
  woken after the commit; the line the end was handed (`:line`) and a
  workspace thread's error report the end wrote there (`finish/4`'s
  `line` and `report`) are broadcast on that thread.
  """
  @spec finish(Context.t(), turn(), String.t(), map()) :: {:ok, turn()} | {:error, term()}
  def finish(%Context{} = ctx, turn, status, attrs \\ %{}) do
    with {:ok, finished} <-
           TurnStorage.finish(
             Sanctum.Context.actor(ctx),
             turn.id,
             status,
             attrs
             |> Map.put_new(:fence, turn.fence)
             |> standing(if(status == "completed", do: {:current, ctx.instance}, else: :retiring))
           ) do
      Opus.descendants_settled(ctx.instance, finished.settled)
      Opus.questions_closed(ctx.instance, finished.athanor_id, finished.closed_questions)
      Opus.end_turn_programs(ctx.instance, finished.athanor_id, finished.id)
      announce_lists(ctx, turn.thread_id, {:ended, finished})
      if finished.line, do: broadcast(ctx, turn.thread_id, :message, finished.line)
      if finished.report, do: broadcast(ctx, turn.thread_id, :message, finished.report)
      Enum.each(finished.ended_questions, &broadcast(ctx, turn.thread_id, :message, &1))
      broadcast(ctx, turn.thread_id, :turn_finished, %{status: status})
      if finished.asking_thread_id, do: wake_crew(ctx)
      end_fire(ctx, finished)
      {:ok, finished}
    end
  end

  # A schedule's turn names its claimed occurrence, which its start moves
  # to `started` with the turn, in the start's transaction.
  defp occurrence(attrs, turn) do
    case schedule_of(turn) do
      %{occurrence_id: occurrence_id} -> Map.put(attrs, :occurrence_id, occurrence_id)
      nil -> attrs
    end
  end

  @doc """
  The schedule and occurrence a turn a schedule's line started carries on
  its options (`Aqua.Runner`'s `:schedule`), or nil for any other turn.
  """
  @spec schedule_of(map()) :: %{schedule_id: String.t(), occurrence_id: String.t()} | nil
  def schedule_of(%{options: json}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"schedule" => %{"schedule_id" => schedule_id, "occurrence_id" => occurrence_id}}}
      when is_binary(schedule_id) and is_binary(occurrence_id) ->
        %{schedule_id: schedule_id, occurrence_id: occurrence_id}

      _none ->
        nil
    end
  end

  def schedule_of(_turn), do: nil

  # A schedule's turn that ended ends its occurrence, on the scheduler's
  # one ending (`Opus.end_schedule_turn/4`), by the turn as its row now
  # stands: here, after the turn's terminal write, is the one place every
  # end of a turn passes. An end that does not land leaves the occurrence
  # to the scheduler's recovery, which ends it from the same row.
  # Whatever it meets, it never fails the turn's own end, which has
  # committed.
  defp end_fire(ctx, finished) do
    ended_fire(ctx, finished)
  catch
    kind, reason ->
      Logger.warning(
        "[Aqua.Tape] the occurrence of turn #{finished.id} not ended: " <>
          Prima.LogFilter.format_exception(kind, reason)
      )
  end

  # The turn that ran an occurrence, or nil for one that never started:
  # only a start stores the generation, as it moves the occurrence to
  # `started`.
  defp started(%{athanor_generation: nil}), do: nil
  defp started(finished), do: finished.id

  defp ended_fire(ctx, finished) do
    with %{occurrence_id: occurrence_id} <- schedule_of(finished) do
      case Opus.end_schedule_turn(
             Sanctum.Context.actor(ctx),
             occurrence_id,
             started(finished),
             finished.error
           ) do
        {:ok, _state} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[Aqua.Tape] occurrence #{occurrence_id} of turn #{finished.id} not ended: " <>
              inspect(reason)
          )
      end
    end
  end

  @doc """
  Take over a turn another runner lost: the new fence and the recovery
  count (`TurnStorage.takeover/3`), from the fence
  `turn` was read with. Refused once the turn's stored limit is spent.
  The lists are told: a turn no opening ran is at work again.
  """
  @spec bump_recovery(Context.t(), turn()) :: {:ok, turn()} | {:error, term()}
  def bump_recovery(%Context{} = ctx, turn) do
    with {:ok, taken} <-
           TurnStorage.takeover(
             Sanctum.Context.actor(ctx),
             turn.id,
             standing(%{fence: turn.fence}, {:current, ctx.instance})
           ) do
      announce_lists(ctx, taken.thread_id, nil)
      Enum.each(taken.ended_questions, &broadcast(ctx, taken.thread_id, :message, &1))
      {:ok, taken}
    end
  end

  @doc """
  Resume a paused turn (`TurnStorage.resume/3`) under its stored
  standing, which must still stand: a turn whose athanor was archived
  since stays paused.
  """
  @spec resume(Context.t(), turn()) :: {:ok, turn()} | {:error, term()}
  def resume(%Context{} = ctx, turn) do
    with {:ok, resumed} <-
           TurnStorage.resume(
             Sanctum.Context.actor(ctx),
             turn.id,
             standing(%{fence: turn.fence}, {:current, ctx.instance})
           ) do
      announce_lists(ctx, turn.thread_id, nil)
      {:ok, resumed}
    end
  end

  # The grant a write that carries the turn's effect runs under: the stamp
  # the turn stores (`TurnStorage`'s "The turn's standing"), which must
  # still stand in the turn's CYFR, or — for a write that retires the
  # turn — need only be carried.
  defp standing(attrs, {:current, instance}),
    do:
      Map.merge(attrs, %{
        grant: :stored,
        verify: &Sanctum.ExecutionStanding.verify(instance, &1)
      })

  defp standing(attrs, :retiring),
    do: Map.merge(attrs, %{grant: :stored, verify: &Sanctum.ExecutionStanding.stamp_only/1})

  @doc "Pin the program row the turn's brain runs on (`TurnStorage.pin_program/4`)."
  @spec pin_program(Context.t(), turn(), String.t()) :: {:ok, turn()} | {:error, term()}
  def pin_program(%Context{} = ctx, turn, row_id),
    do: TurnStorage.pin_program(Sanctum.Context.actor(ctx), turn.id, row_id, %{fence: turn.fence})

  @doc "Renew the fence and cancel-mark the dispatched steps, before the loop is stopped."
  @spec supersede(Context.t(), turn()) :: {:ok, turn()} | {:error, term()}
  def supersede(%Context{} = ctx, turn),
    do:
      TurnStorage.supersede(
        Sanctum.Context.actor(ctx),
        turn.id,
        standing(%{fence: turn.fence}, :retiring)
      )

  # ---------------------------------------------------------------------------
  # Steps
  # ---------------------------------------------------------------------------

  @doc "Record the model call the loop is about to make, before it is made."
  @spec record_model_intent(Context.t(), turn(), map()) :: {:ok, step()} | {:error, term()}
  def record_model_intent(%Context{} = ctx, turn, attrs \\ %{}) do
    TurnStorage.put_step(
      Sanctum.Context.actor(ctx),
      turn.id,
      attrs |> Map.put(:kind, "model") |> Map.put_new(:fence, turn.fence)
    )
  end

  @doc """
  Join `threads` into the turn's read threads
  (`TurnStorage.join_threads/4`), in one transaction under its fence:
  what a child's run read joins its turn before the turn uses the child's
  answer. A runner whose fence moved is refused `{:error, :superseded}`;
  nothing to join writes nothing.
  """
  @spec join_threads(Context.t(), turn(), [String.t()]) :: :ok | {:error, term()}
  def join_threads(%Context{}, _turn, []), do: :ok

  def join_threads(%Context{} = ctx, turn, threads) when is_list(threads),
    do:
      TurnStorage.join_threads(Sanctum.Context.actor(ctx), turn.id, threads, %{fence: turn.fence})

  @doc """
  Join what `turn` is about to read of `rows` and answer those it may
  read, as they now read, with the posts they cite: the one rule, decided
  and recorded in one transaction under the turn's fence from the rows as
  they stand there (`TurnStorage.join_read/3`), so only their ids go in.
  `read` is `:history`, the turn reading what its thread holds (a
  request's rows, a program's post and context); the threads the turn
  asked to read; or `:search`, whose answer points at posts and quotes no
  citation. `most` bounds how many are handed over, and so recorded.

  What a row says of itself is this module's to read, from the row the
  transaction read: a pointer's, a report's or a wait's workspace thread
  and an opening's daily thread; the read threads a report kept and those
  a copied file carries (`Aqua.Attachments.copied_threads/1`); the turn a
  crew row or a report came from; and the posts an opening cites.
  """
  @spec join_read(
          Context.t(),
          turn(),
          :history | :search | [String.t()],
          [row()],
          pos_integer() | nil
        ) :: {:ok, map()} | {:error, term()}
  def join_read(%Context{} = ctx, turn, read, rows, most \\ nil) when is_list(rows) do
    TurnStorage.join_read(Sanctum.Context.actor(ctx), turn.id, %{
      fence: turn.fence,
      read: if(is_list(read), do: read, else: []),
      history?: read == :history,
      cite?: read != :search,
      most: most,
      rows: Enum.map(rows, & &1.id),
      also: &said_by/1
    })
  end

  @doc """
  Of `rows`, the posts a program refused, by each delivery's outcome and
  never by the carry (`TurnStorage.refused_posts/2`).
  """
  @spec refused_posts(Context.t(), [row()]) :: {:ok, [String.t()]} | {:error, term()}
  def refused_posts(%Context{} = ctx, rows) when is_list(rows) do
    case for(%{id: id, carried_by: step} <- rows, is_binary(step), do: id) do
      [] -> {:ok, []}
      ids -> TurnStorage.refused_posts(Sanctum.Context.actor(ctx), ids)
    end
  end

  @doc """
  Whether the caller still holds `turn`, open, at the fence it read,
  inside the caller's own transaction (`TurnStorage.hold/3`): what a
  publication a turn makes checks where it commits.
  """
  @spec hold(Context.t(), turn()) :: :ok | {:error, :superseded | :not_open}
  def hold(%Context{} = ctx, turn),
    do: TurnStorage.hold(Sanctum.Context.actor(ctx), turn.id, turn.fence)

  @doc """
  Propose a page's call as a step of the running `turn`, under its fence
  (`TurnStorage.put_step/3`): `attrs` as `Aqua.PageCalls.proposal/3`
  makes them, with the call's own row or the row the turn opened on. A
  turn that is not running refuses
  it `{:error, :illegal_transition}`.
  """
  @spec propose_call(Context.t(), turn(), map()) :: {:ok, step()} | {:error, term()}
  def propose_call(%Context{} = ctx, turn, attrs) when is_map(attrs),
    do:
      TurnStorage.put_step(
        Sanctum.Context.actor(ctx),
        turn.id,
        Map.put_new(attrs, :fence, turn.fence)
      )

  @doc "Flip a proposed step to dispatched, in its own commit."
  @spec mark_dispatched(Context.t(), turn(), step()) :: {:ok, step()} | {:error, term()}
  def mark_dispatched(%Context{} = ctx, turn, step),
    do:
      TurnStorage.dispatch_step(
        Sanctum.Context.actor(ctx),
        step.id,
        standing(%{fence: turn.fence}, {:current, ctx.instance})
      )

  @doc "Close a step with its result row and outcome, in one transaction."
  @spec close_step(Context.t(), turn(), step(), String.t(), map()) ::
          {:ok, %{step: step(), result: row() | nil}} | {:error, term()}
  def close_step(%Context{} = ctx, turn, step, outcome, attrs \\ %{}),
    do: closed(ctx, turn, step, outcome, attrs, {:current, ctx.instance})

  @doc """
  Close a dispatched step a turn's abort settles (`Aqua.Loop.abort/5`), as
  `close_step/5` does but as part of the write that retires the turn: it
  passes on the turn's stored stamp alone, so a turn whose athanor was
  archived is still cancelled.
  """
  @spec close_aborted_step(Context.t(), turn(), step(), String.t(), map()) ::
          {:ok, %{step: step(), result: row() | nil}} | {:error, term()}
  def close_aborted_step(%Context{} = ctx, turn, step, outcome, attrs),
    do: closed(ctx, turn, step, outcome, attrs, :retiring)

  defp closed(ctx, turn, step, outcome, attrs, standing) do
    with {:ok, %{result: result} = closed} <-
           TurnStorage.close_step(
             Sanctum.Context.actor(ctx),
             step.id,
             outcome,
             attrs |> Map.put_new(:fence, turn.fence) |> standing(standing)
           ) do
      if result, do: broadcast(ctx, turn.thread_id, :message, result)
      {:ok, closed}
    end
  end

  @doc """
  Forget the brain's session the turn's thread keeps, at the thread's
  session `generation` the turn read (`TurnStorage.forget_session/3`), and
  answer the generation the turn keeps a session under from here.
  """
  @spec forget_session(Context.t(), turn(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def forget_session(%Context{} = ctx, turn, generation),
    do:
      TurnStorage.forget_session(Sanctum.Context.actor(ctx), turn.id, %{
        fence: turn.fence,
        generation: generation
      })

  @doc """
  Let go of the thread's brain session at `generation`, by its person's
  press (`Arca.ThreadStorage.start_afresh/3`), and have its holder closed and
  its removal asked (`Opus.Brain.forgotten/3`). The next turn starts on the
  thread's posts; none is sent by this.
  """
  @spec start_afresh(Context.t(), String.t(), non_neg_integer()) :: :ok | {:error, term()}
  def start_afresh(%Context{} = ctx, thread_id, generation) do
    with {:ok, forgotten} <-
           Arca.ThreadStorage.start_afresh(Sanctum.Context.actor(ctx), thread_id, generation),
         do: Opus.Brain.forgotten(ctx.instance, ctx.athanor_id, forgotten)
  end

  @doc """
  Record one delivery to a program brain before its command is written,
  under the turn's fence (`Arca.TurnStorage.carry/3`): `:deliver`
  (`"post"`, `"answer"` or `"notice"`), `:row_id`, `:generation`,
  `:silence_ms`.
  """
  @spec carry(Context.t(), turn(), map()) :: {:ok, %{step: step(), row: row()}} | {:error, term()}
  def carry(%Context{} = ctx, turn, attrs) when is_map(attrs),
    do:
      TurnStorage.carry(
        Sanctum.Context.actor(ctx),
        turn.id,
        Map.put_new(attrs, :fence, turn.fence)
      )

  @doc "Take back a delivery whose command was certainly not written (`Arca.TurnStorage.uncarry/3`)."
  @spec uncarry(Context.t(), turn(), String.t()) :: :ok | {:error, term()}
  def uncarry(%Context{} = ctx, turn, step_id),
    do:
      TurnStorage.uncarry(Sanctum.Context.actor(ctx), turn.id, %{
        fence: turn.fence,
        step_id: step_id
      })

  @doc """
  Commit what a harness said with its position (`Arca.TurnStorage.commit_events/3`):
  `scope` is `%{thread: id, agent: agent, turn: %{id: id, fence: n} | nil}`.
  The rows it wrote are broadcast after the commit, in the order they were
  written, then the thread's place in its person's list when the harness
  said something. A program's question that came or ended is told to the
  list by the store's own write.
  """
  @spec commit_events(Context.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def commit_events(%Context{} = ctx, %{thread: thread_id} = scope, commit) when is_map(commit) do
    with {:ok, committed} <-
           TurnStorage.commit_events(Sanctum.Context.actor(ctx), scope, commit) do
      Enum.each(committed.rows, &broadcast(ctx, thread_id, :message, &1))

      if committed.said != [], do: announce_lists(ctx, thread_id, nil)

      {:ok, committed}
    end
  end

  @doc """
  The open turn's pending questions ended under its fence
  (`Arca.TurnStorage.end_questions/3`), each row it moved told to the
  thread's viewers; the store's own write tells the person's list.
  """
  @spec end_questions(Context.t(), turn(), map()) :: {:ok, [row()]} | {:error, term()}
  def end_questions(%Context{} = ctx, turn, attrs) do
    with {:ok, rows} <- TurnStorage.end_questions(Sanctum.Context.actor(ctx), turn.id, attrs) do
      Enum.each(rows, &broadcast(ctx, turn.thread_id, :message, &1))
      {:ok, rows}
    end
  end

  @doc """
  Tell the thread `thread_id`'s viewers that the program's questions
  `rows` ended with their work, after the end committed.
  """
  @spec questions_ended(Prima.Instance.t(), String.t(), String.t(), [row()]) :: :ok
  def questions_ended(%Prima.Instance{} = instance, athanor_id, thread_id, rows) do
    actor = Prima.Actor.in_athanor(instance, athanor_id)

    Enum.each(rows, fn row ->
      event = Cyfr.Bus.ThreadEvent.new(actor, thread_id, :message, row)
      _ = Cyfr.Bus.broadcast(actor, Cyfr.Bus.thread(actor, thread_id), event)
    end)
  end

  @doc """
  The person's reply to the program's question row `row_id` of the thread
  `thread_id`, handed to the program that asked it: `:ok` once written to
  its session, or why not, in one of `:answered` (it ended already),
  `:ended` (its work or its session ended first), `:expired` (its wait
  ran out), `{:gone, program}` (the program withdrew it, or it was asked
  by a session that no longer runs), `{:unconfirmed, program}` (its wait
  ran out and its withdrawal got no answer, so the program may have it),
  `{:not_received, program}` (its write lost its answer), `:not_sent`,
  `:not_offered` (a reply it does not allow), `:unfit` (a form's values
  past what its fields take, refused where the session is held, the
  question left open), an admission's refusal and `:not_found`, each
  `program` its row's. Its row ends once its program took the reply
  (`Aqua.Harness.Program`); a reply waiting to be written ends with its
  question, never written to another.
  """
  @spec reply(Context.t(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def reply(%Context{} = ctx, thread_id, row_id, reply) do
    case TurnStorage.question(Sanctum.Context.actor(ctx), thread_id, row_id) do
      {:ok, %{row: %{status: "pending"} = row, turn: %{status: "running"} = turn}} ->
        ctx.instance
        |> Aqua.Harness.Program.reply(turn.id, row_id, reply)
        |> named(row)

      {:ok, %{row: %{status: "pending"}}} ->
        {:error, :ended}

      {:ok, %{row: %{status: status}}} when status in ~w(answered submitted declined) ->
        {:error, :answered}

      {:ok, %{row: %{status: "withdrawn"} = row}} ->
        named({:error, :gone}, row)

      {:ok, %{row: %{status: "expired"}}} ->
        {:error, :expired}

      {:ok, %{row: %{status: _ended_or_stopped}}} ->
        {:error, :ended}

      {:error, _reason} = refused ->
        refused
    end
  end

  # A refusal that names the program as its row does.
  defp named({:error, reason}, row) when reason in [:gone, :unconfirmed],
    do: {:error, {reason, payload(row)["program"] || "The program"}}

  defp named(answer, _row), do: answer

  @doc "Reconcile a program turn's deliveries with a resumed transcript (`Arca.TurnStorage.reconcile_brain/3`)."
  @spec reconcile_brain(Context.t(), turn(), map()) :: {:ok, map()} | {:error, term()}
  def reconcile_brain(%Context{} = ctx, turn, attrs),
    do:
      TurnStorage.reconcile_brain(
        Sanctum.Context.actor(ctx),
        turn.id,
        Map.put_new(attrs, :fence, turn.fence)
      )

  @doc "The deliveries a resuming start names as pending (`Arca.TurnStorage.brain_pending/2`)."
  @spec brain_pending(Context.t(), turn()) :: {:ok, [String.t()]} | {:error, term()}
  def brain_pending(%Context{} = ctx, turn),
    do: TurnStorage.brain_pending(Sanctum.Context.actor(ctx), turn.id)

  @doc "The key of the step that admits a turn's harness (`Arca.TurnStorage.admission_key/1`)."
  @spec admission_key(String.t()) :: String.t()
  defdelegate admission_key(turn_id), to: TurnStorage

  @doc "The key of a program brain's ask (`Arca.TurnStorage.brain_ask_key/2`)."
  @spec brain_ask_key(String.t(), String.t()) :: String.t()
  defdelegate brain_ask_key(turn_id, ask), to: TurnStorage

  @doc "A program brain's session as its thread keeps it (`Arca.TurnStorage.brain/2`)."
  @spec brain(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def brain(%Context{} = ctx, thread_id),
    do: TurnStorage.brain(Sanctum.Context.actor(ctx), thread_id)

  @doc """
  What a program has running in its thread between two turns, with the line that
  says how that ended (`Arca.TurnStorage.keep_behind/4`), told to the thread's
  viewers and its person's list, whose Stop ends it.
  """
  @spec keep_behind(Context.t(), String.t(), [String.t()], ([String.t()] -> String.t() | nil)) ::
          :ok | {:error, term()}
  def keep_behind(%Context{} = ctx, thread_id, on, line \\ fn _kept -> nil end) do
    with {:ok, said} <-
           TurnStorage.keep_behind(Sanctum.Context.actor(ctx), thread_id, on, line) do
      announce_lists(ctx, thread_id, nil)
      if said, do: broadcast(ctx, thread_id, :message, said), else: :ok
    end
  end

  @doc "What a program has running in `thread`, a thread's row (`Arca.TurnStorage.behind/1`)."
  @spec behind(map()) :: [String.t()]
  defdelegate behind(thread), to: TurnStorage

  @doc """
  Take back `turn`, opened for what a program began by itself, which has it no
  more (`Arca.TurnStorage.withdraw/3`).
  """
  @spec withdraw(Context.t(), turn()) :: :ok | {:error, term()}
  def withdraw(%Context{} = ctx, turn) do
    with {:ok, gone} <-
           TurnStorage.withdraw(
             Sanctum.Context.actor(ctx),
             turn.id,
             standing(%{fence: turn.fence}, :retiring)
           ) do
      announce_lists(ctx, turn.thread_id, {:ended, %{gone | status: "cancelled"}})
      broadcast(ctx, turn.thread_id, :turn_finished, %{status: "cancelled"})
    end
  end

  @doc "The threads of `instance` a program has something running in (`Arca.TurnStorage.kept_behind/1`)."
  @spec kept_behind(Prima.Instance.t()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, :unavailable}
  def kept_behind(%Prima.Instance{} = instance), do: TurnStorage.kept_behind(instance)

  @doc "Whether a post its program may have taken is unanswered (`Arca.TurnStorage.brain_unanswered/2`)."
  @spec brain_unanswered(Context.t(), String.t()) :: {:ok, boolean()} | {:error, term()}
  def brain_unanswered(%Context{} = ctx, thread_id),
    do: TurnStorage.brain_unanswered(Sanctum.Context.actor(ctx), thread_id)

  @doc "What a program's native session was given (`Arca.TurnStorage.brain_given/2`)."
  @spec brain_given(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def brain_given(%Context{} = ctx, thread_id),
    do: TurnStorage.brain_given(Sanctum.Context.actor(ctx), thread_id)

  @doc "Whether a program brain's silence ran out (`Arca.TurnStorage.brain_silence/2`)."
  @spec brain_silence(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def brain_silence(%Context{} = ctx, thread_id),
    do: TurnStorage.brain_silence(Sanctum.Context.actor(ctx), thread_id)

  @doc "The posts of a program turn that wait for their delivery (`Arca.TurnStorage.brain_posts/2`)."
  @spec brain_posts(Context.t(), turn()) :: {:ok, [row()]} | {:error, term()}
  def brain_posts(%Context{} = ctx, turn),
    do: TurnStorage.brain_posts(Sanctum.Context.actor(ctx), turn.id)

  @doc "What a program turn owes its brain next, from one view (`Arca.TurnStorage.brain_owed/2`)."
  @spec brain_owed(Context.t(), turn()) ::
          {:ok, :none | {:notice | :answer | :post, map()}} | {:error, term()}
  def brain_owed(%Context{} = ctx, turn),
    do: TurnStorage.brain_owed(Sanctum.Context.actor(ctx), turn.id)

  @doc """
  Mark a dispatched step whose effect cannot be known, under the turn's
  fence and the step's generation: a sibling the turn's pause already
  covers.
  """
  @spec mark_uncertain(Context.t(), turn(), step(), String.t() | nil) ::
          {:ok, step()} | {:error, term()}
  def mark_uncertain(%Context{} = ctx, turn, step, reason \\ nil),
    do:
      TurnStorage.mark_step_uncertain(Sanctum.Context.actor(ctx), step.id, reason, %{
        fence: turn.fence,
        generation: step.generation
      })

  @doc """
  Stop a turn on a call whose outcome is unknown: the step marked
  `uncertain`, its siblings settled and the turn paused `uncertain`, in one
  transaction (`TurnStorage.pause_uncertain/3`).
  `attrs`: `:step_id`, `:generation`, `:reason`, `:content`. The aborted
  row is broadcast after commit, and the step questions the pause closed
  are announced, as a turn's end does its own (`finish/4`).
  """
  @spec pause_uncertain(Context.t(), turn(), map()) ::
          {:ok,
           %{turn: turn(), aborted: row(), closed_questions: [map()], ended_questions: [row()]}}
          | {:error, term()}
  def pause_uncertain(%Context{} = ctx, turn, attrs) when is_map(attrs) do
    with {:ok, %{aborted: aborted} = paused} <-
           TurnStorage.pause_uncertain(
             Sanctum.Context.actor(ctx),
             turn.id,
             attrs |> Map.put_new(:fence, turn.fence) |> standing(:retiring)
           ) do
      Opus.questions_closed(ctx.instance, turn.athanor_id, paused.closed_questions)
      announce_lists(ctx, turn.thread_id, nil)
      broadcast(ctx, turn.thread_id, :message, aborted)
      Enum.each(paused.ended_questions, &broadcast(ctx, turn.thread_id, :message, &1))
      {:ok, paused}
    end
  end

  @doc """
  Set down a running turn a dead runner left with an unacknowledged
  uncertainty (`TurnStorage.pause_recovered/3`), the step questions it
  closed announced as `pause_uncertain/3` does.
  """
  @spec pause_recovered(Context.t(), turn(), String.t()) :: {:ok, turn()} | {:error, term()}
  def pause_recovered(%Context{} = ctx, turn, content) when is_binary(content) do
    with {:ok, paused} <-
           TurnStorage.pause_recovered(
             Sanctum.Context.actor(ctx),
             turn.id,
             standing(%{content: content, fence: turn.fence}, {:current, ctx.instance})
           ) do
      Opus.questions_closed(ctx.instance, paused.athanor_id, paused.closed_questions)
      announce_lists(ctx, turn.thread_id, nil)
      Enum.each(paused.ended_questions, &broadcast(ctx, turn.thread_id, :message, &1))
      {:ok, paused}
    end
  end

  @doc "Whether the turn holds an uncertainty its sender has not acknowledged."
  @spec unacknowledged_episode?(Context.t(), turn()) :: boolean()
  def unacknowledged_episode?(%Context{} = ctx, turn),
    do: TurnStorage.unacknowledged_episode?(Sanctum.Context.actor(ctx), turn.id) == true

  @doc "Whether the turn is restricted to replay-safe reads: any of its steps is `uncertain`."
  @spec restricted?(Context.t(), turn()) :: boolean()
  def restricted?(%Context{} = ctx, turn),
    do: TurnStorage.restricted?(Sanctum.Context.actor(ctx), turn.id) == true

  @doc """
  Close every unstarted step as skipped; with `only`, the ids of the
  steps to skip, those of them still unstarted.
  """
  @spec skip_steps(Context.t(), turn(), String.t(), [String.t()] | nil) ::
          {:ok, [step()]} | {:error, term()}
  def skip_steps(%Context{} = ctx, turn, reason, only \\ nil) do
    with {:ok, steps} <-
           TurnStorage.skip_steps(Sanctum.Context.actor(ctx), turn.id, reason, %{
             fence: turn.fence,
             only: only
           }) do
      Enum.each(steps, fn step ->
        with {:ok, row} <- Threads.get_message(Sanctum.Context.actor(ctx), step.result_message_id),
             do: broadcast(ctx, turn.thread_id, :message, row)
      end)

      {:ok, steps}
    end
  end

  @doc """
  The page's call `request` in `thread_id` ended unanswered
  (`TurnStorage.end_call/4`): no step of it is recorded or dispatched
  from now on, and its step still proposed is skipped with `reason`.
  Answers the call's turn and the steps skipped, or `nil` for a call
  with no row yet.
  """
  @spec end_call(Context.t(), String.t(), String.t(), String.t()) ::
          {:ok, %{turn_id: String.t(), skipped: [step()]} | nil} | {:error, term()}
  def end_call(%Context{} = ctx, thread_id, request, reason) do
    with {:ok, ended} <-
           TurnStorage.end_call(Sanctum.Context.actor(ctx), thread_id, request, reason) do
      for %{skipped: steps} <- List.wrap(ended), steps != [] do
        Enum.each(steps, fn step ->
          with {:ok, row} <-
                 Threads.get_message(Sanctum.Context.actor(ctx), step.result_message_id),
               do: broadcast(ctx, thread_id, :message, row)
        end)
      end

      {:ok, ended}
    end
  end

  @doc """
  Open the next generation of a replay-safe step, with a fresh child id
  for a step whose call runs a child and none for one that runs none.
  """
  @spec next_generation(Context.t(), turn(), step(), String.t() | nil) ::
          {:ok, step()} | {:error, term()}
  def next_generation(%Context{} = ctx, turn, step, child_execution_id),
    do:
      TurnStorage.next_generation(Sanctum.Context.actor(ctx), step.id, %{
        child_execution_id: child_execution_id,
        fence: turn.fence
      })

  # ---------------------------------------------------------------------------
  # The crew
  # ---------------------------------------------------------------------------

  @doc "The child thread `member` works in under `room_id`, made when none stands (`Arca.ThreadStorage.crew_thread/3`)."
  @spec crew_thread(Context.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def crew_thread(%Context{} = ctx, room_id, member),
    do: Threads.crew_thread(Sanctum.Context.actor(ctx), room_id, member)

  @doc """
  Archive the person's daily or workspace thread
  (`Arca.ThreadStorage.archive/2`): it moves behind their list's Archived
  filter, which the storage announces after the commit, with its window
  closed by the browser that holds it (`Opus.Browser`), and nothing else
  about it changes. Refused `:working` while work remains in it, and
  `:not_a_room` for a crew member's thread, which is retired (`retire/2`).
  """
  @spec archive(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def archive(%Context{} = ctx, thread_id),
    do: Threads.archive(Sanctum.Context.actor(ctx), thread_id)

  @doc """
  Retire a crew member's thread, the person's archive of it
  (`Arca.ThreadStorage.retire/2`): it admits nothing more and its
  member's next request opens a new one. It cancels nothing: refused
  `:working` while work remains in it, which the person stops first.
  """
  @spec retire(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def retire(%Context{} = ctx, thread_id),
    do: Threads.retire(Sanctum.Context.actor(ctx), thread_id)

  @doc """
  The kinds of a person's rooms, the threads a crew member's child thread
  works under: daily and workspace threads (`Arca.ThreadStorage.room_kinds/0`).
  """
  @spec room_kinds() :: [String.t()]
  defdelegate room_kinds(), to: Threads

  @doc """
  What a deletion of the thread takes, read before the person is asked
  (`Arca.ThreadStorage.deletion/2`): the threads that go, the readers
  whose memory of them is reset, and whether work goes on in them.
  """
  @spec deletion(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def deletion(%Context{} = ctx, thread_id),
    do: Threads.deletion(Sanctum.Context.actor(ctx), thread_id)

  @doc """
  Delete a thread, and with a room its crew members' child threads, as
  `shown` names them with their readers and whether it ends work
  (`Arca.ThreadStorage.delete/4`, refused `:moved` when that moved since), their open turns
  cancelled in the same transaction under the stamp each turn stores.
  The runtime still holding them, and then the descendants each turn's
  end settled, are the caller's to stop (`Aqua.Runner.stop_cancelled/2`)
  with the steps the deletion answered, then to tell each cancelled
  turn's thread its turn finished (`ended/2`), and last to erase the
  threads' files (`Arca.ThreadStorage.erase/2`), in that order: a runner
  that heard of its thread's end first would find its turn's rows gone
  and no dispatched call of it to cancel, and nothing is erased while
  what the deletion ended may still run. A runner on another member
  stops on hearing it. The holders of the program sessions the
  deletion owed their removal, its threads' and its readers', are closed
  once it commits (`Opus.Brain.forgotten/2`).
  """
  @spec delete_thread(Context.t(), String.t(), Threads.shown()) ::
          {:ok,
           %{
             deleted: [String.t()],
             readers: [String.t()],
             cancelled: [map()],
             forgotten: [map()],
             programs: [String.t()]
           }}
          | {:error, term()}
  def delete_thread(%Context{} = ctx, thread_id, shown) do
    actor = Sanctum.Context.actor(ctx)

    open = open_jobs(ctx, Enum.map(children(ctx, thread_id), & &1.id))

    with {:ok, %{cancelled: cancelled, forgotten: forgotten}} = deleted <-
           Threads.delete(actor, thread_id, shown, standing(%{}, :retiring)) do
      :ok = Opus.Brain.forgotten(ctx.instance, ctx.athanor_id, forgotten)
      ThreadList.removed(ctx, thread_id)
      Activity.cancelled(ctx, open, cancelled)
      deleted
    end
  end

  @doc "The crew threads under a room (`Arca.ThreadStorage.children/2`), none where they do not read."
  @spec children(Context.t(), String.t()) :: [map()]
  def children(%Context{} = ctx, room_id) do
    with {:error, _unread} <- Threads.children(Sanctum.Context.actor(ctx), room_id), do: []
  end

  @doc """
  Tell each thread of the turns `cancelled` that its turn finished, once
  the runtime that held them was stopped (`delete_thread/3`).
  """
  @spec ended(Context.t(), [map()]) :: :ok
  def ended(%Context{} = ctx, cancelled) when is_list(cancelled),
    do: announce_ended(ctx, cancelled)

  @doc """
  What the person's stop says of the work it ended, wherever it is
  pressed: the error of each turn it cancels, and so the answer a crew
  member's stopped job gives its room, which Aqua reads as the person's
  act.
  """
  @spec stopped() :: String.t()
  def stopped, do: "the person stopped it"

  @doc """
  The person's stop of a workspace thread or a crew member's thread: its
  work ends in one transaction (`Arca.TurnStorage.stop_work/3`), a
  workspace thread's in it and in its crew members' threads, a crew
  member's thread's with the requests its jobs answer; each under the
  stamp each turn stores. A workspace thread's stored outcome is
  then `stopped`; the person reads it `stopped`, or `needs_you` while a
  card of it waits. The runtime
  still holding the cancelled turns, and then the descendants each turn's
  end settled, are the caller's to stop (`Aqua.Runner.stop_cancelled/2`,
  and the thread's own runner for the turns it holds). The thread's place
  in the person's list is announced after the commit.
  """
  @spec stop_work(Context.t(), String.t()) ::
          {:ok, %{cancelled: [map()], aborted: [map()]}} | {:error, term()}
  def stop_work(%Context{} = ctx, thread_id) do
    actor = Sanctum.Context.actor(ctx)

    open = open_jobs(ctx, [thread_id | Enum.map(children(ctx, thread_id), & &1.id)])

    with {:ok, %{cancelled: cancelled, aborted: aborted}} = stopped <-
           TurnStorage.stop_work(actor, thread_id, standing(%{error: stopped()}, :retiring)) do
      # Each row a stopped turn left, told to its thread's viewers as
      # `append_aborted/3` tells one; then what a
      # turn's own end does after its commit (`finish/4`), for each turn
      # the stop ended, and the deliveries it left nothing to land woken
      # to say so.
      Enum.each(aborted, &broadcast(ctx, &1.thread_id, :message, &1))
      Enum.each(cancelled, &Opus.end_turn_programs(ctx.instance, ctx.athanor_id, &1.turn_id))
      announce_lists(ctx, thread_id, nil)
      Activity.cancelled(ctx, open, cancelled)
      announce_ended(ctx, cancelled)
      wake_crew(ctx)
      stopped
    end
  end

  # Each thread whose turns a committed write cancelled hears that its
  # turn finished: the runner holding one, on whichever member, stops
  # what it holds of it on hearing (`Aqua.Runner`).
  defp announce_ended(ctx, cancelled) do
    cancelled
    |> Enum.map(& &1.thread_id)
    |> Enum.uniq()
    |> Enum.each(&broadcast(ctx, &1, :turn_finished, %{status: "cancelled"}))
  end

  @doc """
  An opening whose delivery is refused for good, with the consumer's
  receipt (`Arca.TurnStorage.refuse_opening/4`): the opening ends, and
  the server's `error` report, a row of the workspace thread itself, says
  why the work could not start. The thread's place in the person's list
  is announced and the report's row broadcast after the commit.
  """
  @spec refuse_opening(Context.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def refuse_opening(%Context{} = ctx, workspace_id, opening_id, attrs) when is_map(attrs) do
    with {:ok, %{workspace: thread, report: report}} <-
           TurnStorage.refuse_opening(Sanctum.Context.actor(ctx), workspace_id, opening_id, attrs) do
      announce_lists(ctx, workspace_id, nil)
      if report, do: broadcast(ctx, workspace_id, :message, report)
      {:ok, thread}
    end
  end

  # The open turns a write that may cancel them leaves no row of after it:
  # read first, so its announcement names the jobs it ended. A read that
  # fails announces none of them.
  defp open_jobs(ctx, thread_ids) do
    case Activity.open_turns(ctx, thread_ids) do
      {:ok, turns} -> turns
      {:error, _unread} -> []
    end
  end

  # ---------------------------------------------------------------------------
  # Workspace threads
  # ---------------------------------------------------------------------------

  @doc """
  Open a workspace thread, or ask an existing one again: the thread and
  its opening, with the `workspace_open` record, in one transaction
  (`Arca.TurnStorage.open_workspace/2`, whose `attrs` these are). The
  opening is broadcast on the workspace thread after the commit, its
  place in the person's list announced, and the crew's delivery consumer
  woken. Nothing is written on a daily thread.
  """
  @spec open_workspace(Context.t(), map()) ::
          {:ok, %{workspace: map(), opening: row()}} | {:error, term()}
  def open_workspace(%Context{} = ctx, attrs) when is_map(attrs) do
    with {:ok, %{workspace: workspace, opening: opening}} = opened <-
           TurnStorage.open_workspace(Sanctum.Context.actor(ctx), attrs) do
      announce_lists(ctx, workspace.id, nil)
      broadcast(ctx, workspace.id, :message, opening)
      wake_crew(ctx)
      opened
    end
  end

  @doc """
  Report the outcome of the workspace thread `turn` runs in, under its
  fence (`Arca.TurnStorage.report_workspace/4`): its report written as a
  row of the thread itself, and the thread moved to the outcome once its
  work is finished. The thread's place in the person's list is announced
  and the report's row broadcast after the commit. Answers the thread.
  """
  @spec report_workspace(Context.t(), turn(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def report_workspace(%Context{} = ctx, turn, outcome, attrs) when is_map(attrs) do
    with {:ok, %{workspace: thread, report: report}} <-
           TurnStorage.report_workspace(
             Sanctum.Context.actor(ctx),
             turn.id,
             outcome,
             Map.put_new(attrs, :fence, turn.fence)
           ) do
      announce_lists(ctx, thread.id, nil)
      broadcast(ctx, thread.id, :message, report)
      {:ok, thread}
    end
  end

  @doc """
  Aqua's card rows, put by `turn` under its fence (`Arca.Cards.put/3`,
  whose `attrs` it takes). A card that comes to wait, or no longer
  waits, moves its workspace thread's state, which the person's list
  shows, so the thread's place there is announced after the commit.

  With `:thread` naming a shared thread, which no athanor owns, the rows
  are written by the platform actor for the context's athanor, whose
  person's seat and the turn's stamp the store checks at the commit
  (`Arca.Cards.put/3`'s shared side); no list of the person's holds that
  thread.
  """
  @spec put_cards(Context.t(), turn(), map()) :: {:ok, [map()]} | {:error, term()}
  def put_cards(%Context{} = ctx, turn, %{thread: thread_id} = attrs) when is_binary(thread_id),
    do:
      Arca.Cards.put(
        Prima.Actor.system(ctx.instance),
        turn.id,
        attrs |> Map.put(:athanor_id, ctx.athanor_id) |> standing({:current, ctx.instance})
      )

  def put_cards(%Context{} = ctx, turn, attrs) when is_map(attrs) do
    with {:ok, results} <- Arca.Cards.put(Sanctum.Context.actor(ctx), turn.id, attrs) do
      announce_lists(ctx, turn.thread_id, nil)
      {:ok, results}
    end
  end

  @doc """
  A canvas's send of acts on cards, landing in `thread_id`, every act or
  none (`Arca.Cards.send/3`, whose `attrs` it takes). An act that ends a
  card's wait moves its workspace thread's state, so the thread's place
  in the person's list is announced after the commit. The send that
  recorded the thread's `card_send` record, and one that holds an
  answer (`Aqua.Crew.at_once?/1`), wakes the crew's delivery consumer
  after its commit, which tells Aqua once the thread's sends are quiet,
  or at once for an answer; a lost wake is delivered by its tick.

  A send into a shared thread, which no athanor owns, is the platform
  actor's naming the person in `:person_id`, whose seat and frame the
  store checks (`Arca.Cards.send/3`'s shared side). It records nothing
  and wakes no crew: the seats it marks are found by the crew's tick.
  """
  @spec send_cards(Context.t(), String.t(), map()) ::
          {:ok, %{rows: [row()], recorded: boolean()}} | {:error, term()}
  def send_cards(%Context{} = ctx, thread_id, attrs) when is_map(attrs) do
    if Prima.UUID7.id?(thread_id, "sth"),
      do: Arca.Cards.send(Prima.Actor.system(ctx.instance), thread_id, attrs),
      else: send_own_cards(ctx, thread_id, attrs)
  end

  defp send_own_cards(ctx, thread_id, attrs) do
    with {:ok, sent} <- Arca.Cards.send(Sanctum.Context.actor(ctx), thread_id, attrs) do
      announce_lists(ctx, thread_id, nil)
      if sent.recorded or Aqua.Crew.at_once?(Map.get(attrs, :acts, [])), do: wake_crew(ctx)
      {:ok, sent}
    end
  end

  @doc """
  A post of `turn` into the thread it runs in, under its fence
  (`Arca.TurnStorage.append_turn_row/3`): its text, in `:payload` the
  files stored under its `:id` and its links, and in `:card_id` the card
  it is on, a card's first row. Broadcast after the commit.
  """
  @spec post(Context.t(), turn(), map()) :: {:ok, row()} | {:error, term()}
  def post(%Context{} = ctx, turn, attrs) when is_map(attrs) do
    with {:ok, row} <-
           turn_row(ctx, turn, %{
             id: Map.fetch!(attrs, :id),
             author: Prima.Author.agent(),
             kind: "text",
             content: Map.get(attrs, :content, ""),
             payload: Map.get(attrs, :payload),
             card_id: Map.get(attrs, :card_id)
           }) do
      announce_lists(ctx, turn.thread_id, nil)
      {:ok, row}
    end
  end

  @doc """
  A thread's steps across its turns, newest first, by cursor
  (`Arca.TurnStorage.thread_steps/3`).
  """
  @spec thread_steps(Context.t(), String.t(), keyword()) :: {:ok, [step()]} | {:error, term()}
  def thread_steps(%Context{} = ctx, thread_id, opts \\ []),
    do: TurnStorage.thread_steps(Sanctum.Context.actor(ctx), thread_id, opts)

  @doc """
  Whether the person's stop in the workspace thread `thread_id` would end
  anything, in it or in a crew thread under it, a page's call among it
  (`Arca.TurnStorage.stop_ends?/2`).
  """
  @spec stop_ends?(Context.t(), String.t()) :: boolean() | {:error, term()}
  def stop_ends?(%Context{} = ctx, thread_id),
    do: TurnStorage.stop_ends?(Sanctum.Context.actor(ctx), thread_id)

  @doc "The requests of a thread still waiting on a crew member's reply, oldest first."
  @spec pending_requests(Context.t(), String.t()) :: [row()] | {:error, term()}
  def pending_requests(%Context{} = ctx, thread_id),
    do: Threads.pending_requests(Sanctum.Context.actor(ctx), thread_id: thread_id)

  @doc """
  The crew members of the room `thread_id` whose turn waits on its person's
  answer (`Arca.TurnStorage.members_asking/2`), by name: what the room's
  open requests say of each, never the question.
  """
  @spec members_asking(Context.t(), String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def members_asking(%Context{} = ctx, thread_id),
    do: TurnStorage.members_asking(Sanctum.Context.actor(ctx), thread_id)

  # ---------------------------------------------------------------------------
  # Reads
  # ---------------------------------------------------------------------------

  @doc "The rows a turn may read now, in `seq` order (`TurnStorage.projection/2`)."
  @spec projection(Context.t(), turn()) :: {:ok, [row()]} | {:error, term()}
  def projection(%Context{} = ctx, turn),
    do: TurnStorage.projection(Sanctum.Context.actor(ctx), turn.id)

  @doc "Drain the steer rows past the turn's boundary, moving the boundary."
  @spec drain_steer(Context.t(), turn()) :: {:ok, [row()]} | {:error, term()}
  def drain_steer(%Context{} = ctx, turn),
    do: TurnStorage.drain_steer(Sanctum.Context.actor(ctx), turn.id, %{fence: turn.fence})

  @doc "Whether `row`, of a turn of `agent`, is a post written into it (`TurnStorage.post?/2`)."
  @spec post?(row(), String.t()) :: boolean()
  defdelegate post?(row, agent), to: TurnStorage

  @doc "Whether a steer row waits past the turn's boundary."
  @spec steer_pending?(Context.t(), turn()) :: boolean()
  def steer_pending?(%Context{} = ctx, turn),
    do: TurnStorage.steer_pending?(Sanctum.Context.actor(ctx), turn.id) == true

  @doc "One turn, re-read."
  @spec turn(Context.t(), String.t()) :: {:ok, turn()} | {:error, term()}
  def turn(%Context{} = ctx, turn_id), do: TurnStorage.get(Sanctum.Context.actor(ctx), turn_id)

  @doc """
  The shared thread a turn's question was asked beside, as its send
  bound it into the turn's options (`Aqua.Runner.send_message/5`'s
  `:room`): `%{"shared_thread_id" => id, "title" => title}`, or nil for a
  question asked outside any chat. The one reading of it: what the
  turn's `threads` reads address (`Aqua.Providers.Thread`), what the
  turn is told (`Aqua.Loop.Turn`), whether a send steers it
  (`Aqua.Runner`) and the chat a line's Paste names
  (`PrismWeb.ThreadPaneLive`).
  """
  @spec asked_beside(turn() | nil) :: %{String.t() => String.t()} | nil
  defdelegate asked_beside(turn), to: TurnStorage

  @typedoc """
  The shared threads a turn's tool calls may address: the one chat its
  question, or the work it continues, was asked beside, or none asked
  beside at all (`Aqua.Providers.Thread.seated/3`). Every send of a turn
  states one (`Aqua.Runner.send_message/5`).
  """
  @type reach :: :no_chat | {:beside, %{String.t() => String.t()}}

  @doc """
  The reach a send continuing earlier work states (`t:reach/0`),
  read from the work's stored cause, the one reading every such sender
  asks:

    * `{:turn, id}`: the turn's own (`asked_beside/1`), beside no chat
      where it was asked beside none;
    * `{:request, row}`: a crew request's, its asking turn's (`from_turn`);
    * `{:opening, row}`: a workspace thread's opening's, the turn that
      opened it, or beside no chat for one a person opened themself;
    * `{:workspace, id}`: a workspace thread's, its newest work's as the
      state's rule reads work (`Arca.TurnStorage.workspace_cause/2`): a
      turn's, or an opening's no turn took.

  A cause that cannot be read, or names none of these, is an error: the
  send it was for is refused or held, never sent unbound.
  """
  @spec reach(Context.t(), tuple()) :: {:ok, reach()} | {:error, term()}
  def reach(%Context{} = ctx, {:turn, turn_id}) when is_binary(turn_id) do
    with {:ok, turn} <- turn(ctx, turn_id) do
      case asked_beside(turn) do
        nil -> {:ok, :no_chat}
        room -> {:ok, {:beside, room}}
      end
    end
  end

  def reach(%Context{} = ctx, {:request, row}) do
    case payload(row) do
      %{"from_turn" => turn_id} when is_binary(turn_id) -> reach(ctx, {:turn, turn_id})
      _no_cause -> {:error, :no_cause}
    end
  end

  def reach(%Context{} = ctx, {:opening, %{kind: "opening"} = row}) do
    case {payload(row), row.author} do
      {%{"from" => %{"turn" => turn_id}}, _author} when is_binary(turn_id) ->
        reach(ctx, {:turn, turn_id})

      {_payload, author} when author == ctx.user_id ->
        {:ok, :no_chat}

      _no_cause ->
        {:error, :no_cause}
    end
  end

  def reach(%Context{} = ctx, {:workspace, workspace_id}) when is_binary(workspace_id) do
    case TurnStorage.workspace_cause(Sanctum.Context.actor(ctx), workspace_id) do
      {:ok, {:turn, turn_id}} -> reach(ctx, {:turn, turn_id})
      {:ok, {:opening, row}} -> reach(ctx, {:opening, row})
      {:error, _} = refused -> refused
    end
  end

  def reach(%Context{}, _cause), do: {:error, :no_cause}

  @doc "A turn's read threads as its row stands; a turn that cannot be read holds none."
  @spec turn_threads(Context.t(), String.t()) :: [String.t()]
  def turn_threads(%Context{} = ctx, turn_id) do
    case turn(ctx, turn_id) do
      {:ok, %{read_threads: stored}} -> Arca.ThreadStorage.threads_of(stored)
      {:error, _unread} -> []
    end
  end

  @doc "A turn's steps in order."
  @spec steps(Context.t(), turn()) :: {:ok, [step()]} | {:error, term()}
  def steps(%Context{} = ctx, turn), do: TurnStorage.steps(Sanctum.Context.actor(ctx), turn.id)

  @doc "One step, re-read."
  @spec step(Context.t(), String.t()) :: {:ok, step()} | {:error, term()}
  def step(%Context{} = ctx, step_id), do: TurnStorage.step(Sanctum.Context.actor(ctx), step_id)

  @doc """
  What the thread's latest turn (`TurnStorage.latest/2`) has used, as the
  thread's menu shows it and `:usage` tells it: the usage its steps count
  (`Arca.TurnStorage.commit_events/3`), a model step's own or a program's
  `program.start` step's, added up by model, and whether all of it was
  counted (`:complete`), only some (`:partial`), or none (`:unavailable`,
  unknown and never zero). A thread with no turn yet has used none, and
  one that cannot be read now is unknown.
  """
  @spec usage(Context.t(), String.t()) :: map()
  def usage(%Context{} = ctx, thread_id) do
    actor = Sanctum.Context.actor(ctx)

    with {:ok, %{} = turn} <- TurnStorage.latest(actor, thread_id),
         {:ok, steps} <- TurnStorage.steps(actor, turn.id) do
      steps
      |> Enum.map(&stored_usage(&1.usage))
      |> Enum.filter(&is_map/1)
      |> told()
    else
      {:ok, nil} -> %{input: 0, output: 0}
      {:error, _unread} -> %{input: 0, output: 0, accounting: :unavailable}
    end
  end

  # The counted steps added up: each model's counts, and how many of the
  # results were counted only in part or not at all.
  defp told(counted) do
    models =
      Enum.reduce(counted, %{}, fn usage, models ->
        Map.merge(models, usage["models"] || %{}, fn _model, a, b ->
          Map.merge(a, b, fn _name, x, y -> x + y end)
        end)
      end)

    sum = fn name -> models |> Map.values() |> Enum.map(&(&1[name] || 0)) |> Enum.sum() end
    missed = fn name -> counted |> Enum.map(&(&1[name] || 0)) |> Enum.sum() end

    %{
      input: sum.("input_tokens"),
      output: sum.("output_tokens"),
      models: models |> Map.keys() |> Enum.sort(),
      accounting: accounting(missed.("partial"), missed.("unknown"), models)
    }
  end

  defp accounting(_partial, _unknown, models) when map_size(models) == 0, do: :unavailable
  defp accounting(0, 0, _models), do: :complete
  defp accounting(_partial, _unknown, _models), do: :partial

  defp stored_usage(json) when is_binary(json), do: Jason.decode!(json)
  defp stored_usage(usage), do: usage

  @doc "The open turns of a thread, oldest first."
  @spec open_turns(Context.t(), String.t()) :: {:ok, [turn()]} | {:error, term()}
  def open_turns(%Context{} = ctx, thread_id),
    do: TurnStorage.open_turns(Sanctum.Context.actor(ctx), thread_id)

  @doc """
  The open turn a chain's call comes from: the one the gate's turn
  lineage names (`args["turn_id"]`) among the open turns of its thread
  (`args["thread_id"]`), both stamped by the host and never by the caller
  (`Sanctum.Dispatch`). A call with no turn lineage, such as a reagent's
  run's, a key's, a webhook's or a schedule's, answers
  `{:error, :not_addressable}`.
  """
  @spec calling_turn(Context.t(), map()) :: {:ok, turn()} | {:error, term()}
  def calling_turn(%Context{} = ctx, %{"thread_id" => thread_id, "turn_id" => turn_id})
      when is_binary(thread_id) and is_binary(turn_id) do
    with {:ok, turns} <- open_turns(ctx, thread_id) do
      case Enum.find(turns, &(&1.id == turn_id)) do
        nil -> {:error, :not_addressable}
        turn -> {:ok, turn}
      end
    end
  end

  def calling_turn(%Context{}, _args), do: {:error, :not_addressable}

  @doc """
  The open turn a chain's call comes from (`calling_turn/2`), held by the
  holder that made the call: the turn's lineage names the fence the call
  was made under (`args["fence"]`, stamped by the host), and a call made
  under a fence the turn no longer holds, a holder a takeover replaced,
  is `{:error, :superseded}`. What a write under the turn's fence takes it
  from, so a writer that lost the turn writes nothing (`post/3`,
  `report_workspace/4`).
  """
  @spec held_turn(Context.t(), map()) :: {:ok, turn()} | {:error, term()}
  def held_turn(%Context{} = ctx, args) do
    with {:ok, turn} <- calling_turn(ctx, args) do
      if args["fence"] == turn.fence, do: {:ok, turn}, else: {:error, :superseded}
    end
  end

  @doc """
  Every thread with an open turn, across tenants — the boot's
  recovery scan; `{:error, :unavailable}` when the database cannot answer.
  """
  @spec with_open_turns(Prima.Instance.t()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, :unavailable}
  def with_open_turns(%Prima.Instance{} = instance), do: TurnStorage.with_open_turns(instance)

  @doc """
  Whether `instance`'s file holds an open turn in any of its
  athanors, a running, paused or queued one (`Arca.TurnStorage.open_turn?/1`).
  `{:error, :unavailable}` when the database cannot answer.
  """
  @spec open_turn?(Prima.Instance.t()) :: {:ok, boolean()} | {:error, :unavailable}
  def open_turn?(%Prima.Instance{} = instance), do: TurnStorage.open_turn?(instance)

  @doc "The agent bytes a turn pinned, by their digest."
  @spec agent_revision(Context.t(), turn()) :: {:ok, binary()} | {:error, term()}
  def agent_revision(%Context{} = ctx, %{agent_revision_digest: digest}) when is_binary(digest),
    do: Arca.AgentRevisions.get(Context.actor(ctx), digest)

  @doc """
  Announce an ephemeral console event on the thread's topic — a
  delta, the tool activity, the usage, the sender's intents — without a
  row: a `Cyfr.Bus.ThreadEvent` of `kind` carrying `data`.
  """
  @spec announce(Context.t(), String.t(), Cyfr.Bus.ThreadEvent.kind(), term()) :: :ok
  def announce(%Context{} = ctx, thread_id, kind, data \\ nil),
    do: broadcast(ctx, thread_id, kind, data)

  @doc """
  Whether a row is a request to a crew member: it names its addressee and
  stands in one of a request's statuses
  (`Arca.ThreadStorage.request_statuses/0`). Any other message that names
  an addressee has no status, and an opening, which has one, names none.
  """
  @spec request?(row()) :: boolean()
  def request?(%{addressee: addressee, status: status}),
    do: is_binary(addressee) and status in Threads.request_statuses()

  def request?(_row), do: false

  @doc "The decoded `payload` of a message row."
  @spec payload(row()) :: map()
  def payload(row), do: Threads.payload(row)

  # What a row says it depends on and cites, read from that row alone
  # (`TurnStorage.join_read/3`'s `also:`).
  defp said_by(row) do
    %{
      names: named(row),
      copies: kept(row) ++ files_carried(row),
      from: from_turn(row),
      cites: cites(row)
    }
  end

  defp named(%{workspace_id: id}) when is_binary(id), do: [id]

  defp named(%{kind: "opening"} = row) do
    case payload(row) do
      %{"from" => %{"thread" => id}} -> ids(id)
      _none -> []
    end
  end

  defp named(_row), do: []

  defp cites(%{kind: "opening"} = row) do
    case payload(row) do
      %{"from" => %{"thread" => daily}, "refs" => refs} when is_binary(daily) and is_list(refs) ->
        %{thread: daily, posts: ids(refs)}

      _none ->
        nil
    end
  end

  defp cites(_row), do: nil

  defp kept(%{kind: "report"} = row), do: ids(payload(row)["read_threads"])
  defp kept(_row), do: []

  defp files_carried(row),
    do: Enum.flat_map(Aqua.Attachments.refs_of(row), &Aqua.Attachments.copied_threads/1)

  defp from_turn(row), do: ids(payload(row)["from_turn"])

  defp ids(stored), do: for(id <- List.wrap(stored), is_binary(id) and id != "", do: id)

  @doc "One message row of the tenant."
  @spec message(Context.t(), String.t()) :: {:ok, row()} | {:error, term()}
  def message(%Context{} = ctx, message_id),
    do: Threads.get_message(Sanctum.Context.actor(ctx), message_id)

  @doc "The crew member a thread names for its Aqua, or nil (`Arca.ThreadStorage.workspace_member/2`)."
  @spec thread_member(Context.t(), String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  def thread_member(%Context{} = ctx, thread_id),
    do: Threads.workspace_member(Context.actor(ctx), thread_id)

  @doc "The thread a turn belongs to."
  @spec thread(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def thread(%Context{} = ctx, thread_id), do: Threads.get(Sanctum.Context.actor(ctx), thread_id)

  # ---------------------------------------------------------------------------
  # Internal
  # ---------------------------------------------------------------------------

  # The thread's place in its person's list and, for a crew member's turn,
  # its job, announced before the thread's own events: a holder of the
  # thread acts on those, so nothing of this write is still reading once
  # they are heard.
  defp announce_lists(ctx, thread_id, job) do
    ThreadList.changed(ctx, thread_id)

    case job do
      {:started, turn} -> Activity.started(ctx, turn)
      {:ended, turn} -> Activity.ended(ctx, turn)
      nil -> :ok
    end
  end

  # What a row is to a viewer: a request to a crew member, a reply
  # answering one, or any other row.
  defp row_kind(%{reply_to: reply_to}) when is_binary(reply_to), do: :reply
  defp row_kind(row), do: if(request?(row), do: :request, else: :message)

  # A wake-up for the delivery consumer, after the commit that recorded
  # its work; a lost one is delivered by its tick.
  defp wake_crew(ctx) do
    _ =
      Cyfr.Bus.broadcast_global(
        ctx.instance,
        Cyfr.Bus.crew_deliveries(),
        Cyfr.Bus.CrewPending.new(Sanctum.Context.actor(ctx))
      )

    :ok
  end

  # Durable rows reach viewers only after their transaction committed. A
  # row is plain data already (`Arca.TurnStorage` answers maps); a
  # refused or failed publish costs the viewers one update, never the
  # write.
  defp broadcast(ctx, thread_id, kind, data) do
    actor = Sanctum.Context.actor(ctx)
    event = Cyfr.Bus.ThreadEvent.new(actor, thread_id, kind, data)
    _ = Cyfr.Bus.broadcast(actor, Cyfr.Bus.thread(actor, thread_id), event)
    :ok
  end

  # The same send, as far as the rows can tell: the same actor, text,
  # attachments, and the work it asked for.
  defp same_send?(message, turn, attrs) do
    wanted = Map.get(attrs, :message, %{})
    wanted_turn = Map.get(attrs, :turn)
    payload = Threads.payload(message)

    message.author == Map.get(wanted, :author) and
      message.content == (Map.get(wanted, :content) || "") and
      Map.get(payload, "attachments") == attachments_of(Map.get(wanted, :payload)) and
      same_work?(turn, wanted_turn, Map.get(attrs, :steer_turn_id))
  end

  defp attachments_of(nil), do: nil

  defp attachments_of(payload) when is_map(payload), do: payload["attachments"]

  defp same_work?(nil, nil, nil), do: true

  defp same_work?(%{id: id}, nil, steer_id) when is_binary(steer_id), do: id == steer_id

  defp same_work?(%{message_id: message_id} = turn, %{} = wanted, nil)
       when is_binary(message_id) do
    turn.agent == Map.get(wanted, :agent) and
      turn.model == Map.get(wanted, :model) and
      asked_options(turn.options) == asked_options(encode(Map.get(wanted, :options)))
  end

  defp same_work?(_turn, _wanted, _steer), do: false

  # The options a turn was asked for: the crew member its start pinned
  # among them is none (`TurnStorage.start/3`).
  defp asked_options(nil), do: %{}
  defp asked_options(json), do: json |> Jason.decode!() |> Map.delete("member")

  defp encode(nil), do: nil
  defp encode(value), do: Jason.encode!(value)
end
