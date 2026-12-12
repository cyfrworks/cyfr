# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.FrameState do
  @moduledoc """
  A frame's state at every thread's scope: each key's current value, rows
  of `frame_state` (`Arca.Schemas.FrameState`).

  ## Scopes

  A scope is a workspace thread's id, the Daily shelf's
  `daily:<athanor_id>` (one across every day), a shared or pair
  thread's id, or a tincture's, `t:<athanor_id>:<canvas_key>`
  (`tincture_scope/3`): the tincture by publisher and name in its
  owner's athanor, the one state its owner's frames of no thread and
  every visit of a share of it put and read. An own thread's, the
  shelf's and a tincture's rows are the athanor's that owns them; a
  shared thread's hold no athanor.

  ## The head

  Key `""`, one a scope, holds its counter and, for a thread or the
  shelf, `sent_at`, when it last took a send. A put upserts the head
  first in its transaction, taking the scope's next revision, then reads
  the key's row and compares `base`; a stale put rolls back and takes no
  revision. The head only rises, so a revision never repeats in a scope,
  a key removed and written again among them. No read, answer or count
  names the head.

  ## The rule at commit

  Every put runs in one locking transaction that reads its writer's
  authority before it writes:

    * A frame's (`{:frame, credential_id}`): for a shared thread its lock
      first; then the frame's credential row, the actor's person's,
      `active`, `live` and before its deadline on the database's clock,
      bound to the scope (`"daily"` to the actor's shelf, else the
      thread's id); and the parent standing: an own workspace thread not
      deleted, or a shared thread not closed whose page digest is the
      credential's. Which canvas draws an own thread is held by the
      credential: each change of it revokes the frames it no longer
      draws (`Arca.ThreadStorage.name_workspace/4`, and a layout's
      publication in `Arca.Layouts`). At a tincture's scope the
      credential is bound to no thread and either names no share, so it
      is the owner's frame and the scope is its own tincture's in the
      actor's athanor, or names a share, so it is a visit: the scope is
      the share's tincture's in the share's athanor, and the share
      admits the credential's person now (`Arca.Shares.admits?/2`). A
      visit's rows are the share's athanor's, named from the share the
      credential row names, never from the actor or an argument.
    * Aqua's (`{:turn, turn_id, standing}`): the turn held at the fence
      `standing` carries, with its stamp standing under its `grant:` and
      `verify:` (`Arca.TurnStorage.standing_held!/3`, as a shared
      thread's page is placed), then its own thread's lock; the scope
      is that thread's (the shelf from a daily turn), or a shared thread
      the person sits in, open, read under its lock. Aqua's put is never
      a send.

  So a put admitted before a revoke, a close, a page replaced, a thread
  deleted, a turn ended or moved, a share revoked or narrowed or a
  visitor's seat ended, and committed after it, writes, stamps and
  publishes nothing. Aqua writes no tincture's state.

  ## The seat seam

  At a shared thread's scope a frame's put and refresh hold no seat:
  their statements (`shared/3`) are a listed exception of the seat rule,
  each run after the frame's credential row was read live and bound to
  the scope in the same transaction (under the thread's lock for a put),
  bounded to the scope's rows. Aqua's read and write there run after the
  person's seat was read under the thread's lock
  (`Arca.SharedThreadMembers.seated?/2`).

  ## A send

  A put with `send: true` at a thread's scope or the shelf is a send. In
  a shared thread it reads the thread's newest line's `seq` and the head
  revision before its write and marks every seat whose switch is on,
  the writer's own among them (`Arca.SharedThreadMembers.mark!/2`); in an own thread or on the shelf
  it writes one `canvas_send` record (`Prima.OutboxRecord.canvas_send/1`)
  unless one of the scope and person is pending. Every send stamps the
  head's `sent_at`. At a tincture's scope it is `:invalid_argument`.

  ## Its change

  A committed put announces one change after the outermost transaction
  commits (`Arca.Repo.after_commit/2`), `[:cyfr, :arca, :frame_state,
  :changed]`, which `Cyfr.TelemetryBridge` alone puts on the scope's
  row; a rolled-back put announces nothing.

  ## Its life

  A workspace thread's delete removes its scope (`forget!/2`); a shared
  thread is closed, never deleted, and keeps its state; an athanor's
  erase removes its rows (`Arca.TenantTables`) and leaves a shared
  thread's.
  """

  import Ecto.Query

  alias Arca.Repo
  alias Arca.Schemas.{FrameCredential, Message, Share, Thread}
  alias Arca.Schemas.FrameState, as: Row

  @event [:cyfr, :arca, :frame_state, :changed]
  @head ""
  @max_keys 256
  @max_value 3_072
  @key ~r/\A[A-Za-z0-9_.:\/-]{1,128}\z/
  @shelf "daily:"
  @tincture "t:"
  @consumer "crew_delivery"
  @record_kind "canvas_send"

  @doc """
  The scope of the tincture `publisher`/`name` in the actor's athanor,
  its owner's: `t:<athanor_id>:<canvas_key>` (`Prima.EntryRef.canvas_key/2`).
  A key names no version, so a new version keeps the state. A visit's is
  its share's owner's, so the caller passes the owner's actor.
  """
  @spec tincture_scope(Prima.Actor.t(), String.t(), String.t()) :: String.t()
  def tincture_scope(%Prima.Actor{athanor_id: athanor_id}, publisher, name)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(publisher) and
             is_binary(name),
      do: scope_in(athanor_id, publisher, name)

  @typedoc """
  Who writes: a frame by its credential row, or Aqua's turn under its
  standing, the fence and the stamp's check (`fence:`, `grant:`,
  `verify:`).
  """
  @type writer :: {:frame, String.t()} | {:turn, String.t(), map()}

  @typedoc "Who reads: a frame by its credential row, a person by their seat, or the athanor."
  @type reader :: {:frame, String.t()} | {:seat, String.t()} | :athanor

  @typedoc "What a read selects: the head alone, one key, or every key."
  @type selection :: :head | {:key, String.t()} | :all

  @typedoc "One key as a read answers it."
  @type item :: %{
          key: String.t(),
          value: term(),
          revision: pos_integer(),
          by: String.t() | nil,
          by_kind: String.t(),
          at: DateTime.t()
        }

  @typedoc "Why a put wrote nothing."
  @type refusal ::
          {:stale, non_neg_integer(), term()}
          | :full
          | :too_big
          | {:invalid_argument, String.t()}
          | :not_found
          | :archived

  @doc "The change a committed put announces."
  @spec event() :: [atom()]
  def event, do: @event

  @doc """
  Put `value` under `key` at `scope`, over `base`, the key's revision the
  writer read (0 for none), by `writer`.

  A `nil` value removes the key. Answers the revision the put took, or:
  `{:stale, revision, value}` when the key stands at another revision
  (`{:stale, 0, nil}` for a key absent at commit; a create on `base` 0
  lands whenever the key is absent); `:full` for a new key past the
  scope's 256; `:too_big` for a value whose compact JSON passes 3,072
  bytes; `{:invalid_argument, words}` for a key outside 1 to 128 bytes of
  `[A-Za-z0-9_.:/-]` (the head's `""` among them), a base that is no
  whole number, a send at a tincture's scope or from Aqua; `:not_found`
  when the writer's authority does not stand at the scope; `:archived`
  for a closed shared thread. Each refusal writes nothing.
  """
  @spec put(Prima.Actor.t(), writer(), String.t(), map()) ::
          {:ok, %{revision: pos_integer()}}
          | {:error, refusal() | :no_athanor | :database_error | :instance_closed}
  def put(%Prima.Actor{athanor_id: athanor_id} = actor, writer, scope, %{} = attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(scope) do
    with {:ok, put} <- checked(writer, scope, attrs) do
      Repo.Errors.on_file(actor, "Arca.FrameState.put", fn ->
        Repo.locking_transaction(fn -> put!(actor, writer, scope, put) end)
      end)
      |> case do
        # A turn ended or moved holds no authority at the scope.
        {:error, reason} when reason in [:superseded, :not_open] -> {:error, :not_found}
        other -> other
      end
    end
  end

  def put(%Prima.Actor{}, _writer, _scope, _attrs), do: {:error, :no_athanor}

  @doc """
  Read `scope`'s state as `reader` may: the head's revision and
  `sent_at` (0 and nil for a scope never written), and the keys
  `selection` names, newest first: none for `:head`, whose one statement
  selects no value; the one key for `{:key, key}`; every key for `:all`.

  A frame reads its credential's scope while its authority stands as a
  put's does; a person reads a shared thread they sit in, open, by a
  seat that names the actor's own person; the athanor reads its own
  scopes. Anything else, a closed shared thread
  among them, is `:not_found`.
  """
  @spec read(Prima.Actor.t(), reader(), String.t(), selection()) ::
          {:ok, %{revision: non_neg_integer(), sent_at: DateTime.t() | nil, items: [item()]}}
          | {:error, :not_found | :no_athanor | :database_error | :instance_closed}
  def read(%Prima.Actor{athanor_id: athanor_id} = actor, reader, scope, selection)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(scope) do
    Repo.Errors.on_file(actor, "Arca.FrameState.read", fn ->
      Repo.read_transaction(fn -> Repo.committed(read!(actor, reader, scope, selection)) end)
    end)
    |> case do
      {:error, reason} when reason in [:archived, :not_found] -> {:error, :not_found}
      other -> other
    end
  end

  def read(%Prima.Actor{}, _reader, _scope, _selection), do: {:error, :no_athanor}

  @doc """
  Stamp `scope`'s head `sent_at`, making the head if it is absent, in the
  caller's transaction: a card's send in a shared thread, under its
  lock. The scope is a shared thread's when one stands by that id, else
  the actor's athanor's.
  """
  @spec sent!(Prima.Actor.t(), String.t()) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def sent!(%Prima.Actor{} = actor, scope) when is_binary(scope) do
    Repo.Errors.bound!(actor)

    owner =
      case Arca.SharedThreads.lock!(scope) do
        %Thread{} -> nil
        nil -> athanor!(actor)
      end

    at(owner, :stamp, scope, Arca.ServerMetaStorage.now!())
  end

  @doc false
  # Remove the scopes of the actor's threads `ids`, in the caller's
  # transaction: a workspace thread's delete (`Arca.ThreadStorage`).
  @spec forget!(Prima.Actor.t(), [String.t()]) :: :ok
  # arca:db-raise-ok inside the caller's transaction
  def forget!(%Prima.Actor{athanor_id: athanor_id} = actor, ids)
      when is_binary(athanor_id) and athanor_id != "" and is_list(ids) do
    Repo.Errors.bound!(actor)

    {_count, _} =
      Repo.delete_all(from(s in Row, where: s.athanor_id == ^athanor_id and s.scope in ^ids))

    :ok
  end

  # ---- the put ---------------------------------------------------------------

  # The put's arguments held to the grammar before any statement.
  defp checked(writer, scope, attrs) do
    key = Map.get(attrs, :key)
    base = Map.get(attrs, :base)
    send = Map.get(attrs, :send, false)

    cond do
      not (is_binary(key) and Regex.match?(@key, key)) ->
        invalid("a key is 1 to 128 bytes of letters, digits and _ . : / -")

      not (is_integer(base) and base >= 0) ->
        invalid("base is the key's revision the page read, a whole number")

      not is_boolean(send) ->
        invalid("send is true or false")

      send and match?({:turn, _, _}, writer) ->
        invalid("Aqua's put is never a send")

      send and String.starts_with?(scope, @tincture) ->
        invalid("a tincture's state takes no send")

      true ->
        with {:ok, json} <- encoded(Map.get(attrs, :value)),
             do:
               {:ok,
                %{key: key, value: Map.get(attrs, :value), json: json, base: base, send: send}}
    end
  end

  defp invalid(words), do: {:error, {:invalid_argument, words}}

  defp encoded(nil), do: {:ok, nil}

  defp encoded(value) do
    case Prima.Json.encode(value) do
      {:ok, json} when byte_size(json) <= @max_value -> {:ok, json}
      {:ok, _json} -> {:error, :too_big}
      {:error, :unencodable} -> invalid("a value is JSON")
    end
  end

  # arca:db-raise-ok inside the caller's transaction
  defp put!(actor, writer, scope, put) do
    place = writing!(actor, writer, scope)
    now = Arca.ServerMetaStorage.now!()
    revision = at(place.owner, :next, scope, now)
    current = at(place.owner, :row, scope, put.key)

    stood!(current, put.base)

    if is_nil(current) and not is_nil(put.value) and
         at(place.owner, :count, scope, nil) >= @max_keys,
       do: Repo.rollback(:full)

    if is_nil(put.value) do
      at(place.owner, :remove, scope, put.key)
    else
      at(place.owner, :write, scope, %{
        scope: scope,
        key: put.key,
        athanor_id: place.owner,
        value: put.json,
        revision: revision,
        by: place.by,
        by_kind: place.by_kind,
        updated_at: now
      })
    end

    if put.send, do: send!(actor, place, scope, revision - 1, now)

    change = %{
      instance: actor.instance,
      athanor_id: place.owner,
      scope: scope,
      key: put.key,
      kind: if(is_nil(put.value), do: :removed, else: :set),
      value: put.value,
      revision: revision,
      by: place.by,
      by_kind: place.by_kind,
      at: now
    }

    Repo.after_commit({@event, scope, put.key, revision}, fn -> announce(change) end)

    %{revision: revision}
  end

  # The key's revision the writer read is the one it stands at; an absent
  # key stands at none, so a create on base 0 always lands.
  # arca:db-raise-ok inside the caller's transaction
  defp stood!(nil, 0), do: :ok
  defp stood!(nil, _base), do: Repo.rollback({:stale, 0, nil})
  defp stood!(%{revision: base}, base), do: :ok

  defp stood!(%{revision: revision, value: json}, _base),
    do: Repo.rollback({:stale, revision, decoded(json)})

  # A shared thread's send marks every seat whose switch is on; an own
  # thread's or the shelf's writes one record a scope and person while
  # one is pending. Each stamps the head's sent_at.
  # arca:db-raise-ok inside the caller's transaction
  defp send!(_actor, %{kind: :shared}, scope, before, now) do
    seq = at(nil, :seq, scope, nil)
    :ok = Arca.SharedThreadMembers.mark!(scope, %{seq: seq, revision: before})
    at(nil, :stamp, scope, now)
  end

  defp send!(actor, %{owner: athanor_id, by: by}, scope, before, now) do
    source_id = scope <> ":" <> by

    pending =
      case Arca.Outbox.pending(actor, @consumer, @record_kind) do
        {:ok, records} -> Enum.any?(records, &(&1.source_id == source_id))
        {:error, reason} -> Repo.rollback(reason)
      end

    unless pending do
      :ok =
        Arca.Outbox.put!(
          actor,
          Prima.OutboxRecord.canvas_send(%{
            athanor_id: athanor_id,
            scope: scope,
            person_id: by,
            origin: :interactive,
            revision: before
          })
        )
    end

    at(athanor_id, :stamp, scope, now)
  end

  defp announce(change), do: :telemetry.execute(@event, %{count: 1}, change)

  # ---- the writer's authority ------------------------------------------------

  # The scope the writer may write, read under its locks: who owns its
  # rows (nil for a shared thread), who writes, and which kind it is.
  # arca:db-raise-ok inside the caller's transaction
  defp writing!(actor, {:frame, credential_id}, scope) when is_binary(credential_id) do
    {kind, thread} = place!(actor, scope)
    credential = credential!(actor, credential_id)
    owner = framed!(actor, kind, thread, scope, credential)
    %{kind: kind, owner: owner, by: credential.user_id, by_kind: "person"}
  end

  defp writing!(actor, {:turn, turn_id, %{fence: fence} = standing}, scope)
       when is_binary(turn_id) and is_integer(fence) do
    turn = Arca.TurnStorage.standing_held!(actor, turn_id, standing)

    home =
      case Arca.ThreadStorage.lock_threads!(actor, [turn.thread_id]) do
        [%Thread{} = home] -> home
        [] -> Repo.rollback(:not_found)
      end

    {kind, owner} =
      cond do
        home.kind == "daily" and scope == @shelf <> actor.athanor_id -> {:shelf, actor.athanor_id}
        home.kind == "workspace" and scope == home.id -> {:own, actor.athanor_id}
        true -> {seated!(actor, scope), nil}
      end

    %{kind: kind, owner: owner, by: actor.user_id, by_kind: "agent"}
  end

  defp writing!(_actor, _writer, _scope), do: Repo.rollback(:not_found)

  # Aqua at a shared thread: the person's seat, read under the thread's
  # lock, in an open thread.
  # arca:db-raise-ok inside the caller's transaction
  defp seated!(actor, scope) do
    case Arca.SharedThreads.lock!(scope) do
      %Thread{} = thread ->
        unless is_binary(actor.user_id) and Arca.SharedThreadMembers.seated?(scope, actor.user_id),
          do: Repo.rollback(:not_found)

        if thread.archived_at, do: Repo.rollback(:archived)
        :shared

      nil ->
        Repo.rollback(:not_found)
    end
  end

  # Which place a scope names, its thread held: the actor's shelf, a
  # tincture's scope, whose owner the frame's credential row decides, a
  # shared thread (its lock taken first), or the actor's own workspace
  # thread. A daily thread's id and anything else are not found.
  # arca:db-raise-ok inside the caller's transaction
  defp place!(actor, @shelf <> athanor_id) do
    if athanor_id == actor.athanor_id, do: {:shelf, nil}, else: Repo.rollback(:not_found)
  end

  defp place!(_actor, @tincture <> _rest), do: {:tincture, nil}

  defp place!(actor, scope) do
    case Arca.SharedThreads.lock!(scope) do
      %Thread{} = thread ->
        {:shared, thread}

      nil ->
        case Arca.ThreadStorage.lock_threads!(actor, [scope]) do
          [%Thread{kind: "workspace"} = thread] -> {:own, thread}
          _none -> Repo.rollback(:not_found)
        end
    end
  end

  # The frame's credential row in the actor's athanor, the actor's
  # person's, live as `Sanctum.TinctureAuth.frame_binding/2` reads it.
  # arca:db-raise-ok inside the caller's transaction
  defp credential!(%Prima.Actor{athanor_id: athanor_id, user_id: user_id}, id) do
    now = Arca.ServerMetaStorage.now!()

    row =
      if is_binary(user_id),
        do:
          Repo.one(
            from(f in FrameCredential,
              where: f.athanor_id == ^athanor_id and f.id == ^id and f.user_id == ^user_id
            )
          )

    case row do
      %FrameCredential{state: "active", purpose: "live", deadline: deadline} = row ->
        if DateTime.compare(deadline, now) == :gt, do: row, else: Repo.rollback(:not_found)

      _other ->
        Repo.rollback(:not_found)
    end
  end

  # The credential bound to the scope, and its parent standing: answers
  # whose rows the scope's are, nil for a shared thread's.
  # arca:db-raise-ok inside the caller's transaction
  defp framed!(actor, :shelf, nil, _scope, %FrameCredential{thread: "daily"}),
    do: actor.athanor_id

  defp framed!(actor, :own, %Thread{id: id}, id, %FrameCredential{thread: id}),
    do: actor.athanor_id

  defp framed!(_actor, :shared, %Thread{id: id} = thread, id, %FrameCredential{thread: id} = row) do
    cond do
      thread.archived_at -> Repo.rollback(:archived)
      thread.page_digest != row.version_digest -> Repo.rollback(:not_found)
      true -> nil
    end
  end

  # The owner's frame of no thread: its own tincture, in its athanor.
  defp framed!(
         actor,
         :tincture,
         nil,
         scope,
         %FrameCredential{thread: nil, share_id: nil} = row
       ) do
    if scope == tincture_scope(actor, row.publisher, row.name),
      do: actor.athanor_id,
      else: Repo.rollback(:not_found)
  end

  # A visit's frame: the share its row names, its tincture's scope in the
  # share's athanor, and the share admitting the row's person now.
  defp framed!(
         _actor,
         :tincture,
         nil,
         scope,
         %FrameCredential{thread: nil, share_id: share_id, user_id: user_id}
       )
       when is_binary(share_id) do
    case visited(share_id) do
      %{athanor_id: owner, publisher: publisher, name: name}
      when is_binary(publisher) and is_binary(name) ->
        if scope == scope_in(owner, publisher, name) and
             Arca.Shares.admits?(share_id, user_id),
           do: owner,
           else: Repo.rollback(:not_found)

      _absent_or_a_key ->
        Repo.rollback(:not_found)
    end
  end

  defp framed!(_actor, _kind, _thread, _scope, _credential), do: Repo.rollback(:not_found)

  # The one spelling of a tincture's scope (`tincture_scope/3`): for a
  # visit, the athanor is the share's, read from its row.
  defp scope_in(athanor_id, publisher, name),
    do: @tincture <> athanor_id <> ":" <> Prima.EntryRef.canvas_key(publisher, name)

  # The tincture a visit's share names and the athanor it is in, by the
  # share's id the visitor's credential row holds.
  # arca:unscoped-ok a visit's share is another athanor's, read by the id its visitor's frame credential row names, after that row was read in the actor's athanor; its athanor names the rows the visit reads and writes.
  # arca:db-raise-ok inside the caller's transaction
  defp visited(share_id) do
    Repo.one(
      from(s in Share,
        where: s.id == ^share_id,
        select: %{athanor_id: s.athanor_id, publisher: s.publisher, name: s.name}
      )
    )
  end

  # ---- the read --------------------------------------------------------------

  # arca:db-raise-ok inside the caller's transaction
  defp read!(actor, reader, scope, selection) do
    with {:ok, owner} <- reading(actor, reader, scope),
         {:ok, only} <- selected(selection) do
      head = at(owner, :head, scope, nil)

      items =
        if only == :none,
          do: [],
          else: owner |> at(:items, scope, only) |> Enum.map(&item/1)

      {:ok,
       %{
         revision: if(head, do: head.revision, else: 0),
         sent_at: head && head.sent_at,
         items: items
       }}
    end
  end

  defp selected(:head), do: {:ok, :none}
  defp selected(:all), do: {:ok, nil}
  defp selected({:key, key}) when is_binary(key) and key != @head, do: {:ok, key}
  defp selected(_other), do: {:error, :not_found}

  # Whose rows the reader may read at the scope: nil for a shared
  # thread's, a visit's share's athanor for a visit, else the actor's.
  # arca:db-raise-ok inside the caller's transaction
  defp reading(actor, {:frame, credential_id}, scope) when is_binary(credential_id) do
    {kind, thread} = place!(actor, scope)
    {:ok, framed!(actor, kind, thread, scope, credential!(actor, credential_id))}
  end

  # A seat is the actor's own person's: an id naming anyone else reads
  # nothing.
  defp reading(%Prima.Actor{user_id: user_id}, {:seat, user_id}, scope)
       when is_binary(user_id) do
    case Arca.SharedThreads.lock!(scope) do
      %Thread{archived_at: nil} ->
        if Arca.SharedThreadMembers.seated?(scope, user_id),
          do: {:ok, nil},
          else: {:error, :not_found}

      _closed_or_none ->
        {:error, :not_found}
    end
  end

  defp reading(actor, :athanor, _scope), do: {:ok, actor.athanor_id}
  defp reading(_actor, _reader, _scope), do: {:error, :not_found}

  defp item(%Row{} = row) do
    %{
      key: row.key,
      value: decoded(row.value),
      revision: row.revision,
      by: row.by,
      by_kind: row.by_kind,
      at: row.updated_at
    }
  end

  defp decoded(nil), do: nil

  defp decoded(json) do
    case Prima.Json.decode(json) do
      {:ok, value} -> value
      {:error, _} -> nil
    end
  end

  defp athanor!(%Prima.Actor{athanor_id: athanor_id})
       when is_binary(athanor_id) and athanor_id != "",
       do: athanor_id

  defp athanor!(%Prima.Actor{}), do: Arca.QueryHelpers.no_athanor!("Arca.FrameState.sent!/2")

  # ---- the statements --------------------------------------------------------

  # Every statement over a scope's rows, by whose rows they are: a shared
  # thread's (nil) or an athanor's.
  defp at(nil, op, scope, arg), do: shared(op, scope, arg)
  defp at(athanor_id, op, scope, arg), do: own(op, athanor_id, scope, arg)

  # An athanor's scope: every statement names its athanor.
  # arca:db-raise-ok inside the caller's transaction
  defp own(op, athanor_id, scope, arg) do
    case op do
      :next ->
        %Row{scope: scope, key: @head, athanor_id: athanor_id, revision: 1, updated_at: arg}
        |> Repo.insert!(
          on_conflict: [inc: [revision: 1], set: [updated_at: arg]],
          conflict_target: [:scope, :key],
          returning: [:revision]
        )
        |> Map.fetch!(:revision)

      :stamp ->
        %Row{
          scope: scope,
          key: @head,
          athanor_id: athanor_id,
          revision: 0,
          sent_at: arg,
          updated_at: arg
        }
        |> Repo.insert!(on_conflict: [set: [sent_at: arg]], conflict_target: [:scope, :key])

        :ok

      :row ->
        Repo.one(
          from(s in Row,
            where: s.athanor_id == ^athanor_id and s.scope == ^scope and s.key == ^arg
          )
        )

      :count ->
        Repo.aggregate(
          from(s in Row,
            where: s.athanor_id == ^athanor_id and s.scope == ^scope and s.key != ^@head
          ),
          :count
        )

      :write ->
        Row
        |> struct(%{arg | athanor_id: athanor_id})
        |> Repo.insert!(
          on_conflict: {:replace, [:value, :revision, :by, :by_kind, :updated_at]},
          conflict_target: [:scope, :key]
        )

        :ok

      :remove ->
        {_count, _} =
          Repo.delete_all(
            from(s in Row,
              where: s.athanor_id == ^athanor_id and s.scope == ^scope and s.key == ^arg
            )
          )

        :ok

      :head ->
        Repo.one(
          from(s in Row,
            where: s.athanor_id == ^athanor_id and s.scope == ^scope and s.key == ^@head,
            select: %{revision: s.revision, sent_at: s.sent_at}
          )
        )

      :items ->
        from(s in Row,
          where: s.athanor_id == ^athanor_id and s.scope == ^scope and s.key != ^@head,
          order_by: [desc: s.revision]
        )
        |> only(arg)
        |> Repo.all()
    end
  end

  # A shared thread's scope, whose rows hold no athanor: the seat rule's
  # listed exception, each run after the writer's or reader's authority
  # was read in the same transaction (the frame's credential row live and
  # bound to the scope, under the thread's lock for a put, or the
  # person's seat under the thread's lock), bounded to the scope's rows;
  # and the thread's newest line, which a send's marks open at.
  # arca:unscoped-ok a shared thread is no athanor's; its rows are read by their scope after the frame's credential or the person's seat.
  # arca:db-raise-ok inside the caller's transaction
  defp shared(op, scope, arg) do
    case op do
      :next ->
        %Row{scope: scope, key: @head, revision: 1, updated_at: arg}
        |> Repo.insert!(
          on_conflict: [inc: [revision: 1], set: [updated_at: arg]],
          conflict_target: [:scope, :key],
          returning: [:revision]
        )
        |> Map.fetch!(:revision)

      :stamp ->
        %Row{scope: scope, key: @head, revision: 0, sent_at: arg, updated_at: arg}
        |> Repo.insert!(on_conflict: [set: [sent_at: arg]], conflict_target: [:scope, :key])

        :ok

      :row ->
        Repo.one(
          from(s in Row, where: is_nil(s.athanor_id) and s.scope == ^scope and s.key == ^arg)
        )

      :count ->
        Repo.aggregate(
          from(s in Row, where: is_nil(s.athanor_id) and s.scope == ^scope and s.key != ^@head),
          :count
        )

      :write ->
        Row
        |> struct(%{arg | athanor_id: nil})
        |> Repo.insert!(
          on_conflict: {:replace, [:value, :revision, :by, :by_kind, :updated_at]},
          conflict_target: [:scope, :key]
        )

        :ok

      :remove ->
        {_count, _} =
          Repo.delete_all(
            from(s in Row, where: is_nil(s.athanor_id) and s.scope == ^scope and s.key == ^arg)
          )

        :ok

      :head ->
        Repo.one(
          from(s in Row,
            where: is_nil(s.athanor_id) and s.scope == ^scope and s.key == ^@head,
            select: %{revision: s.revision, sent_at: s.sent_at}
          )
        )

      :items ->
        from(s in Row,
          where: is_nil(s.athanor_id) and s.scope == ^scope and s.key != ^@head,
          order_by: [desc: s.revision]
        )
        |> only(arg)
        |> Repo.all()

      :seq ->
        Repo.one(
          from(m in Message,
            where: is_nil(m.athanor_id) and m.thread_id == ^scope,
            select: coalesce(max(m.seq), 0)
          )
        )
    end
  end

  defp only(query, nil), do: query
  defp only(query, key), do: from(s in query, where: s.key == ^key)
end
