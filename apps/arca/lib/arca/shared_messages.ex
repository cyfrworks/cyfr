# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SharedMessages do
  @moduledoc """
  The messages of a shared thread (`Arca.Schemas.SharedMessage`): what
  its people say, in `seq` order, dense from 1. Each carries its author,
  its text and a payload map, stored as JSON: the attachments' refs and
  the provenance of a line said aloud. Who may post and read is
  `Sanctum.SharedThreads`'.

  ## The first argument

  Every function matches `scope: :platform` and refuses any other actor
  with `{:error, :cross_tenant}`: a shared thread is no athanor's.

  ## Appending

  `append/3` runs under this server's slot (`Arca.Repo.owned/3`;
  `:not_owner` once another opening holds it), locks the thread's row
  first, as every write to a thread's people does
  (`Arca.SharedThreadMembers`), and then reads the thread active and its
  author seated (`:not_member` otherwise), so a removal or an archive that
  committed first refuses the message, and one that starts later waits
  for it. It takes the next `seq` after the thread's last; the baseline's
  unique `(thread_id, seq)` index backs the lock, so an insert that finds
  its `seq` taken reads the last again and takes the one after.

  A row crosses as a plain map (`Arca.Data`), its payload decoded. A
  refusal is `:not_found`, `:archived`, `:not_member`,
  `{:invalid, %{field => [message]}}`,
  `:cross_tenant`, `:not_owner`, `:database_error` or `:instance_closed`.
  """

  import Ecto.Query

  alias Arca.Schemas.{SharedMessage, SharedThread, SharedThreadMember}

  @typedoc "A message, as a plain map with its payload decoded."
  @type row :: map()

  @max_page 500

  @doc "The ceiling on one page of messages, which is also its default."
  @spec max_page() :: pos_integer()
  def max_page, do: @max_page

  @doc """
  Append a message to the thread: `attrs` names its `:author`, a person,
  and optionally its `:id` (a `shm_` id the caller drew, under which its
  attachments are already stored; drawn here otherwise), its `:content`
  (default `""`) and `:payload`, a map.
  """
  @spec append(Prima.Actor.t(), String.t(), map()) ::
          {:ok, row()}
          | {:error, :not_found | :archived | :not_member | {:invalid, map()}}
          | {:error, :cross_tenant | :not_owner | :database_error | :instance_closed}
  def append(%Prima.Actor{scope: :platform} = actor, thread_id, attrs)
      when is_binary(thread_id) and is_map(attrs) do
    with {:ok, fields} <- fields(attrs) do
      Arca.Repo.owned(actor.instance, "Arca.SharedMessages.append", fn ->
        case Arca.SharedThreads.lock!(thread_id) do
          nil -> {:error, :not_found}
          %SharedThread{status: "archived"} -> {:error, :archived}
          %SharedThread{} -> seated_write(thread_id, fields)
        end
      end)
      |> decoded()
    end
  end

  def append(%Prima.Actor{}, _thread_id, _attrs), do: {:error, :cross_tenant}

  # The author is seated in the thread, read under its lock.
  defp seated_write(thread_id, fields) do
    if Arca.SharedThreadMembers.seated?(thread_id, fields.author),
      do: write(thread_id, fields, Arca.ServerMetaStorage.now!()),
      else: {:error, :not_member}
  end

  # arca:unscoped-ok a shared thread is no athanor's; its message is written by its id.
  defp write(thread_id, fields, now) do
    {id, fields} = Map.pop(fields, :id)
    id = id || Prima.UUID7.generate_id("shm")
    last = from(m in SharedMessage, where: m.thread_id == ^thread_id, select: max(m.seq))
    row = Map.merge(fields, %{id: id, thread_id: thread_id, inserted_at: now})

    case Arca.Repo.insert_all(SharedMessage, [Map.put(row, :seq, (Arca.Repo.one(last) || 0) + 1)],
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
           from(t in SharedThread, where: t.id == ^thread_id and t.status == "active"),
           set: [last_message_at: now]
         ) do
      {1, _} -> {:ok, Arca.Repo.get!(SharedMessage, id)}
      {0, _} -> {:error, :archived}
    end
  end

  @doc "The message `message_id` of the thread `thread_id`, its payload decoded."
  @spec get(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok a shared thread is no athanor's; a message is read by its thread and id.
  def get(%Prima.Actor{scope: :platform} = actor, thread_id, message_id)
      when is_binary(thread_id) and is_binary(message_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedMessages.get", fn ->
      case Arca.Repo.get_by(SharedMessage, id: message_id, thread_id: thread_id) do
        nil -> {:error, :not_found}
        message -> {:ok, message}
      end
    end)
    |> decoded()
  end

  def get(%Prima.Actor{}, _thread_id, _message_id), do: {:error, :cross_tenant}

  @doc """
  The thread's messages, oldest first: those after `after_seq:` (default
  0), at most `limit:` of them (default and ceiling `max_page/0`).
  """
  @spec list(Prima.Actor.t(), String.t(), keyword()) ::
          {:ok, [row()]} | {:error, :cross_tenant | :database_error | :instance_closed}
  def list(actor, thread_id, opts \\ [])

  # arca:unscoped-ok a shared thread is no athanor's; its messages are read by its id.
  def list(%Prima.Actor{scope: :platform} = actor, thread_id, opts)
      when is_binary(thread_id) and is_list(opts) do
    opts = Keyword.validate!(opts, after_seq: 0, limit: @max_page)
    after_seq = Keyword.fetch!(opts, :after_seq)
    limit = opts |> Keyword.fetch!(:limit) |> min(@max_page)

    Arca.Repo.Errors.on_file(actor, "Arca.SharedMessages.list", fn ->
      {:ok,
       Arca.Repo.all(
         from(m in SharedMessage,
           where: m.thread_id == ^thread_id and m.seq > ^after_seq,
           order_by: [asc: m.seq],
           limit: ^limit
         )
       )}
    end)
    |> decoded()
  end

  def list(%Prima.Actor{}, _thread_id, _opts), do: {:error, :cross_tenant}

  @doc """
  The thread's newest `count` messages, oldest first: its tail, however
  long the thread, at most `max_page/0`.
  """
  @spec latest(Prima.Actor.t(), String.t(), pos_integer()) ::
          {:ok, [row()]} | {:error, :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok a shared thread is no athanor's; its newest messages are read by its id.
  def latest(%Prima.Actor{scope: :platform} = actor, thread_id, count)
      when is_binary(thread_id) and is_integer(count) and count > 0 do
    count = min(count, @max_page)

    Arca.Repo.Errors.on_file(actor, "Arca.SharedMessages.latest", fn ->
      {:ok,
       from(m in SharedMessage,
         where: m.thread_id == ^thread_id,
         order_by: [desc: m.seq],
         limit: ^count
       )
       |> Arca.Repo.all()
       |> Enum.reverse()}
    end)
    |> decoded()
  end

  def latest(%Prima.Actor{}, _thread_id, _count), do: {:error, :cross_tenant}

  @doc """
  What `user_id` reads of the thread from their seat in it, in one
  statement: the thread's status, their read mark, how many of the
  thread's messages someone else wrote past that mark, and the thread's
  newest `count` messages, oldest first, at most `max_page/0`. Being one
  statement, it reads one snapshot on either database, so the mark, the
  count and the messages agree whatever is written meanwhile. The newest
  messages are those past the thread's last `seq` less `count`, since
  `seq` is dense. `{:error, :not_found}` when the person holds no active
  seat in the thread.
  """
  @spec read_tail(Prima.Actor.t(), String.t(), String.t(), pos_integer()) ::
          {:ok,
           %{
             status: String.t(),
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
        join: t in SharedThread,
        on: t.id == m.thread_id,
        left_join: s in SharedMessage,
        on:
          s.thread_id == m.thread_id and
            s.seq >
              fragment(
                "(SELECT coalesce(max(x.seq), 0) FROM shared_messages AS x WHERE x.thread_id = ?) - ?",
                m.thread_id,
                ^count
              ),
        where: m.thread_id == ^thread_id and m.user_id == ^user_id and m.status == "active",
        order_by: [asc: s.seq],
        select: {
          t.status,
          m.read_seq,
          fragment(
            "(SELECT count(*) FROM shared_messages AS u WHERE u.thread_id = ? AND u.seq > ? AND u.author <> ?)",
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

        [{status, read_seq, unread, _} | _] = rows ->
          {:ok,
           %{
             status: status,
             read_seq: read_seq,
             unread: unread,
             messages: for({_, _, _, %SharedMessage{} = row} <- rows, do: decode(row))
           }}
      end
    end)
  end

  def read_tail(%Prima.Actor{}, _thread_id, _user_id, _count), do: {:error, :cross_tenant}

  defp fields(attrs) do
    author = attrs[:author]
    id = attrs[:id]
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
        {:content, is_binary(content)},
        {:payload, match?({:ok, _}, encoded)}
      ]
      |> Enum.reject(&elem(&1, 1))
      |> Map.new(fn {field, _ok} -> {field, ["is required or malformed"]} end)

    if errors == %{} do
      {:ok, json} = encoded
      {:ok, %{id: id, author: author, content: content, payload: json}}
    else
      {:error, {:invalid, errors}}
    end
  end

  defp decoded({:ok, rows}) when is_list(rows), do: {:ok, Enum.map(rows, &decode/1)}
  defp decoded({:ok, %{} = row}), do: {:ok, decode(row)}
  defp decoded(error), do: error

  defp decode(%SharedMessage{} = row), do: row |> Arca.Data.project() |> decode()

  defp decode(%{payload: json} = row) do
    case Prima.Json.decode_stored(json, %{}) do
      {:ok, %{} = payload} -> %{row | payload: payload}
      _not_a_map -> %{row | payload: %{}}
    end
  end
end
