# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.TurnStorage do
  @moduledoc """
  The durable turn: `turns`, `turn_steps`, the message rows a turn
  writes and the events it records, each transition one transaction.

  A turn is accepted with its message (`accept_message/3`), started under
  the athanor's standing with its pins (`start/3`), and every runner-owned write
  names the `fence` the runner holds: the transaction's first write is a
  conditional update of the turn row on that fence, which takes the row's
  lock, so a runner whose fence another process moved (`supersede/3`,
  `takeover/3`, `pause_recovered/3`) is refused `{:error, :superseded}`
  before it reads or writes anything else, and one that names no fence is
  refused `{:error, :fence_required}`. A host transition that takes a turn
  over compares the fence it read and raises it by one in the same write,
  so fences only grow.
  A step is proposed before its effect (`commit_events/3`), flipped to
  `dispatched` in its own commit (`dispatch_step/3`), and closed with its
  result row and outcome together (`close_step/4`). A turn is no
  execution and writes no execution events; the runs it starts are roots
  of their own that name it (`executions.turn_id`). A turn is `paused`
  only on a call whose outcome is unknown, waiting on its person
  (`pause_uncertain/3`, `pause_recovered/3`), and `resume/3` takes it on;
  `finish/4` is the one terminal write.

  Multi-row writes that append a message run under `with_seq_retry/1`:
  the `(thread_id, seq)` race surfaces as a changeset raise inside
  the transaction and the whole transaction is retried.

  ## The turn's read threads

  `turns.read_threads` are the ids of the threads whose posts the turn
  has read (`Arca.ThreadStorage.threads_text/1`), a list that only grows,
  by which a thread's deletion finds the turn. What a turn reads of
  threads' rows is decided and recorded in one transaction before it is
  read (`join_read/3`): which rows it is handed and the threads they
  depend on. A step's threads join in the transaction that writes it,
  after the turn row is taken: those it opens with (`put_step/3`'s
  `:threads` and `:threads_from`) and those its result carries
  (`close_step/4`'s `:threads`).

  ## The thread claim

  Which root turn may run at all is the thread's, not the turn's:
  `threads.active_turn_id` (`Arca.ThreadStorage`). `start/3` takes it in
  the transaction that moves the turn to `running`, naming the consumed
  sequence the caller read; `finish/4` gives it up; `takeover/3` and
  `pause_recovered/3` take it from a turn whose holder is not the lease's
  live owner, in the same transaction that counts the recovery — so an
  opening that did not take the claim cannot spend one.
  A pause keeps the claim: the turn is still this server's work.

  ## Crew requests and replies

  A request to a crew member is a row of its room accepted with the
  `crew_request` outbox record that delivers it (`accept_message/3`'s
  `:request`), and a turn a delivered request opens stores the reply
  address. Every terminal write of such a turn (`finish/4`) records its
  `crew_reply` in that transaction, so a crash after the commit loses no
  answer. The consumer's receipt is written in the transaction that lands
  the delivery (`accept_message/3`'s `:receipt`), and a reply marks the
  requests it answers in that transaction too (`:answers`).

  ## Workspace threads

  A workspace thread is opened, or asked again, in one transaction
  (`open_workspace/2`): the thread, its opening row and the
  `workspace_open` record whose delivery opens the turn on that opening
  (`accept_message/3`'s `:opening_id`). Nothing of it is written on a
  daily thread, and nothing of its work goes there after: how its work
  ended is a row of the thread itself (`reported!/5`).

  One rule decides its state (`work_state!/2`), read from the rows of its
  room, the workspace thread and the crew threads under it, under the
  room's locks, and every write that changes a turn or a row of the room
  asks it afterwards in its own transaction: an opening; an acceptance
  there or in a crew thread (a post, a steer, an opening's delivery, a
  request, an answer); a turn's start, pause, recovery's pause, resume,
  report, skip and end; the person's stop (`stop_work/3`); a refused
  opening (`refuse_opening/4`); a nudge; and a write of a card's rows
  (`Arca.Cards`). The rule alone writes `workspace_state`, a copy kept
  for readers outside a transaction that no write or guard reads.

  A turn that waits on its person's answer, to its program's question or
  to a permission card, is the one thing of the state that no write keeps:
  its deadline ends it on the clock, so it is read where the thread is
  (`read_now/2`, by `Arca.ThreadStorage.get/2` and `list/2`), over the
  stored copy, and nothing is wrong of it between two writes. A write that
  begins or ends such a wait, a program's question's (`commit_events/3`,
  `end_questions/3`, a turn's pause or end) or a permission card's
  (`Arca.Questions`), only tells the thread's readers to read again
  (`wait_moved!/2`).

  Each turn records how it ended the room's work on its own row
  (`ended_as`, at the room's position `ended_seq`, in the room's order of
  its recorded endings `ended_order`): its report `done`
  (`report_workspace/4`, once a turn since the person's newest word, with
  its report row); an end of the workspace thread's own turn that did not
  report (`finish/4`) `error` when it failed, was uncertain or was
  cancelled because the server could neither resume nor start it
  (`:ended_by` `:recovery`), said once in the thread: by the line its
  ender handed the end (`finish/4`'s `:line`), else by an `error` report
  whose summary is the error; and `stopped`, with no report, when an act of the person
  cancelled it (`:ended_by` `:person`: a stop, a deletion of what it
  read, the athanor's archive); a crew member's turn records only the
  person's stop, its error staying a reply to its parent. An opening
  refused for good reads `error`, and a request or opening the person's
  stop ended reads `stopped`, each at its own position.

  The window opens at the room's newest row of new work, a person's post
  or opening; Aqua's opening and a page's call are none. In order, the
  thread reads:

    1. `needs_you` while a card of it is visible and waiting, or a turn
       there, a page's call's among them, waits on the person's answer, to
       its program's question or to a permission card of its own or of a
       run it started (`asking/1`), whatever other work runs;
    2. `open` while work can run: a running turn that has not reported
       inside the window, a queued turn whose thread holds no paused
       turn, a request still waiting for its crew member's answer whose
       member's thread holds none, an opening still waiting for its turn
       in a thread that holds none;
    3. `stopped` while a turn is paused, at an unknown outcome waiting on
       its person, whatever waits behind it;
    4. the newest ending inside the window; at one position the
       workspace thread's own endings decide, the one recorded last (its
       turns' in the order the room recorded them, `ended_order`), so the
       thread never reads other than the last report the person was given
       there; a crew member's decides only where it has none there, tied
       `error`, then `stopped`, then `done`; a `done` stands only while no
       task card of the thread is open (`Prima.Card.open_task?/1`, the
       canvas's own count), and reads `open` while one is, until a card
       write closes the last;
    5. `open` when nothing ended it.

  A turn of a page's call (`page_call`) is never the thread's work and
  never speaks for it (`work_state!/2`), whoever wrote the call. The
  thread's newest work, which its cause continues (`workspace_cause/2`),
  is read by the same definition. A crew member's answer to a
  request the person's stop ended is a row that opens no turn and steers
  none, whatever the thread reads when it lands (`accept_message/3`).

  A write taking more than one thread row takes them in the one order
  `Arca.ThreadStorage.lock_threads!/2` states, as does a write of a turn
  in a crew thread that may move its room (a workspace thread's state, or
  a room's archive): its turn, then the athanor's row, then the thread
  rows.

  ## The archive

  A daily or a workspace thread is archived only while no work remains in
  it or in a crew thread under it (`work_remains?/2`, the one rule's
  shared reading, `Arca.ThreadStorage.archive/2`), and new work there
  takes it out again, each write clearing it by its own statement in its
  own transaction, which holds the thread's row, archived or not, until
  the work commits, so an archive and new work there wait on each other
  (`Arca.ThreadStorage.unarchive!/2`): an acceptance that
  opens or steers a turn there or in a crew thread under it, a person's
  post or a report that starts work among them, and not a page's call
  (`accept_message/3`); and a further opening (`open_workspace/2`). A
  write in a crew thread takes the athanor's row before the thread rows
  (`work_lock!/2`; an acceptance there takes its room's row and its own
  together, `work_rows!/2`), as a write that may move a workspace
  thread's state does. A retired crew thread is another fact
  (`retired_at`): it admits nothing.

  ## The turn's standing

  A turn is admitted under the athanor's standing (`Prima.ExecutionGrant`):
  `start/3` takes the turn's capture (`attrs[:grant]`) and the identity
  domain's check over it (`attrs[:verify]`), asks the check in its
  transaction and stores the grant's generation on the row
  (`athanor_generation`), the turn's stamp. Every later write that names
  the turn's standing takes `attrs[:grant]` — `:stored` for the stamp the
  turn row carries, or a grant that must be that stamp — and
  `attrs[:verify]`, asked inside the transaction once the turn row is
  taken at its fence and read again, before any step row is locked.

  A write that carries the turn's effect is verified: the caller's check
  is `Sanctum.ExecutionStanding.verify/2`, which holds the stamp against
  the athanor's live generation. These are a start, a step's dispatch
  (`dispatch_step/3`), a step's result (`close_step/4`), a resume, a
  takeover, a set-down (`pause_recovered/3`) and a completion, each
  refused `{:error, :missing_grant}` without both inputs. A write that
  retires the turn passes on the stored stamp alone
  (`Sanctum.ExecutionStanding.stamp_only/1`): a failure, a cancel, an
  uncertain end (`finish/4`, `cancel_open!/4`), an uncertain stop
  (`pause_uncertain/3`) and a supersede (`supersede/3`), which need the
  inputs only for a turn that carries a stamp. So a turn admitted before
  an archive and a reopen carries no effect again, though its athanor
  reads active, and can still be retired. `standing?/4` answers the same
  question for the gate (`Sanctum.Dispatch`), which admits a turn's
  in-chain call on it.

  ## Legality

  A transition is decided by the rows, not by the caller's map: every
  write takes the turn row first (`Arca.Repo.locking_transaction/2`),
  reads what it moves after that, and checks the move against the
  vocabulary in `Prima.TurnState` and against those rows. A step is
  recorded proposed or
  dispatched on a running turn; a step is opened again only when it was
  dispatched and its stored recovery is replay-safe; and a write on a
  turn's rows is refused once the turn is over
  (`:not_open`). A move
  the rows do not allow is `{:error, :illegal_transition}` and writes
  nothing.

  A turn is held to the recovery limit it stores, written from the
  policy its caller passes (`:recovery_limit`) when the turn starts, and
  never widened afterwards: a takeover past it is
  `{:error, :recovery_exhausted}`.
  """

  import Ecto.Query
  # Every function takes the `Prima.Actor` first and matches it in the
  # head; an actor whose athanor is nil OR the empty string is
  # `{:error, :no_athanor}` before any query, and `bind_child!/4`, which
  # runs inside admission's transaction, raises instead., only: [from: 2]

  alias Arca.Schemas.{Thread, Message, Turn, TurnStep}

  # The turn vocabulary is `Prima.TurnState`'s; these are its sets, bound
  # at compile time so guards can test membership.
  @open Prima.TurnState.open_statuses()
  @room_kinds Thread.room_kinds()
  @terminal Prima.TurnState.terminal_statuses()
  # What Aqua reports of a workspace thread's work; `error` and `stopped`
  # are the server's (the moduledoc's "Workspace threads").
  @reported ~w(done)
  # How a program's question ends by its person's reply (`question_states/0`).
  @replied ~w(answered submitted declined)
  # How a turn ended its room's work (`Arca.Schemas.Turn.endings/0`).
  @endings Arca.Schemas.Turn.endings()
  # A workspace thread's state moved (`settle_work!/2`).
  @moved [:cyfr, :arca, :thread, :moved]
  # Who cancelled a turn, as its end names it (`finish/4`'s `:ended_by`).
  @ended_by [:person, :recovery]
  @step_kinds Prima.TurnState.step_kinds()
  @outcomes Prima.TurnState.outcomes()
  # The open turns a takeover moves: an `accepted` turn has not started,
  # so nothing of it is held to take over.
  @held @open -- ["accepted"]

  # The most ids one statement binds (`join_read/3`), under SQLite's bound.
  @ids_per_statement 5_000

  # ---------------------------------------------------------------------------
  # Acceptance
  # ---------------------------------------------------------------------------

  @doc """
  Accept a message, atomically with the work it opens. `attrs`:

  - `:message` — the row: `:author`, `:content`, `:payload`, optional
    `:id` (a caller-minted id, so attachments stored under it are found)
    and `:client_id` (the sender's retry identity).
  - `:turn` — `%{agent, requested_by, model, options, origin}` to open an
    `accepted` turn keyed by the message, `origin` the `Prima.Origin` it
    was admitted under, kept on the row so a turn recovered after a
    restart resumes under it; `nil` for room content. A turn naming no
    origin is refused `{:error, :no_origin}` with nothing written.
  - `:steer_turn_id` — attach the message to an open turn of the thread
    instead; a turn that has ended answers `{:error, :turn_over}`. The
    turn's row is locked before the message is written, so a steer and
    the turn's terminal write serialize: the steer lands on a turn that
    will answer it (`finish/4`), or is refused.
  - `:reply_address` — `%{asking_thread_id, request_id}` on a turn a
    delivered crew request opens, or steers when the turn has none yet (a
    turn a direct post opened): the turn then replies to it. A turn's
    `sent_by` is its send's: the message's own, and on an opening
    (`:opening_id`) the delivery's, the person who asked, whoever wrote
    the opening. A turn a program began by itself (a `woke` row) names its
    own, that of the turn it goes on from.
  - `:request` — the row is a request to a crew member: `%{member, task,
    options, person_id, origin}`, recorded as its `crew_request`
    outbox record in this transaction (`Prima.OutboxRecord.crew_request/1`);
    the row's payload keeps `person_id` and `origin`, which its reply is
    recorded under.
  - `:answers` — the request ids of this thread the row answers: each one
    still `pending` and addressed to the row's `sent_by` becomes
    `answered`, resolved by the row.
  - `:opening_id` — the turn `:turn` names opens on this opening row of
    the workspace thread, which the opening's transaction wrote
    (`open_workspace/2`), in place of a new row; one that has its turn
    already is `{:error, :turn_exists}`.
  - `:receipt` — `%{receipt, claim, slot}`: the delivering consumer's
    receipt, written under its job claim and the server's slot
    (`Arca.ConsumerReceipts.record!/4`), so a delivery is receipted
    exactly when its row lands; a claim lost answers `{:error, :taken}`
    or `{:error, :lapsed}` and a receipt already written
    `{:error, :receipted}`, with nothing written.
  - `:standing` — `true` for a schedule's fire into the room it names
    (`Aqua.ScheduleTurns`) and for what a program began by itself: the
    thread must not be archived (`{:error, :thread_archived}`, with nothing
    written), and neither takes it out of the archive as other new work
    does.
  - `:claim` — `%{claim, slot}`: the sending job's claim and this
    server's slot, judged last in the transaction as a receipt's are, so
    a claim or slot lost lands nothing (`{:error, :taken}`, `{:error,
    :lapsed}` or `{:error, :not_owner}`).
  - `:batch` — `%{rows, quiet, person_id, origin}`: the row tells a
    canvas's acts, the ids `rows`, of the thread's batch
    (`Arca.Cards.batch/2`). It lands only with `:receipt`, the
    delivery's `applied` receipt of the thread's pending `card_send`
    record with its claim and slot whole (`{:error, :receipt_required}`)
    under the delivery's claim on the athanor (`{:error, :not_owner}`); only while they are the batch's
    oldest, under the thread's lock (`{:error, :batch_moved}`); and once
    the batch's newest row is `quiet` seconds old by the database's clock
    (`{:error, {:not_quiet, milliseconds_left}}`). Landing names the row
    as `carried_by` on the rows it tells and records the rest of the
    batch, if any, for the person and origin it names
    (`Arca.Cards.carried!/4`).
  - `:nudge` — the row tells that a page sent (`Aqua.Crew`), once the
    scope's sends pause: `%{scope, quiet}` for a `canvas_send` record of
    an own thread or the shelf, which comes with its `:receipt`, or
    `%{thread, user_id, seq, revision, quiet}` for a shared thread's
    marked seat. For a seat, under the shared thread's lock, it takes the
    seat's marks (`Arca.SharedThreadMembers.take_marks!/2`): a seat that
    ended answers `{:error, :seat_gone}`, marks already clear
    `{:error, :unmarked}`, marks other than `seq` and `revision`
    `{:error, :marks_moved}`, each with nothing written. Then, for
    either, the scope's state head (`Arca.FrameState.read/4`'s `:head`,
    read as the seat or as the athanor) must have had no send stamped
    within `quiet` seconds by the database's clock
    (`{:error, {:not_quiet, milliseconds_left}}`).

  A retired crew thread admits nothing (`{:error, :thread_retired}`). A
  person's message in a workspace thread is new work there: how its work
  ended no longer ends it. A crew member's answer (`:answers`) to a
  request the person's stop ended (`expired`) opens no turn and steers
  none, whatever the thread reads now: it lands as a row of no turn, and
  the acceptance answers `turn: nil`. A request delivered into
  its member's thread (`:reply_address`) lands only while the request
  still waits for its answer (`{:error, :request_ended}`), and a
  workspace thread's opening only while it waits for its turn
  (`{:error, :opening_ended}`). A message naming a workspace thread
  (`:workspace_id`) is refused `{:error, :not_addressable}`, nothing
  written: nothing of a workspace thread is written on another thread,
  and the pointers, reports and reminder lines earlier releases wrote so
  stay as rows only.

  Answers `{:ok, %{message: row, turn: row | nil}}`. A `client_id` this
  thread already accepted answers `{:error, :duplicate_client_id}`,
  a message `id` already taken `{:error, :message_id_reused}`
  (the caller reads the existing acceptance with `accepted/3`); a
  message that already opened a turn answers `{:error, :turn_exists}`.
  """
  @spec accept_message(Prima.Actor.t(), String.t(), map()) ::
          {:ok,
           %{
             required(:message) => map(),
             required(:turn) => map() | nil
           }}
          | {:error, term()}
  def accept_message(%Prima.Actor{athanor_id: athanor_id}, _thread_id, %{
        message: %{workspace_id: workspace_id}
      })
      when is_binary(athanor_id) and athanor_id != "" and not is_nil(workspace_id),
      do: {:error, :not_addressable}

  def accept_message(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    with :ok <- Arca.ControlPlane.claimable(actor.instance) do
      Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.accept_message", fn ->
        message = Map.fetch!(attrs, :message)

        with_seq_retry(fn ->
          Arca.Repo.locking_transaction(fn ->
            steer_id = Map.get(attrs, :steer_turn_id)
            opens = Map.get(attrs, :turn)

            # The steered turn first and the thread after it, the order every
            # writer of both takes; the thread is read under its lock, so an
            # archive that committed first is seen.
            steered =
              if is_nil(opens) and steer_id,
                do: steered!(athanor_id, thread_id, steer_id, Map.get(attrs, :reply_address))

            # Work it may start in a crew member's thread takes its room out
            # of the archive, a second thread row (`work_rows!/2`).
            if opens || steered, do: work_rows!(actor, thread_id)
            thread = locked_thread!(athanor_id, thread_id)
            if thread.retired_at, do: Arca.Repo.rollback(:thread_retired)

            if Map.get(attrs, :standing) == true and thread.archived_at,
              do: Arca.Repo.rollback(:thread_archived)

            address = asked!(actor, message, Map.get(attrs, :reply_address))
            batch = Map.get(attrs, :batch)
            if batch, do: Arca.Cards.due!(actor, thread, batch, Map.get(attrs, :receipt))
            if nudge = Map.get(attrs, :nudge), do: nudged!(actor, nudge)

            # What a stopped answer would open or join the person stopped:
            # the steered turn's row, held above, keeps nothing of it.
            stopped = stopped_answer?(athanor_id, thread, attrs)

            {opens, steered, steer_id} =
              if stopped, do: {nil, nil, nil}, else: {opens, steered, steer_id}

            if (opens && Map.get(message, :kind) != "page_call") ||
                 (steered && not page_call?(athanor_id, steered)),
               do: new_work!(actor, thread)

            row =
              case Map.get(attrs, :opening_id) do
                nil ->
                  Arca.ThreadStorage.insert_message!(
                    actor,
                    thread,
                    message
                    |> with_identity(Map.get(attrs, :request))
                    |> Map.put(:turn_id, steer_id)
                  )

                opening_id ->
                  opening!(athanor_id, thread, opening_id)
              end

            turn =
              case opens do
                nil ->
                  steered

                %{} = t ->
                  open_turn!(
                    actor,
                    thread,
                    row,
                    Map.get(t, :sent_by) || Map.fetch!(message, :sent_by),
                    t,
                    address
                  )
              end

            if batch, do: Arca.Cards.carried!(actor, thread, row, batch)
            answered!(athanor_id, thread, row, Map.get(attrs, :answers, []))
            requested!(actor, thread, row, Map.get(attrs, :request))
            receipted!(actor, Map.get(attrs, :receipt))
            if claim = Map.get(attrs, :claim), do: claimed!(actor.instance, claim)

            # Its room's state asked again: the thread's own, or the room a
            # crew member's thread works under when the acceptance took that
            # room's row with its own (`work_rows!/2`).
            cond do
              thread.kind == "workspace" -> settle_work!(actor, thread)
              opens || steered -> settled!(actor, thread.id)
              true -> :ok
            end

            %{message: %{row | turn_id: turn && turn.id}, turn: turn}
          end)
        end)
        |> case do
          {:error, %Ecto.Changeset{errors: errors} = changeset} ->
            cond do
              unique?(errors, :thread_id, "client_id") -> {:error, :duplicate_client_id}
              unique?(errors, :id, "messages") -> {:error, :message_id_reused}
              unique?(errors, :thread_id, "message_id") -> {:error, :turn_exists}
              true -> {:error, changeset}
            end

          other ->
            other
        end
      end)
      |> Arca.Data.project()
    end
  end

  def accept_message(%Prima.Actor{}, _thread_id, _attrs), do: {:error, :no_athanor}

  # A page's nudge lands only while its scope's sends have paused, and a
  # seat's only with the marks it names, which it takes: a retry finds them
  # clear and lands nothing. The marks are taken under the shared thread's
  # lock, as a send sets them.
  # arca:db-raise-ok inside the caller's transaction
  defp nudged!(actor, %{
         thread: thread_id,
         user_id: user_id,
         seq: seq,
         revision: revision,
         quiet: quiet
       }) do
    if is_nil(Arca.SharedThreads.lock!(thread_id)), do: Arca.Repo.rollback(:seat_gone)

    case Arca.SharedThreadMembers.take_marks!(actor, thread_id) do
      %{told_seq: ^seq, told_revision: ^revision} -> :ok
      %{told_seq: nil} -> Arca.Repo.rollback(:unmarked)
      %{} -> Arca.Repo.rollback(:marks_moved)
      :none -> Arca.Repo.rollback(:seat_gone)
    end

    quiet!(actor, {:seat, user_id}, thread_id, quiet)
  end

  defp nudged!(actor, %{scope: scope, quiet: quiet}), do: quiet!(actor, :athanor, scope, quiet)

  # arca:db-raise-ok inside the caller's transaction
  defp quiet!(actor, reader, scope, quiet) when is_integer(quiet) and quiet >= 0 do
    case Arca.FrameState.read(actor, reader, scope, :head) do
      {:ok, %{sent_at: %DateTime{} = sent_at}} ->
        left =
          DateTime.diff(
            DateTime.add(sent_at, quiet, :second),
            Arca.ServerMetaStorage.now!(),
            :millisecond
          )

        if left > 0, do: Arca.Repo.rollback({:not_quiet, left}), else: :ok

      {:ok, %{}} ->
        :ok

      {:error, reason} ->
        Arca.Repo.rollback(reason)
    end
  end

  # The opening a `workspace_open` delivery starts the turn of: a row of
  # this workspace thread, still with no turn. One that has its turn
  # already answers as a message that opened one does.
  # arca:db-raise-ok inside the caller's transaction
  defp opening!(athanor_id, %Thread{kind: "workspace", id: thread_id}, opening_id) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^thread_id,
      where: m.id == ^opening_id and m.kind == "opening"
    )
    |> Arca.Repo.one()
    |> case do
      %Message{turn_id: nil, status: nil} = row -> row
      %Message{turn_id: nil} -> Arca.Repo.rollback(:opening_ended)
      %Message{} -> Arca.Repo.rollback(:turn_exists)
      nil -> Arca.Repo.rollback(:not_found)
    end
  end

  defp opening!(_athanor_id, %Thread{}, _opening_id), do: Arca.Repo.rollback(:not_a_workspace)

  # A request delivered into its member's thread lands only while it
  # still waits for its answer: one the person's stop ended is not
  # delivered. Read under a lock the stop's write waits on. A delivery
  # sets its room's member to work, noted for the room's stream.
  # A turn a program began by itself answers the request of the turn it goes
  # on from beside that one's answer, and nobody where the request ended or
  # is gone. Answers the reply address the turn is opened with.
  # arca:db-raise-ok inside the caller's transaction
  defp asked!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         message,
         %{asking_thread_id: room, request_id: id} = address
       )
       when is_binary(room) and is_binary(id) do
    own? = Map.get(message, :kind) == "woke"

    from(m in Message,
      join: t in Thread,
      on: t.id == m.thread_id and t.athanor_id == m.athanor_id,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^room and m.id == ^id,
      select: {m.status, t.kind}
    )
    |> Arca.Repo.one()
    |> case do
      {status, kind} when status == "pending" or (own? and status == "answered") ->
        if kind in Thread.room_kinds(), do: Arca.Cards.note(actor, room)
        address

      _ended_or_gone when own? ->
        nil

      _answered_ended_or_gone ->
        Arca.Repo.rollback(:request_ended)
    end
  end

  defp asked!(_actor, _message, _reply_address), do: nil

  # A crew member's answer to a request the person's stop ended: what it
  # would start or join the person stopped, so it opens and steers
  # nothing, whatever the thread reads now. The request says so, which new work there since
  # does not change. So is the end of a later turn that was stopped, whose
  # request an earlier one answered.
  # arca:db-raise-ok inside the caller's transaction
  defp stopped_answer?(athanor_id, %Thread{id: thread_id}, attrs) do
    case Map.get(attrs, :answers, []) do
      [_ | _] = ids ->
        over = if attrs.message[:outcome] == "cancelled", do: ["answered"], else: []

        Arca.Repo.exists?(
          from(m in Message,
            where: m.athanor_id == ^athanor_id and m.thread_id == ^thread_id,
            where: m.id in ^ids and m.status in ^["expired" | over]
          )
        )

      _none ->
        false
    end
  end

  @doc "The acceptance a sender's `client_id` already produced: its message and turn."
  @spec accepted(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, %{message: map(), turn: map() | nil}} | {:error, term()}
  def accepted(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, client_id)
      when is_binary(athanor_id) and athanor_id != "" do
    with {:ok, message} <-
           Arca.ThreadStorage.get_by_client_id(actor, thread_id, client_id) do
      Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.accepted", fn ->
        turn =
          Arca.Repo.one(
            from(t in Turn,
              where: t.athanor_id == ^athanor_id and t.message_id == ^message.id
            )
          ) ||
            (message.turn_id &&
               Arca.Repo.one(
                 from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^message.turn_id)
               ))

        {:ok, %{message: message, turn: turn}}
      end)
    end
    |> Arca.Data.project()
  end

  def accepted(%Prima.Actor{}, _thread_id, _client_id), do: {:error, :no_athanor}

  # arca:db-raise-ok inside the caller's transaction
  defp open_turn!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Thread{} = thread,
         %Message{} = row,
         sent_by,
         attrs,
         reply_address
       ) do
    now = DateTime.utc_now()
    address = reply_address || %{}

    turn =
      Arca.Repo.insert!(
        %Turn{}
        |> Ecto.Changeset.change(%{
          id: Prima.UUID7.generate_id("trn"),
          athanor_id: athanor_id,
          thread_id: thread.id,
          message_id: row.id,
          agent: Map.get(attrs, :agent),
          requested_by: Map.get(attrs, :requested_by),
          sent_by: sent_by,
          asking_thread_id: Map.get(address, :asking_thread_id),
          request_id: Map.get(address, :request_id),
          model: Map.get(attrs, :model),
          program: Map.get(attrs, :program),
          options: encode(Map.get(attrs, :options)),
          origin: origin!(Map.get(attrs, :origin)),
          fence: 1,
          runner_id: Arca.ControlPlane.claimant!(actor.instance, nil),
          status: "accepted",
          accepted_at: now
        })
        |> Ecto.Changeset.unique_constraint([:thread_id, :message_id])
      )

    # The initiating message belongs to its turn: attached, it is read by
    # this turn alone and by no other turn's projection.
    {1, _} =
      from(m in Message, where: m.athanor_id == ^athanor_id and m.id == ^row.id)
      |> Arca.Repo.update_all(set: [turn_id: turn.id])

    thread
    |> Thread.changeset(%{
      turn_seq: (thread.turn_seq || 0) + 1,
      agent: Map.get(attrs, :agent)
    })
    |> Arca.Repo.update!()

    turn
  end

  # The requests a reply answers: each still pending in this thread and
  # addressed to the reply's sender. A request already answered stays as
  # its first reply left it.
  # arca:db-raise-ok inside the caller's transaction
  defp answered!(_athanor_id, _thread, _row, []), do: :ok

  defp answered!(athanor_id, %Thread{id: thread_id}, %Message{} = row, ids) when is_list(ids) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^thread_id and m.id in ^ids,
      where: m.addressee == ^row.sent_by and m.status == "pending"
    )
    |> Arca.Repo.update_all(
      set: [status: "answered", resolved_by: row.id, resolved_at: row.inserted_at]
    )

    :ok
  end

  # A request row names whose request it is and how it started, in its
  # payload: the identity its reply is recorded under, whatever the turn
  # that answers it holds.
  # arca:db-raise-ok inside the caller's transaction
  defp with_identity(message, nil), do: message

  defp with_identity(message, %{} = request) do
    unless Prima.Origin.origin?(Map.get(request, :origin)), do: Arca.Repo.rollback(:no_origin)

    identity = %{
      "person_id" => Map.fetch!(request, :person_id),
      "origin" => Prima.Origin.to_wire(request.origin)
    }

    Map.update(message, :payload, identity, &Map.merge(&1 || %{}, identity))
  end

  # A request row's delivery, recorded with it.
  # arca:db-raise-ok inside the caller's transaction
  defp requested!(_actor, _thread, _row, nil), do: :ok

  defp requested!(actor, %Thread{} = thread, %Message{} = row, %{} = request) do
    record =
      Prima.OutboxRecord.crew_request(%{
        athanor_id: actor.athanor_id,
        request_id: row.id,
        inserted_at: row.inserted_at,
        room_thread_id: thread.id,
        member: Map.fetch!(request, :member),
        task: Map.fetch!(request, :task),
        options: Map.get(request, :options) || %{},
        person_id: Map.fetch!(request, :person_id),
        origin: Map.fetch!(request, :origin)
      })

    :ok = Arca.Outbox.put!(actor, record)
  end

  # arca:db-raise-ok inside the caller's transaction
  defp receipted!(_actor, nil), do: :ok

  defp receipted!(actor, %{receipt: receipt, claim: claim, slot: slot}),
    do: Arca.ConsumerReceipts.record!(actor, claim, slot, receipt)

  # The origin a turn is accepted under (`Prima.Origin`, an atom or its
  # wire spelling), stored as the spelling. A turn with none, or with
  # anything outside the enum, rolls the acceptance back: no default
  # stands in for the admission path that accepted it.
  # arca:db-raise-ok inside the caller's transaction
  defp origin!(nil), do: Arca.Repo.rollback(:no_origin)

  defp origin!(origin) when is_atom(origin) do
    if Prima.Origin.origin?(origin),
      do: Prima.Origin.to_wire(origin),
      else: Arca.Repo.rollback({:invalid, %{origin: ["is not an origin"]}})
  end

  defp origin!(origin) do
    if origin in Prima.Origin.spellings(),
      do: origin,
      else: Arca.Repo.rollback({:invalid, %{origin: ["is not an origin"]}})
  end

  # ---------------------------------------------------------------------------
  # Workspace threads
  # ---------------------------------------------------------------------------

  @doc """
  Open a workspace thread, or open one again, in one transaction (the
  moduledoc's "Workspace threads"). `attrs`:

  - `:daily_id` — the daily thread the ask came from: the asking turn's,
    or the one whose posts or files the person's own opening names;
    absent when the person opens one naming none. Nothing is written
    there.
  - `:workspace_id` — an existing workspace thread to send the ask to,
    which is new work there whatever its state; absent for a new
    one, made with `:id` (minted by the caller, which may have files to
    store under it), `:title`, `:tags` (none when absent) and
    `:opened_from` (the asking post).
  - `:turn` — `%{id, fence}` of the daily thread's turn that opens it, a
    turn of `:daily_id` that must still be open and hold that fence
    (`{:error, :superseded}`, `{:error, :not_open}`); absent when the
    person opens it.
  - `:opening` — the opening row: `:id`, `:author` and `:sent_by` (who
    wrote it: the person in their own session, or the soul from its
    daily turn), `:content` (the ask) and `:payload` (its envelope,
    whose `"asked_by"` names the person who asked). A further opening
    the person wrote is new work of theirs, as their post is: the
    thread's state reads past every ending before it (`room!/4`); one
    the soul wrote is not.
  - `:files` — called with the workspace thread's and the opening's ids
    once the locks are held and before the thread or the opening is
    written: it stores the opening's files and answers `{:ok, refs}`,
    written as the opening's `"attachments"`, or `{:error, reason}`,
    which rolls the transaction back. It may be called again when the
    transaction is retried, and what it stored is the caller's to
    discard when the transaction does not commit. The transaction holds
    the database's write lock from its start, so the blob sweep, a
    locking transaction of its own, cannot reclaim the files of a new
    thread before its row commits
    (`Arca.ThreadStorage.sweep_orphaned_blobs/1`).
  - `:person_id`, `:origin` — whose ask it is and how it started, which
    the `workspace_open` record carries.

  The asking turn is taken first, then the athanor's row, as every
  create of a thread takes it, and the daily thread, when one is named,
  and the workspace thread together (`Arca.ThreadStorage.lock_threads!/2`).
  Answers `%{workspace, opening}`;
  `{:error, :not_found}` for a thread that is not the athanor's,
  `{:error, :not_a_daily_thread}`, `{:error, :not_a_workspace}`, or the
  files' own refusal.
  """
  @spec open_workspace(Prima.Actor.t(), map()) ::
          {:ok, %{workspace: map(), opening: map()}} | {:error, term()}
  def open_workspace(%Prima.Actor{athanor_id: athanor_id} = actor, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.open_workspace", fn ->
      with_seq_retry(fn ->
        Arca.Repo.locking_transaction(fn -> opened!(actor, attrs) end)
      end)
      |> case do
        {:error, :thread_not_found} -> {:error, :not_found}
        other -> other
      end
    end)
    |> Arca.Data.project()
  end

  def open_workspace(%Prima.Actor{}, _attrs), do: {:error, :no_athanor}

  # arca:db-raise-ok inside the caller's transaction
  defp opened!(%Prima.Actor{athanor_id: athanor_id} = actor, attrs) do
    asking =
      case Map.get(attrs, :turn) do
        nil -> nil
        %{id: turn_id} = held -> open!(own!(athanor_id, turn_id, held))
      end

    daily_id = Map.get(attrs, :daily_id)

    _held =
      Arca.ThreadStorage.lock_threads!(
        actor,
        Enum.reject([daily_id, Map.get(attrs, :workspace_id)], &is_nil/1)
      )

    # A turn opens from its own daily thread, which it always names.
    case daily_id && locked_thread!(athanor_id, daily_id) do
      nil ->
        if asking, do: Arca.Repo.rollback(:not_addressable)

      %Thread{kind: "daily", id: id} ->
        if asking && asking.thread_id != id, do: Arca.Repo.rollback(:not_addressable)

      %Thread{} ->
        Arca.Repo.rollback(:not_a_daily_thread)
    end

    opening = Map.fetch!(attrs, :opening)

    # An existing thread is held before its opening's files are stored; a
    # new one is made after, so a refusal of its row finds the files
    # stored for the caller to discard.
    {workspace, refs} =
      case Map.get(attrs, :workspace_id) do
        nil ->
          refs = files!(attrs, Map.fetch!(attrs, :id), opening.id)

          {Arca.ThreadStorage.insert_thread!(actor, %{
             id: Map.fetch!(attrs, :id),
             kind: "workspace",
             title: Map.fetch!(attrs, :title),
             tags: Map.get(attrs, :tags),
             workspace_state: "open",
             opened_from: Map.get(attrs, :opened_from)
           }), refs}

        workspace_id ->
          case locked_thread!(athanor_id, workspace_id) do
            %Thread{kind: "workspace"} = workspace ->
              new_work!(actor, workspace)
              {workspace, files!(attrs, workspace.id, opening.id)}

            %Thread{} ->
              Arca.Repo.rollback(:not_a_workspace)
          end
      end

    payload =
      if refs == [],
        do: opening.payload,
        else: Map.put(opening.payload, "attachments", refs)

    opening_row =
      Arca.ThreadStorage.insert_message!(actor, workspace, %{
        id: opening.id,
        kind: "opening",
        author: opening.author,
        sent_by: Map.fetch!(opening, :sent_by),
        content: opening.content,
        payload: payload
      })

    record =
      Prima.OutboxRecord.workspace_open(%{
        athanor_id: athanor_id,
        workspace_id: workspace.id,
        opening_id: opening_row.id,
        inserted_at: opening_row.inserted_at,
        person_id: Map.fetch!(attrs, :person_id),
        origin: Map.fetch!(attrs, :origin)
      })

    :ok = Arca.Outbox.put!(actor, record)
    _settled = settle_work!(actor, workspace)

    [workspace] = read_now(actor, [thread!(athanor_id, workspace.id)])
    %{workspace: workspace, opening: opening_row}
  end

  # The opening's files, stored by the caller's function under the
  # thread's and the opening's ids once the locks are held.
  # arca:db-raise-ok inside the caller's transaction
  defp files!(attrs, thread_id, opening_id) do
    case Map.fetch!(attrs, :files).(thread_id, opening_id) do
      {:ok, refs} when is_list(refs) -> refs
      {:error, reason} -> Arca.Repo.rollback(reason)
    end
  end

  @doc """
  Report the work of a running turn of a workspace thread as `outcome`
  (`done`) under the turn's fence, with its report row in the thread
  itself (`reported!/5`) in the same transaction, under the thread's row:
  the turn's own row records the ending (`ended_as`, at the room's
  position), which the person reads once nothing else of the room can
  run and no card of it waits (the moduledoc's "Workspace threads").
  Admission reads the reporting turn's own row alone, whatever else the
  room holds. `attrs`: `:fence`, `:summary`, `:attachments` (`[%{"message_id",
  "stored_name"}]`, files of the thread's own posts). Answers
  `%{workspace, report}`, the thread as it stands and the report's row,
  for the caller to tell the thread's viewers after the commit. A turn whose fence
  moved is `{:error, :superseded}`, one that is over `{:error,
  :not_open}`, one queued or paused `{:error, :not_running}`, a turn of
  any other kind of thread `{:error, :not_a_workspace}`, a turn that
  reported since the person's newest word there `{:error, :reported}`,
  and any other outcome `{:error, :illegal_transition}`, each with
  nothing written.
  """
  @spec report_workspace(Prima.Actor.t(), String.t(), String.t(), map()) ::
          {:ok, %{workspace: map(), report: map()}} | {:error, term()}
  def report_workspace(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, outcome, attrs)
      when is_binary(athanor_id) and athanor_id != "" and outcome in @reported and
             is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.report_workspace", fn ->
      with_seq_retry(fn ->
        Arca.Repo.locking_transaction(fn ->
          turn = open!(own!(athanor_id, turn_id, attrs))

          case locked_thread!(athanor_id, turn.thread_id) do
            %Thread{kind: "workspace"} = thread ->
              if turn.status != "running", do: Arca.Repo.rollback(:not_running)
              if reported?(athanor_id, thread, turn), do: Arca.Repo.rollback(:reported)

              reported =
                report!(actor, thread, turn, outcome, %{
                  summary: Map.get(attrs, :summary) || "",
                  attachments: Map.get(attrs, :attachments, [])
                })

              [workspace] = read_now(actor, [reported.workspace])
              %{reported | workspace: workspace}

            %Thread{} ->
              Arca.Repo.rollback(:not_a_workspace)
          end
        end)
      end)
    end)
    |> Arca.Data.project()
  end

  def report_workspace(%Prima.Actor{athanor_id: athanor_id}, _turn_id, _outcome, _attrs)
      when is_binary(athanor_id) and athanor_id != "",
      do: {:error, :illegal_transition}

  def report_workspace(%Prima.Actor{}, _turn_id, _outcome, _attrs), do: {:error, :no_athanor}

  @doc """
  The person's stop of a workspace thread or of a crew member's thread,
  in one transaction.

  A workspace thread's: everything of its work ends, in it and in the
  crew threads under it. Every open turn there is cancelled
  (`cancel_open!/4`, ended by the person), the workspace thread's own
  with their replies and the crew threads' silently, as a deletion
  cancels a room's; each request there still waiting for a crew member's
  answer, and each opening still waiting for its turn, is `expired`, so
  its delivery lands nothing (`accept_message/3`); each turn it ended
  and each row it expired reads `stopped`, with no report (the
  moduledoc's "Workspace threads").

  A crew member's thread's: every open turn there, the running one and
  those queued behind it, is cancelled with its reply, ended by the
  person, and each request those turns answer that still waits is
  `expired` first, so the reply lands on the room as a row and opens no
  turn there (`accept_message/3`). A request not yet delivered into the
  thread is no turn of it and is left to run.

  A stop that finds nothing to end changes nothing.

  The turns are chosen before the locks and asked again under them, in
  the one order (`Arca.ThreadStorage.lock_threads!/2`): the turns, then
  the athanor's row, then the workspace thread's and its crew threads'
  rows together; a turn that opened in between sends the stop round
  again, at most three times, and then it is `{:error, :thread_in_use}`.
  `attrs` carry the turn's standing as `finish/4` takes it for a cancel
  and `:error`,
  the cancelled turns' error. The server's slot is judged last, so a
  server that lost it while the stop ran writes none of it (`{:error,
  :not_owner}`). Each turn the stop ended that had started leaves the
  row that says it was interrupted (`turn_aborted`), naming the person
  who stopped it (`"stopped_by"`, the actor's user); a queued one ran
  nothing and leaves none. Answers the cancelled turns with the steps
  their holders' runtime stops after the commit (`cancel_open!/4`), and
  those rows, which the caller announces after it (`aborted`); a thread
  that is neither, a daily thread, is `{:error, :not_a_workspace}`.
  """
  @spec stop_work(Prima.Actor.t(), String.t(), map()) ::
          {:ok, %{cancelled: [map()], aborted: [map()]}} | {:error, term()}
  def stop_work(%Prima.Actor{athanor_id: athanor_id} = actor, workspace_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(workspace_id) and
             is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.stop_work", fn ->
      stop_round(actor, workspace_id, Map.put(attrs, :ended_by, :person), 3)
    end)
    |> Arca.Data.project()
  end

  def stop_work(%Prima.Actor{}, _workspace_id, _attrs), do: {:error, :no_athanor}

  defp stop_round(%Prima.Actor{athanor_id: athanor_id} = actor, workspace_id, attrs, tries) do
    chosen = Arca.Repo.all(work_turns(athanor_id, workspace_id))

    # This server's slot is judged last, as an admission judges it: a
    # server that lost it while the stop ran writes none of the stop.
    stop = fn ->
      stopped = stopped!(actor, workspace_id, attrs, chosen)
      Arca.ControlPlane.verify_member!(actor.instance)
      stopped
    end

    case Arca.Repo.locking_transaction(stop) do
      {:ok, {cancelled, aborted}} -> {:ok, %{cancelled: cancelled, aborted: aborted}}
      {:error, :turns_moved} when tries > 1 -> stop_round(actor, workspace_id, attrs, tries - 1)
      {:error, :turns_moved} -> {:error, :thread_in_use}
      {:error, _} = refused -> refused
    end
  end

  # A thread's kind and room never change, so they are read unlocked.
  # arca:db-raise-ok inside the caller's transaction
  defp stopped!(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, attrs, chosen) do
    _held = hold_turns!(actor, chosen)

    case Arca.Repo.get_by(Thread, id: thread_id, athanor_id: athanor_id) do
      %Thread{kind: "crew"} = member -> member_stopped!(actor, member, attrs, chosen)
      _workspace_or_other -> work_stopped!(actor, thread_id, attrs, chosen)
    end
  end

  # A crew member's thread, with its room's row, the one order
  # (`Arca.ThreadStorage.lock_threads!/2`): its open turns' waiting
  # requests expired before the turns end, so the end that settles a
  # workspace room finds them answered for. Each job that had started
  # leaves its stopped row (`stopped_rows!/4`). Each turn it ended
  # records `stopped` on its own row (`ended_work!/6`), as each request it
  # expired reads, and its workspace room's state is asked again
  # (`work_state!/2`).
  # arca:db-raise-ok inside the caller's transaction
  defp member_stopped!(%Prima.Actor{athanor_id: athanor_id} = actor, member, attrs, chosen) do
    _locked =
      Arca.ThreadStorage.lock_threads!(
        actor,
        Enum.reject([member.parent_id, member.id], &is_nil/1)
      )

    if Arca.Repo.all(work_turns(athanor_id, member.id)) -- chosen != [],
      do: Arca.Repo.rollback(:turns_moved)

    open =
      for id <- chosen,
          %Turn{status: status} = turn <- [turn!(athanor_id, id)],
          status in @open,
          do: turn

    expired =
      for %Turn{asking_thread_id: room} = turn <- open, is_binary(room), reduce: 0 do
        count ->
          count +
            expire!(
              actor,
              from(m in Message,
                where: m.athanor_id == ^athanor_id and m.thread_id == ^room,
                where: m.id in ^requests_of(athanor_id, turn) and m.status == "pending"
              )
            )
      end

    cancelled = settle_reservations!(actor, cancel_open!(actor, member.id, attrs, :reply))
    ended = MapSet.new(cancelled, & &1.turn_id)

    aborted = stopped_rows!(actor, open, ended, attrs)

    with true <- cancelled != [] or expired > 0,
         %Thread{} = workspace <- work_of(athanor_id, member),
         do: settle_work!(actor, workspace)

    {cancelled, aborted}
  end

  # arca:db-raise-ok inside the caller's transaction
  defp work_stopped!(%Prima.Actor{athanor_id: athanor_id} = actor, workspace_id, attrs, chosen) do
    crew =
      from(c in Thread,
        where: c.athanor_id == ^athanor_id and c.kind == "crew",
        where: c.parent_id == ^workspace_id,
        select: c.id
      )
      |> Arca.Repo.all()

    case actor
         |> Arca.ThreadStorage.lock_threads!([workspace_id | crew])
         |> by_id(workspace_id) do
      %Thread{kind: "workspace"} ->
        if Arca.Repo.all(work_turns(athanor_id, workspace_id)) -- chosen != [],
          do: Arca.Repo.rollback(:turns_moved)

        open = for id <- chosen, do: turn!(athanor_id, id)

        cancelled =
          settle_reservations!(
            actor,
            cancel_open!(actor, workspace_id, attrs, :reply) ++
              Enum.flat_map(crew, &cancel_open!(actor, &1, attrs, :silent))
          )

        expired = expire_waiting!(actor, workspace_id)
        aborted = stopped_rows!(actor, open, MapSet.new(cancelled, & &1.turn_id), attrs)

        if cancelled != [] or expired > 0,
          do: settle_work!(actor, thread!(athanor_id, workspace_id))

        {cancelled, aborted}

      %Thread{} ->
        Arca.Repo.rollback(:not_a_workspace)

      nil ->
        Arca.Repo.rollback(:thread_not_found)
    end
  end

  defp by_id(threads, id), do: Enum.find(threads, &(&1.id == id))

  # The row each turn of `open` that had started and the stop `ended`
  # leaves, after its steps are settled, covering what it had dispatched
  # and naming the person who stopped it (`"stopped_by"`); a queued turn
  # ran nothing and leaves none. `open` is read under the stop's locks,
  # before the cancel.
  # arca:db-raise-ok inside the caller's transaction
  defp stopped_rows!(%Prima.Actor{athanor_id: athanor_id} = actor, open, ended, attrs) do
    for %Turn{status: status, id: id} <- open,
        status in @held,
        MapSet.member?(ended, id),
        do:
          aborted_row!(
            actor,
            athanor_id,
            turn!(athanor_id, id),
            Map.get(attrs, :error, "cancelled"),
            %{"stopped_by" => actor.user_id}
          )
  end

  # The open turns of a workspace thread and of the crew threads under it:
  # what the person's stop there cancels, and what `stop_ends?/2` reads.
  defp work_turns(athanor_id, workspace_id) do
    from(t in Turn,
      join: c in Thread,
      on: c.id == t.thread_id and c.athanor_id == t.athanor_id,
      where: t.athanor_id == ^athanor_id and t.status in ^@open,
      where: c.id == ^workspace_id or (c.kind == "crew" and c.parent_id == ^workspace_id),
      select: t.id
    )
  end

  # The requests of a workspace thread still waiting for a crew member's
  # answer (`Arca.ThreadStorage.pending_requests/2`'s; a reply answers
  # one and is none), and its openings still
  # waiting for their turn (`waiting/2`, which `stop_ends?/2` reads too),
  # ended by the person's stop. Answers how many.
  # arca:db-raise-ok inside the caller's transaction
  defp expire_waiting!(%Prima.Actor{athanor_id: athanor_id} = actor, workspace_id),
    do: expire!(actor, waiting(athanor_id, workspace_id))

  defp waiting(athanor_id, workspace_id) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^workspace_id,
      where:
        (m.kind == "opening" and is_nil(m.turn_id) and is_nil(m.status)) or
          (not is_nil(m.addressee) and m.status == "pending" and is_nil(m.reply_to))
    )
  end

  # The rows `rows` selects, ended `expired` by a stop; the rooms whose
  # requests are among them, read under the write lock before they move,
  # noted for their cards streams. Answers how many rows ended.
  # arca:db-raise-ok inside the caller's transaction
  defp expire!(%Prima.Actor{athanor_id: athanor_id} = actor, rows) do
    from(m in rows,
      join: t in Thread,
      on: t.id == m.thread_id and t.athanor_id == m.athanor_id,
      where: t.athanor_id == ^athanor_id and t.kind in ^Thread.room_kinds(),
      where: not is_nil(m.addressee) and is_nil(m.reply_to),
      distinct: true,
      select: m.thread_id
    )
    |> Arca.Repo.all()
    |> Enum.each(&Arca.Cards.note(actor, &1))

    {expired, _} =
      Arca.Repo.update_all(rows, set: [status: "expired", resolved_at: DateTime.utc_now()])

    expired
  end

  @doc """
  An opening of a workspace thread whose delivery is refused for good
  (`Aqua.Crew`), with the delivering consumer's `:receipt` (`%{receipt,
  claim, slot}`) in the same transaction: the opening is `error`, so it
  waits for no turn, and the server's `error` report, a row of no turn
  in the workspace thread itself (`reported!/5`), says why the work
  could not start (`:summary`); the thread is `error` once nothing else
  of it remains to run. An opening that is no longer the thread's newest word, by the
  thread's own order in the writing transaction and by no clock (a
  person's post or a further opening after it in the thread's sequence,
  or how its work ended recorded on a turn's row since it was written:
  Aqua's report, a stop, an error), ends on its own row alone: the newer
  word stands, and nothing is posted. Either way the refused opening
  reads as an `error` at its own position, before any turn's ending
  recorded there (`room!/4`). Answers `%{workspace, report}`, the report's
  row nil where nothing was posted. An
  opening that has its turn or ended already is `{:error,
  :opening_ended}`, a thread gone `{:error, :thread_not_found}`, each
  with nothing written.
  """
  @spec refuse_opening(Prima.Actor.t(), String.t(), String.t(), map()) ::
          {:ok, %{workspace: map(), report: map() | nil}} | {:error, term()}
  def refuse_opening(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        workspace_id,
        opening_id,
        attrs
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(workspace_id) and
             is_binary(opening_id) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.refuse_opening", fn ->
      with_seq_retry(fn ->
        Arca.Repo.locking_transaction(fn ->
          case locked_thread!(athanor_id, workspace_id) do
            %Thread{kind: "workspace"} = workspace ->
              opening =
                from(m in Message,
                  where: m.athanor_id == ^athanor_id and m.thread_id == ^workspace_id,
                  where: m.id == ^opening_id and m.kind == "opening",
                  where: is_nil(m.turn_id) and is_nil(m.status)
                )
                |> Arca.Repo.one() || Arca.Repo.rollback(:opening_ended)

              {1, _} =
                from(m in Message, where: m.athanor_id == ^athanor_id and m.id == ^opening.id)
                |> Arca.Repo.update_all(set: [status: "error", resolved_at: DateTime.utc_now()])

              receipted!(actor, Map.get(attrs, :receipt))

              if moved_past?(athanor_id, workspace, opening) do
                %{workspace: settle_work!(actor, workspace), report: nil}
              else
                report!(actor, workspace, nil, "error", %{summary: Map.get(attrs, :summary) || ""})
              end

            %Thread{} ->
              Arca.Repo.rollback(:not_a_workspace)
          end
        end)
      end)
    end)
    |> Arca.Data.project()
  end

  def refuse_opening(%Prima.Actor{}, _workspace_id, _opening_id, _attrs),
    do: {:error, :no_athanor}

  # Whether `opening` is no longer the workspace thread's newest word,
  # read in the caller's locking transaction, in the thread's own
  # serialized order and by no clock: new work (`new_work/2`) or a further
  # opening stands after it in the thread's sequence, or a turn of its
  # room recorded how it ended the work at or after its position
  # (`ended_seq`). A page's call is neither, whoever wrote it.
  # arca:db-raise-ok inside the caller's transaction
  defp moved_past?(athanor_id, %Thread{id: workspace_id}, %Message{} = opening) do
    Arca.Repo.exists?(from(m in new_work(athanor_id, workspace_id), where: m.seq > ^opening.seq)) or
      Arca.Repo.exists?(
        from(m in Message,
          where: m.athanor_id == ^athanor_id and m.thread_id == ^workspace_id,
          where: m.seq > ^opening.seq and m.kind == "opening"
        )
      ) or
      Arca.Repo.exists?(
        from(t in room_turns(athanor_id, room_threads(athanor_id, workspace_id)),
          where: t.ended_seq >= ^opening.seq
        )
      )
  end

  # The report's row in the workspace thread itself, where the person
  # reads how its work ended: Aqua's summary of its `done`, written as the
  # soul's, or the server's `error` in its own voice, saying why. A row of
  # no turn: the reporting turn, whose window it stands past, never reads
  # it, and a later turn of the thread reads it as any row before its
  # boundary, joining the threads the reporting turn read (`"from_turn"`,
  # `"read_threads"`, as `Aqua.Tape`'s join reads a report). The files it
  # names stay under the posts that hold them (`"files"`, each ref with
  # its `"message_id"`); nothing is copied. Nothing of it leaves the
  # workspace thread. Answers the row.
  # arca:db-raise-ok inside the caller's transaction
  defp reported!(actor, %Thread{} = workspace, turn, outcome, report) do
    {author, sent_by} =
      case {outcome, turn} do
        {"done", %Turn{agent: agent}} -> {Prima.Author.agent(), agent}
        {_error, _turn} -> {Prima.Author.system(), Prima.Author.system()}
      end

    read =
      case turn do
        %Turn{id: id, read_threads: stored} ->
          %{"from_turn" => id, "read_threads" => Arca.ThreadStorage.threads_of(stored)}

        nil ->
          %{}
      end

    payload =
      case Map.get(report, :attachments, []) do
        [] -> Map.put(read, "outcome", outcome)
        files -> Map.merge(read, %{"outcome" => outcome, "files" => files})
      end

    Arca.ThreadStorage.insert_message!(actor, workspace, %{
      kind: "report",
      author: author,
      sent_by: sent_by,
      content: Map.get(report, :summary) || "",
      payload: payload
    })
  end

  # The one rule of a workspace thread's state, which every write that may
  # move it asks under the room's locks: it waits on its person while a
  # card of it is visible and waiting (`waiting_card?/2`), whatever work
  # runs, and a turn's wait on their answer is its readers' to add
  # (`read_now/2`); otherwise it is the table over the room's one read (`room!/4`,
  # `room_state/1`), where a `done` stands only while no task card of the
  # thread is open (`reported/3`).
  # arca:db-raise-ok inside the caller's transaction
  defp work_state!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Thread{kind: "workspace"} = workspace
       ) do
    if waiting_card?(athanor_id, workspace.id),
      do: "needs_you",
      else: reported(room_state(room!(athanor_id, workspace)), actor, workspace)
  end

  # A thread reported done with a task card still open, as its canvas
  # counts them (`Arca.Cards.open_task?/2`), reads open: its work is not
  # finished. The card write that closes the last one asks the rule again
  # (`settle_state!/2`), and the thread reads done with no second report.
  # arca:db-raise-ok inside the caller's transaction
  defp reported("done", actor, workspace),
    do: if(Arca.Cards.open_task?(actor, workspace), do: "open", else: "done")

  defp reported(state, _actor, _workspace), do: state

  # The table, in its order: work that can run reads `open`; a paused
  # turn, whatever waits behind it, `stopped`, its pause line saying why;
  # then the newest ending since the person's newest word; and `open`
  # when nothing ended it.
  defp room_state(%{live?: true}), do: "open"
  defp room_state(%{paused?: true}), do: "stopped"
  defp room_state(%{ending: ending}) when is_binary(ending), do: ending
  defp room_state(%{}), do: "open"

  # The one read of a room, a daily or a workspace thread, and the crew
  # threads under it, from their turns and rows under the caller's locks;
  # a page's call is none of it (`room_turns/2`). The window opens at the
  # room's newest row of new work, the person's post or opening
  # (`window/2`). What it answers:
  #
  #   * `live?`: work that can run there: a running turn, unless it
  #     reported inside the window; a queued turn whose thread holds no
  #     paused turn; a request still waiting for its crew member's answer
  #     whose member's thread holds none; an opening still waiting for its
  #     turn in a room that holds none;
  #   * `paused?`: a paused turn there, waiting on its person;
  #   * `ending`: the newest ending inside the window, by the room's
  #     position: each turn's own record (`ended_as`, `ended_seq`), an
  #     opening refused for good (`error`) and a request or opening the
  #     person's stop ended (`stopped`), each at its own position. At one
  #     position the room's own endings decide, its turns' and its
  #     openings', the one recorded last: its turns' by the order the room
  #     recorded them in (`ended_order`, which no two of a room share);
  #     an opening the stop expired after them all, since the stop ends
  #     every turn of the room with it and a later turn's ending needs a
  #     later row; a refused opening before them all, since a turn's
  #     ending recorded at or after its position first moves it past and
  #     it ends on its own row alone (`refuse_opening/4`). A crew member's
  #     ending, or a request the stop ended, decides only where the room
  #     has none there, tied `error`, then `stopped`, then `done`.
  #
  # The nudge reads it two ways the state does not (`in_flight?/3`):
  # `except` names one turn read as though it were not there, and `asking`
  # the turns that wait on their person's answer, each read as paused.
  # arca:db-raise-ok inside the caller's transaction
  defp room!(athanor_id, %Thread{id: room_id}, except \\ nil, asking \\ []) do
    window = window(athanor_id, room_id)

    turns =
      from(t in room_turns(athanor_id, room_threads(athanor_id, room_id)),
        join: c in Thread,
        on: c.id == t.thread_id and c.athanor_id == t.athanor_id,
        where: t.status in ^@open or t.ended_seq >= ^window,
        select: %{
          id: t.id,
          thread_id: t.thread_id,
          agent: c.agent,
          kind: c.kind,
          status: t.status,
          ended_as: t.ended_as,
          ended_seq: t.ended_seq,
          ended_order: t.ended_order
        }
      )
      |> Arca.Repo.all()
      |> Enum.reject(&(&1.id == except))
      |> Enum.map(&if(&1.id in asking, do: %{&1 | status: "paused"}, else: &1))

    rows =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.thread_id == ^room_id,
        where:
          (m.kind == "opening" and is_nil(m.turn_id) and is_nil(m.status)) or
            (not is_nil(m.addressee) and m.status == "pending") or
            ((m.kind == "opening" or not is_nil(m.addressee)) and
               m.status in ["error", "expired"] and m.seq >= ^window)
      )
      |> Arca.Repo.all()

    paused = for %{status: "paused"} = turn <- turns, into: MapSet.new(), do: turn.thread_id

    members =
      for %{status: "paused", kind: "crew"} = turn <- turns, into: MapSet.new(), do: turn.agent

    live =
      Enum.any?(turns, fn
        %{status: "running"} = turn -> not (turn.ended_as == "done" and turn.ended_seq >= window)
        %{status: "accepted", thread_id: id} -> not MapSet.member?(paused, id)
        %{} -> false
      end) or
        Enum.any?(rows, fn
          %{kind: "opening", status: nil} -> not MapSet.member?(paused, room_id)
          %{status: "pending", addressee: member} -> not MapSet.member?(members, member)
          %{} -> false
        end)

    # Each ending as {{position, standing, order}, ending}:
    # a refused opening's row 0, a crew member's ending or an expired
    # request 1, ordered by severity (`rank/1`), and the room's own 2,
    # ordered as the room recorded them: its turns' by `ended_order`, an
    # expired opening's last (`:last` sorts after every integer).
    endings =
      for(
        %{ended_as: ending, ended_seq: seq, thread_id: id} = turn <- turns,
        is_binary(ending),
        seq >= window,
        do:
          if(id == room_id,
            do: {{seq, 2, turn.ended_order}, ending},
            else: {{seq, 1, rank(ending)}, ending}
          )
      ) ++
        for %{kind: kind, status: status, seq: seq} <- rows,
            status in ["error", "expired"] do
          case {status, kind} do
            {"error", _kind} -> {{seq, 0, 0}, "error"}
            {"expired", "opening"} -> {{seq, 2, :last}, "stopped"}
            {"expired", _request} -> {{seq, 1, rank("stopped")}, "stopped"}
          end
        end

    newest = Enum.max_by(endings, &elem(&1, 0), fn -> nil end)

    %{
      live?: live,
      paused?: MapSet.size(paused) > 0,
      ending: if(newest, do: elem(newest, 1))
    }
  end

  # Crew endings' ties at one position: `error`, then `stopped`, then
  # `done`.
  defp rank("error"), do: 3
  defp rank("stopped"), do: 2
  defp rank("done"), do: 1

  # Where the room's window opens: its newest row of new work
  # (`new_work/2`), or its start.
  # arca:db-raise-ok inside the caller's transaction
  defp window(athanor_id, room_id) do
    from(m in new_work(athanor_id, room_id), select: coalesce(max(m.seq), 0))
    |> Arca.Repo.one()
  end

  # The room's rows of new work, known by what each row is: a person's post
  # or opening. Aqua's opening is none, and a page's call is none whoever
  # wrote it.
  defp new_work(athanor_id, room_id) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^room_id,
      where: m.sent_by == "person" and m.kind in ["text", "opening"]
    )
  end

  # The room's position: the workspace thread's highest `seq`, its report
  # rows aside. A report tells how an ending ended the work and is no
  # position of its own (`reported!/5`), so endings with nothing else
  # between them stand at one position, and the one recorded last decides.
  # arca:db-raise-ok inside the caller's transaction
  defp position(athanor_id, room_id) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^room_id and m.kind != "report",
      select: coalesce(max(m.seq), 0)
    )
    |> Arca.Repo.one()
  end

  # Whether a card of the thread waits on its person: a first row of it
  # kept `pending`, which a card visible and waiting is
  # (`Arca.Cards.settle!/3`).
  # arca:db-raise-ok inside the caller's transaction
  defp waiting_card?(athanor_id, thread_id) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^thread_id,
      where: m.kind == "card" and is_nil(m.card_id) and m.status == "pending"
    )
    |> Arca.Repo.exists?()
  end

  # Every open turn of the athanor that waits on its person's answer, to
  # its program's question or to a permission card of its own or of a run
  # it started (`Arca.Questions.waiting_turns/2`), with the room it works
  # in and its agent: the one reading of that wait, as it stands on the
  # database's clock, which nothing stores. A page's call's turn waits as
  # any other.
  # arca:db-raise-ok inside the caller's transaction
  defp asking(%Prima.Actor{athanor_id: athanor_id} = actor) do
    # From the open turns, a few, to the rows of each, never over the
    # athanor's messages: a thread's every read asks it.
    question =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.turn_id == parent_as(:turn).id,
        where: m.kind == "question" and m.status == "pending"
      )

    cards = Arca.Questions.waiting_turns(actor, Arca.ServerMetaStorage.now!())

    from(t in Turn,
      as: :turn,
      join: c in Thread,
      on: c.id == t.thread_id and c.athanor_id == t.athanor_id,
      where: t.athanor_id == ^athanor_id and t.status in ^@open,
      where: exists(question) or t.id in subquery(cards),
      select: %{turn_id: t.id, room_id: coalesce(c.parent_id, c.id), agent: c.agent, kind: c.kind}
    )
  end

  # Those of the room `room_id`.
  # arca:db-raise-ok inside the caller's transaction
  defp asking(%Prima.Actor{} = actor, room_id),
    do: Arca.Repo.all(from(a in subquery(asking(actor)), where: a.room_id == ^room_id))

  @doc false
  # The rooms a turn of which waits on its person's answer (`asking/1`), by
  # id: a query for the list that chooses by it (`Arca.ThreadStorage.list/2`).
  # An in-transaction helper.
  @spec rooms_asking(Prima.Actor.t()) :: Ecto.Query.t()
  # arca:db-raise-ok inside the caller's transaction
  def rooms_asking(%Prima.Actor{athanor_id: athanor_id} = actor)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.bound!(actor)
    from(a in subquery(asking(actor)), select: a.room_id)
  end

  @doc false
  # `threads` as their person reads them now: each daily and workspace
  # thread with whether a turn of its room waits on their answer (`asks`,
  # `asking/1`), a workspace thread that has one reading `needs_you`
  # whatever its stored state. An in-transaction helper.
  @spec read_now(Prima.Actor.t(), [Thread.t()]) :: [Thread.t()]
  # arca:db-raise-ok inside the caller's transaction
  def read_now(%Prima.Actor{athanor_id: athanor_id} = actor, threads)
      when is_list(threads) and is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.bound!(actor)

    asking =
      if Enum.any?(threads, &(&1.kind in @room_kinds)),
        do: MapSet.new(Arca.Repo.all(rooms_asking(actor))),
        else: MapSet.new()

    Enum.map(threads, fn
      %Thread{kind: kind} = thread when kind in @room_kinds ->
        asks? = thread.id in asking
        needs? = asks? and kind == "workspace"

        %{
          thread
          | asks: asks?,
            workspace_state: if(needs?, do: "needs_you", else: thread.workspace_state)
        }

      %Thread{} = thread ->
        thread
    end)
  end

  @doc false
  # Whether a card of the daily or workspace thread `room` waits on its
  # person (`waiting_card?/2`), which the setting's archive asks beside
  # `work_remains?/2` (`Arca.ThreadStorage.archive_idle/2`). An
  # in-transaction helper.
  @spec card_waits?(Prima.Actor.t(), Thread.t()) :: boolean()
  # arca:db-raise-ok inside the caller's transaction
  def card_waits?(%Prima.Actor{athanor_id: athanor_id} = actor, %Thread{kind: kind} = room)
      when is_binary(athanor_id) and athanor_id != "" and kind in ["daily", "workspace"] do
    Arca.Repo.Errors.bound!(actor)
    waiting_card?(athanor_id, room.id)
  end

  @doc false
  # Whether work goes on in the daily or workspace thread `room` or in a
  # crew thread under it, or in the crew thread `room` itself (`work!/2`),
  # what an archive and a retirement ask (`Arca.ThreadStorage.archive/2`,
  # `retire/2`) and a deletion names (`Arca.ThreadStorage.deletion/2`).
  # An in-transaction helper.
  @spec work_remains?(Prima.Actor.t(), Thread.t()) :: boolean()
  # arca:db-raise-ok inside the caller's transaction
  def work_remains?(%Prima.Actor{athanor_id: athanor_id} = actor, %Thread{kind: kind} = room)
      when is_binary(athanor_id) and athanor_id != "" and kind in ["daily", "workspace", "crew"] do
    Arca.Repo.Errors.bound!(actor)
    work!(athanor_id, room)
  end

  @doc false
  # The work of `work_remains?/2`, each piece by its id and its thread's:
  # an open turn's, an opening's or a request's still waiting, and the
  # thread's own for what its program has running between two turns. What a
  # deletion names and takes back (`Arca.ThreadStorage.deletion/2`). An
  # in-transaction helper.
  @spec work(Prima.Actor.t(), Thread.t()) :: [%{id: String.t(), thread_id: String.t()}]
  # arca:db-raise-ok inside the caller's transaction
  def work(%Prima.Actor{athanor_id: athanor_id} = actor, %Thread{kind: kind} = room)
      when is_binary(athanor_id) and athanor_id != "" and kind in ["daily", "workspace", "crew"] do
    Arca.Repo.Errors.bound!(actor)

    Arca.Repo.all(
      from(t in open_work(athanor_id, room.id),
        where: t.athanor_id == ^athanor_id,
        select: %{id: t.id, thread_id: t.thread_id}
      )
    ) ++
      Arca.Repo.all(
        from(m in waiting(athanor_id, room.id), select: %{id: m.id, thread_id: m.thread_id})
      ) ++
      for(
        {_athanor_id, id} <- Arca.Repo.all(behind_of(athanor_id, room.id)),
        do: %{id: id, thread_id: id}
      )
  end

  @doc """
  Whether the person's stop in the workspace thread `workspace_id` would
  end anything (`stop_work/3`), read from the rows the stop acts on: an
  open turn of it or of a crew thread under it, a page's call's among
  them, an opening or a request still waiting there, or what a program
  has running there between two turns (`keep_behind/4`). What the Stop
  control asks; whether work goes on, which a page's call does not keep
  going, is the archive's own question (`work_remains?/2`). Any other
  thread, or none, is false.
  """
  @spec stop_ends?(Prima.Actor.t(), String.t()) :: boolean() | {:error, term()}
  def stop_ends?(%Prima.Actor{athanor_id: athanor_id} = actor, workspace_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(workspace_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.stop_ends?", fn ->
      case Arca.Repo.get_by(Thread, athanor_id: athanor_id, id: workspace_id) do
        %Thread{kind: "workspace"} ->
          Arca.Repo.exists?(work_turns(athanor_id, workspace_id)) or
            Arca.Repo.exists?(waiting(athanor_id, workspace_id)) or
            Arca.Repo.exists?(behind_of(athanor_id, workspace_id))

        _other_or_none ->
          false
      end
    end)
    |> Arca.Data.project()
  end

  def stop_ends?(%Prima.Actor{}, _workspace_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.TurnStorage.stop_ends?/2")

  # Whether work goes on in a room, a daily or a workspace thread, and the
  # crew threads under it, or in a crew thread alone: a turn there that is queued, running or
  # paused, whatever it reported, an opening or a request still waiting
  # there, or what a program has running there between two turns
  # (`keep_behind/4`), what the person's stop ends (`stop_work/3`) but a
  # page's call's turn, which is no work of the room's (`room_turns/2`).
  # The reading the archive asks (`work_remains?/2`); never the state,
  # which reads Done once a running turn reported.
  # arca:db-raise-ok inside the caller's transaction
  defp work!(athanor_id, %Thread{} = room) do
    turns = from(t in open_work(athanor_id, room.id), where: t.athanor_id == ^athanor_id)

    Arca.Repo.exists?(turns) or Arca.Repo.exists?(waiting(athanor_id, room.id)) or
      Arca.Repo.exists?(behind_of(athanor_id, room.id))
  end

  # The open turns that are a room's work (`work!/2`), each reader
  # scoping them to its athanor.
  defp open_work(athanor_id, room_id) do
    from(t in room_turns(athanor_id, room_threads(athanor_id, room_id)),
      where: t.status in ^@open
    )
  end

  # The threads of a room, a daily or a workspace thread, and the crew
  # threads under it: the scope of its work (`work!/2`) and of a workspace
  # thread's quiet (`quiet?/3`).
  defp room_threads(athanor_id, room_id) do
    from(c in Thread,
      where: c.athanor_id == ^athanor_id,
      where: c.id == ^room_id or (c.kind == "crew" and c.parent_id == ^room_id),
      select: c.id
    )
  end

  # The turns of a room's `threads` that no page's call in any of them
  # opened (`page_call`): the one definition of a turn that is work, which
  # the room's one read (`room!/4`), its quiet (`quiet?/3`) and a
  # workspace thread's cause (`workspace_cause/2`) each read. A page's
  # call asks no model and is none of them.
  defp room_turns(athanor_id, threads) do
    pages =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.thread_id in subquery(threads),
        where: m.kind == "page_call",
        select: m.id
      )

    from(t in Turn,
      where: t.athanor_id == ^athanor_id and t.thread_id in subquery(threads),
      where: is_nil(t.message_id) or t.message_id not in subquery(pages)
    )
  end

  # The workspace thread's state as the rule now has it, written when it
  # moved: the one writer of `workspace_state`, a copy for readers outside a transaction
  # that no write or guard reads. A move is told after the commit to the
  # thread's cards (`Arca.Cards.note/2`) and to its person's list
  # (`[:cyfr, :arca, :thread, :moved]`). Answers the thread as it stands.
  # arca:db-raise-ok inside the caller's transaction
  defp settle_work!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Thread{kind: "workspace"} = workspace
       ) do
    case work_state!(actor, workspace) do
      same when same == workspace.workspace_state ->
        workspace

      state ->
        {1, _} =
          from(c in Thread, where: c.athanor_id == ^athanor_id and c.id == ^workspace.id)
          |> Arca.Repo.update_all(set: [workspace_state: state])

        Arca.Cards.note(actor, workspace.id)
        moved(actor, workspace.id)
        %{workspace | workspace_state: state}
    end
  end

  # A workspace thread's state moved, told after the commit: its person's
  # list reads it again (`Cyfr.TelemetryBridge`).
  defp moved(%Prima.Actor{instance: instance, athanor_id: athanor_id}, id) do
    noted = {instance, athanor_id, id}

    Arca.Repo.after_commit({@moved, noted}, fn ->
      :telemetry.execute(@moved, %{count: 1}, %{
        instance: instance,
        athanor_id: athanor_id,
        thread_id: id
      })
    end)
  end

  # A report of the thread's work, Aqua's or the server's: the reporting
  # turn's own row records how it ended the work (`ended_as!/4`), its row
  # is written in the thread (`reported!/5`), and the thread's state asked
  # again. `turn` is nil for the server's report of an opening refused
  # before any turn started, whose own row reads `error`. Answers the
  # thread as it stands and the report's row.
  # arca:db-raise-ok inside the caller's transaction
  defp report!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Thread{} = workspace,
         turn,
         outcome,
         report
       ) do
    if turn, do: ended_as!(athanor_id, turn, outcome, workspace.id)
    row = reported!(actor, workspace, turn, outcome, report)
    %{workspace: settle_work!(actor, workspace), report: row}
  end

  # How `turn` ended its room's work, on its own row, at the room's
  # position now, and in the order the room records its turns' endings:
  # one more than the highest of them, read in this transaction, which
  # holds the store's one write lock (`Arca.Repo.locking_transaction/2`),
  # so every ending recorded before it is read and no two of a room tie.
  # This is the one writer of `ended_order`.
  # arca:db-raise-ok inside the caller's transaction
  defp ended_as!(athanor_id, %Turn{id: id}, ending, room_id) when ending in @endings do
    order =
      from(t in Turn,
        where:
          t.athanor_id == ^athanor_id and
            t.thread_id in subquery(room_threads(athanor_id, room_id)),
        select: coalesce(max(t.ended_order), 0)
      )
      |> Arca.Repo.one()

    {1, _} =
      from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^id)
      |> Arca.Repo.update_all(
        set: [ended_as: ending, ended_seq: position(athanor_id, room_id), ended_order: order + 1]
      )

    :ok
  end

  # Whether `turn` reported its work since the room's newest word of new
  # work (`window/2`), read from its own row: a turn reports once there.
  # arca:db-raise-ok inside the caller's transaction
  defp reported?(athanor_id, %Thread{id: room_id}, %Turn{ended_as: "done", ended_seq: seq}),
    do: seq >= window(athanor_id, room_id)

  defp reported?(_athanor_id, %Thread{}, %Turn{}), do: false

  # A turn's steps skipped: the thread's state asked again, reporting
  # nothing.
  # arca:db-raise-ok inside the caller's transaction
  defp settled!(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id) do
    case work_of(athanor_id, thread!(athanor_id, thread_id)) do
      %Thread{} = workspace -> settle_work!(actor, workspace)
      nil -> :ok
    end

    :ok
  end

  @doc false
  # The open turn `turn_id`, held under the fence `attrs` carry as the
  # first write of a runner-owned transaction (`own!/3`), before the
  # athanor's and any thread's row: `:superseded` for a fence another
  # process moved, `:not_open` for a turn that has ended, rolled back. An
  # in-transaction helper.
  @spec held!(Prima.Actor.t(), String.t(), map()) :: Turn.t()
  # arca:db-raise-ok inside the caller's transaction
  def held!(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) and is_map(attrs) do
    Arca.Repo.Errors.bound!(actor)
    open!(own!(athanor_id, turn_id, attrs))
  end

  @doc false
  # The open turn `turn_id` held at its fence (`held!/3`) with its
  # standing required (the moduledoc's "The turn's standing"): `attrs`
  # carry `grant:` (`:stored`, the turn's own stamp) and `verify:`, so a
  # turn only accepted (`:missing_grant`) or one whose athanor's standing
  # moved under the same fence writes nothing. An in-transaction helper
  # for Aqua's writes outside a turn's own rows: a shared thread's page
  # and cards, and a thread's state.
  @spec standing_held!(Prima.Actor.t(), String.t(), map()) :: Turn.t()
  # arca:db-raise-ok inside the caller's transaction
  def standing_held!(%Prima.Actor{} = actor, turn_id, attrs) do
    turn = held!(actor, turn_id, attrs)
    _grant = standing!(actor, turn, attrs, :required)
    turn
  end

  @doc false
  # The state rule asked of the room `thread_id` works in, once a write
  # changed a row of it the rule reads (a card's, a row appended, a crew
  # member's thread deleted): a workspace thread's state, or its crew
  # thread's room's, written when it moved (`settle_work!/2`), and nothing
  # for a daily thread, which has none. An in-transaction helper.
  @spec settle_state!(Prima.Actor.t(), String.t()) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def settle_state!(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Arca.Repo.Errors.bound!(actor)

    case work_of(athanor_id, thread!(athanor_id, thread_id)) do
      %Thread{} = workspace ->
        _settled = settle_work!(actor, workspace)
        :ok

      nil ->
        :ok
    end
  end

  @doc false
  # The wait of the turn `turn_id` on its person's answer began or ended
  # (`asking/1`): told after the commit to the list its room is on, and to
  # a workspace thread's canvas and the daily one that sums it, which read
  # it again. An in-transaction helper.
  @spec wait_moved!(Prima.Actor.t(), String.t()) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def wait_moved!(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) do
    Arca.Repo.Errors.bound!(actor)

    from(c in Thread,
      join: t in Turn,
      on: t.thread_id == c.id and t.athanor_id == c.athanor_id,
      where: c.athanor_id == ^athanor_id and t.id == ^turn_id,
      select: coalesce(c.parent_id, c.id)
    )
    |> Arca.Repo.all()
    |> Enum.each(fn room_id ->
      Arca.Cards.note(actor, room_id)
      moved(actor, room_id)
    end)
  end

  @doc false
  # Every open turn of the server ended `uncertain` in a declared restore's
  # own transaction (`Arca.SecurityTransitions.restore/2`), as every turn
  # ends (`ended!/5`): a crew member's answers its asker, a workspace
  # thread's own that had not reported ends its work in `error`, and each
  # lets go of its thread, which the next message's turn then takes.
  # Answers their ids, sorted. An in-transaction helper.
  @spec restored!(Prima.Instance.t()) :: [String.t()]
  # arca:db-raise-ok inside the caller's transaction
  # arca:unscoped-ok a declared restore ends every open turn of the server.
  def restored!(%Prima.Instance{} = instance) do
    attrs = %{error: "Ended when this CYFR was restored from a backup."}

    for turn <- Arca.Repo.all(from(t in Turn, where: t.status in ^@open, order_by: [asc: t.id])) do
      actor = Prima.Actor.in_athanor(instance, turn.athanor_id)
      {_ended, _settled, _closed, _told} = ended!(actor, turn, "uncertain", attrs, :reply)
      turn.id
    end
  end

  @doc false
  # The workspace thread's state as it reads now, under the caller's
  # locks: the one rule's, never its stored copy, a turn's wait on its
  # person over it (`read_now/2`). An in-transaction helper.
  @spec state!(Prima.Actor.t(), Thread.t()) :: String.t()
  # arca:db-raise-ok inside the caller's transaction
  def state!(%Prima.Actor{athanor_id: athanor_id} = actor, %Thread{kind: "workspace"} = workspace)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.bound!(actor)
    [read] = read_now(actor, [%{workspace | workspace_state: work_state!(actor, workspace)}])
    read.workspace_state
  end

  # A crew member's turn paused or went on: its room's cards show how the
  # job stands (`Arca.Cards.read/3`).
  # arca:db-raise-ok inside the caller's transaction
  defp note_job!(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id) do
    case thread!(athanor_id, thread_id) do
      %Thread{kind: "crew", parent_id: room_id} when is_binary(room_id) ->
        Arca.Cards.note(actor, room_id)

      _other ->
        :ok
    end
  end

  # The workspace thread whose work a thread is: itself, or the room a
  # crew member's thread works under when that room is one.
  # arca:db-raise-ok inside the caller's transaction
  defp work_of(_athanor_id, %Thread{kind: "workspace"} = thread), do: thread

  defp work_of(athanor_id, %Thread{kind: "crew", parent_id: room_id}) when is_binary(room_id) do
    case Arca.Repo.get_by(Thread, id: room_id, athanor_id: athanor_id) do
      %Thread{kind: "workspace"} = workspace -> workspace
      _other -> nil
    end
  end

  defp work_of(_athanor_id, %Thread{}), do: nil

  # A turn of a workspace thread, or of a crew member's thread under it,
  # ended: how it ended the room's work recorded on its own row, and, when
  # its reply is recorded, the thread's state asked again. The person's
  # act records `stopped` on any turn of the room, a report before it
  # included; a turn of the workspace thread itself that did not report
  # since the person's newest word records its `error` (`ending/2`), and
  # its end is said once in the thread: by the line its ender handed the
  # end (`line`, written by `ended!/5` in this transaction), else by the
  # server's report row with the error (`reported!/5`); a crew member's
  # error stays a reply to its parent; a page's call records nothing.
  # Answers the report's row, or nil.
  # arca:db-raise-ok inside the caller's transaction
  defp ended_work!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Turn{} = turn,
         status,
         attrs,
         reply,
         line
       ) do
    with %Thread{} = workspace <- work_of(athanor_id, thread!(athanor_id, turn.thread_id)) do
      own = workspace.id == turn.thread_id

      ending =
        case {ending(status, attrs), page_call?(athanor_id, turn)} do
          {_ending, true} ->
            :none

          {"stopped", false} ->
            "stopped"

          {ending, false} ->
            if own and not reported?(athanor_id, workspace, turn), do: ending, else: :none
        end

      if ending != :none, do: ended_as!(athanor_id, turn, ending, workspace.id)

      error = Map.get(attrs, :error) || ""

      row =
        if ending == "error" and reply == :reply and is_nil(line),
          do: reported!(actor, workspace, turn, "error", %{summary: error})

      if reply == :reply, do: settle_work!(actor, workspace)
      row
    else
      _not_work -> nil
    end
  end

  # How a workspace thread's own turn that did not report ended its work:
  # Aqua could not run it (failed, uncertain, or cancelled because a
  # recovery could not resume it), the person stopped it (cancelled by an
  # act of theirs), or nothing it says (completed, or cancelled by
  # anything else, such as a fence the turn lost).
  defp ending(status, _attrs) when status in ["failed", "uncertain"], do: "error"

  defp ending("cancelled", attrs) do
    case Map.get(attrs, :ended_by) do
      :person -> "stopped"
      :recovery -> "error"
      nil -> :none
    end
  end

  defp ending(_status, _attrs), do: :none

  # A turn a page's call opened: no work of the thread's, which reports
  # nothing of it (`work_state!/2`).
  # arca:db-raise-ok inside the caller's transaction
  defp page_call?(athanor_id, %Turn{message_id: id}) when is_binary(id),
    do:
      Arca.Repo.exists?(
        from(m in Message,
          where: m.athanor_id == ^athanor_id and m.id == ^id and m.kind == "page_call"
        )
      )

  defp page_call?(_athanor_id, %Turn{}), do: false

  # ---------------------------------------------------------------------------
  # Nudges
  # ---------------------------------------------------------------------------

  @doc """
  The server's nudge of a quiet workspace thread (`Aqua.Nudge`), accepted
  in one transaction under the workspace thread's lock, which decides
  there afresh, by the rows and the database's clock, whether it stands:
  work is in flight in it or in a crew thread under it (`in_flight?/3`);
  no nudge of it is unanswered
  (`unanswered_nudge?/2`); nothing has happened in it or in a crew
  thread under it for `:quiet` seconds (`quiet?/3`); something has since
  its newest nudge, beside the turn that carried it
  (`answered_nudge?/2`); and fewer than `:most` nudges stand since a
  person last posted there (`nudges_spent?/3`). Only then is the
  `nudge` row written, sent by `system` in the server's voice, and in the
  same transaction it joins the turn that holds the thread when that turn
  is Aqua's, asks a model and is running, whatever waits behind it, attached as a steer is
  (`accept_message/3`'s `:steer_turn_id`), so the turn's next model round
  reads it from here on whichever runner runs it (`drain_steer/3`) under
  its own person, origin and restrictions; or, with no turn open there
  and no opening waiting for its turn, so that what is in flight is its
  crew's, opens one under `:turn` (`%{agent,
  requested_by, model, options, origin}`, the thread's current work's).
  Otherwise (a page's call's turn holds it, one paused on an uncertain
  call, a turn queued or an opening waiting with nothing
  holding it) it is refused `{:error, :busy}`. `:work` names the turn the
  caller bound it to (`nudge_view/4`'s `work`), the one it joins or whose
  person, origin and options `:turn` carries: it must be the one the
  thread's lock finds, or the nudge is refused `{:error, :work_moved}`,
  so a binding read earlier never lends a turn authority the thread's
  work no longer has. The nudge row reopens nothing and is no post.

  The rows are the serialized fact, so nothing about a nudge is derived
  from a time: two acceptances serialize on the thread's lock and the
  second finds the first unanswered, and a retry finds the same. A step
  that commits between the quiet read and the insert takes no lock of the
  thread; the nudge then lands in a thread that has just moved, and is
  answered once.

  `attrs`: `:message` (`:content`), `:turn`, `:work`, `:quiet`, `:most`,
  `:claim` and `:slot` (the nudging job's claim, `Arca.JobClaims`, and
  this server's slot, judged last in the transaction as a delivery's receipt judges
  them, so a claim or slot lost lands nothing: `{:error, :taken}`,
  `{:error, :lapsed}` or `{:error, :not_owner}`) and
  `:join_only` (true refuses `{:error, :nothing_to_join}` rather than
  opening a turn). A thread with nothing in flight is `{:error,
  :nothing_in_flight}`, one with a nudge unanswered `{:error,
  :unanswered}`, one not quiet `{:error, :not_quiet}`, one where nothing
  has happened since its nudge was answered `{:error, :answered}`, one
  nudged `:most` times `{:error, :nudges_spent}`, each with nothing
  written. Answers `{:ok, %{message: row, turn: row | nil, joined:
  boolean}}`: `turn` is the turn it opened, nil when it joined one.
  """
  @spec nudge(Prima.Actor.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def nudge(%Prima.Actor{athanor_id: athanor_id} = actor, workspace_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(workspace_id) and
             is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.nudge", fn ->
      nudge_round(actor, workspace_id, attrs, 3)
    end)
    |> Arca.Data.project()
  end

  def nudge(%Prima.Actor{}, _workspace_id, _attrs), do: {:error, :no_athanor}

  # Whether work is in flight in the thread or a crew thread under it, what
  # makes its silence mean stuck: the room's work that can run
  # (`room!/4`'s `live?`), a turn, a request its crew member has not
  # answered or an opening waiting for its turn, without its person: a turn
  # waiting on their answer (`asking/1`) holds its thread as a paused one
  # does. The state never says it: a thread whose last turn ended with no
  # report reads `open` with nothing left to hear from. `except` is a turn
  # read as though it were not there.
  # arca:db-raise-ok inside the caller's transaction
  defp in_flight?(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Thread{} = workspace,
         except \\ nil
       ) do
    asking = for %{turn_id: id} <- asking(actor, workspace.id), do: id
    room!(athanor_id, workspace, except, asking).live?
  end

  # arca:db-raise-ok inside the caller's transaction
  defp open_ids(athanor_id, room_id) do
    from(t in open_work(athanor_id, room_id), where: t.athanor_id == ^athanor_id, select: t.id)
    |> Arca.Repo.all()
  end

  # The turn to join is chosen before the locks, since a turn's writers
  # take it before its thread, and asked again under them; one that moved
  # in between sends the round again, at most three times.
  defp nudge_round(%Prima.Actor{athanor_id: athanor_id} = actor, workspace_id, attrs, tries) do
    chosen = nudge_work(athanor_id, workspace_id)

    with_seq_retry(fn ->
      Arca.Repo.locking_transaction(fn -> nudged!(actor, workspace_id, attrs, chosen) end)
    end)
    |> case do
      {:error, :nudge_moved} when tries > 1 -> nudge_round(actor, workspace_id, attrs, tries - 1)
      {:error, :nudge_moved} -> {:error, :busy}
      answer -> answer
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp nudged!(%Prima.Actor{athanor_id: athanor_id} = actor, workspace_id, attrs, chosen) do
    with {:join, turn_id} <- chosen, do: held_to_join!(athanor_id, workspace_id, turn_id)

    thread = locked_thread!(athanor_id, workspace_id)
    if thread.kind != "workspace", do: Arca.Repo.rollback(:not_a_workspace)
    if thread.archived_at, do: Arca.Repo.rollback(:thread_archived)

    unless in_flight?(actor, thread), do: Arca.Repo.rollback(:nothing_in_flight)
    if nudge_work(athanor_id, workspace_id) != chosen, do: Arca.Repo.rollback(:nudge_moved)

    with {:error, reason} <-
           nudge_due(
             actor,
             thread,
             Map.fetch!(attrs, :quiet),
             Map.fetch!(attrs, :most)
           ),
         do: Arca.Repo.rollback(reason)

    message = Map.fetch!(attrs, :message)

    row = fn turn_id ->
      Arca.ThreadStorage.insert_message!(actor, thread, %{
        author: Message.system_author(),
        sent_by: Message.system_author(),
        kind: "nudge",
        content: Map.fetch!(message, :content),
        turn_id: turn_id
      })
    end

    answer =
      case chosen do
        {:join, turn_id} ->
          bound!(attrs, turn_id)
          %{message: row.(turn_id), turn: nil, joined: true}

        {:open, work_id} ->
          bound!(attrs, work_id)
          if Map.get(attrs, :join_only), do: Arca.Repo.rollback(:nothing_to_join)
          written = row.(nil)

          turn =
            open_turn!(actor, thread, written, written.sent_by, Map.fetch!(attrs, :turn), nil)

          %{message: %{written | turn_id: turn.id}, turn: turn, joined: false}

        :busy ->
          Arca.Repo.rollback(:busy)
      end

    settle_work!(actor, thread)
    claimed!(actor.instance, attrs)
    answer
  end

  # The turn a nudge joins, taken first as every writer of a turn and its
  # thread takes them (`accept_message/3`'s steer); one that ended in
  # between sends the round again.
  # arca:db-raise-ok inside the caller's transaction
  defp held_to_join!(athanor_id, workspace_id, turn_id) do
    from(t in Turn,
      where: t.athanor_id == ^athanor_id and t.id == ^turn_id and t.thread_id == ^workspace_id,
      where: t.status in ^@open,
      update: [set: [status: t.status]]
    )
    |> Arca.Repo.update_all([])
    |> case do
      {1, _} -> :ok
      {0, _} -> Arca.Repo.rollback(:nudge_moved)
    end
  end

  # The sending job's claim and this server's slot, judged last in the
  # writing transaction as a delivery's receipt judges them
  # (`Arca.ConsumerReceipts.record!/4`): the claim held at its owner and
  # fence until the commit and the slot verified live, both under the
  # transaction's write lock. A claim another owner took or that lapsed,
  # or a slot this server lost, lands nothing.
  # arca:db-raise-ok inside the caller's transaction
  defp claimed!(%Prima.Instance{} = instance, %{claim: claim, slot: slot}) do
    with {:ok, _held} <- Arca.JobClaims.hold(instance, claim),
         :ok <- Arca.ControlPlane.verify_held(slot),
         {:ok, _still} <- Arca.JobClaims.hold(instance, claim) do
      :ok
    else
      lost when lost in [:taken, :lapsed] -> Arca.Repo.rollback(lost)
      :lost -> Arca.Repo.rollback(:not_owner)
    end
  end

  # The work the caller bound the nudge to (`:work`) is the turn the
  # thread's lock found: one that moved since it was read lands nothing.
  # arca:db-raise-ok inside the caller's transaction
  defp bound!(attrs, turn_id) do
    if Map.fetch!(attrs, :work) != turn_id, do: Arca.Repo.rollback(:work_moved)
  end

  # What a nudge would do in the workspace thread now, naming the turn it
  # is bound to: join the turn that holds the thread when it is Aqua's,
  # asks a model and is running, whatever turns or
  # openings wait behind it, its row a steer that borrows nothing of that
  # turn's authority; with no turn open there and no opening waiting for
  # its turn, open one bound to the thread's current work, the newest turn
  # of Aqua's there by the thread's order, a page's call's aside; and
  # nothing otherwise. A turn paused on an uncertain call waits for the
  # person, whose acknowledgement a timer never stands in for, and
  # a queued turn or a waiting opening is the work, beside which no nudge
  # opens a turn. Read before the locks and again under them.
  # arca:db-raise-ok inside the caller's transaction
  defp nudge_work(athanor_id, workspace_id) do
    open =
      from(t in Turn,
        where: t.athanor_id == ^athanor_id and t.thread_id == ^workspace_id,
        where: t.status in ^@open,
        select: %{
          id: t.id,
          status: t.status,
          agent: t.agent,
          message_id: t.message_id
        }
      )
      |> Arca.Repo.all()

    holder =
      from(c in Thread,
        where: c.athanor_id == ^athanor_id and c.id == ^workspace_id,
        select: c.active_turn_id
      )
      |> Arca.Repo.one()

    case {open, Enum.find(open, &(&1.id == holder))} do
      {_open, %{} = turn} ->
        if joins?(athanor_id, turn), do: {:join, turn.id}, else: :busy

      {[], nil} ->
        case current_work(athanor_id, workspace_id) do
          %{id: id} -> {:open, id}
          nil -> :busy
        end

      _queued ->
        :busy
    end
  end

  defp joins?(athanor_id, %{agent: agent} = turn) do
    Prima.AgentRef.soul?(agent) and
      turn.status == "running" and
      not page_call?(athanor_id, struct(Turn, turn))
  end

  # Whether a nudge of the workspace thread, with work in flight, is due by
  # what its rows say has happened, or why none is.
  # arca:db-raise-ok inside the caller's transaction
  defp nudge_due(%Prima.Actor{athanor_id: athanor_id} = actor, thread, quiet, most) do
    workspace_id = thread.id

    cond do
      unanswered_nudge?(athanor_id, workspace_id) -> {:error, :unanswered}
      not quiet?(actor, thread, quiet) -> {:error, :not_quiet}
      answered_nudge?(actor, thread) -> {:error, :answered}
      nudges_spent?(athanor_id, workspace_id, most) -> {:error, :nudges_spent}
      true -> :ok
    end
  end

  # Whether the thread's newest nudge is the last thing that happened
  # there: nothing has since, beside the turn that carried it, whether it
  # opened that turn or joined it. The whole turn is its answer, so no
  # work of its own, its steps, its words or its end, earns the next
  # nudge; a person's post into it, or their answer to a question of its,
  # does.
  # arca:db-raise-ok inside the caller's transaction
  defp answered_nudge?(%Prima.Actor{athanor_id: athanor_id} = actor, %Thread{} = workspace) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^workspace.id,
      where: m.kind == "nudge",
      order_by: [desc: m.seq],
      limit: 1,
      select: %{at: m.inserted_at, turn_id: m.turn_id}
    )
    |> Arca.Repo.one()
    |> case do
      nil -> false
      nudge -> not happened?(actor, workspace, nudge.at, nudge.turn_id)
    end
  end

  # Whether the thread holds `most` nudges or more since a person last
  # posted there, or since it began where none has. A person's are the
  # rows they wrote and their acts on a card from the thread's canvas, the
  # only card rows in the server's voice that name a card (`Arca.Cards`);
  # any other line the server writes as theirs, a schedule's or a page's
  # notice, says nothing of their being there. A crew thread under it
  # admits no post of a person's, so the thread's own rows are all there
  # is to read.
  # arca:db-raise-ok inside the caller's transaction
  defp nudges_spent?(athanor_id, workspace_id, most) when is_integer(most) and most > 0 do
    posted =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.thread_id == ^workspace_id,
        where:
          (m.sent_by == "person" and m.author != ^Message.system_author()) or
            (m.kind == "card" and not is_nil(m.card_id) and
               m.sent_by == ^Message.system_author()),
        select: coalesce(max(m.seq), 0)
      )

    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^workspace_id,
      where: m.kind == "nudge" and m.seq > subquery(posted)
    )
    |> Arca.Repo.aggregate(:count) >= most
  end

  # Whether a nudge of the workspace thread waits for its answer: its turn
  # is still open, and no model step of that turn has both carried it and
  # closed. A model step carries the nudges its turn had read by then
  # (`consumed!/3`); a nudge whose turn ended, however it ended, answered
  # or not, is retired with it.
  # arca:db-raise-ok inside the caller's transaction
  defp unanswered_nudge?(athanor_id, workspace_id) do
    from(m in Message,
      join: t in Turn,
      on: t.id == m.turn_id and t.athanor_id == m.athanor_id,
      left_join: s in TurnStep,
      on: s.id == m.resolved_by and s.athanor_id == m.athanor_id,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^workspace_id,
      where: m.kind == "nudge" and t.status in ^@open,
      where: is_nil(s.id) or s.dispatch_state != "closed"
    )
    |> Arca.Repo.exists?()
  end

  # A model step opened on a turn carries what its request holds of the
  # posts written into the turn (`post?/2`), the boundary `drain_steer/3` moved
  # before the request was read bounding them: each post no step carried
  # yet names the step its `carried_by`, its place in every later reading
  # (`projection/2`), and each nudge still waiting names it its
  # `resolved_by` too. Taken under the turn's lock, in the step's own write,
  # so a post arriving after the request was read waits for the next step.
  # arca:db-raise-ok inside the caller's transaction
  defp consumed!(athanor_id, %Turn{} = turn, %{id: step_id, kind: "model", purpose: "chat"}) do
    window = turn.window_upto_seq || 0

    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.turn_id == ^turn.id,
      where: m.seq <= ^window and is_nil(m.carried_by),
      where: ^post(turn.agent)
    )
    |> Arca.Repo.update_all(set: [carried_by: step_id])

    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.turn_id == ^turn.id and m.kind == "nudge",
      where: m.seq <= ^window and is_nil(m.resolved_by)
    )
    |> Arca.Repo.update_all(set: [resolved_by: step_id, resolved_at: DateTime.utc_now()])

    :ok
  end

  defp consumed!(_athanor_id, _turn, _step), do: :ok

  # Whether nothing has happened in the workspace thread or a crew thread
  # under it for `seconds`, by the database's clock: no post, no step
  # starting or ending, no turn accepted or ended, no wait on its person
  # ended there since and no turn's own wait for a time still to come then
  # (`waits_past?/3`). A nudge, a page's call and its result, a page's steps and a turn a
  # page's call opened in any of them are no activity
  # of the thread's, as they are no work of it (`room_turns/2`), and
  # neither is what is read, a read mark, the timer's own reads, a
  # delivery's receipt or output streamed and not recorded, none of which
  # is a row here.
  # arca:db-raise-ok inside the caller's transaction
  defp quiet?(actor, workspace, seconds) when is_integer(seconds) and seconds > 0 do
    since = DateTime.add(Arca.ServerMetaStorage.now!(), -seconds, :second)
    not happened?(actor, workspace, since, nil)
  end

  # Whether anything has happened there after `since` (`quiet?/3`), the
  # turn `except` and all it does read as though it were not there, but
  # for a person's post into it and their answer to a question of its.
  # arca:db-raise-ok inside the caller's transaction
  defp happened?(%Prima.Actor{athanor_id: athanor_id} = actor, workspace, since, except) do
    except = except || ""
    threads = room_threads(athanor_id, workspace.id)
    turns = from(t in room_turns(athanor_id, threads), where: t.id != ^except)

    Enum.any?(
      [
        from(m in Message,
          where: m.athanor_id == ^athanor_id and m.thread_id in subquery(threads),
          where: m.kind not in ["nudge", "page_call", "page_result"],
          where:
            is_nil(m.turn_id) or m.turn_id != ^except or m.sent_by == "person" or
              (m.kind == "question" and m.status in ^@replied),
          where: m.inserted_at > ^since or (m.kind == "question" and m.resolved_at > ^since)
        ),
        from(s in TurnStep,
          join: t in subquery(turns),
          on: t.id == s.turn_id,
          where: s.athanor_id == ^athanor_id,
          where: is_nil(s.purpose) or s.purpose != "page",
          where: s.kind != "input",
          where: s.started_at > ^since or s.ended_at > ^since
        ),
        from(t in subquery(turns), where: t.accepted_at > ^since or t.ended_at > ^since)
      ],
      &Arca.Repo.exists?/1
    ) or waits_past?(athanor_id, turns, since) or
      Arca.Questions.wait_ended_since?(actor, open_ids(athanor_id, workspace.id), since, except)
  end

  # Whether a running turn of `turns` is in a wait it called for
  # (`aqua.wait`) until a time after `since`, as its call's row names it: a
  # turn waiting as it said it would is not silent before that time.
  # arca:db-raise-ok inside the caller's transaction
  defp waits_past?(athanor_id, turns, since) do
    from(s in TurnStep,
      join: t in subquery(from(t in turns, where: t.status == "running")),
      on: t.id == s.turn_id,
      join: m in Message,
      on: m.id == s.message_id and m.athanor_id == s.athanor_id,
      where: s.athanor_id == ^athanor_id,
      where: s.tool == "aqua" and s.action == "wait" and s.dispatch_state == "dispatched",
      where: is_nil(s.purpose) or s.purpose != "page",
      select: m.payload
    )
    |> Arca.Repo.all()
    |> Enum.any?(fn payload ->
      with %{"arguments" => %{"until" => until}} when is_binary(until) <- decode(payload),
           {:ok, due, _offset} <- DateTime.from_iso8601(until) do
        DateTime.after?(due, since)
      else
        _no_time -> false
      end
    end)
  end

  @doc """
  As a turn the server's line opened first starts (`Aqua.Loop`), whether
  its line still stands to be answered, read and never written: a
  workspace thread's nudge while the thread, read without this turn, has
  work in flight (`in_flight?/3`) and is not archived. Any
  other turn's line stands, and a turn whose thread is gone asks nothing.
  Answers `{:ok, boolean}`,
  or `{:error, :database_error}` when the store cannot answer and
  `{:error, :instance_closed}` when its CYFR is not open here, on which
  the turn asks no model.
  """
  @spec line_stands(Prima.Actor.t(), map()) :: {:ok, boolean()} | {:error, term()}
  def line_stands(%Prima.Actor{athanor_id: athanor_id} = actor, %{
        id: turn_id,
        sent_by: "system",
        thread_id: thread_id
      })
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.line_stands", fn ->
      case Arca.Repo.get_by(Thread, athanor_id: athanor_id, id: thread_id) do
        %Thread{kind: "workspace", archived_at: nil} = workspace ->
          {:ok, in_flight?(actor, workspace, turn_id)}

        %Thread{kind: "workspace"} ->
          {:ok, false}

        # No nudge opens a turn in any other thread: what reads `system` as
        # its sender there is a crew member's answer on the daily thread,
        # whatever the member is called, and Aqua reads it.
        %Thread{} ->
          {:ok, true}

        nil ->
          {:ok, false}
      end
    end)
  end

  def line_stands(%Prima.Actor{athanor_id: athanor_id}, %{})
      when is_binary(athanor_id) and athanor_id != "",
      do: {:ok, true}

  def line_stands(%Prima.Actor{}, _turn), do: {:error, :no_athanor}

  @doc """
  A page of the workspace threads of every athanor in `instance`'s file
  that may have work in flight, after `cursor` (`{athanor_id, id}`, or nil
  for the first), `limit` at most, in athanor and id order: the ones
  that read `open` or `needs_you`, as every thread with work in flight
  does, and are not archived. Each is `%{athanor_id, id}`.
  """
  @spec nudge_candidates(
          Prima.Instance.t(),
          {String.t(), String.t()} | nil,
          pos_integer()
        ) ::
          {:ok, [map()]} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok the nudging job reads across athanors; each thread is
  # then read and acted on under its own athanor's actor.
  def nudge_candidates(%Prima.Instance{} = instance, cursor, limit)
      when is_integer(limit) and limit > 0 do
    Arca.Repo.Errors.on_file(instance, "Arca.TurnStorage.nudge_candidates", fn ->
      query =
        from(c in Thread,
          where: c.workspace_state in ["open", "needs_you"] and is_nil(c.archived_at),
          order_by: [asc: c.athanor_id, asc: c.id],
          limit: ^limit,
          select: %{athanor_id: c.athanor_id, id: c.id}
        )

      query =
        case cursor do
          nil ->
            query

          {athanor_id, id} ->
            from(c in query,
              where: c.athanor_id > ^athanor_id or (c.athanor_id == ^athanor_id and c.id > ^id)
            )
        end

      {:ok, Arca.Repo.all(query)}
    end)
  end

  @doc """
  The shared thread a turn's question was asked beside, as its send bound
  it into the turn's options (`"room"`): `%{"shared_thread_id", "title"}`,
  or nil for a turn asked beside no chat. The one reading of it
  (`Aqua.Tape.asked_beside/1`, `Opus.Schedules.Provider`).
  """
  @spec asked_beside(map() | nil) :: %{String.t() => String.t()} | nil
  def asked_beside(%{options: json}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"room" => %{"shared_thread_id" => id} = room}} when is_binary(id) ->
        Map.take(room, ["shared_thread_id", "title"])

      _none ->
        nil
    end
  end

  def asked_beside(_turn), do: nil

  @doc """
  What a workspace thread's work continues (`Aqua.Tape.reach/2`): its
  newest work in the thread's own order, as the state's rule reads work
  (`room_turns/2`): a turn no page's call opened, by its newest row (the
  one that opened it or a steer), `{:turn, id}`, or an opening no turn
  took, as one refused or still waiting, `{:opening, row}`. It is what a
  send about the room as a whole reads; a nudge that joins a turn names
  that turn (`nudge_view/4`'s `about`).
  A workspace thread the athanor does not hold, or one with neither, is
  not found.
  """
  @spec workspace_cause(Prima.Actor.t(), String.t()) ::
          {:ok, {:turn, String.t()} | {:opening, Message.t()}} | {:error, term()}
  def workspace_cause(%Prima.Actor{athanor_id: athanor_id} = actor, workspace_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(workspace_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.workspace_cause", fn ->
      thread =
        from(c in Thread,
          where: c.athanor_id == ^athanor_id and c.id == ^workspace_id,
          select: c.id
        )

      # A turn's rows are every row it holds, the one that opened it and
      # each steer, in the thread's order.
      from(m in Message,
        left_join: t in subquery(room_turns(athanor_id, thread)),
        on: t.id == m.turn_id,
        where: m.athanor_id == ^athanor_id and m.thread_id == ^workspace_id,
        where: not is_nil(t.id) or (m.kind == "opening" and is_nil(m.turn_id)),
        order_by: [desc: m.seq],
        limit: 1,
        select: {t.id, m}
      )
      |> Arca.Repo.one()
      |> case do
        {id, _row} when is_binary(id) -> {:ok, {:turn, id}}
        {nil, %Message{} = row} -> {:ok, {:opening, row}}
        nil -> {:error, :not_found}
      end
    end)
  end

  def workspace_cause(%Prima.Actor{}, _workspace_id), do: {:error, :no_athanor}

  @doc """
  What the nudging job reads of one workspace thread: its `state`, whether
  a nudge is due (`due?`, quiet for `seconds` and by `nudge/3`'s every other rule,
  `most` nudges at most since a person's post, for a thread not archived
  and with work in flight),
  and the turn a nudge is bound to now (`work`, as `%{id, person, origin,
  options}`): the turn of Aqua's it would join, or the one whose person,
  origin and options a turn it would open keeps (`nudge/3`); nil when it
  would do neither. `about` is what a due nudge is about, as
  `Aqua.Tape.reach/2` reads its chat (the turn it joins, or the room as a
  whole for a turn it opens), nil when `work` is.
  """
  @spec nudge_view(Prima.Actor.t(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def nudge_view(%Prima.Actor{athanor_id: athanor_id} = actor, workspace_id, seconds, most)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(workspace_id) and
             is_integer(seconds) and seconds > 0 do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.nudge_view", fn ->
      case Arca.Repo.get_by(Thread, athanor_id: athanor_id, id: workspace_id, kind: "workspace") do
        %Thread{} = thread ->
          [thread] = read_now(actor, [thread])

          due? =
            is_nil(thread.archived_at) and
              in_flight?(actor, thread) and
              nudge_due(actor, thread, seconds, most) == :ok

          {:ok,
           %{id: thread.id, state: thread.workspace_state, due?: due?}
           |> Map.merge(nudge_bound(athanor_id, thread, due?))}

        nil ->
          {:error, :not_found}
      end
    end)
  end

  def nudge_view(%Prima.Actor{}, _workspace_id, _seconds, _most), do: {:error, :no_athanor}

  # What a due nudge is bound to: `work`, the turn whose person, origin
  # and options it keeps, and `about`, what its send is about
  # (`Aqua.Tape.reach/2`): the turn it joins, or, opening a turn of its
  # own, the room as a whole (`workspace_cause/2`).
  # arca:db-raise-ok inside the caller's transaction
  defp nudge_bound(athanor_id, thread, true) do
    case nudge_work(athanor_id, thread.id) do
      {:join, id} = choice ->
        %{work: bound_work(athanor_id, choice), about: {:turn, id}}

      {:open, _id} = choice ->
        %{work: bound_work(athanor_id, choice), about: {:workspace, thread.id}}

      :busy ->
        %{work: nil, about: nil}
    end
  end

  defp nudge_bound(_athanor_id, _thread, false), do: %{work: nil, about: nil}

  # The turn a nudge's choice names, as the caller binds to it.
  # arca:db-raise-ok inside the caller's transaction
  defp bound_work(athanor_id, {_join_or_open, turn_id}) do
    from(t in Turn,
      where: t.athanor_id == ^athanor_id and t.id == ^turn_id,
      select: %{id: t.id, person: t.requested_by, origin: t.origin, options: t.options}
    )
    |> Arca.Repo.one()
  end

  # The thread's current work with nothing open there: none while an
  # opening still waits for its turn, since the opening is the work;
  # otherwise the newest of the thread's own turns by the thread's order,
  # a page's call's aside.
  # arca:db-raise-ok inside the caller's transaction
  defp current_work(athanor_id, workspace_id) do
    waiting =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.thread_id == ^workspace_id,
        where: m.kind == "opening" and is_nil(m.turn_id) and is_nil(m.status)
      )

    unless Arca.Repo.exists?(waiting) do
      from(t in Turn,
        join: m in Message,
        on: m.id == t.message_id and m.athanor_id == t.athanor_id,
        where: t.athanor_id == ^athanor_id and t.thread_id == ^workspace_id,
        where: m.kind != "page_call",
        order_by: [desc: m.seq],
        limit: 1,
        select: %{id: t.id}
      )
      |> Arca.Repo.one()
    end
  end

  # ---------------------------------------------------------------------------
  # Lifecycle
  # ---------------------------------------------------------------------------

  @doc """
  Start an accepted turn: `accepted → running` under the athanor's
  standing (`:grant`, the turn's capture, and `:verify`, required: the
  moduledoc's "The turn's standing"), whose generation the row stores
  (`athanor_generation`), with its pins (`:agent_revision_digest`,
  `:agent_capability_digest`), its recovery limit (`:recovery_limit`, a
  positive count, required), the brain it runs on when it asks a
  reagent brain's model (`:brain_ref`, the release, written here and
  nowhere else), the crew member its thread names for Aqua (`:member`, nil
  for none, kept in the turn's options), so a thread moved to another
  changes no turn under way, and the consumption boundary set
  to the highest seq the turn may read now. A grant of another athanor
  is `{:error, :not_standing}`, and the check's refusal is answered as
  itself, with nothing written.

  A turn a schedule's line fires names its claimed occurrence
  (`:occurrence_id`), which moves to `started` for `{:turn, turn_id}` in
  the same transaction, only while this server's slot owner is its
  claimant (`Arca.ScheduleOccurrences.start!/4`, as `Arca.Execution.admit/3`
  starts a reagent's): an occurrence not claimed, claimed by another
  opening or already started refuses the start
  `{:error, :occurrence_not_claimed}`, with nothing written.

  The thread's claim is taken in the same transaction, naming the
  consumed sequence in `:turn_seq` — the value the caller read before it
  decided this turn runs next. A claim refused because a write accepted
  the next message first answers `{:error, :stale}`, and the caller reads
  the thread again; one refused because another turn holds the thread
  answers `{:error, {:held_elsewhere, turn_id}}`. Without `:turn_seq` the sequence
  the transaction reads is used, which checks the holder and not the
  caller's view of the thread.
  """
  @spec start(Prima.Actor.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def start(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    with :ok <- Arca.ControlPlane.claimable(actor.instance) do
      Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.start", fn ->
        Arca.Repo.locking_transaction(fn ->
          turn = own!(athanor_id, turn_id, attrs)
          if turn.status != "accepted", do: Arca.Repo.rollback(:not_accepted)
          grant = standing!(actor, turn, attrs, :required)
          limit = recovery_limit!(turn, attrs)
          work_lock!(actor, turn)
          claim_thread!(athanor_id, turn, attrs)
          window = boundary(athanor_id, turn)

          sets =
            [
              status: "running",
              athanor_generation: grant.generation,
              agent_revision_digest: Map.get(attrs, :agent_revision_digest),
              agent_capability_digest: Map.get(attrs, :agent_capability_digest),
              recovery_limit: limit,
              runner_id: Arca.ControlPlane.claimant!(actor.instance, nil),
              window_upto_seq: window
            ] ++ brain_pin!(attrs) ++ member_pin(turn, attrs)

          moved =
            from(t in Turn,
              where: t.athanor_id == ^athanor_id and t.id == ^turn_id and t.status == "accepted"
            )
            |> Arca.Repo.update_all(set: sets)
            |> elem(0)

          if moved != 1, do: Arca.Repo.rollback(:not_accepted)
          occurrence_started!(actor, turn_id, Map.get(attrs, :occurrence_id))
          settled!(actor, turn.thread_id)
          turn!(athanor_id, turn_id)
        end)
      end)
      |> Arca.Data.project()
    end
  end

  def start(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  # The occurrence a scheduled turn's start moves, for this server's slot
  # owner, the claimant a reagent's admission starts one for.
  # arca:db-raise-ok inside the caller's transaction
  defp occurrence_started!(_actor, _turn_id, nil), do: :ok

  defp occurrence_started!(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, occurrence_id)
       when is_binary(occurrence_id) do
    if Arca.ScheduleOccurrences.start!(
         Prima.Actor.in_athanor(actor.instance, athanor_id),
         occurrence_id,
         Arca.ControlPlane.claimant!(actor.instance, nil),
         {:turn, turn_id}
       ) != 1,
       do: Arca.Repo.rollback(:occurrence_not_claimed),
       else: :ok
  end

  # The brain a turn pins with its start: a reagent release, or none.
  defp brain_pin!(%{brain_ref: ref}) when is_binary(ref), do: [brain_ref: ref]
  defp brain_pin!(%{brain_ref: _not_a_release}), do: Arca.Repo.rollback(:illegal_transition)
  defp brain_pin!(_none), do: []

  # A turn's options are kept as they are but for the member it starts on.
  defp member_pin(turn, %{member: member}) do
    options = decode_options(turn.options)

    cond do
      member -> [options: encode(Map.put(options, "member", member))]
      is_map_key(options, "member") -> [options: encode(Map.delete(options, "member"))]
      true -> []
    end
  end

  defp member_pin(_turn, _attrs), do: []

  defp decode_options(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = options} -> options
      _ -> %{}
    end
  end

  defp decode_options(_none), do: %{}

  @doc """
  Pin the program row a turn's brain runs on, once: the same row again is
  the turn as it stands, another is `{:error, :program_pinned}`.
  """
  @spec pin_program(Prima.Actor.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def pin_program(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, row_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(row_id) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.pin_program", fn ->
      Arca.Repo.locking_transaction(fn ->
        case open!(own!(athanor_id, turn_id, attrs)) do
          %Turn{program: nil} ->
            {1, _} =
              from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn_id)
              |> Arca.Repo.update_all(set: [program: row_id])

            turn!(athanor_id, turn_id)

          %Turn{program: ^row_id} = turn ->
            turn

          %Turn{} ->
            Arca.Repo.rollback(:program_pinned)
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def pin_program(%Prima.Actor{}, _turn_id, _row_id, _attrs), do: {:error, :no_athanor}

  @doc """
  Resume a paused turn, the person's word after an unknown outcome:
  `paused → running`, held by this opening whichever one paused it, and
  verified under the turn's standing (the moduledoc's "The turn's
  standing", required).
  """
  @spec resume(Prima.Actor.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def resume(actor, turn_id, attrs \\ %{})

  def resume(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.resume", fn ->
      Arca.Repo.locking_transaction(fn ->
        turn = own!(athanor_id, turn_id, attrs)
        if turn.status != "paused", do: Arca.Repo.rollback(:not_paused)
        work_lock!(actor, turn)
        _grant = standing!(actor, turn, attrs, :required)

        {1, _} =
          from(t in Turn,
            where: t.athanor_id == ^athanor_id and t.id == ^turn_id and t.status == "paused"
          )
          |> Arca.Repo.update_all(
            set: [
              status: "running",
              paused_at: nil,
              runner_id: Arca.ControlPlane.claimant!(actor.instance, nil)
            ]
          )

        settled!(actor, turn.thread_id)
        note_job!(actor, turn.thread_id)
        turn!(athanor_id, turn_id)
      end)
    end)
    |> Arca.Data.project()
  end

  def resume(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  @doc """
  Append one row the turn owns but no step produced — a compaction, an
  aborted mark, a system note — inside the turn's fence. `attrs`: the
  message's own fields plus `:fence`.

  These rows are part of what the next request reads, so a runner whose
  fence has moved must not be able to add one: a superseded loop appending
  a compaction would change the projection its successor is working from.
  A turn that is over takes no row (`{:error, :not_open}`). A row may be
  one the room's state is read from (a request it asks a crew member,
  waiting), so the state is read again in the same transaction.
  """
  @spec append_turn_row(Prima.Actor.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def append_turn_row(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.append_turn_row", fn ->
      with_seq_retry(fn ->
        Arca.Repo.locking_transaction(fn ->
          turn = open!(own!(athanor_id, turn_id, attrs))
          work_lock!(actor, turn)
          thread = thread!(athanor_id, turn.thread_id)

          row =
            Arca.ThreadStorage.insert_message!(
              actor,
              thread,
              attrs |> Map.drop([:fence]) |> Map.merge(%{turn_id: turn.id, sent_by: turn.agent})
            )

          settled!(actor, turn.thread_id)
          row
        end)
      end)
    end)
    |> Arca.Data.project()
  end

  def append_turn_row(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  @doc """
  End a turn: the one terminal transaction. `status` is
  `completed | failed | cancelled | uncertain`; `attrs`: `:fence`,
  `:error`, `:line`, the line the turn's end says in its thread, written
  in this transaction (`%{kind: "system" | "turn_aborted", content:
  text}`, with an optional `:payload`), `:behind`, what its program goes on
  with, by its driver's words, each thing kept with the turn it first appeared
  in (`keep_behind/4`), and on a cancel `:ended_by`, who
  cancelled it: `:person`
  for an act of the person's (a stop, a deletion of what it read, the
  athanor's archive) or `:recovery` for a turn the
  server could neither resume nor start for its sender, which a
  workspace thread's state reads (the
  moduledoc's "Workspace threads"); any other value, or one on another
  end, is `{:error, :illegal_transition}`. A turn with a reply address
  records its `crew_reply` here
  (the moduledoc's "Crew requests and replies"): outcome `done`,
  `failed`, `cancelled` or `uncertain`, the text its last own reply
  said, or for any end but a completion the error that ended it. A turn
  already over is answered `{:error, :already_finished}`. A turn with a steer no step
  carried refuses `completed` with `{:error, :steer_pending}`: its loop
  goes on to answer the steer; one with anything else of it open, a step
  proposed or dispatched of whatever kind or a delivery a program still
  owes an answer for, refuses it with `{:error, :call_pending}`: its loop
  goes on to dispatch the call, or to wait on its harness's work. A
  completion is verified under the turn's standing and any other end
  passes on its stamp (the moduledoc's "The turn's standing"). The end
  ends every run of the turn still open, its descendants among them, in
  the same transaction (`Arca.Execution.end_turn_runs!/2`), and settles
  their charges and the runs' own reservations
  (`settle_reservations!/2`); the answered turn carries them as
  `settled`, for the caller to announce and stop after the commit. It
  closes the turn's open step questions too (`Arca.Questions.close_turn!/2`),
  which the answered turn carries as `closed_questions`, for the caller
  to announce after the commit, and as `line` the row `:line` wrote and
  as `report` the report's row an error of a workspace thread's own turn
  handed no line wrote in that thread, each or nil, for the caller to
  tell its viewers: the end of such a turn is said once, by its line or
  by its report.
  """
  @spec finish(Prima.Actor.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def finish(actor, turn_id, status, attrs \\ %{})

  def finish(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, status, attrs)
      when is_binary(athanor_id) and athanor_id != "" and status in @terminal do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.finish", fn ->
      with_seq_retry(fn ->
        Arca.Repo.locking_transaction(fn ->
          turn = own!(athanor_id, turn_id, attrs)
          if turn.status in @terminal, do: Arca.Repo.rollback(:already_finished)
          work_lock!(actor, turn)
          _grant = standing!(actor, turn, attrs, required_for(status))

          if status == "completed" and steer_rows(athanor_id, turn) != [],
            do: Arca.Repo.rollback(:steer_pending)

          if status == "completed" and calls_pending?(athanor_id, turn),
            do: Arca.Repo.rollback(:call_pending)

          {ended, settled, closed, told} = ended!(actor, turn, status, attrs, :reply)

          if on = Map.get(attrs, :behind),
            do: left!(thread!(athanor_id, turn.thread_id), on, turn.id)

          [%{settled: settled}] =
            settle_reservations!(Prima.Actor.in_athanor(actor.instance, athanor_id), [
              %{turn_id: turn.id, settled: settled}
            ])

          ended
          |> Arca.Data.project()
          |> Map.merge(%{
            settled: settled,
            closed_questions: closed,
            line: told.line,
            report: told.report,
            ended_questions: told.asked
          })
        end)
      end)
    end)
    |> Arca.Data.project()
  end

  def finish(%Prima.Actor{}, _turn_id, _status, _attrs), do: {:error, :no_athanor}

  # The one terminal write of a turn whose row the caller's transaction has
  # taken and whose standing it judged: the turn's open runs ended
  # (`Arca.Execution.end_turn_runs!/2`), its waits on its person ended
  # (`waits_ended!/3`), the turn ended, its reply recorded
  # (`:reply`; `:silent` when the room it would answer is going), and the
  # thread's claim given up before the commit, so the thread is free the
  # moment the end is visible. Answers the ended turn, the runs ended,
  # whose charges and own reservations the caller settles after its last
  # end (`settle_reservations!/2`), the step questions closed, for the
  # caller to announce after the commit, and the rows the end wrote in the
  # turn's thread: the line its ender handed it (`end_line!/3`) and the
  # report's row a workspace thread's error wrote there
  # (`ended_work!/6`), each or nil.
  # arca:db-raise-ok inside the caller's transaction
  defp ended!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Turn{} = turn,
         status,
         attrs,
         reply
       )
       when reply in [:reply, :silent] do
    ended_by!(status, Map.get(attrs, :ended_by))
    ended_at = DateTime.utc_now()

    in_athanor = Prima.Actor.in_athanor(actor.instance, athanor_id)
    settled = Arca.Execution.end_turn_runs!(in_athanor, turn.id)
    {closed, asked} = waits_ended!(actor, turn, "ended")
    line = end_line!(actor, turn, Map.get(attrs, :line))

    {1, _} =
      from(t in Turn,
        where: t.athanor_id == ^athanor_id and t.id == ^turn.id and t.status in ^@open
      )
      |> Arca.Repo.update_all(
        set: [
          status: status,
          error: Map.get(attrs, :error),
          ended_at: ended_at,
          paused_at: nil
        ]
      )

    if reply == :reply,
      do:
        replied!(
          actor,
          turn,
          reply_outcome(status),
          ended_at,
          final_text(athanor_id, turn, status, attrs)
        )

    reported = ended_work!(actor, turn, status, attrs, reply, line)

    Arca.ThreadStorage.release_all!(
      Prima.Actor.in_athanor(actor.instance, athanor_id),
      turn.thread_id,
      turn.id
    )

    {turn!(athanor_id, turn.id), settled, closed, %{line: line, report: reported, asked: asked}}
  end

  # The line its ender hands a turn's end (`finish/4`'s `:line`), written
  # in the turn's thread in the end's own transaction, so a line and its
  # end never come apart: the loop's sentence of a failure, or the aborted
  # mark of a turn the runner gave up or a crash ended. Answers the row,
  # or nil when the end was handed none.
  # arca:db-raise-ok inside the caller's transaction
  defp end_line!(_actor, _turn, nil), do: nil

  defp end_line!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Turn{} = turn,
         %{kind: kind, content: content} = line
       )
       when kind in ["system", "turn_aborted"] and is_binary(content) do
    Arca.ThreadStorage.insert_message!(actor, thread!(athanor_id, turn.thread_id), %{
      author: Message.system_author(),
      sent_by: turn.agent,
      kind: kind,
      content: content,
      payload: Map.get(line, :payload),
      turn_id: turn.id
    })
  end

  # Who cancelled a turn is named on a cancel only (`finish/4`).
  # arca:db-raise-ok inside the caller's transaction
  defp ended_by!(_status, nil), do: :ok
  defp ended_by!("cancelled", by) when by in @ended_by, do: :ok
  defp ended_by!(_status, _by), do: Arca.Repo.rollback(:illegal_transition)

  @doc """
  Cancel every open turn of `thread_id` — accepted, running and paused
  alike — inside the caller's locking transaction, the way a
  retire ends them. Every open turn's row is taken first, before anything
  of the thread, the order the turn's own writers take them in, so a
  completion that holds its turn is waited on and its turn, ended by
  then, is left as it ended. Each taken turn's fence is raised, so no
  holder writes past it, its dispatched steps cancel-marked and settled
  by `Prima.TurnStep.unresolved/1`, its proposed ones skipped, and the
  turn ended `cancelled` with `attrs[:error]` by the one terminal write,
  its reply recorded (`:reply`) or not
  (`:silent`, for a room that is going), or, for `{:silent_to, ids}`,
  recorded when the thread that asked the turn is none of `ids`, the
  threads going with it. `attrs` carry the turn's standing as
  `finish/4` takes it for a cancel, `:ended_by` as `finish/4` takes it, and
  `:only`, when given, the ids of the open turns to cancel, the others
  left as they are.

  Answers each cancelled turn with the steps that were dispatched: what
  its holder's runtime cancels after the commit — the loop, an
  in-process handler, a run (`Aqua.Loop.abort_ended/4`) — the runs
  its end ended (`finish/4`'s `settled`), which Opus stops after the
  commit, and the step questions it closed (`finish/4`'s
  `closed_questions`), announced after the commit, with its athanor. Their charges and the turns' reservations
  are left to the caller, which settles them once, after the last turn
  it ends (`settle_reservations!/2`), and answers what that puts beside
  each.
  """
  @spec cancel_open!(
          Prima.Actor.t(),
          String.t(),
          map(),
          :reply | :silent | {:silent_to, [String.t()]}
        ) :: [
          %{
            turn_id: String.t(),
            thread_id: String.t(),
            athanor_id: String.t(),
            steps: [map()],
            settled: [map()],
            closed_questions: [Arca.Questions.closed()]
          }
        ]
  # arca:db-raise-ok a step inside the caller's transaction; a raise rolls it back.
  def cancel_open!(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, attrs, reply)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Arca.Repo.Errors.bound!(actor)

    reason = Map.get(attrs, :error, "cancelled")
    now = DateTime.utc_now()

    taken =
      hold_turns!(
        actor,
        from(t in Turn, where: t.thread_id == ^thread_id, where: t.status in ^@open)
        |> only(Map.get(attrs, :only))
      )

    if taken != [], do: work_lock!(actor, thread_id)

    if taken != [] do
      from(t in Turn, where: t.athanor_id == ^athanor_id and t.id in ^taken)
      |> Arca.Repo.update_all(inc: [fence: 1])
    end

    Enum.map(taken, fn turn_id ->
      turn = turn!(athanor_id, turn_id)

      dispatched =
        Arca.Repo.all(
          from(s in TurnStep,
            where: s.athanor_id == ^athanor_id and s.turn_id == ^turn_id,
            where: s.dispatch_state == "dispatched"
          )
        )

      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.turn_id == ^turn_id,
        where: s.dispatch_state == "dispatched" and is_nil(s.cancel_requested_at)
      )
      |> Arca.Repo.update_all(set: [cancel_requested_at: now])

      Enum.each(dispatched, &settle_unresolved!(actor, athanor_id, turn, &1, reason))
      _skipped = skip_proposed!(actor, athanor_id, turn, reason)
      turn = turn!(athanor_id, turn_id)
      _grant = standing!(actor, turn, attrs, required_for("cancelled"))

      {_ended, settled, closed, told} =
        ended!(actor, turn, "cancelled", attrs, reply_to(reply, turn))

      %{
        turn_id: turn_id,
        thread_id: thread_id,
        athanor_id: athanor_id,
        steps:
          Enum.map(dispatched, &Map.take(&1, [:id, :generation, :kind, :child_execution_id])),
        settled: settled,
        closed_questions: closed,
        ended_questions: told.asked
      }
    end)
  end

  def cancel_open!(%Prima.Actor{}, _thread_id, _attrs, _reply),
    do: Arca.QueryHelpers.no_athanor!("Arca.TurnStorage.cancel_open!/4")

  @doc """
  Settle, inside the caller's transaction, what the turns `ended` owe the
  reservations, once, after the last turn the transaction ends (`finish/4`,
  or each `cancel_open!/4` of a write): every charge the runs they ended
  hold given back and each of those runs' own reservation closed, each
  run a turn admits being a root, every charge row before any reservation
  and each reservation written once, by id
  (`Arca.BudgetReservations.settle!/3`), so a write that ends several
  turns holds no turn's reservation while it takes another's rows
  (`Arca.Execution.settle_descendants!/2` states the order). `ended` are
  the turns as `cancel_open!/4` answers them, each with `:turn_id` and
  `:settled`; answers them with `:charges`, what was given back, beside
  each run ended.
  """
  @spec settle_reservations!(Prima.Actor.t(), [map()]) :: [map()]
  # arca:db-raise-ok inside the caller's transaction
  def settle_reservations!(%Prima.Actor{athanor_id: athanor_id} = actor, ended)
      when is_binary(athanor_id) and athanor_id != "" and is_list(ended) do
    Arca.Repo.Errors.bound!(actor)

    runs = for %{settled: settled} <- ended, run <- settled, do: run
    roots = for %{parent_execution_id: nil, id: id} <- runs, do: id
    given = Arca.BudgetReservations.settle!(actor, Enum.map(runs, & &1.id), roots)
    Enum.map(ended, &%{&1 | settled: Arca.Execution.charged(&1.settled, given)})
  end

  def settle_reservations!(%Prima.Actor{}, _ended),
    do: Arca.QueryHelpers.no_athanor!("Arca.TurnStorage.settle_reservations!/2")

  # Whether a cancelled turn answers its asker: a turn asked from a thread
  # that is going is answered by nobody.
  defp reply_to({:silent_to, going}, %Turn{asking_thread_id: asker})
       when is_binary(asker),
       do: if(asker in going, do: :silent, else: :reply)

  defp reply_to({:silent_to, _going}, %Turn{}), do: :silent
  defp reply_to(reply, %Turn{}), do: reply

  defp only_steps(query, nil), do: query
  defp only_steps(query, ids) when is_list(ids), do: where(query, [s], s.id in ^ids)

  defp only(query, nil), do: query
  defp only(query, ids) when is_list(ids), do: from(t in query, where: t.id in ^ids)

  @doc """
  Take over a turn another runner lost. `attrs`: `:fence` (the one the
  caller read) and the turn's standing (required, verified). The turn's
  fence is compared and renewed first, then the thread's claim is taken —
  never from a live holder, which is `{:error, :held_elsewhere}` — and the
  turn is `running` again under this server, `recovery_attempts`
  counted. The claim and
  the count are the one transaction, so a runner that did not take the
  claim cannot spend a recovery. The questions its program's session
  asked end with that session, and the turn answered names the rows that
  moved (`ended_questions`). Refused
  `{:error, :recovery_exhausted}` once the turn's stored limit is spent
  and `{:error, :not_open}` for a turn that is over.
  """
  @spec takeover(Prima.Actor.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def takeover(actor, turn_id, attrs \\ %{})

  def takeover(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" do
    with :ok <- Arca.ControlPlane.claimable(actor.instance) do
      Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.takeover", fn ->
        Arca.Repo.locking_transaction(fn ->
          turn = take!(athanor_id, turn_id, attrs)
          if turn.status not in @held, do: Arca.Repo.rollback(:not_open)
          work_lock!(actor, turn)
          spend_recovery!(turn)
          # The runner that held it, and its program's session, are gone with
          # every question that session asked.
          ended = questions_ended!(actor, turn, "stopped")
          _grant = standing!(actor, turn, attrs, :required)

          thread = thread!(athanor_id, turn.thread_id)
          if thread.retired_at, do: Arca.Repo.rollback(:thread_retired)

          Arca.ThreadStorage.take_claim!(
            Prima.Actor.in_athanor(actor.instance, athanor_id),
            thread.id,
            turn_id
          )

          {1, _} =
            from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn_id)
            |> Arca.Repo.update_all(
              set: [
                status: "running",
                paused_at: nil,
                runner_id: Arca.ControlPlane.claimant!(actor.instance, nil),
                recovery_attempts: turn.recovery_attempts + 1
              ]
            )

          # A paused turn taken over runs again: its room's state is asked.
          settled!(actor, turn.thread_id)
          athanor_id |> turn!(turn_id) |> Map.put(:ended_questions, ended)
        end)
      end)
      |> Arca.Data.project()
    end
  end

  def takeover(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  @doc """
  Raise the fence of the turn and mark every step it has dispatched
  cancel-requested, before the loop is stopped: a
  later write from an old fence and a later admission of those steps are
  refused. `attrs`: `:fence`, the one the caller read, and the turn's
  standing, on its stamp alone (the moduledoc's "The turn's standing").
  Answers the turn with its new fence.
  """
  @spec supersede(Prima.Actor.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def supersede(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.supersede", fn ->
      Arca.Repo.locking_transaction(fn ->
        turn = take!(athanor_id, turn_id, attrs)
        if turn.status not in @open, do: Arca.Repo.rollback(:not_open)
        _grant = standing!(actor, turn, attrs, :if_stamped)
        now = DateTime.utc_now()

        from(s in TurnStep,
          where: s.athanor_id == ^athanor_id and s.turn_id == ^turn_id,
          where: s.dispatch_state == "dispatched" and is_nil(s.cancel_requested_at)
        )
        |> Arca.Repo.update_all(set: [cancel_requested_at: now])

        turn!(athanor_id, turn_id)
      end)
    end)
    |> Arca.Data.project()
  end

  def supersede(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  @aborted_content "a call's outcome is unknown; tools may have partially executed"

  @doc """
  Stop a running turn on a call whose outcome is unknown, in one
  transaction: the step `:step_id` at `:generation` is marked `uncertain`
  with `:reason`; every other dispatched step is cancel-marked, so a
  sibling not yet admitted cannot admit; every proposed step is skipped;
  a `turn_aborted` row is appended whose payload `covers` names every
  step that was dispatched or uncertain at that moment; the turn is
  `paused` and its boundary moved to that row. `:fence` is required, and
  the turn's standing on its stamp alone (the moduledoc's "The turn's
  standing"). A paused turn waits on nothing of its person's but their next
  line, so its waits end as at its end: its open step questions are closed
  (`closed_questions`, for the caller to announce after the commit) and
  its program's are stopped with their session (`ended_questions`, their
  rows). Answers these with the turn and the aborted row.
  """
  @spec pause_uncertain(Prima.Actor.t(), String.t(), map()) ::
          {:ok,
           %{
             turn: map(),
             aborted: map(),
             closed_questions: [Arca.Questions.closed()],
             ended_questions: [map()]
           }}
          | {:error, term()}
  def pause_uncertain(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.pause_uncertain", fn ->
      with_seq_retry(fn ->
        Arca.Repo.locking_transaction(fn ->
          turn = own!(athanor_id, turn_id, attrs)
          work_lock!(actor, turn)
          _grant = standing!(actor, turn, attrs, :if_stamped)
          now = DateTime.utc_now()
          step = step!(athanor_id, Map.fetch!(attrs, :step_id))
          if step.turn_id != turn.id, do: Arca.Repo.rollback(:step_not_found)

          mark_uncertain!(
            athanor_id,
            step,
            Map.fetch!(attrs, :generation),
            Map.get(attrs, :reason)
          )

          if turn.status != "running", do: Arca.Repo.rollback(:not_open)
          content = Map.get(attrs, :content, @aborted_content)
          cancel_dispatched!(athanor_id, turn, step.id, now)
          _skipped = skip_proposed!(actor, athanor_id, turn, content)
          aborted = aborted_row!(actor, athanor_id, turn, content)
          {closed, asked} = waits_ended!(actor, turn, "stopped")

          {1, _} =
            from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn_id)
            |> Arca.Repo.update_all(
              set: [status: "paused", paused_at: now, window_upto_seq: aborted.seq]
            )

          settled!(actor, turn.thread_id)
          note_job!(actor, turn.thread_id)

          %{
            turn: turn!(athanor_id, turn_id),
            aborted: aborted,
            closed_questions: closed,
            ended_questions: asked
          }
        end)
      end)
    end)
    |> Arca.Data.project()
  end

  def pause_uncertain(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  @doc """
  A running turn a dead runner left holding an unacknowledged
  uncertainty is set down as `paused`, resumable, under this server and
  without counting a recovery; every dispatched step is settled by
  `TurnStep.unresolved/1`, every proposed step skipped, and — when an
  `uncertain` step is not yet covered — a covering `turn_aborted` row
  appended and the boundary moved to it. `attrs`: `:fence` (the one the
  caller read), the turn's standing (required, verified), `:content`.
  Its waits on its person end as `pause_uncertain/3`'s do. Answers the
  turn, with what was closed (`closed_questions`) and the rows moved
  (`ended_questions`).
  """
  @spec pause_recovered(Prima.Actor.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def pause_recovered(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    with :ok <- Arca.ControlPlane.claimable(actor.instance) do
      Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.pause_recovered", fn ->
        with_seq_retry(fn ->
          Arca.Repo.locking_transaction(fn ->
            turn = take!(athanor_id, turn_id, attrs)
            if turn.status != "running", do: Arca.Repo.rollback(:not_running)
            work_lock!(actor, turn)
            _grant = standing!(actor, turn, attrs, :required)

            # Setting a turn down is recovery, so it is admitted by the same
            # row: never from a live holder, and in this transaction.
            thread = thread!(athanor_id, turn.thread_id)
            if thread.retired_at, do: Arca.Repo.rollback(:thread_retired)

            Arca.ThreadStorage.take_claim!(
              Prima.Actor.in_athanor(actor.instance, athanor_id),
              thread.id,
              turn_id
            )

            now = DateTime.utc_now()
            content = Map.get(attrs, :content, @aborted_content)

            Arca.Repo.all(
              from(s in TurnStep,
                where: s.athanor_id == ^athanor_id and s.turn_id == ^turn_id,
                where: s.dispatch_state == "dispatched"
              )
            )
            |> Enum.each(&settle_unresolved!(actor, athanor_id, turn, &1, content))

            _skipped = skip_proposed!(actor, athanor_id, turn, content)

            window =
              if uncovered_uncertain(athanor_id, turn) != [],
                do: aborted_row!(actor, athanor_id, turn, content).seq,
                else: turn.window_upto_seq

            {closed, asked} = waits_ended!(actor, turn, "stopped")

            {1, _} =
              from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn_id)
              |> Arca.Repo.update_all(
                set: [
                  status: "paused",
                  runner_id: Arca.ControlPlane.claimant!(actor.instance, nil),
                  paused_at: now,
                  window_upto_seq: window
                ]
              )

            settled!(actor, turn.thread_id)
            note_job!(actor, turn.thread_id)

            athanor_id
            |> turn!(turn_id)
            |> Map.merge(%{closed_questions: closed, ended_questions: asked})
          end)
        end)
      end)
      |> Arca.Data.project()
    end
  end

  def pause_recovered(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  @doc """
  Whether the turn holds an uncertainty nobody has acknowledged: an
  `uncertain` step no `turn_aborted` row covers, or a covering row with
  no later row from the turn's sender. A covered, acknowledged
  uncertainty is a restricted continuation, not an open episode.
  """
  @spec unacknowledged_episode?(Prima.Actor.t(), String.t()) :: boolean() | {:error, term()}
  def unacknowledged_episode?(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.unacknowledged_episode?", fn ->
      turn = turn!(athanor_id, turn_id)

      uncovered_uncertain(athanor_id, turn) != [] or
        Enum.any?(covering_rows(athanor_id, turn), fn row ->
          not Arca.Repo.exists?(
            from(m in Message,
              where: m.athanor_id == ^athanor_id and m.turn_id == ^turn.id,
              where: m.sent_by == ^turn.sent_by and m.seq > ^row.seq
            )
          )
        end)
    end)
    |> Arca.Data.project()
  end

  def unacknowledged_episode?(%Prima.Actor{}, _turn_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.TurnStorage.unacknowledged_episode?/2")

  @doc "Whether any step of the turn is `uncertain`: the continuation runs replay-safe reads only."
  @spec restricted?(Prima.Actor.t(), String.t()) :: boolean() | {:error, term()}
  def restricted?(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.restricted?", fn ->
      Arca.Repo.exists?(
        from(s in TurnStep,
          where: s.athanor_id == ^athanor_id and s.turn_id == ^turn_id,
          where: s.dispatch_state == "uncertain"
        )
      )
    end)
    |> Arca.Data.project()
  end

  def restricted?(%Prima.Actor{}, _turn_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.TurnStorage.restricted?/2")

  # arca:db-raise-ok inside the caller's transaction
  defp cancel_dispatched!(athanor_id, %Turn{} = turn, except_step_id, now) do
    from(s in TurnStep,
      where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
      where: s.dispatch_state == "dispatched" and is_nil(s.cancel_requested_at),
      where: s.id != ^except_step_id
    )
    |> Arca.Repo.update_all(set: [cancel_requested_at: now])
  end

  # The covering aborted row: every step dispatched or uncertain now,
  # with `said`, what the row says beside them of who ended the turn.
  # arca:db-raise-ok inside the caller's transaction
  defp aborted_row!(actor, athanor_id, %Turn{} = turn, content, said \\ %{}) do
    covers =
      Arca.Repo.all(
        from(s in TurnStep,
          where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
          where: s.dispatch_state in ["dispatched", "uncertain"],
          order_by: [asc: s.seq],
          select: %{"step_id" => s.id, "generation" => s.generation}
        )
      )

    thread = thread!(athanor_id, turn.thread_id)

    Arca.ThreadStorage.insert_message!(actor, thread, %{
      author: Message.system_author(),
      sent_by: turn.agent,
      kind: "turn_aborted",
      content: content,
      payload: Map.put(said, "covers", covers),
      turn_id: turn.id
    })
  end

  defp covering_rows(athanor_id, %Turn{} = turn) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.turn_id == ^turn.id,
      where: m.kind == "turn_aborted",
      order_by: [asc: m.seq]
    )
    |> Arca.Repo.all()
    |> Enum.map(fn row ->
      covers =
        row
        |> Arca.ThreadStorage.payload()
        |> Map.get("covers", [])
        |> Enum.map(&{&1["step_id"], &1["generation"]})

      %{seq: row.seq, covers: covers}
    end)
    |> Enum.reject(&(&1.covers == []))
  end

  defp uncovered_uncertain(athanor_id, %Turn{} = turn) do
    covered =
      athanor_id
      |> covering_rows(turn)
      |> Enum.flat_map(& &1.covers)
      |> MapSet.new()

    from(s in TurnStep,
      where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
      where: s.dispatch_state == "uncertain",
      select: {s.id, s.generation}
    )
    |> Arca.Repo.all()
    |> Enum.reject(&MapSet.member?(covered, &1))
  end

  # ---------------------------------------------------------------------------
  # Steps
  # ---------------------------------------------------------------------------

  @doc """
  Record one step of a turn at the next `seq`. `attrs`: `:kind`,
  `:purpose` (default `chat`), `:tool`, `:action`, `:idempotency_key`, `:authority_digest`,
  `:request_digest`, `:recovery`, `:excluded` (a list), `:message_id`,
  `:child_execution_id`, `:dispatch_state`
  (`Prima.TurnState.opening_states/0`, default `proposed`), `:fence`,
  and the read threads the step opens with: `:threads` (thread ids) and
  `:threads_from` (the ids of the athanor's turns whose words the rows
  the step sends carry, each turn's read threads joined as it stands; a
  turn not found adds nothing), and `:call`:
  the row the step carries its call in (`:kind`, `:content`, `:payload`,
  `:client_id`), written in the same transaction as a row of the turn's
  thread with the turn's agent as its sender, and named by the step's
  `message_id` (a page's call the host proposes, `page_call`). A step is
  recorded on a running turn only; any other state or turn is
  `{:error, :illegal_transition}`. A step named by a page's call whose
  request ended (`end_call/4`) is `{:error, :call_ended}`.
  """
  @spec put_step(Prima.Actor.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def put_step(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.put_step", fn ->
      Arca.Repo.locking_transaction(fn ->
        turn = own!(athanor_id, turn_id, attrs)
        if turn.status != "running", do: Arca.Repo.rollback(:illegal_transition)

        if Map.get(attrs, :dispatch_state, "proposed") not in Prima.TurnState.opening_states(),
          do: Arca.Repo.rollback(:illegal_transition)

        if ended_call?(athanor_id, attrs), do: Arca.Repo.rollback(:call_ended)

        turn = join_threads!(athanor_id, turn, opened_threads!(athanor_id, attrs))
        step = insert_step!(athanor_id, turn, carried!(actor, athanor_id, turn, attrs))
        :ok = consumed!(athanor_id, turn, step)
        step
      end)
    end)
    |> Arca.Data.project()
  end

  def put_step(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  # Whether the row a step is named by is a page's call whose request
  # ended, read under the turn's lock `end_call/4` takes too.
  # arca:db-raise-ok inside the caller's transaction
  defp ended_call?(athanor_id, %{message_id: id}) when is_binary(id) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.id == ^id,
      where: m.kind == "page_call" and not is_nil(m.resolved_at)
    )
    |> Arca.Repo.exists?()
  end

  defp ended_call?(_athanor_id, _attrs), do: false

  # The row a step's call is carried in, when the step brings its own.
  # arca:db-raise-ok inside the caller's transaction
  defp carried!(actor, athanor_id, %Turn{} = turn, %{call: %{} = call} = attrs) do
    row = call_row!(actor, athanor_id, turn, call)
    attrs |> Map.delete(:call) |> Map.put(:message_id, row.id)
  end

  defp carried!(_actor, _athanor_id, _turn, attrs), do: attrs

  # arca:db-raise-ok inside the caller's transaction
  defp call_row!(actor, athanor_id, %Turn{} = turn, call) do
    Arca.ThreadStorage.insert_message!(actor, thread!(athanor_id, turn.thread_id), %{
      author: Message.agent_author(),
      sent_by: turn.agent,
      kind: Map.fetch!(call, :kind),
      content: Map.get(call, :content, ""),
      payload: Map.get(call, :payload),
      client_id: Map.get(call, :client_id),
      turn_id: turn.id
    })
  end

  @doc """
  Flip a proposed step to `dispatched` in its own commit, verified under
  the turn's standing (the moduledoc's "The turn's standing", required).
  Answers the step, or `{:error, :not_proposed}` when it was not proposed
  (dispatched already, closed, or cancel-requested).
  """
  @spec dispatch_step(Prima.Actor.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def dispatch_step(actor, step_id, attrs \\ %{})

  def dispatch_step(%Prima.Actor{athanor_id: athanor_id} = actor, step_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.dispatch_step", fn ->
      Arca.Repo.locking_transaction(fn ->
        turn = own_step!(athanor_id, step_id, attrs)
        _grant = standing!(actor, turn, attrs, :required)

        {count, _} =
          from(s in TurnStep,
            where: s.athanor_id == ^athanor_id and s.id == ^step_id,
            where: s.dispatch_state == "proposed" and is_nil(s.cancel_requested_at)
          )
          |> Arca.Repo.update_all(
            set: [dispatch_state: "dispatched", started_at: DateTime.utc_now()]
          )

        if count != 1, do: Arca.Repo.rollback(:not_proposed)
        step!(athanor_id, step_id)
      end)
    end)
    |> Arca.Data.project()
  end

  def dispatch_step(%Prima.Actor{}, _step_id, _attrs), do: {:error, :no_athanor}

  @doc """
  Close a step with its result: the `tool_result` row, the step's
  `outcome`, `execution_id` and error, in one transaction, verified under
  the turn's standing (the moduledoc's "The turn's standing", required). `attrs`: `:result` (`%{content, payload}` for the
  row, which names the call it answers, its `tool_call_id` and `name`,
  as the call's row does where the payload gives none, and its `status`
  where it has one, `proposed` for a result that waits on the person;
  omitted for a step that produced none), `:execution_id`, `:error`,
  `:fence`, `:threads`, the ids of the threads whose posts the result
  carries, joined into the turn's read threads in the same transaction
  and recorded on the result row as its payload's `threads`. A step
  closes from `dispatched`, or from `proposed` for `denied` and
  `skipped`.
  """
  @spec close_step(Prima.Actor.t(), String.t(), String.t(), map()) ::
          {:ok, %{step: map(), result: map() | nil}} | {:error, term()}
  def close_step(actor, step_id, outcome, attrs \\ %{})

  def close_step(%Prima.Actor{athanor_id: athanor_id} = actor, step_id, outcome, attrs)
      when is_binary(athanor_id) and athanor_id != "" and outcome in @outcomes do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.close_step", fn ->
      with_seq_retry(fn ->
        Arca.Repo.locking_transaction(fn ->
          turn = own_step!(athanor_id, step_id, attrs)
          _grant = standing!(actor, turn, attrs, :required)
          step = step!(athanor_id, step_id)
          close_step!(actor, athanor_id, turn, step, outcome, attrs)
        end)
      end)
    end)
    |> Arca.Data.project()
  end

  def close_step(%Prima.Actor{}, _step_id, _outcome, _attrs), do: {:error, :no_athanor}

  @doc """
  Forget the brain's session of the turn's thread, which its program
  reported gone (`Aqua.Harness.Program`) or the turn's program row is no longer
  the one it is stored with (`Aqua.Loop`):
  `brain_session` is cleared and `brain_generation` raised in one
  statement, as `Arca.ThreadStorage.forget_sessions/2` forgets a home's,
  and only while the thread is at `:generation`, the one the turn read.
  `attrs`: `:fence` (the turn's) and `:generation`, both required.
  Answers the generation the turn keeps a session under from here: the
  raised one, so the session its next start opens is kept, or the one
  it read when the thread was forgotten meanwhile, under which nothing it
  answers with is kept.

  The program's word speaks for the folder of the row it ran on, the
  turn's `program`. A session stored with
  another row (`brain_progress`'s `row`), its agent's program moved
  since, may still have its transcript there, and is owed its removal
  first, in the same transaction (`Arca.ThreadStorage.owe_forgets!/2`);
  one stored with the turn's own row is absent from its folder, and owes
  nothing.
  """
  @spec forget_session(Prima.Actor.t(), String.t(), map()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def forget_session(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.forget_session", fn ->
      Arca.Repo.locking_transaction(fn ->
        turn = own!(athanor_id, turn_id, attrs)
        generation = Map.get(attrs, :generation)
        if not is_integer(generation), do: Arca.Repo.rollback(:generation_required)
        thread = locked_thread!(athanor_id, turn.thread_id)

        if thread.brain_generation == generation and progress(thread)["row"] != turn.program,
          do: _owed = Arca.ThreadStorage.owe_forgets!(actor, [thread])

        # The comparison is the statement's own, so a forget committed
        # after the turn read the thread still holds.
        {forgotten, _} =
          from(c in Thread,
            where: c.athanor_id == ^athanor_id and c.id == ^turn.thread_id,
            where: c.brain_generation == ^generation
          )
          |> Arca.Repo.update_all(set: [brain_session: nil], inc: [brain_generation: 1])

        generation + forgotten
      end)
    end)
    |> Arca.Data.project()
  end

  def forget_session(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  @doc """
  Mark a dispatched step as `uncertain`: its effect may have happened and
  its result is not known. `attrs`: `:fence` (the turn's, required) and
  `:generation` (the step's, required), so a superseded runner or a stale
  generation marks nothing. Answers `{:error, :not_dispatched}` for a
  step in any other state.
  """
  @spec mark_step_uncertain(Prima.Actor.t(), String.t(), String.t() | nil, map()) ::
          {:ok, map()} | {:error, term()}
  def mark_step_uncertain(%Prima.Actor{athanor_id: athanor_id} = actor, step_id, reason, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.mark_step_uncertain", fn ->
      Arca.Repo.locking_transaction(fn ->
        _turn = own_step!(athanor_id, step_id, attrs)
        step = step!(athanor_id, step_id)
        mark_uncertain!(athanor_id, step, Map.fetch!(attrs, :generation), reason)
        step!(athanor_id, step_id)
      end)
    end)
    |> Arca.Data.project()
  end

  def mark_step_uncertain(%Prima.Actor{}, _step_id, _reason, _attrs), do: {:error, :no_athanor}

  # A dispatched step no runner will answer, by `TurnStep.unresolved/1`.
  # A closed call with no result row reads to the model as an unknown
  # outcome (`Aqua.Loop.Request`).
  # arca:db-raise-ok inside the caller's transaction
  # A delivery to a program brain is no call whose outcome is unknown: it
  # stays dispatched for the attendant to reconcile with what the resumed
  # transcript holds (`reconcile_brain/3`).
  defp settle_unresolved!(_actor, _athanor_id, _turn, %TurnStep{kind: "input"}, _reason), do: :ok

  defp settle_unresolved!(actor, athanor_id, %Turn{} = turn, %TurnStep{} = step, reason) do
    case TurnStep.unresolved(step) do
      :uncertain ->
        mark_uncertain!(athanor_id, step, step.generation, reason)

      :unknown ->
        close_step!(actor, athanor_id, turn, step, "uncertain", %{error: reason})

      _unanswered_or_replay ->
        close_step!(actor, athanor_id, turn, step, "error", %{error: reason})
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp mark_uncertain!(athanor_id, %TurnStep{} = step, generation, reason) do
    {count, _} =
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.id == ^step.id,
        where: s.dispatch_state == "dispatched" and s.generation == ^generation
      )
      |> Arca.Repo.update_all(
        set: [
          dispatch_state: "uncertain",
          outcome: "uncertain",
          error: reason,
          ended_at: DateTime.utc_now()
        ]
      )

    if count != 1, do: Arca.Repo.rollback(:not_dispatched)
    :ok
  end

  @doc """
  Close every unstarted step of a turn as `skipped` with a synthetic
  result; with `attrs[:only]`, the ids of the steps to skip, those of
  them still unstarted and no other. Answers the steps skipped.
  """
  @spec skip_steps(Prima.Actor.t(), String.t(), String.t(), map()) ::
          {:ok, [map()]} | {:error, term()}
  def skip_steps(actor, turn_id, reason, attrs \\ %{})

  def skip_steps(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, reason, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(reason) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.skip_steps", fn ->
      with_seq_retry(fn ->
        Arca.Repo.locking_transaction(fn ->
          turn = own!(athanor_id, turn_id, attrs)
          work_lock!(actor, turn)
          skip_proposed!(actor, athanor_id, turn, reason, Map.get(attrs, :only))
        end)
      end)
    end)
    |> Arca.Data.project()
  end

  def skip_steps(%Prima.Actor{}, _turn_id, _reason, _attrs), do: {:error, :no_athanor}

  @doc """
  The page's call `request` in thread `thread_id` ended unanswered,
  however it ended: its `page_call` row records the end (`resolved_at`),
  and its step, while still proposed, is skipped with `reason`, in one
  transaction under its turn's lock. From
  then on no step of that call is recorded (`put_step/3` refuses
  `{:error, :call_ended}`) and none is dispatched, since none stays
  proposed: whichever of the end, a step's recording and its dispatch
  takes the turn's lock first, the others read what it wrote. The end is
  no transition of the turn, so it holds no fence. Answers the call's
  turn and the steps skipped, or `nil` for a request with no row, a call
  that waits in its runner and is no step yet.
  """
  @spec end_call(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          {:ok, %{turn_id: String.t(), skipped: [map()]} | nil} | {:error, term()}
  def end_call(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, request, reason)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             is_binary(request) and is_binary(reason) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.end_call", fn ->
      with_seq_retry(fn ->
        Arca.Repo.locking_transaction(fn ->
          case call_row(athanor_id, thread_id, request) do
            nil -> nil
            row -> end_call!(actor, athanor_id, row, reason)
          end
        end)
      end)
    end)
    |> Arca.Data.project()
  end

  def end_call(%Prima.Actor{}, _thread_id, _request, _reason), do: {:error, :no_athanor}

  # A page's call's row in its thread, named by its request.
  # arca:db-raise-ok inside the caller's transaction
  defp call_row(athanor_id, thread_id, request) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^thread_id,
      where: m.client_id == ^request and m.kind == "page_call"
    )
    |> Arca.Repo.one()
  end

  # The turn a call's row opened, or the one it is a step of, locked; the
  # row marked ended; its proposed step skipped.
  # arca:db-raise-ok inside the caller's transaction
  defp end_call!(actor, athanor_id, %Message{} = row, reason) do
    turn = locked_turn!(athanor_id, call_turn_id(athanor_id, row))
    work_lock!(actor, turn)

    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.id == ^row.id and is_nil(m.resolved_at)
    )
    |> Arca.Repo.update_all(set: [resolved_at: DateTime.utc_now()])

    proposed =
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
        where: s.message_id == ^row.id and s.dispatch_state == "proposed",
        select: s.id
      )
      |> Arca.Repo.all()

    skipped =
      if proposed == [], do: [], else: skip_proposed!(actor, athanor_id, turn, reason, proposed)

    %{turn_id: turn.id, skipped: skipped}
  end

  defp call_turn_id(athanor_id, %Message{id: id, turn_id: turn_id}) do
    Arca.Repo.one(
      from(t in Turn, where: t.athanor_id == ^athanor_id and t.message_id == ^id, select: t.id)
    ) || turn_id || Arca.Repo.rollback(:turn_not_found)
  end

  # A turn's row, held until the caller's transaction ends, whoever holds
  # the turn.
  # arca:db-raise-ok inside the caller's transaction
  defp locked_turn!(athanor_id, turn_id) do
    from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn_id)
    |> Arca.Repo.one()
    |> case do
      nil -> Arca.Repo.rollback(:turn_not_found)
      turn -> turn
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp skip_proposed!(actor, athanor_id, %Turn{} = turn, reason, only \\ nil) do
    steps =
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
        where: s.dispatch_state == "proposed" and s.kind != "input",
        order_by: [asc: s.seq]
      )
      |> only_steps(only)
      |> Arca.Repo.all()

    Enum.map(steps, fn step ->
      %{step: closed} =
        close_step!(actor, athanor_id, turn, step, "skipped", %{
          result: %{content: reason, payload: %{"skipped" => true}}
        })

      closed
    end)
    |> tap(fn _skipped -> settled!(actor, turn.thread_id) end)
  end

  @doc """
  Rewrite a step's bookkeeping (`:excluded`, `:request_digest`, `:error`,
  `:authority_digest`) under `:fence`, on a turn that is not over
  (`{:error, :not_open}` otherwise). Answers the rows written.
  """
  @spec update_step(Prima.Actor.t(), String.t(), map()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def update_step(%Prima.Actor{athanor_id: athanor_id} = actor, step_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.update_step", fn ->
      sets =
        attrs
        |> Map.take([:excluded, :request_digest, :error, :authority_digest])
        |> Enum.map(fn
          {:excluded, list} -> {:excluded, encode(list)}
          other -> other
        end)

      Arca.Repo.locking_transaction(fn ->
        _ = open!(own_step!(athanor_id, step_id, attrs))

        from(s in TurnStep, where: s.athanor_id == ^athanor_id and s.id == ^step_id)
        |> Arca.Repo.update_all(set: sets)
        |> elem(0)
      end)
    end)
    |> Arca.Data.project()
  end

  def update_step(%Prima.Actor{}, _step_id, _attrs), do: {:error, :no_athanor}

  @doc """
  The step barrier, run inside admission's transaction: bind the child
  execution to its step while the step is dispatched, on this generation,
  not cancel-requested, and the child id is the one the step pre-minted.
  Answers the rows bound — 0 when admission must abort.
  """
  @spec bind_child!(Prima.Actor.t(), String.t(), non_neg_integer(), String.t()) ::
          non_neg_integer()
  # arca:db-raise-ok inside the caller's transaction
  def bind_child!(%Prima.Actor{athanor_id: athanor_id} = actor, step_id, generation, execution_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.bound!(actor)

    {count, _} =
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.id == ^step_id,
        where: s.generation == ^generation and s.dispatch_state == "dispatched",
        where: is_nil(s.cancel_requested_at) and s.child_execution_id == ^execution_id
      )
      |> Arca.Repo.update_all(set: [execution_id: execution_id])

    count
  end

  def bind_child!(%Prima.Actor{}, _step_id, _generation, _execution_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.TurnStorage.bind_child!/4")

  @doc """
  Open the next generation of a step for a replay-safe re-dispatch: the
  old generation is cancel-marked so its late admission is refused, and
  the step returns to `proposed` with `generation + 1` and a fresh child
  execution id. `attrs`: `:child_execution_id`, `:fence`. Only a
  `dispatched` step is opened again (`{:error, :not_dispatched}`
  otherwise), and only one its stored row calls a replay
  (`Prima.TurnStep.unresolved/1`; `{:error, :illegal_transition}`
  otherwise) — the caller's reading of the step decides nothing. Answers
  the step.
  """
  @spec next_generation(Prima.Actor.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def next_generation(%Prima.Actor{athanor_id: athanor_id} = actor, step_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.next_generation", fn ->
      Arca.Repo.locking_transaction(fn ->
        _ = own_step!(athanor_id, step_id, attrs)
        step = step!(athanor_id, step_id)
        if step.dispatch_state != "dispatched", do: Arca.Repo.rollback(:not_dispatched)

        if TurnStep.unresolved(step) != :replay,
          do: Arca.Repo.rollback(:illegal_transition)

        {1, _} =
          from(s in TurnStep, where: s.athanor_id == ^athanor_id and s.id == ^step_id)
          |> Arca.Repo.update_all(
            set: [
              generation: step.generation + 1,
              dispatch_state: "proposed",
              cancel_requested_at: nil,
              child_execution_id: Map.fetch!(attrs, :child_execution_id),
              execution_id: nil,
              started_at: nil
            ]
          )

        step!(athanor_id, step_id)
      end)
    end)
    |> Arca.Data.project()
  end

  def next_generation(%Prima.Actor{}, _step_id, _attrs), do: {:error, :no_athanor}

  # ---------------------------------------------------------------------------
  # Read threads
  # ---------------------------------------------------------------------------

  @doc """
  Join the thread ids `threads` into the turn `turn_id`'s read threads,
  in one locking transaction and only while the caller still holds the
  turn at `attrs[:fence]` (`{:error, :superseded}` otherwise): what a
  model or hand child's read threads bring into its turn before the turn
  uses its answer. The list only grows.
  """
  @spec join_threads(Prima.Actor.t(), String.t(), [String.t()], map()) ::
          :ok | {:error, term()}
  def join_threads(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, threads, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) and
             is_list(threads) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.join_threads", fn ->
      Arca.Repo.locking_transaction(fn ->
        turn = own!(athanor_id, turn_id, attrs)
        _turn = join_threads!(athanor_id, turn, threads!(threads))
        :ok
      end)
      |> case do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  def join_threads(%Prima.Actor{}, _turn_id, _threads, _attrs), do: {:error, :no_athanor}

  @doc """
  Of the posts `ids`, those a program refused: carried by an `input` step
  closed `error`, which is a delivery the driver said it did not write.
  A delivery still dispatched or closed `uncertain` is none, and neither
  is a post whose carrier is a model step, however that step ended.
  """
  @spec refused_posts(Prima.Actor.t(), [String.t()]) :: {:ok, [String.t()]} | {:error, term()}
  def refused_posts(%Prima.Actor{athanor_id: athanor_id} = actor, ids)
      when is_binary(athanor_id) and athanor_id != "" and is_list(ids) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.refused_posts", fn ->
      {:ok,
       Arca.Repo.all(
         from(m in Message,
           join: s in TurnStep,
           on: s.id == m.carried_by and s.athanor_id == m.athanor_id,
           where: m.athanor_id == ^athanor_id and m.id in ^ids,
           where: s.kind == "input" and s.dispatch_state == "closed" and s.outcome == "error",
           select: m.id
         )
       )}
    end)
  end

  def refused_posts(%Prima.Actor{}, _ids), do: {:error, :no_athanor}

  @typedoc """
  What a row says in its owner's grammar (`join_read/3`'s `also:`): the
  threads it names, the read threads copied into it (a report's kept, a
  copied file's), the turns whose words it carries (`from`) and, for an
  opening, the posts it cites and their thread.
  """
  @type said :: %{
          names: [String.t()],
          copies: [String.t()],
          from: [String.t()],
          cites: %{thread: String.t(), posts: [String.t()]} | nil
        }

  @doc """
  The one decision of what a turn reads of the athanor's threads, made and
  recorded before it is read (a request's rows, a program's post and
  context, `thread.search`, `thread.events`): in one locking transaction
  and only while the caller still holds the turn at `attrs[:fence]` and
  the turn is open.

  `attrs[:rows]` are ids alone. The athanor's row is held first, which a
  deletion takes first too, and then each row is read once, as it stands:
  the text handed over, what it depends on and what it cites are that one
  version's, so nothing a deletion removed or blanked, and no source list
  older than its text, is handed over from an earlier reading. What a row
  says of itself is its owner's to read: `attrs[:also]` answers it
  (`t:said/0`) from that row, reading nothing else and writing nothing.

  A row depends on the threads it names, the read threads copied into it,
  those of the turns whose words it is (`from`, and its own turn when
  that turn wrote it: a post written into a turn, a person's among them,
  is not the turn's words, `post?/2`), a reply also on the thread of the
  turn it came from, which is its helper's, and, when it is brought in,
  on its own thread.

    * A row of the turn's own thread, read as its history
      (`attrs[:history?]`), is handed over as it now reads. A deletion
      takes with it the rows that name the deleted workspace thread and
      the summaries made of what it held.
    * A row brought in (a citation, and all a reread or a search answers)
      is handed over only when every thread it depends on stands and
      every turn it came from is still there, as a turn goes only with
      its thread. Of those, `attrs[:most]` are handed over at most, the
      first in order.
    * A citation (`attrs[:cite?]`) is a post (`Arca.ThreadStorage.post?/1`)
      of the thread its opening names, and counts only with an opening
      handed over that quotes it.

  What joins is the threads `attrs[:read]` names, which the turn asked to
  read, and what the rows handed over depend on, each while it stands.
  Only the read threads copied into a row of the turn's own history join
  as stored, standing or not, since those words are the thread's to keep.
  A row not handed over records nothing, and neither does its citation.

  Answers the rows handed over, in their order (`rows`), the posts they
  cite (`cited`), the open turns of the threads asked for and cited, as
  they stood before those threads' posts were read (`open`), the ids of `attrs[:read]` that stood (`threads`), and every
  id the read joined (`read_threads`). A thread deleted before this takes
  its row is not among them; one deleted after finds this turn by its
  read threads, as a deletion finds every turn that read it.
  `{:error, :superseded}` for a caller whose fence moved,
  `{:error, :not_open}` for a turn that ended.
  """
  @spec join_read(Prima.Actor.t(), String.t(), map()) ::
          {:ok,
           %{
             rows: [map()],
             cited: [map()],
             open: [String.t()],
             threads: [String.t()],
             read_threads: [String.t()]
           }}
          | {:error, term()}
  def join_read(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.join_read", fn ->
      Arca.Repo.locking_transaction(fn ->
        turn = own!(athanor_id, turn_id, attrs)

        unless turn.status in Prima.TurnState.open_statuses(),
          do: Arca.Repo.rollback(:not_open)

        also = Map.fetch!(attrs, :also)
        read = threads!(Map.get(attrs, :read, []))
        history? = Map.get(attrs, :history?, false)
        # The athanor's row alone, before any row is read: the threads
        # follow in their one order once the rows say which they are.
        [] = Arca.ThreadStorage.lock_threads!(actor, [])
        # Each thread's open turns are read before its posts are: a turn
        # that ends meanwhile still reads open, so a post it took is never
        # read as not taken.
        open = open_in!(athanor_id, read)

        asked =
          sources!(
            athanor_id,
            for row <- rows_now!(athanor_id, Map.get(attrs, :rows, [])) do
              {row, history? and row.thread_id == turn.thread_id}
            end,
            also
          )

        citing = if Map.get(attrs, :cite?, false), do: Enum.filter(asked, & &1.cites), else: []
        open = open ++ open_in!(athanor_id, Enum.uniq(Enum.map(citing, & &1.cites.thread)))
        quoted = quoted!(athanor_id, citing)
        quotable = quoted |> Map.values() |> Enum.concat() |> Enum.uniq_by(& &1.id)
        citations = sources!(athanor_id, Enum.map(quotable, &{&1, false}), also)
        wanted = Enum.uniq(read ++ Enum.flat_map(asked ++ citations, & &1.depends))

        standing =
          MapSet.new(Arca.ThreadStorage.lock_threads!(actor, wanted), & &1.id)

        handed = asked |> Enum.filter(&handed?(&1, standing)) |> at_most(Map.get(attrs, :most))
        quoting = for %{row: row} <- handed, post <- Map.get(quoted, row.id, []), do: post.id

        cited = Enum.filter(citations, &(&1.row.id in quoting and handed?(&1, standing)))

        needed = read ++ Enum.flat_map(handed ++ cited, & &1.depends)
        stored = for %{held?: true, copies: copies} <- handed, id <- copies, do: id
        joined = Enum.filter(needed, &(&1 in standing)) ++ threads!(stored)
        _turn = join_threads!(athanor_id, turn, joined)

        %{
          rows: Enum.map(handed, & &1.row),
          cited: Enum.map(cited, & &1.row),
          open: Enum.uniq(open),
          threads: Enum.filter(read, &(&1 in standing)),
          read_threads: joined |> Enum.uniq() |> Enum.sort()
        }
      end)
    end)
    |> Arca.Data.project()
  end

  def join_read(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  # Each row as `join_read/3` judges it, all of it from the one version of
  # the row it is given.
  # arca:db-raise-ok inside the caller's transaction
  defp sources!(athanor_id, placed, also) do
    said = for {row, held?} <- placed, do: {row, held?, also.(row)}

    turns =
      said
      |> Enum.flat_map(fn {row, _held?, %{from: from}} -> [row.turn_id | from] end)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.chunk_every(@ids_per_statement)
      |> Enum.flat_map(fn ids ->
        Arca.Repo.all(
          from(t in Turn,
            where: t.athanor_id == ^athanor_id and t.id in ^ids,
            select: {t.id, {t.agent, t.thread_id, t.read_threads}}
          )
        )
      end)
      |> Map.new(fn {id, {agent, thread, read}} ->
        {id, {agent, thread, Arca.ThreadStorage.threads_of(read)}}
      end)

    for {row, held?, says} <- said do
      wrote =
        case turns[row.turn_id] do
          {agent, _thread, read} -> if post?(row, agent), do: [], else: read
          nil -> []
        end

      came = Enum.map(says.from, &turns[&1])
      carried = for {_agent, _thread, read} <- came, id <- read, do: id
      reply? = is_binary(row.reply_to)
      helper = for {_agent, thread, _read} <- came, reply?, do: thread
      own = if held?, do: [], else: [row.thread_id]

      %{
        row: row,
        held?: held?,
        lost?: nil in came,
        copies: says.copies,
        cites: says.cites,
        depends: threads!(own ++ says.names ++ says.copies ++ wrote ++ carried ++ helper)
      }
    end
  end

  defp handed?(%{held?: true}, _standing), do: true
  defp handed?(%{lost?: true}, _standing), do: false
  defp handed?(%{depends: depends}, standing), do: Enum.all?(depends, &(&1 in standing))

  defp at_most(handed, nil), do: handed
  defp at_most(handed, most) when is_integer(most), do: Enum.take(handed, most)

  # By opening id, the posts it cites of the thread it names, as they
  # stand: a person's, an agent's and the server's alike.
  # arca:db-raise-ok inside the caller's transaction
  defp quoted!(athanor_id, sources) do
    citing = for %{row: row, cites: cites} <- sources, do: {row.id, cites}
    ids = citing |> Enum.flat_map(fn {_id, cites} -> cites.posts end) |> Enum.uniq()
    posts = Map.new(rows_now!(athanor_id, ids), &{&1.id, &1})

    Map.new(citing, fn {id, %{thread: thread, posts: cited}} ->
      {id,
       for(
         post_id <- cited,
         %{thread_id: ^thread} = post <- [posts[post_id]],
         Arca.ThreadStorage.post?(post),
         do: post
       )}
    end)
  end

  # The rows of `ids` as they stand, in that order.
  # arca:db-raise-ok inside the caller's transaction
  defp rows_now!(athanor_id, ids) do
    now =
      ids
      |> Enum.chunk_every(@ids_per_statement)
      |> Enum.flat_map(fn ids ->
        Arca.Repo.all(from(m in Message, where: m.athanor_id == ^athanor_id and m.id in ^ids))
      end)
      |> Map.new(&{&1.id, &1})

    for id <- ids, row = now[id], do: row
  end

  # arca:db-raise-ok inside the caller's transaction
  defp open_in!(_athanor_id, []), do: []

  defp open_in!(athanor_id, threads) do
    Arca.Repo.all(
      from(t in Turn,
        where: t.athanor_id == ^athanor_id and t.thread_id in ^threads,
        where: t.status in ^@open,
        select: t.id
      )
    )
  end

  @doc """
  Whether the caller still holds the turn `turn_id`, open, at `fence`,
  asked inside the caller's own transaction and holding the turn's row
  until it ends: `:ok`, `{:error, :superseded}` for a fence that moved and
  `{:error, :not_open}` for a turn that ended. It writes nothing and rolls
  nothing back, so a publication's owner check (`Arca.FencedPublication`'s
  `verify:`) answers with it where the publication commits, taking the
  turn's row first, before the publication's own locks.
  """
  @spec hold(Prima.Actor.t(), String.t(), non_neg_integer()) ::
          :ok | {:error, :superseded | :not_open}
  # arca:db-raise-ok inside the caller's transaction
  def hold(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, fence)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) and
             is_integer(fence) do
    Arca.Repo.Errors.bound!(actor)

    case from(t in Turn,
           where: t.athanor_id == ^athanor_id and t.id == ^turn_id and t.fence == ^fence
         )
         |> Arca.Repo.update_all(set: [fence: fence]) do
      {1, _} ->
        if turn!(athanor_id, turn_id).status in @open, do: :ok, else: {:error, :not_open}

      {0, _} ->
        {:error, :superseded}
    end
  end

  def hold(%Prima.Actor{}, _turn_id, _fence),
    do: Arca.QueryHelpers.no_athanor!("Arca.TurnStorage.hold/3")

  # ---------------------------------------------------------------------------
  # A turn's posts
  # ---------------------------------------------------------------------------

  # The kinds of row a turn's agent writes that are posts of a turn, never
  # its own words: a workspace thread's opening, which Aqua writes from its
  # daily turn, opening a turn of Aqua's in that workspace thread; and a
  # workspace thread's report as earlier releases wrote it on the daily
  # thread, opening a turn of Aqua's or joining the one that ran, which such
  # a row of a turn still open at the update is read as.
  @handed_in ~w(report opening)

  @doc """
  Whether `row`, of a turn whose agent is `agent`, is a post: written into
  the turn rather than by it. Every row a turn writes itself carries its
  agent as `sent_by`, so a row of any other sender is a post, and so is a
  report its agent wrote. What a turn takes in is read by this rule
  alone: what a model step carries (`consumed!/3`), a steer
  (`steer_rows/2`), a program's waiting posts (`brain_posts/2`), the
  projection and a post's place in it (`projection/2`), and a later
  post's files (`Aqua.Loop`).
  """
  @spec post?(map(), String.t()) :: boolean()
  def post?(%{sent_by: sent_by, kind: kind}, agent), do: sent_by != agent or kind in @handed_in

  # `post?/2` as a condition on a query's message.
  defp post(agent), do: dynamic([m], m.sent_by != ^agent or m.kind in ^@handed_in)

  # ---------------------------------------------------------------------------
  # The consumption boundary
  # ---------------------------------------------------------------------------

  @doc """
  Move the turn's boundary past every post attached to it that arrived
  while it worked and no step carried yet, and answer those rows in `seq`
  order: the steer the loop drains before its next model request, which
  its model step carries (`consumed!/3`). A post drained by a round that
  died before its step is drained again by the next, and the boundary
  never moves back: a post older than rows the turn already reads leaves
  them read. A turn that is over drains nothing (`{:error, :not_open}`).
  """
  @spec drain_steer(Prima.Actor.t(), String.t(), map()) :: {:ok, [map()]} | {:error, term()}
  def drain_steer(actor, turn_id, attrs \\ %{})

  def drain_steer(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.drain_steer", fn ->
      Arca.Repo.locking_transaction(fn ->
        turn = open!(own!(athanor_id, turn_id, attrs))
        rows = steer_rows(athanor_id, turn)

        case rows do
          [] ->
            []

          rows ->
            newest = rows |> Enum.map(& &1.seq) |> Enum.max() |> max(turn.window_upto_seq || 0)

            {1, _} =
              from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn_id)
              |> Arca.Repo.update_all(set: [window_upto_seq: newest])

            rows
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def drain_steer(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  @doc """
  Whether a post written into the turn after its opening waits for a step
  to carry it, past the boundary of a turn stopped on an uncertain call
  (`steer_rows/2`).
  """
  @spec steer_pending?(Prima.Actor.t(), String.t()) :: boolean() | {:error, term()}
  def steer_pending?(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.steer_pending?", fn ->
      turn = turn!(athanor_id, turn_id)
      steer_rows(athanor_id, turn) != []
    end)
    |> Arca.Data.project()
  end

  def steer_pending?(%Prima.Actor{}, _turn_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.TurnStorage.steer_pending?/2")

  @doc """
  The rows a turn may read, in the order it reads them: its own rows
  except an undrained steer, plus — behind its boundary — unattached rows
  and the rows of terminal turns of the thread. Rows attached to other
  open turns are never read, nor an opening still waiting for its own
  turn, whose ask is read under that turn's person, origin and
  restrictions alone.

  The order is `seq`'s, but for a post (`post?/2`), which stands where the model step that carried it placed it
  (`carried_by`, `consumed!/3`): right before the first answer, a reply or
  a call, of that step or of a later one of its turn. Every row that step's
  request held reads before it, the results of the calls open when it
  arrived among them, and no answer reads before it that did not read it.
  A post no model step carried yet stands after the rest of its turn, and
  in the turn read here after every row: its next round carries it. The
  server's mark of a restart (`turn_aborted`) stands before the next
  answer, after the results written since, so a call's results follow it.
  A post a program's `input` step carried stays where it arrived. Only
  rows move later, never earlier, so each turn's order is the one its last
  request held, with the newer rows after it.
  """
  @spec projection(Prima.Actor.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def projection(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.projection", fn ->
      turn = turn!(athanor_id, turn_id)
      window = turn.window_upto_seq || 0
      settled = settled_turns(athanor_id, turn.thread_id)

      rows =
        Arca.Repo.all(
          from(m in Message,
            where: m.athanor_id == ^athanor_id and m.thread_id == ^turn.thread_id,
            # The turn's own rows and, once taken in, its posts (`post?/2`);
            # behind the boundary, unattached rows and settled turns' rows.
            where:
              (m.turn_id == ^turn_id and
                 ((m.sent_by == ^turn.agent and m.kind not in ^@handed_in) or m.seq <= ^window or
                    not is_nil(m.carried_by))) or
                (m.seq <= ^window and (is_nil(m.turn_id) or m.turn_id in subquery(settled))),
            where: not (m.kind == "opening" and is_nil(m.turn_id) and is_nil(m.status)),
            order_by: [asc: m.seq]
          )
        )

      {:ok, placed(athanor_id, turn_id, rows)}
    end)
    |> Arca.Data.project()
  end

  def projection(%Prima.Actor{}, _turn_id), do: {:error, :no_athanor}

  # `rows`, in `seq` order, as `projection/2` reads them: each held row (a
  # post, a restart's mark) leaves its place and waits for the first answer
  # of its turn that releases it, for a post an answer of a model step at
  # or after its carrier, for a mark any answer; one its turn never
  # releases follows that turn's last row that waits for nothing, or every
  # row in the turn read (`open`). A row of a settled turn with nothing of
  # its turn after it to wait for keeps its place.
  # arca:db-raise-ok inside the caller's transaction
  defp placed(_athanor_id, _open, []), do: []

  defp placed(athanor_id, open, rows) do
    agents = turn_agents(athanor_id, rows)
    steps = step_seqs(athanor_id, rows, agents)
    indexed = rows |> Enum.map(&{&1, waits(&1, agents, steps)}) |> Enum.with_index()
    last = for {{%{turn_id: id}, nil}, at} <- indexed, is_binary(id), into: %{}, do: {id, at}

    {out, held} =
      Enum.reduce(indexed, {[], %{}}, fn {{row, wait}, at}, {out, held} ->
        case held_from(wait, at, open, last) do
          {turn_id, from} ->
            {out, Map.update(held, turn_id, [{from, row}], &[{from, row} | &1])}

          nil ->
            emit(
              row,
              out,
              held,
              answer(row, agents, steps),
              open != row.turn_id and last[row.turn_id] == at
            )
        end
      end)

    Enum.reverse(
      out,
      held |> Map.values() |> Enum.concat() |> rows_of() |> Enum.sort_by(& &1.seq)
    )
  end

  # `row` read in its place, after the rows waiting in its turn that it
  # releases, and before the rest of them when it is a settled turn's last.
  defp emit(row, out, held, answer, last?) do
    {ready, held} = release(held, row.turn_id, answer)
    out = [row | ready ++ out]

    if last?,
      do: {rows_of(Map.get(held, row.turn_id, [])) ++ out, Map.delete(held, row.turn_id)},
      else: {out, held}
  end

  # A row waits in the turn read, and in a settled turn only while a row of
  # its turn that waits for nothing still follows it.
  defp held_from(nil, _at, _open, _last), do: nil
  defp held_from({open, _from} = wait, _at, open, _last), do: wait

  defp held_from({turn_id, _from} = wait, at, _open, last),
    do: if(Map.get(last, turn_id, -1) > at, do: wait)

  # The rows waiting in `turn_id` that an answer of its model step `at`
  # releases (a program's answer is 0), newest first as `placed/3` keeps
  # them.
  defp release(held, _turn_id, nil), do: {[], held}

  defp release(held, turn_id, at) do
    {ready, waiting} =
      held
      |> Map.get(turn_id, [])
      |> Enum.split_with(fn {from, _row} -> is_integer(from) and from <= at end)

    {rows_of(ready), Map.put(held, turn_id, waiting)}
  end

  defp rows_of(held), do: Enum.map(held, &elem(&1, 1))

  # Whether `row` waits, and from which step on: a post (`post?/2`), from
  # its carrier's seq (`:never` while no model step carried
  # it), and a restart's mark from the first answer; nil for every other
  # row, and for a post a program's `input` step carried.
  defp waits(%{turn_id: nil}, _agents, _steps), do: nil

  defp waits(%{kind: "turn_aborted"} = row, _agents, _steps), do: {row.turn_id, 0}

  defp waits(%{sent_by: sent_by} = row, agents, steps) when is_binary(sent_by) do
    cond do
      not post?(row, agents[row.turn_id]) -> nil
      is_nil(row.carried_by) -> {row.turn_id, :never}
      true -> carrier(row, steps)
    end
  end

  defp waits(_row, _agents, _steps), do: nil

  defp carrier(row, steps) do
    case steps[row.carried_by] do
      {"model", seq} -> {row.turn_id, seq}
      {_input, _seq} -> nil
      nil -> {row.turn_id, :never}
    end
  end

  # The seq of the model step whose answer `row` is, a reply or a call its
  # turn's agent wrote; 0 for one no model step wrote (a program's); nil
  # for any other row.
  defp answer(%{kind: kind, turn_id: turn_id, sent_by: sent_by} = row, agents, steps)
       when kind in ["text", "tool_call"] and is_binary(turn_id) do
    if sent_by == agents[turn_id] do
      case steps[step_id(row)] do
        {"model", seq} -> seq
        _none -> 0
      end
    end
  end

  defp answer(_row, _agents, _steps), do: nil

  defp step_id(%{payload: payload}) when is_binary(payload) do
    case Jason.decode(payload) do
      {:ok, %{"step_id" => id}} when is_binary(id) -> id
      _ -> nil
    end
  end

  defp step_id(_row), do: nil

  # arca:db-raise-ok inside the caller's transaction
  defp turn_agents(athanor_id, rows) do
    ids = for %{turn_id: id} <- rows, is_binary(id), uniq: true, do: id

    from(t in Turn, where: t.athanor_id == ^athanor_id and t.id in ^ids, select: {t.id, t.agent})
    |> Arca.Repo.all()
    |> Map.new()
  end

  # The kind and seq of each step the rows name: the posts' carriers and the
  # model steps whose answers the agents' rows are.
  # arca:db-raise-ok inside the caller's transaction
  defp step_seqs(athanor_id, rows, agents) do
    ids =
      Enum.uniq(
        for(%{carried_by: id} <- rows, is_binary(id), do: id) ++
          for(
            row <- rows,
            row.kind in ["text", "tool_call"],
            row.sent_by == agents[row.turn_id],
            id = step_id(row),
            is_binary(id),
            do: id
          )
      )

    from(s in TurnStep,
      where: s.athanor_id == ^athanor_id and s.id in ^ids,
      select: {s.id, {s.kind, s.seq}}
    )
    |> Arca.Repo.all()
    |> Map.new()
  end

  # ---------------------------------------------------------------------------
  # A program brain's session
  # ---------------------------------------------------------------------------

  # The kinds of row a program brain is delivered as a post: what a person,
  # the server or a crew member writes into a turn.
  @brain_posts ~w(text opening report nudge)
  # The result identities a session's usage is told apart by, the newest
  # kept: a resumed session repeats nothing (T1's probe), so these guard a
  # line handed again within one driver process.
  @counted_results 64

  @doc """
  The idempotency key of the step that admits a turn's harness: the
  engine gives it to the start a harness proposes (`Aqua.Loop`), a
  program's `program.start` of its row among them. An ask of a program
  for CYFR's own `program` tool is keyed apart (`brain_ask_key/2`), so
  the two are never confused.
  """
  @spec admission_key(String.t()) :: String.t()
  def admission_key(turn_id) when is_binary(turn_id), do: "brain:#{turn_id}:start"

  @doc "The idempotency key of the step an ask `ask` of a program brain is recorded as."
  @spec brain_ask_key(String.t(), String.t()) :: String.t()
  def brain_ask_key(turn_id, ask) when is_binary(turn_id) and is_binary(ask),
    do: "brain:#{turn_id}:ask:#{ask}"

  @doc """
  A program brain's session as its thread keeps it: `progress`, the
  thread's `brain_progress` map (`Arca.Schemas.Thread`, `%{}` for none),
  `session` and `generation`, and `now`, the database's clock.
  """
  @spec brain(Prima.Actor.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def brain(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.brain", fn ->
      case Arca.Repo.get_by(Thread, id: thread_id, athanor_id: athanor_id) do
        nil ->
          {:error, :thread_not_found}

        thread ->
          {:ok,
           %{
             progress: progress(thread),
             session: thread.brain_session,
             generation: thread.brain_generation,
             now: Arca.ServerMetaStorage.now!()
           }}
      end
    end)
  end

  def brain(%Prima.Actor{}, _thread_id), do: {:error, :no_athanor}

  @doc """
  What a program goes on with in its thread between two turns, as its runner
  hears it (`Aqua.Runner`): `%{on, turn_id}`, what it has running by its
  driver's words, each thing kept with the turn it first appeared in, a new one
  with `turn_id`; or nil once nothing runs, in which case the thread says
  `line` of what ran, written in the same transaction, a nil answer nothing. The
  turn that leaves something running keeps it with its end (`finish/4`).
  Answers what is kept, the turns of what runs no more, and the line's row or
  nil.
  """
  @spec keep_behind(
          Prima.Actor.t(),
          String.t(),
          %{on: [String.t()], turn_id: String.t()} | nil,
          ([String.t()] -> String.t() | nil)
        ) ::
          {:ok, %{behind: [map()], ended: [String.t()], line: map() | nil}} | {:error, term()}
  def keep_behind(actor, thread_id, standing, line \\ fn _ran -> nil end)

  def keep_behind(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, standing, line)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Arca.Repo.owned(actor.instance, "Arca.TurnStorage.keep_behind", fn ->
      %{on: on, turn_id: turn_id} = standing || %{on: [], turn_id: nil}
      thread = locked_thread!(athanor_id, thread_id)
      {behind, ended} = left!(thread, on, turn_id)
      said = if is_nil(standing), do: line.(Enum.map(ended, & &1["what"]))

      {:ok,
       %{
         behind: behind,
         ended: Enum.map(ended, & &1["turn"]),
         line: said && behind_line!(actor, thread, said)
       }}
    end)
  end

  def keep_behind(%Prima.Actor{}, _thread_id, _standing, _line), do: {:error, :no_athanor}

  # What runs now by the driver's words `on`, kept, and what of it does no more.
  # arca:db-raise-ok inside the caller's transaction
  defp left!(%Thread{} = thread, on, turn_id) do
    {before, progress} = Map.pop(progress(thread), "behind", [])

    {behind, _ended} =
      kept =
      Enum.map_reduce(on, before, fn what, left ->
        case Enum.split_while(left, &(&1["what"] != what)) do
          {_others, []} -> {%{"what" => what, "turn" => turn_id}, left}
          {others, [same | rest]} -> {same, others ++ rest}
        end
      end)

    if behind != before do
      progress = if behind == [], do: progress, else: Map.put(progress, "behind", behind)
      put_progress!(thread.athanor_id, thread.id, progress)
    end

    kept
  end

  # The line is of the agent whose program it was, the thread's last turn's.
  # arca:db-raise-ok inside the caller's transaction
  defp behind_line!(%Prima.Actor{athanor_id: athanor_id} = actor, thread, line) do
    agent =
      Arca.Repo.one!(
        from(t in Turn,
          where: t.athanor_id == ^athanor_id and t.thread_id == ^thread.id,
          order_by: [desc: t.accepted_at, desc: t.id],
          limit: 1,
          select: t.agent
        )
      )

    Arca.ThreadStorage.insert_message!(actor, thread, %{
      author: Message.system_author(),
      sent_by: agent,
      kind: "system",
      content: line
    })
  end

  @doc """
  The threads in which a program has something running between two turns
  (`keep_behind/4`), as `{athanor_id, thread_id}`: of the whole of `instance`,
  for an opening's recovery, system-internal, or of an actor's room `room_id`
  and the crew threads under it. `{:error, :unavailable}` when the database
  cannot answer.
  """
  @spec kept_behind(Prima.Instance.t()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, :unavailable}
  def kept_behind(%Prima.Instance{} = instance) do
    Arca.Repo.Errors.on_file(
      instance,
      "Arca.TurnStorage.kept_behind",
      {:error, :unavailable},
      # arca:unscoped-ok an opening says for every tenant what a program had
      # running when the last one ended; system-internal only.
      fn -> {:ok, Arca.Repo.all(behind_in(Thread))} end
    )
  end

  @spec kept_behind(Prima.Actor.t(), String.t()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def kept_behind(%Prima.Actor{athanor_id: athanor_id} = actor, room_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(room_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.kept_behind", fn ->
      {:ok, Arca.Repo.all(behind_of(athanor_id, room_id))}
    end)
  end

  def kept_behind(%Prima.Actor{}, _room_id), do: {:error, :no_athanor}

  defp behind_of(athanor_id, room_id) do
    room = room_threads(athanor_id, room_id)
    behind_in(from(c in Thread, where: c.athanor_id == ^athanor_id and c.id in subquery(room)))
  end

  # A member of the map: a word of the program's holding the same text has its
  # quotes escaped.
  defp behind_in(threads),
    do:
      from(c in threads,
        where: like(c.brain_progress, ^~s(%"behind":[{%)),
        select: {c.athanor_id, c.id}
      )

  @doc """
  Whether a program may have taken a post of the thread that no completed
  turn answered since: one handed over (an `input` step kept, since one
  certainly not written is taken back, `uncarry/3`) in a turn after the
  last that completed. A session started anew would be given it again.
  """
  @spec brain_unanswered(Prima.Actor.t(), String.t()) :: {:ok, boolean()} | {:error, term()}
  def brain_unanswered(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.brain_unanswered", fn ->
      turns = from(t in Turn, where: t.athanor_id == ^athanor_id and t.thread_id == ^thread_id)

      handed =
        from(s in TurnStep,
          where: s.athanor_id == ^athanor_id and s.kind == "input" and s.action == "post",
          select: s.turn_id
        )

      newest = fn query ->
        Arca.Repo.one(
          from(t in query, order_by: [desc: t.accepted_at], limit: 1, select: t.accepted_at)
        )
      end

      completed = newest.(from(t in turns, where: t.status == "completed"))
      posted = newest.(from(t in turns, where: t.id in subquery(handed)))

      {:ok, posted != nil and (completed == nil or DateTime.compare(posted, completed) == :gt)}
    end)
  end

  def brain_unanswered(%Prima.Actor{}, _thread_id), do: {:error, :no_athanor}

  @doc """
  What the thread's native session was given, derived from its deliveries
  in the session's generation, whatever each carried (a post, a recovery
  prompt or an answer): `seq`, the seq of the row of the first delivery the
  program took (an `input` step closed `ok`) in the newest turn that has
  one, or nil for none, since that delivery carried the thread before it;
  `taken`, the rows after it the program took; and `turns`, every turn the
  session took a delivery in, whose speech is the session's own: another
  turn's, one a model behind a key answered, is not. Nothing else counts as
  given: a delivery refused, uncertain or never sent leaves all three where
  they were. A turn of what the program began by itself (`woke`) took none and
  is the session's own, from the session's first delivery on.
  """
  @spec brain_given(Prima.Actor.t(), String.t()) ::
          {:ok, %{seq: integer() | nil, taken: [String.t()], turns: [String.t()]}}
          | {:error, term()}
  def brain_given(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.brain_given", fn ->
      case Arca.Repo.get_by(Thread, id: thread_id, athanor_id: athanor_id) do
        nil -> {:error, :thread_not_found}
        thread -> {:ok, given(athanor_id, thread)}
      end
    end)
  end

  def brain_given(%Prima.Actor{}, _thread_id), do: {:error, :no_athanor}

  defp given(athanor_id, %Thread{} = thread) do
    taken =
      from(s in TurnStep,
        join: t in Turn,
        on: t.id == s.turn_id and t.athanor_id == s.athanor_id,
        join: m in Message,
        on: m.id == s.message_id and m.athanor_id == s.athanor_id,
        where: s.athanor_id == ^athanor_id and t.thread_id == ^thread.id,
        # A delivery's key names the generation it was carried in (`carry/3`).
        where: s.kind == "input" and like(s.idempotency_key, ^"#{thread.brain_generation}:%"),
        where: s.dispatch_state == "closed" and s.outcome == "ok",
        select: %{turn: t.id, accepted_at: t.accepted_at, seq: m.seq, row: m.id}
      )
      |> Arca.Repo.all()

    case taken do
      [] ->
        %{seq: nil, taken: [], turns: []}

      taken ->
        # The newest turn, as a thread orders its turns (`latest/2`).
        newest = Enum.max_by(taken, &{&1.accepted_at, &1.turn}, &newer?/2).turn
        seq = taken |> Enum.filter(&(&1.turn == newest)) |> Enum.map(& &1.seq) |> Enum.min()

        %{
          seq: seq,
          taken: taken |> Enum.filter(&(&1.seq > seq)) |> Enum.map(& &1.row) |> Enum.uniq(),
          turns: Enum.uniq(Enum.map(taken, & &1.turn) ++ begun_since(thread, taken))
        }
    end
  end

  # The turns of what the thread's program began by itself since the first of
  # `taken`.
  defp begun_since(%Thread{id: thread_id, athanor_id: athanor_id}, taken) do
    since = taken |> Enum.map(& &1.accepted_at) |> Enum.min(DateTime)

    Arca.Repo.all(
      from(m in Message,
        join: t in Turn,
        on: t.id == m.turn_id and t.athanor_id == m.athanor_id,
        where: m.athanor_id == ^athanor_id and m.thread_id == ^thread_id,
        where: m.kind == "woke" and t.accepted_at > ^since,
        select: t.id
      )
    )
  end

  defp newer?({at, id}, {other_at, other_id}) do
    case DateTime.compare(at, other_at) do
      :gt -> true
      :lt -> false
      :eq -> id >= other_id
    end
  end

  @doc """
  Record one delivery to a program brain before its command is written:
  an `input` step, `dispatched`, whose id the command carries, so a
  delivery is attempted once whatever restarts follow. In one transaction
  under the turn's lock (`:fence`), which the round's drain, a step's
  close, the turn's end and a take-over take too, then its thread's:

    * the turn is running, or paused for a `post` or an `answer` of its
      own work (a paused turn's proof is narrow), else `:not_running`;
    * its `program.start` step (`admission_key/1`) was decided allow and
      is not asked to stop (`:not_admitted`), and the thread is at
      `:generation` (`:generation_moved`);
    * nothing was recorded under the delivery's key, the generation, what
      it delivers and the row's id (`:carried`);
    * `:row_id` is what `:deliver` delivers: for `"post"` a post of the
      turn that waits (none carried it, `:not_waiting`), which it marks
      `carried_by` the step; for `"answer"` the result row of an ask of
      the turn that closed (`:not_closed`); for `"notice"`, the recovery
      prompt, a post the turn carried or such a result row (running only).

  What the delivery brings in joined the turn's read threads before it
  was read (`join_read/3`). A post or a notice joins the posts owed an
  answer, and the silence clock runs over the delivery's acknowledgement,
  which the program owes (`brain_progress`). A notice leaves the recovery obligation it answers
  (`reconcile_brain/3`) where it stands until the driver answers for its
  write (`commit_events/3`) or a reconcile settles it; until then its step
  alone keeps another notice of its row from being offered
  (`brain_notices/2`).
  Answers `%{step: step, row: row}`.
  """
  @spec carry(Prima.Actor.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def carry(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.carry", fn ->
      Arca.Repo.locking_transaction(fn ->
        turn = own!(athanor_id, turn_id, attrs)
        deliver = Map.fetch!(attrs, :deliver)
        carrying!(turn, deliver)
        admitted_start!(athanor_id, turn)
        thread = locked_thread!(athanor_id, turn.thread_id)
        generation = Map.fetch!(attrs, :generation)
        if thread.brain_generation != generation, do: Arca.Repo.rollback(:generation_moved)
        row_id = Map.fetch!(attrs, :row_id)
        key = "#{generation}:#{deliver}:#{row_id}"

        if Arca.Repo.exists?(
             from(s in TurnStep,
               where: s.athanor_id == ^athanor_id and s.idempotency_key == ^key,
               where: s.kind == "input"
             )
           ),
           do: Arca.Repo.rollback(:carried)

        row = delivered!(athanor_id, turn, deliver, row_id)

        step =
          insert_step!(athanor_id, turn, %{
            kind: "input",
            purpose: "brain",
            tool: "program",
            action: deliver,
            idempotency_key: key,
            dispatch_state: "dispatched",
            message_id: row.id
          })

        if deliver == "post" do
          {1, _} =
            from(m in Message,
              where: m.athanor_id == ^athanor_id and m.id == ^row.id and is_nil(m.carried_by)
            )
            |> Arca.Repo.update_all(set: [carried_by: step.id])
        end

        progress = progress(thread)
        progress = if deliver == "answer", do: progress, else: owe(progress, step.id)
        progress = clocked(progress, athanor_id, turn, Map.fetch!(attrs, :silence_ms), false)
        :ok = put_progress!(athanor_id, thread.id, progress)
        %{step: step, row: row}
      end)
    end)
    |> Arca.Data.project()
  end

  def carry(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  @doc """
  Take back a delivery `carry/3` recorded whose command was certainly not
  written (the holder refused it before writing): its `input` step goes,
  a post it carried waits again, and it owes no answer; a notice's
  recovery obligation, which it had not taken over, is owed again as it
  stood, a fresh session's context with it. Under the turn's
  lock (`:fence`) and its thread's; a step no longer `dispatched`, or of
  another turn, is `:not_dispatched`.
  """
  @spec uncarry(Prima.Actor.t(), String.t(), map()) :: :ok | {:error, term()}
  def uncarry(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, %{step_id: step_id} = attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.uncarry", fn ->
      Arca.Repo.locking_transaction(fn ->
        turn = own!(athanor_id, turn_id, attrs)
        thread = locked_thread!(athanor_id, turn.thread_id)

        case from(s in TurnStep,
               where: s.athanor_id == ^athanor_id and s.id == ^step_id and s.turn_id == ^turn.id,
               where: s.kind == "input" and s.dispatch_state == "dispatched"
             )
             |> Arca.Repo.delete_all() do
          {1, _} -> :ok
          {0, _} -> Arca.Repo.rollback(:not_dispatched)
        end

        from(m in Message, where: m.athanor_id == ^athanor_id and m.carried_by == ^step_id)
        |> Arca.Repo.update_all(set: [carried_by: nil])

        progress = Map.update(progress(thread), "owed", [], &List.delete(&1, step_id))
        put_progress!(athanor_id, thread.id, progress)
      end)
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, _} = refused -> refused
    end
  end

  def uncarry(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  @doc """
  What a program turn owes its brain next, chosen from one view of its
  rows: the first recovery prompt it owes (`brain_notices/2`), else the
  first result of its asks, else the first post that waits
  (`brain_posts/2`), or `:none`. One read transaction reads a consistent
  snapshot and holds nothing against writers, who may commit meanwhile;
  every row it reads is of the snapshot, so a result and a post that
  commit around the read are both seen or neither is: a post never
  overtakes a result that was owed before it.
  """
  @spec brain_owed(Prima.Actor.t(), String.t()) ::
          {:ok, :none | {:notice | :answer | :post, map()}} | {:error, term()}
  def brain_owed(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.brain_owed", fn ->
      Arca.Repo.read_transaction(fn ->
        turn = shared_turn!(athanor_id, turn_id)
        progress = progress(thread!(athanor_id, turn.thread_id))

        with [] <- {:notice, owed_notices(athanor_id, turn, progress)} |> owed_first(),
             [] <- {:answer, owed_results(athanor_id, turn)} |> owed_first(),
             [] <- {:post, waiting_posts(athanor_id, turn)} |> owed_first() do
          :none
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def brain_owed(%Prima.Actor{}, _turn_id), do: {:error, :no_athanor}

  defp owed_first({_owed, []}), do: []
  defp owed_first({owed, [item | _]}), do: {owed, item}

  # The turn's row, as the read's snapshot has it
  # (`Arca.Repo.read_transaction/1`).
  # arca:db-raise-ok inside the caller's transaction
  defp shared_turn!(athanor_id, turn_id) do
    from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn_id)
    |> Arca.Repo.one()
    |> case do
      nil -> Arca.Repo.rollback(:turn_not_found)
      turn -> turn
    end
  end

  # The results a program turn owes its brain, in order: each ask of the
  # turn that closed with a result row no `input` step carried yet, as
  # `%{step: step, row: row, call: call_row}`.
  # arca:db-raise-ok inside the caller's transaction
  defp owed_results(athanor_id, %Turn{} = turn) do
    carried =
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id and s.kind == "input",
        select: s.message_id
      )

    Arca.Repo.all(
      from(s in TurnStep,
        join: r in Message,
        on: r.id == s.result_message_id and r.athanor_id == s.athanor_id,
        left_join: c in Message,
        on: c.id == s.message_id and c.athanor_id == s.athanor_id,
        where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
        where: s.purpose == "brain" and s.kind != "input",
        where: s.idempotency_key != ^admission_key(turn.id),
        where: s.dispatch_state == "closed",
        where: s.result_message_id not in subquery(carried),
        order_by: [asc: s.seq],
        select: %{step: s, row: r, call: c}
      )
    )
  end

  @doc """
  Reconcile a program turn's deliveries with what a resumed native
  session's transcript holds (`started.held`), before any other recovery
  of the turn runs. In one transaction under the turn's lock (`:fence`,
  running) and its thread's, at `:generation`: of the turn's post and
  notice steps owed an answer or still `dispatched`, each named in
  `:held` was delivered and its answer is not established, and each not
  named is uncertain; a dispatched one closes `ok` or `uncertain`
  accordingly. An answer step still `dispatched` closes `uncertain`: no
  transcript says whether it was taken. What the thread owes from other
  turns' steps is dropped, as those turns are over.

  A held post and an uncertain answer each owe one recovery prompt
  (`brain_notices/2`), and the obligation stays recorded until the
  driver answers for that prompt's write (`commit_events/3`) or a
  reconcile finds the prompt's step recorded, as it may have been
  written: either settles it, and it is never prompted again. Until then
  a held post stays owed an answer, and a reconcile run again answers
  both again. A notice it reports, held or not, and a post not held stay
  owed too, until their turn is over: each ends the turn, and a reconcile
  run again before that end is recorded reports them again, with no
  prompt for them.

  Where a post the turn's person wrote still waits to be handed over
  (`brain_posts/2`), the turn goes on with that post instead, which no
  row anyone else wrote makes it do, a report among them: such a
  notice and such a post are `passed`, owed no longer and never handed
  over again, their steps closed as above, and neither `held` nor
  `absent` names them.
  Answers `%{held: [step], absent: [step], answers: [step], passed: [step]}`.

  With `fresh: true` the session was started anew because its transcript
  is gone, so nothing holds the turn's deliveries: each still
  `dispatched` closes `uncertain`, nothing stays owed, and when the turn
  delivered a post the turn owes one prompt that carries the thread so
  far, recorded as the others are. Answers the same map, every list
  empty.
  """
  @spec reconcile_brain(Prima.Actor.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def reconcile_brain(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.reconcile_brain", fn ->
      Arca.Repo.locking_transaction(fn ->
        turn = own!(athanor_id, turn_id, attrs)
        if turn.status != "running", do: Arca.Repo.rollback(:not_running)
        thread = locked_thread!(athanor_id, turn.thread_id)

        if thread.brain_generation != Map.fetch!(attrs, :generation),
          do: Arca.Repo.rollback(:generation_moved)

        steps =
          Arca.Repo.all(
            from(s in TurnStep,
              where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id and s.kind == "input",
              order_by: [asc: s.seq]
            )
          )

        # A notice recorded may have been written: it settles what it
        # answers, which is never prompted again.
        progress =
          taken_over(
            progress(thread),
            athanor_id,
            for(s <- steps, s.action == "notice", do: s.id)
          )

        # The prompts this turn still owes; other turns' are dropped.
        ids = MapSet.new(steps, & &1.id)
        noticed = Enum.filter(progress["notices"] || [], &MapSet.member?(ids, &1["step"]))

        {reconciled, progress} =
          if Map.get(attrs, :fresh) == true,
            do: started_fresh!(athanor_id, steps, progress),
            else: resumed!(athanor_id, turn, steps, noticed, progress, Map.get(attrs, :held, []))

        :ok = put_progress!(athanor_id, thread.id, progress)
        reconciled
      end)
    end)
    |> Arca.Data.project()
  end

  def reconcile_brain(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  # A resumed transcript's word on the turn's deliveries; each held post
  # and uncertain answer owes a prompt until that prompt's step is
  # recorded. What would end the turn is passed over while a post of its
  # person's own waits.
  # arca:db-raise-ok inside the caller's transaction
  defp resumed!(athanor_id, turn, steps, noticed, progress, held) do
    owed = progress["owed"] || []

    pending =
      Enum.filter(steps, fn s ->
        s.action in ["post", "notice"] and (s.id in owed or s.dispatch_state == "dispatched")
      end)

    {held_steps, absent} = Enum.split_with(pending, &(&1.id in held))
    owes = Enum.map(noticed, & &1["step"])

    answers =
      Enum.filter(steps, fn s ->
        s.action == "answer" and (s.dispatch_state == "dispatched" or s.id in owes)
      end)

    close_inputs!(athanor_id, held_steps, "ok")
    close_inputs!(athanor_id, absent ++ answers, "uncertain")

    ends = absent ++ Enum.filter(held_steps, &(&1.action == "notice"))
    passed = if persons_post_waits?(athanor_id, turn), do: ends, else: []
    passed_ids = Enum.map(passed, & &1.id)
    [pending, held_steps, absent] = Enum.map([pending, held_steps, absent], &(&1 -- passed))
    noticed = Enum.reject(noticed, &(&1["step"] in passed_ids))

    notices =
      Enum.uniq_by(
        noticed ++ for(s <- held_steps ++ answers, s.action != "notice", do: %{"step" => s.id}),
        & &1["step"]
      )

    # Every delivery it reports stays owed: a held post its answer; a
    # notice, held or not, and a post the transcript lacks end the turn
    # (`Aqua.Harness.Program`), so until the turn is over a reconcile run again
    # reports them again, and prompts nothing for them. One passed over is
    # owed no longer.
    progress =
      progress
      |> Map.put("owed", Enum.map(pending, & &1.id))
      |> Map.put("notices", notices)

    {%{held: held_steps, absent: absent, answers: answers, passed: passed}, progress}
  end

  # A session started anew owes the turn one prompt with the thread so
  # far, for the newest post it delivered, and nothing else of before.
  # arca:db-raise-ok inside the caller's transaction
  defp started_fresh!(athanor_id, steps, progress) do
    close_inputs!(athanor_id, steps, "uncertain")

    notices =
      case steps |> Enum.filter(&(&1.action == "post")) |> List.last() do
        nil -> []
        post -> [%{"step" => post.id, "context" => true}]
      end

    {%{held: [], absent: [], answers: [], passed: []},
     progress |> Map.put("owed", []) |> Map.put("notices", notices)}
  end

  # arca:db-raise-ok inside the caller's transaction
  defp close_inputs!(athanor_id, steps, outcome) do
    now = DateTime.utc_now()

    for step <- steps, step.dispatch_state == "dispatched" do
      from(s in TurnStep, where: s.athanor_id == ^athanor_id and s.id == ^step.id)
      |> Arca.Repo.update_all(set: [dispatch_state: "closed", outcome: outcome, ended_at: now])
    end

    :ok
  end

  @doc """
  The recovery prompts a program turn owes, in order (`reconcile_brain/3`):
  each `%{action: "post" | "answer", message_id: row, context?: boolean}`,
  the row it continues (the post, or the result row of the answer) and
  whether it carries the thread so far, for a session started anew.
  """
  @spec brain_notices(Prima.Actor.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def brain_notices(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.brain_notices", fn ->
      turn = turn!(athanor_id, turn_id)
      {:ok, owed_notices(athanor_id, turn, progress(thread!(athanor_id, turn.thread_id)))}
    end)
  end

  def brain_notices(%Prima.Actor{}, _turn_id), do: {:error, :no_athanor}

  # arca:db-raise-ok inside the caller's transaction
  defp owed_notices(athanor_id, %Turn{} = turn, progress) do
    case progress["notices"] || [] do
      [] ->
        []

      noticed ->
        steps =
          Arca.Repo.all(
            from(s in TurnStep,
              where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id and s.kind == "input",
              where: s.id in ^Enum.map(noticed, & &1["step"]) or s.action == "notice"
            )
          )

        # A row a notice was recorded for is offered no second one.
        recorded = for %{action: "notice", message_id: row} <- steps, do: row
        steps = Map.new(steps, &{&1.id, &1})

        for notice <- noticed,
            step = steps[notice["step"]],
            step != nil and step.message_id not in recorded,
            do: %{
              action: step.action,
              message_id: step.message_id,
              context?: notice["context"] == true
            }
    end
  end

  @doc """
  The ids a resuming start names as `pending` (`Opus.Brain.Wire`): the
  turn's post and notice steps owed an answer or still `dispatched`,
  whose delivery its transcript says.
  """
  @spec brain_pending(Prima.Actor.t(), String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def brain_pending(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.brain_pending", fn ->
      turn = turn!(athanor_id, turn_id)
      owed = progress(thread!(athanor_id, turn.thread_id))["owed"] || []

      ids =
        Arca.Repo.all(
          from(s in TurnStep,
            where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id and s.kind == "input",
            where: s.action in ["post", "notice"],
            where: s.id in ^owed or s.dispatch_state == "dispatched",
            order_by: [asc: s.seq],
            select: s.id
          )
        )

      {:ok, ids}
    end)
  end

  def brain_pending(%Prima.Actor{}, _turn_id), do: {:error, :no_athanor}

  # The recovery prompts `notice_ids` take over the obligations they
  # answer (`reconcile_brain/3`), once the driver answered for their write
  # or a reconcile found them recorded: the post or the answer each
  # continues owes it no longer, and the post leaves the posts owed an
  # answer to the prompt.
  # arca:db-raise-ok inside the caller's transaction
  defp taken_over(progress, _athanor_id, []), do: progress

  defp taken_over(progress, athanor_id, notice_ids) do
    ids =
      Arca.Repo.all(
        from(n in TurnStep,
          join: s in TurnStep,
          on:
            s.athanor_id == n.athanor_id and s.turn_id == n.turn_id and
              s.message_id == n.message_id,
          where: n.athanor_id == ^athanor_id and n.id in ^notice_ids,
          where: n.kind == "input" and n.action == "notice",
          where: s.kind == "input" and s.action != "notice",
          select: s.id
        )
      )

    progress
    |> Map.update("notices", [], &Enum.reject(&1, fn notice -> notice["step"] in ids end))
    |> Map.update("owed", [], &(&1 -- ids))
  end

  # A running turn takes any delivery; a paused one only a post or an
  # answer of its own work.
  defp carrying!(%Turn{status: "running"}, _deliver), do: :ok
  defp carrying!(%Turn{status: "paused"}, deliver) when deliver in ["post", "answer"], do: :ok
  defp carrying!(%Turn{}, _deliver), do: Arca.Repo.rollback(:not_running)

  # The turn's `program.start` step, decided allow: dispatched or closed
  # as it ran, and not asked to stop.
  # arca:db-raise-ok inside the caller's transaction
  defp admitted_start!(athanor_id, %Turn{} = turn) do
    key = admission_key(turn.id)

    from(s in TurnStep,
      where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
      where: s.idempotency_key == ^key and s.tool == "program" and s.action == "start",
      where: s.dispatch_state in ["dispatched", "closed"],
      where: is_nil(s.outcome) or s.outcome == "ok",
      where: is_nil(s.cancel_requested_at)
    )
    |> Arca.Repo.one() || Arca.Repo.rollback(:not_admitted)
  end

  # The row a delivery delivers, as it stands now.
  # arca:db-raise-ok inside the caller's transaction
  defp delivered!(athanor_id, %Turn{} = turn, "post", row_id) do
    Enum.find(waiting_posts(athanor_id, turn), &(&1.id == row_id)) ||
      Arca.Repo.rollback(:not_waiting)
  end

  defp delivered!(athanor_id, %Turn{} = turn, "answer", row_id) do
    if row_id in closed_results(athanor_id, turn),
      do: Arca.Repo.get_by!(Message, id: row_id, athanor_id: athanor_id),
      else: Arca.Repo.rollback(:not_closed)
  end

  defp delivered!(athanor_id, %Turn{} = turn, "notice", row_id) do
    carried =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.id == ^row_id and m.turn_id == ^turn.id,
        where: not is_nil(m.carried_by)
      )
      |> Arca.Repo.one()

    cond do
      carried != nil -> carried
      row_id in closed_results(athanor_id, turn) -> delivered!(athanor_id, turn, "answer", row_id)
      true -> Arca.Repo.rollback(:not_closed)
    end
  end

  @doc """
  The posts of a program turn that wait for their delivery, in order
  (`carry/3`): its rows that are posts (`post?/2`) of the kinds a program
  is handed, that no step carried yet.
  """
  @spec brain_posts(Prima.Actor.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def brain_posts(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.brain_posts", fn ->
      {:ok, waiting_posts(athanor_id, turn!(athanor_id, turn_id))}
    end)
    |> Arca.Data.project()
  end

  def brain_posts(%Prima.Actor{}, _turn_id), do: {:error, :no_athanor}

  # The posts of a program turn no step carried yet, in order: of what the
  # program is handed, every row but its own words, a text of its agent's
  # (`said!/4`).
  # arca:db-raise-ok inside the caller's transaction
  defp waiting_posts(athanor_id, %Turn{} = turn) do
    Arca.Repo.all(
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.turn_id == ^turn.id,
        where: m.kind in ^@brain_posts and is_nil(m.carried_by),
        where: ^post(turn.agent),
        order_by: [asc: m.seq]
      )
    )
  end

  # Whether one of them is the turn's person's own words, never a report, an
  # agent's line or one the server wrote for them.
  # arca:db-raise-ok inside the caller's transaction
  defp persons_post_waits?(athanor_id, %Turn{requested_by: person} = turn) do
    athanor_id
    |> waiting_posts(turn)
    |> Enum.any?(
      &(&1.sent_by == "person" and &1.author == person and &1.kind in ["text", "opening"])
    )
  end

  # The result rows of the turn's asks that closed: the steps the host
  # recorded for the program's asks, never its `program.start`.
  # arca:db-raise-ok inside the caller's transaction
  defp closed_results(athanor_id, %Turn{} = turn) do
    Arca.Repo.all(
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
        where: s.purpose == "brain" and s.kind != "input",
        where: s.idempotency_key != ^admission_key(turn.id),
        where: s.dispatch_state == "closed" and not is_nil(s.result_message_id),
        select: s.result_message_id
      )
    )
  end

  @doc """
  Commit what a harness said, with its position, in one transaction: the
  one writer of a turn's text, its asks, the deliveries a program took and
  every usage. It always locks the scope's thread (`:thread`); with a turn
  (`:turn`, `%{id, fence}`) it is held to that turn's fence and the turn
  is open, and with none it takes only usage and deliveries.

  `events`, in order:

    * `{:text, %{text: text, message: id | nil}}`, a post of the scope's
      agent in the turn;
    * `{:ask, proposal}`, an ask: a step proposal with its `tool_call` row
      (`put_step/3`'s attrs: `:kind`, `:tool`, `:action`, `:recovery`,
      `:child_execution_id`, `:idempotency_key`, `:call`), recorded once by
      its key as a `proposed` step and never dispatched by being recorded.
      A `recovery` is none or one of `Prima.TurnState.recoveries/0`
      (`{:error, :illegal_transition}` otherwise), and the step's stored
      value alone later decides a replay (`next_generation/3`);
    * `{:took, step_id}` and `{:refused, step_id}`, `input` steps a
      program answered: taken closes one `ok`, refused closes it `error`,
      and neither is an answer; a notice among them takes over the
      recovery obligation it answers (`reconcile_brain/3`);
    * `{:usage, usage}`, what a model ran and its counts
      (`%{"models" => [%{"model", "counts"}], "accounting"}`), counted once
      onto the step it is of: a model step's own, or the `program.start`
      step of the work a session's usage names (`"work"`), each by its
      result's identity (`"result"`) or against its native thread's last
      usable total (`"total"`); a session's usage of no such work is kept
      as the session's, unattributed, never charged to later work;
    * `{:stop, reason}`, why a model's response ended;
    * `{:question, question}`, a program's question of the open turn to
      its person: a `question` row of the thread, `pending`, its payload
      the program's words and options or fields as `question` carries
      them (string keys: `question`, `kind`, `text`, `decline`,
      `options`, `form`, `about`, `gen`, `boot`, `work`, `program`) and
      `deadline_at`, `wait_ms` past the database's clock now;
    * `{:unasked, question}` and `{:replied, %{question:, status:, said:}}`,
      a pending question of the turn ended, by its program (`withdrawn`)
      or by its person's reply the program took (`answered`, `submitted`
      or `declined`, `said` the option's label or nil). A question row
      never holds a value its person gave.

  `position` is where the harness stands after them:

    * `{:step, id}`, a `model` step of the turn (`:step_not_found`
      otherwise), dispatched: it closes `ok` with its text row and its
      usage, and one event records it. A text row names the step;
    * `{:session, progress}`, a program's session: every member the
      thread's `brain_progress` checks or stores. `:generation`, the
      thread's session generation (`:generation_moved`); `:row_id` and
      `:epoch`, the session's owner, the program row at an epoch no older
      than the last committed batch's (`:row_changed`); `:boot` and
      `:seq`, the driver process and its last line: the boot becomes the
      session's only once the batch holds its `hello` (`:hello`), any
      other batch of a boot that is not the committed one is
      `:superseded`, and one at or before the committed position of the
      same boot commits nothing and answers `seen: true`; `:session`, the
      native session `started` named, kept with `:row_id` and `:epoch` as
      the row it is stored with; `:answered`, the post and notice steps a
      native `idle` named, which leave the posts owed an answer (a nudge
      among them is answered); `:busy`, whether the program owes output
      after the batch; `:native` and `:hello`, which restart the silence
      clock's interval (`:silence_ms`). A text row names its native
      message.

  The rows it writes, a text's and an ask's call, are written in the order
  the events are given. Answers `%{seen: boolean, said: [row], asks:
  [%{message: row, step: step}], rows: [row]}`, `rows` being every row
  written in that order. Each ask answered is the step its own proposal
  made, with that proposal's call row; an ask whose key was already
  recorded makes none and is not answered.
  """
  @spec commit_events(Prima.Actor.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def commit_events(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        %{thread: thread_id} = scope,
        %{events: events, position: position}
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             is_list(events) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.commit_events", fn ->
      with_seq_retry(fn ->
        Arca.Repo.locking_transaction(fn ->
          turn =
            case Map.get(scope, :turn) do
              nil -> nil
              %{id: id} = held -> open!(own!(athanor_id, id, held))
            end

          thread = locked_thread!(athanor_id, thread_id)
          if turn && turn.thread_id != thread.id, do: Arca.Repo.rollback(:wrong_turn)
          committed!(actor, athanor_id, thread, turn, scope, events, position)
        end)
      end)
    end)
    |> Arca.Data.project()
  end

  def commit_events(%Prima.Actor{}, _scope, _commit), do: {:error, :no_athanor}

  # arca:db-raise-ok inside the caller's transaction
  defp committed!(actor, athanor_id, thread, turn, _scope, events, {:step, step_id}) do
    if is_nil(turn), do: Arca.Repo.rollback(:step_not_found)
    step = step!(athanor_id, step_id)
    if step.turn_id != turn.id or step.kind != "model", do: Arca.Repo.rollback(:step_not_found)
    illegal_recovery!(events)

    written = written!(actor, athanor_id, thread, turn, step, events)
    said = for {:text, row} <- written, do: row
    asks = for {:ask, ask} <- written, do: ask

    usage =
      for({:usage, usage} <- events, reduce: nil, do: (acc -> add_usage(acc, counts(usage))))

    {1, _} =
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.id == ^step_id,
        where: s.turn_id == ^turn.id and s.dispatch_state in ["proposed", "dispatched"]
      )
      |> Arca.Repo.update_all(
        set: [
          dispatch_state: "closed",
          outcome: "ok",
          usage: encode(usage),
          result_message_id: List.first(Enum.map(said, & &1.id)),
          ended_at: DateTime.utc_now()
        ]
      )

    %{seen: false, said: said, asks: asks, rows: rows(written)}
  end

  defp committed!(actor, athanor_id, thread, turn, scope, events, {:session, progress_attrs}) do
    # Strict, so a generation of another type (0.0 for 0) is refused
    # here: the session's write after it holds to no generation of its
    # own (`keep_session!/3`).
    generation = Map.fetch!(progress_attrs, :generation)
    if thread.brain_generation !== generation, do: Arca.Repo.rollback(:generation_moved)
    progress = progress(thread)
    owner!(progress, progress_attrs)

    if seen?(progress, progress_attrs) do
      %{seen: true, said: [], asks: [], rows: []}
    else
      illegal_recovery!(events)
      session!(actor, athanor_id, thread, turn, scope, events, progress, progress_attrs)
    end
  end

  defp illegal_recovery!(events) do
    if Enum.any?(events, fn
         {:ask, ask} -> Map.get(ask, :recovery) not in [nil | Prima.TurnState.recoveries()]
         _other -> false
       end),
       do: Arca.Repo.rollback(:illegal_transition)
  end

  # The session's owner: the program row the last committed batch ran on
  # (`driver`), at an epoch no older than that batch's, and the driver
  # process the committed position is of, which a batch holding a new
  # process's hello replaces. It is not the row the native session is
  # stored with (`row`), which a hello never moves.
  defp owner!(progress, attrs) do
    row = Map.fetch!(attrs, :row_id)
    epoch = Map.fetch!(attrs, :epoch)
    driver = progress["driver"] || %{}

    cond do
      driver["row"] == row and is_integer(driver["epoch"]) and epoch < driver["epoch"] ->
        Arca.Repo.rollback(:row_changed)

      progress["boot"] not in [nil, Map.fetch!(attrs, :boot)] and
          Map.get(attrs, :hello) != true ->
        Arca.Repo.rollback(:superseded)

      true ->
        :ok
    end
  end

  defp seen?(progress, attrs),
    do: progress["boot"] == attrs.boot and (progress["seq"] || 0) >= Map.fetch!(attrs, :seq)

  # arca:db-raise-ok inside the caller's transaction
  defp session!(actor, athanor_id, thread, turn, scope, events, progress, attrs) do
    session = Map.get(attrs, :session)
    keep_session!(athanor_id, thread, session)

    written =
      if turn, do: written!(actor, athanor_id, thread, turn, nil, events, attrs.boot), else: []

    said = for {:text, row} <- written, do: row
    asks = for {:ask, ask} <- written, do: ask

    took = for {:took, id} <- events, do: id
    refused = for {:refused, id} <- events, do: id
    :ok = inputs_closed!(athanor_id, thread, took, "ok")
    :ok = inputs_closed!(athanor_id, thread, refused, "error")
    answered = Map.get(attrs, :answered, [])
    :ok = nudges_answered!(athanor_id, thread, answered)
    usages = for {:usage, usage} <- events, do: usage

    progress =
      progress
      |> taken_over(athanor_id, took ++ refused)
      |> Map.update("owed", [], &(&1 -- answered))
      |> counted!(athanor_id, thread, turn, Map.fetch!(scope, :agent), usages)
      |> then(fn p ->
        case Map.get(attrs, :busy) do
          nil -> p
          busy -> Map.put(p, "busy", busy)
        end
      end)
      |> clocked(athanor_id, turn, Map.fetch!(attrs, :silence_ms), whole_interval?(attrs))
      |> Map.merge(%{
        "driver" => %{"row" => attrs.row_id, "epoch" => attrs.epoch},
        "boot" => attrs.boot,
        "seq" => attrs.seq
      })
      # The row the native session is stored with moves with the session
      # alone, in this write, so a forget reads where its transcript is
      # until the write that replaces the session.
      |> Map.merge(if session, do: %{"row" => attrs.row_id, "epoch" => attrs.epoch}, else: %{})

    :ok = put_progress!(athanor_id, thread.id, progress)
    %{seen: false, said: said, asks: asks, rows: rows(written)}
  end

  # The rows the events write, a text's and an ask's call, in the order
  # the events were given, which is the order of their seq. A question's
  # end is its session's: `boot`, the driver process that says it, ends
  # only a question it asked, since an id is unique in its boot alone.
  # arca:db-raise-ok inside the caller's transaction
  defp written!(actor, athanor_id, thread, turn, step, events, boot \\ nil) do
    Enum.flat_map(events, fn
      {:text, text} ->
        [{:text, said!(actor, thread, turn, text, step && step.id)}]

      {:ask, ask} ->
        for asked <- ask!(actor, athanor_id, turn, step, ask), do: {:ask, asked}

      {:question, question} ->
        [{:question, question!(actor, thread, turn, question)}]

      {:unasked, question} ->
        for row <- question_ended!(actor, turn, {question, boot}, "withdrawn", nil),
            do: {:question, row}

      {:replied, %{question: question, status: status} = replied}
      when status in @replied ->
        said = Map.get(replied, :said)

        for row <- question_ended!(actor, turn, {question, boot}, status, said),
            do: {:question, row}

      _other ->
        []
    end)
  end

  defp rows(written) do
    Enum.map(written, fn
      {:text, row} -> row
      {:ask, %{message: row}} -> row
      {:question, row} -> row
    end)
  end

  @question_states ["pending"] ++ @replied ++ ~w(withdrawn ended stopped expired)

  @doc """
  The open turn's pending questions ended, held to its fence
  (`attrs.fence`): every one as `ended`, or as `stopped` with `status:
  "stopped"`, its program's session alone ended while the turn goes on,
  since a question dies with the session that asked it; or, with `:question`, that one as `expired`, its wait past, asked by
  the driver process `:boot` where that is given. Answers
  the rows it moved; `{:error, :superseded}` for a fence another process
  moved.
  """
  @spec end_questions(Prima.Actor.t(), String.t(), map()) :: {:ok, [map()]} | {:error, term()}
  def end_questions(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.end_questions", fn ->
      Arca.Repo.locking_transaction(fn ->
        turn = open!(own!(athanor_id, turn_id, attrs))
        _thread = locked_thread!(athanor_id, turn.thread_id)

        case Map.get(attrs, :question) do
          nil ->
            question_ended!(actor, turn, nil, ended_as(attrs), nil)

          question ->
            question_ended!(actor, turn, {question, attrs[:boot]}, "expired", nil)
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def end_questions(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  # Every pending question ends `ended`, or `stopped` where its session
  # alone ended and the work goes on.
  defp ended_as(%{status: "stopped"}), do: "stopped"
  defp ended_as(_attrs), do: "ended"

  @doc """
  The thread `thread_id`'s question row `row_id` and its turn, read for a
  reply: `{:ok, %{row: row, turn: turn}}`, or `{:error, :not_found}` for
  a row that is no question of that thread.
  """
  @spec question(Prima.Actor.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def question(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, row_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             is_binary(row_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.question", fn ->
      with %Message{turn_id: turn_id} = row when is_binary(turn_id) <-
             Arca.Repo.one(
               from(m in Message,
                 where: m.athanor_id == ^athanor_id and m.thread_id == ^thread_id,
                 where: m.id == ^row_id and m.kind == "question"
               )
             ),
           %Turn{} = turn <-
             Arca.Repo.one(
               from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn_id)
             ) do
        {:ok, %{row: row, turn: turn}}
      else
        _none -> {:error, :not_found}
      end
    end)
    |> Arca.Data.project()
  end

  def question(%Prima.Actor{}, _thread_id, _row_id), do: {:error, :no_athanor}

  @doc """
  The crew members of the room `room_id` a turn of whose thread waits on
  its person's answer, to its program's question or to a permission card,
  by name: what the room's open requests say of each, never the question.
  """
  @spec members_asking(Prima.Actor.t(), String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def members_asking(%Prima.Actor{athanor_id: athanor_id} = actor, room_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(room_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.members_asking", fn ->
      {:ok,
       for(%{kind: "crew", agent: agent} <- asking(actor, room_id), do: agent) |> Enum.uniq()}
    end)
  end

  def members_asking(%Prima.Actor{}, _room_id), do: {:error, :no_athanor}

  @doc """
  A program's question's states, as its row's `status` holds them:
  `pending` until it ends once, by its person's reply the program took
  (`answered`, `submitted`, `declined`), by its program (`withdrawn`), by
  the end of its work (`ended`), by its program's session ending while
  the work goes on (`stopped`), or past its wait (`expired`).
  """
  @spec question_states() :: [String.t()]
  def question_states, do: @question_states

  # A program's question of the open turn, as a row of its thread that
  # waits on its person, told (`wait_moved!/2`).
  # arca:db-raise-ok inside the caller's transaction
  defp question!(actor, thread, %Turn{} = turn, %{wait_ms: wait_ms} = question) do
    deadline = DateTime.add(Arca.ServerMetaStorage.now!(), wait_ms, :millisecond)

    payload =
      question
      |> Map.delete(:wait_ms)
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.put("deadline_at", DateTime.to_iso8601(deadline))

    :ok = wait_moved!(actor, turn.id)

    Arca.ThreadStorage.insert_message!(actor, thread, %{
      author: Message.agent_author(),
      sent_by: turn.agent,
      kind: "question",
      content: Map.fetch!(question, :text),
      payload: payload,
      status: "pending",
      turn_id: turn.id
    })
  end

  # The turn's pending question `question` (nil for every one) ended as
  # `status`, with the label its person chose (`said`), once, and the end
  # of its wait told (`wait_moved!/2`): the rows it moved.
  # arca:db-raise-ok inside the caller's transaction
  defp question_ended!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Turn{} = turn,
         question,
         status,
         said
       ) do
    now = DateTime.utc_now()

    for row <- pending_questions(athanor_id, turn.id), asked?(question, payload_of(row)) do
      payload = if said, do: Map.put(payload_of(row), "said", said), else: payload_of(row)

      {1, [moved]} =
        from(m in Message,
          where: m.athanor_id == ^athanor_id and m.id == ^row.id and m.status == "pending",
          select: m
        )
        |> Arca.Repo.update_all(
          set: [status: status, payload: Jason.encode!(payload), resolved_at: now]
        )

      :ok = wait_moved!(actor, turn.id)
      moved
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp pending_questions(athanor_id, turn_id) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.turn_id == ^turn_id,
      where: m.kind == "question" and m.status == "pending",
      order_by: [asc: m.seq]
    )
    |> Arca.Repo.all()
  end

  # Every wait of the turn on its person ended, as it ends or is paused:
  # its open step questions closed (`Arca.Questions.close_turn!/2`), since
  # the calls that asked never run now, whatever the answer, and its
  # program's questions ended as `status`. Answers both, for the caller
  # to announce after the commit. A takeover ends the program's alone: its
  # step still waits, and asks by the question it asked.
  # arca:db-raise-ok inside the caller's transaction
  defp waits_ended!(%Prima.Actor{} = actor, %Turn{} = turn, status) do
    closed =
      actor.instance
      |> Prima.Actor.in_athanor(turn.athanor_id)
      |> Arca.Questions.close_turn!(turn.id)

    {closed, questions_ended!(actor, turn, status)}
  end

  # Every question of the turn still pending ended: `ended` at its work's
  # end, `stopped` where its session alone ended and the work goes on (a
  # takeover, a pause): none can be answered any more. Answers the rows it moved,
  # which the caller tells the thread's viewers after the commit.
  # arca:db-raise-ok inside the caller's transaction
  defp questions_ended!(actor, %Turn{} = turn, status),
    do: question_ended!(actor, turn, nil, status, nil)

  # Whether a pending row is the question named: every one for nil, one
  # by its id, or one by its id asked by the boot named.
  defp asked?(nil, _payload), do: true
  defp asked?({question, nil}, payload), do: asked?(question, payload)

  defp asked?({question, boot}, payload),
    do: asked?(question, payload) and payload["boot"] == boot

  defp asked?(question, payload), do: payload["question"] == question

  defp payload_of(%Message{payload: nil}), do: %{}
  defp payload_of(%Message{payload: json}), do: Jason.decode!(json)

  # What the harness said in the open turn: a post of its agent, naming
  # the model step it is of or the native message.
  # arca:db-raise-ok inside the caller's transaction
  defp said!(actor, thread, %Turn{} = turn, %{text: text} = said, step_id) do
    payload =
      if step_id,
        do: %{"step_id" => step_id},
        else: %{"brain_message" => Map.get(said, :message)}

    Arca.ThreadStorage.insert_message!(actor, thread, %{
      author: Message.agent_author(),
      sent_by: turn.agent,
      kind: "text",
      content: text,
      payload: payload,
      turn_id: turn.id
    })
  end

  # An ask of the open turn, recorded once by its key with the row of its
  # call, on a running or a paused turn: being recorded dispatches
  # nothing, and the turn's loop decides it. An ask serves what the model
  # step that made it served; a program's serves the program.
  # arca:db-raise-ok inside the caller's transaction
  defp ask!(actor, athanor_id, %Turn{} = turn, step, %{idempotency_key: key} = attrs) do
    if Arca.Repo.exists?(
         from(s in TurnStep,
           where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
           where: s.idempotency_key == ^key
         )
       ) do
      []
    else
      purpose = if step, do: step.purpose, else: "brain"
      attrs = Map.merge(attrs, %{purpose: purpose, dispatch_state: "proposed"})
      row = call_row!(actor, athanor_id, turn, Map.fetch!(attrs, :call))
      attrs = attrs |> Map.delete(:call) |> Map.put(:message_id, row.id)
      [%{message: row, step: insert_step!(athanor_id, turn, attrs)}]
    end
  end

  # The `input` steps of the thread's turns the driver answered for, each
  # closed from `dispatched` once.
  # arca:db-raise-ok inside the caller's transaction
  defp inputs_closed!(_athanor_id, _thread, [], _outcome), do: :ok

  defp inputs_closed!(athanor_id, thread, ids, outcome) do
    turns =
      from(t in Turn,
        where: t.athanor_id == ^athanor_id and t.thread_id == ^thread.id,
        select: t.id
      )

    from(s in TurnStep,
      where: s.athanor_id == ^athanor_id and s.id in ^ids and s.kind == "input",
      where: s.dispatch_state == "dispatched" and s.turn_id in subquery(turns)
    )
    |> Arca.Repo.update_all(
      set: [
        dispatch_state: "closed",
        outcome: outcome,
        error: if(outcome == "error", do: "the program refused it"),
        ended_at: DateTime.utc_now()
      ]
    )

    :ok
  end

  # A nudge its post step carried is answered once the program's `idle`
  # names that step: `accepted` only says the write was taken.
  # arca:db-raise-ok inside the caller's transaction
  defp nudges_answered!(_athanor_id, _thread, []), do: :ok

  defp nudges_answered!(athanor_id, thread, ids) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^thread.id and m.kind == "nudge",
      where: m.carried_by in ^ids and is_nil(m.resolved_by),
      update: [set: [resolved_by: m.carried_by, resolved_at: ^DateTime.utc_now()]]
    )
    |> Arca.Repo.update_all([])

    :ok
  end

  # Each usage event counted once: a result by its identity, among the
  # newest kept, a total against its native thread's last usable one (one
  # below it is a reset). What it counts goes to the work it names when
  # that work is the open turn's or another of this thread's and agent's,
  # else it stays the session's, unattributed.
  # arca:db-raise-ok inside the caller's transaction
  defp counted!(progress, athanor_id, thread, turn, agent, usages) do
    Enum.reduce(usages, progress, fn usage, progress ->
      case fresh(progress, usage) do
        {:seen, progress} ->
          progress

        {:fresh, counts, progress} ->
          case usage_step(athanor_id, thread, turn, agent, usage["work"]) do
            nil ->
              Map.put(progress, "unattributed", add_usage(progress["unattributed"], counts))

            step ->
              {1, _} =
                from(s in TurnStep, where: s.athanor_id == ^athanor_id and s.id == ^step.id)
                |> Arca.Repo.update_all(
                  set: [usage: encode(add_usage(decode(step.usage), counts))]
                )

              progress
          end
      end
    end)
  end

  # What a usage event adds, and the baseline after it.
  defp fresh(progress, %{"result" => result} = usage) do
    baseline = progress["baseline"] || %{}
    results = baseline["results"] || []

    if result in results do
      {:seen, progress}
    else
      results = Enum.take([result | results], @counted_results)

      {:fresh, counts(usage),
       Map.put(progress, "baseline", Map.put(baseline, "results", results))}
    end
  end

  # A total is its native thread's four counts so far across every model
  # it ran, under the one it runs now (`brain_wire.json`): compared with
  # that thread's last usable total whatever model either came under, one
  # below it is a reset, and another thread's starts a baseline of its
  # own. One with no counts is unknown and leaves the baseline as it was.
  defp fresh(progress, %{"total" => thread, "models" => [_ | _] = models} = usage) do
    baseline = progress["baseline"] || %{}

    total =
      Enum.reduce(models, %{}, fn %{"counts" => counts}, sum ->
        Map.merge(sum, counts, fn _name, a, b -> a + b end)
      end)

    last =
      case baseline["total"] do
        %{"thread" => ^thread, "counts" => counts} -> counts
        _another_thread_or_none -> %{}
      end

    added =
      if Enum.any?(last, fn {name, n} -> (total[name] || 0) < n end),
        do: total,
        else: Map.new(total, fn {name, n} -> {name, n - (last[name] || 0)} end)

    baseline = Map.put(baseline, "total", %{"thread" => thread, "counts" => total})

    {:fresh, %{counts(usage) | "models" => %{List.last(models)["model"] => added}},
     Map.put(progress, "baseline", baseline)}
  end

  defp fresh(progress, %{"total" => _} = usage), do: {:fresh, counts(usage), progress}

  # An event's counts as one usage map: each model's four counts, and
  # whether the accounting was partial or unavailable, which is unknown and
  # never zero.
  defp counts(%{"accounting" => accounting} = usage) do
    models =
      for %{"model" => model, "counts" => counts} <- usage["models"] || [],
          into: %{},
          do: {model, counts}

    %{
      "models" => models,
      "results" => 1,
      "partial" => if(accounting == "partial", do: 1, else: 0),
      "unknown" => if(accounting == "unavailable", do: 1, else: 0)
    }
  end

  # Two usage maps added: counts by model and name, and the results, the
  # partial and the unknown ones counted.
  defp add_usage(nil, counts), do: add_usage(%{}, counts)

  defp add_usage(usage, counts) do
    models =
      Map.merge(usage["models"] || %{}, counts["models"] || %{}, fn _model, a, b ->
        Map.merge(a, b, fn _name, x, y -> x + y end)
      end)

    %{
      "models" => models,
      "results" => (usage["results"] || 0) + (counts["results"] || 0),
      "partial" => (usage["partial"] || 0) + (counts["partial"] || 0),
      "unknown" => (usage["unknown"] || 0) + (counts["unknown"] || 0)
    }
  end

  # The `program.start` step of the work a usage names: the open turn's,
  # or a turn of this thread and agent that is over, whose usage it
  # counts without reopening it. None for a work that is neither.
  # arca:db-raise-ok inside the caller's transaction
  defp usage_step(athanor_id, thread, turn, agent, work) when is_binary(work) do
    open = (turn && turn.id) || ""

    from(s in TurnStep,
      join: t in Turn,
      on: t.id == s.turn_id and t.athanor_id == s.athanor_id,
      where: s.athanor_id == ^athanor_id and s.turn_id == ^work,
      where: s.idempotency_key == ^admission_key(work),
      where: t.thread_id == ^thread.id and t.agent == ^agent,
      where: t.id == ^open or t.status in ^@terminal
    )
    |> Arca.Repo.one()
  end

  defp usage_step(_athanor_id, _thread, _turn, _agent, _work), do: nil

  # The silence clock (`brain_progress`'s `clock`): it runs whenever the
  # program owes an open turn something (`owes?/3`), banks what ran when it
  # pauses, and restarts whole at a line of the program's own, at a process's
  # hello (`whole_interval?/1`) and where another interval stands. Read by the
  # database's clock.
  # arca:db-raise-ok inside the caller's transaction
  defp clocked(progress, athanor_id, turn, silence_ms, whole?) do
    now = Arca.ServerMetaStorage.now!()
    clock = progress["clock"] || %{}

    left =
      cond do
        whole? or clock["of_ms"] != silence_ms -> silence_ms
        is_binary(clock["since"]) -> max(clock["left_ms"] - elapsed_ms(clock["since"], now), 0)
        true -> clock["left_ms"]
      end

    since = if owes?(athanor_id, turn, progress), do: DateTime.to_iso8601(now)
    Map.put(progress, "clock", %{"since" => since, "left_ms" => left, "of_ms" => silence_ms})
  end

  defp whole_interval?(attrs),
    do: Map.get(attrs, :native, false) or Map.get(attrs, :hello, false)

  defp elapsed_ms(since, now) do
    {:ok, at, _offset} = DateTime.from_iso8601(since)
    max(DateTime.diff(now, at, :millisecond), 0)
  end

  # Whether the program owes something: never with no turn open, when a
  # program only waits for one; with one, whenever a delivery sent to it
  # is not acknowledged, whatever waits behind it, since nothing more is
  # written until it answers. Else when a delivery was taken
  # since its last `idle`, or a post or notice of the turn it took is
  # still owed an answer, and neither CYFR nor the person owes it
  # anything: no ask undecided or running, no closed result whose answer
  # is not yet sent, no post waiting to be, no recovery
  # prompt not yet recorded.
  # arca:db-raise-ok inside the caller's transaction
  defp owes?(_athanor_id, nil, _progress), do: false

  defp owes?(athanor_id, %Turn{} = turn, progress) do
    unacknowledged?(athanor_id, turn) or
      ((progress["busy"] == true or answer_owed?(athanor_id, turn, progress)) and
         owed_notices(athanor_id, turn, progress) == [] and
         not owed_to_program?(athanor_id, turn))
  end

  defp unacknowledged?(athanor_id, %Turn{} = turn) do
    Arca.Repo.exists?(
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
        where: s.kind == "input" and s.dispatch_state == "dispatched"
      )
    )
  end

  defp answer_owed?(athanor_id, %Turn{} = turn, %{"owed" => [_ | _] = owed}) do
    Arca.Repo.exists?(
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id and s.kind == "input",
        where: s.id in ^owed
      )
    )
  end

  defp answer_owed?(_athanor_id, _turn, _progress), do: false

  defp owed_to_program?(athanor_id, %Turn{} = turn) do
    start = admission_key(turn.id)

    asks_open =
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
        where: s.purpose == "brain" and s.idempotency_key != ^start,
        where: s.dispatch_state in ["proposed", "dispatched"]
      )

    delivering =
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id and s.kind == "input",
        select: s.message_id
      )

    undelivered =
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
        where: s.purpose == "brain" and s.kind != "input" and s.idempotency_key != ^start,
        where: s.dispatch_state == "closed" and not is_nil(s.result_message_id),
        where: s.result_message_id not in subquery(delivering)
      )

    questions =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.turn_id == ^turn.id,
        where: m.kind == "question" and m.status == "pending"
      )

    Enum.any?([asks_open, undelivered, questions], &Arca.Repo.exists?/1) or
      waiting_posts(athanor_id, turn) != []
  end

  @doc """
  Whether a program brain's silence ran out, by the database's clock:
  `expired?`, and `due_ms`, the milliseconds left of its interval while
  the clock runs (nil while it is paused), read from the thread's
  `brain_progress`. It is the open turn's clock: only that turn's
  attendant reads it, after its process's hello began the interval.
  """
  @spec brain_silence(Prima.Actor.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def brain_silence(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id)
      when is_binary(athanor_id) and athanor_id != "" do
    with {:ok, %{progress: progress, now: now}} <- brain(actor, thread_id) do
      case progress["clock"] do
        %{"since" => since, "left_ms" => left} when is_binary(since) ->
          due = left - elapsed_ms(since, now)
          {:ok, %{expired?: due <= 0, due_ms: max(due, 0)}}

        _paused ->
          {:ok, %{expired?: false, due_ms: nil}}
      end
    end
  end

  def brain_silence(%Prima.Actor{}, _thread_id), do: {:error, :no_athanor}

  # The thread's `brain_progress` map.
  defp progress(%Thread{brain_progress: nil}), do: %{}
  defp progress(%Thread{brain_progress: json}), do: Jason.decode!(json)

  defp owe(progress, id), do: Map.update(progress, "owed", [id], &Enum.uniq(&1 ++ [id]))

  # arca:db-raise-ok inside the caller's transaction
  defp put_progress!(athanor_id, thread_id, progress) do
    {1, _} =
      from(c in Thread, where: c.athanor_id == ^athanor_id and c.id == ^thread_id)
      |> Arca.Repo.update_all(set: [brain_progress: Jason.encode!(progress)])

    :ok
  end

  defp decode(nil), do: nil
  defp decode(json) when is_binary(json), do: Jason.decode!(json)

  # ---------------------------------------------------------------------------
  # Reads
  # ---------------------------------------------------------------------------

  @doc "One turn of the athanor."
  @spec get(Prima.Actor.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def get(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.get", fn ->
      case Arca.Repo.one(from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn_id)) do
        nil -> {:error, :not_found}
        turn -> {:ok, turn}
      end
    end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{}, _turn_id), do: {:error, :no_athanor}

  @doc "The steps of a turn in `seq` order."
  @spec steps(Prima.Actor.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def steps(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.steps", fn ->
      {:ok,
       Arca.Repo.all(
         from(s in TurnStep,
           where: s.athanor_id == ^athanor_id and s.turn_id == ^turn_id,
           order_by: [asc: s.seq]
         )
       )}
    end)
    |> Arca.Data.project()
  end

  def steps(%Prima.Actor{}, _turn_id), do: {:error, :no_athanor}

  @thread_steps_max 100

  @doc """
  The steps of a thread across its turns, newest first: what its turns
  did, each a call of a tool, a hand or a launch, and none of the model
  steps a turn thinks in nor the deliveries to a program brain (`carry/3`). A turn's steps follow its
  `seq`, and the turns their acceptance. `opts`: `:limit` (at most
  #{@thread_steps_max}, the default) and `:before` (a step's id: the page
  after it, older; one that is no step of the thread reads as none). A
  thread of another athanor has none.
  """
  @spec thread_steps(Prima.Actor.t(), String.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def thread_steps(actor, thread_id, opts \\ [])

  def thread_steps(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    limit = opts |> Keyword.get(:limit, @thread_steps_max) |> min(@thread_steps_max) |> max(1)

    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.thread_steps", fn ->
      query =
        from(s in TurnStep,
          join: t in Turn,
          on: t.id == s.turn_id and t.athanor_id == s.athanor_id,
          where: s.athanor_id == ^athanor_id and t.thread_id == ^thread_id,
          where: s.kind not in ["model", "input"],
          order_by: [desc: t.accepted_at, desc: t.id, desc: s.seq],
          limit: ^limit
        )

      case before(athanor_id, thread_id, Keyword.get(opts, :before)) do
        :first ->
          {:ok, Arca.Repo.all(query)}

        {at, turn_id, seq} ->
          {:ok,
           Arca.Repo.all(
             from([s, t] in query,
               where:
                 t.accepted_at < ^at or
                   (t.accepted_at == ^at and
                      (t.id < ^turn_id or (t.id == ^turn_id and s.seq < ^seq)))
             )
           )}

        :none ->
          {:ok, []}
      end
    end)
    |> Arca.Data.project()
  end

  def thread_steps(%Prima.Actor{}, _thread_id, _opts), do: {:error, :no_athanor}

  # Where a cursor step stands in its thread's order.
  # arca:db-raise-ok inside the caller's rescue.
  defp before(_athanor_id, _thread_id, nil), do: :first

  defp before(athanor_id, thread_id, step_id) when is_binary(step_id) do
    from(s in TurnStep,
      join: t in Turn,
      on: t.id == s.turn_id and t.athanor_id == s.athanor_id,
      where: s.athanor_id == ^athanor_id and s.id == ^step_id and t.thread_id == ^thread_id,
      select: {t.accepted_at, t.id, s.seq}
    )
    |> Arca.Repo.one()
    |> case do
      nil -> :none
      position -> position
    end
  end

  defp before(_athanor_id, _thread_id, _cursor), do: :none

  @doc "One step of the athanor."
  @spec step(Prima.Actor.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def step(%Prima.Actor{athanor_id: athanor_id} = actor, step_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.step", fn ->
      case Arca.Repo.one(
             from(s in TurnStep, where: s.athanor_id == ^athanor_id and s.id == ^step_id)
           ) do
        nil -> {:error, :not_found}
        step -> {:ok, step}
      end
    end)
    |> Arca.Data.project()
  end

  def step(%Prima.Actor{}, _step_id), do: {:error, :no_athanor}

  @doc """
  The newest turn of a thread that has started, running, paused or over,
  or nil when none has. A turn that started holds the recovery limit only
  its start writes (`start/3`); one still waiting behind another, or
  cancelled while it waited, never started.
  """
  @spec latest(Prima.Actor.t(), String.t()) :: {:ok, map() | nil} | {:error, term()}
  def latest(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.latest", fn ->
      {:ok,
       Arca.Repo.one(
         from(t in Turn,
           where: t.athanor_id == ^athanor_id and t.thread_id == ^thread_id,
           where: not is_nil(t.recovery_limit),
           order_by: [desc: t.accepted_at, desc: t.id],
           limit: 1
         )
       )}
    end)
    |> Arca.Data.project()
  end

  def latest(%Prima.Actor{}, _thread_id), do: {:error, :no_athanor}

  @doc "The open turns of a thread (accepted, running or paused), oldest first."
  @spec open_turns(Prima.Actor.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def open_turns(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.open_turns", fn ->
      {:ok,
       Arca.Repo.all(
         from(t in Turn,
           where: t.athanor_id == ^athanor_id and t.thread_id == ^thread_id,
           where: t.status in ^@open,
           order_by: [asc: t.accepted_at]
         )
       )}
    end)
    |> Arca.Data.project()
  end

  def open_turns(%Prima.Actor{}, _thread_id), do: {:error, :no_athanor}

  @doc """
  The open turn a chain's call is the own call of, read from the turn
  lineage the gate stamps on the call's arguments (`Sanctum.Dispatch`
  drops what a guest sends under those names and writes its own): the
  open turn `turn_id` of the lineage's thread (`thread_id`), in the
  actor's athanor, asked for by `user_id`, at the lineage's `fence`. The
  one rule for which turn a call is the person's own (`Opus.Programs`,
  `Opus.Schedules.Provider`, Aqua's own-turn lookups). `{:error, :by_page}`
  for a page's call through a turn (`called_by_page`), `{:error,
  :by_reagent}` for a run's lineage or none, `{:error, :not_open}` when no
  open turn of the thread is that one at that fence. Its status is the
  caller's to read: a turn's own call is made while it runs.
  """
  @spec own_turn(Prima.Actor.t(), String.t(), map()) ::
          {:ok, map()} | {:error, :by_page | :by_reagent | :not_open | term()}
  def own_turn(%Prima.Actor{}, _user_id, %{"called_by_page" => true}), do: {:error, :by_page}

  def own_turn(%Prima.Actor{} = actor, user_id, %{
        "turn_id" => turn_id,
        "fence" => fence,
        "thread_id" => thread_id
      })
      when is_binary(user_id) and user_id != "" and is_binary(turn_id) and is_integer(fence) and
             is_binary(thread_id) do
    with {:ok, turns} <- open_turns(actor, thread_id) do
      case Enum.find(turns, &(&1.id == turn_id and &1.fence == fence)) do
        %{requested_by: ^user_id} = turn -> {:ok, turn}
        _none -> {:error, :not_open}
      end
    end
  end

  def own_turn(%Prima.Actor{}, _user_id, _lineage), do: {:error, :by_reagent}

  @doc """
  Whether the turn `turn_id` still stands at `fence` under its standing
  (`opts`: `grant:` — `:stored` for the turn's own stamp — and `verify:`,
  `Arca.ExecutionStanding`): the turn is the actor's own, `running` at
  that fence in the actor's athanor, carries the grant's generation, and
  the check accepts it, asked in one locking transaction. A turn runs as
  the person who asked it (`requested_by`), so another person of the same
  athanor naming it stands in no turn, nor does an actor that is no
  person. The gate admits a turn's in-chain
  call on this (`Sanctum.Dispatch`). `false` for a turn that is not so,
  or has no stamp; the check's own refusal, `{:error, :missing_grant}`
  without both inputs, `{:error, :not_standing}` for a grant of another
  athanor, and `{:error, :database_error}` when the store cannot answer.
  """
  @spec standing?(Prima.Actor.t(), String.t(), integer(), keyword()) ::
          boolean() | {:error, atom()}
  def standing?(
        %Prima.Actor{athanor_id: athanor_id, user_id: user_id} = actor,
        turn_id,
        fence,
        opts
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and
             is_binary(turn_id) and is_integer(fence) and is_list(opts) do
    Arca.Repo.Errors.on_file(actor, "Arca.TurnStorage.standing?", fn ->
      stored = fn ->
        from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn_id)
        |> Arca.Repo.one()
        |> case do
          %Turn{} = turn -> stamp(turn)
          nil -> nil
        end
      end

      case Arca.ExecutionStanding.inputs(opts, stored) do
        {:ok, nil, _verify} ->
          false

        {:ok, %Prima.ExecutionGrant{athanor_id: ^athanor_id} = grant, verify} ->
          fn ->
            Arca.ExecutionStanding.verify!(grant, verify)

            Arca.Repo.exists?(
              from(t in Turn,
                where: t.athanor_id == ^athanor_id and t.id == ^turn_id and t.fence == ^fence,
                where: t.requested_by == ^user_id,
                where: t.status == "running" and t.athanor_generation == ^grant.generation
              )
            )
          end
          |> Arca.Repo.locking_transaction()
          |> case do
            {:ok, standing?} -> standing?
            {:error, reason} -> {:error, reason}
          end

        {:ok, %Prima.ExecutionGrant{}, _verify} ->
          {:error, :not_standing}

        {:error, :missing_grant} = refused ->
          refused
      end
    end)
  end

  def standing?(%Prima.Actor{athanor_id: athanor_id}, _turn_id, _fence, _opts)
      when is_binary(athanor_id) and athanor_id != "",
      do: false

  def standing?(%Prima.Actor{}, _turn_id, _fence, _opts), do: {:error, :no_athanor}

  @doc """
  Every thread holding an open root turn in `instance`'s file, across
  all its tenants, as `{athanor_id, thread_id}` pairs — an opening's
  recovery scan. `{:error, :unavailable}` when the database cannot
  answer or that opening is not open here, never an empty list a caller
  would read as nothing to recover. A closed CYFR keeps that answer
  rather than `:instance_closed`, as `Arca.Health.check/1` does.
  System-internal only.
  """
  @spec with_open_turns(Prima.Instance.t()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, :unavailable}
  def with_open_turns(%Prima.Instance{} = instance) do
    Arca.Repo.Errors.on_file(
      instance,
      "Arca.TurnStorage.with_open_turns",
      {:error, :unavailable},
      fn ->
        # arca:unscoped-ok an opening recovers open turns of every tenant when
        # no tenant context exists yet; system-internal only.
        {:ok,
         Arca.Repo.all(
           from(t in Turn,
             where: t.status in ^@open,
             distinct: true,
             select: {t.athanor_id, t.thread_id}
           )
         )}
      end
    )
    |> Arca.Data.project()
  end

  @doc """
  Whether `instance`'s file holds an open root turn (accepted, running or
  paused) in any of its athanors: what a close leaves for the next
  opening's recovery. One indexed probe of each athanor's turns
  (`turns(athanor_id, status)`), stopping at the first found.
  `{:error, :unavailable}` when the database cannot answer. System-internal
  only.
  """
  @spec open_turn?(Prima.Instance.t()) :: {:ok, boolean()} | {:error, :unavailable}
  def open_turn?(%Prima.Instance{} = instance) do
    Arca.Repo.Errors.on_file(
      instance,
      "Arca.TurnStorage.open_turn?",
      {:error, :unavailable},
      fn ->
        # arca:unscoped-ok a close asks whether any tenant of the CYFR has a
        # turn to recover; system-internal only.
        open =
          from(t in Turn,
            where: t.athanor_id == parent_as(:athanor).id and t.status in ^@open,
            select: 1
          )

        {:ok,
         Arca.Repo.exists?(
           from(a in Arca.Schemas.Athanor, as: :athanor, where: exists(subquery(open)))
         )}
      end
    )
    |> Arca.Data.project()
  end

  # ---------------------------------------------------------------------------
  # Internal
  # ---------------------------------------------------------------------------

  @doc """
  Run `fun` (a transaction that appends a message) again, up to three
  times, when it fails on the `(thread_id, seq)` unique race.
  """
  @spec with_seq_retry((-> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def with_seq_retry(fun) when is_function(fun, 0), do: with_seq_retry(fun, 3)

  defp with_seq_retry(_fun, 0), do: {:error, :seq_conflict}

  defp with_seq_retry(fun, retries) do
    try do
      fun.()
    rescue
      e in Ecto.InvalidChangesetError ->
        if unique?(e.changeset.errors, :thread_id, "seq"),
          do: with_seq_retry(fun, retries - 1),
          else: {:error, e.changeset}
    end
  end

  # A unique violation on a composite index reports on its first field;
  # the index name tells the races apart.
  defp unique?(errors, field, index_word) do
    errors
    |> Keyword.get_values(field)
    |> Enum.any?(fn
      {_msg, meta} when is_list(meta) ->
        Keyword.get(meta, :constraint) == :unique and
          String.contains?(to_string(Keyword.get(meta, :constraint_name, "")), index_word)

      _ ->
        false
    end)
  end

  # arca:db-raise-ok inside the caller's transaction
  defp close_step!(actor, athanor_id, turn, step, outcome, attrs) do
    from_states =
      if outcome in ["denied", "skipped"], do: ["dispatched", "proposed"], else: ["dispatched"]

    now = DateTime.utc_now()
    threads = threads!(Map.get(attrs, :threads, []))

    result =
      case Map.get(attrs, :result) do
        nil ->
          nil

        %{} = result ->
          thread = thread!(athanor_id, turn.thread_id)

          Arca.ThreadStorage.insert_message!(actor, thread, %{
            author: Message.system_author(),
            sent_by: turn.agent,
            kind: result_kind(step),
            status: Map.get(result, :status),
            content: Map.get(result, :content, ""),
            payload: result_payload(athanor_id, result, step, threads),
            turn_id: turn.id,
            execution_id: Map.get(attrs, :execution_id)
          })
      end

    {count, _} =
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.id == ^step.id,
        where: s.dispatch_state in ^from_states
      )
      |> Arca.Repo.update_all(
        set: [
          dispatch_state: "closed",
          outcome: outcome,
          result_message_id: result && result.id,
          execution_id: Map.get(attrs, :execution_id) || step.execution_id,
          error: Map.get(attrs, :error),
          ended_at: now
        ]
      )

    if count != 1, do: Arca.Repo.rollback(:not_open)

    _turn = join_threads!(athanor_id, turn, threads)

    %{step: step!(athanor_id, step.id), result: result}
  end

  # A page's call is answered in a row of its own, which no model's
  # request carries, as its call is.
  defp result_kind(%TurnStep{purpose: "page"}), do: "page_result"
  defp result_kind(%TurnStep{}), do: "tool_result"

  # A result row's payload: the call's own, the step it closes, and the
  # threads its answer carried, as the step joins them, which a deletion
  # of one of them finds the row by to blank it
  # (`Arca.ThreadStorage.delete/4`). The wire's id and name of the call it
  # answers come from the call's row where the caller gives none, as a
  # step skipped before it ran has no call in hand: a result that names no
  # call is one no brain can pair with its call.
  # arca:db-raise-ok inside the caller's transaction
  defp result_payload(athanor_id, result, step, threads) do
    payload =
      athanor_id
      |> call_identity(step)
      |> Map.merge(Map.get(result, :payload) || %{}, fn _key, row, given -> given || row end)
      |> Map.put("step_id", step.id)

    case threads |> Enum.uniq() |> Enum.sort() do
      [] -> payload
      threads -> Map.put(payload, "threads", threads)
    end
  end

  # The wire's id and name of the call a step's row records.
  # arca:db-raise-ok inside the caller's transaction
  defp call_identity(_athanor_id, %TurnStep{message_id: nil}), do: %{}

  defp call_identity(athanor_id, %TurnStep{message_id: id}) do
    from(m in Message, where: m.athanor_id == ^athanor_id and m.id == ^id)
    |> Arca.Repo.one()
    |> case do
      nil -> %{}
      row -> row |> Arca.ThreadStorage.payload() |> Map.take(["tool_call_id", "name"])
    end
  end

  # The turn's read threads joined by `threads`, in the locking
  # transaction `own!/3` ran in: the list is read and written again under
  # its write lock, so it only grows and no concurrent writer's additions
  # are lost.
  # arca:db-raise-ok inside the caller's transaction
  defp join_threads!(athanor_id, %Turn{} = turn, threads) do
    joined =
      Arca.ThreadStorage.threads_text(Arca.ThreadStorage.threads_of(turn.read_threads) ++ threads)

    if joined == turn.read_threads do
      turn
    else
      {1, _} =
        from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn.id)
        |> Arca.Repo.update_all(set: [read_threads: joined])

      %{turn | read_threads: joined}
    end
  end

  # What a step opens with: the threads it names and the read threads of
  # the turns whose words its rows carry.
  # arca:db-raise-ok inside the caller's transaction
  defp opened_threads!(athanor_id, attrs) do
    threads!(Map.get(attrs, :threads, [])) ++
      turns_threads!(athanor_id, Map.get(attrs, :threads_from, []))
  end

  # The read threads of the turns `ids` names, as each stands — of any
  # thread of the athanor, since a reply or a request carries a turn's
  # words across threads. A turn the athanor holds no row of adds nothing.
  # arca:db-raise-ok inside the caller's transaction
  defp turns_threads!(_athanor_id, []), do: []

  defp turns_threads!(athanor_id, ids) when is_list(ids) do
    from(t in Turn, where: t.athanor_id == ^athanor_id and t.id in ^ids, select: t.read_threads)
    |> Arca.Repo.all()
    |> Enum.flat_map(&Arca.ThreadStorage.threads_of/1)
  end

  defp turns_threads!(_athanor_id, _other), do: Arca.Repo.rollback(:invalid_read_threads)

  # arca:db-raise-ok inside the caller's transaction
  defp threads!(threads) when is_list(threads) do
    if Enum.all?(threads, &is_binary/1),
      do: threads,
      else: Arca.Repo.rollback(:invalid_read_threads)
  end

  # arca:db-raise-ok inside the caller's transaction
  defp threads!(_threads), do: Arca.Repo.rollback(:invalid_read_threads)

  # arca:db-raise-ok inside the caller's transaction
  defp insert_step!(athanor_id, %Turn{} = turn, attrs) do
    seq =
      Arca.Repo.one(
        from(s in TurnStep,
          where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
          select: coalesce(max(s.seq), 0)
        )
      ) + 1

    kind = Map.get(attrs, :kind, "tool")
    if kind not in @step_kinds, do: Arca.Repo.rollback({:invalid_step_kind, kind})
    purpose = Map.get(attrs, :purpose, "chat")

    if purpose not in TurnStep.purposes(),
      do: Arca.Repo.rollback({:invalid_step_purpose, purpose})

    Arca.Repo.insert!(%TurnStep{
      id: Map.get(attrs, :id) || Prima.UUID7.generate_id("stp"),
      athanor_id: athanor_id,
      turn_id: turn.id,
      seq: seq,
      kind: kind,
      purpose: purpose,
      idempotency_key: Map.get(attrs, :idempotency_key),
      tool: Map.get(attrs, :tool),
      action: Map.get(attrs, :action),
      dispatch_state: Map.get(attrs, :dispatch_state, "proposed"),
      message_id: Map.get(attrs, :message_id),
      authority_digest: Map.get(attrs, :authority_digest),
      request_digest: Map.get(attrs, :request_digest),
      recovery: Map.get(attrs, :recovery),
      excluded: encode(Map.get(attrs, :excluded)),
      child_execution_id: Map.get(attrs, :child_execution_id),
      started_at: if(Map.get(attrs, :dispatch_state) == "dispatched", do: DateTime.utc_now())
    })
  end

  # The highest seq a turn may read when it starts: its own initiating
  # message, and every unattached row or row of a settled turn.
  # arca:db-raise-ok inside the caller's transaction
  defp boundary(athanor_id, %Turn{} = turn) do
    settled = settled_turns(athanor_id, turn.thread_id)

    history =
      Arca.Repo.one(
        from(m in Message,
          where: m.athanor_id == ^athanor_id and m.thread_id == ^turn.thread_id,
          where: is_nil(m.turn_id) or m.turn_id in subquery(settled),
          select: coalesce(max(m.seq), 0)
        )
      )

    own =
      if turn.message_id do
        Arca.Repo.one(
          from(m in Message,
            where: m.athanor_id == ^athanor_id and m.id == ^turn.message_id,
            select: m.seq
          )
        ) || 0
      else
        0
      end

    max(history, own)
  end

  defp settled_turns(athanor_id, thread_id) do
    from(t in Turn,
      where: t.athanor_id == ^athanor_id and t.thread_id == ^thread_id,
      where: t.status in ^@terminal,
      select: t.id
    )
  end

  # Whether anything of the turn is still open, read in the transaction
  # that would write its end: a step proposed or dispatched, of whatever
  # kind (a page's call, an ask, a launch, a model's call, a delivery), or
  # a delivery a program still owes an answer for. A harness that said its
  # work was done asks for the end; this decides it.
  # arca:db-raise-ok inside the caller's transaction
  defp calls_pending?(athanor_id, %Turn{} = turn) do
    Arca.Repo.exists?(
      from(s in TurnStep,
        where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id,
        where: s.dispatch_state in ["proposed", "dispatched"]
      )
    ) or brain_owed?(athanor_id, turn)
  end

  # arca:db-raise-ok inside the caller's transaction
  defp brain_owed?(athanor_id, %Turn{} = turn) do
    inputs =
      Arca.Repo.all(
        from(s in TurnStep,
          where: s.athanor_id == ^athanor_id and s.turn_id == ^turn.id and s.kind == "input",
          select: {s.id, s.dispatch_state, s.message_id}
        )
      )

    progress = progress(thread!(athanor_id, turn.thread_id))
    owed = progress["owed"] || []
    delivered = MapSet.new(inputs, &elem(&1, 2))

    Enum.any?(inputs, fn {id, state, _row} -> state == "dispatched" or id in owed end) or
      Enum.any?(closed_results(athanor_id, turn), &(not MapSet.member?(delivered, &1))) or
      owed_notices(athanor_id, turn, progress) != []
  end

  # A steer is a post (`post?/2`) written into the turn after the one that
  # opened it, that no step carried yet (`consumed!/3`, `carry/3`). A post
  # a round took in waits until that round's step carries it, so one whose
  # round died first is still owed a round. A turn stopped on an uncertain
  # call goes on only on a line past the boundary its stop moved, so while
  # it is so paused a post written before the stop is none.
  # arca:db-raise-ok inside the caller's transaction
  defp steer_rows(athanor_id, %Turn{} = turn) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.turn_id == ^turn.id,
      where: is_nil(m.carried_by),
      where: ^post(turn.agent),
      order_by: [asc: m.seq]
    )
    |> steers_of(turn)
    |> Arca.Repo.all()
  end

  defp steers_of(query, %Turn{status: "paused"} = turn),
    do: from(m in query, where: m.seq > ^(turn.window_upto_seq || 0))

  defp steers_of(query, %Turn{message_id: opening}) when is_binary(opening),
    do: from(m in query, where: m.id != ^opening)

  defp steers_of(query, _turn), do: query

  # The thread's row, held until the caller's transaction ends.
  # arca:db-raise-ok inside the caller's transaction
  defp locked_thread!(athanor_id, thread_id) do
    from(c in Thread, where: c.athanor_id == ^athanor_id and c.id == ^thread_id)
    |> Arca.Repo.one()
    |> case do
      nil -> Arca.Repo.rollback(:thread_not_found)
      thread -> thread
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp turn!(athanor_id, turn_id) do
    Arca.Repo.one(from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn_id)) ||
      Arca.Repo.rollback(:turn_not_found)
  end

  # arca:db-raise-ok inside the caller's transaction
  defp step!(athanor_id, step_id) do
    Arca.Repo.one(from(s in TurnStep, where: s.athanor_id == ^athanor_id and s.id == ^step_id)) ||
      Arca.Repo.rollback(:step_not_found)
  end

  # arca:db-raise-ok inside the caller's transaction
  defp thread!(athanor_id, thread_id) do
    Arca.Repo.get_by(Thread, id: thread_id, athanor_id: athanor_id) ||
      Arca.Repo.rollback(:thread_not_found)
  end

  # The turn's standing a write runs under (the moduledoc's "The turn's
  # standing"), asked in the caller's locking transaction once the turn
  # row is taken at its fence and read again, before any step row is
  # locked: `attrs[:grant]` (`:stored` for the turn's own stamp, or a
  # grant that must be it) checked by `attrs[:verify]`. A write that must
  # stand (`:required`) is refused without both inputs; one that retires
  # the turn (`:if_stamped`) needs them only once the turn carries a
  # stamp. A start, whose turn has none yet, names the grant it is
  # admitted under, which must be its athanor's. Answers the grant the
  # check passed, nil when there was none to ask.
  # arca:db-raise-ok inside the caller's transaction
  defp standing!(%Prima.Actor{athanor_id: athanor_id}, %Turn{} = turn, attrs, need) do
    stamp = stamp(turn)

    case Arca.ExecutionStanding.inputs(attrs, fn -> stamp end) do
      {:ok, %Prima.ExecutionGrant{athanor_id: ^athanor_id} = grant, verify}
      when is_nil(stamp) or grant == stamp ->
        Arca.ExecutionStanding.verify!(grant, verify)
        grant

      {:ok, %Prima.ExecutionGrant{}, _verify} ->
        Arca.Repo.rollback(:not_standing)

      {:ok, nil, _verify} when need == :required ->
        Arca.Repo.rollback(:missing_grant)

      {:ok, nil, _verify} ->
        nil

      {:error, :missing_grant} when need == :required or not is_nil(stamp) ->
        Arca.Repo.rollback(:missing_grant)

      {:error, :missing_grant} ->
        nil
    end
  end

  # A completion reports success, so it must stand; a failure, a cancel
  # and an uncertain end retire work.
  defp required_for("completed"), do: :required
  defp required_for(_retiring), do: :if_stamped

  # The stamp a started turn carries: its athanor at the generation it was
  # admitted at. Nil for a turn only accepted.
  defp stamp(%Turn{athanor_generation: nil}), do: nil

  defp stamp(%Turn{athanor_id: athanor_id, athanor_generation: generation}) do
    case Prima.ExecutionGrant.new(athanor_id, generation) do
      {:ok, grant} -> grant
      {:error, :invalid_grant} -> nil
    end
  end

  # The first write of a runner-owned transaction: the turn row, updated on
  # the fence the runner holds, which takes the row's lock for the rest of
  # the transaction. A fence another process moved matches no row.
  # arca:db-raise-ok inside the caller's transaction
  defp own!(athanor_id, turn_id, attrs) do
    fence = held_fence!(attrs)

    case from(t in Turn,
           where: t.athanor_id == ^athanor_id and t.id == ^turn_id and t.fence == ^fence
         )
         |> Arca.Repo.update_all(set: [fence: fence]) do
      {1, _} -> turn!(athanor_id, turn_id)
      {0, _} -> Arca.Repo.rollback(:superseded)
    end
  end

  # The thread's claim, taken for a root turn that is starting. One
  # statement naming the turn and the consumed sequence the caller read,
  # so of two starts of a turn on one thread exactly one write
  # matches; a claimant that reads no sequence of its own is held only to
  # the holder. A thread this turn already holds is answered, so a start
  # retried after a crash claims what it already had.
  # arca:db-raise-ok inside the caller's transaction
  defp claim_thread!(athanor_id, %Turn{} = turn, attrs) do
    thread = thread!(athanor_id, turn.thread_id)
    if thread.retired_at, do: Arca.Repo.rollback(:thread_retired)
    expected = Map.get(attrs, :turn_seq) || thread.turn_seq || 0

    # The statement checks the retirement and the holder again, so the
    # write alone decides the claim.
    claimed =
      from(c in Thread,
        where: c.id == ^turn.thread_id and c.athanor_id == ^athanor_id,
        where: c.turn_seq == ^expected and is_nil(c.retired_at),
        where: is_nil(c.active_turn_id) or c.active_turn_id == ^turn.id
      )
      |> Arca.Repo.update_all(set: [active_turn_id: turn.id])

    case claimed do
      {1, _} ->
        :ok

      # Read the row again to say why the statement matched nothing: the
      # thread is retired, another turn holds it, or its sequence moved
      # past the one the caller read.
      {0, _} ->
        case thread!(athanor_id, turn.thread_id) do
          %Thread{retired_at: %DateTime{}} ->
            Arca.Repo.rollback(:thread_retired)

          %Thread{active_turn_id: held} when is_binary(held) ->
            Arca.Repo.rollback({:held_elsewhere, held})

          %Thread{} ->
            Arca.Repo.rollback(:stale)
        end
    end
  end

  # `own!/3` for a write keyed by one of the turn's steps.
  # arca:db-raise-ok inside the caller's transaction
  defp own_step!(athanor_id, step_id, attrs) do
    turn_id =
      Arca.Repo.one(
        from(s in TurnStep,
          where: s.athanor_id == ^athanor_id and s.id == ^step_id,
          select: s.turn_id
        )
      ) || Arca.Repo.rollback(:step_not_found)

    own!(athanor_id, turn_id, attrs)
  end

  # A host transition that takes the turn from whoever held it: the fence
  # the caller read is raised by one in the same write, so of two
  # transitions racing over one turn only the first lands.
  # arca:db-raise-ok inside the caller's transaction
  defp take!(athanor_id, turn_id, attrs) do
    fence = held_fence!(attrs)

    case from(t in Turn,
           where: t.athanor_id == ^athanor_id and t.id == ^turn_id and t.fence == ^fence
         )
         |> Arca.Repo.update_all(inc: [fence: 1]) do
      {1, _} ->
        turn!(athanor_id, turn_id)

      {0, _} ->
        Arca.Repo.rollback(:superseded)
    end
  end

  # A write of a turn in a crew member's thread that may move its room,
  # the workspace thread's state (`settle_work!/2`) or the room's archive
  # (`new_work!/2`), takes a second thread row, so it takes the athanor's
  # row after its turn and before any thread row: the order
  # `Arca.ThreadStorage.lock_threads!/2` states. Its callers are those
  # writes alone, a skip, a turn's end, its cancel, its set-downs and a
  # row it appends (an
  # acceptance that opens or steers a turn there takes `work_rows!/2`);
  # any other write of a turn takes no second
  # thread row and no athanor lock, nor does a write of a turn that is
  # over, which skips and ends nothing. A thread's kind and room never
  # change, so they are read unlocked.
  # arca:db-raise-ok inside the caller's transaction
  defp work_lock!(actor, %Turn{status: status, thread_id: thread_id}),
    do: if(status in @open, do: work_lock!(actor, thread_id), else: :ok)

  defp work_lock!(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id)
       when is_binary(thread_id) do
    crew =
      from(c in Thread,
        where: c.athanor_id == ^athanor_id and c.id == ^thread_id and c.kind == "crew"
      )

    if Arca.Repo.exists?(crew),
      do: Arca.ThreadStorage.lock_athanor!(Prima.Actor.in_athanor(actor.instance, athanor_id))

    :ok
  end

  # An acceptance that may start work in a crew member's thread clears its
  # room's archive (`new_work!/2`), a second thread row: it takes the
  # athanor's row, then the room's row and its own together, in the one
  # order (`Arca.ThreadStorage.lock_threads!/2`). Any other thread takes
  # only its own row, which the acceptance reads under its lock. A
  # thread's kind and room never change, so they are read unlocked.
  # arca:db-raise-ok inside the caller's transaction
  defp work_rows!(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id) do
    room =
      from(c in Thread,
        where: c.athanor_id == ^athanor_id and c.id == ^thread_id and c.kind == "crew",
        select: c.parent_id
      )
      |> Arca.Repo.one()

    if is_binary(room), do: Arca.ThreadStorage.lock_threads!(actor, [room, thread_id])
    :ok
  end

  # New work in `thread` takes its room, the thread itself or the room a
  # crew member's thread works under, out of the archive, by its own
  # statement in the work's transaction (`Arca.ThreadStorage.unarchive!/2`;
  # the moduledoc's "The archive"). A crew thread's caller holds the
  # athanor's row first (`work_lock!/2`).
  # arca:db-raise-ok inside the caller's transaction
  defp new_work!(%Prima.Actor{} = actor, %Thread{kind: "crew", parent_id: room})
       when is_binary(room),
       do: Arca.ThreadStorage.unarchive!(actor, room)

  defp new_work!(%Prima.Actor{} = actor, %Thread{id: id}),
    do: Arca.ThreadStorage.unarchive!(actor, id)

  @doc false
  # The one function a write that takes more than one turn takes them
  # through, in the one order: when each was accepted, then its id, the
  # order a thread's cancel always kept (`Arca.ThreadStorage.lock_threads!/2`
  # states the whole order). `turns` is a query over the turns to take, or
  # their ids; each is held until the caller's transaction ends, and their
  # ids are answered in that order. An in-transaction helper.
  @spec hold_turns!(Prima.Actor.t(), Ecto.Query.t() | [String.t()]) :: [String.t()]
  # arca:db-raise-ok inside the caller's transaction
  def hold_turns!(%Prima.Actor{} = actor, turn_ids) when is_list(turn_ids),
    do: hold_turns!(actor, from(t in Turn, where: t.id in ^turn_ids))

  # arca:db-raise-ok inside the caller's transaction
  def hold_turns!(%Prima.Actor{athanor_id: athanor_id} = actor, %Ecto.Query{} = turns)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.bound!(actor)

    from(t in turns,
      where: t.athanor_id == ^athanor_id,
      order_by: [asc: t.accepted_at, asc: t.id],
      select: t.id
    )
    |> Arca.Repo.all()
  end

  def hold_turns!(%Prima.Actor{}, _turn_ids),
    do: Arca.QueryHelpers.no_athanor!("Arca.TurnStorage.hold_turns!/2")

  # A turn that is over takes no further row or bookkeeping.
  # arca:db-raise-ok inside the caller's transaction
  defp open!(%Turn{status: status} = turn) when status in @open, do: turn
  defp open!(%Turn{}), do: Arca.Repo.rollback(:not_open)

  # The recovery limit a turn is held to: the one it stores, else the
  # policy the caller passes, which must be a positive count. A stored
  # limit is never replaced.
  # arca:db-raise-ok inside the caller's transaction
  defp recovery_limit!(%Turn{recovery_limit: limit}, _attrs) when is_integer(limit), do: limit

  defp recovery_limit!(%Turn{}, attrs) do
    case Map.get(attrs, :recovery_limit) do
      limit when is_integer(limit) and limit > 0 -> limit
      _ -> Arca.Repo.rollback(:illegal_transition)
    end
  end

  # A takeover spends one of the recoveries the turn's row stores.
  # arca:db-raise-ok inside the caller's transaction
  defp spend_recovery!(%Turn{recovery_limit: limit, recovery_attempts: spent})
       when is_integer(limit) do
    if spent >= limit, do: Arca.Repo.rollback(:recovery_exhausted), else: :ok
  end

  defp spend_recovery!(%Turn{}), do: Arca.Repo.rollback(:illegal_transition)

  # The `crew_reply` of a turn with a reply address, recorded in the
  # transaction that ends it, answering its requests (`requests_of/2`).
  # arca:db-raise-ok inside the caller's transaction
  defp replied!(_actor, %Turn{asking_thread_id: nil}, _outcome, _at, _text), do: :ok

  defp replied!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Turn{} = turn,
         outcome,
         %DateTime{} = at,
         text
       ) do
    # Recorded under the identity of the request it answers, which the
    # asking turn wrote: never the answering turn's own, so a damaged
    # child row still answers. A request gone with its room is answered
    # by nobody.
    case asked_by(athanor_id, turn.request_id) do
      {:ok, person_id, origin} ->
        reply!(
          actor,
          turn,
          outcome,
          at,
          text,
          requests_of(athanor_id, turn),
          person_id,
          origin
        )

      :gone ->
        :ok
    end
  end

  # The requests a turn with a reply address answers: the one that opened
  # it, then every request delivered into it, each named by its delivered
  # row's payload.
  # arca:db-raise-ok inside the caller's transaction
  defp requests_of(athanor_id, %Turn{} = turn) do
    delivered =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.turn_id == ^turn.id,
        where: m.sent_by != ^turn.agent and not is_nil(m.payload),
        order_by: [asc: m.seq],
        select: m.payload
      )
      |> Arca.Repo.all()
      |> Enum.flat_map(fn json ->
        case Arca.ThreadStorage.payload(%{payload: json}) do
          %{"request_id" => id} when is_binary(id) and id != "" -> [id]
          _ -> []
        end
      end)

    Enum.uniq([turn.request_id | delivered])
  end

  # arca:db-raise-ok inside the caller's transaction
  defp asked_by(athanor_id, request_id) do
    with %Message{} = row <-
           Arca.Repo.one(
             from(m in Message, where: m.athanor_id == ^athanor_id and m.id == ^request_id)
           ),
         %{"person_id" => person_id, "origin" => wire} when is_binary(person_id) <-
           Arca.ThreadStorage.payload(row),
         {:ok, origin} <- Prima.Origin.from_wire(wire) do
      {:ok, person_id, origin}
    else
      _ -> :gone
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp reply!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Turn{} = turn,
         outcome,
         at,
         text,
         requests,
         person_id,
         origin
       ) do
    record =
      Prima.OutboxRecord.crew_reply(%{
        athanor_id: athanor_id,
        turn_id: turn.id,
        ended_at: at,
        asking_thread_id: turn.asking_thread_id,
        request_ids: requests,
        member: turn.agent,
        outcome: outcome,
        text: text || "",
        person_id: person_id,
        origin: origin
      })

    :ok = Arca.Outbox.put!(Prima.Actor.in_athanor(actor.instance, athanor_id), record)
  end

  defp reply_outcome("completed"), do: "done"
  defp reply_outcome("failed"), do: "failed"
  defp reply_outcome("cancelled"), do: "cancelled"
  defp reply_outcome("uncertain"), do: "uncertain"

  # What a reply says: a completed turn's last own reply, and for any
  # other end the error that ended it.
  # arca:db-raise-ok inside the caller's transaction
  defp final_text(_athanor_id, %Turn{asking_thread_id: nil}, _status, _attrs), do: nil

  defp final_text(athanor_id, %Turn{} = turn, "completed", _attrs) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.turn_id == ^turn.id,
      where: m.kind == "text" and m.sent_by == ^turn.agent,
      order_by: [desc: m.seq],
      limit: 1,
      select: m.content
    )
    |> Arca.Repo.one()
    |> case do
      text when is_binary(text) and text != "" -> text
      _ -> "#{turn.agent} answered nothing."
    end
  end

  defp final_text(_athanor_id, %Turn{} = turn, status, attrs) do
    case Map.get(attrs, :error) do
      error when is_binary(error) and error != "" -> error
      _ -> "#{turn.agent}'s turn ended #{status}."
    end
  end

  # The program's native session a batch's `started` names, kept on the
  # thread for its next start. `commit_events/3` holds the thread's lock and
  # has refused a batch whose generation moved, so a forget committed since
  # the turn read the thread (`Arca.ThreadStorage.forget_sessions/2`,
  # `forget_session/3`) refused the batch before this write.
  # arca:db-raise-ok inside the caller's transaction
  defp keep_session!(athanor_id, %Thread{id: thread_id, brain_session: current}, session) do
    if is_binary(session) and session != "" and session != current do
      {_kept, _} =
        from(c in Thread, where: c.athanor_id == ^athanor_id and c.id == ^thread_id)
        |> Arca.Repo.update_all(set: [brain_session: session])
    end

    :ok
  end

  defp held_fence!(attrs) do
    case Map.get(attrs, :fence) do
      fence when is_integer(fence) -> fence
      _ -> Arca.Repo.rollback(:fence_required)
    end
  end

  # A steer's turn, held as the transaction's first write — the
  # order every runner-owned write follows (turn, then thread).
  # arca:db-raise-ok inside the caller's transaction
  # A steer's turn, held; a delivered request that steers a turn with no
  # reply address yet gives it one, so the turn replies to every request
  # it carries.
  # arca:db-raise-ok inside the caller's transaction
  defp steered!(athanor_id, thread_id, turn_id, nil),
    do: hold_open_turn!(athanor_id, thread_id, turn_id)

  defp steered!(athanor_id, thread_id, turn_id, %{} = address) do
    case hold_open_turn!(athanor_id, thread_id, turn_id) do
      %Turn{asking_thread_id: nil} ->
        {1, _} =
          from(t in Turn, where: t.athanor_id == ^athanor_id and t.id == ^turn_id)
          |> Arca.Repo.update_all(
            set: [
              asking_thread_id: Map.fetch!(address, :asking_thread_id),
              request_id: Map.fetch!(address, :request_id)
            ]
          )

        turn!(athanor_id, turn_id)

      %Turn{} = turn ->
        turn
    end
  end

  defp hold_open_turn!(athanor_id, thread_id, turn_id) do
    held =
      from(t in Turn,
        where: t.athanor_id == ^athanor_id and t.id == ^turn_id and t.thread_id == ^thread_id,
        where: t.status in ^@open,
        update: [set: [status: t.status]]
      )
      |> Arca.Repo.update_all([])

    case held do
      {1, _} -> turn!(athanor_id, turn_id)
      {0, _} -> Arca.Repo.rollback(:turn_over)
    end
  end

  defp encode(nil), do: nil
  defp encode(value) when is_binary(value), do: value
  defp encode(value), do: Jason.encode!(value)
end
