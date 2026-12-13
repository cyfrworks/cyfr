# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SharedMessages do
  @moduledoc """
  The lines of a shared thread: its `text` rows of `messages`
  (`Arca.Schemas.Message`), which carry no `athanor_id` as their thread
  does not, sent by `person`, in `seq` order, dense from 1 over every row
  of the thread. Each carries its author, a person's user id, its text and
  a payload map, stored as JSON: the attachments' refs and the provenance
  of a line said aloud. Who may post and read is `Sanctum.SharedThreads`'.

  ## The first argument

  Every function matches `scope: :platform` and refuses any other actor
  with `{:error, :cross_tenant}`: a shared thread is no athanor's.

  ## Reading

  Every read names its reader and reads through their active seat in the
  same statement, so a removal that committed first shows them nothing,
  and one that commits later shows them nothing written after it: a list
  answers `{:ok, []}` and one message `:not_found`, as for a thread they
  never sat in or an athanor's own thread.

  ## Appending

  `insert!/3` is the one insert of a shared thread's rows: it runs inside
  its caller's transaction under the thread's lock, and refuses unless
  the locked thread is a shared thread or a pair, which no athanor holds,
  writing nothing. `append/3` runs under this server's slot
  (`Arca.Repo.owned/3`; `:not_owner` once another opening holds it),
  locks the thread's row first, as every write to a thread's people does
  (`Arca.SharedThreadMembers`), and then reads the thread open and its
  author seated (`:not_member` otherwise), so a removal or a close that
  committed first refuses the line, and one that starts later waits for
  it. It takes the next `seq` after the thread's last; the baseline's
  unique `(thread_id, seq)` index backs the lock, so an insert that finds
  its `seq` taken reads the last again and takes the one after.

  A row crosses as a plain map (`Arca.Data`), its payload decoded. A
  refusal is `:not_found`, `:archived`, `:not_member`,
  `{:invalid, %{field => [message]}}`,
  `:cross_tenant`, `:not_owner`, `:database_error` or `:instance_closed`.
  """

  import Ecto.Query

  alias Arca.Schemas.{Message, SharedThreadMember, Thread}

  @typedoc "A line, as a plain map with its payload decoded."
  @type row :: map()

  @max_page 500

  @doc "The ceiling on one page of lines, which is also its default."
  @spec max_page() :: pos_integer()
  def max_page, do: @max_page

  @doc """
  Append a line to the thread: `attrs` names its `:author`, a person,
  and optionally its `:id` (a `shm_` id the caller drew, under which its
  attachments are already stored; drawn here otherwise), its `:content`
  (default `""`), `:payload`, a map, and `:client_id`, the poster's own
  identity for the line, kept with its author so that another poster's
  equal id is another identity: a line of theirs under that identity that
  landed already is answered as it landed, read under the thread's lock,
  and nothing is written; one that landed with other words or from
  another line is `:identity_used`, and nothing is written either.
  """
  @spec append(Prima.Actor.t(), String.t(), map()) ::
          {:ok, row()}
          | {:error, :not_found | :archived | :not_member | :identity_used | {:invalid, map()}}
          | {:error, :cross_tenant | :not_owner | :database_error | :instance_closed}
  def append(%Prima.Actor{scope: :platform} = actor, thread_id, attrs)
      when is_binary(thread_id) and is_map(attrs) do
    with {:ok, fields} <- fields(attrs) do
      Arca.Repo.owned(actor.instance, "Arca.SharedMessages.append", fn ->
        case Arca.SharedThreads.lock!(thread_id) do
          nil -> {:error, :not_found}
          %Thread{archived_at: %DateTime{}} -> {:error, :archived}
          %Thread{} -> seated_write(thread_id, fields)
        end
      end)
      |> decoded()
    end
  end

  def append(%Prima.Actor{}, _thread_id, _attrs), do: {:error, :cross_tenant}

  # The author is seated in the thread, read under its lock.
  defp seated_write(thread_id, fields) do
    fields = own_identity(fields)

    if Arca.SharedThreadMembers.seated?(thread_id, fields.author) do
      case landed(thread_id, fields) do
        nil -> insert!(thread_id, line(fields), Arca.ServerMetaStorage.now!())
        row -> if same_line?(row, fields), do: {:ok, row}, else: {:error, :identity_used}
      end
    else
      {:error, :not_member}
    end
  end

  # A poster's identity is theirs alone: stored with its author, so two
  # posters' equal ids never meet in the thread's one index of them.
  defp own_identity(%{client_id: nil} = fields), do: fields

  defp own_identity(%{client_id: client_id, author: author} = fields),
    do: %{fields | client_id: "#{author}:#{client_id}"}

  # The line that landed under an identity is the one asked again: the
  # same words, said aloud from the same line when it was.
  defp same_line?(%Message{content: content, payload: stored}, %{content: content} = fields),
    do: from_line(stored) == from_line(fields.payload)

  defp same_line?(%Message{}, _fields), do: false

  defp from_line(nil), do: nil

  defp from_line(json) when is_binary(json) do
    case Prima.Json.decode_stored(json, %{}) do
      {:ok, %{} = payload} -> payload["aloud_from"]
      _not_a_map -> nil
    end
  end

  # The author's line that landed under the client id, read through their
  # active seat under the thread's lock the write holds.
  defp landed(_thread_id, %{client_id: nil}), do: nil

  # arca:unscoped-ok a shared thread is no athanor's; a line is read through its author's seat.
  defp landed(thread_id, %{client_id: client_id, author: author}) do
    Arca.Repo.one(
      from(m in Message,
        join: s in SharedThreadMember,
        on: s.thread_id == m.thread_id and s.user_id == ^author and s.status == "active",
        where: m.thread_id == ^thread_id and m.client_id == ^client_id and m.author == ^author
      )
    )
  end

  # A line: a person's `text` row.
  defp line(fields), do: Map.merge(fields, %{kind: "text", sent_by: "person"})

  @doc false
  # The one insert of a shared thread's rows, inside the caller's
  # transaction, which holds the thread's lock and read whatever seat
  # admits the row: `fields` are the row's own columns, `:id` among them
  # or drawn here. Refused `:not_found`, writing nothing, unless the
  # locked thread is a shared thread or a pair, which no athanor holds; an
  # athanor's own thread is `Arca.ThreadStorage`'s. The row takes the
  # thread's next `seq` and moves its `last_message_at`; a closed thread
  # takes none (`:archived`).
  @spec insert!(String.t(), map(), DateTime.t()) ::
          {:ok, Message.t()} | {:error, :not_found | :archived}
  # arca:db-raise-ok a step inside the caller's transaction.
  def insert!(thread_id, fields, %DateTime{} = now)
      when is_binary(thread_id) and is_map(fields) do
    Arca.Repo.Errors.bound!()

    case Arca.SharedThreads.lock!(thread_id) do
      %Thread{kind: kind, athanor_id: nil} when kind in ["shared", "pair"] ->
        write(thread_id, fields, now)

      _own_or_missing ->
        {:error, :not_found}
    end
  end

  # arca:unscoped-ok a shared thread is no athanor's; its row is written by its id.
  defp write(thread_id, fields, now) do
    {id, fields} = Map.pop(fields, :id)
    id = id || Prima.UUID7.generate_id("shm")
    last = from(m in Message, where: m.thread_id == ^thread_id, select: max(m.seq))
    row = Map.merge(fields, %{id: id, thread_id: thread_id, athanor_id: nil, inserted_at: now})

    case Arca.Repo.insert_all(Message, [Map.put(row, :seq, (Arca.Repo.one(last) || 0) + 1)],
           on_conflict: :nothing,
           conflict_target: [:thread_id, :seq]
         ) do
      {1, _} -> touch(thread_id, id, now)
      {0, _} -> write(thread_id, Map.put(fields, :id, id), now)
    end
  end

  # arca:unscoped-ok a shared thread is no athanor's; it is touched by its id.
  defp touch(thread_id, id, now) do
    case Arca.Repo.update_all(
           from(t in Thread,
             where: t.id == ^thread_id and is_nil(t.athanor_id) and is_nil(t.archived_at)
           ),
           set: [last_message_at: now]
         ) do
      {1, _} -> {:ok, Arca.Repo.get!(Message, id)}
      {0, _} -> {:error, :archived}
    end
  end

  @doc """
  The line `message_id` of the thread `thread_id`, for `user_id`, through
  their active seat in it, its payload decoded.
  """
  @spec get(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok a shared thread is no athanor's; a line is read through the reader's own seat.
  def get(%Prima.Actor{scope: :platform} = actor, thread_id, user_id, message_id)
      when is_binary(thread_id) and is_binary(user_id) and is_binary(message_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedMessages.get", fn ->
      case Arca.Repo.one(where(lines(thread_id, user_id), [s], s.id == ^message_id)) do
        nil -> {:error, :not_found}
        message -> {:ok, message}
      end
    end)
    |> decoded()
  end

  def get(%Prima.Actor{}, _thread_id, _user_id, _message_id), do: {:error, :cross_tenant}

  @doc """
  The thread's lines, oldest first, for `user_id`, through their active
  seat in it: those after `after_seq:` (default 0), at most `limit:` of
  them (default and ceiling `max_page/0`).
  """
  @spec list(Prima.Actor.t(), String.t(), String.t(), keyword()) ::
          {:ok, [row()]} | {:error, :cross_tenant | :database_error | :instance_closed}
  def list(actor, thread_id, user_id, opts \\ [])

  # arca:unscoped-ok a shared thread is no athanor's; its lines are read through the reader's own seat.
  def list(%Prima.Actor{scope: :platform} = actor, thread_id, user_id, opts)
      when is_binary(thread_id) and is_binary(user_id) and is_list(opts) do
    opts = Keyword.validate!(opts, after_seq: 0, limit: @max_page)
    after_seq = Keyword.fetch!(opts, :after_seq)
    limit = opts |> Keyword.fetch!(:limit) |> min(@max_page)

    Arca.Repo.Errors.on_file(actor, "Arca.SharedMessages.list", fn ->
      {:ok,
       Arca.Repo.all(
         from(s in lines(thread_id, user_id),
           where: s.seq > ^after_seq,
           order_by: [asc: s.seq],
           limit: ^limit
         )
       )}
    end)
    |> decoded()
  end

  def list(%Prima.Actor{}, _thread_id, _user_id, _opts), do: {:error, :cross_tenant}

  @doc """
  The thread's newest `count` lines, oldest first, for `user_id`, through
  their active seat in it: its tail, however long the thread, at most
  `max_page/0`.
  """
  @spec latest(Prima.Actor.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, [row()]} | {:error, :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok a shared thread is no athanor's; its newest lines are read through the reader's own seat.
  def latest(%Prima.Actor{scope: :platform} = actor, thread_id, user_id, count)
      when is_binary(thread_id) and is_binary(user_id) and is_integer(count) and count > 0 do
    count = min(count, @max_page)

    Arca.Repo.Errors.on_file(actor, "Arca.SharedMessages.latest", fn ->
      {:ok,
       from(s in lines(thread_id, user_id), order_by: [desc: s.seq], limit: ^count)
       |> Arca.Repo.all()
       |> Enum.reverse()}
    end)
    |> decoded()
  end

  def latest(%Prima.Actor{}, _thread_id, _user_id, _count), do: {:error, :cross_tenant}

  # The thread's lines, joined to `user_id`'s active seat in it.
  defp lines(thread_id, user_id) do
    from(s in Message,
      join: m in SharedThreadMember,
      on: m.thread_id == s.thread_id and m.user_id == ^user_id and m.status == "active",
      where: s.thread_id == ^thread_id and s.kind == "text"
    )
  end

  @doc """
  What `user_id` reads of the thread from their seat in it, in one
  statement: when it was closed (`archived_at`, nil while open), when
  they put it away from their own list (`seat_archived_at`, nil while
  they have not), their read mark, how many of the thread's lines someone else wrote past that
  mark, and the thread's newest `count` lines, oldest first, at most
  `max_page/0`. Being one statement, it reads one snapshot on either
  database, so the mark, the count and the lines agree whatever is
  written meanwhile. `{:error, :not_found}` when the person holds no
  active seat in the thread.
  """
  @spec read_tail(Prima.Actor.t(), String.t(), String.t(), pos_integer()) ::
          {:ok,
           %{
             archived_at: DateTime.t() | nil,
             seat_archived_at: DateTime.t() | nil,
             read_seq: non_neg_integer(),
             unread: non_neg_integer(),
             messages: [row()]
           }}
          | {:error, :not_found | :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok a shared thread is no athanor's; it is read by its id from the reader's own seat.
  def read_tail(%Prima.Actor{scope: :platform} = actor, thread_id, user_id, count)
      when is_binary(thread_id) and is_binary(user_id) and is_integer(count) and count > 0 do
    count = min(count, @max_page)

    Arca.Repo.Errors.on_file(actor, "Arca.SharedMessages.read_tail", fn ->
      from(m in SharedThreadMember,
        join: t in Thread,
        on: t.id == m.thread_id,
        left_join: s in Message,
        on:
          s.thread_id == m.thread_id and s.kind == "text" and
            fragment(
              "? IN (SELECT x.seq FROM messages AS x WHERE x.thread_id = ? AND x.kind = 'text' ORDER BY x.seq DESC LIMIT ?)",
              s.seq,
              m.thread_id,
              ^count
            ),
        where: m.thread_id == ^thread_id and m.user_id == ^user_id and m.status == "active",
        order_by: [asc: s.seq],
        select: {
          {t.archived_at, m.archived_at},
          m.read_seq,
          fragment(
            "(SELECT count(*) FROM messages AS u WHERE u.thread_id = ? AND u.kind = 'text' AND u.seq > ? AND u.author <> ?)",
            m.thread_id,
            m.read_seq,
            m.user_id
          ),
          s
        }
      )
      |> Arca.Repo.all()
      |> case do
        [] ->
          {:error, :not_found}

        [{{archived_at, seat_archived_at}, read_seq, unread, _} | _] = rows ->
          {:ok,
           %{
             archived_at: archived_at,
             seat_archived_at: seat_archived_at,
             read_seq: read_seq,
             unread: unread,
             messages: for({_, _, _, %Message{} = row} <- rows, do: decode(row))
           }}
      end
    end)
  end

  def read_tail(%Prima.Actor{}, _thread_id, _user_id, _count), do: {:error, :cross_tenant}

  @doc """
  The thread's lines whose text holds `needle`, newest first, at most
  `limit` (at most `max_page/0`), for `user_id` while the thread is open
  and their seat in it active and not archived: the one comparison
  `Prima.TextMatch.match/2` makes, which the excerpt that shows a found
  line cuts it by, made here over the lines read a page at a time,
  newest first, as
  `Arca.ThreadStorage.search/3` scans an athanor's posts, so no character
  of `needle` is a pattern. Each page is one statement that reads the
  seat with the lines, so a removal, an archive or a close that committed
  first shows nothing more. `{:error, :not_found}` when the first page
  finds no such seat.
  """
  @spec search(Prima.Actor.t(), String.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, [row()]}
          | {:error, :not_found | :cross_tenant | :database_error | :instance_closed}
  def search(%Prima.Actor{scope: :platform} = actor, thread_id, user_id, needle, limit)
      when is_binary(thread_id) and is_binary(user_id) and is_binary(needle) and needle != "" and
             is_integer(limit) and limit > 0 do
    limit = min(limit, @max_page)

    Arca.Repo.Errors.on_file(actor, "Arca.SharedMessages.search", fn ->
      search_pages(thread_id, user_id, needle, limit, nil, [])
    end)
    |> decoded()
  end

  def search(%Prima.Actor{}, _thread_id, _user_id, _needle, _limit), do: {:error, :cross_tenant}

  @search_batch 200

  # One page of the lines older than `before`, newest first, joined to the
  # reader's open seat: no row at all is no such seat, and a row with no
  # line is a seat with nothing older.
  # arca:unscoped-ok a shared thread is no athanor's; its lines are read through the reader's own seat.
  # arca:db-raise-ok inside the caller's rescue.
  defp search_pages(thread_id, user_id, needle, limit, before, found) do
    line = dynamic([m, _t, s], s.thread_id == m.thread_id and s.kind == "text")
    line = if before, do: dynamic([_m, _t, s], ^line and s.seq < ^before), else: line

    rows =
      from(m in SharedThreadMember,
        join: t in Thread,
        on: t.id == m.thread_id and is_nil(t.archived_at),
        left_join: s in Message,
        on: ^line,
        where:
          m.thread_id == ^thread_id and m.user_id == ^user_id and m.status == "active" and
            is_nil(m.archived_at),
        order_by: [desc: s.seq],
        limit: ^@search_batch,
        select: s
      )
      |> Arca.Repo.all()

    lines = Enum.filter(rows, &match?(%Message{}, &1))

    hits =
      for line <- lines, Prima.TextMatch.match(line.content || "", needle) != nil, do: line

    found = found ++ hits

    cond do
      rows == [] and before == nil ->
        {:error, :not_found}

      length(found) >= limit ->
        {:ok, Enum.take(found, limit)}

      length(lines) == @search_batch ->
        search_pages(thread_id, user_id, needle, limit, List.last(lines).seq, found)

      true ->
        {:ok, found}
    end
  end

  defp fields(attrs) do
    author = attrs[:author]
    id = attrs[:id]
    client_id = attrs[:client_id]
    content = Map.get(attrs, :content, "")
    payload = attrs[:payload]

    encoded =
      case payload do
        nil -> {:ok, nil}
        %{} -> Jason.encode(payload)
        _other -> :error
      end

    errors =
      [
        {:author, Prima.PersonId.person?(author)},
        {:id, is_nil(id) or (is_binary(id) and String.starts_with?(id, "shm_"))},
        {:client_id, is_nil(client_id) or (is_binary(client_id) and client_id != "")},
        {:content, is_binary(content)},
        {:payload, match?({:ok, _}, encoded)}
      ]
      |> Enum.reject(&elem(&1, 1))
      |> Map.new(fn {field, _ok} -> {field, ["is required or malformed"]} end)

    if errors == %{} do
      {:ok, json} = encoded
      {:ok, %{id: id, author: author, content: content, payload: json, client_id: client_id}}
    else
      {:error, {:invalid, errors}}
    end
  end

  defp decoded({:ok, rows}) when is_list(rows), do: {:ok, Enum.map(rows, &decode/1)}
  defp decoded({:ok, %{} = row}), do: {:ok, decode(row)}
  defp decoded(error), do: error

  defp decode(%Message{} = row), do: row |> Arca.Data.project() |> decode()

  defp decode(%{payload: json} = row) do
    case Prima.Json.decode_stored(json, %{}) do
      {:ok, %{} = payload} -> %{row | payload: payload}
      _not_a_map -> %{row | payload: %{}}
    end
  end
end
