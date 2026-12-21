# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Cards do
  @moduledoc """
  A thread's cards as rows of `messages` (`Arca.Schemas.Message`), read
  through the card grammar (`Prima.Card`): Aqua's rows under its turn's
  fence (`put/3`), a thread's canvas's send of acts on them (`send/3`),
  the one writer of an act, the batch of a thread's canvas acts that no
  message has told (`batch/2`) and the record that has them told, and a
  thread's cards with their jobs and files, and the jobs that name no
  card (`read/3`).

  ## What a thread's stream hears

  Every write of a row a daily or a workspace thread's picture is read
  from notes that thread where the row is written (`note/2`): a message
  row put into it (`Arca.ThreadStorage`), a card's row changed after it
  was written (`kept!/3`, `forget!/2`), a request delivered or stopped
  and a crew member's turn paused or gone on (`Arca.TurnStorage`), and the thread made, its state, title or archive
  moving and its deletion. Each thread noted is announced once after the
  outermost transaction commits (`Arca.Repo.after_commit/2`), with the
  CYFR and the athanor of the writer that noted it. An announcement says
  only that the thread's cards moved, never what moved.

  ## Rows and revisions

  A card's first row is a `card` row with no `card_id` and `card_rev` 1;
  every later row of it names that row in `card_id` and carries the
  card's next `card_rev`, read inside the writing transaction, which
  holds the store's one write lock, so two writes to one card take two
  revisions in the order they commit. Only these writes assign a
  revision: a request or a post that names a card carries none
  (`Arca.ThreadStorage.insert_message!/4`). No row's words are
  rewritten: a change is a row of its own, and each row lives in the
  thread where it happened.

  ## Which cards a thread reaches

  A workspace thread reaches its own cards. A daily thread reaches the
  cards of every daily thread of its athanor, and a card is named from
  another day by its day (`Prima.Card.key/2`). An act lands in the thread
  its canvas's send names: a workspace thread's card in that thread, a
  daily card in today's daily thread.

  ## One write at a time

  Every write here runs in `Arca.Repo.locking_transaction/2`, which takes
  the database's one write lock as the transaction starts: a put, an
  act, a send, a batch's landing, a stop and a deletion run one after
  another, never interleaved, and no row lock is taken beside it, so no
  two writes wait on each other in a ring. Inside it a put holds its turn
  under its fence first (`Arca.TurnStorage.held!/3`), and every write
  reads the thread it writes in through
  `Arca.ThreadStorage.lock_threads!/2` before it reads a card. A read of
  a thread's cards runs in `Arca.Repo.read_transaction/1`, one snapshot
  that waits behind no write.

  ## How a card stands, kept

  Each card's first row keeps how it stands in the columns a request's
  row has (`settle!/3`): `status` `pending` while the card is visible and
  waiting (`Prima.Card.visible_and_waiting?/1`), `answered` while the
  question as it stands has its answer, nil otherwise; `resolved_by` and
  `resolved_at` the row that closed it and when (`Prima.Card`'s
  `closed_by` and `closed_at`). A write settles the cards it acts on,
  and the cards inside them too when it dismisses one or moves one by
  `inside`; the deletion of a daily thread settles every card of the
  daily threads. A workspace thread reads `needs_you`
  while a first row of it is `pending`, and the idle archive leaves a
  thread with one; reported done, it reads done only while no task card
  of it stands open (`open_task?/2`), which every write that settles its
  cards asks again (`Arca.TurnStorage`'s state rule).

  ## A canvas's send and its batch

  A canvas's acts are `card` rows in the server's voice naming the canvas,
  of no turn. A thread's batch is its canvas act rows no message has
  carried (`carried_by` nil) that Aqua is told
  (`Prima.TinctureWire.told?/1`), in `seq` order, as they stand under the
  thread's lock: a change of params alone is in none, stays uncarried and
  reaches Aqua only as it reads the card. The send that holds an act told
  and finds no `card_send` record of its thread pending for the crew's
  delivery records one (`Prima.OutboxRecord`); the
  message that tells a batch is accepted with
  `Arca.TurnStorage.accept_message/3`'s `:batch`, which names itself as
  `carried_by` on the rows it tells and records the rest of the batch.

  ## A shared thread's cards

  A shared thread or a pair, which no athanor holds, keeps its cards as
  card rows of no athanor, written by its one insert
  (`Arca.SharedMessages.insert!/3`) under the thread's lock
  (`Arca.SharedThreads.lock!/1`). Its side of `put/3`, `send/3` and
  `read/3` takes the platform actor and names its person, as
  `Arca.SharedMessages` does: Aqua's put the athanor whose turn writes,
  whose owner is the person; an act the person who sent it; a read its
  reader. Every statement over the thread's rows reads through that
  person's active seat; its card statements hold `athanor_id IS NULL`,
  which the card indexes take as their first column. A thread without
  the seat answers as a thread that is not there, and an athanor's actor
  reaches no shared thread at all.

  Each row names its member: an act's row `by` beside its `canvas`, an
  Aqua's row `by` beside its `set`, so the fold reads who set each field
  and whether by an act or by an Aqua (`Prima.Card`'s `field_by`). A
  shared thread's card rows keep no standing on their first row and its
  cards have no jobs and no files. Its writes are announced with the
  thread and no athanor.

  An act there is admitted by its frame's credential, read live in the
  act's transaction after the thread's lock, bound to the thread and to
  the seat's person (`:revoked` otherwise), so an act admitted before the
  credential was revoked that commits after writes nothing. Each act
  there takes one request of its seat's allowance before its transaction
  (`{:frame_seat, instance, thread, person}`, at the frame's invocation
  rate). An act Aqua is told of there marks every seat whose switch is on
  (`Arca.SharedThreadMembers.mark!/2`) and stamps the state's `sent_at`
  (`Arca.FrameState.sent!/2`), and records no `card_send`.

  ## A change names its base

  A `change` act carries `base`, the card's revision its page read: one
  without it is refused `:invalid_act`, and one on another revision than
  the card's `{:stale, revision}` with the card's current revision, in
  every thread. Aqua's edit of a shared thread's card names `base` the
  same way.

  Every function takes the scoped actor first and binds to its CYFR
  before its first query; a step of a caller's transaction asserts its
  caller's binding instead (`Arca.Repo.Errors.bound!/1`).
  """

  import Ecto.Query, only: [from: 2]

  alias Arca.Repo

  alias Arca.Schemas.{
    Athanor,
    FrameCredential,
    FrameState,
    Message,
    SharedThreadMember,
    Thread,
    Turn
  }

  alias Arca.ThreadStorage

  @agent Prima.Author.agent()
  @system Prima.Author.system()
  @consumer "crew_delivery"
  @record_kind "card_send"
  @event [:cyfr, :arca, :card, :changed]
  # An `as` name never reads as a key: a lowercase letter first.
  @as_name ~r/\A[a-z][a-z0-9-]{0,31}\z/
  # The jobs and the files each card of a read carries at most.
  @per_card 50
  # A request to a crew member stands in one of these; a line sent to an
  # agent names it as its addressee too, with no status, and is no request.
  @request_statuses Message.request_statuses()
  # The keys of an entry of `card.act` beside its act's own fields. The
  # acts are `Prima.Card.acts/0`.
  @entry_keys ~w(card act)
  @act_fields %{"answer" => ~w(question picked words), "change" => ~w(set base)}

  @typedoc "Why one entry of a call was refused: an atom, or a field and why."
  @type reason :: atom() | Prima.Card.refusal() | {String.t(), atom()}

  @typedoc "One entry's answer to `put/3`."
  @type put_result :: %{
          id: String.t(),
          key: String.t(),
          stands: String.t(),
          revision: pos_integer()
        }

  @typedoc "A job: a request, on the card it names or on none, with its title if it has one."
  @type job :: %{
          id: String.t(),
          thread_id: String.t(),
          member: String.t(),
          title: String.t() | nil,
          text: String.t(),
          state: String.t(),
          asked_at: DateTime.t(),
          delivered_at: DateTime.t() | nil,
          ended_at: DateTime.t() | nil
        }

  @typedoc "A file on a card: one of a post's files, the post naming the card."
  @type file :: %{
          post: String.t(),
          stored_name: String.t(),
          name: String.t() | nil,
          media_type: String.t() | nil,
          size: non_neg_integer() | nil,
          at: DateTime.t()
        }

  @typedoc "A card as `read/3` answers it."
  @type entry :: %{
          card: Prima.Card.t(),
          key: String.t(),
          jobs: [job()],
          jobs_more: non_neg_integer(),
          files: [file()],
          files_more: non_neg_integer(),
          threads: [String.t()]
        }

  @typedoc "One act of a batch, with the card it acts on as it reads now."
  @type told :: %{row: map(), card: Prima.Card.t(), key: String.t()}

  # ---------------------------------------------------------------------------
  # Aqua's rows
  # ---------------------------------------------------------------------------

  @doc """
  Append Aqua's card rows under its turn's fence, one row an entry in the
  list's order, in one transaction: every row lands, or none does.

  `attrs`: `:fence` (the turn's, as every runner-owned write names it)
  and `:cards`. Each entry is a string-keyed map: `card`, the key of the
  card it changes (none makes one); `as`, a name for this call alone, 1 to 32 lowercase
  letters, digits and hyphens with a letter first, by which a later
  entry's `inside` or `after` names a card this call makes; and the
  fields it sets (`Prima.Card.check_put/2`), `inside` and `after` naming
  cards by key or by `as`.

  The turn must be open, held under its fence and in a daily or a
  workspace thread (`{:error, :not_a_room}`). An entry is refused, and
  nothing is written, as `{:error, {:entry, index, reason}}` (0-based):
  `:not_found` for a key no card of the thread's reach has (another
  thread's card among them); `{"as", :invalid}` or `{"as", :duplicate}`;
  `{field, :not_found}` for an `inside` or `after` naming no such card;
  `:dismissed` for a dismissed card, `{"inside", :dismissed}` for a card
  put inside one; `{field, :loop}` for a relation that closes a loop
  with the whole call and every card of the thread's reach; and a
  field's own refusal (`Prima.Card.check_put/2`).

  A shared thread's side takes the platform actor, and in `attrs` the
  shared thread (`:thread`) and the athanor whose turn writes
  (`:athanor_id`): the rows land there as Aqua's for that athanor's
  person (`by`), checked at the commit, after the turn is held under its
  fence in the person's own thread with its stamp standing under
  `attrs`' `:grant` and `:verify` (`Arca.TurnStorage.standing_held!/3`,
  as a shared thread's page is placed: `{:error, :missing_grant}` for a
  turn only accepted, the check's refusal for a standing that moved),
  under the shared thread's lock: the
  person's seat (`{:error, :thread_not_found}` otherwise, as for any id
  that is no shared thread) and the thread open (`{:error, :archived}`).
  An entry that names a card there carries `base`, the revision Aqua
  read (`{"base", :invalid}` without it, and `{:stale, revision}` on
  another), and one that makes a card carries none. An athanor's actor
  naming a `:thread` is `{:error, :thread_not_found}`.

  Answers each entry's card: its first row's `id`, its `key` as named
  from this thread, how it `stands` and its `revision`. The change is
  announced after the commit (`[:cyfr, :arca, :card, :changed]`).
  """
  @spec put(Prima.Actor.t(), String.t(), map()) :: {:ok, [put_result()]} | {:error, term()}
  def put(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, %{cards: entries} = attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) and
             is_list(entries) do
    Repo.Errors.on_file(actor, "Arca.Cards.put", fn ->
      Arca.TurnStorage.with_seq_retry(fn ->
        Repo.locking_transaction(fn -> put!(actor, turn_id, attrs, entries) end)
      end)
    end)
    |> Arca.Data.project()
  end

  def put(
        %Prima.Actor{scope: :platform} = actor,
        turn_id,
        %{cards: entries, thread: thread_id, athanor_id: athanor_id} = attrs
      )
      when is_binary(turn_id) and is_list(entries) and is_binary(thread_id) and
             is_binary(athanor_id) and athanor_id != "" do
    Repo.Errors.on_file(actor, "Arca.Cards.put", fn ->
      Repo.locking_transaction(fn ->
        put_shared!(actor, Prima.Actor.in_athanor(actor.instance, athanor_id), turn_id, attrs)
      end)
    end)
    |> Arca.Data.project()
  end

  def put(%Prima.Actor{}, _turn_id, _attrs), do: {:error, :no_athanor}

  # arca:db-raise-ok inside the caller's transaction
  defp put!(actor, turn_id, attrs, entries) do
    turn = Arca.TurnStorage.held!(actor, turn_id, attrs)
    if Map.has_key?(attrs, :thread), do: Repo.rollback(:thread_not_found)
    put_own!(actor, turn, entries)
  end

  # arca:db-raise-ok inside the caller's transaction
  defp put_own!(actor, turn, entries) do
    thread = room!(actor, turn.thread_id)
    scope = scope!(actor, thread)
    now = DateTime.utc_now()
    planned = plan_entries!(entries, scope, thread, now)
    standing_relations!(planned)

    written =
      Enum.map(planned.plan, fn step ->
        ThreadStorage.insert_message!(
          actor,
          thread,
          %{
            id: step.row.id,
            kind: "card",
            author: @agent,
            sent_by: turn.agent,
            turn_id: turn.id,
            card_id: step.row.card_id,
            content: content(step.set),
            payload: %{"set" => step.set}
          },
          step.row.card_rev
        )
      end)

    cards = Enum.uniq(Enum.map(planned.plan, & &1.card))
    moved = for step <- planned.plan, Map.has_key?(step.set, "inside"), uniq: true, do: step.card
    settled = settle!(actor, cards, moved)
    Arca.TurnStorage.settle_state!(actor, thread.id)

    seqs = Map.new(written, &{&1.id, &1.seq})
    scope = %{scope | seqs: Map.merge(scope.seqs, seqs)}

    Enum.map(planned.plan, fn step ->
      card = Map.fetch!(settled, step.card)

      %{
        id: step.card,
        key: key(scope, thread, %{card | seq: card.seq || seqs[step.card]}),
        stands: card.stands,
        revision: step.row.card_rev
      }
    end)
  end

  # Aqua's rows in a shared thread, for the person whose athanor's turn
  # writes them, the turn held under its fence with its stamp standing
  # first (`attrs`' `grant:` and `verify:`, as a page is placed), then
  # under the thread's lock and through their seat, the thread open.
  # arca:db-raise-ok inside the caller's transaction
  defp put_shared!(actor, athanor, turn_id, %{thread: thread_id, cards: entries} = attrs) do
    turn = Arca.TurnStorage.standing_held!(athanor, turn_id, attrs)
    person = owner(athanor.athanor_id) || Repo.rollback(:thread_not_found)
    {thread, scope} = seated!(thread_id, person)
    now = DateTime.utc_now()
    planned = plan_entries!(entries, scope, thread, now)
    standing_relations!(planned)

    seqs =
      Map.new(planned.plan, fn step ->
        row =
          shared_row!(thread.id, step.row, now, %{
            author: @agent,
            sent_by: turn.agent,
            content: content(step.set),
            payload: %{"set" => step.set, "by" => person}
          })

        {row.id, row.seq}
      end)

    shared_note(actor, thread.id)
    scope = %{scope | seqs: Map.merge(scope.seqs, seqs)}
    cards = fold!(planned.rows)

    Enum.map(planned.plan, fn step ->
      card = Map.fetch!(cards, step.card)

      %{
        id: step.card,
        key: key(scope, thread, %{card | seq: card.seq || seqs[step.card]}),
        stands: card.stands,
        revision: step.row.card_rev
      }
    end)
  end

  # Each entry of a put planned in the list's order against the cards as
  # the call has them so far; the first refused rolls the call back.
  # arca:db-raise-ok inside the caller's transaction
  defp plan_entries!(entries, scope, thread, now) do
    entries
    |> Enum.with_index()
    |> Enum.reduce(%{rows: scope.rows, as: %{}, plan: []}, fn {entry, index}, acc ->
      case plan_put(entry, acc, scope, thread, now) do
        {:ok, step} ->
          %{
            acc
            | rows: acc.rows ++ [step.row],
              as: if(step.as, do: Map.put(acc.as, step.as, step.card), else: acc.as),
              plan: acc.plan ++ [Map.put(step, :index, index)]
          }

        {:error, reason} ->
          Repo.rollback({:entry, index, reason})
      end
    end)
  end

  # One entry of a put: the card it names or makes, its `as`, its fields
  # with their relations resolved, held to the grammar and to the card as
  # the call has it so far, and the row it adds.
  defp plan_put(entry, acc, scope, thread, now) when is_map(entry) do
    with {:ok, card_id} <- target(entry["card"], scope, thread),
         {:ok, as} <- as_name(entry, acc.as),
         {:ok, base, entry} <- aqua_base(entry, card_id, thread),
         set = Map.drop(entry, ["card", "as"]),
         {:ok, set} <- relations(set, acc.as, scope, thread, acc.rows),
         current = card_id && fold_card(acc.rows, card_id),
         :ok <- if(current && current.stands == "dismissed", do: {:error, :dismissed}, else: :ok),
         :ok <- if(base == :none, do: :ok, else: base(base, current)),
         :ok <- not_inside_dismissed(set, acc.rows),
         {:ok, set} <- Prima.Card.check_put(set, current) do
      id = Prima.UUID7.generate_id("msg")

      row = %{
        id: id,
        kind: "card",
        card_id: card_id,
        card_rev: if(current, do: current.revision + 1, else: 1),
        payload: %{"set" => set},
        inserted_at: now,
        thread_id: thread.id,
        seq: nil
      }

      {:ok, %{card: card_id || id, as: as, set: set, row: row}}
    end
  end

  defp plan_put(_entry, _acc, _scope, _thread, _now), do: {:error, :invalid}

  # Aqua's edit of a shared thread's card names the revision it read, and
  # its making names none; an own thread's entries take no `base`, which
  # the grammar refuses as a field.
  defp aqua_base(entry, card_id, %Thread{kind: kind}) when kind in ["shared", "pair"] do
    case {card_id, Map.pop(entry, "base", :none)} do
      {nil, {:none, entry}} -> {:ok, :none, entry}
      {id, {base, entry}} when is_binary(id) and is_integer(base) -> {:ok, base, entry}
      _missing_or_stray -> {:error, {"base", :invalid}}
    end
  end

  defp aqua_base(entry, _card_id, _thread), do: {:ok, :none, entry}

  # The card a key names in the thread's reach, or none for a new card.
  defp target(nil, _scope, _thread), do: {:ok, nil}

  defp target(key, scope, thread) do
    case resolve(key, scope, thread) do
      nil -> {:error, :not_found}
      id -> {:ok, id}
    end
  end

  defp as_name(%{"as" => as}, names) when is_binary(as) do
    cond do
      not Regex.match?(@as_name, as) -> {:error, {"as", :invalid}}
      Map.has_key?(names, as) -> {:error, {"as", :duplicate}}
      true -> {:ok, as}
    end
  end

  defp as_name(%{"as" => nil}, _names), do: {:ok, nil}
  defp as_name(%{"as" => _other}, _names), do: {:error, {"as", :invalid}}
  defp as_name(_entry, _names), do: {:ok, nil}

  # `inside` and `after` name cards by key, or by an `as` of this call;
  # each is stored as the first row's id. A name that is neither, or a
  # card outside the thread's reach, is refused.
  defp relations(set, names, scope, thread, rows) do
    with {:ok, set} <- relation(set, "inside", names, scope, thread, rows) do
      relation(set, "after", names, scope, thread, rows)
    end
  end

  defp relation(set, "inside" = field, names, scope, thread, rows) do
    case Map.fetch(set, field) do
      {:ok, ref} when is_binary(ref) and ref != "" ->
        case reference(ref, names, scope, thread, rows) do
          nil -> {:error, {field, :not_found}}
          id -> {:ok, Map.put(set, field, id)}
        end

      _absent_cleared_or_invalid ->
        {:ok, set}
    end
  end

  defp relation(set, "after" = field, names, scope, thread, rows) do
    case Map.fetch(set, field) do
      {:ok, refs} when is_list(refs) ->
        if Enum.all?(refs, &(is_binary(&1) and &1 != "")) do
          ids = Enum.map(refs, &reference(&1, names, scope, thread, rows))
          if nil in ids, do: {:error, {field, :not_found}}, else: {:ok, Map.put(set, field, ids)}
        else
          {:ok, set}
        end

      _absent_or_invalid ->
        {:ok, set}
    end
  end

  defp reference(ref, names, scope, thread, rows) do
    case Map.fetch(names, ref) do
      {:ok, id} ->
        id

      :error ->
        with id when is_binary(id) <- resolve(ref, scope, thread),
             true <- Enum.any?(rows, &(&1.id == id)) do
          id
        else
          _gone -> nil
        end
    end
  end

  defp not_inside_dismissed(%{"inside" => parent}, rows)
       when is_binary(parent) and parent != "" do
    case fold_card(rows, parent) do
      %Prima.Card{stands: "dismissed"} -> {:error, {"inside", :dismissed}}
      _open_or_absent -> :ok
    end
  end

  defp not_inside_dismissed(_set, _rows), do: :ok

  # Checked against the whole call and every card of the thread's reach
  # before any row is written: a relation the call set that the fold
  # reads as absent names a card that is there, so it lies on a loop. The
  # last entry that set a card's relation is the one the card reads.
  defp standing_relations!(%{rows: rows, plan: plan}) do
    cards = fold!(rows)

    last =
      for field <- ["inside", "after"],
          step <- plan,
          Map.has_key?(step.set, field),
          reduce: %{} do
        acc -> Map.put(acc, {step.card, field}, step)
      end

    Enum.each(plan, fn step ->
      for field <- ["inside", "after"], Map.get(last, {step.card, field}) == step do
        unless stands?(field, step.set[field], cards[step.card].fields[field]),
          do: Repo.rollback({:entry, step.index, {field, :loop}})
      end
    end)
  end

  defp stands?(_field, cleared, _read) when cleared in ["", []], do: true
  defp stands?("inside", parent, read), do: parent == read
  defp stands?("after", ids, read), do: Enum.all?(ids, &(&1 in List.wrap(read)))

  # ---------------------------------------------------------------------------
  # An act on a card
  # ---------------------------------------------------------------------------

  defp unknown_keys(%{"act" => act} = entry) when is_binary(act),
    do: Map.keys(entry) -- (@entry_keys ++ Map.get(@act_fields, act, []))

  defp unknown_keys(entry), do: Map.keys(entry)

  # The checks of an act, in this order: the card is open, not
  # dismissed and not hidden; then the act is one of the card's acts with
  # no unknown key; an answer names the question as it stands and is its
  # first, and its shape fits what the card asks; a change sets the
  # person's fields within their bounds. Answers the act as its row holds
  # it.
  defp check_act(%Prima.Card{} = card, entry) do
    act = Map.get(entry, "act")

    cond do
      card.stands == "dismissed" -> {:error, :dismissed}
      card.hidden -> {:error, :hidden}
      card.stands != "open" -> {:error, :not_open}
      act not in Prima.Card.acts() -> {:error, :invalid_act}
      unknown_keys(entry) != [] -> {:error, :invalid_act}
      true -> body(act, entry, card)
    end
  end

  defp body("dismiss", _entry, _card), do: {:ok, %{"act" => "dismiss"}}

  defp body("change", entry, card) do
    with :ok <- base(Map.get(entry, "base", :none), card),
         {:ok, set} <- Prima.Card.check_set(Map.get(entry, "set"), :person) do
      {:ok, %{"act" => "change", "set" => set}}
    end
  end

  defp body("answer", entry, card) do
    choices = Map.get(card.fields, "choices", [])

    with {:ok, question, picked, words} <- answer_parts(entry),
         :ok <- if(Map.has_key?(card.fields, "asks"), do: :ok, else: {:error, :not_asked}),
         :ok <- if(question == card.question, do: :ok, else: {:error, :changed}),
         :ok <- if(card.answer, do: {:error, :answered}, else: :ok),
         :ok <- answer_types(picked, words),
         :ok <- answer_shape(card.fields["asks"], picked, words, length(choices)) do
      {:ok,
       %{
         "act" => "answer",
         "question" => question,
         "picked" => picked,
         "labels" => Enum.map(picked, &Enum.at(choices, &1))
       }
       |> then(fn body -> if words, do: Map.put(body, "words", words), else: body end)}
    end
  end

  # A change names the revision its page read: none is refused, another
  # than the card's is stale with the card's current revision.
  defp base(base, %Prima.Card{revision: revision}) when is_integer(base) and base >= 0,
    do: if(base == revision, do: :ok, else: {:error, {:stale, revision}})

  defp base(_none_or_malformed, _card), do: {:error, :invalid_act}

  # An answer names its question by `question` and holds `picked`,
  # `words` or both, whose types are judged with its shape, after its
  # question (`answer_types/2`).
  defp answer_parts(%{"question" => question} = entry) when is_binary(question) do
    words = Map.get(entry, "words")
    words = if is_binary(words) and String.trim(words) == "", do: nil, else: words
    {:ok, question, Map.get(entry, "picked") || [], words}
  end

  defp answer_parts(_entry), do: {:error, :invalid_act}

  defp answer_types(picked, words) do
    cond do
      not (is_list(picked) and Enum.all?(picked, &(is_integer(&1) and &1 >= 0))) ->
        {:error, :invalid_pick}

      not (is_nil(words) or is_binary(words)) ->
        {:error, :invalid_act}

      is_binary(words) and not Prima.Card.words_fit?(words) ->
        {:error, {"words", :too_long}}

      true ->
        :ok
    end
  end

  defp answer_shape(asks, picked, words, count) do
    cond do
      picked == [] and is_nil(words) -> {:error, :empty_answer}
      asks == "words" and picked != [] -> {:error, :picks_on_words}
      asks == "one" and length(picked) > 1 -> {:error, :too_many_picks}
      length(Enum.uniq(picked)) != length(picked) -> {:error, :invalid_pick}
      Enum.any?(picked, &(&1 >= count)) -> {:error, :invalid_pick}
      true -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # A canvas's send
  # ---------------------------------------------------------------------------

  @doc """
  A canvas's send: a list of acts written together, every act or none, as
  `card` rows in the server's voice that name the canvas, each with its
  card's next revision and of no turn, landing in `thread_id`: today's
  daily thread for a daily card, the workspace thread for its own.

  `attrs`: `:frame`, the frame's binding (a thread's id, `"daily"`, or
  `:unbound`); `:canvas`, the pinned reference of the canvas whose frame
  sent it; `:acts`, each an entry as `card.act` takes one (`card`, `act`
  and that act's fields); `:person_id` and
  `:origin`, whose session sent it; `:frame_credential`, the frame's
  credential row, read live in the send's transaction after the thread's
  lock, the person's, bound to the frame's binding (`{:error, :revoked}`
  otherwise, as a canvas named anew or a layout published leaves a frame
  that no longer draws the thread). A frame bound to no thread is
  `{:error, :unbound}`, one bound to another thread than `thread_id`
  `{:error, :frame_mismatch}`, and a list of no act `{:error, :no_acts}`,
  each with nothing written or announced. Each entry is checked in order
  under the
  locks, the frame's reach first (`:not_found`), a card named twice
  (`:named_twice`), then the card, the question and the act's shape; a
  refusal writes nothing and is `{:error, {:entry, index, reason}}`
  (0-based).

  Every card it names is settled and a workspace thread's state asked
  again in the same transaction, so each act stands at once. The send
  that holds an act Aqua is told (`Prima.TinctureWire.told?/1`) and
  finds no `card_send` record of the thread pending records one, its
  revision the send's instant (`recorded: true`); a send of params
  changes alone records none. Answers the rows written; the change is
  announced after the commit.

  A shared thread's side takes the platform actor, its person
  `:person_id`, and its frame bound to that thread: it names the
  person's frame's credential in `:frame_credential` (`{:error,
  :revoked}` unless it is read live, bound to the thread and the person,
  in the send's transaction after the thread's lock), takes one request
  of their seat's allowance an act before its transaction, a batch past
  what is left refused whole (`{:error, {:rate_limited, seconds}}`),
  lands through
  their seat (`{:error, :thread_not_found}` otherwise) in the open thread
  (`{:error, :archived}`), each row naming them in `by`, and records
  nothing: an act Aqua is told of marks every seat whose switch is on and
  stamps the state's `sent_at` (`recorded: false` always).
  """
  @spec send(Prima.Actor.t(), String.t(), map()) ::
          {:ok, %{rows: [map()], recorded: boolean()}} | {:error, term()}
  def send(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, %{acts: acts} = attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and is_list(acts) do
    case Map.get(attrs, :frame) do
      _frame when acts == [] ->
        {:error, :no_acts}

      frame when is_binary(frame) and frame != "" ->
        Repo.Errors.on_file(actor, "Arca.Cards.send", fn ->
          Arca.TurnStorage.with_seq_retry(fn ->
            Repo.locking_transaction(fn -> send!(actor, thread_id, frame, attrs) end)
          end)
        end)
        |> Arca.Data.project()

      _unbound ->
        {:error, :unbound}
    end
  end

  # A send into a shared thread: its frame bound to it, its credential
  # named, its seat's allowance taken before the transaction.
  def send(
        %Prima.Actor{scope: :platform} = actor,
        thread_id,
        %{acts: acts, person_id: person} = attrs
      )
      when is_binary(thread_id) and is_list(acts) and is_binary(person) and person != "" do
    with :ok <- if(acts == [], do: {:error, :no_acts}, else: :ok),
         :ok <- if(Map.get(attrs, :frame) == thread_id, do: :ok, else: {:error, :frame_mismatch}),
         {:ok, credential} <- frame_credential(attrs),
         :ok <- charge(actor, thread_id, person, length(acts)) do
      Repo.Errors.on_file(actor, "Arca.Cards.send", fn ->
        Repo.locking_transaction(fn -> send_shared!(actor, thread_id, credential, attrs) end)
      end)
      |> Arca.Data.project()
    end
  end

  def send(%Prima.Actor{}, _thread_id, _attrs), do: {:error, :no_athanor}

  defp frame_credential(%{frame_credential: id}) when is_binary(id) and id != "", do: {:ok, id}
  defp frame_credential(_attrs), do: {:error, :revoked}

  # One request of the seat's allowance an act, which every frame of the
  # seat shares, at the frame's invocation rate: a batch past what is left
  # is refused whole and spends none.
  defp charge(%Prima.Actor{instance: instance}, thread_id, person, acts)
       when is_binary(person) do
    {:ok, max} = Arca.PlatformSettings.effective(instance, "frame_invocation_max")
    {:ok, window} = Arca.PlatformSettings.effective(instance, "frame_invocation_window_ms")

    case Prima.RateLimiter.check({:frame_seat, instance.id, thread_id, person}, max, window, acts) do
      :ok -> :ok
      {:deny, retry_after} -> {:error, {:rate_limited, retry_after}}
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp send_shared!(actor, thread_id, credential, %{person_id: person} = attrs) do
    {thread, scope} = seated!(thread_id, person)
    live!(credential, thread.id, person)
    now = DateTime.utc_now()
    sent = plan_acts!(attrs, scope, thread, now, person)
    rows = Enum.reverse(sent.written)

    marks =
      if told?(rows),
        do: %{seq: newest_seq(thread.id, person), revision: head_revision(thread.id, person)}

    written =
      Enum.map(rows, fn row ->
        shared_row!(thread.id, row, now, %{
          author: @system,
          sent_by: @system,
          content: content(row.payload["card"]["set"]),
          payload: row.payload
        })
      end)

    if marks do
      Arca.SharedThreadMembers.mark!(thread.id, marks)
      Arca.FrameState.sent!(actor, thread.id)
    end

    shared_note(actor, thread.id)
    %{rows: written, recorded: false}
  end

  # arca:db-raise-ok inside the caller's transaction
  defp send!(actor, thread_id, frame, attrs) do
    thread = room!(actor, thread_id)

    unless frame == thread.id or (frame == "daily" and thread.kind == "daily"),
      do: Repo.rollback(:frame_mismatch)

    own_live!(actor, attrs, frame)
    scope = scope!(actor, thread)
    sent = plan_acts!(attrs, scope, thread, DateTime.utc_now(), nil)
    rows = Enum.reverse(sent.written)

    written =
      Enum.map(rows, fn row ->
        ThreadStorage.insert_message!(
          actor,
          thread,
          %{
            id: row.id,
            kind: "card",
            author: @system,
            sent_by: @system,
            card_id: row.card_id,
            content: content(row.payload["card"]["set"]),
            payload: row.payload
          },
          row.card_rev
        )
      end)

    ids = Enum.map(rows, & &1.card_id)
    dismissed = for row <- rows, row.payload["card"]["act"] == "dismiss", do: row.card_id
    _settled = settle!(actor, ids, dismissed)
    Arca.TurnStorage.settle_state!(actor, thread.id)
    recorded = told?(rows) and record!(actor, thread, attrs)

    %{rows: written, recorded: recorded}
  end

  # Each act of a send planned in order against the cards as the send's
  # earlier acts leave them; the first refused rolls the send back.
  # arca:db-raise-ok inside the caller's transaction
  defp plan_acts!(attrs, scope, thread, now, by) do
    sending = %{
      cards: fold!(scope.rows),
      rows: Enum.group_by(scope.rows, &(&1.card_id || &1.id)),
      written: []
    }

    attrs.acts
    |> Enum.with_index()
    |> Enum.reduce(sending, fn {act, index}, sending ->
      case plan_send(act, sending, %{canvas: Map.get(attrs, :canvas), by: by}, now, thread) do
        {:ok, sending} -> sending
        {:error, reason} -> Repo.rollback({:entry, index, reason})
      end
    end)
  end

  # One act of a send, checked against the cards as the send's earlier
  # acts leave them: the frame's reach, the card named once, then the
  # act's own checks (`check_act/2`); its row, folded with its card's own rows, is held to the
  # grammar. The reach is folded once for the whole send: each act folds
  # its card again alone, keeping the relations and the hiding that fold
  # stood, as no act sets a relation (`Prima.Card`'s fields a person
  # sets), and a dismissal hides the cards inside its card, the one way
  # an act moves another card.
  defp plan_send(act, sending, sender, now, thread) when is_map(act) do
    card_id = act["card"]

    with :ok <-
           if(is_binary(card_id) and Map.has_key?(sending.cards, card_id),
             do: :ok,
             else: {:error, :not_found}
           ),
         :ok <-
           if(Enum.any?(sending.written, &(&1.card_id == card_id)),
             do: {:error, :named_twice},
             else: :ok
           ),
         current = Map.fetch!(sending.cards, card_id),
         {:ok, body} <- check_act(current, act),
         row = %{
           id: Prima.UUID7.generate_id("msg"),
           kind: "card",
           card_id: card_id,
           card_rev: current.revision + 1,
           payload: %{"card" => act_body(body, sender)},
           inserted_at: now,
           thread_id: thread.id,
           seq: nil
         },
         card_rows = Map.fetch!(sending.rows, card_id) ++ [row],
         {:ok, card} <- folded(card_rows) do
      card = %{card | hidden: current.hidden, fields: stood(card.fields, current.fields)}
      cards = Map.put(sending.cards, card_id, card)

      cards =
        if body["act"] == "dismiss",
          do:
            Enum.reduce(
              inside([card_id], cards),
              cards,
              &Map.update!(&2, &1, fn c -> %{c | hidden: true} end)
            ),
          else: cards

      {:ok,
       %{
         sending
         | cards: cards,
           rows: Map.put(sending.rows, card_id, card_rows),
           written: [row | sending.written]
       }}
    end
  end

  defp plan_send(_act, _sending, _sender, _now, _thread), do: {:error, :invalid_act}

  # An act as its row keeps it: the canvas that sent it, and in a shared
  # thread the member whose screen did.
  defp act_body(body, %{canvas: canvas, by: nil}), do: Map.put(body, "canvas", canvas)

  defp act_body(body, %{canvas: canvas, by: by}),
    do: Map.merge(body, %{"canvas" => canvas, "by" => by})

  # A card's own fields with the relations the reach's fold stood.
  defp stood(fields, current),
    do: fields |> Map.drop(~w(inside after)) |> Map.merge(Map.take(current, ~w(inside after)))

  defp folded(rows) do
    case Prima.Card.fold(rows) do
      {:ok, card} -> {:ok, card}
      {:error, {_kind, _id, reason}} -> {:error, reason}
    end
  end

  # The one record a thread's waiting batch has: written by the send that
  # finds none of its thread pending for the delivery. Answers whether it
  # wrote one.
  # arca:db-raise-ok inside the caller's transaction
  defp record!(actor, %Thread{id: thread_id}, attrs) do
    if pending_record!(actor, thread_id) do
      false
    else
      put_record!(actor, thread_id, Arca.ServerMetaStorage.now!(), attrs)
      true
    end
  end

  # The thread's `card_send` record the delivery has not receipted, or
  # nil, asked with the read the consumer uses (`Arca.Outbox.pending/3`).
  # arca:db-raise-ok inside the caller's transaction
  defp pending_record!(actor, thread_id) do
    case Arca.Outbox.pending(actor, @consumer, @record_kind) do
      {:ok, records} -> Enum.find(records, &(&1.source_id == thread_id))
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp put_record!(actor, thread_id, %DateTime{} = at, attrs) do
    record =
      Prima.OutboxRecord.card_send(%{
        athanor_id: actor.athanor_id,
        thread_id: thread_id,
        sent_at: at,
        person_id: Map.fetch!(attrs, :person_id),
        origin: Map.fetch!(attrs, :origin),
        at_once: Map.get(attrs, :at_once, false)
      })

    :ok = Arca.Outbox.put!(actor, record)
  end

  # ---------------------------------------------------------------------------
  # The batch
  # ---------------------------------------------------------------------------

  @doc """
  A thread's batch, read under its lock: its canvas act rows that no
  message has carried and Aqua is told, in `seq` order, each with its
  card as it reads now and its key as named from the thread. A row a deletion took is not
  in it. `{:error, :not_found}` for a thread the actor's athanor does not
  hold.
  """
  @spec batch(Prima.Actor.t(), String.t()) :: {:ok, [told()]} | {:error, term()}
  def batch(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Repo.Errors.on_file(actor, "Arca.Cards.batch", fn ->
      Repo.locking_transaction(fn ->
        case ThreadStorage.lock_threads!(actor, [thread_id]) do
          [%Thread{kind: kind} = thread] when kind in ["daily", "workspace"] ->
            told(actor, thread, batch_rows(athanor_id, thread_id))

          _none ->
            Repo.rollback(:not_found)
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def batch(%Prima.Actor{}, _thread_id), do: {:error, :no_athanor}

  # The batch's one definition: the thread's card rows that hold a
  # canvas's act, the only card rows in the server's voice, whose
  # `carried_by` is nil and whose act is told, by `seq`.
  defp batch_rows(athanor_id, thread_id) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^thread_id,
      where: m.kind == "card" and not is_nil(m.card_id) and m.sent_by == ^@system,
      where: is_nil(m.carried_by),
      order_by: [asc: m.seq]
    )
    |> Repo.all()
    |> Enum.filter(&told?([%{payload: ThreadStorage.payload(&1)}]))
  end

  # Whether Aqua is told of acts' rows: the act each keeps, as
  # `Prima.TinctureWire.told?/1` reads a send.
  defp told?(rows), do: Prima.TinctureWire.told?(Enum.map(rows, & &1.payload["card"]))

  defp told(_actor, _thread, []), do: []

  defp told(actor, thread, rows) do
    scope = scope!(actor, thread)
    cards = fold!(scope.rows)

    Enum.map(rows, fn row ->
      card = Map.fetch!(cards, row.card_id)
      %{row: row, card: card, key: key(scope, thread, card)}
    end)
  end

  @doc false
  # The judging of a message that tells a batch, a step of its acceptance
  # (`Arca.TurnStorage.accept_message/3`'s `:batch`) under the thread's
  # row it holds. It lands only with `receipt`, the acceptance's
  # `:receipt`: the delivery's `applied` receipt of the thread's pending
  # `card_send` record with the claim and the slot its writer verifies
  # (`:receipt_required`), under the delivery's claim on the athanor
  # (`:not_owner`), which the acceptance then verifies and writes. `rows`, the ids it tells, must be the batch's oldest, in
  # order (`:batch_moved`), and the batch's newest row `quiet` seconds old
  # by the database's clock (`{:not_quiet, milliseconds_left}`). An
  # in-transaction helper.
  @spec due!(Prima.Actor.t(), Thread.t(), map(), map() | nil) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def due!(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        %Thread{id: thread_id},
        %{rows: [_ | _] = ids, quiet: quiet},
        receipt
      )
      when is_binary(athanor_id) and athanor_id != "" and is_integer(quiet) and quiet >= 0 do
    Repo.Errors.bound!(actor)
    delivered!(actor, thread_id, receipt)
    batch = batch_rows(athanor_id, thread_id)

    if Enum.map(Enum.take(batch, length(ids)), & &1.id) != ids,
      do: Repo.rollback(:batch_moved)

    newest = batch |> Enum.map(& &1.inserted_at) |> Enum.max(DateTime)

    left =
      DateTime.diff(
        DateTime.add(newest, quiet, :second),
        Arca.ServerMetaStorage.now!(),
        :millisecond
      )

    if left > 0, do: Repo.rollback({:not_quiet, left})
    :ok
  end

  # arca:db-raise-ok inside the caller's transaction
  def due!(%Prima.Actor{}, %Thread{}, _batch, _receipt), do: Repo.rollback(:batch_moved)

  # A batch's message carries the applied receipt of its thread's pending
  # record, whole as its writer takes it (`Arca.ConsumerReceipts.record!/4`:
  # the claim and the slot it verifies), under the claim the delivery holds
  # on the athanor.
  # arca:db-raise-ok inside the caller's transaction
  defp delivered!(
         %Prima.Actor{athanor_id: athanor_id},
         _thread_id,
         %{receipt: %{consumer: @consumer}, claim: %{kind: kind, key: key}}
       )
       when kind != @consumer or key != athanor_id,
       do: Repo.rollback(:not_owner)

  defp delivered!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         thread_id,
         %{
           receipt: %{consumer: @consumer, outcome: "applied"} = receipt,
           claim: %{kind: @consumer, key: athanor_id, owner: owner, fence: fence},
           slot: slot
         }
       )
       when is_binary(owner) and is_integer(fence) do
    with true <- slot?(slot),
         %Prima.OutboxRecord{} = record <- pending_record!(actor, thread_id),
         source = Prima.OutboxRecord.source(record),
         true <- Map.take(receipt, Map.keys(source)) == source do
      :ok
    else
      _other -> Repo.rollback(:receipt_required)
    end
  end

  defp delivered!(_actor, _thread_id, _receipt), do: Repo.rollback(:receipt_required)

  # The slot `Arca.ControlPlane.verify_held/1` takes.
  defp slot?(:none), do: true

  defp slot?(%{node: node, owner: owner, generation: generation}),
    do: is_binary(node) and is_binary(owner) and is_integer(generation)

  defp slot?(_slot), do: false

  @doc false
  # The landing of a message that tells a batch, in its acceptance's
  # transaction once the message is written: it names itself as
  # `carried_by` on the rows it tells, and the rows of the batch it does
  # not tell, the thread's next batch, are recorded at once under a
  # `card_send` record of their own, its revision the landing's instant,
  # for the person and origin `batch` names, told at once when this
  # message was (its `quiet` 0). An in-transaction helper.
  @spec carried!(Prima.Actor.t(), Thread.t(), map(), map()) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def carried!(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        %Thread{id: thread_id},
        %{id: message_id},
        %{rows: ids} = batch
      )
      when is_binary(athanor_id) and athanor_id != "" do
    Repo.Errors.bound!(actor)

    {_count, _} =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.thread_id == ^thread_id and m.id in ^ids
      )
      |> Repo.update_all(set: [carried_by: message_id])

    if batch_rows(athanor_id, thread_id) != [],
      do:
        put_record!(
          actor,
          thread_id,
          Arca.ServerMetaStorage.now!(),
          Map.put(batch, :at_once, batch.quiet == 0)
        )

    :ok
  end

  @doc """
  The receipt of a `card_send` record with nothing to deliver, written
  under its thread's lock and the delivery's job claim on the record's
  athanor (kind `crew_delivery`, keyed by the athanor; any other claim is
  `{:error, :not_owner}` with nothing written) and slot
  (`Arca.ConsumerReceipts.record!/4`): `refused` while its thread is gone
  or archived, `applied` while its batch, read once more, is empty.
  Otherwise nothing is written and the record stays pending
  (`{:error, :batch_waiting}`): a thread opened again since, or a send
  that committed before this read. Answers the outcome written, or as
  `record!/4` refuses a claim, a slot or a receipt already written.
  """
  @spec close_record(
          Prima.Actor.t(),
          Prima.OutboxRecord.t(),
          Arca.JobClaims.held(),
          map() | :none
        ) :: {:ok, String.t()} | {:error, term()}
  def close_record(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        %Prima.OutboxRecord{kind: @record_kind, athanor_id: athanor_id} = record,
        %{kind: @consumer, key: athanor_id} = claim,
        slot
      )
      when is_binary(athanor_id) and athanor_id != "" do
    Repo.Errors.on_file(actor, "Arca.Cards.close_record", fn ->
      Repo.locking_transaction(fn ->
        outcome =
          case ThreadStorage.lock_threads!(actor, [record.source_id]) do
            [] -> "refused"
            [%Thread{archived_at: %DateTime{}}] -> "refused"
            [%Thread{id: id}] -> if batch_rows(athanor_id, id) == [], do: "applied"
          end

        if is_nil(outcome), do: Repo.rollback(:batch_waiting)

        receipt =
          record
          |> Prima.OutboxRecord.source()
          |> Map.merge(%{consumer: @consumer, outcome: outcome})

        :ok = Arca.ConsumerReceipts.record!(actor, claim, slot, receipt)
        outcome
      end)
    end)
  end

  def close_record(
        %Prima.Actor{athanor_id: athanor_id},
        %Prima.OutboxRecord{kind: @record_kind, athanor_id: athanor_id},
        %{},
        _slot
      )
      when is_binary(athanor_id) and athanor_id != "",
      do: {:error, :not_owner}

  def close_record(%Prima.Actor{}, _record, _claim, _slot), do: {:error, :no_athanor}

  # ---------------------------------------------------------------------------
  # Reading
  # ---------------------------------------------------------------------------

  @doc """
  The cards `thread_id` reaches, each folded with the others
  (`Prima.Card.fold_set/1`), its key as named from that thread, and the
  jobs and the files on it, the newest `:per_card` of each (50 by
  default) with a count of the rest, and its `threads`: every thread
  that holds a row of that card, its jobs' and posts' among them, which
  a turn that reads the card records among its read threads. Beside
  them, the `jobs` of the thread's reach that name no card, the newest
  `:jobs` (50 by default) with a count of the rest (`jobs_more`), each
  as a card's jobs are. With `:card`, a key, that card alone, and no
  jobs beside it. Everything is read from one
  snapshot (`Arca.Repo.read_transaction/1`), so a deletion or a write
  committed meanwhile is seen whole or not at all. A thread the actor's
  athanor does not hold, a crew thread, or a key that names no card is
  `{:error, :not_found}`.

  A shared thread's side takes the platform actor and its reader in
  `:user`, and reads its cards through the reader's seat, the seat, the
  thread open and its card rows in one statement:
  each card with no jobs and no files, its `threads` that thread alone,
  no `jobs`, and beside them the `thread` read (its row). A thread
  without the seat, or closed, is `{:error, :not_found}`.
  """
  @spec read(Prima.Actor.t(), String.t(), keyword()) ::
          {:ok,
           %{
             required(:cards) => [entry()],
             required(:jobs) => [job()],
             required(:jobs_more) => non_neg_integer(),
             optional(:thread) => map()
           }}
          | {:error, term()}
  def read(actor, thread_id, opts \\ [])

  def read(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and is_list(opts) do
    Repo.Errors.on_file(actor, "Arca.Cards.read", fn ->
      Repo.read_transaction(fn -> Repo.committed(read!(actor, thread_id, opts)) end)
    end)
    |> Arca.Data.project()
  end

  def read(%Prima.Actor{scope: :platform} = actor, thread_id, opts)
      when is_binary(thread_id) and is_list(opts) do
    case Keyword.get(opts, :user) do
      person when is_binary(person) and person != "" ->
        Repo.Errors.on_file(actor, "Arca.Cards.read", fn ->
          Repo.read_transaction(fn -> Repo.committed(read_shared!(thread_id, person, opts)) end)
        end)
        |> Arca.Data.project()

      _no_reader ->
        {:error, :not_found}
    end
  end

  def read(%Prima.Actor{}, _thread_id, _opts), do: {:error, :no_athanor}

  defp read_shared!(thread_id, person, opts) do
    with {%Thread{} = thread, rows} <- seat_rows(thread_id, person, :open),
         scope = shared_scope(rows),
         {:ok, cards} <- Prima.Card.fold_set(scope.rows),
         {:ok, ids} <- chosen(Keyword.get(opts, :card), cards, scope, thread) do
      entries =
        cards
        |> Map.take(ids)
        |> Map.values()
        |> Enum.sort_by(& &1.seq)
        |> Enum.map(fn card ->
          %{
            card: card,
            key: key(scope, thread, card),
            jobs: [],
            jobs_more: 0,
            files: [],
            files_more: 0,
            threads: [thread.id]
          }
        end)

      {:ok, %{cards: entries, jobs: [], jobs_more: 0, thread: thread}}
    else
      {:error, {_kind, _id, _reason} = unreadable} -> {:error, {:unreadable_card, unreadable}}
      _no_seat_or_closed -> {:error, :not_found}
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp read!(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, opts) do
    with %Thread{kind: kind} = thread when kind in ["daily", "workspace"] <-
           Repo.get_by(Thread, athanor_id: athanor_id, id: thread_id),
         scope = scope!(actor, thread),
         {:ok, cards} <- Prima.Card.fold_set(scope.rows),
         {:ok, ids} <- chosen(Keyword.get(opts, :card), cards, scope, thread) do
      {jobs, jobs_more} =
        if Keyword.has_key?(opts, :card),
          do: {[], 0},
          else: cardless(athanor_id, thread, Keyword.get(opts, :jobs, @per_card))

      {:ok,
       actor
       |> entries(thread, scope, Map.take(cards, ids), Keyword.get(opts, :per_card, @per_card))
       |> Map.merge(%{jobs: jobs, jobs_more: jobs_more})}
    else
      {:error, {_kind, _id, _reason} = unreadable} -> {:error, {:unreadable_card, unreadable}}
      {:error, :not_found} -> {:error, :not_found}
      _other_thread -> {:error, :not_found}
    end
  end

  defp chosen(nil, cards, _scope, _thread), do: {:ok, Map.keys(cards)}

  defp chosen(key, cards, scope, thread) do
    case resolve(key, scope, thread) do
      id when is_map_key(cards, id) -> {:ok, [id]}
      _none -> {:error, :not_found}
    end
  end

  defp entries(%Prima.Actor{athanor_id: athanor_id}, thread, scope, cards, per_card) do
    ids = Map.keys(cards)
    requests = rows_naming(athanor_id, ids, :requests)
    posts = rows_naming(athanor_id, ids, :posts)
    jobs = jobs(athanor_id, requests)
    files = files(posts)

    threads =
      Enum.group_by(
        Enum.filter(scope.rows, &is_map_key(cards, &1.card_id || &1.id)) ++ requests ++ posts,
        &(&1.card_id || &1.id),
        & &1.thread_id
      )

    entries =
      cards
      |> Map.values()
      |> Enum.sort_by(& &1.seq)
      |> Enum.map(fn card ->
        card_jobs = Map.get(jobs, card.id, [])
        card_files = Map.get(files, card.id, [])

        %{
          card: card,
          key: key(scope, thread, card),
          jobs: Enum.take(card_jobs, per_card),
          jobs_more: max(length(card_jobs) - per_card, 0),
          files: Enum.take(card_files, per_card),
          files_more: max(length(card_files) - per_card, 0),
          threads: threads |> Map.get(card.id, []) |> Enum.uniq() |> Enum.sort()
        }
      end)

    %{cards: entries}
  end

  # The requests of the thread's reach that name no card, the newest
  # `limit` as jobs, newest first as `rows_naming/3` orders them, and how
  # many more there are.
  defp cardless(athanor_id, %Thread{} = thread, limit) when is_integer(limit) and limit >= 0 do
    reach =
      from(m in Message,
        join: c in Thread,
        on: c.id == m.thread_id and c.athanor_id == m.athanor_id,
        where: m.athanor_id == ^athanor_id and is_nil(m.card_id) and is_nil(m.card_rev),
        where: not is_nil(m.addressee) and is_nil(m.reply_to),
        where: m.status in ^@request_statuses
      )

    reach =
      if thread.kind == "daily",
        do: from([m, c] in reach, where: c.kind == "daily"),
        else: from(m in reach, where: m.thread_id == ^thread.id)

    requests =
      from(m in reach, order_by: [desc: m.inserted_at, desc: m.id], limit: ^limit)
      |> Repo.all()

    total = Repo.one(from(m in reach, select: count(m.id)))
    {Map.get(jobs(athanor_id, requests), nil, []), total - length(requests)}
  end

  # The requests or the posts that name the cards `ids`, newest first by
  # time, the id the later of two of one instant.
  defp rows_naming(_athanor_id, [], _which), do: []

  defp rows_naming(athanor_id, ids, which) do
    ids
    |> Enum.chunk_every(1_000)
    |> Enum.flat_map(fn chunk ->
      query =
        from(m in Message,
          where: m.athanor_id == ^athanor_id and not is_nil(m.card_id) and m.card_id in ^chunk,
          where: is_nil(m.card_rev)
        )

      query =
        case which do
          :requests ->
            from(m in query,
              where: not is_nil(m.addressee) and is_nil(m.reply_to),
              where: m.status in ^@request_statuses
            )

          :posts ->
            from(m in query, where: is_nil(m.addressee))
        end

      Repo.all(query)
    end)
    |> Enum.sort(&newer?/2)
  end

  defp newer?(a, b) do
    case DateTime.compare(a.inserted_at, b.inserted_at) do
      :gt -> true
      :lt -> false
      :eq -> a.id >= b.id
    end
  end

  # Each request as a job: asked when it was written, delivered when the
  # row that carried it into its member's thread was, ended when it was
  # answered or stopped, and how it stands. One delivered to a member whose
  # turn there is paused, waiting on the person, reads `stopped` with no
  # end, as its workspace thread does (`Arca.TurnStorage`'s "Workspace
  # threads"), and `at work` again once that turn goes on.
  defp jobs(_athanor_id, []), do: %{}

  defp jobs(athanor_id, requests) do
    delivered = delivered(athanor_id, requests)
    paused = paused(athanor_id, requests)

    outcomes =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.id in ^Enum.map(requests, & &1.resolved_by),
        select: {m.id, m.outcome}
      )
      |> Repo.all()
      |> Map.new()

    requests
    |> Enum.map(fn request ->
      delivered_at = Map.get(delivered, request.id)
      paused? = MapSet.member?(paused, {request.thread_id, request.addressee})

      {request.card_id,
       %{
         id: request.id,
         thread_id: request.thread_id,
         member: request.addressee,
         title: title(ThreadStorage.payload(request)),
         text: request.content,
         state: job_state(request, delivered_at, paused?, outcomes),
         asked_at: request.inserted_at,
         delivered_at: delivered_at,
         ended_at: request.resolved_at
       }}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # A request's title, as the crew writes it beside its task.
  defp title(%{"title" => title}) when is_binary(title), do: title
  defp title(_payload), do: nil

  defp job_state(%Message{status: "pending"}, nil, _paused?, _outcomes), do: "asked"
  defp job_state(%Message{status: "pending"}, _delivered, true, _outcomes), do: "stopped"
  defp job_state(%Message{status: "pending"}, _delivered, false, _outcomes), do: "at work"
  defp job_state(%Message{status: "expired"}, _delivered, _paused?, _outcomes), do: "stopped"

  defp job_state(
         %Message{status: "answered", resolved_by: reply},
         _delivered,
         _paused?,
         outcomes
       ),
       do: Map.get(outcomes, reply) || "done"

  # The members whose thread under a request's room holds a paused turn, as
  # `{room, member}`.
  defp paused(athanor_id, requests) do
    rooms = requests |> Enum.map(& &1.thread_id) |> Enum.uniq()

    from(t in Turn,
      join: c in Thread,
      on: c.id == t.thread_id and c.athanor_id == t.athanor_id,
      where: t.athanor_id == ^athanor_id and t.status == "paused",
      where: c.kind == "crew" and c.parent_id in ^rooms,
      select: {c.parent_id, c.agent}
    )
    |> Repo.all()
    |> MapSet.new()
  end

  # The row that carried each request into its member's thread: a row of
  # a crew thread under the request's room, sent as the request was, its
  # payload naming the request.
  defp delivered(athanor_id, requests) do
    rooms = requests |> Enum.map(& &1.thread_id) |> Enum.uniq()
    senders = requests |> Enum.map(& &1.sent_by) |> Enum.uniq()
    since = requests |> Enum.map(& &1.inserted_at) |> Enum.min(DateTime)
    wanted = MapSet.new(requests, & &1.id)

    from(m in Message,
      join: c in Thread,
      on: c.id == m.thread_id and c.athanor_id == m.athanor_id,
      where: m.athanor_id == ^athanor_id and c.kind == "crew" and c.parent_id in ^rooms,
      where: m.sent_by in ^senders and not is_nil(m.payload) and m.inserted_at >= ^since,
      select: {m.payload, m.inserted_at}
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn {payload, at}, acc ->
      case ThreadStorage.payload(%{payload: payload}) do
        %{"request_id" => id} when is_binary(id) ->
          if MapSet.member?(wanted, id),
            do: Map.update(acc, id, at, &Enum.min([&1, at], DateTime)),
            else: acc

        _other ->
          acc
      end
    end)
  end

  defp files(posts) do
    posts
    |> Enum.flat_map(fn post ->
      for %{"stored_name" => name} = ref <- List.wrap(ThreadStorage.payload(post)["attachments"]),
          is_binary(name),
          do:
            {post.card_id,
             %{
               post: post.id,
               stored_name: name,
               name: ref["filename"],
               media_type: ref["media_type"],
               size: ref["size"],
               at: post.inserted_at
             }}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # ---------------------------------------------------------------------------
  # Settling
  # ---------------------------------------------------------------------------

  @doc """
  Set how each card of `ids`, and every card inside a card of `deep` at
  every level, stands on its first row, from the rows as they stand:
  `status` `pending` while it is visible and waiting, `answered` while
  the question as it stands has its answer, nil otherwise, and
  `resolved_by` and `resolved_at` the row that closed it. `deep` names
  the cards a write dismissed or moved by `inside`, whose insides it may
  hide or show. Only a first row that moved is written. Answers the
  cards of the reach of every card named, by id. An in-transaction
  helper: it runs in the transaction of every write that adds, takes
  away or moves a card's row.
  """
  @spec settle!(Prima.Actor.t(), [String.t()], [String.t()]) ::
          %{optional(String.t()) => Prima.Card.t()}
  # arca:db-raise-ok inside the caller's transaction
  def settle!(%Prima.Actor{athanor_id: athanor_id} = actor, ids, deep)
      when is_binary(athanor_id) and athanor_id != "" and is_list(ids) and is_list(deep) do
    Repo.Errors.bound!(actor)

    from(m in Message,
      join: c in Thread,
      on: c.id == m.thread_id and c.athanor_id == m.athanor_id,
      where: m.athanor_id == ^athanor_id and m.id in ^Enum.uniq(ids),
      where: m.kind == "card" and is_nil(m.card_id),
      select: c
    )
    |> Repo.all()
    |> Enum.uniq_by(fn %Thread{kind: kind, id: id} ->
      if kind == "daily", do: :daily, else: id
    end)
    |> Enum.reduce(%{}, fn thread, acc ->
      scope = scope!(actor, thread)
      cards = fold!(scope.rows)
      named = Enum.filter(ids, &Map.has_key?(cards, &1))
      inner = inside(Enum.filter(deep, &Map.has_key?(cards, &1)), cards)
      Enum.each(Enum.uniq(named ++ inner), &kept!(actor, scope.firsts[&1], cards[&1]))
      Map.merge(acc, cards)
    end)
  end

  def settle!(%Prima.Actor{}, _ids, _deep),
    do: Arca.QueryHelpers.no_athanor!("Arca.Cards.settle!/3")

  @doc false
  # Every card of the daily threads settled again, as the deletion of a
  # daily thread does: a card that lost a row there reads as its rows now
  # stand, whatever it stands as, and an open one inside a card that lost
  # its dismissal or its place is visible again. An in-transaction helper.
  @spec settle_daily!(Prima.Actor.t()) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def settle_daily!(%Prima.Actor{athanor_id: athanor_id} = actor)
      when is_binary(athanor_id) and athanor_id != "" do
    Repo.Errors.bound!(actor)
    scope = scope!(actor, %Thread{kind: "daily", athanor_id: athanor_id})
    cards = fold!(scope.rows)
    for {id, card} <- cards, do: kept!(actor, scope.firsts[id], card)
    :ok
  end

  @doc false
  # The cards made in the threads `ids`, which a deletion takes, taken
  # whole before their rows go: their card rows in other threads, Aqua's
  # changes and a canvas's acts, are deleted, and every other row there
  # that names one, the person's act, a request or a post, keeps its words
  # and loses the link. An in-transaction helper of
  # `Arca.ThreadStorage.delete/4`.
  @spec forget!(Prima.Actor.t(), [String.t()]) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def forget!(%Prima.Actor{athanor_id: athanor_id} = actor, ids)
      when is_binary(athanor_id) and athanor_id != "" and is_list(ids) do
    Repo.Errors.bound!(actor)

    made =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.thread_id in ^ids,
        where: m.kind == "card" and is_nil(m.card_id),
        select: m.id
      )

    elsewhere =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.thread_id not in ^ids,
        where: not is_nil(m.card_id) and m.card_id in subquery(made)
      )

    from(m in elsewhere,
      join: t in Thread,
      on: t.id == m.thread_id and t.athanor_id == m.athanor_id,
      where: t.kind in ^Thread.room_kinds(),
      distinct: true,
      select: m.thread_id
    )
    |> Repo.all()
    |> Enum.each(&note(actor, &1))

    {_deleted, _} = Repo.delete_all(from(m in elsewhere, where: m.kind == "card"))
    {_cleared, _} = Repo.update_all(elsewhere, set: [card_id: nil, card_rev: nil])
    :ok
  end

  # Every card inside the cards `ids`, at every level.
  defp inside(ids, cards) do
    children = Enum.group_by(Map.values(cards), & &1.fields["inside"], & &1.id)
    ids |> Enum.flat_map(&Map.get(children, &1, [])) |> walk(children, %{})
  end

  defp walk([], _children, seen), do: Map.keys(seen)

  defp walk([id | rest], children, seen) do
    if Map.has_key?(seen, id),
      do: walk(rest, children, seen),
      else: walk(Map.get(children, id, []) ++ rest, children, Map.put(seen, id, true))
  end

  defp kept!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Message{} = first,
         %Prima.Card{} = card
       ) do
    status =
      cond do
        Prima.Card.visible_and_waiting?(card) -> "pending"
        card.answer -> "answered"
        true -> nil
      end

    unless {first.status, first.resolved_by, first.resolved_at} ==
             {status, card.closed_by, card.closed_at} do
      {1, _} =
        from(m in Message, where: m.athanor_id == ^athanor_id and m.id == ^first.id)
        |> Repo.update_all(
          set: [status: status, resolved_by: card.closed_by, resolved_at: card.closed_at]
        )

      note(actor, first.thread_id)
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # The reach of a thread
  # ---------------------------------------------------------------------------

  # The daily or workspace thread a write lands in, its row held after the
  # athanor's (`Arca.ThreadStorage.lock_threads!/2`).
  # arca:db-raise-ok inside the caller's transaction
  defp room!(actor, thread_id) do
    case ThreadStorage.lock_threads!(actor, [thread_id]) do
      [%Thread{kind: kind} = thread] when kind in ["daily", "workspace"] -> thread
      [%Thread{}] -> Repo.rollback(:not_a_room)
      [] -> Repo.rollback(:thread_not_found)
    end
  end

  @doc false
  # Whether a task card of the workspace thread `workspace` stands open
  # (`Prima.Card.open_task?/1`), as its canvas counts its tasks: what keeps
  # a reported thread from reading done (`Arca.TurnStorage`'s state rule).
  # Cards whose rows do not fold count as none. An in-transaction helper.
  @spec open_task?(Prima.Actor.t(), Thread.t()) :: boolean()
  # arca:db-raise-ok inside the caller's transaction
  def open_task?(%Prima.Actor{athanor_id: athanor_id}, %Thread{kind: "workspace"} = workspace)
      when is_binary(athanor_id) and athanor_id != "" do
    case card_rows!(athanor_id, workspace) do
      {[], _rows} ->
        false

      {_firsts, rows} ->
        case Prima.Card.fold_set(rows) do
          {:ok, cards} -> Enum.any?(Map.values(cards), &Prima.Card.open_task?/1)
          {:error, _unfolded} -> false
        end
    end
  end

  # The rows of the cards a thread reaches, as the fold reads them, with
  # their first rows as stored, the first rows' `seq`, and the day of each
  # daily thread that holds one.
  defp scope!(%Prima.Actor{athanor_id: athanor_id}, %Thread{} = thread) do
    {firsts, rows} = card_rows!(athanor_id, thread)
    homes = firsts |> Enum.map(& &1.thread_id) |> Enum.uniq()

    days =
      if thread.kind == "daily" and homes != [] do
        from(c in Thread,
          where: c.athanor_id == ^athanor_id and c.id in ^homes,
          select: {c.id, c.day}
        )
        |> Repo.all()
        |> Map.new()
      else
        %{}
      end

    %{
      rows: rows,
      firsts: Map.new(firsts, &{&1.id, &1}),
      seqs: Map.new(firsts, &{&1.id, &1.seq}),
      days: days
    }
  end

  # The first rows of the cards a thread reaches as stored, and every row
  # of those cards as the fold reads them.
  # arca:db-raise-ok inside the caller's transaction
  defp card_rows!(athanor_id, %Thread{} = thread) do
    rest =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and not is_nil(m.card_id) and not is_nil(m.card_rev),
        where: m.card_id in subquery(from(f in first_rows(athanor_id, thread), select: f.id))
      )

    firsts = Repo.all(first_rows(athanor_id, thread))
    rows = if firsts == [], do: [], else: Enum.map(firsts ++ Repo.all(rest), &fold_row/1)
    {firsts, rows}
  end

  defp first_rows(athanor_id, %Thread{kind: "daily"}) do
    from(m in Message,
      join: c in Thread,
      on: c.id == m.thread_id and c.athanor_id == m.athanor_id,
      where: m.athanor_id == ^athanor_id and c.kind == "daily",
      where: m.kind == "card" and is_nil(m.card_id)
    )
  end

  defp first_rows(athanor_id, %Thread{id: thread_id}) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.thread_id == ^thread_id,
      where: m.kind == "card" and is_nil(m.card_id)
    )
  end

  defp fold_row(%Message{} = row) do
    %{
      id: row.id,
      kind: row.kind,
      card_id: row.card_id,
      card_rev: row.card_rev,
      inserted_at: row.inserted_at,
      payload: ThreadStorage.payload(row),
      seq: row.seq,
      thread_id: row.thread_id
    }
  end

  defp card_row?(row, card_id), do: row.id == card_id or row.card_id == card_id

  defp fold_card(rows, card_id) do
    case Prima.Card.fold(Enum.filter(rows, &card_row?(&1, card_id))) do
      {:ok, card} -> card
      {:error, _none} -> nil
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp fold!(rows) do
    case Prima.Card.fold_set(rows) do
      {:ok, cards} -> cards
      {:error, reason} -> Repo.rollback({:unreadable_card, reason})
    end
  end

  # A key as named from `thread`: a card of another day's thread carries
  # its day.
  defp key(scope, %Thread{id: thread_id}, %Prima.Card{} = card) do
    seq = card.seq || Map.fetch!(scope.seqs, card.id)

    case card.thread_id do
      ^thread_id -> Prima.Card.key(seq)
      other -> Prima.Card.key(seq, Map.fetch!(scope.days, other))
    end
  end

  # The first row a key names from `thread`, or nil: a plain key names a
  # card of that thread, a key with a day one of that day's daily thread.
  defp resolve(key, scope, %Thread{} = thread) do
    case Prima.Card.parse_key(key) do
      {:ok, {day, seq}} ->
        home =
          cond do
            is_nil(day) or day == thread.day ->
              thread.id

            thread.kind == "daily" ->
              Enum.find_value(scope.days, fn {id, d} -> if d == day, do: id end)

            true ->
              nil
          end

        Enum.find_value(scope.firsts, fn {id, first} ->
          if first.thread_id == home and first.seq == seq, do: id
        end)

      :error ->
        nil
    end
  end

  # ---------------------------------------------------------------------------
  # A shared thread's side
  # ---------------------------------------------------------------------------

  # The person an athanor is: its owner, for whom its Aqua writes.
  defp owner(athanor_id) do
    Repo.one(from(a in Athanor, where: a.id == ^athanor_id, select: a.owner_user_id))
  end

  # A write's shared thread: locked, then the person's seat and the
  # thread's card rows read in one statement, the thread open. Answers
  # the thread and the reach of its cards.
  # arca:db-raise-ok inside the caller's transaction
  defp seated!(thread_id, person) do
    with %Thread{} <- Arca.SharedThreads.lock!(thread_id),
         {%Thread{} = thread, rows} <- seat_rows(thread_id, person, :any) do
      if thread.archived_at, do: Repo.rollback(:archived)
      {thread, shared_scope(rows)}
    else
      _none -> Repo.rollback(:thread_not_found)
    end
  end

  # The thread, read from `person`'s active seat in it, with its card rows,
  # in one statement; nil without the seat, or closed when `:open`.
  # arca:unscoped-ok a shared thread is no athanor's; its card rows are read through the reader's own seat.
  defp seat_rows(thread_id, person, which) do
    query =
      from(m in SharedThreadMember,
        join: t in Thread,
        on: t.id == m.thread_id and is_nil(t.athanor_id),
        left_join: c in Message,
        on: c.thread_id == m.thread_id and is_nil(c.athanor_id) and c.kind == "card",
        where: m.thread_id == ^thread_id and m.user_id == ^person and m.status == "active",
        select: {t, c}
      )

    query =
      if which == :open, do: from([_m, t] in query, where: is_nil(t.archived_at)), else: query

    case Repo.all(query) do
      [] -> nil
      [{thread, _} | _] = rows -> {thread, for({_, %Message{} = row} <- rows, do: row)}
    end
  end

  # A shared thread's reach: its own cards alone, named by plain keys.
  defp shared_scope(rows) do
    firsts = Enum.filter(rows, &is_nil(&1.card_id))

    %{
      rows: Enum.map(rows, &fold_row/1),
      firsts: Map.new(firsts, &{&1.id, &1}),
      seqs: Map.new(firsts, &{&1.id, &1.seq}),
      days: %{}
    }
  end

  # The act's frame credential, read live in the act's transaction after
  # the thread's lock: the person's, bound to the thread, active, live and
  # not past its deadline. Every end of a frame's right revokes it, so
  # this one read stands for each.
  # arca:unscoped-ok a shared thread's frame credential is read by its id, bound to the thread and its person.
  # arca:db-raise-ok inside the caller's transaction
  defp live!(id, thread_id, person) do
    unless Repo.exists?(standing_frame(FrameCredential, id, thread_id, person)),
      do: Repo.rollback(:revoked)
  end

  # An own thread's act's frame credential, read so in the actor's
  # athanor, bound to the frame's binding (`"daily"` or the workspace
  # thread's id): a canvas named anew and a layout published revoke the
  # frames that no longer draw the thread (`Arca.ThreadStorage`,
  # `Arca.Layouts`), so this one read stands for each.
  # arca:db-raise-ok inside the caller's transaction
  defp own_live!(%Prima.Actor{athanor_id: athanor_id}, attrs, frame) do
    with {:ok, id} <- frame_credential(attrs),
         person when is_binary(person) and person != "" <- Map.get(attrs, :person_id),
         true <-
           Repo.exists?(
             standing_frame(
               from(f in FrameCredential, where: f.athanor_id == ^athanor_id),
               id,
               frame,
               person
             )
           ) do
      :ok
    else
      _none -> Repo.rollback(:revoked)
    end
  end

  # A frame's credential `id` among `credentials`: the person's, bound to
  # `binding`, active, live and not past its deadline.
  defp standing_frame(credentials, id, binding, person) do
    now = DateTime.utc_now()

    from(f in credentials,
      where: f.id == ^id,
      where: f.thread == ^binding and f.user_id == ^person,
      where: f.state == "active" and f.purpose == "live" and f.deadline > ^now
    )
  end

  # The thread's newest row's `seq`, through the person's seat.
  # arca:unscoped-ok a shared thread is no athanor's; its rows are read through the sender's own seat.
  defp newest_seq(thread_id, person) do
    from(s in Message,
      join: m in SharedThreadMember,
      on: m.thread_id == s.thread_id and m.user_id == ^person and m.status == "active",
      where: s.thread_id == ^thread_id and is_nil(s.athanor_id),
      select: max(s.seq)
    )
    |> Repo.one()
    |> Kernel.||(0)
  end

  # The thread's state head revision, 0 while it has none, through the
  # person's seat.
  # arca:unscoped-ok a shared thread's state is no athanor's; its head is read through the sender's own seat.
  defp head_revision(thread_id, person) do
    from(f in FrameState,
      join: m in SharedThreadMember,
      on: m.thread_id == f.scope and m.user_id == ^person and m.status == "active",
      where: f.scope == ^thread_id and f.key == "" and is_nil(f.athanor_id),
      select: f.revision
    )
    |> Repo.one()
    |> Kernel.||(0)
  end

  # A card row of a shared thread through its one insert, under the lock
  # the caller holds.
  # arca:db-raise-ok inside the caller's transaction
  defp shared_row!(thread_id, row, now, fields) do
    fields =
      Map.merge(fields, %{
        id: row.id,
        kind: "card",
        card_id: row.card_id,
        card_rev: row.card_rev,
        payload: Jason.encode!(fields.payload)
      })

    case Arca.SharedMessages.insert!(thread_id, fields, now) do
      {:ok, %Message{} = written} -> written
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # A shared thread's write, announced after the outermost transaction
  # commits with its thread and no athanor.
  defp shared_note(%Prima.Actor{instance: instance}, thread_id) do
    noted = {instance, nil, thread_id}
    Repo.after_commit({@event, noted}, fn -> announce(noted) end)
  end

  # What a card row's `content` holds: the title and text it sets, so
  # search finds them.
  defp content(%{} = set) do
    [set["title"], set["text"]]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join("\n\n")
  end

  defp content(_none), do: ""

  # ---------------------------------------------------------------------------
  # The announcement
  # ---------------------------------------------------------------------------

  @doc false
  # Note that `actor`'s write moved what the daily or workspace thread
  # `thread_id`'s cards stream shows: announced once after the outermost
  # transaction commits, or at once outside one (`Arca.Repo.after_commit/2`),
  # with the writer's own CYFR and athanor, so two athanors' writes in one
  # transaction are each announced on their own. Every write of a row a
  # picture is read from notes it there, so no caller can leave it out.
  @spec note(Prima.Actor.t(), String.t()) :: :ok
  def note(%Prima.Actor{instance: instance, athanor_id: athanor_id}, thread_id)
      when is_binary(athanor_id) and is_binary(thread_id) do
    noted = {instance, athanor_id, thread_id}
    Repo.after_commit({@event, noted}, fn -> announce(noted) end)
  end

  defp announce({instance, athanor_id, thread_id}) do
    :telemetry.execute(@event, %{count: 1}, %{
      instance: instance,
      athanor_id: athanor_id,
      thread_id: thread_id
    })
  end
end
