# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Questions do
  @moduledoc """
  Persistence for reagent questions (`Arca.Schemas.Question`) and the
  standing answers a person gives them (`Arca.Schemas.QuestionAnswer`).
  The decision, the match of a standing answer and the telemetry are
  `Sanctum.Questions`', the only caller above this layer; Arca announces
  nothing.

  ## Binding

  Every function takes the actor first. Every read, answer and deletion is
  bound to the actor's athanor, and to the actor's person or the `user_id`
  it is handed: a question's `user_id` is its recipient, whom the host
  resolves (`Sanctum.Questions`), never the asking run's actor. An actor
  with no person is `{:error, :no_person}`.
  `lock_entry!/3`, `lock_entries!/2` and `delete_entry!/4` are bound to
  the athanor only: they are steps of an entry leaving the athanor, in
  the transaction that removes its releases, which may hold no person;
  so are `purge_runs!/2` and `purge_turns!/2`, steps of a purge,
  `close_turn!/2`, a step of a turn's end or pause, `waiting_turns/2` and
  `wait_ended_since?/4`, the reads of a room's turns, `by_step/3`, a
  step's ask's read, and `entry_uses/2`, the vault's.

  ## A question's life

  `admit/2` writes a question for its recipient with the first state the
  decision chose. A run's question is written in a transaction that locks
  the run's row and checks the asking attempt is its current one and the
  run open: an ask whose run ended a moment before leaves no row. A
  turn's question names its turn and step and no run. `answer/5` decides
  an open question while its deadline is to come on the database's clock,
  and a run's under the run's lock and then the question's, the order
  every run-ending write keeps, while its attempt is current and its run
  open. A `left` question was asked of nobody watching: it is answered
  past its deadline and its run's end, reading no run, and one whose run
  was purged is deleted in its answer's transaction, since no later purge
  selects it. A standing answer closes, in its own transaction, the other
  waiting questions it covers (`answer/5`, `put_standing/3`), and an
  `open` one's run goes on by it. The writes
  that end a run close that run's own open questions in their own
  transaction (`close_run!/2`), leaving those whose deadline has passed
  and ending the rest, and answer which; a turn's one terminal write and
  the write that pauses it close the turn's open step questions so
  (`close_turn!/2`), so no card stays open and drawn whose answer would
  let nothing run; a
  run's purge (`purge_runs!/2`)
  and a thread's deletion (`purge_turns!/2`) delete the questions of what
  goes but the `left` ones, which go with their athanor; a declared
  restore ends every open one and deletes every standing allow itself
  (`Arca.SecurityTransitions`).

  An open question of a turn, its step's own or a run's it started, is a
  wait on its person, which its thread reads as needing them for as long
  as it waits (`waiting_turns/2`, `Arca.TurnStorage`'s "Workspace
  threads"): the write that opens one and the write that answers or closes
  one tells the thread's readers after its commit
  (`Arca.TurnStorage.wait_moved!/2`).

  ## Standing answers

  An answer's identity is the athanor, person, publisher, kind, name,
  line, caller (`any`, `Prima.Question.Caller.any/0`, for every caller)
  and, for a credential or secret line's allow, the own entry or share it
  allows, so one such line holds a row for each entry allowed and a
  forget (`delete_standing/2`) removes one. The kind is the entry's letter, so
  an answer given for `r:alice.x` never answers `t:alice.x`, and every
  read, match and deletion of answers names it. A new answer with the
  same identity replaces the old one; a deny for any caller also deletes
  that line's allows for single callers, in the same transaction, and an
  answer for every run of a schedule those for one run alone
  (`Prima.Question.Caller.one_run/2`), which is given its run by the claim
  of the schedule's next occurrence (`one_run!/3`) and goes at its end
  (`run_over!/3`). An entry's answers
  go in the transaction of its person's uninstall of its last installed
  release of its kind (`Arca.EntryStorage.delete_entry/5`); an entry that
  only stops registering (its manifest or folder deleted, its unit pruned)
  keeps them, so the same entry back is covered again. Every write and deletion of an entry's
  answers, and every removal of its releases, runs under the lock of its
  publisher and name (`lock_entry!/3`), one lock for every kind.
  """

  import Ecto.Query

  alias Arca.QueryHelpers
  alias Prima.Question.Caller

  alias Arca.Schemas.{
    Athanor,
    Execution,
    ExecutionAttempt,
    Question,
    QuestionAnswer,
    Thread,
    Turn
  }

  @answers ~w(allowed denied)
  # The states a question waits in for its answer.
  @waiting ~w(open left)
  @standing_fields [
    :publisher,
    :kind,
    :name,
    :line,
    :declaration_digest,
    :caller,
    :effect,
    :vault_entry_id,
    :share_id,
    :until,
    :question_ref
  ]

  # What a write replaces on its identity: everything but the identity.
  @replaced [:id, :declaration_digest, :effect, :until, :answered_at, :question_ref]

  # What follows a schedule's text in the caller of an answer for one run.
  @one_run "/%"

  @typedoc "A question or a standing answer, as a plain map."
  @type row :: map()

  @typedoc """
  A question a write closed and the state it left it in: a run-ending
  write's `ended`, or `left` when its deadline had passed; a standing
  answer's `allowed` or `denied`.
  """
  @type closed :: %{
          ref: String.t(),
          user_id: String.t(),
          deadline: DateTime.t(),
          state: String.t()
        }

  defguardp person(actor)
            when is_struct(actor, Prima.Actor) and is_binary(actor.athanor_id) and
                   actor.athanor_id != "" and is_binary(actor.user_id) and actor.user_id != ""

  defguardp athanor(actor)
            when is_struct(actor, Prima.Actor) and is_binary(actor.athanor_id) and
                   actor.athanor_id != ""

  # ---------------------------------------------------------------------------
  # Questions
  # ---------------------------------------------------------------------------

  @doc """
  Insert the question `question` (a map of the table's columns but the
  athanor, when it opened and who decided it, which are the actor's, the
  database's clock or none; its `user_id` is its recipient) with the
  first state the decision chose. A run's question is keyed by
  `(attempt_id, ask_no)` and written in a transaction that locks the
  run's row and checks the attempt is its current one and the run open; a
  turn's names its turn and step and leaves the run's columns null. Every
  admitted row is stamped `opened_at` with the database's clock, and a
  decided first state `decided_at` with the same time.

  `{:ok, row}`; `{:error, :closed}` when the run has ended or another
  attempt owns it; `{:error, :exists}` when the key
  `(attempt_id, ask_no)` is taken; `{:error, {:invalid, errors}}` for a
  row outside the table's rules.
  """
  @spec admit(Prima.Actor.t(), map()) :: {:ok, row()} | {:error, term()}
  def admit(actor, question) when person(actor) and is_map(question) do
    Arca.Repo.Errors.on_file(actor, "Arca.Questions.admit", fn ->
      Arca.Repo.locking_transaction(fn ->
        now = Arca.ServerMetaStorage.now!()

        changeset =
          question
          |> Map.take(Question.__schema__(:fields))
          |> Map.drop([:decided_by, :decided_at])
          |> Map.merge(%{athanor_id: actor.athanor_id, opened_at: now})
          |> decided_at(now)
          |> Question.admit_changeset()

        with :ok <- valid(changeset),
             :ok <- attempt_current(actor.athanor_id, changeset.changes),
             :ok <- key_free(actor.athanor_id, changeset.changes) do
          insert(changeset)
        end
        |> moved(actor)
        |> Arca.Repo.committed()
      end)
    end)
    |> Arca.Data.project()
  end

  def admit(actor, question) when athanor(actor) and is_map(question), do: {:error, :no_person}
  def admit(%Prima.Actor{}, question) when is_map(question), do: {:error, :no_athanor}

  # The question just written, its thread told where it waits.
  defp moved({:ok, %Question{state: "open"} = row}, actor) do
    turns_told!(actor, [row])
    {:ok, row}
  end

  defp moved(answer, _actor), do: answer

  # The readers of the threads of the turns these questions are of, told
  # that a wait there began or ended: a step's question names its turn, a
  # run's the run that carries it; one no turn started tells nobody.
  # arca:db-raise-ok inside the caller's transaction
  defp turns_told!(actor, questions) do
    runs = for %{execution_id: id} when is_binary(id) <- questions, do: id

    of_runs =
      from(e in Execution, where: e.id in ^runs and not is_nil(e.turn_id), select: e.turn_id)
      |> QueryHelpers.where_tenant(actor)
      |> Arca.Repo.all()

    for(%{turn_id: id} when is_binary(id) <- questions, do: id)
    |> Enum.concat(of_runs)
    |> Enum.uniq()
    |> Enum.each(&Arca.TurnStorage.wait_moved!(actor, &1))
  end

  defp decided_at(%{state: state} = attrs, _now) when state in @waiting, do: attrs
  defp decided_at(attrs, now), do: Map.put(attrs, :decided_at, now)

  defp valid(%Ecto.Changeset{valid?: true}), do: :ok
  defp valid(changeset), do: {:error, Arca.Data.invalid(changeset)}

  # The run's row under lock, then its attempt: the order every execution
  # write keeps, so an admission and the run's end serialize. A turn's
  # question names no run.
  # arca:db-raise-ok inside the caller's transaction
  defp attempt_current(_athanor_id, %{turn_id: _turn}), do: :ok

  defp attempt_current(athanor_id, %{execution_id: execution_id, attempt_id: attempt_id}) do
    case lock_run(athanor_id, execution_id) do
      %Execution{current_attempt: ^attempt_id} ->
        if attempt_open?(athanor_id, execution_id, attempt_id),
          do: :ok,
          else: {:error, :closed}

      _ended_or_moved ->
        {:error, :closed}
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp lock_run(athanor_id, execution_id) do
    from(e in Execution,
      where:
        e.athanor_id == ^athanor_id and e.id == ^execution_id and
          e.status in ^Prima.ExecutionState.open_statuses()
    )
    |> Arca.Repo.one()
  end

  # arca:db-raise-ok inside the caller's transaction
  defp attempt_open?(athanor_id, execution_id, attempt_id) do
    from(a in ExecutionAttempt,
      where:
        a.athanor_id == ^athanor_id and a.attempt == ^attempt_id and
          a.execution_id == ^execution_id and
          a.state in ^Prima.ExecutionState.open_attempt_states()
    )
    |> Arca.Repo.exists?()
  end

  # arca:db-raise-ok inside the caller's transaction
  defp key_free(_athanor_id, %{turn_id: _turn}), do: :ok

  defp key_free(athanor_id, %{attempt_id: attempt_id, ask_no: ask_no}) do
    if Arca.Repo.exists?(keyed(athanor_id, attempt_id, ask_no)),
      do: {:error, :exists},
      else: :ok
  end

  # A racing admission of the same key loses on the unique index and is
  # answered as the key being taken.
  # arca:db-raise-ok inside the caller's transaction
  defp insert(changeset) do
    case Arca.Repo.insert(changeset) do
      {:ok, row} ->
        {:ok, row}

      {:error, %Ecto.Changeset{errors: errors} = changeset} ->
        if Enum.any?(errors, fn {_field, {_message, meta}} -> meta[:constraint] == :unique end),
          do: {:error, :exists},
          else: {:error, Arca.Data.invalid(changeset)}
    end
  end

  defp keyed(athanor_id, attempt_id, ask_no) do
    from(q in Question,
      where: q.athanor_id == ^athanor_id and q.attempt_id == ^attempt_id and q.ask_no == ^ask_no
    )
  end

  @doc """
  The question the key `(attempt_id, ask_no)` names for its recipient
  `user_id`: `{:ok, row}` or `{:error, :not_found}`.
  """
  @spec by_key(Prima.Actor.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, row()} | {:error, term()}
  def by_key(actor, user_id, attempt_id, ask_no)
      when person(actor) and is_binary(user_id) and is_binary(attempt_id) and is_integer(ask_no) do
    Arca.Repo.Errors.on_file(actor, "Arca.Questions.by_key", fn ->
      keyed(actor.athanor_id, attempt_id, ask_no)
      |> where([q], q.user_id == ^user_id)
      |> Arca.Repo.one()
      |> found()
    end)
    |> Arca.Data.project()
  end

  def by_key(actor, _user_id, _attempt_id, _ask_no) when athanor(actor), do: {:error, :no_person}
  def by_key(%Prima.Actor{}, _user_id, _attempt_id, _ask_no), do: {:error, :no_athanor}

  @doc """
  The newest question of the turn `turn_id`'s step `step_id` in the
  actor's athanor, its state and answer with it: `{:ok, row}` or
  `{:error, :not_found}`. The read a step's ask makes before it asks
  again; bound to the athanor alone, as the turn is.
  """
  @spec by_step(Prima.Actor.t(), String.t(), String.t()) :: {:ok, row()} | {:error, term()}
  def by_step(actor, turn_id, step_id)
      when athanor(actor) and is_binary(turn_id) and is_binary(step_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.Questions.by_step", fn ->
      Question
      |> QueryHelpers.where_tenant(actor)
      |> where([q], q.turn_id == ^turn_id and q.step_id == ^step_id)
      |> order_by([q], desc: q.opened_at, desc: q.ref)
      |> limit(1)
      |> Arca.Repo.one()
      |> found()
    end)
    |> Arca.Data.project()
  end

  def by_step(%Prima.Actor{}, _turn_id, _step_id), do: {:error, :no_athanor}

  @doc """
  The standing allows in the actor's athanor that name one of its own
  vault entries and stand at `now` (no `until`, or one to come), every
  person's: each `%{vault_entry_id, publisher, kind, name, caller}`, by
  entry, asker and caller. The vault's read of what draws on its entries;
  bound to the athanor alone, as the entries are.
  """
  @spec entry_uses(Prima.Actor.t(), DateTime.t()) :: {:ok, [row()]} | {:error, term()}
  def entry_uses(actor, %DateTime{} = now) when athanor(actor) do
    Arca.Repo.Errors.on_file(actor, "Arca.Questions.entry_uses", fn ->
      {:ok,
       QuestionAnswer
       |> QueryHelpers.where_tenant(actor)
       |> where([a], a.effect == "allow" and not is_nil(a.vault_entry_id))
       |> where([a], is_nil(a.until) or a.until > ^now)
       |> distinct(true)
       |> select([a], %{
         vault_entry_id: a.vault_entry_id,
         publisher: a.publisher,
         kind: a.kind,
         name: a.name,
         caller: a.caller
       })
       |> order_by([a],
         asc: a.vault_entry_id,
         asc: a.kind,
         asc: a.publisher,
         asc: a.name,
         asc: a.caller
       )
       |> Arca.Repo.all()}
    end)
  end

  def entry_uses(%Prima.Actor{}, %DateTime{}), do: {:error, :no_athanor}

  @doc "The question `ref`: `{:ok, row}` or `{:error, :not_found}`."
  @spec get(Prima.Actor.t(), String.t()) :: {:ok, row()} | {:error, term()}
  def get(actor, ref) when person(actor) and is_binary(ref) do
    Arca.Repo.Errors.on_file(actor, "Arca.Questions.get", fn ->
      actor |> own(ref) |> Arca.Repo.one() |> found()
    end)
    |> Arca.Data.project()
  end

  def get(actor, _ref) when athanor(actor), do: {:error, :no_person}
  def get(%Prima.Actor{}, _ref), do: {:error, :no_athanor}

  @doc """
  The person's questions that wait, `open` and `left`, in the actor's
  athanor, soonest deadline first.
  """
  @spec list_open(Prima.Actor.t(), String.t()) :: {:ok, [row()]} | {:error, term()}
  def list_open(actor, user_id) when person(actor) and is_binary(user_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.Questions.list_open", fn ->
      {:ok,
       Question
       |> QueryHelpers.where_tenant(actor)
       |> where([q], q.user_id == ^user_id and q.state in @waiting)
       |> order_by([q], asc: q.deadline, asc: q.ref)
       |> Arca.Repo.all()}
    end)
    |> Arca.Data.project()
  end

  def list_open(actor, _user_id) when athanor(actor), do: {:error, :no_person}
  def list_open(%Prima.Actor{}, _user_id), do: {:error, :no_athanor}

  @doc """
  The title of the thread each of the actor's waiting questions `refs` is
  asked from, `%{ref => title}`: the thread of the turn that asks, or that
  the asking run belongs to, and for a crew member's turn the room its
  thread is under. A question no turn asked has none.
  """
  @spec thread_titles(Prima.Actor.t(), [String.t()]) ::
          {:ok, %{String.t() => String.t()}} | {:error, term()}
  def thread_titles(actor, refs) when person(actor) and is_list(refs) do
    Arca.Repo.Errors.on_file(actor, "Arca.Questions.thread_titles", fn ->
      titles =
        from(q in Question,
          left_join: e in Execution,
          on: e.id == q.execution_id and e.athanor_id == q.athanor_id,
          join: t in Turn,
          on: t.id == coalesce(q.turn_id, e.turn_id) and t.athanor_id == q.athanor_id,
          join: c in Thread,
          on: c.id == t.thread_id and c.athanor_id == q.athanor_id,
          left_join: r in Thread,
          on: r.id == c.parent_id and r.athanor_id == q.athanor_id,
          where: q.athanor_id == ^actor.athanor_id and q.ref in ^refs,
          select: {q.ref, coalesce(r.title, c.title)}
        )
        |> Arca.Repo.all()

      {:ok, Map.new(titles)}
    end)
  end

  def thread_titles(actor, _refs) when athanor(actor), do: {:error, :no_person}
  def thread_titles(%Prima.Actor{}, _refs), do: {:error, :no_athanor}

  @doc """
  Answer the question `ref` with `answer` (`"allowed"` or `"denied"`),
  decided by the actor's person on the database's clock, and, when
  `standing` is not nil, write that standing answer (a map of
  `question_answers`' columns, `put_standing/3`'s) naming `ref` as the
  question it came from. `opts[:entry]` (optional), `%{vault_entry_id: id}`
  or `%{share_id: id}`, is the entry an allow chose for a credential or
  secret question: it replaces the one the question named. An `open`
  question is answered while its
  deadline is to come, and a run's under the run's lock, then the
  question's, while its attempt is current and its run open. A `left`
  one is answered whenever it is still `left`, reading no run; one whose
  run was purged is deleted in this transaction. The standing answer
  closes the other waiting questions it covers (`put_standing/3`).
  `opts[:verify]` (required) then runs in the same transaction: `:ok`,
  or `{:error, reason}`, which rolls every write back and is answered.

  `{:ok, row}`, with `covered` the questions the standing answer closed
  (`t:closed/0`); `{:error, :closed}` when the question can no longer be
  answered; `{:error, :not_found}` when `ref` is not the actor's;
  `{:error, {:invalid, errors}}` for a standing answer outside the
  table's rules; or the closure's refusal.
  """
  @spec answer(Prima.Actor.t(), String.t(), String.t(), map() | nil, keyword()) ::
          {:ok, row()} | {:error, term()}
  def answer(actor, ref, answer, standing, opts)
      when person(actor) and is_binary(ref) and answer in @answers and
             (is_nil(standing) or is_map(standing)) and is_list(opts) do
    verify = Keyword.fetch!(opts, :verify)
    chosen = chosen(answer, Keyword.get(opts, :entry))

    Arca.Repo.Errors.on_file(actor, "Arca.Questions.answer", fn ->
      Arca.Repo.locking_transaction(fn ->
        if standing, do: lock_standing!(actor, standing)

        with {:ok, question} <- found(Arca.Repo.one(own(actor, ref))),
             :ok <- answerable(actor, question),
             {:ok, answered} <- decide(actor, question, answer, chosen),
             {:ok, covered} <- stand(actor, standing, ref),
             :ok <- verify.(),
             :ok <- purged_run_goes(actor, question) do
          if question.state == "open", do: turns_told!(actor, [question])
          {:ok, {answered, covered}}
        end
        |> Arca.Repo.committed()
      end)
    end)
    |> Arca.Data.project()
    |> with_covered()
  end

  def answer(actor, _ref, _answer, _standing, _opts) when athanor(actor), do: {:error, :no_person}

  def answer(%Prima.Actor{}, _ref, _answer, _standing, _opts), do: {:error, :no_athanor}

  # A left question waits for its recipient alone: no deadline, attempt or
  # run holds it, so none is read. An open one: a run's row, then the
  # question's, each under lock, then the checks read under both; a turn's
  # names no run.
  # arca:db-raise-ok inside the caller's transaction
  defp answerable(actor, %Question{state: "left"} = question) do
    case locked(actor, question) do
      %Question{state: "left"} -> :ok
      _moved -> {:error, :closed}
    end
  end

  defp answerable(actor, %Question{} = question) do
    run = if question.execution_id, do: lock_run(actor.athanor_id, question.execution_id)
    locked = locked(actor, question)

    cond do
      is_nil(locked) or locked.state != "open" -> {:error, :closed}
      DateTime.compare(locked.deadline, Arca.ServerMetaStorage.now!()) != :gt -> {:error, :closed}
      is_nil(locked.execution_id) -> :ok
      is_nil(run) or run.current_attempt != locked.attempt_id -> {:error, :closed}
      not attempt_open?(actor.athanor_id, run.id, locked.attempt_id) -> {:error, :closed}
      true -> :ok
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp locked(actor, question) do
    own(actor, question.ref)
    |> QueryHelpers.where_tenant(actor)
    |> Arca.Repo.one()
  end

  # A left question whose run's row is gone: no purge selects it again, so
  # its answer takes it.
  # arca:db-raise-ok inside the caller's transaction
  defp purged_run_goes(actor, %Question{state: "left", execution_id: execution_id} = question)
       when is_binary(execution_id) do
    run =
      from(e in Execution, where: e.id == ^execution_id)
      |> QueryHelpers.where_tenant(actor)

    unless Arca.Repo.exists?(run), do: Arca.Repo.delete_all(own(actor, question.ref))
    :ok
  end

  defp purged_run_goes(_actor, _question), do: :ok

  # The entry columns an allow writes: the chosen entry, the other cleared;
  # nothing for a denial or an allow that chose none.
  defp chosen("allowed", %{vault_entry_id: id}) when is_binary(id),
    do: [vault_entry_id: id, share_id: nil]

  defp chosen("allowed", %{share_id: id}) when is_binary(id),
    do: [vault_entry_id: nil, share_id: id]

  defp chosen(_answer, _none), do: []

  # arca:db-raise-ok inside the caller's transaction
  defp decide(actor, question, answer, chosen) do
    {1, [answered]} =
      own(actor, question.ref)
      |> where([q], q.state in @waiting)
      |> select([q], q)
      |> Arca.Repo.update_all(
        set:
          [state: answer, decided_by: actor.user_id, decided_at: Arca.ServerMetaStorage.now!()] ++
            chosen
      )

    {:ok, answered}
  end

  defp stand(_actor, nil, _ref), do: {:ok, []}

  defp stand(actor, standing, ref) do
    case put_standing_in(actor, Map.put(standing, :question_ref, ref)) do
      {:ok, _row, covered} -> {:ok, covered}
      {:error, _} = refused -> refused
    end
  end

  # A write's row with the questions its standing answer closed beside it.
  defp with_covered({:ok, {row, covered}}), do: {:ok, Map.put(row, :covered, covered)}
  defp with_covered(refused), do: refused

  defp own(actor, ref) do
    Question
    |> QueryHelpers.where_tenant(actor)
    |> where([q], q.ref == ^ref and q.user_id == ^actor.user_id)
  end

  @doc """
  The distinct callers the person's questions for the entry `publisher`,
  `kind` and `name` have had, sorted.
  """
  @spec callers(Prima.Actor.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, term()}
  def callers(actor, user_id, publisher, kind, name)
      when person(actor) and is_binary(user_id) and is_binary(publisher) and is_binary(kind) and
             is_binary(name) do
    Arca.Repo.Errors.on_file(actor, "Arca.Questions.callers", fn ->
      rows =
        Question
        |> QueryHelpers.where_tenant(actor)
        |> where([q], q.user_id == ^user_id)
        |> distinct(true)
        |> select([q], {q.reagent_ref, q.caller})
        |> Arca.Repo.all()

      {:ok,
       for {ref, caller} <- rows, asked_by?(ref, publisher, kind, name), uniq: true do
         caller
       end
       |> Enum.sort()}
    end)
  end

  def callers(actor, _user_id, _publisher, _kind, _name) when athanor(actor),
    do: {:error, :no_person}

  def callers(%Prima.Actor{}, _user_id, _publisher, _kind, _name), do: {:error, :no_athanor}

  # A question names the reagent that asks by its reference, whose kind,
  # publisher and name must all be the entry's.
  defp asked_by?(ref, publisher, kind, name) do
    match?(
      {:ok, %Prima.EntryRef{kind: ^kind, namespace: ^publisher, name: ^name}},
      Prima.EntryRef.parse(ref)
    )
  end

  # ---------------------------------------------------------------------------
  # Standing answers
  # ---------------------------------------------------------------------------

  @doc """
  The person's standing answers for the entry `publisher`, `kind` and
  `name`: those that stand now, with no `until` or one to come.
  """
  @spec standing(Prima.Actor.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, [row()]} | {:error, term()}
  def standing(actor, user_id, publisher, kind, name)
      when person(actor) and is_binary(user_id) and is_binary(publisher) and is_binary(kind) and
             is_binary(name) do
    now = DateTime.utc_now()

    Arca.Repo.Errors.on_file(actor, "Arca.Questions.standing", fn ->
      {:ok,
       QuestionAnswer
       |> QueryHelpers.where_tenant(actor)
       |> where(
         [a],
         a.user_id == ^user_id and a.publisher == ^publisher and a.kind == ^kind and
           a.name == ^name
       )
       |> where([a], is_nil(a.until) or a.until > ^now)
       |> order_by([a], asc: a.line, asc: a.caller, asc: a.id)
       |> Arca.Repo.all()}
    end)
    |> Arca.Data.project()
  end

  def standing(actor, _user_id, _publisher, _kind, _name) when athanor(actor),
    do: {:error, :no_person}

  def standing(%Prima.Actor{}, _user_id, _publisher, _kind, _name), do: {:error, :no_athanor}

  @doc """
  Write the standing answer `standing` (a map of `question_answers`'
  columns: `publisher`, `kind`, `name`, `line`, `declaration_digest`,
  `caller`, `effect`, for a credential or secret line's allow its
  `vault_entry_id` or `share_id`, `until` and `question_ref`; the athanor and person are
  the actor's, the id is minted here and the time is the database's
  clock), replacing the answer of the same identity, and, when it is a
  deny for any caller, deleting that line's allows for single callers.
  In the same transaction it closes the person's waiting questions it
  covers: those of its asker and line, of its caller (every caller's, for
  an answer for any), and for an allow of an `ask` line, those asked in
  the words it was given under. For an allow naming an entry, a `left`
  one names that entry or none, and an `open` one, whose run goes on by
  it, names that entry itself: an `open` question naming none may be one
  a new call would be asked again, its run having named an entry since
  gone or several being allowed, so it waits for its own answer. An
  `open` one is closed only while it can be answered (`answer/5`). Each
  is decided as the answer decides, naming it, as a question a standing
  answer covered at its admission is; one whose run was purged is
  deleted, since no later purge selects it.
  `opts[:verify]` (required) then runs in the same transaction: `:ok`, or
  `{:error, reason}`, which rolls the write back and is answered.

  `{:ok, row}`, with `covered` the questions it closed (`t:closed/0`);
  `{:error, {:invalid, errors}}`, or the closure's refusal.
  """
  @spec put_standing(Prima.Actor.t(), map(), keyword()) :: {:ok, row()} | {:error, term()}
  def put_standing(actor, standing, opts)
      when person(actor) and is_map(standing) and is_list(opts) do
    verify = Keyword.fetch!(opts, :verify)

    Arca.Repo.Errors.on_file(actor, "Arca.Questions.put_standing", fn ->
      Arca.Repo.locking_transaction(fn ->
        lock_standing!(actor, standing)

        with {:ok, row, covered} <- put_standing_in(actor, standing),
             :ok <- verify.() do
          {:ok, {row, covered}}
        end
        |> Arca.Repo.committed()
      end)
    end)
    |> Arca.Data.project()
    |> with_covered()
  end

  def put_standing(actor, _standing, _opts) when athanor(actor), do: {:error, :no_person}

  def put_standing(%Prima.Actor{}, _standing, _opts), do: {:error, :no_athanor}

  # One statement on the identity: an upsert on its unique index, so a
  # second write of one identity waits for the first and replaces it, and
  # neither is lost or refused. A credential or secret line's allows name
  # their entries and its deny none, so the identity alone does not replace the
  # other effect: the answer then deletes its caller's answers of the
  # other effect for the line, and a deny for any caller every allow of
  # the line, in the same transaction; one written after it stands.
  # arca:db-raise-ok inside the caller's transaction
  defp put_standing_in(actor, standing) do
    changeset =
      standing
      |> Map.take(@standing_fields)
      |> Map.merge(%{
        id: Prima.UUID7.generate_id("qan"),
        athanor_id: actor.athanor_id,
        user_id: actor.user_id,
        answered_at: Arca.ServerMetaStorage.now!()
      })
      |> QuestionAnswer.changeset()

    if changeset.valid? do
      {:ok, stored} =
        Arca.Repo.insert(changeset,
          on_conflict: {:replace, @replaced},
          conflict_target: identity(),
          returning: true
        )

      _ = Arca.Repo.delete_all(overruled(stored))
      {:ok, stored, cover_waiting!(actor, stored)}
    else
      {:error, Arca.Data.invalid(changeset)}
    end
  end

  # The person's waiting questions the standing answer `stored` covers,
  # decided by it as an admission it covers is (`put_standing/3`), and
  # answered (`t:closed/0`). A question names its asker by its versioned
  # reference, read here as `callers/5` reads it.
  # arca:db-raise-ok inside the caller's transaction
  defp cover_waiting!(actor, stored) do
    covered =
      Question
      |> QueryHelpers.where_tenant(actor)
      |> where(
        [q],
        q.user_id == ^stored.user_id and q.line == ^stored.line and q.state in @waiting
      )
      |> of_caller(stored.caller)
      |> of_entry(stored)
      |> Arca.Repo.all()
      |> Enum.filter(
        &(asked_by?(&1.reagent_ref, stored.publisher, stored.kind, stored.name) and
            same_words?(&1, stored) and goes_on?(actor, &1, stored))
      )

    refs = Enum.map(covered, & &1.ref)
    state = decided(stored.effect)

    _ =
      Question
      |> QueryHelpers.where_tenant(actor)
      |> where([q], q.ref in ^refs and q.state in @waiting)
      |> Arca.Repo.update_all(
        set:
          [
            state: state,
            standing_answer_id: stored.id,
            decided_at: Arca.ServerMetaStorage.now!()
          ] ++ entry_set(stored)
      )

    runs = for %{execution_id: id} <- covered, is_binary(id), uniq: true, do: id

    standing =
      from(e in Execution, where: e.id in ^runs, select: e.id)
      |> QueryHelpers.where_tenant(actor)
      |> Arca.Repo.all()

    _ =
      Question
      |> QueryHelpers.where_tenant(actor)
      |> where([q], q.ref in ^refs and q.execution_id in ^(runs -- standing))
      |> Arca.Repo.delete_all()

    turns_told!(actor, Enum.filter(covered, &(&1.state == "open")))

    covered
    |> Enum.map(&%{ref: &1.ref, user_id: &1.user_id, deadline: &1.deadline, state: state})
    |> Enum.sort_by(& &1.ref)
  end

  # An allow of an `ask` line stands for the words it was given under; a
  # deny stays whatever the words, and every other line is its own words.
  defp same_words?(_question, %{effect: "deny"}), do: true

  defp same_words?(question, stored) do
    case Prima.Question.Line.decode(question.line) do
      {:ok, {:ask, action}} ->
        words = %{name: action, title: question.title}
        Prima.Manifest.Asks.digest(words) == stored.declaration_digest

      _line ->
        true
    end
  end

  # An `open` question's run goes on by the answer that closes it, so it is
  # closed only where a new call would be let through or refused unasked:
  # while it can be answered, and for an allow of an entry, when it names
  # that entry.
  # arca:db-raise-ok inside the caller's transaction
  defp goes_on?(_actor, %Question{state: "left"}, _stored), do: true

  defp goes_on?(actor, %Question{state: "open"} = question, stored) do
    entryless? = is_nil(stored.vault_entry_id) and is_nil(stored.share_id)

    (stored.effect == "deny" or entryless? or
       (is_binary(stored.vault_entry_id) and question.vault_entry_id == stored.vault_entry_id)) and
      answerable(actor, question) == :ok
  end

  # An answer for any caller covers every caller's question.
  defp of_caller(query, caller) do
    if caller == Caller.any(),
      do: query,
      else: where(query, [q], q.caller == ^caller)
  end

  # An allow naming an entry covers a question naming it or none; a deny,
  # and an allow of a line with no entry, every one. An allow naming a
  # share covers no visit's question: a visit's run uses its owner's own
  # entries alone (`Sanctum.Questions`, where a visit's run reads its line).
  defp of_entry(query, %{effect: "allow", vault_entry_id: id}) when is_binary(id),
    do:
      where(
        query,
        [q],
        q.vault_entry_id == ^id or (is_nil(q.vault_entry_id) and is_nil(q.share_id))
      )

  defp of_entry(query, %{effect: "allow", share_id: id}) when is_binary(id),
    do:
      where(
        query,
        [q],
        is_nil(q.visitor_id) and
          (q.share_id == ^id or (is_nil(q.vault_entry_id) and is_nil(q.share_id)))
      )

  defp of_entry(query, _deny_or_no_entry), do: query

  defp decided("allow"), do: "allowed"
  defp decided("deny"), do: "denied"

  # The entry columns a covered question takes: an allow's own entry or
  # share; a deny names none and leaves the question's.
  defp entry_set(%{effect: "allow", vault_entry_id: id}) when is_binary(id),
    do: [vault_entry_id: id, share_id: nil]

  defp entry_set(%{effect: "allow", share_id: id}) when is_binary(id),
    do: [vault_entry_id: nil, share_id: id]

  defp entry_set(_stored), do: []

  # A standing answer's entry lock; one that names no entry is refused by
  # its changeset, under no lock.
  # arca:db-raise-ok inside the caller's transaction
  defp lock_standing!(actor, standing) do
    case {Map.get(standing, :publisher), Map.get(standing, :name)} do
      {publisher, name} when is_binary(publisher) and is_binary(name) ->
        lock_entry!(actor, publisher, name)

      _incomplete ->
        :ok
    end
  end

  # `question_answers_line_index`: an absent entry or share reads as empty.
  defp identity do
    {:unsafe_fragment,
     "(athanor_id, user_id, publisher, kind, name, line, caller, " <>
       "COALESCE(vault_entry_id, ''), COALESCE(share_id, ''))"}
  end

  # The line's answers the answer `row` overrules: its caller's of the other
  # effect, whatever was given for one run of its caller alone, and for a
  # deny for any caller every caller's allows.
  defp overruled(%{effect: effect, caller: caller} = row) do
    if effect == "deny" and caller == Caller.any(),
      do: from(a in same_line(row), where: a.effect == "allow"),
      else:
        from(a in same_line(row),
          where:
            (a.effect != ^effect and a.caller == ^caller) or like(a.caller, ^(caller <> @one_run))
        )
  end

  defp same_line(row) do
    from(a in QuestionAnswer,
      where:
        a.athanor_id == ^row.athanor_id and a.user_id == ^row.user_id and
          a.publisher == ^row.publisher and a.kind == ^row.kind and a.name == ^row.name and
          a.line == ^row.line
    )
  end

  @doc "Remove the person's standing answer `id`: `:ok`, or `{:error, :not_found}`."
  @spec delete_standing(Prima.Actor.t(), String.t()) :: :ok | {:error, term()}
  def delete_standing(actor, id) when person(actor) and is_binary(id) do
    owned =
      QuestionAnswer
      |> QueryHelpers.where_tenant(actor)
      |> where([a], a.id == ^id and a.user_id == ^actor.user_id)

    Arca.Repo.Errors.on_file(actor, "Arca.Questions.delete_standing", fn ->
      Arca.Repo.locking_transaction(fn ->
        # The row's entry names the lock; the deletion is made under it, so
        # a removal under way has taken the row first or finds it gone.
        with %{publisher: publisher, name: name} <-
               owned |> select([a], %{publisher: a.publisher, name: a.name}) |> Arca.Repo.one(),
             :ok <- lock_entry!(actor, publisher, name),
             {1, _} <- Arca.Repo.delete_all(owned) do
          {:ok, :ok}
        else
          _gone -> {:error, :not_found}
        end
        |> Arca.Repo.committed()
      end)
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, _} = refused -> refused
    end
  end

  def delete_standing(actor, _id) when athanor(actor), do: {:error, :no_person}
  def delete_standing(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc """
  Give the standing answers for the next run of `schedule_id` to its
  occurrence `occurrence_id`, inside the transaction that claims it: they
  are that run's from then on, and no other's.
  """
  @spec one_run!(Prima.Actor.t(), String.t(), String.t()) :: :ok
  # arca:db-raise-ok inside the claim's transaction
  def one_run!(actor, schedule_id, occurrence_id) when athanor(actor) do
    schedule = Caller.encode({:schedule, schedule_id})

    actor
    |> of_one_run(Caller.one_run(schedule))
    |> Arca.Repo.update_all(set: [caller: Caller.one_run(schedule, occurrence_id)])

    :ok
  end

  @doc "Remove the standing answers given to an occurrence, inside the transaction that ends it."
  @spec run_over!(Prima.Actor.t(), String.t(), String.t()) :: :ok
  # arca:db-raise-ok inside the end's transaction
  def run_over!(actor, schedule_id, occurrence_id) when athanor(actor) do
    actor
    |> of_one_run(Caller.one_run(Caller.encode({:schedule, schedule_id}), occurrence_id))
    |> Arca.Repo.delete_all()

    :ok
  end

  defp of_one_run(actor, caller),
    do: QuestionAnswer |> QueryHelpers.where_tenant(actor) |> where([a], a.caller == ^caller)

  @doc """
  Take the lock of the entries named `publisher` and `name` in the actor's
  athanor, of every kind (`Arca.Repo.transaction_lock/1`), until the
  caller's transaction ends, before it reads or writes anything else of
  them. One lock for every kind, so a removal that names no kind takes
  the same lock as one that names it.

  Every write and deletion of an entry's standing answers takes it
  (`put_standing/3`, `answer/5` with a standing answer, `delete_standing/2`),
  and so does every removal of its releases (`Arca.EntryStorage`), so
  all of them run one at a time for one name, whatever answer rows exist
  yet: a removal decides whether a release of the kind remains, and
  deletes the answers, with no answer written or deleted beside it. The
  database's one write lock, which every writing transaction holds from
  its start, already serializes every writer, so the lock takes no
  statement. A transaction that takes several takes them in key order
  (`lock_entries!/2`).
  """
  @spec lock_entry!(Prima.Actor.t(), String.t(), String.t()) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def lock_entry!(actor, publisher, name)
      when athanor(actor) and is_binary(publisher) and is_binary(name),
      do: lock_entries!(actor, [{publisher, name}])

  @doc "`lock_entry!/3` for each `{publisher, name}` of `names`, in key order."
  @spec lock_entries!(Prima.Actor.t(), [{String.t(), String.t()}]) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def lock_entries!(actor, names) when athanor(actor) and is_list(names) do
    names
    |> Enum.map(fn {publisher, name} -> entry_key(actor.athanor_id, publisher, name) end)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.each(&Arca.Repo.transaction_lock/1)
  end

  # The lock's key: 64 bits of a digest of the athanor, publisher and name,
  # none of which holds a NUL. Two names whose keys collide only wait for
  # each other.
  defp entry_key(athanor_id, publisher, name) do
    <<key::signed-64, _rest::binary>> =
      :crypto.hash(
        :sha256,
        Enum.join(["arca:question_entry", athanor_id, publisher, name], <<0>>)
      )

    key
  end

  @doc """
  Delete every standing answer of the entry `publisher`, `kind` and
  `name` in the actor's athanor, whoever gave it, inside the caller's
  transaction: the transaction removed its last installed release of that
  kind (`Arca.EntryStorage`). Answers the count.
  """
  @spec delete_entry!(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          non_neg_integer()
  # arca:db-raise-ok inside the caller's transaction
  def delete_entry!(actor, publisher, kind, name)
      when athanor(actor) and is_binary(publisher) and is_binary(kind) and is_binary(name) do
    Arca.Repo.Errors.bound!(actor)

    {count, _} = actor |> entry_answers(publisher, kind, name) |> Arca.Repo.delete_all()
    count
  end

  defp entry_answers(actor, publisher, kind, name) do
    QuestionAnswer
    |> QueryHelpers.where_tenant(actor)
    |> where([a], a.publisher == ^publisher and a.kind == ^kind and a.name == ^name)
  end

  # ---------------------------------------------------------------------------
  # The writes that end a run or a turn
  # ---------------------------------------------------------------------------

  @doc """
  Close the open questions of the run `execution_id`, never another run's,
  inside the transaction of the write that ends it, and answer them
  (`t:closed/0`), by ref. A question whose deadline has passed, on the
  database's clock, is left, as an unwatched run's is: it waits on its
  recipient's screens for always or no, which the next run reads. Any
  other is ended.
  """
  @spec close_run!(Prima.Actor.t(), String.t()) :: [closed()]
  # arca:db-raise-ok a transaction step: the run-ending writes rescue around their transaction.
  def close_run!(actor, execution_id) when athanor(actor) and is_binary(execution_id) do
    Arca.Repo.Errors.bound!(actor)

    Question
    |> QueryHelpers.where_tenant(actor)
    |> where([q], q.execution_id == ^execution_id and q.state == "open")
    |> close_open!()
    |> tap(&if(&1 != [], do: turns_told!(actor, [%{execution_id: execution_id}])))
  end

  @doc """
  Close the open step questions of the turn `turn_id`, never another
  turn's, inside the transaction of the write that ends or pauses it
  (`Arca.TurnStorage`), and answer them (`t:closed/0`), by ref, as
  `close_run!/2` closes a run's: one whose deadline has passed is left,
  any other ended. A `left` one, asked of nobody watching, stays as it is.
  """
  @spec close_turn!(Prima.Actor.t(), String.t()) :: [closed()]
  # arca:db-raise-ok inside the caller's transaction
  def close_turn!(actor, turn_id) when athanor(actor) and is_binary(turn_id) do
    Arca.Repo.Errors.bound!(actor)

    Question
    |> QueryHelpers.where_tenant(actor)
    |> where([q], q.turn_id == ^turn_id and q.state == "open")
    |> close_open!()
    |> tap(&if(&1 != [], do: turns_told!(actor, [%{turn_id: turn_id}])))
  end

  @doc """
  The turns that wait on their person's answer at `now`, the database's
  clock, by id: each with a question still open, its step's own or a run's
  the turn started, addressed to the athanor's person, whose deadline is
  to come. A `left` one stopped what asked it, so nothing waits on it. A
  query, for the store's one reading of a turn's wait
  (`Arca.TurnStorage.read_now/2`).
  """
  @spec waiting_turns(Prima.Actor.t(), DateTime.t()) :: Ecto.Query.t()
  def waiting_turns(actor, %DateTime{} = now) when athanor(actor) do
    from(q in QueryHelpers.where_tenant(Question, actor),
      join: a in Athanor,
      on: a.id == q.athanor_id and a.owner_user_id == q.user_id,
      left_join: e in Execution,
      on: e.id == q.execution_id and e.athanor_id == q.athanor_id,
      where: q.state == "open" and q.deadline > ^now,
      select: coalesce(q.turn_id, e.turn_id)
    )
  end

  @doc """
  Whether the wait of a question of the turns `turn_ids`, as
  `waiting_turns/2` reads them, ended after `since`: answered, by its
  person or by the standing answer they gave, ended with what asked it, or
  past its deadline on the database's clock. Of the turn `except` only an
  answer counts. An in-transaction helper.
  """
  @spec wait_ended_since?(Prima.Actor.t(), [String.t()], DateTime.t(), String.t()) :: boolean()
  # arca:db-raise-ok inside the caller's transaction
  def wait_ended_since?(actor, turn_ids, %DateTime{} = since, except)
      when athanor(actor) and is_list(turn_ids) and is_binary(except) do
    Arca.Repo.Errors.bound!(actor)
    now = Arca.ServerMetaStorage.now!()

    actor
    |> of_turns(turn_ids)
    |> where([q, e], q.state in ^@answers or coalesce(q.turn_id, e.turn_id) != ^except)
    |> where(
      [q],
      (q.state in ^["ended" | @answers] and q.decided_at > ^since and
         q.decided_at > q.opened_at) or
        (q.state in ^@waiting and q.deadline > ^since and q.deadline <= ^now)
    )
    |> Arca.Repo.exists?()
  end

  # A turn's questions: its steps' own, and those of the runs it started,
  # each of which carries the turn.
  defp of_turns(actor, turn_ids) do
    from(q in QueryHelpers.where_tenant(Question, actor),
      left_join: e in Execution,
      on: e.id == q.execution_id and e.athanor_id == q.athanor_id,
      where: q.turn_id in ^turn_ids or e.turn_id in ^turn_ids
    )
  end

  # arca:db-raise-ok inside the caller's transaction
  defp close_open!(open) do
    now = Arca.ServerMetaStorage.now!()
    left = open |> where([q], q.deadline <= ^now) |> close!("left", state: "left")

    ended =
      open
      |> where([q], q.deadline > ^now)
      |> close!("ended", state: "ended", decided_at: now)

    Enum.sort_by(left ++ ended, & &1.ref)
  end

  # arca:db-raise-ok inside the caller's transaction
  defp close!(query, state, set) do
    {_count, rows} =
      query
      |> select([q], %{ref: q.ref, user_id: q.user_id, deadline: q.deadline})
      |> Arca.Repo.update_all(set: set)

    Enum.map(rows || [], &Map.put(&1, :state, state))
  end

  # ---------------------------------------------------------------------------
  # Retention
  # ---------------------------------------------------------------------------

  @doc """
  Delete the questions of the runs `execution_ids` in the actor's athanor
  but the `left` ones, inside the transaction of the purge that removes
  those runs (`Arca.Execution.delete_ids/3`): a `left` question outlives
  its run, until it is answered or its athanor goes. Answers the count.
  """
  @spec purge_runs!(Prima.Actor.t(), [String.t()]) :: non_neg_integer()
  # arca:db-raise-ok inside the caller's transaction
  def purge_runs!(actor, execution_ids) when athanor(actor) and is_list(execution_ids) do
    Arca.Repo.Errors.bound!(actor)

    Question
    |> QueryHelpers.where_tenant(actor)
    |> where([q], q.execution_id in ^execution_ids)
    |> purge!()
  end

  @doc """
  Delete the questions of the turns `turn_ids` in the actor's athanor but
  the `left` ones, inside the transaction of the thread deletion that
  removes those turns (`Arca.ThreadStorage`). Answers the count.
  """
  @spec purge_turns!(Prima.Actor.t(), [String.t()]) :: non_neg_integer()
  # arca:db-raise-ok inside the caller's transaction
  def purge_turns!(actor, turn_ids) when athanor(actor) and is_list(turn_ids) do
    Arca.Repo.Errors.bound!(actor)

    Question
    |> QueryHelpers.where_tenant(actor)
    |> where([q], q.turn_id in ^turn_ids)
    |> purge!()
  end

  # arca:db-raise-ok inside the caller's transaction
  defp purge!(query) do
    {count, _} = query |> where([q], q.state != "left") |> Arca.Repo.delete_all()
    count
  end

  defp found(nil), do: {:error, :not_found}
  defp found(row), do: {:ok, row}
end
