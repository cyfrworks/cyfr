# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ThreadStorage do
  @moduledoc """
  Persistence for the athanor's threads and their messages — the
  durable record (`Aqua.Tape` writes it, `PrismWeb.ThreadPaneLive` shows
  it).

  A thread belongs to the athanor of the context that opened it, and so
  to its person, who reads it and sends the next message. Reads scope
  through `Arca.QueryHelpers.where_tenant/2` (a context without an
  athanor raises, fail closed) and every write stamps the context's
  athanor.

  Message rows are appended in `seq` order by `append/3`; the unique index
  on `(thread_id, seq)` is what makes two writers appending at once
  safe — the loser retries with the next number. The two writers of a
  message row, `append/3` and `insert_message!/4`, read its thread by
  its id inside their transaction and write only to one the actor's
  athanor holds: another athanor's thread and a shared thread, which no
  athanor holds (`Arca.SharedMessages` writes its lines), are refused
  with nothing written.

  ## The claim

  `active_turn_id` is which turn holds the thread, and it is the only
  evidence of that: a runner process is a lookup, never
  ownership. `claim/4` takes it in one statement naming the turn and the
  consumed sequence the claimant read, `release/3` gives it up, and
  `take_claim!/3` is the takeover a recovery makes inside its own
  transaction — admitted only for a thread nobody holds or one whose
  holder is not another live opening (`claim_holder/2`). The claim has no
  lease of its own: it is alive while its holder, an opening's activation,
  holds the lease.

  ## Archive

  A daily or a workspace thread is archived by its person (`archive/2`)
  or by the athanor's setting after days with no activity
  (`archive_idle/2`, the retention kind `archive_days`), never while work
  remains in it or in a crew thread under it; the setting's archive also
  leaves a thread with a card that waits on its person. It is an ordinary thread
  behind the list's Archived filter: it stays readable and searchable,
  admits everything but the server's nudge (`Aqua.Nudge`),
  and keeps its files. New work there takes
  it out again (`unarchive!/2`). A crew member's thread is never
  archived: it is retired (`retire/2`), never while work runs in it. No thread
  is deleted by age; a deletion is the person's (`delete/4`).

  ## Read threads

  A turn, an execution and a guest object record the ids of the threads
  whose posts they came to hold, as the JSON text of the sorted list
  (`threads_text/1`, read back by `threads_of/1`), so that a deletion
  finds every turn that read a thread by the exact JSON string of its id
  in that text (`delete/4`).
  """

  import Ecto.Query
  # Every function takes the `Prima.Actor` first and matches it in the
  # head; an actor whose athanor is nil OR the empty string is
  # `{:error, :no_athanor}` before any query, and `insert_message!/4`,
  # which runs inside a caller's transaction, raises instead.
  require Logger

  alias Arca.QueryHelpers
  alias Arca.Repo
  alias Arca.Schemas.Athanor
  alias Arca.Schemas.Thread
  alias Arca.Schemas.Message

  @typedoc """
  A brain session a clearing or a deletion owed its removal
  (`Prima.OutboxRecord.brain_forget/1`): its thread, and the session
  generation it was held under.
  """
  @type forgotten :: %{thread_id: String.t(), generation: non_neg_integer()}

  # The two reserved row authors, spelled once in the schema.
  @agent_author Message.agent_author()
  @system_author Message.system_author()
  @room_kinds Thread.room_kinds()

  # The rows a person reads as posts: what a turn writes for itself
  # (`tool_call`, `tool_result`, `compaction`, `turn_aborted`, `page_call`,
  # `page_result`, `woke`) is none.
  @post_kinds ~w(text error system opening pointer report)
  # Search reads a card's rows too, whose text holds the title and the
  # text each sets; nothing else that chooses posts does.
  @search_kinds ["card" | @post_kinds]

  # The most posts one search answers, and how many rows it reads at a
  # time while it looks for them.
  @search_max 20
  @search_batch 200

  # ---------------------------------------------------------------------------
  # Threads
  # ---------------------------------------------------------------------------

  @doc """
  The kinds of a person's rooms, the threads a crew member's child thread
  works under and their list holds: daily and workspace threads
  (`Arca.Schemas.Thread.room_kinds/0`).
  """
  @spec room_kinds() :: [String.t()]
  def room_kinds, do: @room_kinds

  @doc """
  The statuses a request to a crew member stands in
  (`Arca.Schemas.Message.request_statuses/0`).
  """
  @spec request_statuses() :: [String.t()]
  defdelegate request_statuses(), to: Message

  @doc """
  Whether a daily or a workspace thread, as `get/2` or `list/2` answers
  it, is archived (`Arca.Schemas.Thread.archived?/1`); a crew thread never
  is.
  """
  @spec archived?(map()) :: boolean()
  defdelegate archived?(thread), to: Thread

  @doc """
  Whether `row` is one a person reads as a post: what a turn writes for
  itself is drawn as its steps, never as a post (`messages/3`'s `posts:`).
  """
  @spec post?(map()) :: boolean()
  def post?(%{kind: kind}), do: kind in @post_kinds

  @doc "The kinds of the rows a person reads as posts (`post?/1`)."
  @spec post_kinds() :: [String.t()]
  def post_kinds, do: @post_kinds

  @doc """
  The athanor's threads, most recently active first. `opts`: `:limit`
  (200 by default; `:none` reads every thread the other options admit, as
  the shell's complete list of workspace threads does), `:kind` (one of `Arca.Schemas.Thread.kinds/0`, or a
  list of them; every kind when absent), `:archived` (`true` for the
  archived ones alone, `false` for the others; both when absent) and
  `:title`, text a thread's title holds: a plain substring match made by
  the store's own query, with its order and limit, over every thread of
  the athanor, ASCII letters folded to lower case on both sides and every
  other character matched as itself, so no character of the text is a
  pattern (a daily thread's title is its day in words, `day_title/1`).
  `nil` matches every
  title. `:tag`, one tag a workspace thread carries, an element of its
  list equal to the text whole once it is written in lower case, matched
  by the store's own query over every thread of the athanor before its
  order and limit; `nil` matches every thread. `:counted`, `true` for the
  threads alone that hold something a list counts, chosen the same way:
  a post the person has not seen (`unread/2`), a turn running there
  (`running/1`), or work that waits on them. Each daily and workspace
  thread says whether a turn there waits on its person's answer now
  (`asks`, `Arca.TurnStorage.read_now/2`), for which a workspace thread's
  state reads `needs_you`.
  """
  @spec list(Prima.Actor.t(), keyword()) ::
          [map()] | {:error, :no_athanor | :database_error | :instance_closed}
  def list(actor, opts \\ [])

  def list(%Prima.Actor{athanor_id: athanor_id} = actor, opts)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.list", fn ->
      query =
        case Keyword.get(opts, :kind) do
          nil -> Thread
          kinds when is_list(kinds) -> from(c in Thread, where: c.kind in ^kinds)
          kind -> from(c in Thread, where: c.kind == ^kind)
        end

      query =
        case Keyword.get(opts, :archived) do
          nil -> query
          true -> from(c in query, where: not is_nil(c.archived_at))
          false -> from(c in query, where: is_nil(c.archived_at))
        end

      query =
        case Keyword.get(opts, :title) do
          nil -> query
          title when is_binary(title) -> from(c in query, where: ^titled(title))
        end

      query =
        case Keyword.get(opts, :tag) do
          nil -> query
          tag when is_binary(tag) -> from(c in query, where: ^tagged(tag))
        end

      query = if Keyword.get(opts, :counted), do: counted(query, actor), else: query

      query =
        from(c in query, order_by: [desc: coalesce(c.last_message_at, c.inserted_at), desc: c.id])

      query
      |> limited(Keyword.get(opts, :limit, 200))
      |> QueryHelpers.where_tenant(actor)
      |> Repo.all()
      |> then(&Arca.TurnStorage.read_now(actor, &1))
    end)
    |> Arca.Data.project()
  end

  def list(%Prima.Actor{}, _opts), do: {:error, :no_athanor}

  defp limited(query, :none), do: query

  defp limited(query, limit) when is_integer(limit) and limit >= 0,
    do: from(c in query, limit: ^limit)

  # A title holding `text`, matched by the store: ASCII letters folded to
  # lower case on both sides, by SQLite's `lower/1`, which folds ASCII
  # alone, and `%`, `_` and `\\` escaped so no character is a pattern.
  defp titled(text) do
    pattern =
      text
      |> String.downcase(:ascii)
      |> String.replace("\\", "\\\\")
      |> String.replace("%", "\\%")
      |> String.replace("_", "\\_")

    title_like("%" <> pattern <> "%")
  end

  defp title_like(pattern),
    do: dynamic([c], fragment("lower(?) LIKE ? ESCAPE '\\'", c.title, ^pattern))

  # A thread carrying the tag `tag`: an element of its list equal to it
  # whole, the text written in lower case as a tag is. No character of it
  # is a pattern, and a thread with no tags carries none.
  defp tagged(tag) do
    dynamic(
      [c],
      fragment(
        "EXISTS (SELECT 1 FROM json_each(?) WHERE value = ?)",
        c.tags,
        ^String.downcase(tag)
      )
    )
  end

  # The threads holding a post the person has not seen, as `unread/2`
  # counts them, work going on there, or work waiting on them.
  defp counted(query, actor) do
    unseen =
      from(m in Message,
        where:
          m.thread_id == parent_as(:thread).id and
            m.athanor_id == parent_as(:thread).athanor_id and
            m.seq > parent_as(:thread).read_seq,
        where: ^unseen_kind()
      )

    from(c in query,
      as: :thread,
      where:
        exists(unseen) or c.workspace_state == "needs_you" or
          c.id in subquery(Arca.TurnStorage.rooms_asking(actor)) or
          c.id in subquery(running_rooms(actor))
    )
  end

  # The daily and workspace threads work goes on in now, their own or that
  # of a crew thread under them: a turn runs there, by the claim it holds, or
  # its program left something running (`Arca.TurnStorage.keep_behind/4`).
  # Only a turn this opening of the file runs: one an ended opening left is
  # not running, whatever its row says, until this one takes it over.
  defp running_rooms(%Prima.Actor{instance: instance, athanor_id: athanor_id}) do
    me =
      case Arca.ControlPlane.owner(instance) do
        {:ok, activation} -> activation
        :none -> ""
      end

    from(c in Thread,
      left_join: t in Arca.Schemas.Turn,
      on:
        t.id == c.active_turn_id and t.athanor_id == c.athanor_id and t.status == "running" and
          t.runner_id == ^me,
      where: c.athanor_id == ^athanor_id,
      where: ^dynamic([_c, t], not is_nil(t.id) or ^Arca.TurnStorage.left_running()),
      select: coalesce(c.parent_id, c.id)
    )
  end

  # A message that counts as unseen past a read mark: a post, and not the
  # person's own words.
  defp unseen_kind do
    dynamic(
      [m],
      m.kind in ^@post_kinds and
        (m.sent_by != "person" or m.author in ^[@agent_author, @system_author])
    )
  end

  @doc """
  One thread of the context's athanor, as `list/2` answers it: a daily or
  a workspace thread with whether a turn there waits on its person's
  answer now (`asks`), for which a workspace thread's state reads
  `needs_you`.
  """
  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def get(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.get", fn ->
      with {:ok, thread} <- thread_row(actor, id) do
        [read] = Arca.TurnStorage.read_now(actor, [thread])
        {:ok, read}
      end
    end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  # The row itself, for the writers here that act on it inside their own
  # rescue or transaction; `get/2` is its projection.
  # arca:db-raise-ok inside the caller's rescue.
  defp thread_row(actor, id) do
    from(c in Thread, where: c.id == ^id)
    |> QueryHelpers.where_tenant(actor)
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      thread -> {:ok, thread}
    end
  end

  @doc """
  The daily thread of `day` in the context's athanor, made when there is
  none: one per date, titled with the date, attributed to the context's
  user. Nothing else about the day is stored; which date is today is the
  caller's (`Aqua.Day`).

  One locking transaction looks for the day and inserts it, so two
  callers making the same day at once leave one row and both answer it;
  the unique index on `(athanor_id, day)` holds one row per day as well,
  and a caller it refuses reads the winner's.
  """
  @spec daily(Prima.Actor.t(), Date.t()) ::
          {:ok, map()}
          | {:error, :no_athanor | {:invalid, map()} | :database_error | :instance_closed}
  def daily(%Prima.Actor{athanor_id: athanor_id} = actor, %Date{} = day)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.daily", fn ->
      case Repo.locking_transaction(fn -> day_or_new(actor, day) end) do
        {:error, %Ecto.Changeset{errors: errors}} = refused ->
          if unique_day?(errors), do: day_row(actor, day), else: refused

        answer ->
          answer
      end
    end)
    |> Arca.Data.project()
  end

  def daily(%Prima.Actor{}, _day), do: {:error, :no_athanor}

  @doc """
  The daily thread of `day` in the context's athanor, if one was made:
  a read, which makes nothing. `{:error, :not_found}` for a day with none.
  """
  @spec day(Prima.Actor.t(), Date.t()) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def day(%Prima.Actor{athanor_id: athanor_id} = actor, %Date{} = day)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.day", fn -> day_row(actor, day) end)
    |> Arca.Data.project()
  end

  def day(%Prima.Actor{}, _day), do: {:error, :no_athanor}

  @doc """
  A daily thread's title, written once at its making: its day in words,
  "Sat 12 Dec 2026", the one name every list, title and search reads, and
  what a page names a day by before its thread is made.
  """
  @spec day_title(Date.t()) :: String.t()
  def day_title(%Date{} = day), do: Calendar.strftime(day, "%a %-d %b %Y")

  defp day_or_new(actor, day) do
    lock_athanor(actor)

    case day_row(actor, day) do
      {:ok, thread} ->
        thread

      {:error, :not_found} ->
        insert_thread(actor, %{kind: "daily", day: day, title: day_title(day)})
    end
  end

  # arca:db-raise-ok inside the caller's rescue or transaction.
  defp day_row(actor, day) do
    from(c in Thread, where: c.kind == "daily" and c.day == ^day)
    |> QueryHelpers.where_tenant(actor)
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      thread -> {:ok, thread}
    end
  end

  # The `(athanor_id, day)` index, on whichever of its fields it is reported.
  defp unique_day?(errors) do
    Enum.any?(errors, fn
      {field, {_msg, meta}} when field in [:athanor_id, :day] ->
        Keyword.get(meta, :constraint) == :unique

      _other ->
        false
    end)
  end

  @doc """
  The daily thread of the context's athanor nearest `day` on one side of
  it: the latest one before it (`:before`) or the earliest one after it
  (`:after`). `{:error, :not_found}` when there is none that way.
  """
  @spec adjacent_day(Prima.Actor.t(), Date.t(), :before | :after) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def adjacent_day(%Prima.Actor{athanor_id: athanor_id} = actor, %Date{} = day, side)
      when is_binary(athanor_id) and athanor_id != "" and side in [:before, :after] do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.adjacent_day", fn ->
      query =
        case side do
          :before ->
            from(c in Thread, where: c.kind == "daily" and c.day < ^day, order_by: [desc: c.day])

          :after ->
            from(c in Thread, where: c.kind == "daily" and c.day > ^day, order_by: [asc: c.day])
        end

      from(c in query, limit: 1)
      |> QueryHelpers.where_tenant(actor)
      |> Repo.one()
      |> case do
        nil -> {:error, :not_found}
        thread -> {:ok, thread}
      end
    end)
    |> Arca.Data.project()
  end

  def adjacent_day(%Prima.Actor{}, _day, _side), do: {:error, :no_athanor}

  @doc """
  Move the thread's read mark to `seq`, forward only: one statement that
  lands only on a mark below it, so of two devices marking at once the
  further one stands, and a mark never moves back. A `seq` past the
  thread's last message marks that message. Answers the mark as it
  stands after the statement.
  """
  @spec mark_read(Prima.Actor.t(), String.t(), non_neg_integer()) ::
          {:ok, non_neg_integer()}
          | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def mark_read(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, seq)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             is_integer(seq) and seq >= 0 do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.mark_read", fn ->
      last =
        from(m in Message,
          where: m.thread_id == ^thread_id and m.athanor_id == ^athanor_id,
          select: coalesce(max(m.seq), 0)
        )
        |> Repo.one()

      mark = min(seq, last)

      {_count, _} =
        from(c in Thread, where: c.id == ^thread_id and c.read_seq < ^mark)
        |> QueryHelpers.where_tenant(actor)
        |> Repo.update_all(set: [read_seq: mark])

      with {:ok, thread} <- thread_row(actor, thread_id), do: {:ok, thread.read_seq}
    end)
  end

  def mark_read(%Prima.Actor{}, _thread_id, _seq), do: {:error, :no_athanor}

  @doc """
  How many posts of the thread the person has not seen: the messages past
  its read mark that the person did not send, a schedule's line among
  them, since it is written in the server's voice. A turn's own rows are
  no posts.
  """
  @spec unread(Prima.Actor.t(), map()) ::
          {:ok, non_neg_integer()} | {:error, :no_athanor | :database_error | :instance_closed}
  def unread(%Prima.Actor{athanor_id: athanor_id} = actor, %{id: thread_id, read_seq: mark})
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             is_integer(mark) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.unread", fn ->
      count =
        from(m in Message,
          where: m.thread_id == ^thread_id and m.seq > ^mark,
          where: ^unseen_kind()
        )
        |> QueryHelpers.where_tenant(actor)
        |> Repo.aggregate(:count)

      {:ok, count}
    end)
  end

  def unread(%Prima.Actor{}, _thread), do: {:error, :no_athanor}

  @doc """
  The athanor's daily and workspace threads work goes on in now, by id: a
  turn of the thread's own, or of a crew member's under it, or what a
  program left running there after its answer. A turn set down until its
  person answers, one accepted and not started, and one whose opening ended
  under it run in none, whatever the thread's stored state says.
  """
  @spec running(Prima.Actor.t()) ::
          {:ok, [String.t()]} | {:error, :no_athanor | :database_error | :instance_closed}
  def running(%Prima.Actor{athanor_id: athanor_id} = actor)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.running", fn ->
      {:ok, actor |> running_rooms() |> distinct(true) |> Repo.all()}
    end)
  end

  def running(%Prima.Actor{}), do: {:error, :no_athanor}

  @doc false
  # A thread inserted inside the caller's locking transaction, as
  # `daily/2` inserts a day: an invalid row rolls the caller back. An
  # in-transaction helper for Arca's own writers (`Arca.TurnStorage`'s
  # workspace opening), answering the schema row.
  @spec insert_thread!(Prima.Actor.t(), map()) :: Thread.t()
  # arca:db-raise-ok inside the caller's transaction
  def insert_thread!(%Prima.Actor{athanor_id: athanor_id} = actor, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    Repo.Errors.bound!(actor)
    insert_thread(actor, attrs)
  end

  def insert_thread!(%Prima.Actor{}, _attrs),
    do: Arca.QueryHelpers.no_athanor!("Arca.ThreadStorage.insert_thread!/2")

  # In the caller's locking transaction, under the athanor's row that
  # every create of a thread takes: creates into one athanor insert one
  # at a time, a day is looked for and made under it (`daily/2`), and the
  # blob sweep, which takes it too, never runs between a new thread's
  # first byte and its row (`sweep_orphaned_blobs/1`).
  defp insert_thread(actor, attrs) do
    lock_athanor(actor)

    %Thread{}
    |> Thread.changeset(%{
      id: attrs[:id] || Prima.UUID7.generate_id("thread"),
      athanor_id: actor.athanor_id,
      kind: attrs.kind,
      parent_id: attrs[:parent_id],
      day: attrs[:day],
      opened_from: attrs[:opened_from],
      workspace_state: attrs[:workspace_state],
      tags: kept_tags(attrs[:tags]),
      agent: attrs[:agent],
      title: attrs.title,
      created_by: actor.user_id || @system_author
    })
    |> Repo.insert()
    |> Repo.committed()
    |> noted(actor)
  end

  # A daily or a workspace thread's row written: made, its state, title,
  # activity or archive moved, or deleted. Noted for its cards stream
  # (`Arca.Cards.note/2`), whose picture the row is read into. Answers
  # the row.
  defp noted(%Thread{kind: kind} = thread, actor) when kind in @room_kinds do
    Arca.Cards.note(actor, thread.id)
    thread
  end

  defp noted(%Thread{} = thread, _actor), do: thread

  @doc false
  # The athanor's row, read inside the caller's locking transaction: what
  # every create of a thread, every write that takes more than one thread
  # row (`lock_threads!/2`) and the blob sweep take first. The
  # transaction's write lock runs them one at a time. An in-transaction
  # helper.
  @spec lock_athanor!(Prima.Actor.t()) :: String.t() | nil
  # arca:db-raise-ok inside the caller's transaction
  def lock_athanor!(%Prima.Actor{athanor_id: athanor_id} = actor)
      when is_binary(athanor_id) and athanor_id != "" do
    Repo.Errors.bound!(actor)
    lock_athanor(actor)
  end

  def lock_athanor!(%Prima.Actor{}),
    do: Arca.QueryHelpers.no_athanor!("Arca.ThreadStorage.lock_athanor!/1")

  @doc false
  # The one order of the rows a write takes among turns, the athanor's row
  # and thread rows, which every write keeps:
  #
  #   * its turns first. A turn's writers take the turn before its thread;
  #     a write that takes more than one turn takes them through one
  #     function, by when each was accepted and then by id
  #     (`Arca.TurnStorage.hold_turns!/2`); a write that stops or removes
  #     turns (a deletion) chooses them and holds them so
  #     before anything else, then asks again under its locks.
  #   * then the athanor's row: shared by the standing check
  #     (`Arca.ExecutionStanding.locked/2`), after the turn; taken for
  #     update, before any standing check of its own, by every create of a
  #     thread and by a write that takes more than one thread row, by a
  #     lock, an update, a delete or a row it adds that names one.
  #   * then the thread rows, those it holds together in id order, which
  #     this function takes after the athanor's row.
  #
  # A write that takes one thread row takes no second, and no athanor
  # lock for it. Nothing takes the athanor's row before a turn's, so no
  # two writes wait on each other across the three. Answers the rows of
  # `ids` that stand, held until the caller's transaction ends. An
  # in-transaction helper.
  @spec lock_threads!(Prima.Actor.t(), [String.t()]) :: [Thread.t()]
  # arca:db-raise-ok inside the caller's transaction
  def lock_threads!(%Prima.Actor{athanor_id: athanor_id} = actor, ids)
      when is_binary(athanor_id) and athanor_id != "" and is_list(ids) do
    Repo.Errors.bound!(actor)

    lock_athanor(actor)

    from(c in Thread, where: c.id in ^ids, order_by: [asc: c.id])
    |> QueryHelpers.where_tenant(actor)
    |> Repo.all()
  end

  def lock_threads!(%Prima.Actor{}, _ids),
    do: Arca.QueryHelpers.no_athanor!("Arca.ThreadStorage.lock_threads!/2")

  # `threads.athanor_id` names no foreign key, so an athanor with no row
  # answers `nil`; the transaction's write lock orders its creates all
  # the same.
  defp lock_athanor(%Prima.Actor{athanor_id: athanor_id}) do
    from(a in Athanor, where: a.id == ^athanor_id, select: a.id)
    |> Repo.one()
  end

  @doc """
  Update a thread's title, agent, turn cursor or last
  activity. A crew member's thread's agent is what its room's state reads
  of it (a request waits on its member's pause), so a write that moves
  it takes the athanor's row before the thread's and reads the room's
  state again in the same transaction.
  """
  @spec update(Prima.Actor.t(), String.t(), map()) ::
          {:ok, map()}
          | {:error,
             :no_athanor
             | :not_found
             | :database_error
             | :instance_closed
             | {:invalid, map()}}
  def update(%Prima.Actor{athanor_id: athanor_id} = actor, id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) and is_map(attrs) do
    attrs = Map.take(attrs, [:title, :agent, :turn_seq, :last_message_at])

    Arca.Repo.Errors.on_file(actor, "ThreadStorage.update", fn ->
      Repo.locking_transaction(fn ->
        with {:ok, thread} <- thread_row(actor, id),
             {:ok, thread} <- member_moves(actor, thread, attrs),
             {:ok, updated} <- thread |> Thread.changeset(attrs) |> Repo.update() do
          if updated.agent != thread.agent,
            do: :ok = Arca.TurnStorage.settle_state!(actor, updated.id)

          noted(updated, actor)
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def update(%Prima.Actor{}, _id, _attrs), do: {:error, :no_athanor}

  # A crew member's thread whose agent the write moves: the athanor's row
  # taken first, then the thread's read again under it, the order
  # `lock_threads!/2` states. A thread's kind never changes, so it is read
  # unlocked.
  # arca:db-raise-ok inside the caller's transaction
  defp member_moves(actor, %Thread{kind: "crew", agent: agent} = thread, %{agent: moved})
       when moved != agent do
    lock_athanor(actor)
    thread_row(actor, thread.id)
  end

  defp member_moves(_actor, %Thread{} = thread, _attrs), do: {:ok, thread}

  @doc """
  Name the workspace thread `workspace_id`'s canvas, its title, its tags,
  the crew member its Aqua runs on or any of them, from the open turn `turn_id` under its fence, in one
  transaction.

  `attrs`: `:fence` (the turn's), and `:canvas`, `:title`, `:tags` and
  `:member`, each written only when its key is present; a key left out
  leaves that field as it is, an empty list of tags clears them, and a nil
  member is Aqua's own (`workspace_member/2`). The turn must
  run in a daily thread of the athanor or in that workspace thread
  itself, so a workspace thread's turn names its own thread and no other (`{:error, :not_addressable}`). The fence is held
  first (`Arca.TurnStorage.held!/3`): `:superseded` or `:not_open` writes
  nothing. A thread of another athanor is `:not_found`, and one of
  another kind `:not_a_workspace`. Who the turn's agent is, and whether
  `:canvas` names an installed canvas, are the caller's to have asked.

  The change is announced once after its commit
  (`[:cyfr, :arca, :thread, :named]`), where the person's list hears the
  thread's title and tags and each open shell reads its canvas again.
  """
  @spec name_workspace(Prima.Actor.t(), String.t(), String.t(), map()) ::
          {:ok, map()}
          | {:error,
             :no_athanor
             | :not_found
             | :not_a_workspace
             | :not_addressable
             | :superseded
             | :not_open
             | :database_error
             | :instance_closed}
  def name_workspace(%Prima.Actor{athanor_id: athanor_id} = actor, turn_id, workspace_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(turn_id) and
             is_binary(workspace_id) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.name_workspace", fn ->
      Repo.locking_transaction(fn ->
        turn = Arca.TurnStorage.held!(actor, turn_id, attrs)

        workspace =
          case held_row(actor, workspace_id) do
            %Thread{kind: "workspace"} = workspace -> workspace
            %Thread{} -> Repo.rollback(:not_a_workspace)
            nil -> Repo.rollback(:not_found)
          end

        case held_row(actor, turn.thread_id) do
          %Thread{kind: "daily"} -> :ok
          %Thread{id: ^workspace_id} -> :ok
          _other -> Repo.rollback(:not_addressable)
        end

        named = changed!(actor, workspace, attrs)
        if Map.has_key?(attrs, :canvas), do: redrawn!(actor, named)

        noted(named, actor)
      end)
    end)
    |> case do
      {:ok, %Thread{} = named} ->
        announce_named(actor, named.id)
        {:ok, named}

      other ->
        other
    end
    |> Arca.Data.project()
  end

  def name_workspace(%Prima.Actor{}, _turn_id, _workspace_id, _attrs), do: {:error, :no_athanor}

  # A workspace thread's canvas named or cleared: the frames bound to it
  # but those of the canvas its row now names (all, when it names none)
  # are revoked in the naming's transaction, so a frame of the canvas
  # that no longer draws it writes no state there (`Arca.FrameState`).
  # arca:db-raise-ok inside the caller's transaction
  defp redrawn!(%Prima.Actor{athanor_id: athanor_id}, %Thread{id: id, canvas: canvas}) do
    bound =
      from(f in Arca.Schemas.FrameCredential,
        where: f.athanor_id == ^athanor_id and f.thread == ^id
      )

    _revoked = Arca.FrameCredentials.revoke_all(Arca.Layouts.not_drawn(bound, canvas))
    :ok
  end

  @doc """
  Write what the person changes of the workspace thread `id`, archived or
  not, in one transaction under the thread's row: `:tags`, its whole new
  list in its order, an empty one clearing them, or `:member`, the crew
  member its Aqua runs on from its next turn, nil for Aqua's own. A thread
  of another athanor is `:not_found`, and one of another kind
  `:not_a_workspace`. Each is the caller's to have held to its rule
  (`Aqua.Crew.parse_tags/2`, `Aqua.Crew.parse_member/4`).

  The change is announced once after its commit, as a naming is
  (`[:cyfr, :arca, :thread, :named]`).
  """
  @spec change_workspace(Prima.Actor.t(), String.t(), %{
          optional(:tags) => [String.t()],
          optional(:member) => String.t() | nil
        }) ::
          {:ok, map()}
          | {:error,
             :no_athanor | :not_found | :not_a_workspace | :database_error | :instance_closed}
  def change_workspace(%Prima.Actor{athanor_id: athanor_id} = actor, id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.change_workspace", fn ->
      Repo.locking_transaction(fn ->
        case held_row(actor, id) do
          %Thread{kind: "workspace"} = workspace ->
            changed!(actor, workspace, Map.take(attrs, [:tags, :member]))

          %Thread{} ->
            Repo.rollback(:not_a_workspace)

          nil ->
            Repo.rollback(:not_found)
        end
      end)
    end)
    |> case do
      {:ok, %Thread{} = changed} ->
        announce_named(actor, changed.id)
        {:ok, changed}

      other ->
        other
    end
    |> Arca.Data.project()
  end

  def change_workspace(%Prima.Actor{}, _id, _attrs), do: {:error, :no_athanor}

  @doc """
  The crew member Aqua runs on in the thread `id`, by name, or nil where it
  is Aqua's own: any thread but a workspace thread given one as it was
  opened or since. It is kept in the thread's first row, its opening.
  """
  @spec workspace_member(Prima.Actor.t(), String.t()) ::
          {:ok, String.t() | nil} | {:error, :no_athanor | :database_error | :instance_closed}
  def workspace_member(%Prima.Actor{} = actor, id) do
    case messages(actor, id, limit: 1) do
      [%{kind: "opening"} = opening] -> {:ok, payload(opening)["member"]}
      rows when is_list(rows) -> {:ok, nil}
      {:error, _} = unread -> unread
    end
  end

  # What is written of a workspace thread, whoever writes it: its own
  # columns, and the crew member in its opening. The workspace is the
  # actor's athanor's.
  # arca:db-raise-ok inside the caller's transaction
  defp changed!(
         %Prima.Actor{athanor_id: athanor_id},
         %Thread{athanor_id: athanor_id} = workspace,
         attrs
       ) do
    changed =
      workspace
      |> Ecto.Changeset.change(
        Map.new(Map.take(attrs, [:canvas, :title, :tags]), fn
          {:tags, tags} -> {:tags, kept_tags(tags)}
          named -> named
        end)
      )
      |> Repo.update!()

    with %{member: member} <- attrs, do: runs_on!(workspace, member)
    changed
  end

  # arca:db-raise-ok inside the caller's transaction
  defp runs_on!(%Thread{id: id, athanor_id: athanor_id}, member) do
    opening =
      Repo.one!(
        from(m in Message,
          where: m.athanor_id == ^athanor_id and m.thread_id == ^id and m.kind == "opening",
          order_by: [asc: m.seq],
          limit: 1
        )
      )

    payload =
      if member,
        do: Map.put(payload(opening), "member", member),
        else: Map.delete(payload(opening), "member")

    opening |> Ecto.Changeset.change(payload: encode_json(payload)) |> Repo.update!()
  end

  # A thread's tags as the row keeps them: none as null.
  defp kept_tags([]), do: nil
  defp kept_tags(tags), do: tags

  # A workspace thread named or tagged, told after its commit: the
  # person's list reads it again and each open shell its canvas
  # (`Cyfr.TelemetryBridge`).
  defp announce_named(%Prima.Actor{athanor_id: athanor_id} = actor, id) do
    :telemetry.execute([:cyfr, :arca, :thread, :named], %{count: 1}, %{
      instance: actor.instance,
      athanor_id: athanor_id,
      thread_id: id
    })
  end

  # ---------------------------------------------------------------------------
  # Child threads
  # ---------------------------------------------------------------------------

  @doc """
  The child thread `member` works in under the room `room_id`: the one
  that stands (not retired), made when there is none, titled by the
  member. One locking transaction looks and makes it, as a new day's
  does (`daily/2`), so two callers never make two.
  `{:error, :not_found}` when the room is not a thread of the athanor,
  `{:error, :not_a_room}` when it is itself a child thread: a room is a
  daily or a workspace thread of the same athanor
  (`Arca.Schemas.Thread.room_kinds/0`).
  """
  @spec crew_thread(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, map()}
          | {:error,
             :no_athanor
             | :not_found
             | :not_a_room
             | :database_error
             | :instance_closed}
  def crew_thread(%Prima.Actor{athanor_id: athanor_id} = actor, room_id, member)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(room_id) and
             is_binary(member) and member != "" do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.crew_thread", fn ->
      Repo.locking_transaction(fn ->
        lock_athanor(actor)

        with {:ok, %Thread{kind: kind} = room} when kind in @room_kinds <-
               thread_row(actor, room_id),
             nil <- standing_child(actor, room.id, member) do
          insert_thread(actor, %{
            kind: "crew",
            parent_id: room.id,
            agent: member,
            title: member
          })
        else
          {:ok, %Thread{}} -> Repo.rollback(:not_a_room)
          %Thread{} = child -> child
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def crew_thread(%Prima.Actor{}, _room_id, _member), do: {:error, :no_athanor}

  defp standing_child(actor, room_id, member) do
    from(c in Thread,
      where: c.kind == "crew" and c.parent_id == ^room_id and c.agent == ^member,
      where: is_nil(c.retired_at),
      limit: 1
    )
    |> QueryHelpers.where_tenant(actor)
    |> Repo.one()
  end

  @doc "The child threads of the room `room_id`, retired ones included, oldest first."
  @spec children(Prima.Actor.t(), String.t()) ::
          [map()] | {:error, :no_athanor | :database_error | :instance_closed}
  def children(%Prima.Actor{athanor_id: athanor_id} = actor, room_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(room_id) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.children", fn ->
      from(c in Thread,
        where: c.kind == "crew" and c.parent_id == ^room_id,
        order_by: [asc: c.inserted_at, asc: c.id]
      )
      |> QueryHelpers.where_tenant(actor)
      |> Repo.all()
    end)
    |> Arca.Data.project()
  end

  def children(%Prima.Actor{}, _room_id), do: {:error, :no_athanor}

  @doc """
  Retire the child thread `id`, the person's archive of a crew member's
  thread: from now on it admits nothing, and the next request to its
  member opens a new one. A retirement cancels nothing: it is refused
  `{:error, :working}` while work remains in the thread
  (`Arca.TurnStorage.work_remains?/2`, the archive's one reading), which
  the person stops first. Decided under the thread's row, held to the
  commit, as an archive decides it (`archive/2`); a turn accepted after it
  is refused its claim (`Arca.TurnStorage.start/3`). Answers the thread;
  retiring one already retired answers it unchanged; a thread of the
  person's own is `{:error, :not_crew}` (it is archived, `archive/2`).
  """
  @spec retire(Prima.Actor.t(), String.t()) ::
          {:ok, map()}
          | {:error,
             :no_athanor | :not_found | :not_crew | :working | :database_error | :instance_closed}
  def retire(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.retire", fn ->
      Repo.locking_transaction(fn ->
        case held_row(actor, id) do
          nil ->
            Repo.rollback(:not_found)

          %Thread{kind: "crew", retired_at: nil} = thread ->
            if Arca.TurnStorage.work_remains?(actor, thread), do: Repo.rollback(:working)

            thread
            |> Ecto.Changeset.change(retired_at: DateTime.utc_now())
            |> Repo.update!()

          %Thread{kind: "crew"} = thread ->
            thread

          %Thread{} ->
            Repo.rollback(:not_crew)
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def retire(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  # The thread's row, held until the caller's transaction ends, or nil
  # when it is gone.
  # arca:db-raise-ok inside the caller's transaction
  defp held_row(actor, id) do
    from(c in Thread, where: c.id == ^id)
    |> QueryHelpers.where_tenant(actor)
    |> Repo.one()
  end

  @doc """
  Forget the brain session (`brain_session`) of every thread of the
  actor's athanor that a reset or a retirement of the kept home of the
  program row `row_id` reaches, so each one's next request opens a new
  session, and raise its `brain_generation` in the same statement, so a
  turn begun before it keeps no session it answers with afterwards: a
  program's batch that would keep one is refused
  (`Arca.TurnStorage.commit_events/3`). The threads are
  those the row's identity is stored on: a session stored with the row
  (`brain_progress`'s `row`), and an open turn pinned to the row
  (`turns.program`), whose first start may not have committed a session
  yet. A program brain's configured name is never read: a row
  deleted no longer answers it, and a replacement of the same name, whose
  threads store its own id, is never reached. Each thread, and the open
  turns pinned to the row, are read again under the threads' locks, so a
  thread whose session moved to another row, or whose pinned turn ended,
  meanwhile is left as it is. A session a program's transcript may back
  is owed its removal first, in the same transaction
  (`Prima.OutboxRecord.brain_forget/1`). Answers those sessions, for the
  caller to close their holders after the commit.
  """
  @spec forget_sessions(Prima.Actor.t(), String.t()) ::
          {:ok, [forgotten()]} | {:error, :no_athanor | :database_error | :instance_closed}
  def forget_sessions(%Prima.Actor{athanor_id: athanor_id} = actor, row_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(row_id) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.forget_sessions", fn ->
      Repo.locking_transaction(fn ->
        candidates = Enum.uniq(stored_with(actor, row_id) ++ pinned_to(actor, row_id))

        locked = lock_threads!(actor, candidates)
        # Read again under the locks: a pinned turn that ended while this
        # waited for them, its thread's session kept on another row since,
        # is no longer the row's.
        pinned = pinned_to(actor, row_id)

        threads =
          for %Thread{} = thread <- locked,
              thread.id in pinned or stored_row(thread) == row_id,
              do: thread

        let_go!(actor, threads)
      end)
    end)
  end

  def forget_sessions(%Prima.Actor{}, _row_id), do: {:error, :no_athanor}

  @doc """
  Let go of the brain session of the thread `id` by its person's word, while
  the thread holds one at `generation`, the one they were shown: its next
  turn opens a new session on the thread's posts, and nothing is sent by
  this. It is forgotten as `forget_sessions/2` forgets one, its removal owed
  first. Refused `:session_moved` once the thread holds another or none, and
  `:turn_open` while a turn of it is open. Answers what `forget_sessions/2`
  does.
  """
  @spec start_afresh(Prima.Actor.t(), String.t(), non_neg_integer()) ::
          {:ok, [forgotten()]}
          | {:error,
             :no_athanor
             | :not_found
             | :session_moved
             | :turn_open
             | :database_error
             | :instance_closed}
  def start_afresh(%Prima.Actor{athanor_id: athanor_id} = actor, id, generation)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) and is_integer(generation) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.start_afresh", fn ->
      Repo.locking_transaction(fn ->
        case lock_threads!(actor, [id]) do
          [%Thread{brain_session: session, brain_generation: ^generation} = thread]
          when is_binary(session) ->
            if turn_open?(athanor_id, id), do: Repo.rollback(:turn_open)
            let_go!(actor, [thread])

          [_moved] ->
            Repo.rollback(:session_moved)

          [] ->
            Repo.rollback(:not_found)
        end
      end)
    end)
  end

  def start_afresh(%Prima.Actor{}, _id, _generation), do: {:error, :no_athanor}

  # arca:db-raise-ok inside the caller's transaction
  # arca:unscoped-ok the statement names the athanor.
  defp turn_open?(athanor_id, thread_id) do
    from(t in Arca.Schemas.Turn,
      where: t.athanor_id == ^athanor_id and t.thread_id == ^thread_id,
      where: t.status in ^Prima.TurnState.open_statuses()
    )
    |> Repo.exists?()
  end

  # The sessions of `threads`, which the caller holds, cleared and their
  # generations raised, each one's removal owed first.
  # arca:db-raise-ok inside the caller's transaction
  defp let_go!(actor, threads) do
    forgotten = owe_forgets!(actor, threads)
    ids = Enum.map(threads, & &1.id)

    {_count, _} =
      from(c in Thread, where: c.id in ^ids)
      |> QueryHelpers.where_tenant(actor)
      |> Repo.update_all(set: [brain_session: nil], inc: [brain_generation: 1])

    forgotten
  end

  @typedoc """
  A thread's saved brain session as a removal of the disk it lies on
  fixes it when the removal is asked (`saved_sessions/2`): the thread, the
  session and the generation the thread holds it under.
  """
  @type saved :: %{
          thread_id: String.t(),
          session: String.t(),
          generation: non_neg_integer()
        }

  @doc """
  The brain sessions the actor's athanor's threads keep stored with the
  program rows `row_ids` (`brain_progress`'s `row`), each a `t:saved/0`:
  what a removal of the disk they lie on clears, fixed when the removal
  is asked (`clear_sessions/2`), so no session saved after that is among
  them.
  """
  @spec saved_sessions(Prima.Actor.t(), [String.t()]) ::
          {:ok, [saved()]} | {:error, :no_athanor | :database_error | :instance_closed}
  def saved_sessions(%Prima.Actor{athanor_id: athanor_id} = actor, row_ids)
      when is_binary(athanor_id) and athanor_id != "" and is_list(row_ids) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.saved_sessions", fn ->
      saved =
        from(c in Thread, where: not is_nil(c.brain_session) and not is_nil(c.brain_progress))
        |> QueryHelpers.where_tenant(actor)
        |> Repo.all()
        |> Enum.filter(&(stored_row(&1) in row_ids))
        |> Enum.map(
          &%{thread_id: &1.id, session: &1.brain_session, generation: &1.brain_generation}
        )

      {:ok, saved}
    end)
  end

  def saved_sessions(%Prima.Actor{}, _row_ids), do: {:error, :no_athanor}

  @doc """
  Clear each of `sessions` (`saved_sessions/2`) while its thread still
  holds it: that session, under that generation. The clearing raises the
  generation, as every forgetting does (`forget_sessions/2`), so a turn
  begun before it keeps no session it answers with afterwards; a thread
  whose session or generation moved since is left as it is. So a session
  saved later is never cleared, and clearing the same list again changes
  nothing. No program is owed a transcript's removal: the disk the
  transcripts lay on is removed, or may be. Answers how many it cleared.
  """
  @spec clear_sessions(Prima.Actor.t(), [saved()]) ::
          {:ok, non_neg_integer()} | {:error, :no_athanor | :database_error | :instance_closed}
  def clear_sessions(%Prima.Actor{athanor_id: athanor_id} = actor, sessions)
      when is_binary(athanor_id) and athanor_id != "" and is_list(sessions) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.clear_sessions", fn ->
      Repo.locking_transaction(fn ->
        Enum.reduce(sessions, 0, fn %{thread_id: id, session: session, generation: generation},
                                    cleared ->
          # The comparison is the statement's own, so a session kept or
          # cleared after the list was read is left as it is.
          {count, _} =
            from(c in Thread,
              where: c.id == ^id and c.brain_session == ^session,
              where: c.brain_generation == ^generation
            )
            |> QueryHelpers.where_tenant(actor)
            |> Repo.update_all(set: [brain_session: nil], inc: [brain_generation: 1])

          cleared + count
        end)
      end)
    end)
  end

  def clear_sessions(%Prima.Actor{}, _sessions), do: {:error, :no_athanor}

  # The threads a program row's identity is stored on: a session kept with
  # the row (`stored_row/1`), and an open turn pinned to it.
  # arca:db-raise-ok inside the caller's transaction
  defp stored_with(actor, row_id) do
    from(c in Thread, where: not is_nil(c.brain_progress))
    |> QueryHelpers.where_tenant(actor)
    |> Repo.all()
    |> Enum.filter(&(stored_row(&1) == row_id))
    |> Enum.map(& &1.id)
  end

  # arca:db-raise-ok inside the caller's transaction
  # arca:unscoped-ok the statement names the athanor.
  defp pinned_to(%Prima.Actor{athanor_id: athanor_id}, row_id) do
    open = Prima.TurnState.open_statuses()

    from(t in Arca.Schemas.Turn,
      where: t.athanor_id == ^athanor_id and t.program == ^row_id and t.status in ^open,
      select: t.thread_id
    )
    |> Repo.all()
    |> Enum.uniq()
  end

  # The program row a thread's brain session is stored with, as
  # `session_rows/2` reads it, or nil.
  defp stored_row(%Thread{brain_progress: progress}) when is_binary(progress) do
    case Jason.decode!(progress) do
      %{"row" => row_id} when is_binary(row_id) and row_id != "" -> row_id
      _none -> nil
    end
  end

  defp stored_row(%Thread{}), do: nil

  @doc """
  The requests still waiting on a crew member's reply, oldest first: of
  the thread `opts[:thread_id]` names, else of the whole athanor.
  """
  @spec pending_requests(Prima.Actor.t(), keyword()) ::
          [map()] | {:error, :no_athanor | :database_error | :instance_closed}
  def pending_requests(%Prima.Actor{athanor_id: athanor_id} = actor, opts \\ [])
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.pending_requests", fn ->
      query =
        from(m in Message,
          # A reply answers a request and is none.
          where: not is_nil(m.addressee) and m.status == "pending" and m.kind == "text",
          where: is_nil(m.reply_to),
          order_by: [asc: m.inserted_at, asc: m.seq]
        )

      query =
        case Keyword.get(opts, :thread_id) do
          nil -> query
          thread_id -> from(m in query, where: m.thread_id == ^thread_id)
        end

      query
      |> QueryHelpers.where_tenant(actor)
      |> Repo.all()
    end)
    |> Arca.Data.project()
  end

  # ---------------------------------------------------------------------------
  # The thread claim
  # ---------------------------------------------------------------------------

  @doc """
  Take the thread for `turn_id`, naming the consumed sequence the claimant
  read.

  One statement, and it has to be: the claim and the sequence check
  together are what stop two claimants from both believing they run the
  thread. It lands only on a thread nobody holds whose `turn_seq` still
  reads what the claimant read, so of two claimants planning from the
  same read exactly one write matches.

  A claim that wrote nothing is told which of the two conditions refused
  it, from a second read that decides nothing: `{:error, :stale}` when
  another writer accepted the next message first — re-read, because which turn is
  next may have changed — and `{:error, {:held_elsewhere, turn_id}}` when
  another turn holds it. A thread this turn already holds answers `{:ok, thread}`,
  so a claimant that lost track of its own claim may ask again.
  """
  @spec claim(Prima.Actor.t(), String.t(), String.t(), non_neg_integer()) ::
          {:ok, map()}
          | {:error,
             :no_athanor
             | :not_found
             | :stale
             | {:held_elsewhere, String.t()}
             | :database_error
             | :instance_closed}
  def claim(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, turn_id, turn_seq)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             is_binary(turn_id) and is_integer(turn_seq) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.claim", fn ->
      claimed =
        from(c in Thread,
          where: c.id == ^thread_id and c.athanor_id == ^athanor_id,
          where: c.turn_seq == ^turn_seq and is_nil(c.active_turn_id)
        )
        |> Repo.update_all(set: [active_turn_id: turn_id])

      case claimed do
        {1, _} -> thread_row(actor, thread_id)
        {0, _} -> claim_refused(actor, thread_id, turn_id)
      end
    end)
    |> Arca.Data.project()
  end

  def claim(%Prima.Actor{}, _thread_id, _turn_id, _turn_seq), do: {:error, :no_athanor}

  # Why the one statement wrote nothing. A read, so it decides nothing and
  # cannot be raced into admitting anything.
  defp claim_refused(actor, thread_id, turn_id) do
    case thread_row(actor, thread_id) do
      {:ok, %Thread{active_turn_id: ^turn_id} = thread} ->
        {:ok, thread}

      {:ok, %Thread{active_turn_id: held}} when is_binary(held) ->
        {:error, {:held_elsewhere, held}}

      # Nobody holds it now, so the sequence is what refused the claim —
      # or a release landed between the statement and this read. Both say
      # the same thing to the claimant: read the thread again.
      {:ok, %Thread{}} ->
        {:error, :stale}

      other ->
        other
    end
  end

  @doc """
  Give the thread's claim up, if this turn still holds it: one statement,
  so a turn whose claim a successor already took releases nothing of its
  successor's.

  A pause keeps the claim — the turn is still at work, waiting on a
  person. Every terminal transition releases it.
  """
  @spec release(Prima.Actor.t(), String.t(), String.t()) ::
          :ok | {:error, :no_athanor | :not_held | :database_error | :instance_closed}
  def release(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, turn_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             is_binary(turn_id) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.release", fn ->
      case release_all!(actor, thread_id, turn_id) do
        {1, _} -> :ok
        {0, _} -> {:error, :not_held}
      end
    end)
    |> Arca.Data.project()
  end

  def release(%Prima.Actor{}, _thread_id, _turn_id), do: {:error, :no_athanor}

  @doc """
  `release/3` for a caller that owns the transaction: the count is the
  caller's to read, and a release that matched nothing is not an error
  there — a terminal turn that never held the claim releases nothing.
  """
  @spec release_all!(Prima.Actor.t(), String.t(), String.t()) ::
          {non_neg_integer(), nil | [term()]}
  # arca:db-raise-ok inside the caller's transaction
  def release_all!(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, turn_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             is_binary(turn_id) do
    Repo.Errors.bound!(actor)

    from(c in Thread,
      where: c.id == ^thread_id and c.athanor_id == ^athanor_id,
      where: c.active_turn_id == ^turn_id
    )
    |> Repo.update_all(set: [active_turn_id: nil])
  end

  def release_all!(%Prima.Actor{}, _thread_id, _turn_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.ThreadStorage.release_all!/3")

  @doc """
  Take the claim for `turn_id` inside the caller's transaction — the one
  place a claim may be taken from a turn that already holds it, and so
  the one place a recovery is admitted.

  The row admits the take only when the thread is free, or held by a turn
  whose runner is not ANOTHER LIVE OPENING: the server reads no registry
  and infers nothing from a runner missing from it. The liveness test is a
  subquery of the same statement, so an opening that renews its lease
  between a caller's read and its write cannot lose its turn to that
  caller, and a caller that rolls back spends nothing.

  The turn being taken is not itself an exception. A caller that finds
  the thread already naming the turn it wants still has to pass the
  liveness test, or another live opening's running turn would be
  recoverable by the first caller to name it. This opening's own turns
  are its own — a `runner_id` equal to its activation
  (`Arca.ControlPlane.owner/1`) is never another live opening — so it
  picks up what it left behind without waiting for anything; an ended
  opening's turns are another activation's, which no longer holds the
  lease. Rolls the caller's transaction back with `:held_elsewhere` when
  another live opening holds the thread.
  """
  @spec take_claim!(Prima.Actor.t(), String.t(), String.t()) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def take_claim!(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, turn_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             is_binary(turn_id) do
    Repo.Errors.bound!(actor)

    taken =
      from(c in Thread,
        where: c.id == ^thread_id and c.athanor_id == ^athanor_id,
        where:
          is_nil(c.active_turn_id) or
            c.active_turn_id not in subquery(live_peer_turns(actor.instance, athanor_id))
      )
      |> Repo.update_all(set: [active_turn_id: turn_id])

    case taken do
      {1, _} -> :ok
      {0, _} -> Repo.rollback(:held_elsewhere)
    end
  end

  def take_claim!(%Prima.Actor{}, _thread_id, _turn_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.ThreadStorage.take_claim!/3")

  @doc """
  Which turn holds the thread, and whether another live opening is
  running it.

  The one question the server asks before it recovers anything: absence
  from a local registry is never evidence, and this read is the row's
  answer. `live_peer?` is true only for a holder whose `runner_id` is
  another activation than this opening's, holding the lease in `leases`
  unlapsed on database time.
  """
  @spec claim_holder(Prima.Actor.t(), String.t()) ::
          {:ok,
           %{
             turn_id: String.t() | nil,
             runner_id: String.t() | nil,
             live_peer?: boolean()
           }}
          | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def claim_holder(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.claim_holder", fn ->
      with {:ok, thread} <- thread_row(actor, thread_id) do
        {:ok, holder_of(actor.instance, athanor_id, thread)}
      end
    end)
    |> Arca.Data.project()
  end

  def claim_holder(%Prima.Actor{}, _thread_id), do: {:error, :no_athanor}

  defp holder_of(_instance, _athanor_id, %Thread{active_turn_id: nil}),
    do: %{turn_id: nil, runner_id: nil, live_peer?: false}

  defp holder_of(instance, athanor_id, %Thread{active_turn_id: turn_id}) do
    runner_id =
      Repo.one(
        from(t in Arca.Schemas.Turn,
          where: t.athanor_id == ^athanor_id and t.id == ^turn_id,
          select: t.runner_id
        )
      )

    live? =
      Repo.exists?(from(t in live_peer_turns(instance, athanor_id), where: t.id == ^turn_id))

    %{turn_id: turn_id, runner_id: runner_id, live_peer?: live?}
  end

  # The turns of this athanor another live opening holds: a turn whose
  # `runner_id` is an activation other than this opening's and which
  # holds the lease in `leases` unlapsed on the database's clock
  # (`Arca.ServerMetaStorage.now!/0`). With no opening running, every live
  # holder is another's.
  #
  # The instant is read a moment before the write: that can only make a
  # lapsed holder look live, which refuses a take; it can never make a
  # live holder look lapsed.
  defp live_peer_turns(instance, athanor_id) do
    me =
      case Arca.ControlPlane.owner(instance) do
        {:ok, activation} -> activation
        :none -> ""
      end

    live_owners = Arca.ControlPlane.live_owners(Arca.ServerMetaStorage.now!())

    from(t in Arca.Schemas.Turn,
      where: t.athanor_id == ^athanor_id and t.runner_id != ^me,
      where: t.runner_id in subquery(live_owners),
      select: t.id
    )
  end

  @doc """
  What a deletion of the thread `id` takes (`delete/4`), read before the
  person is asked: the threads that go, the thread and with a room its
  crew members' threads, each as `%{id, kind, title, agent, room}`, where
  `room` names a crew thread's room by its title (its id when it has
  none) and is nil for a room; the
  readers, every other thread with a turn that read one of them, whose
  memory of it is reset and whose open turns there stop, each the same
  shape; the work it ends (`ending_work/4`), each piece as `%{id,
  thread_id}`: work going on in the threads that go, or a reader's open
  turn there; and `programs`, the program rows that hold or held a session
  of any of them whose removal is not known to be done, by id. The deletion takes the threads, the readers and the work back (`shown`), the work by
  its ids, and is refused when the threads or the readers moved, or when
  it would end a piece of work it was not shown.
  """
  @typedoc """
  What a deletion was shown it takes (`deletion/2`): the ids of its
  threads, of its readers and of the work it ends.
  """
  @type shown :: %{threads: [String.t()], readers: [String.t()], working: [String.t()]}

  @spec deletion(Prima.Actor.t(), String.t()) ::
          {:ok,
           %{
             threads: [map()],
             readers: [map()],
             working: [%{id: String.t(), thread_id: String.t()}],
             programs: [String.t()]
           }}
          | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def deletion(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.deletion", fn ->
      # One snapshot, no write lock: what is shown waits behind no writer,
      # and the deletion compares it again under its own lock.
      Repo.read_transaction(fn ->
        case held_row(actor, id) do
          nil ->
            Repo.rollback(:not_found)

          %Thread{} = thread ->
            ids = [thread.id | child_ids(actor, thread)]
            readers = readers(athanor_id, ids)
            reading = Enum.map(readers, &elem(&1, 0))

            %{
              threads: named_threads(athanor_id, ids),
              readers: named_threads(athanor_id, reading),
              working: ending_work(actor, thread, ids, readers),
              programs: programs_of(actor, ids ++ reading)
            }
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def deletion(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  # The work a deletion of `thread`, taking the threads `ids`, ends, each
  # piece by its id and its thread's: work going on in them
  # (`Arca.TurnStorage.work/2`, the one reading of it), an open turn of
  # theirs a page's call opened, and an open turn of a reader
  # (`readers/2`) that read one of them, which the deletion stops as a
  # stop does. Every turn the deletion ends is one of these, so a card
  # that names the work it ends is never followed by the end of another.
  # arca:db-raise-ok inside the caller's transaction
  defp ending_work(%Prima.Actor{athanor_id: athanor_id} = actor, thread, ids, readers) do
    open =
      from(t in Arca.Schemas.Turn,
        where: t.athanor_id == ^athanor_id and t.thread_id in ^ids,
        where: t.status in ^Prima.TurnState.open_statuses(),
        select: %{id: t.id, thread_id: t.thread_id}
      )
      |> Repo.all()

    (Arca.TurnStorage.work(actor, thread) ++
       open ++
       for({reader, _since, turns} <- readers, turn <- turns, do: %{id: turn, thread_id: reader}))
    |> Enum.uniq_by(& &1.id)
  end

  # The program rows that hold, or held, a session of the threads `ids`
  # whose removal is not known to be done: one a thread holds now, and one
  # let go of whose removal is owed yet or ended unconfirmed.
  # arca:db-raise-ok inside the caller's transaction
  defp programs_of(%Prima.Actor{athanor_id: athanor_id} = actor, ids) do
    held =
      from(c in Thread,
        where: c.athanor_id == ^athanor_id and c.id in ^ids and not is_nil(c.brain_session)
      )
      |> Repo.all()

    let_go =
      from(r in Arca.Schemas.OutboxRecord,
        left_join: c in Arca.Schemas.ConsumerReceipt,
        on:
          c.athanor_id == r.athanor_id and c.source_kind == r.source_kind and
            c.source_id == r.source_id and c.source_revision == r.source_revision and
            c.outcome != "refused",
        where: r.athanor_id == ^athanor_id and r.kind == "brain_forget",
        where: r.source_kind == "thread" and r.source_id in ^ids and is_nil(c.outcome),
        select: r.snapshot
      )
      |> Repo.all()
      |> Enum.map(&Jason.decode!(&1)["row_id"])

    actor
    |> session_rows(held)
    |> Map.values()
    |> List.flatten()
    |> Enum.concat(let_go)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # The threads `ids` as a deletion names them, in the order made, a
  # crew thread with its room's name: a reader's room is not one that
  # goes, and the card says where its work stops.
  # arca:db-raise-ok inside the caller's transaction
  defp named_threads(_athanor_id, []), do: []

  defp named_threads(athanor_id, ids) do
    from(c in Thread,
      left_join: r in Thread,
      on: r.id == c.parent_id and r.athanor_id == c.athanor_id,
      where: c.athanor_id == ^athanor_id and c.id in ^ids,
      order_by: [asc: c.inserted_at, asc: c.id],
      select: %{
        id: c.id,
        kind: c.kind,
        title: c.title,
        agent: c.agent,
        room: coalesce(r.title, c.parent_id)
      }
    )
    |> Repo.all()
  end

  @doc """
  Delete a thread and its messages, and with a room its crew members'
  child threads, read under the transaction's write lock, which a
  child's creation (`crew_thread/3`) takes as well, so a child made
  during the deletion is in it or made after it, when its room is gone.
  Its open turns and the children's are cancelled in the same
  transaction (`Arca.TurnStorage.cancel_open!/4`, under the turn's
  standing `attrs` carry): one asked from a thread that
  survives the delete answers its asker, and one whose asker goes with it,
  or that has none, stays silent. They are answered for the caller's
  runtime to stop.

  What other threads kept of it goes in the same transaction: the card
  rows elsewhere of every card made in it, a link to one cleared on the
  rows that named it (`Arca.Cards.forget!/2`), and, for a daily thread,
  every card of the daily threads settled again; the
  pointers and reports that name it, on every daily thread, and in each
  thread a turn of which read it (its id among the turn's read threads)
  the compactions written since the first such turn was accepted and the
  brain's session, whose generation is raised;
  an open turn that read it is cancelled as a stop cancels it, its reply
  recorded, and answered with the others.

  `shown` is what the person was shown it takes (`deletion/2`): the ids
  of the threads that go, of the readers and of the work it ends.
  Read again under the locks, a set that moved since, a crew thread made
  or a reader added, or a piece of work to end that was not shown, is
  `{:error, :moved}` with nothing written, never a deletion of more. Work
  shown that ended since is no refusal: the deletion ends less.
  The turns it stops or
  removes are chosen and held first, then the athanor's row and the
  thread's (`lock_threads!/2`), and the turns asked again under those
  locks: one that opened in the threads shown in between sends the
  deletion round again, at most three times, and then it is
  `{:error, :thread_in_use}`. So a delivery from it
  (`Arca.TurnStorage.accept_message/3` for a row naming it) lands before
  the deletion and goes with it, or finds it gone.

  The attachment blobs (`blob_root/1` under the athanor's storage) and
  the thread's playground folder (`Prima.TinctureUrl.playground_file/1`)
  are not touched here: they are the caller's to erase (`erase/2`) once
  it stopped the work the deletion ended, never before. A refused
  deletion keeps every byte. Answers the cancelled turns with the steps
  their holders' runtime cancels, and the brain sessions it cleared or
  deleted that a program's transcript may back, each owed its removal
  first in the same transaction (`Prima.OutboxRecord.brain_forget/1`), for the caller to
  close their holders after the commit, and the program rows that may keep a
  copy (`programs`, as `deletion/2` names them).
  """
  @spec delete(Prima.Actor.t(), String.t(), shown(), map()) ::
          {:ok,
           %{
             deleted: [String.t()],
             readers: [String.t()],
             cancelled: [map()],
             forgotten: [forgotten()],
             programs: [String.t()]
           }}
          | {:error,
             :no_athanor
             | :not_found
             | :moved
             | :thread_in_use
             | :database_error
             | :instance_closed}
  def delete(actor, id, shown, attrs \\ %{})

  def delete(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        id,
        %{threads: threads, readers: readers, working: working} = shown,
        attrs
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) and is_list(threads) and
             is_list(readers) and is_list(working) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.delete", fn ->
      do_delete(actor, id, shown, attrs)
    end)
    |> Arca.Data.project()
  end

  def delete(%Prima.Actor{}, _id, _shown, _attrs), do: {:error, :no_athanor}

  defp do_delete(actor, id, shown, attrs, tries \\ 3) do
    with {:ok, thread} <- thread_row(actor, id) do
      chosen = stopped_turns(actor, thread)

      case Repo.locking_transaction(fn -> delete_rows(actor, id, shown, attrs, chosen) end) do
        {:ok, %{ids: ids} = went} ->
          {:ok, went |> Map.delete(:ids) |> Map.put(:deleted, ids)}

        {:error, :turns_moved} when tries > 1 ->
          do_delete(actor, id, shown, attrs, tries - 1)

        {:error, :turns_moved} ->
          {:error, :thread_in_use}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # The turns a deletion of `thread` stops or removes: every turn of the
  # thread and of its children, which go with them, and the open turns of
  # other threads that read one of them, which it stops.
  defp stopped_turns(%Prima.Actor{athanor_id: athanor_id} = actor, %Thread{} = thread) do
    ids = [thread.id | child_ids(actor, thread)]
    removed_turns(athanor_id, ids, readers(athanor_id, ids))
  end

  defp removed_turns(athanor_id, ids, readers) do
    Enum.uniq(
      own_turns(athanor_id, ids) ++
        for({_thread_id, _since, open} <- readers, turn_id <- open, do: turn_id)
    )
  end

  # The turns of the threads `ids`, which go with them.
  defp own_turns(athanor_id, ids) do
    from(t in Arca.Schemas.Turn,
      where: t.athanor_id == ^athanor_id and t.thread_id in ^ids,
      select: t.id
    )
    |> Repo.all()
  end

  # The threads a deletion takes and its readers, read under its locks,
  # are those the person was shown (`deletion/2`), and each piece of work
  # it ends is one it was shown, or nothing is written. Work shown that
  # ended since is no refusal.
  defp as_shown!(
         %{threads: threads, readers: shown_readers, working: shown},
         ids,
         readers,
         working
       ) do
    if Enum.sort(Enum.uniq(threads)) == Enum.sort(ids) and
         Enum.sort(Enum.uniq(shown_readers)) == Enum.sort(Enum.map(readers, &elem(&1, 0))) and
         Enum.all?(working, &(&1.id in shown)),
       do: :ok,
       else: Repo.rollback(:moved)
  end

  # The turns chosen before the locks still cover those under them; a turn
  # that opened or read the thread in between sends the deletion round
  # again, choosing it first.
  defp still_chosen!(open, chosen),
    do: if(open -- chosen == [], do: :ok, else: Repo.rollback(:turns_moved))

  # arca:unscoped-ok thread_row(actor, id) establishes the thread's
  # ownership, and every child id is read from it under the actor.
  defp delete_rows(%Prima.Actor{athanor_id: athanor_id} = actor, id, shown, attrs, chosen) do
    _held = Arca.TurnStorage.hold_turns!(actor, chosen)

    with [thread] <- lock_threads!(actor, [id]),
         children = child_ids(actor, thread),
         ids = [thread.id | children],
         readers = readers(athanor_id, ids),
         :ok <- as_shown!(shown, ids, readers, ending_work(actor, thread, ids, readers)),
         :ok <- still_chosen!(removed_turns(athanor_id, ids, readers), chosen) do
      # Before anything clears or deletes them: the sessions of the
      # threads that go and of those that read one, read from the rows
      # that hold them.
      reached = ids ++ Enum.map(readers, &elem(&1, 0))
      programs = programs_of(actor, reached)
      forgotten = owe_forgets_of!(actor, reached)

      gone = if thread.kind == "crew", do: "the thread was deleted", else: "the room was deleted"
      cancel = Map.put_new(attrs, :error, gone)

      # A turn asked from a thread that survives the delete answers it;
      # one whose asker goes with it answers nobody.
      cancelled =
        Enum.flat_map(
          ids,
          &Arca.TurnStorage.cancel_open!(actor, &1, cancel, {:silent_to, ids})
        )

      stopped = forget!(actor, ids, readers, attrs)

      # Every turn the deletion ends, ended before any reservation is
      # written (`Arca.TurnStorage.settle_reservations!/2`).
      cancelled = Arca.TurnStorage.settle_reservations!(actor, cancelled ++ stopped)

      # The cards made here go whole, with their rows in other threads.
      :ok = Arca.Cards.forget!(actor, ids)

      # A workspace thread's state goes with it (`Arca.FrameState`).
      :ok = Arca.FrameState.forget!(actor, ids)

      # The questions of the turns that go, but the left ones, which wait
      # for their recipient until answered or their athanor goes.
      _questions = Arca.Questions.purge_turns!(actor, own_turns(athanor_id, ids))

      # Explicit message deletion also covers SQLite connections without
      # foreign_keys=ON.
      Repo.delete_all(from(m in Message, where: m.thread_id in ^ids))

      {_, _} =
        from(c in Thread, where: c.id in ^ids)
        |> QueryHelpers.where_tenant(actor)
        |> Repo.delete_all()

      # A daily thread's rows may have changed, answered or dismissed a
      # card of another day, or a card a card of another day sits in.
      if thread.kind == "daily", do: :ok = Arca.Cards.settle_daily!(actor)

      # A crew member's thread goes with the delivery rows its room's jobs
      # are read from.
      # A crew member's thread takes its turns' endings with it: its room's
      # state is read again without them.
      case thread do
        %Thread{kind: "crew", parent_id: room} when is_binary(room) ->
          Arca.Cards.note(actor, room)
          :ok = Arca.TurnStorage.settle_state!(actor, room)

        %Thread{} ->
          noted(thread, actor)
      end

      %{
        ids: ids,
        programs: programs,
        readers: Enum.map(readers, &elem(&1, 0)),
        cancelled: cancelled,
        forgotten: forgotten
      }
    else
      # No such thread: the athanor's row and none of its threads held.
      [] -> Repo.rollback(:not_found)
    end
  end

  # What other threads kept of the threads `ids` a deletion removes,
  # undone in the deleting transaction: the pointers and reports that
  # name one, on every daily thread; and in every thread a turn of which
  # read one (its id among the turn's read threads), the compactions
  # written since its first such turn was accepted, which
  # may summarize what was read, and the brain's session, which may hold
  # it, its generation raised so no turn keeps the old one; and there the
  # results of the reads that carried one's posts (`blank_reads!/3`). A
  # turn still open there is cancelled as a stop cancels it, its reply
  # recorded; answers those, for the caller's runtime to stop after the
  # commit. `readers` (`readers/2`) is what the caller read under its
  # locks, whose open turns it already holds.
  # arca:db-raise-ok inside the caller's transaction
  # arca:unscoped-ok every statement names the actor's athanor.
  defp forget!(%Prima.Actor{athanor_id: athanor_id} = actor, ids, readers, attrs) do
    {_, _} =
      Repo.delete_all(
        from(m in Message, where: m.athanor_id == ^athanor_id and m.workspace_id in ^ids)
      )

    blank_reads!(athanor_id, ids, Enum.map(readers, &elem(&1, 0)))

    for {thread_id, since, _open} <- readers do
      Repo.delete_all(
        from(m in Message,
          where: m.athanor_id == ^athanor_id and m.thread_id == ^thread_id,
          where: m.kind == "compaction" and m.inserted_at >= ^since
        )
      )

      from(c in Thread, where: c.athanor_id == ^athanor_id and c.id == ^thread_id)
      |> Repo.update_all(set: [brain_session: nil], inc: [brain_generation: 1])
    end

    # The person's deletion stops what read it, as their stop would.
    stop = Map.merge(attrs, %{error: "what this thread read was deleted", ended_by: :person})

    Enum.flat_map(readers, fn
      {_thread_id, _since, []} ->
        []

      {thread_id, _since, open} ->
        Arca.TurnStorage.cancel_open!(actor, thread_id, Map.put(stop, :only, open), :reply)
    end)
  end

  @doc false
  # Put, in the caller's transaction and before the statement that clears
  # or deletes them, a `brain_forget` record
  # (`Prima.OutboxRecord.brain_forget/1`) for each of `threads`' brain
  # sessions a program's transcript backs, so the record commits with its
  # clearing or not at all. `threads` are rows the caller holds
  # (`lock_threads!/2`, or a turn's own thread), so a session a batch
  # keeps meanwhile (`Arca.TurnStorage.commit_events/3`) is either read
  # here or kept under a generation the caller then raises past. A session
  # backs a transcript in the folder of the row it is stored with
  # (`session_rows/1`); a session with no stored row owes nothing. Answers
  # the sessions recorded. An in-transaction helper.
  @spec owe_forgets!(Prima.Actor.t(), [Thread.t()]) :: [forgotten()]
  def owe_forgets!(_actor, []), do: []

  # arca:db-raise-ok inside the caller's transaction
  def owe_forgets!(%Prima.Actor{athanor_id: athanor_id} = actor, threads)
      when is_binary(athanor_id) and athanor_id != "" and is_list(threads) do
    Repo.Errors.bound!(actor)

    held =
      for %Thread{athanor_id: ^athanor_id, brain_session: session} = thread <- threads,
          is_binary(session) and session != "",
          do: thread

    rows = session_rows(actor, held)

    for %Thread{id: thread_id} = thread <- held, row_id <- List.wrap(rows[thread_id]) do
      record =
        Prima.OutboxRecord.brain_forget(%{
          athanor_id: athanor_id,
          thread_id: thread_id,
          row_id: row_id,
          session: thread.brain_session,
          generation: thread.brain_generation
        })

      # A thread owes one removal per generation, and each clearing
      # raises it: a record already there is this very one.
      _put_or_there = Arca.Outbox.put!(actor, record)
      %{thread_id: thread_id, generation: thread.brain_generation}
    end
  end

  def owe_forgets!(%Prima.Actor{}, _threads),
    do: Arca.QueryHelpers.no_athanor!("Arca.ThreadStorage.owe_forgets!/2")

  # arca:db-raise-ok inside the caller's transaction
  defp owe_forgets_of!(actor, ids), do: owe_forgets!(actor, lock_threads!(actor, Enum.uniq(ids)))

  # The program row each thread's brain session is stored with: the
  # `row` of its `brain_progress`, written in the one write that keeps a
  # session a `started` names (`Arca.TurnStorage.commit_events/3`) and
  # left by everything else, so a forget still reads it until the next
  # `started`. It is the session's folder, which neither the row its
  # driver runs on now (`driver`, which a new driver's hello moves) nor a
  # later turn's start names. Its `epoch` is not the record's: a folder is
  # its row's whatever the row's epoch, and a removal holds the row's
  # owner at the epoch the row has then. A stored row that is gone or
  # keeps no folder is left out: its home's
  # retirement removes the session's transcript with it.
  defp session_rows(_actor, []), do: %{}

  # arca:db-raise-ok inside the caller's transaction
  # arca:unscoped-ok the statement names the athanor.
  defp session_rows(%Prima.Actor{athanor_id: athanor_id}, threads) do
    stored =
      for %Thread{id: id, brain_progress: progress} <- threads,
          is_binary(progress),
          %{"row" => row_id} when is_binary(row_id) and row_id != "" <- [Jason.decode!(progress)],
          into: %{},
          do: {id, row_id}

    row_ids = stored |> Map.values() |> Enum.uniq()

    kept =
      from(r in Arca.Schemas.Program,
        where: r.athanor_id == ^athanor_id and r.id in ^row_ids,
        where: r.talk == "brain" and r.home == "kept",
        select: r.id
      )
      |> Repo.all()
      |> MapSet.new()

    Map.filter(stored, fn {_thread_id, row_id} -> MapSet.member?(kept, row_id) end)
  end

  @doc """
  The sentence a read's result holds once the thread it read is deleted
  (`delete/4`): what the model reads in its place.
  """
  @spec forgotten_read() :: String.t()
  def forgotten_read,
    do: "What this read answered came from a thread that has since been deleted."

  @doc """
  The stored text of a list of read threads: the JSON list of the ids,
  sorted and without duplicates, `"[]"` for none.
  """
  @spec threads_text([String.t()]) :: String.t()
  def threads_text(ids) when is_list(ids),
    do: ids |> Enum.uniq() |> Enum.sort() |> Jason.encode!()

  @doc """
  The thread ids a stored read-threads text holds, sorted and without
  duplicates: a JSON list's non-empty strings; nil, or text that is not
  a JSON list, holds none.
  """
  @spec threads_of(String.t() | nil) :: [String.t()]
  def threads_of(nil), do: []

  def threads_of(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, ids} when is_list(ids) ->
        ids |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq() |> Enum.sort()

      _unreadable ->
        []
    end
  end

  # The answers that carried posts of the threads `ids`, in the threads
  # `reader_ids`: a step's result row whose payload records, among the
  # threads its answer carried, one of them, as the step's close recorded
  # them from what the read joined (`Arca.TurnStorage.close_step/4`),
  # never from the answer's text, which a binding may have cut. Its text
  # becomes `forgotten_read/0`, whole, whatever else it carried; the row
  # stays, so the call it answers still has its result.
  # arca:db-raise-ok inside the caller's transaction
  defp blank_reads!(_athanor_id, _ids, []), do: :ok

  defp blank_reads!(athanor_id, ids, reader_ids) do
    forgotten = MapSet.new(ids)

    carried =
      from(m in Message,
        where: m.athanor_id == ^athanor_id and m.thread_id in ^reader_ids,
        where: m.kind in ["tool_result", "page_result"] and like(m.payload, ^"%\"threads\"%"),
        select: {m.id, m.payload}
      )
      |> Repo.all()
      |> Enum.filter(fn {_id, payload} ->
        case decode_map(payload, "payload")["threads"] do
          threads when is_list(threads) -> Enum.any?(threads, &MapSet.member?(forgotten, &1))
          _none -> false
        end
      end)
      |> Enum.map(&elem(&1, 0))

    {_, _} =
      from(m in Message, where: m.athanor_id == ^athanor_id and m.id in ^carried)
      |> Repo.update_all(set: [content: forgotten_read()])

    :ok
  end

  # Each thread outside `ids` with a turn whose read threads name one of
  # them: when its first such turn was accepted, and those of them still
  # open. The read threads are the JSON text `threads_text/1` writes, so
  # an id reads as its exact JSON string in it.
  # arca:db-raise-ok inside the caller's transaction
  defp readers(athanor_id, [_ | _] = ids) do
    named =
      Enum.reduce(ids, dynamic(false), fn id, acc ->
        pattern = "%" <> like_escape(Jason.encode!(id)) <> "%"
        dynamic([t], ^acc or fragment("? LIKE ? ESCAPE '!'", t.read_threads, ^pattern))
      end)

    from(t in Arca.Schemas.Turn,
      where: t.athanor_id == ^athanor_id and t.thread_id not in ^ids,
      where: ^named,
      select: {t.thread_id, t.id, t.accepted_at, t.status}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.map(fn {thread_id, turns} ->
      since = turns |> Enum.map(&elem(&1, 2)) |> Enum.min(DateTime)
      open = for {_, id, _, status} <- turns, status in Prima.TurnState.open_statuses(), do: id
      {thread_id, since, open}
    end)
  end

  defp like_escape(text), do: String.replace(text, ["!", "%", "_"], &("!" <> &1))

  defp child_ids(actor, %Thread{kind: kind, id: room_id}) when kind in @room_kinds do
    from(c in Thread, where: c.kind == "crew" and c.parent_id == ^room_id, select: c.id)
    |> QueryHelpers.where_tenant(actor)
    |> Repo.all()
  end

  defp child_ids(_actor, %Thread{}), do: []

  @doc """
  Erase the files of the deleted threads `ids` (`delete/4`): each one's
  attachment blobs and its playground's folder. A thread whose row is
  still there keeps them. What a crash or a failed erase leaves, no row
  backs, and the retention sweep reclaims (`sweep_orphaned_blobs/1`), the
  playground folder the person's files.
  """
  @spec erase(Prima.Actor.t(), [String.t()]) :: :ok
  def erase(%Prima.Actor{athanor_id: athanor_id} = actor, ids)
      when is_binary(athanor_id) and athanor_id != "" and is_list(ids) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.erase", fn ->
      standing =
        from(c in Thread, where: c.id in ^ids, select: c.id)
        |> QueryHelpers.where_tenant(actor)
        |> Repo.all()

      Enum.each(ids -- standing, &erase_one(actor, &1))
    end)
    |> case do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[ThreadStorage] the blobs of deleted threads #{inspect(ids)} wait for the sweep: " <>
            inspect(reason)
        )
    end
  end

  defp erase_one(actor, thread_id) do
    case delete_blobs(actor, thread_id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[ThreadStorage] the blobs of deleted thread #{thread_id} wait for the sweep: " <>
            inspect(reason)
        )
    end
  end

  @doc """
  Where a thread's attachment bytes live under the athanor's storage:
  `threads/<thread_id>/<message_id>/<filename>`.
  """
  @spec blob_root(String.t()) :: [String.t()]
  def blob_root(thread_id) when is_binary(thread_id),
    do: ["threads", thread_id]

  @doc """
  Reclaim thread blob directories no row backs — the retention
  sweep's leg. The directories are snapshotted FIRST, then the surviving
  rows are read and the orphans removed under the transaction's write
  lock: blobs are written under an existing thread row
  (`Aqua.Attachments`), or under a workspace thread's id inside the
  transaction that makes its row, which holds the write lock from before
  its first byte to its commit (`Arca.TurnStorage.open_workspace/2`). So
  a snapshotted directory either has a row (kept) or is a genuine orphan
  — a concurrent create can never lose its bytes to this sweep.
  """
  @spec sweep_orphaned_blobs(Prima.Actor.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def sweep_orphaned_blobs(%Prima.Actor{athanor_id: athanor_id} = actor)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.sweep_orphaned_blobs", fn ->
      do_sweep_orphaned_blobs(actor)
    end)
    |> Arca.Data.project()
  end

  def sweep_orphaned_blobs(%Prima.Actor{}), do: {:error, :no_athanor}

  defp do_sweep_orphaned_blobs(actor) do
    with {:ok, entries} <- Arca.list_typed(actor, ["threads"]) do
      dirs = for {name, :dir} <- entries, do: name

      Repo.locking_transaction(fn ->
        lock_athanor(actor)

        alive =
          from(c in Thread, select: c.id)
          |> QueryHelpers.where_tenant(actor)
          |> Repo.all()
          |> MapSet.new()

        dirs
        |> Enum.reject(&MapSet.member?(alive, &1))
        |> Enum.reduce_while({:ok, 0}, fn id, {:ok, reclaimed} ->
          case Arca.delete_tree(actor, blob_root(id)) do
            :ok -> {:cont, {:ok, reclaimed + 1}}
            {:error, :not_found} -> {:cont, {:ok, reclaimed}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)
      end)
      |> case do
        {:ok, answer} -> answer
        {:error, _} = refused -> refused
      end
    end
  end

  # The thread's blobs, and its playground's folder when its id names one
  # (`Prima.TinctureUrl.playground_file/1`), each tried.
  defp delete_blobs(actor, thread_id) do
    blobs = delete_folder(actor, blob_root(thread_id))

    page =
      if Prima.TinctureUrl.playground_thread?(thread_id),
        do: delete_folder(actor, Enum.drop(Prima.TinctureUrl.playground_file(thread_id), -1)),
        else: :ok

    if blobs == :ok, do: page, else: blobs
  end

  # Typed: `:not_found` counts as deleted (nothing stored).
  defp delete_folder(actor, root) do
    case Arca.delete_tree(actor, root) do
      :ok -> :ok
      {:error, :not_found} -> :ok
      {:error, reason} -> {:error, {:storage_delete_failed, reason}}
    end
  end

  @doc """
  The messages of a thread, oldest first. `after_seq:` / `upto_seq:`
  bound the window (exclusive / inclusive) — a turn's task is the human
  rows between the last turn's cursor and the message that started it.
  `posts: true` keeps only the rows a person reads as posts, leaving out
  what a turn writes for itself; `status:` only the rows of that status.
  """
  @spec messages(Prima.Actor.t(), String.t(), keyword()) ::
          [map()] | {:error, :no_athanor | :database_error | :instance_closed}
  def messages(actor, thread_id, opts \\ [])

  def messages(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.messages", fn ->
      query =
        from(m in Message, where: m.thread_id == ^thread_id, order_by: [asc: m.seq])

      query =
        case Keyword.get(opts, :after_seq) do
          nil -> query
          seq -> from(m in query, where: m.seq > ^seq)
        end

      query =
        case Keyword.get(opts, :upto_seq) do
          nil -> query
          seq -> from(m in query, where: m.seq <= ^seq)
        end

      query =
        if Keyword.get(opts, :posts, false),
          do: from(m in query, where: m.kind in ^@post_kinds),
          else: query

      query =
        case Keyword.get(opts, :status) do
          nil -> query
          status -> from(m in query, where: m.status == ^status)
        end

      # `:limit` bounds a read that would otherwise load every row of a
      # long-lived thread; unset loads all (turn assembly needs the
      # whole transcript).
      query =
        case Keyword.get(opts, :limit) do
          nil -> query
          limit -> from(m in query, limit: ^limit)
        end

      query
      |> QueryHelpers.where_tenant(actor)
      |> Repo.all()
    end)
    |> Arca.Data.project()
  end

  def messages(%Prima.Actor{}, _thread_id, _opts), do: {:error, :no_athanor}

  @doc """
  The posts and card rows of the athanor's daily and workspace threads
  whose text holds `needle`, newest first: a plain substring match of the text folded to
  lower case by `String.downcase/1`, made here over the rows read a page
  at a time, so no character of `needle` is a pattern. A crew member's thread is
  never searched. `opts`: `:limit` (#{@search_max}, the most), `:before`
  (the `next` a previous answer gave: posts older than that one).

  Answers `%{posts: [%{message: row, thread: %{id, kind, day, title}}],
  next: id | nil, scanned: rows read}`; `next` is the last post's id
  when the answer is full, and a page after it may be empty. A `before`
  that names no post of the athanor is `{:error, :not_found}`.
  """
  @spec search(Prima.Actor.t(), String.t(), keyword()) ::
          {:ok, %{posts: [map()], next: String.t() | nil, scanned: non_neg_integer()}}
          | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def search(actor, needle, opts \\ [])

  def search(%Prima.Actor{athanor_id: athanor_id} = actor, needle, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(needle) and needle != "" do
    limit = opts |> Keyword.get(:limit, @search_max) |> min(@search_max) |> max(1)

    Arca.Repo.Errors.on_file(actor, "ThreadStorage.search", fn ->
      with {:ok, cursor} <- search_cursor(actor, Keyword.get(opts, :before)) do
        {posts, scanned} = search_pages(actor, String.downcase(needle), cursor, limit, [], 0)
        next = if length(posts) == limit, do: List.last(posts).message.id

        {:ok, %{posts: posts, next: next, scanned: scanned}}
      end
    end)
    |> Arca.Data.project()
  end

  def search(%Prima.Actor{}, _needle, _opts), do: {:error, :no_athanor}

  defp search_cursor(_actor, nil), do: {:ok, nil}

  defp search_cursor(actor, id) when is_binary(id) do
    case message_row(actor, id) do
      {:ok, %Message{inserted_at: at, id: id}} -> {:ok, {at, id}}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  defp search_cursor(_actor, _other), do: {:error, :not_found}

  # One page of the athanor's posts older than `cursor`, newest first,
  # until the answer is full or the rows run out. Ordered by when each
  # was written and then by id, compared by its bytes (SQLite's default
  # collation), as the cursor's comparison is.
  # arca:db-raise-ok inside the caller's rescue.
  defp search_pages(_actor, _needle, _cursor, limit, found, scanned)
       when length(found) >= limit,
       do: {Enum.take(found, limit), scanned}

  defp search_pages(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         needle,
         cursor,
         limit,
         found,
         scanned
       ) do
    query =
      from(m in Message,
        join: c in Thread,
        on: c.id == m.thread_id and c.athanor_id == m.athanor_id,
        where: m.athanor_id == ^athanor_id and c.kind in ^@room_kinds,
        where: m.kind in ^@search_kinds,
        order_by: [desc: m.inserted_at, desc: m.id],
        limit: ^@search_batch,
        select: {m, %{id: c.id, kind: c.kind, day: c.day, title: c.title}}
      )

    query =
      case cursor do
        nil ->
          query

        {at, id} ->
          from(m in query, where: m.inserted_at < ^at or (m.inserted_at == ^at and m.id < ^id))
      end

    rows = query |> QueryHelpers.where_tenant(actor) |> Repo.all()

    hits =
      for {message, thread} <- rows,
          String.contains?(String.downcase(message.content || ""), needle),
          do: %{message: message, thread: thread}

    found = found ++ hits
    scanned = scanned + length(rows)

    case List.last(rows) do
      {%Message{inserted_at: at, id: id}, _thread} when length(rows) == @search_batch ->
        search_pages(actor, needle, {at, id}, limit, found, scanned)

      _last_page ->
        {Enum.take(found, limit), scanned}
    end
  end

  @doc """
  The newest `n` messages of a thread, in ascending order. `opts`:
  `:kinds`, a list of kinds: the newest `n` rows of those kinds, whatever
  rows of other kinds stand between them.

  The console's transcript view: `messages/3`'s `:limit` takes the OLDEST
  rows (it bounds windowed turn assembly), which is the wrong end for a
  reader opening a long-lived thread.
  """
  @spec latest_messages(Prima.Actor.t(), String.t(), pos_integer(), keyword()) ::
          [map()] | {:error, term()}
  def latest_messages(actor, thread_id, n, opts \\ [])

  def latest_messages(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, n, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and is_integer(n) and
             n > 0 and is_list(opts) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.latest_messages", fn ->
      query =
        from(m in Message,
          where: m.thread_id == ^thread_id,
          order_by: [desc: m.seq],
          limit: ^n
        )

      query =
        case Keyword.get(opts, :kinds) do
          nil -> query
          kinds when is_list(kinds) -> from(m in query, where: m.kind in ^kinds)
        end

      query
      |> QueryHelpers.where_tenant(actor)
      |> Repo.all()
      |> Enum.reverse()
    end)
    |> Arca.Data.project()
  end

  def latest_messages(%Prima.Actor{}, _thread_id, _n, _opts), do: {:error, :no_athanor}

  @doc "One message of the context's athanor."
  @spec get_message(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def get_message(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.get_message", fn ->
      message_row(actor, id)
    end)
    |> Arca.Data.project()
  end

  def get_message(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  # arca:db-raise-ok inside the caller's rescue.
  defp message_row(actor, id) do
    from(m in Message, where: m.id == ^id)
    |> QueryHelpers.where_tenant(actor)
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      msg -> {:ok, msg}
    end
  end

  @doc """
  Append one message to a thread.

  `attrs`: `:author` and `:sent_by` (required), `:kind` (default
  `"text"`; a `card` row, which carries a card's revision, is refused as
  invalid: `Arca.Schemas.Message`), `:content`, `:payload` (a map,
  stored as JSON), `:status`,
  `:execution_id`, and `:card_id`, the card a post is on: the first row
  of a card of the actor's athanor, else `{:error, {:card, :not_found}}`.
  It names no workspace thread (`workspace_id`): nothing writes one any
  more, and the rows earlier releases wrote with one stay as they are.
  A revision of a card is never the caller's: only the card's own writes
  (`Arca.Cards`) assign one. The thread is read inside the transaction
  and must be the actor's athanor's, else `{:error, :not_found}` with
  nothing written: another athanor's thread and a shared thread alike.
  The next `seq` is taken inside that transaction; a concurrent appender
  losing the race on the unique index retries.
  """
  @spec append(Prima.Actor.t(), String.t(), map()) ::
          {:ok, map()}
          | {:error,
             :no_athanor
             | :not_found
             | :seq_conflict
             | :instance_closed
             | {:card, :not_found}
             | {:invalid, map()}}
  def append(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    # Rescued like every other write here: the transaction is inside the
    # private helper, where `Arca.DbRescueCoverageTest` (which inspects
    # public heads for repo calls) could not see it — so an outage raised
    # `DBConnection.ConnectionError` into the runner and the LiveView
    # instead of the module's `{:error, :database_error}`.
    Arca.Repo.Errors.on_file(actor, "Arca.ThreadStorage.append", fn ->
      do_append(actor, thread_id, attrs, 3)
    end)
    |> Arca.Data.project()
  end

  def append(%Prima.Actor{}, _thread_id, _attrs), do: {:error, :no_athanor}

  @doc false
  # Insert one message inside the caller's transaction, at the next `seq`,
  # raising on a store error so the caller's transaction rolls back. The
  # `(thread_id, seq)` race surfaces as `Ecto.InvalidChangesetError`
  # carrying a `:unique` constraint on `:thread_id`; a caller that owns the
  # transaction retries the whole transaction on it
  # (`Arca.TurnStorage.with_seq_retry/1`). Bumps `last_message_at` as
  # `append/3` does. An
  # in-transaction helper: it answers the schema row to Arca's own
  # transactions, never across the boundary. The thread is read by the
  # id of the caller's `thread`, as it stands, and must be the actor's
  # athanor's, else the transaction rolls back `:not_found` with nothing
  # written: another athanor's thread and a shared thread alike.
  # `card_rev` is the card's next revision, which only a card's own write
  # assigns (`Arca.Cards`); a row without one that names a card in
  # `:card_id`, a request or a post on it, names a card of the actor's
  # athanor, else the transaction rolls back `{:card, :not_found}`.
  @spec insert_message!(Prima.Actor.t(), Thread.t(), map(), pos_integer() | nil) :: Message.t()
  def insert_message!(actor, thread, attrs, card_rev \\ nil)

  # arca:db-raise-ok inside the caller's transaction
  def insert_message!(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        %Thread{} = thread,
        attrs,
        card_rev
      )
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) and
             (is_nil(card_rev) or (is_integer(card_rev) and card_rev > 0)) do
    Repo.Errors.bound!(actor)
    thread = owned!(actor, thread.id)
    if is_nil(card_rev), do: linked!(athanor_id, attrs[:card_id])

    now = DateTime.utc_now()

    seq =
      Repo.one(
        from(m in Message,
          where: m.thread_id == ^thread.id and m.athanor_id == ^actor.athanor_id,
          select: coalesce(max(m.seq), 0)
        )
      ) + 1

    row = Map.put(row(actor, thread, attrs, seq, now), :card_rev, card_rev)
    put!(actor, thread, Repo.insert!(Message.changeset(%Message{}, row)))
  end

  def insert_message!(%Prima.Actor{}, _thread, _attrs, _card_rev),
    do: Arca.QueryHelpers.no_athanor!("Arca.ThreadStorage.insert_message!/4")

  # The one step after a message row is inserted, by `insert_message!/4`
  # and `append/3` alike: its thread's activity moves to the row's time,
  # which orders the thread among the daily picture's summaries, and the
  # thread's row is noted (`noted/2`). Every row is, a plain post too; a
  # row's later write is not, so a streamed reply, inserted once and
  # written whole at its end (`update_message/3`), is noted once. The
  # thread is the actor's athanor's, as the row is. Answers the row.
  # arca:db-raise-ok inside the caller's transaction
  defp put!(
         %Prima.Actor{athanor_id: athanor_id} = actor,
         %Thread{athanor_id: athanor_id} = thread,
         %Message{athanor_id: athanor_id} = msg
       ) do
    thread
    |> Thread.changeset(%{last_message_at: msg.inserted_at})
    |> Repo.update!()
    |> noted(actor)

    msg
  end

  # The thread `id` as it stands, read inside the caller's transaction,
  # when the actor's athanor holds it; else the transaction rolls back
  # `:not_found`, the answer for a thread the actor does not hold.
  # arca:db-raise-ok inside the caller's transaction
  defp owned!(actor, id) do
    case thread_row(actor, id) do
      {:ok, thread} -> thread
      {:error, :not_found} -> Repo.rollback(:not_found)
    end
  end

  # A row that names a card without being a revision of it names the
  # first row of a card of its own athanor.
  # arca:db-raise-ok inside the caller's transaction
  defp linked!(_athanor_id, nil), do: :ok

  defp linked!(athanor_id, card_id) when is_binary(card_id) do
    from(m in Message,
      where: m.athanor_id == ^athanor_id and m.id == ^card_id,
      where: m.kind == "card" and is_nil(m.card_id)
    )
    |> Repo.exists?()
    |> if(do: :ok, else: Repo.rollback({:card, :not_found}))
  end

  defp linked!(_athanor_id, _card_id), do: Repo.rollback({:card, :not_found})

  @doc """
  The message a sender accepted under `client_id` in any daily thread of
  the context's athanor, if any: where a retry that crossed midnight was
  first accepted (`Aqua.ScheduleTurns`). A client id names one message
  per thread, so two daily threads holding it is no answer either.
  """
  @spec daily_message(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def daily_message(%Prima.Actor{athanor_id: athanor_id} = actor, client_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(client_id) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.daily_message", fn ->
      from(m in Message,
        join: c in Thread,
        on: c.id == m.thread_id and c.athanor_id == m.athanor_id,
        where: m.client_id == ^client_id and c.kind == "daily",
        limit: 2
      )
      |> QueryHelpers.where_tenant(actor)
      |> Repo.all()
      |> case do
        [msg] -> {:ok, msg}
        _none_or_two -> {:error, :not_found}
      end
    end)
    |> Arca.Data.project()
  end

  def daily_message(%Prima.Actor{}, _client_id), do: {:error, :no_athanor}

  @doc "The message a sender accepted under `client_id` in this thread, if any."
  @spec get_by_client_id(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def get_by_client_id(%Prima.Actor{athanor_id: athanor_id} = actor, thread_id, client_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) and
             is_binary(client_id) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.get_by_client_id", fn ->
      case Repo.one(
             from(m in Message,
               where: m.thread_id == ^thread_id and m.athanor_id == ^actor.athanor_id,
               where: m.client_id == ^client_id
             )
           ) do
        nil -> {:error, :not_found}
        msg -> {:ok, msg}
      end
    end)
    |> Arca.Data.project()
  end

  def get_by_client_id(%Prima.Actor{}, _thread_id, _client_id), do: {:error, :no_athanor}

  defp do_append(_ctx, _thread_id, _attrs, 0), do: {:error, :seq_conflict}

  defp do_append(actor, thread_id, attrs, retries) do
    now = DateTime.utc_now()

    result =
      Repo.transaction(fn ->
        thread = owned!(actor, thread_id)

        seq =
          Repo.one(
            from(m in Message,
              where: m.thread_id == ^thread.id and m.athanor_id == ^actor.athanor_id,
              select: coalesce(max(m.seq), 0)
            )
          ) + 1

        linked!(actor.athanor_id, attrs[:card_id])
        changeset = Message.changeset(%Message{}, row(actor, thread, attrs, seq, now))

        case Repo.insert(changeset) do
          {:ok, msg} ->
            msg = put!(actor, thread, msg)
            # A row the one rule reads: its room's state asked again.
            :ok = Arca.TurnStorage.settle_state!(actor, thread.id)
            msg

          {:error, changeset} ->
            Repo.rollback(changeset)
        end
      end)

    case result do
      {:ok, msg} ->
        {:ok, msg}

      {:error, refused} when refused in [:not_found, {:card, :not_found}] ->
        {:error, refused}

      {:error, %Ecto.Changeset{errors: errors} = changeset} ->
        # Only the (thread_id, seq) unique race retries — any other
        # changeset error on that field is a real refusal, not the race.
        case Keyword.get(errors, :thread_id) do
          {_msg, meta} when is_list(meta) ->
            if Keyword.get(meta, :constraint) == :unique,
              do: do_append(actor, thread_id, attrs, retries - 1),
              else: {:error, changeset}

          _other ->
            {:error, changeset}
        end
    end
  end

  # The columns of one message row. `sent_by` is required on every row
  # (`Arca.Schemas.Message`): a writer that names none is refused.
  defp row(actor, thread, attrs, seq, now) do
    %{
      id: attrs[:id] || Prima.UUID7.generate_id("msg"),
      thread_id: thread.id,
      athanor_id: actor.athanor_id,
      seq: seq,
      author: attrs[:author],
      sent_by: attrs[:sent_by],
      addressee: attrs[:addressee],
      reply_to: attrs[:reply_to],
      outcome: attrs[:outcome],
      kind: attrs[:kind] || "text",
      content: attrs[:content] || "",
      payload: encode_json(attrs[:payload]),
      status: attrs[:status],
      execution_id: attrs[:execution_id],
      turn_id: attrs[:turn_id],
      client_id: attrs[:client_id],
      card_id: attrs[:card_id],
      inserted_at: now
    }
  end

  @doc "Replace a message's content/payload (the runner finalising a streamed turn)."
  @spec update_message(Prima.Actor.t(), String.t(), map()) ::
          {:ok, map()}
          | {:error,
             :no_athanor
             | :not_found
             | :database_error
             | :instance_closed
             | {:invalid, map()}}
  def update_message(%Prima.Actor{athanor_id: athanor_id} = actor, id, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.update_message", fn ->
      with {:ok, msg} <- message_row(actor, id) do
        attrs =
          attrs
          |> Map.take([:content, :payload, :status, :execution_id])
          |> Map.update(:payload, nil, &encode_json/1)
          |> Map.reject(fn {_k, v} -> is_nil(v) end)

        # A row's status is one the one rule reads: its room's state is
        # asked again in the same transaction.
        Repo.transaction(fn ->
          with {:ok, updated} <- msg |> Message.changeset(attrs) |> Repo.update() do
            :ok = Arca.TurnStorage.settle_state!(actor, updated.thread_id)
            updated
          else
            {:error, changeset} -> Repo.rollback(changeset)
          end
        end)
      end
    end)
    |> Arca.Data.project()
  end

  def update_message(%Prima.Actor{}, _id, _attrs), do: {:error, :no_athanor}

  @doc "A message's `payload` decoded (`%{}` when none)."
  @spec payload(map()) :: map()
  def payload(%{payload: nil}), do: %{}
  def payload(%{payload: json}), do: decode_map(json, "payload")

  # ---------------------------------------------------------------------------
  # Archive
  # ---------------------------------------------------------------------------

  @doc """
  Archive the daily or workspace thread `id`, the person's own act: the
  person's list shows it behind its Archived filter from now on, and
  nothing else about it changes: no turn is cancelled, nothing is
  refused, its posts stay searchable and its files stay. It is
  refused `{:error, :working}` while work remains in it or in a crew
  thread under it (`Arca.TurnStorage.work_remains?/2`): a turn there
  that can run or runs, whatever it reported or the thread reads, or an
  opening or a request still waiting there. Decided under the
  transaction's write lock, which every write that starts new work there
  or in a crew thread under it holds as well,
  archived or not, from its clear to its commit (`unarchive!/2`): the
  archive runs after work under way and finds it, or before the work's
  clear, which undoes it. One already archived answers as it stands. A
  crew member's thread is `{:error, :not_a_room}`: it is retired
  (`retire/2`). `:archived` is announced after the commit
  (`[:cyfr, :arca, :thread, :archived]`).
  """
  @spec archive(Prima.Actor.t(), String.t()) ::
          {:ok, map()}
          | {:error,
             :no_athanor
             | :not_found
             | :not_a_room
             | :working
             | :database_error
             | :instance_closed}
  def archive(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.archive", fn ->
      Repo.locking_transaction(fn ->
        case held_row(actor, id) do
          nil ->
            Repo.rollback(:not_found)

          %Thread{kind: "crew"} ->
            Repo.rollback(:not_a_room)

          %Thread{archived_at: %DateTime{}} = thread ->
            {thread, false}

          %Thread{} = thread ->
            if Arca.TurnStorage.work_remains?(actor, thread), do: Repo.rollback(:working)
            {%{thread | archived_at: archived!(actor, [thread.id])}, true}
        end
      end)
    end)
    |> case do
      {:ok, {thread, moved}} ->
        if moved, do: announce_archived(actor, [thread.id])
        {:ok, thread}

      other ->
        other
    end
    |> Arca.Data.project()
  end

  def archive(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc """
  Archive the athanor's daily and workspace threads with no activity since
  `cutoff` (the retention kind `archive_days`, `Arca.Retention.Threads`):
  the newest last activity of the thread and of the crew threads under it,
  each its `last_message_at` or else its creation, before `cutoff`, no
  work remaining (`archive/2`'s rule), and no card of it visible and
  waiting (`Arca.Cards`). The candidates are read, their
  rows taken in the one order of a write that takes more than one
  (`lock_threads!/2`, the athanor's row first, which a crew thread's new
  work takes too), and the rule asked again over the rows as they then
  stand: one that new work reached meanwhile is left for the next cycle.
  Answers how many it archived, each announced after the commit as
  `archive/2` announces one.
  """
  @spec archive_idle(Prima.Actor.t(), DateTime.t()) ::
          {:ok, non_neg_integer()} | {:error, :no_athanor | :database_error | :instance_closed}
  def archive_idle(%Prima.Actor{athanor_id: athanor_id} = actor, %DateTime{} = cutoff)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.archive_idle", fn ->
      case idle_ids(actor, cutoff) do
        [] ->
          {:ok, []}

        candidates ->
          Repo.locking_transaction(fn ->
            _threads = lock_threads!(actor, candidates)
            idle = MapSet.new(idle_ids(actor, cutoff))
            ids = Enum.filter(candidates, &MapSet.member?(idle, &1))
            _at = archived!(actor, ids)
            ids
          end)
      end
    end)
    |> case do
      {:ok, ids} ->
        announce_archived(actor, ids)
        {:ok, length(ids)}

      {:error, _} = refused ->
        refused
    end
  end

  def archive_idle(%Prima.Actor{}, _cutoff), do: {:error, :no_athanor}

  @doc """
  How many threads `archive_idle/2` would archive now: the dry run's
  count, by the same rule.
  """
  @spec count_idle(Prima.Actor.t(), DateTime.t()) ::
          {:ok, non_neg_integer()} | {:error, :no_athanor | :database_error | :instance_closed}
  def count_idle(%Prima.Actor{athanor_id: athanor_id} = actor, %DateTime{} = cutoff)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "ThreadStorage.count_idle", fn ->
      {:ok, length(idle_ids(actor, cutoff))}
    end)
  end

  def count_idle(%Prima.Actor{}, _cutoff), do: {:error, :no_athanor}

  @doc false
  # New work in the daily or workspace thread `room_id` takes it out of
  # the archive: one statement that takes the thread's row whether or not
  # it is archived and clears the mark, never a field of a changeset
  # built from a row read earlier. The write lock, held until the work
  # commits, orders it against an archive (`archive/2` and
  # `archive_idle/2`): an archive that comes second finds the work, and
  # one that came first is undone by this statement.
  # Its callers are the writes that start or join ordinary work there or
  # in a crew thread under it (`Arca.TurnStorage`'s "The archive"), each
  # in its own transaction, in the one order `lock_threads!/2` states. An
  # in-transaction helper.
  @spec unarchive!(Prima.Actor.t(), String.t()) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def unarchive!(%Prima.Actor{athanor_id: athanor_id} = actor, room_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(room_id) do
    Repo.Errors.bound!(actor)

    {_count, _} =
      from(c in Thread, where: c.id == ^room_id)
      |> QueryHelpers.where_tenant(actor)
      |> Repo.update_all(set: [archived_at: nil])

    Arca.Cards.note(actor, room_id)
  end

  def unarchive!(%Prima.Actor{}, _room_id),
    do: Arca.QueryHelpers.no_athanor!("Arca.ThreadStorage.unarchive!/2")

  # The threads `ids` archived now, in the caller's transaction, which
  # holds their rows. Answers when.
  # arca:db-raise-ok inside the caller's transaction
  defp archived!(actor, ids) do
    now = DateTime.utc_now()

    {_count, _} =
      from(c in Thread, where: c.id in ^ids and is_nil(c.archived_at))
      |> QueryHelpers.where_tenant(actor)
      |> Repo.update_all(set: [archived_at: now])

    Enum.each(ids, &Arca.Cards.note(actor, &1))
    now
  end

  # The daily and workspace threads `archive_idle/2` archives: none
  # archived, the newest activity of each and of its crew threads before
  # `cutoff`, no work remaining, and no card of it waiting on its person,
  # which the person's own archive does not ask.
  # arca:db-raise-ok inside the caller's rescue or transaction.
  defp idle_ids(actor, cutoff) do
    crew_since =
      from(k in Thread,
        where: k.kind == "crew" and k.athanor_id == parent_as(:room).athanor_id,
        where: k.parent_id == parent_as(:room).id,
        where: coalesce(k.last_message_at, k.inserted_at) >= ^cutoff,
        select: 1
      )

    from(c in Thread,
      as: :room,
      where: c.kind in ^@room_kinds and is_nil(c.archived_at),
      where: coalesce(c.last_message_at, c.inserted_at) < ^cutoff,
      where: not exists(subquery(crew_since)),
      order_by: [asc: c.id]
    )
    |> QueryHelpers.where_tenant(actor)
    |> Repo.all()
    |> Enum.reject(
      &(Arca.TurnStorage.work_remains?(actor, &1) or Arca.TurnStorage.card_waits?(actor, &1))
    )
    |> Enum.map(& &1.id)
  end

  # Each archived thread, told after its commit: the person's list moves
  # it behind its filter, and a browser holding its window closes it
  # (`Cyfr.TelemetryBridge`).
  defp announce_archived(%Prima.Actor{athanor_id: athanor_id} = actor, ids) do
    for id <- ids,
        do:
          :telemetry.execute([:cyfr, :arca, :thread, :archived], %{count: 1}, %{
            instance: actor.instance,
            athanor_id: athanor_id,
            thread_id: id
          })

    :ok
  end

  # ---------------------------------------------------------------------------
  # JSON
  # ---------------------------------------------------------------------------

  defp encode_json(nil), do: nil
  defp encode_json(value) when is_binary(value), do: value
  defp encode_json(value), do: Jason.encode!(value)

  defp decode_map(json, field) do
    case decode_stored(json, %{}, field) do
      %{} = map -> map
      _ -> %{}
    end
  end

  # A stored JSON column that does not decode reads as its default. The
  # line names the column and its size, never its bytes.
  defp decode_stored(json, default, field) do
    case Prima.Json.decode_stored(json, default) do
      {:ok, value} ->
        value

      {:error, :invalid_json} ->
        Logger.warning(
          "[Arca.ThreadStorage] stored #{field} is not valid JSON (#{byte_size(json)} bytes)"
        )

        default
    end
  end
end
