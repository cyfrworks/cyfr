# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.GuestStorage do
  @moduledoc """
  A running reagent's storage operations, in its athanor, under the
  storage its consent edge grants: the checks and the store calls behind
  the `storage` host call (`Opus.Host.Storage`). A runner turns its
  guest's `cyfr:host/storage` call into an operation and its arguments
  and hands the answer back to the guest; every decision about
  what the operation may reach is taken here.

  ## Operations

  | Operation | Arguments | Answer members |
  |---|---|---|
  | `:read` | `path` | `path`, `content` (base64), `size`, `encoding` |
  | `:write` | `path`, `content` (base64) | `path`, `written`, `size` |
  | `:append` | `path`, `content` (base64) | `path`, `appended`, `size` |
  | `:list` | `path` | `path`, `files` (directories end in `/`) |
  | `:delete` | `path` | `path`, `deleted` (false when no file was there) |
  | `:exists` | `path` | `path`, `exists` |

  ## Checks, in order

    1. The context names an athanor (`Arca.Storage.athanor_ready?/1`).
    2. The edge's `storage.actions` name the operation (case-insensitive).
    3. The path starts with a guest scope (`Arca.Storage.valid_guest_path?/1`:
       `data/` or `entries/`, or `""` for the scope listing).
    4. A write, append or delete names a file inside a scope; inside an
       overlaid scope it lands inside a unit (`Arca.Storage.locate/1`), and
       under an entry's publisher (`Prima.EntryPath.publisher/1`) only
       `local/` (`Prima.EntryNamespace.require_local_guest_write/1`).
    5. The path is relative, with no traversal (`Prima.PathSafety`).
    6. The edge's `storage.paths` allow the path
       (`Prima.EntryPath.path_granted?/2`): `"*"` allows every path,
       an entry ending in `/` a prefix and its bare directory, anything
       else that exact path. An empty list, a nil storage group and a nil
       edge allow nothing.
    7. A write or append's decoded content is within the node's
       `max_request_size`.
    8. For a public profile, a write or append keeps its scope within the
       public quota (`config :cyfr, :public_storage_quota`); usage that
       cannot be read refuses the write as `storage_unavailable`.
    9. A write or append that adds a file finds its scope under 100,000
       files; a count that cannot be read refuses the write as
       `storage_unavailable`.

  The quota and the ceiling read what the scope visibly holds
  (`Arca.Usage.scope_usage/2`) and admit the visible delta: an append its
  suffix, a write its bytes less those of the file it replaces. Only a
  write or append that adds a visible file counts against a file limit,
  so a file at the limit can still be replaced or extended. Both read and
  then write without a lock, as the athanor byte cap does
  (`Sanctum.Tenancy.Caps`): writes in flight at once each read the same
  usage and can together pass the quota or the ceiling. Once they have
  landed the usage reads them, so the next write is refused, unless a
  usage walk that overlapped them cached what it read before they landed
  (`Arca.Usage`).

  ## Guest objects

  A path under `data/` is a guest object (`Arca.ObjectRevisions`). A
  write's store call takes the generation its intent marked and stores at
  that generation's key; the write becomes visible at its settlement, and
  a read sees only a settled generation. A read is answered through the
  hold as well, which joins the read threads of the object's settled
  generation into the run before its bytes are handed over, so a run that
  reads what an earlier run wrote holds the threads that run read. A
  write a delete fenced is `storage_conflict` and wrote nothing.

  A read or listing answers at most the node's `max_response_size` bytes,
  and no more than its answer carries back to the runner: the answer's
  text, as the host call answers it (`Prima.WorkerWire.ok/1`), is held to
  `Prima.HostAPI.max_answer_text_bytes/0`, the bound every host answer's
  text has on its way. A read past that room, about 2.8 MiB of content at
  the default bounds, is refused here as `response_too_large`, whatever
  `max_response_size` says, and never fails in transport. The athanor's
  byte cap is `Arca`'s own write gate.

  ## Holding the attempt

  A write, append or delete is handed to the scope's `hold` as a
  `t:Arca.ExecutionAttempts.write/0`: the operation, the physical path and
  the store call. The hold records the write's intent while the calling
  attempt holds its row, runs the store call outside any transaction and
  settles the intent against the same hold
  (`Arca.ExecutionAttempts.while_held/6`). This module never calls the
  store for a mutation itself.

  | The hold answers | The guest is answered |
  |---|---|
  | `{:error, :lost}`: the attempt did not hold its row; nothing was recorded or written | `{:error, :lost}` |
  | `{:error, :unavailable}`: the database could not say; nothing was recorded or written | `{:error, :unavailable}` |
  | `{:ok, {:confirmed, :ok}}` | the operation's members |
  | `{:ok, {:failed, {:error, reason}}}`: the store wrote nothing | for a delete of a file that is not there, its answer with `deleted` false (`cyfr:host`'s `storage.delete` answers whether there was a file); otherwise the refusal of that reason: `not_found`, `storage_quota_exceeded` past the athanor's cap, `storage_unavailable` when its usage could not be read, `storage_conflict` for an append that kept losing to concurrent writers, else `storage_error` |
  | `{:ok, {:uncertain, reason}}`: the write may or may not be in the store, the attempt having lost its row while it was in flight or the store unable to say | nothing: `{:error, :unanswered}` |

  ## Answers

  `{:ok, members}`, or `{:error, {:guest_error, type, message}}` with the
  refusal the guest is handed: `storage_path_denied`, `action_denied`,
  `request_too_large`, `response_too_large`, `storage_quota_exceeded`,
  `storage_unavailable`, `not_found`, `invalid_request`, `invalid_base64`,
  `storage_conflict` or `storage_error`. Every refusal wrote nothing. A
  write, append or delete that may have landed is `{:error, :unanswered}`:
  any answer would reach the guest as refused or failed, which say nothing
  was written, so the host call is given none. The runner never asks a
  storage call again, so it ends the guest's call with `cyfr:host`'s own
  error case `uncertain`, naming `storage`, and its close names the call;
  the intent's row records why. A store fault is logged and answered by
  the verb that failed; a raise below this module is logged and answered
  `Internal storage error.`.
  """

  require Logger

  alias Prima.Authority
  alias Prima.Authority.Blob.Edge
  alias Prima.Limits
  alias Sanctum.Context

  @typedoc "An operation a guest asks of its storage."
  @type op :: Prima.HostAPI.storage_op()

  @typedoc "The public profile's ceilings on one guest scope."
  @type quota :: %{max_bytes: non_neg_integer(), max_files: non_neg_integer()}

  @typedoc """
  Runs a write for the calling attempt under its hold on its row, answering
  what became of it (`t:Arca.ExecutionAttempts.written/0`),
  `{:error, :lost}` when the attempt does not hold its row, or
  `{:error, :unavailable}` when the database cannot say.
  """
  @type hold ::
          (Arca.ExecutionAttempts.write() | Arca.ExecutionAttempts.read() ->
             {:ok, Arca.ExecutionAttempts.written()} | {:error, :lost | :unavailable})

  @typedoc """
  What an operation runs under: the guest-plane context, the consent edge
  (nil grants nothing), the node's limits, the public quota (nil for a
  profile that is not public) and the attempt's hold.
  """
  @type scope :: %{
          ctx: Context.t(),
          edge: Edge.t() | nil,
          limits: Limits.t(),
          quota: quota() | nil,
          hold: hold()
        }

  @typedoc """
  A refusal handed to the guest, the attempt's loss of its row, or no
  answer for a write that may have landed.
  """
  @type refusal :: {:guest_error, String.t(), String.t()} | :lost | :unavailable | :unanswered

  @mutating [:write, :append, :delete]
  @writing [:write, :append]

  # A fixed ceiling on files per guest-writable scope: no byte cap sees a
  # loop of empty files.
  @max_scope_files 100_000

  @doc """
  The scope an attempt's operations run under: `ctx` on the guest plane,
  the edge and profile kind of `authority`, the node's `limits` and the
  attempt's `hold`.
  """
  @spec scope(Context.t(), Authority.t(), Limits.t(), hold()) :: scope()
  def scope(%Context{} = ctx, %Authority{} = authority, %Limits{} = limits, hold)
      when is_function(hold, 1) do
    %{
      ctx: ctx,
      edge: edge(authority),
      limits: limits,
      quota: quota(authority),
      hold: hold
    }
  end

  defp edge(%Authority{resources: %Edge{} = edge}), do: edge
  defp edge(%Authority{}), do: nil

  # A public profile's guest writes are held to the configured quota.
  defp quota(%Authority{profile_kind: :public}),
    do: Application.fetch_env!(:cyfr, :public_storage_quota)

  defp quota(%Authority{}), do: nil

  @doc """
  Run one guest storage operation `op` with `args` (`"path"`, and
  `"content"` for a write or append) under `scope`.
  """
  @spec run(scope(), op(), map()) :: {:ok, map()} | {:error, refusal()}
  def run(%{ctx: %Context{}} = scope, op, %{"path" => path} = args)
      when op in [:read, :write, :append, :list, :delete, :exists] and is_binary(path) do
    content = Map.get(args, "content")

    if is_nil(content) or is_binary(content) do
      caught(scope, op, path, content)
    else
      guest_error(:invalid_request, "'content' must be a base64 string.")
    end
  end

  defp caught(scope, op, path, content) do
    checked(scope, op, path, content)
  rescue
    exception ->
      Logger.error(
        "[Opus.GuestStorage] #{op} raised: " <>
          Prima.LogFilter.format_exception(:error, exception, __STACKTRACE__)
      )

      guest_error(:storage_error, "Internal storage error.")
  end

  defp checked(scope, op, path, content) do
    with :ok <- athanor(scope.ctx),
         :ok <- action_allowed(scope.edge, op),
         :ok <- path_scope(path),
         :ok <- mutable_depth(op, path),
         :ok <- path_safe(path),
         :ok <- path_allowed(scope.edge, path),
         :ok <- write_size(op, content, scope.limits),
         :ok <- public_quota(op, path, content, scope),
         :ok <- scope_files(op, path, scope.ctx) do
      dispatch(op, path, content, scope)
    end
  end

  # ---------------------------------------------------------------------------
  # Checks
  # ---------------------------------------------------------------------------

  # Every guest path is tenant-relative, so a context without an athanor has
  # no storage at all.
  defp athanor(ctx) do
    if Arca.Storage.athanor_ready?(Sanctum.Context.actor(ctx)),
      do: :ok,
      else: guest_error(:storage_path_denied, "Storage requires an athanor-scoped context.")
  end

  defp action_allowed(edge, op) do
    action = Atom.to_string(op)

    if Enum.any?(Edge.actions(edge), &(String.downcase(&1) == action)),
      do: :ok,
      else: guest_error(:action_denied, "Storage action '#{action}' is not allowed by policy.")
  end

  defp path_scope(path) do
    if Arca.Storage.valid_guest_path?(path) do
      :ok
    else
      allowed = Enum.map_join(guest_scope_names(), " or ", &"'#{&1}/'")
      guest_error(:storage_path_denied, "Path must start with #{allowed}. Got: '#{path}'")
    end
  end

  defp guest_scope_names, do: Enum.sort(Map.keys(Arca.Storage.guest_scopes()))

  # The empty path and a bare scope name directories: only a listing or an
  # existence check may name them.
  defp mutable_depth(op, path) when op in @mutating do
    case String.split(path, "/", trim: true) do
      [_scope, _ | _] = segments ->
        mutable_unit(physical(segments), path)

      _ ->
        guest_error(
          :storage_path_denied,
          "A file path inside a scope is required (e.g. 'data/notes.txt'). Got: '#{path}'"
        )
    end
  end

  defp mutable_depth(_op, _path), do: :ok

  # A mutation inside an overlaid scope lands inside a unit, so it never
  # mints a tree shape no unit grammar owns.
  defp mutable_unit(segments, path) do
    case Arca.Storage.locate(segments) do
      :above_unit ->
        guest_error(
          :storage_path_denied,
          "Entry writes must land inside a version directory " <>
            "(entries/{publisher}/{kind}/{name}/{version}/...). Got: '#{path}'"
        )

      {:file, unit} ->
        unit_publisher(unit)

      {:dir, unit, _sentinel} ->
        unit_publisher(unit)

      :not_overlaid ->
        :ok
    end
  end

  # A unit's publisher is read the way the athanor's files read it
  # (`Arca.Files`), so both doors refuse the same writes. A unit outside
  # the entry tree has no publisher.
  defp unit_publisher(unit) do
    case Prima.EntryPath.publisher(unit) do
      {:ok, publisher} -> local_publisher(publisher)
      :error -> :ok
    end
  end

  defp local_publisher(publisher) do
    case Prima.EntryNamespace.require_local_guest_write(publisher) do
      :ok ->
        :ok

      {:error, reason} ->
        guest_error(:storage_path_denied, Prima.EntryNamespace.message(reason, publisher))
    end
  end

  defp path_safe(path) do
    case Prima.PathSafety.validate_relative_path(path) do
      :ok -> :ok
      {:error, {_reason, message}} -> guest_error(:storage_path_denied, message)
    end
  end

  # The grant's reading is `Prima.EntryPath.path_granted?/2`'s, the
  # one every reader of a storage grant shares.
  defp path_allowed(edge, path) do
    if Prima.EntryPath.path_granted?(path, Edge.paths(edge)),
      do: :ok,
      else: guest_error(:storage_path_denied, "Storage path '#{path}' is not allowed by policy.")
  end

  # Measured on the decoded content; content that does not decode is
  # refused by the operation itself.
  defp write_size(op, content, %Limits{max_request_size: max})
       when op in @writing and is_binary(content) do
    case Base.decode64(content) do
      {:ok, decoded} when byte_size(decoded) > max ->
        guest_error(
          :request_too_large,
          "Storage write (#{byte_size(decoded)} bytes) exceeds limit (#{max} bytes)"
        )

      _ ->
        :ok
    end
  end

  defp write_size(_op, _content, %Limits{}), do: :ok

  # Usage is what the write's scope visibly holds, and the incoming size is
  # the visible delta of the decoded content: what it adds to the file it
  # extends or replaces.
  defp public_quota(op, path, content, %{quota: %{} = quota, ctx: ctx}) when op in @writing do
    %{max_files: max_files, max_bytes: max_bytes} = quota

    incoming =
      case Base.decode64(content || "") do
        {:ok, decoded} -> byte_size(decoded)
        :error -> byte_size(content || "")
      end

    with {:ok, file} <- file_usage(ctx, path),
         {:ok, usage} <- scope_usage(ctx, path) do
      within_quota(usage, delta(op, incoming, file), file.files == 0, max_files, max_bytes)
    else
      _unreadable ->
        Logger.warning(
          "[Opus.GuestStorage] public-quota usage unreadable for " <>
            "#{ctx.athanor_id}; refusing the write"
        )

        guest_error(
          :storage_unavailable,
          "Storage usage could not be read — nothing was written."
        )
    end
  end

  defp public_quota(_op, _path, _content, _scope), do: :ok

  defp within_quota(usage, delta, adds_file?, max_files, max_bytes) do
    case usage do
      %{files: files} when adds_file? and files >= max_files ->
        guest_error(
          :storage_quota_exceeded,
          "Public profile file quota reached (#{max_files} files)"
        )

      %{bytes: used} when used + delta > max_bytes ->
        guest_error(
          :storage_quota_exceeded,
          "Public profile storage quota reached (#{max_bytes} bytes)"
        )

      _within ->
        :ok
    end
  end

  # What the write adds to what its scope visibly holds: an append its
  # suffix, a write its bytes less the file it replaces.
  defp delta(:append, incoming, _file), do: incoming
  defp delta(:write, incoming, %{bytes: replaced}), do: incoming - replaced

  # Only a write that adds a file is held to the ceiling.
  defp scope_files(op, path, ctx) when op in @writing do
    case file_usage(ctx, path) do
      {:ok, %{files: 0}} -> scope_file_ceiling(ctx, path)
      {:ok, _replaces_or_extends} -> :ok
      _unreadable -> unreadable_count(ctx)
    end
  end

  defp scope_files(_op, _path, _ctx), do: :ok

  defp scope_file_ceiling(ctx, path) do
    case scope_usage(ctx, path) do
      {:ok, %{files: files}} when files >= @max_scope_files ->
        guest_error(
          :storage_quota_exceeded,
          "Storage file ceiling reached (#{@max_scope_files} files per scope)"
        )

      {:ok, _usage} ->
        :ok

      _unreadable ->
        unreadable_count(ctx)
    end
  end

  defp unreadable_count(ctx) do
    Logger.warning(
      "[Opus.GuestStorage] file-ceiling count unreadable for " <>
        "#{ctx.athanor_id}; refusing the write"
    )

    guest_error(
      :storage_unavailable,
      "Storage usage could not be read — nothing was written."
    )
  end

  defp scope_usage(ctx, path) do
    [scope | _] = physical(String.split(path, "/", parts: 2))
    Arca.Usage.scope_usage(Sanctum.Context.actor(ctx), scope)
  end

  # What the path itself visibly holds: one file and its bytes, or none.
  defp file_usage(ctx, path), do: Arca.usage(Sanctum.Context.actor(ctx), segments(path))

  # ---------------------------------------------------------------------------
  # Store calls
  # ---------------------------------------------------------------------------

  defp dispatch(:read, path, _content, scope) do
    case read(scope, segments(path)) do
      {:ok, content} ->
        answer = %{
          "path" => path,
          "content" => Base.encode64(content),
          "size" => byte_size(content),
          "encoding" => "base64"
        }

        with :ok <- response_size(scope.limits, "read", byte_size(content)),
             :ok <- answer_room(answer, "read", byte_size(content)) do
          {:ok, answer}
        end

      {:error, :not_found} ->
        guest_error(:not_found, "File not found: #{path}")

      {:error, refusal} when refusal in [:lost, :unavailable] ->
        {:error, refusal}

      {:error, reason} ->
        store_fault("read file", reason)
    end
  end

  # The bare root lists the guest scopes, never the athanor's tree, where
  # the host's own roots live beside them.
  defp dispatch(:list, "", _content, _scope),
    do: {:ok, %{"path" => "", "files" => Enum.map(guest_scope_names(), &(&1 <> "/"))}}

  defp dispatch(:list, path, _content, scope) do
    case Arca.list_typed(Sanctum.Context.actor(scope.ctx), segments(path)) do
      {:ok, entries} ->
        files =
          Enum.map(entries, fn
            {name, :dir} -> name <> "/"
            {name, :file} -> name
          end)

        answer = %{"path" => path, "files" => files}
        size = byte_size(Enum.join(files, "\n"))

        with :ok <- response_size(scope.limits, "listing", size),
             :ok <- answer_room(answer, "listing", size) do
          {:ok, answer}
        end

      {:error, reason} ->
        store_fault("list path", reason)
    end
  end

  defp dispatch(:exists, "", _content, _scope), do: {:ok, %{"path" => "", "exists" => true}}

  defp dispatch(:exists, path, _content, scope),
    do:
      {:ok,
       %{
         "path" => path,
         "exists" => Arca.exists?(Sanctum.Context.actor(scope.ctx), segments(path))
       }}

  defp dispatch(op, _path, nil, _scope) when op in @writing do
    guest_error(
      :invalid_request,
      "#{String.capitalize(Atom.to_string(op))} action requires 'content' field with " <>
        "base64-encoded data."
    )
  end

  defp dispatch(op, path, content, scope) when op in @writing do
    case Base.decode64(content) do
      {:ok, bytes} ->
        {verb, store} = if op == :write, do: {:put, &Arca.put/4}, else: {:append, &Arca.append/4}
        physical = segments(path)
        actor = Sanctum.Context.actor(scope.ctx)

        # Under `data/` the store call takes the generation the intent
        # marked and stores at its key; anywhere else it writes the path.
        io =
          if Arca.ObjectRevisions.object_path?(physical),
            do: fn mark -> store.(actor, physical, bytes, mark: mark) end,
            else: fn -> store.(actor, physical, bytes, []) end

        scope
        |> held(%{op: verb, path: physical, bytes: byte_size(bytes), io: io})
        |> written(op, path, byte_size(bytes))

      :error ->
        guest_error(
          :invalid_base64,
          "Invalid base64 content. Content must be valid base64-encoded data."
        )
    end
  end

  defp dispatch(:delete, path, _content, scope) do
    physical = segments(path)

    # A guest object's delete stores nothing: its settlement tombstones the
    # path's row.
    io =
      if Arca.ObjectRevisions.object_path?(physical),
        do: fn _mark -> :ok end,
        else: fn -> Arca.delete(Sanctum.Context.actor(scope.ctx), physical) end

    case held(scope, %{op: :delete, path: physical, io: io}) do
      {:ok, {:confirmed, :ok}} -> {:ok, %{"path" => path, "deleted" => true}}
      {:ok, {:failed, {:error, :not_found}}} -> {:ok, %{"path" => path, "deleted" => false}}
      {:ok, {:failed, {:error, :dead}}} -> dead("delete", path)
      {:ok, {:failed, {:error, reason}}} -> store_fault("delete file", reason)
      {:ok, {:uncertain, reason}} -> uncertain("delete", reason)
      {:error, refusal} -> {:error, refusal}
    end
  end

  # A guest object is read through the hold, which joins its settled
  # generation's read threads into the run before the bytes come back;
  # anything else is read where it is.
  defp read(scope, physical) do
    if Arca.ObjectRevisions.object_path?(physical) do
      case scope.hold.(%{op: :read, path: physical}) do
        {:ok, {:read, answer}} -> answer
        {:error, refusal} when refusal in [:lost, :unavailable] -> {:error, refusal}
      end
    else
      Arca.get(Sanctum.Context.actor(scope.ctx), physical)
    end
  end

  defp held(%{hold: hold}, write) do
    case hold.(write) do
      {:ok, {kind, _detail} = written} when kind in [:confirmed, :failed, :uncertain] ->
        {:ok, written}

      {:error, refusal} when refusal in [:lost, :unavailable] ->
        {:error, refusal}
    end
  end

  defp written({:ok, {:confirmed, :ok}}, :write, path, size),
    do: {:ok, %{"path" => path, "written" => true, "size" => size}}

  defp written({:ok, {:confirmed, :ok}}, :append, path, size),
    do: {:ok, %{"path" => path, "appended" => true, "size" => size}}

  defp written({:ok, {:failed, {:error, reason}}}, op, path, _size), do: refused(op, path, reason)

  defp written({:ok, {:uncertain, reason}}, op, _path, _size),
    do: uncertain(Atom.to_string(op), reason)

  defp written({:error, refusal}, _op, _path, _size), do: {:error, refusal}

  # The store wrote nothing, and said why.
  defp refused(_op, _path, {:limit_reached, :athanor_storage_bytes, cap}),
    do: guest_error(:storage_quota_exceeded, "Athanor storage quota reached (#{cap} bytes)")

  defp refused(_op, _path, :storage_unverifiable) do
    guest_error(
      :storage_unavailable,
      "Athanor storage usage could not be read — nothing was written."
    )
  end

  defp refused(op, path, :dead), do: dead(Atom.to_string(op), path)

  # Nothing lands inside an entry before the entry exists: a guest
  # writes into a unit its verbs made, never lays one by writes.
  defp refused(_op, _path, :no_unit),
    do: guest_error(:storage_path_denied, Prima.Refusal.message(:no_unit))

  defp refused(:append, path, :precondition_failed) do
    guest_error(
      :storage_conflict,
      "Append to '#{path}' kept losing to concurrent writers and appended nothing; " <>
        "appending again is safe."
    )
  end

  defp refused(_op, _path, reason), do: store_fault("write file", reason)

  # A delete of the path was marked after this write: the write is dead
  # and nothing of it is readable.
  defp dead(verb, path) do
    guest_error(
      :storage_conflict,
      "'#{path}' was deleted while the #{verb} was in flight; nothing was written."
    )
  end

  # The write may or may not be in the store: answered nothing, never as
  # written and never as refused or failed, so the guest meets the WIT's
  # own `uncertain` (the moduledoc's "Answers"). An attempt that lost its
  # row while the write was in flight, or a store that reached it and
  # could not confirm it, is a race the intent's row records; any other
  # reason is the store's fault, and logged.
  defp uncertain(_verb, reason) when reason in [:hold_lost, :unconfirmed],
    do: {:error, :unanswered}

  defp uncertain(verb, reason) do
    Logger.error("[Opus.GuestStorage] a #{verb} is uncertain: #{reason}")
    {:error, :unanswered}
  end

  defp response_size(%Limits{max_response_size: max}, what, size) when size > max do
    guest_error(
      :response_too_large,
      "Storage #{what} (#{size} bytes) exceeds limit (#{max} bytes)"
    )
  end

  defp response_size(%Limits{}, _what, _size), do: :ok

  # The answer crosses back to the runner as one host answer, sealed, so
  # its text is held to the bound every host answer's is
  # (`Prima.HostAPI.max_answer_text_bytes/0`).
  defp answer_room(answer, what, size) do
    text = byte_size(Jason.encode!(Prima.WorkerWire.ok(answer)))

    if text <= Prima.HostAPI.max_answer_text_bytes() do
      :ok
    else
      guest_error(
        :response_too_large,
        "Storage #{what} (#{size} bytes) exceeds what one answer carries back"
      )
    end
  end

  # An adapter's reason names the backend and how it failed: the guest is
  # told only the verb.
  defp store_fault(what, reason) do
    Logger.error("[Opus.GuestStorage] #{what} failed: #{inspect(reason)}")
    guest_error(:storage_error, "Failed to #{what}")
  end

  # ---------------------------------------------------------------------------
  # Paths
  # ---------------------------------------------------------------------------

  # A guest scope stores under the athanor's root of the same name, a
  # sibling of the host's roots, so no guest path names one of them.
  defp segments(path), do: path |> String.split("/", trim: true) |> physical()

  defp physical([scope | rest]) do
    case Arca.Storage.guest_scopes() do
      %{^scope => root} -> [root | rest]
      _ -> [scope | rest]
    end
  end

  defp physical([]), do: []

  defp guest_error(type, message), do: {:error, {:guest_error, Atom.to_string(type), message}}
end
