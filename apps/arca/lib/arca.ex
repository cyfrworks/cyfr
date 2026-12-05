# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca do
  @moduledoc """
  Unified storage layer for CYFR.

  Provides a consistent interface for file/artifact storage that works
  with the local filesystem or an object-store backend, whichever the
  CYFR's storage is (`Arca.Storage.storage!/0`).

  Two persistence planes share the `Arca` name and only tenancy besides:
  **blobs** go through this module (backed by `Arca.Storage` adapters),
  **rows** go through the row facades (`Arca.*Storage`, `Arca.Execution`,
  `Arca.McpLog`, …) over the private `Arca.Schemas.*` on `Arca.Repo`, and
  answer plain maps. Structured records want queries and
  uniqueness; WASM binaries, tincture trees and attachments want a
  filesystem or object store. Don't put "storage" in a new blob helper's
  name — the suffix is the row plane's.

  Every operation takes a `%Prima.Actor{}` first and matches it in its
  head. The athanor a path is resolved under is the actor's and never an
  argument, so no path a caller passes can name another tenant's tree; an
  actor whose athanor is nil or the empty string is refused before any
  adapter is asked. `scope: :platform` widens a read across athanors and
  `system: true` opens the seed and global roots — two separate
  authorities, neither of which crosses the wire. The actor's CYFR
  (`actor.instance`) names the storage every call reaches: each runs
  bound to it (`Arca.Instance.bind/2`), and answers `{:error,
  :instance_closed}` when that opening is not open here (`exists?/2`, a
  total predicate, `false`).

  ## Path Scoping

  Every path is tenant-relative — the athanor always comes from the
  context. Scoping keys on the first segment:

  - `["entries" | rest]` → the context's athanor's entries
    (`Compendium.EntryPath` builds the shape)
  - `["seed", root | rest]` → seed media (the entry bundle, the Aqua
    template — `Arca.Storage.seed_roots/0`), read in place from local disk
    whatever the CYFR's storage is — and read-only at this seam
  - `["cache" | rest]`, `["system" | rest]`, `["shared" | rest]` → global
    (no tenant prefix), opened by the system actor alone
  - the other tenant scopes (`Arca.Storage.tenant_roots/0`) → verbatim
    under the context's athanor (`namespace` is identity-only and not
    part of the path)
  - anything else → `{:error, :forbidden}`; an unknown root is refused,
    never minted as a new subtree

  Mutating operations (`put/3`, `append/3`, `delete/2`) require a path at
  least two segments deep — the athanor root and the scope roots are
  directories, never objects, and a write there would wedge the tree
  (`{:error, :invalid_path}`). `delete_tree/2` is exempt: deleting a whole
  scope, or the whole tree (`[]`, the purge), is exactly its job.

  `Arca.Storage.physical_segments/2` is the one place the stored layout
  (`athanors/{athanor_id}/...` under the CYFR's storage root) is written
  down.

  See `Arca.Storage` for the full bypass-group policy, `@global_prefixes`
  list, `authorize_path/2` (the reserved-root gate) and `tenant_segments/1`
  (the canonical tenant-segment builder).

  ## Guest objects

  Every path under `data/` is resolved through `Arca.ObjectRevisions`, never
  at the path itself: a write marks a generation, stores its bytes at that
  generation's key under the reserved `objects/` root and settles the
  path's row onto it, and every read, listing, download, count and copy
  sees only settled generations. `objects/` itself is refused to every
  caller (`{:error, :forbidden}`, `false` from `exists?/2`): its pending
  and retired bytes are nobody's to read. A write under `data/` names the
  ids of the threads whose posts its bytes carry with `threads:` (none by
  default), and a guest's write, whose attempt settles it, carries its
  mark as `mark:` (`Arca.ExecutionAttempts.while_held/6`).

  ## Errors

  One rule decides tuple-vs-raise: **typed tuples** for conditions a
  caller can classify and act on, **raises** for host-side programmer
  error.

  Typed tuples, whoever the caller: `:not_found`; `:forbidden` (unknown or
  reserved root, from `authorize_path/2`); `:seed_read_only`;
  `:reserved_name` (the `.tmp.<n>` shape); `:invalid_path` (a mutation
  above depth 2); `:bundled` (deleting a shipped copy);
  `{:materialize_failed, reason}` (copying a shipped unit into the athanor);
  `{:limit_reached, :athanor_storage_bytes, cap}` and
  `:storage_unverifiable` (any capped tenant create — the write gate
  checks by default, see `put/4`'s `cap:` option); plus the adapter
  vocabulary in `t:Arca.Storage.error/0`. `get_json/2` adds
  `:invalid_json` (`Prima.Json`'s spelling — the one this repo uses for a
  corrupt stored value).

  Raises, reserved for programmer error: a malformed path (traversal or
  over-long segments — `ArgumentError` from `Prima.PathSafety`, at the
  adapter's single validation site) and an athanor-less context on a
  tenant path (`ArgumentError` from `Arca.Storage.tenant_segments/1`).
  Every untrusted-path ingress validates at its own boundary first
  (`Opus.GuestStorage`, the MCP resource read, attachment filenames);
  `exists?/2` alone is total over both path and context.

  ## Usage

      actor = Prima.Actor.in_athanor(instance, "ath_test")

      # Tenant-scoped storage (auto-prefixed with {athanor_id}/)
      :ok = Arca.put(actor, ["data", "notes.txt"], content)
      {:ok, content} = Arca.get(actor, ["data", "notes.txt"])

      # Global storage (no tenant prefix)
      :ok = Arca.put(actor, ["cache", "oci", "sha256_abc"], wasm_binary)

      # Append-only storage (JSONL-style logs)
      :ok = Arca.append(actor, ["data", "logs", "2025-01-15.jsonl"], log_line <> "\\n")

      # JSON convenience functions
      :ok = Arca.put_json(actor, ["data", "state.json"], %{...})
      {:ok, map} = Arca.get_json(actor, ["data", "state.json"])

  ## Retention

  See `Arca.Retention` for managing data retention policies. Retention
  settings can also be managed via the MCP `retention` tool.

  ## Configuration

  The storage root or object store is the bound CYFR's
  (`Arca.Storage.storage!/0`), as its opening was given it; seed media
  is the server's (`config :arca, seed_path: "./seed"`).

      # Default retention windows, per kind (`Arca.Retention.Kind`); an
      # athanor's own settings override them.
      config :arca, Arca.Retention, executions: 10_000, mcp_log_days: 30
  """

  use Boundary,
    deps: [],
    exports: [
      AgentRevisions,
      AgentStorage,
      ApiKeyStorage,
      Athanors,
      AuditHandler,
      BudgetReservations,
      BuildRecords,
      Cache,
      Cache.Epoch,
      Cache.Keys,
      Cards,
      CanvasPrefs,
      CanvasVersions,
      CipherRotation,
      EntryStorage,
      ConsumerReceipts,
      ConsentProofStorage,
      ConsentStorage,
      ControlPlane,
      CredentialBindings,
      CronSchedule,
      DecisionLog,
      DecisionLog.AuditFailure,
      DeviceCertificates,
      DirectoryHeads,
      Doors,
      Execution,
      ExecutionAttempts,
      ExecutionEvents,
      ExecutionPayloads,
      ExecutionStanding,
      FencedPublication,
      FencedPublication.Change,
      FrameCredentials,
      FileOffers,
      Files,
      Health,
      InstallationClaims,
      Instance,
      Instance.Offline,
      Instance.Target,
      Invitations,
      JobClaims,
      Layouts,
      McpLog,
      McpServerStorage,
      MemoryRecord,
      ObjectRevisions,
      Outbox,
      Overlay,
      PairedClients,
      PendingConfirmations,
      PersonIdentities,
      PlatformSettings,
      PolicyLog,
      ProfileStorage,
      ProviderCredentialStorage,
      Providers.Records,
      ProvisioningClaims,
      Questions,
      RateWindows,
      RecordSink,
      RegistryTokenStorage,
      RequestRateWindows,
      Repo.Errors,
      Retention,
      ScheduleOccurrences,
      SchemaFingerprint,
      SecurityTransitions,
      ServerMetaStorage,
      SessionStorage,
      ShareUsage,
      SharedMessages,
      SharedThreadMembers,
      SharedThreads,
      Shares,
      Storage,
      Storage.UnitLocator,
      StorageProjectionChanges,
      StorageProjectionRoots,
      StorageReserve,
      TenantTables,
      ThreadArrangements,
      ThreadStorage,
      TurnStorage,
      Usage,
      Users,
      VaultDefaults,
      VaultStorage,
      WebhookDeliveryStorage,
      WebhookStorage
    ],
    check: [aliases: true]

  @doc """
  Whether the database file a repository configuration names
  (`database:`) exists yet, asked without starting the repository. For a
  caller that must know before any boot, as the source development stack
  does.
  """
  @spec database_exists?(keyword()) :: boolean()
  def database_exists?(options) when is_list(options),
    do: Ecto.Adapters.SQLite3.storage_status(options) == :up

  @doc """
  Whether the calling process is inside a transaction of the repository:
  for a layer above that must make no network call and no write of its
  own while a caller's transaction holds its locks.
  """
  @spec in_transaction?() :: boolean()
  defdelegate in_transaction?(), to: Arca.Repo

  @doc """
  Arca's modules that hold something of an opening of a CYFR between
  requests, or have a time its work is due (`Prima.InstanceParticipant`):
  the decision log's writers, the record sink's queue, the retention
  kinds' due times, the cache, the settings' cache and the storage
  reserve's latch, which hold that CYFR's state, the job claims its
  opening owns, and the outbox's pending records, work due now. The composition root
  hands this list to the owner of the openings.
  """
  @spec participants() :: [module()]
  def participants do
    [
      Arca.DecisionLog,
      Arca.RecordSink,
      Arca.Retention,
      Arca.Cache,
      Arca.PlatformSettings,
      Arca.StorageReserve,
      Arca.JobClaims,
      Arca.Outbox
    ]
  end

  @doc "The storage adapter of the bound CYFR (`Arca.Storage.configured_adapter/0`)."
  @spec storage_adapter() :: module()
  defdelegate storage_adapter(), to: Arca.Storage, as: :configured_adapter

  @doc """
  Read content from storage.

  ## Examples

      iex> actor = Prima.Actor.in_athanor(instance, "ath_test")
      iex> Arca.put(actor, ["data", "file.txt"], "hello")
      :ok
      iex> Arca.get(actor, ["data", "file.txt"])
      {:ok, "hello"}
  """
  @spec get(Prima.Actor.t(), Arca.Storage.path()) :: {:ok, binary()} | {:error, term()}
  def get(%Prima.Actor{} = actor, path),
    do: guarded(actor, normalize(path), fn p -> reader(p).get(actor, p) end)

  @doc """
  Read content together with the precondition a conditional replace of it
  must carry (`c:Arca.Storage.get_for_update/2`) — `get/2` for a caller
  that will write back what it read, and the read half of
  `Arca.Overlay.update/3`'s compare-and-set. The precondition is the
  adapter's own: carry it to `put_if_match/5` unread.
  """
  @spec get_for_update(Prima.Actor.t(), Arca.Storage.path()) ::
          {:ok, binary(), Arca.Storage.precondition()} | {:error, term()}
  def get_for_update(%Prima.Actor{} = actor, path) do
    guarded(actor, normalize(path), fn p ->
      if Arca.ObjectRevisions.object_path?(p),
        do: Arca.ObjectRevisions.read_for_update(actor, p),
        else: adapter(p).get_for_update(actor, p)
    end)
  end

  @doc """
  Read and decode JSON content from storage.

  ## Examples

      iex> actor = Prima.Actor.in_athanor(instance, "ath_test")
      iex> Arca.put_json(actor, ["data", "data.json"], %{"key" => "value"})
      :ok
      iex> Arca.get_json(actor, ["data", "data.json"])
      {:ok, %{"key" => "value"}}
  """
  @spec get_json(Prima.Actor.t(), Arca.Storage.path()) :: {:ok, term()} | {:error, term()}
  def get_json(%Prima.Actor{} = actor, path) do
    with {:ok, content} <- get(actor, path) do
      # Normalize storage JSON errors through Prima.Json.decode/1.
      Prima.Json.decode(content)
    end
  end

  @doc """
  Write content to storage (overwrites existing).

  Creates parent directories automatically.

  ## Options

    * `cap:` — `:checked` (default) or `:exempt`. A tenant-scoped write
      is checked against the athanor's storage cap
      (`Prima.Caps.check_storage/2`) before a byte moves,
      refusing with `{:error, {:limit_reached, :athanor_storage_bytes,
      cap}}` or `{:error, :storage_unverifiable}`. The default is the
      protective posture — a new writer that states nothing is capped —
      and `:exempt` is a visible, deliberate statement at the few
      uncapped-by-design writers (`grep 'cap: :exempt'` is that roster).
      Global and seed paths carry no tenant bytes and ignore the option;
      `Arca.Overlay`'s internal writes were already checked at unit level
      by `commit_unit/4` and skip it.

  ## Examples

      iex> actor = Prima.Actor.in_athanor(instance, "ath_test")
      iex> Arca.put(actor, ["data", "nested", "path", "file.txt"], "content")
      :ok
  """
  @spec put(Prima.Actor.t(), Arca.Storage.path(), binary(), keyword()) :: :ok | {:error, term()}
  def put(%Prima.Actor{} = actor, path, content, opts \\ []),
    do: written(actor, normalize(path), :put, content, opts, &adapter(&1).put(actor, &1, content))

  @doc """
  Write content only while the object still holds the version
  `precondition` names (`c:Arca.Storage.put_if_match/4`) — `put/4` for a
  caller that read the object first (`get_for_update/2`) and must not
  overwrite a writer that landed in between.

  The same gate `put/4` passes: path authorization, the storage cap
  (`cap:`, `:checked` by default) and usage accounting.
  `{:error, :precondition_failed}` when the object moved since the read
  and `{:error, :missing}` when nothing is at `path`; in both cases
  nothing is written.
  """
  @spec put_if_match(
          Prima.Actor.t(),
          Arca.Storage.path(),
          binary(),
          Arca.Storage.precondition(),
          keyword()
        ) :: :ok | {:error, :precondition_failed | :missing | term()}
  def put_if_match(%Prima.Actor{} = actor, path, content, precondition, opts \\ []) do
    written(actor, normalize(path), {:if_match, precondition}, content, opts, fn p ->
      # The new precondition is the adapter's answer to this write; a
      # caller that needs it reads for update again, so the accounting
      # this gate does sees the one shape every other write answers.
      case adapter(p).put_if_match(actor, p, content, precondition) do
        {:ok, _next_precondition} -> :ok
        {:error, _} = error -> error
      end
    end)
  end

  @doc """
  Create the object at `path` only when nothing is there
  (`c:Arca.Storage.put_if_none_match/3`: `If-None-Match: *` on an object
  store, an exclusive create locally) — `put/4` for a writer that must
  never overwrite.

  The same gate `put/4` passes: path authorization, the storage cap
  (`cap:`, `:checked` by default) and usage accounting. `{:error,
  :exists}` when an object is already at `path`, which is left as it was;
  an adapter that cannot tell whether its request landed answers
  `{:error, :unknown}`, and a caller reads the path to find out.
  """
  @spec put_if_none_match(Prima.Actor.t(), Arca.Storage.path(), binary(), keyword()) ::
          :ok | {:error, :exists | :unknown | term()}
  def put_if_none_match(%Prima.Actor{} = actor, path, content, opts \\ []) do
    written(actor, normalize(path), :create, content, opts, fn p ->
      case adapter(p).put_if_none_match(actor, p, content) do
        {:ok, _precondition} -> :ok
        {:error, _} = error -> error
      end
    end)
  end

  @doc """
  Encode and write JSON content to storage.

  ## Examples

      iex> actor = Prima.Actor.in_athanor(instance, "ath_test")
      iex> Arca.put_json(actor, ["data", "data.json"], %{"key" => "value"})
      :ok
  """
  @spec put_json(Prima.Actor.t(), Arca.Storage.path(), term(), keyword()) ::
          :ok | {:error, term()}
  def put_json(%Prima.Actor{} = actor, path, data, opts \\ []) do
    # `Prima.Json` on both sides of the round-trip: `get_json/2` speaks its
    # `:invalid_json`, so the write side speaks its `:unencodable` too —
    # not a `%Jason.EncodeError{}` escaping into the caller's error tuple.
    case Prima.Json.encode(data) do
      {:ok, json} -> put(actor, path, json, opts)
      {:error, :unencodable} -> {:error, :unencodable}
    end
  end

  @doc """
  Append content to storage (for append-only logs).

  Creates parent directories automatically. Content is appended to the
  end of the file without overwriting existing content.

  Useful for logs stored as JSONL (JSON Lines) format.

  Concurrent appends to one path all land, on either adapter: Local
  appends with `O_APPEND`, and S3, which has no atomic append, writes the
  extended object back conditionally on the version it read and retries a
  definite conflict within a bound (`Arca.Adapters.S3`). An append still
  losing after the last attempt is `{:error, :precondition_failed}` —
  nothing was appended and asking again is safe — and one whose request
  may have reached the store when the connection failed is
  `{:error, :unknown}`.

  ## Examples

      iex> actor = Prima.Actor.in_athanor(instance, "ath_test")
      iex> Arca.append(actor, ["data", "logs", "2025-01-15.jsonl"], ~s|{"event":"login"}\\n|)
      :ok
      iex> Arca.append(actor, ["data", "logs", "2025-01-15.jsonl"], ~s|{"event":"logout"}\\n|)
      :ok
  """
  @spec append(Prima.Actor.t(), Arca.Storage.path(), binary(), keyword()) ::
          :ok | {:error, term()}
  def append(%Prima.Actor{} = actor, path, content, opts \\ []) do
    written(
      actor,
      normalize(path),
      :append,
      content,
      opts,
      &adapter(&1).append(actor, &1, content)
    )
  end

  @doc """
  Delete content from storage.

  ## Examples

      iex> actor = Prima.Actor.in_athanor(instance, "ath_test")
      iex> Arca.put(actor, ["data", "file.txt"], "hello")
      :ok
      iex> Arca.delete(actor, ["data", "file.txt"])
      :ok
      iex> Arca.get(actor, ["data", "file.txt"])
      {:error, :not_found}
  """
  @spec delete(Prima.Actor.t(), Arca.Storage.path()) :: :ok | {:error, term()}
  def delete(%Prima.Actor{} = actor, path) do
    mutating(actor, normalize(path), :delete, [], fn p ->
      if Arca.ObjectRevisions.object_path?(p),
        do: Arca.ObjectRevisions.delete(actor, p),
        else: adapter(p).delete(actor, p)
    end)
  end

  @doc """
  List contents at path.

  Returns empty list if path doesn't exist.
  Note: Order of results is not guaranteed.

  ## Examples

      iex> actor = Prima.Actor.in_athanor(instance, "ath_test")
      iex> Arca.put(actor, ["data", "listdir", "a.txt"], "a")
      :ok
      iex> Arca.put(actor, ["data", "listdir", "b.txt"], "b")
      :ok
      iex> {:ok, files} = Arca.list(actor, ["data", "listdir"])
      iex> Enum.sort(files)
      ["a.txt", "b.txt"]
  """
  # Names are the typed listing minus its kinds — one adapter callback, not
  # two spellings of the same walk.
  @spec list(Prima.Actor.t(), Arca.Storage.path()) :: {:ok, [String.t()]} | {:error, term()}
  def list(%Prima.Actor{} = actor, path) do
    with {:ok, entries} <- list_typed(actor, path) do
      {:ok, Enum.map(entries, fn {name, _kind} -> name end)}
    end
  end

  @doc """
  List the entries directly under a path, each tagged `:file` or `:dir`.

  The kind comes from the adapter, so a caller that needs it does not have to
  know which adapter the CYFR uses or how it lays paths out. A path that is
  itself a file answers `{:error, :enotdir}`.
  """
  @spec list_typed(Prima.Actor.t(), Arca.Storage.path()) ::
          {:ok, [{String.t(), :file | :dir}]} | {:error, term()}
  def list_typed(%Prima.Actor{} = actor, path),
    do: guarded(actor, normalize(path), fn p -> reader(p).list_typed(actor, p) end)

  @doc """
  Recursive file count and byte total under a path prefix.

  Returns `{:ok, %{files: n, bytes: n}}`. Quota enforcement reads this.
  Under `data/` it is what the path visibly holds, from the rows
  (`Arca.ObjectRevisions.usage/2`); the whole tree (`[]`) is every other
  root's walk plus that, never the retained generations under `objects/`.
  """
  @spec usage(Prima.Actor.t(), Arca.Storage.path()) ::
          {:ok, %{files: non_neg_integer(), bytes: non_neg_integer()}} | {:error, term()}
  def usage(%Prima.Actor{} = actor, path) do
    guarded(actor, normalize(path), fn
      [] -> tree(&reader(&1).usage(actor, &1), &sum_usage/2, %{files: 0, bytes: 0})
      p -> reader(p).usage(actor, p)
    end)
  end

  defp sum_usage(%{files: f1, bytes: b1}, %{files: f2, bytes: b2}),
    do: %{files: f1 + f2, bytes: b1 + b2}

  # The whole tree, root by root, with `data/` read from its rows and
  # `objects/` left out: what a walk of `[]` would see were the guest
  # objects stored at their paths.
  defp tree(read, join, empty) do
    Arca.Storage.tenant_roots()
    |> Enum.reject(&(&1 == Arca.ObjectRevisions.objects_root()))
    |> Enum.reduce_while({:ok, empty}, fn root, {:ok, acc} ->
      case read.([root]) do
        {:ok, value} -> {:cont, {:ok, join.(acc, value)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  Check if path exists — FILES only: a directory answers `false` on every
  adapter (an object store has no directory objects, and Local matches
  it), so "is there a directory here" is `list_typed/2`'s question, never
  this one's.

  A total predicate: it never raises. A path this context may not touch,
  an unknown root, a malformed path (traversal segments, over-long
  names), and a context with no resolved athanor on a tenant path all
  answer `false` — invalid input is not a thing that exists. Every other
  facade function keeps raising on a malformed path or an athanor-less
  context: those reach it only through a host-side programmer error,
  which should fail loud.

  ## Examples

      iex> actor = Prima.Actor.in_athanor(instance, "ath_test")
      iex> Arca.exists?(actor, ["data", "nonexistent"])
      false

      iex> actor = Prima.Actor.in_athanor(instance, "ath_test")
      iex> Arca.exists?(actor, ["data", "..", "aqua"])
      false
  """
  @spec exists?(Prima.Actor.t(), Arca.Storage.path()) :: boolean()
  def exists?(%Prima.Actor{} = actor, path) do
    path = normalize(path)

    with :ok <- Prima.PathSafety.validate_segments(path),
         :ok <- Arca.Storage.authorize_path(actor, path),
         false <- objects?(path),
         true <- tenant_ctx_ok?(actor, path),
         true <- bound(actor, fn -> reader(path).exists?(actor, path) end) do
      true
    else
      _refused_absent_or_closed -> false
    end
  end

  # A tenant path a context cannot even name does not exist for it — the
  # totality contract extends to the context, not just the path. The gate
  # must run before the adapter hop, which raises for an athanor-less
  # context (`Arca.Storage.tenant_segments/1`).
  defp tenant_ctx_ok?(actor, path),
    do: Arca.Storage.classify(path) != :tenant or Arca.Storage.athanor_ready?(actor)

  @doc """
  Recursively delete a directory tree at path.

  ## Examples

      iex> actor = Prima.Actor.in_athanor(instance, "ath_test")
      iex> Arca.put(actor, ["threads", "thread_1", "msg_1.json"], "{}")
      :ok
      iex> Arca.delete_tree(actor, ["threads", "thread_1"])
      :ok
  """
  @spec delete_tree(Prima.Actor.t(), Arca.Storage.path()) :: :ok | {:error, term()}
  def delete_tree(%Prima.Actor{} = actor, path) do
    mutating(actor, normalize(path), :delete_tree, [], fn
      # The whole tree: the guest objects' rows are tombstoned before the
      # bytes go, so no row is left naming an object that is gone.
      [] ->
        with :ok <- Arca.ObjectRevisions.delete_tree(actor, ["data"]),
             do: adapter([]).delete_tree(actor, [])

      p ->
        if Arca.ObjectRevisions.object_path?(p),
          do: Arca.ObjectRevisions.delete_tree(actor, p),
          else: adapter(p).delete_tree(actor, p)
    end)
  end

  @doc """
  Recursively list all leaf paths under a prefix.

  Returns full segment lists so callers can pass them straight to `get/2`.
  Order is unspecified.
  """
  @spec list_recursive(Prima.Actor.t(), Arca.Storage.path()) ::
          {:ok, [Arca.Storage.path()]} | {:error, term()}
  def list_recursive(%Prima.Actor{} = actor, path) do
    guarded(actor, normalize(path), fn
      [] -> tree(&reader(&1).list_recursive(actor, &1), &Kernel.++/2, [])
      p -> reader(p).list_recursive(actor, p)
    end)
  end

  @doc """
  Read a whole subtree as `{relative_path, binary}` pairs. Under the
  overlaid roots the overlay reads it (`Arca.Overlay.read_subtree/2`),
  resolving each unit's row once for the whole read, so one read answers
  one revision of a unit; elsewhere the shared algorithm over the routed
  adapter's `list_recursive/2` + `get/2` (`Arca.Storage.read_subtree_via/4`),
  so every adapter answers a file path the same way (`{:error, :enotdir}`).

  Memory-bounded; for large single files use `serve_to_conn/4` instead.
  """
  @spec read_subtree(Prima.Actor.t(), Arca.Storage.path()) ::
          {:ok, [{Arca.Storage.path(), binary()}]} | {:error, term()}
  def read_subtree(%Prima.Actor{} = actor, path) do
    guarded(actor, normalize(path), fn
      [] ->
        tree(
          fn [root] = p ->
            with {:ok, files} <- subtree(actor, p),
                 do: {:ok, Enum.map(files, fn {rel, bytes} -> {[root | rel], bytes} end)}
          end,
          &Kernel.++/2,
          []
        )

      p ->
        subtree(actor, p)
    end)
  end

  defp subtree(actor, path) do
    case reader(path) do
      Arca.Overlay -> Arca.Overlay.read_subtree(actor, path)
      adapter -> Arca.Storage.read_subtree_via(adapter, actor, path)
    end
  end

  @doc """
  Move the file at `src`, or every file under it, to the same place under
  `dest`, both under `data/`, at once (`Arca.ObjectRevisions.move/4`): a
  reader sees the source or the destination, never both and never
  neither. `admit:` (required), `fn dest_path, bytes -> :ok | {:error,
  reason} end`, is asked of every landing file before anything is
  marked; its refusal is the move's.

  Both paths pass the gate every write passes, the destination's around
  the source's: authorization, the storage reserve and the cap, which a
  move that adds no visible bytes meets at zero; the counters drop and the
  files feed hears both paths once the move publishes. `{:error,
  :not_movable}` for a path outside `data/`; `{:error, :changed}` when the
  source moved under the read; `{:error, :exists}`, `:enotdir` or
  `:eisdir` when something settled at the destination first.
  """
  @spec move(Prima.Actor.t(), Arca.Storage.path(), Arca.Storage.path(), keyword()) ::
          :ok | {:error, term()}
  def move(%Prima.Actor{} = actor, src, dest, opts) do
    admit = Keyword.fetch!(opts, :admit)
    src = normalize(src)
    dest = normalize(dest)

    if Arca.ObjectRevisions.object_path?(src) and Arca.ObjectRevisions.object_path?(dest) do
      mutating(actor, dest, {:create, 0}, [], fn d ->
        mutating(actor, src, {:create, 0}, [], fn s ->
          Arca.ObjectRevisions.move(actor, s, d, admit)
        end)
      end)
    else
      {:error, :not_movable}
    end
  end

  @doc """
  Copy a whole subtree from `src` to `dest` (segment prefix → segment prefix).

  Lists `src` via `list_recursive/2`, then streams each file with `get/2` +
  `put/3` under `dest`, preserving relative layout — one file in memory at a
  time. Adapter-agnostic (Local FS or object store). Content-only — the
  source is left untouched, so a *move* is a successful `copy_tree/3`
  followed by `delete_tree/2`. Returns `{:ok, copied_relatives}` in copy
  order, or the first `{:error, reason}`.

  NO rollback: a mid-copy failure leaves the files already copied in
  place. Unit-shaped copies get atomicity by going through
  `Arca.Overlay.commit_unit/4` (clean-slate + sentinel-last + rollback);
  a direct caller owns its own compensation.

  `exclude: fn relative_segments -> boolean end` skips matching files before
  their content is ever read — how `Arca.Overlay.pull_shipped/2` keeps
  build droppings (`target/`, `node_modules/`) out of athanor trees.
  `transform: fn relative_segments, content -> content end` rewrites a
  file's bytes between the read and the write — how `Compendium.Fork`
  re-stamps the manifest without holding the whole tree in memory.
  `cap:` is threaded through to each `put/4` (default `:checked`, like
  any other write). A file copied from under `data/` keeps the read
  threads its settled generation carries, joined with `threads:` in the
  destination's generation; a file copied from anywhere else carries
  `threads:` alone, none by default.
  """
  @spec copy_tree(Prima.Actor.t(), Arca.Storage.path(), Arca.Storage.path(), keyword()) ::
          {:ok, [Arca.Storage.path()]} | {:error, term()}
  def copy_tree(%Prima.Actor{} = actor, src, dest, opts \\ []) do
    exclude = Keyword.get(opts, :exclude, fn _relative -> false end)
    transform = Keyword.get(opts, :transform, fn _relative, content -> content end)
    src = normalize(src)
    dest = normalize(dest)

    with {:ok, leaves} <- list_recursive(actor, src) do
      leaves
      |> Enum.map(&Enum.drop(&1, length(src)))
      |> Enum.reject(exclude)
      |> Enum.reduce_while({:ok, []}, fn relative, {:ok, acc} ->
        case copied(actor, src ++ relative, opts) do
          {:ok, content, put_opts} ->
            case put(actor, dest ++ relative, transform.(relative, content), put_opts) do
              :ok -> {:cont, {:ok, [relative | acc]}}
              {:error, reason} -> {:halt, {:error, reason}}
            end

          # File vanished between list and read — skip; concurrent delete is
          # unusual but not an error condition for a tree copy.
          {:error, :not_found} ->
            {:cont, {:ok, acc}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, copied} -> {:ok, Enum.reverse(copied)}
        {:error, _} = error -> error
      end
    end
  end

  # A copied file's bytes and the options its write carries: the source's
  # settled read threads joined with the caller's, where the source is a
  # guest object.
  defp copied(actor, path, opts) do
    put_opts = Keyword.take(opts, [:cap, :threads])

    if Arca.ObjectRevisions.object_path?(path) do
      with {:ok, content, threads} <-
             guarded(actor, path, &Arca.ObjectRevisions.read(actor, &1)) do
        writer = Keyword.get(opts, :threads, [])
        {:ok, content, Keyword.put(put_opts, :threads, threads ++ writer)}
      end
    else
      with {:ok, content} <- get(actor, path), do: {:ok, content, put_opts}
    end
  end

  @doc """
  Replace the directory tree at `path` with `files` —
  `{relative_path, content}` pairs, `content` as bytes or a zero-arity
  function answering `{:ok, bytes}` or `{:error, reason}`, resolved one
  file at a time.

  A reader sees the tree that was at `path` until the new one is whole,
  then the new one: the adapter stages the files where no reader looks and
  swaps them in (`c:Arca.Storage.replace_tree/3`, which states each
  adapter's exact guarantee). A failure before the swap answers its error
  and leaves the tree at `path` as it was. An adapter that cannot hide a
  partial tree refuses with `{:error, :atomic_replace_unsupported}` and
  writes nothing. A write under `path` made during the replacement waits
  for the swap and lands in the new tree, or was made before it and went
  with the old one: the adapter holds the tree against every writer
  beneath it while it swaps. Replacing a UNIT's tree is not this call:
  a unit is replaced whole by its commit (`Arca.Overlay.commit_unit/4`),
  which publishes by its row and needs no tree swap of the adapter.

  `cap:` (required) — `{:checked, bytes}` checks `bytes`, the replacement's
  size, against the athanor's storage cap before anything is staged;
  `:exempt` states an uncapped call site. `{:error, :reserved_name}` when
  `path` or a relative path names the `.tmp.<n>` shape, and
  `{:error, :invalid_path}` for an empty relative path, besides the
  refusals every write answers. A replacement drops the cached usage
  counters, so the next cap check measures the tree afresh. Guest objects
  settle one path at a time (`Arca.ObjectRevisions`), so no tree of them
  can be swapped in whole: `path` at or under `data/`, and the whole tree,
  refuse with `{:error, :atomic_replace_unsupported}` and write nothing.
  """
  @spec replace_tree(
          Prima.Actor.t(),
          Arca.Storage.path(),
          [Arca.Storage.tree_file()],
          keyword()
        ) :: :ok | {:error, term()}
  def replace_tree(%Prima.Actor{} = actor, path, files, opts) when is_list(files) do
    path = normalize(path)
    files = Enum.map(files, fn {rel, content} when is_list(rel) -> {normalize(rel), content} end)

    cond do
      path == [] or Arca.ObjectRevisions.object_path?(path) ->
        {:error, :atomic_replace_unsupported}

      Enum.any?(files, &match?({[], _content}, &1)) ->
        {:error, :invalid_path}

      reserved_name?(path) or Enum.any?(files, fn {rel, _content} -> reserved_name?(rel) end) ->
        {:error, :reserved_name}

      true ->
        mutating(actor, path, :replace_tree, opts, fn p ->
          adapter(p).replace_tree(actor, p, files)
        end)
    end
  end

  @doc """
  Make a directory exist at a tenant path, holding nothing — every folder
  of a fresh athanor from the first day (`ensure_roots/1`). Not a write of
  bytes: nothing is capped or counted, and the reserved roots are not
  refused — a directory carries no bytes a row could name. Refused like
  any path outside the tenant roster; seed media stays read-only.
  """
  @spec ensure_dir(Prima.Actor.t(), Arca.Storage.path()) :: :ok | {:error, term()}
  def ensure_dir(%Prima.Actor{} = actor, path) do
    path = normalize(path)

    cond do
      Arca.Storage.classify(path) != :tenant -> {:error, :forbidden}
      path == [] -> {:error, :invalid_path}
      # A directory carries no bytes, so `objects/` is made like any root.
      true -> authorized(actor, path, fn p -> adapter(p).ensure_dir(actor, p) end)
    end
  end

  @doc """
  Make every tenant root of the context's athanor exist — the folder
  structure a person browses, laid at provisioning and healed at boot.
  """
  @spec ensure_roots(Prima.Actor.t()) :: :ok | {:error, term()}
  def ensure_roots(%Prima.Actor{} = actor) do
    Enum.reduce_while(Arca.Storage.tenant_roots(), :ok, fn root, :ok ->
      case ensure_dir(actor, [root]) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {root, reason}}}
      end
    end)
  end

  @doc """
  Stream a stored object to a `Plug.Conn`.

  Caller owns Content-Type, CSP, and caching headers; the adapter handles
  the body transfer. Returns `{:ok, conn}` or `{:error, term()}`.
  """
  @spec serve_to_conn(Plug.Conn.t(), Prima.Actor.t(), Arca.Storage.path(), keyword()) ::
          {:ok, Plug.Conn.t()} | {:error, term()}
  def serve_to_conn(conn, %Prima.Actor{} = actor, path, opts \\ []) do
    guarded(actor, normalize(path), fn p -> reader(p).serve_to_conn(conn, actor, p, opts) end)
  end

  @doc """
  Reclaim stale atomic-write temp files in `instance`'s storage, if its
  adapter has any to reclaim — `c:Arca.Storage.sweep_stale_tmp/1` is
  optional, and an adapter without in-flight artifacts (an object store)
  answers `{:ok, 0}` here without being asked.
  """
  @spec sweep_stale_tmp(Prima.Instance.t()) ::
          {:ok, non_neg_integer()} | {:error, :instance_closed | term()}
  def sweep_stale_tmp(%Prima.Instance{} = instance) do
    Arca.Instance.bind(instance, fn ->
      adapter = Arca.Storage.configured_adapter()

      if Code.ensure_loaded?(adapter) and function_exported?(adapter, :sweep_stale_tmp, 1) do
        adapter.sweep_stale_tmp(Arca.Storage.stale_tmp_max_age_seconds())
      else
        {:ok, 0}
      end
    end)
  end

  # One spelling per object: every PUBLIC entry point flattens multi-level
  # string segments (`"a/b"` → `["a", "b"]`, split artifacts dropped)
  # exactly once, before any gate — so the two adapters (one joins with
  # the filesystem, one joins into a key) can never disagree about which
  # object a path names, and every gate (depth, reserved names, overlay)
  # sees the real shape. `guarded/3`, `mutating/4` and the `bare_*`
  # helpers assume normalized input. `Prima.PathSafety` still refuses a
  # bare `""` at the adapter, for callers that reach one directly.
  defp normalize(segments) when is_list(segments) do
    Enum.flat_map(segments, fn
      segment when is_binary(segment) -> segment |> String.split("/") |> Enum.reject(&(&1 == ""))
      other -> [other]
    end)
  end

  # `put`/`append` may not name a `.tmp.N` segment at ANY level: that
  # suffix is the Local adapter's in-flight write marker, and Local hides
  # it from listings and the usage walk at every depth — a caller-chosen
  # tmp name (leaf or directory) would be a hidden, uncounted object the
  # sweeper cannot reclaim, and the S3 adapter would disagree about all
  # three. Archive ingresses store remote-controlled paths, so this gate
  # is also what keeps a hostile tarball from planting an invisible
  # subtree. Reserving the shape keeps it meaning exactly one thing.
  defp reserved_name?(path) do
    Enum.any?(path, &Arca.Storage.tmp_name?/1)
  end

  # Every entry point runs the reserved-root gate before touching the
  # adapter: the seed bundle and the global roots are the server's own, and
  # every tenant path takes its athanor from the context — there is no path
  # spelling that reaches another athanor's bytes.
  defp guarded(actor, path, fun),
    do: authorized(actor, path, fn path -> with :ok <- not_objects(path), do: fun.(path) end)

  defp authorized(actor, path, fun) do
    with :ok <- resolved(actor, path),
         :ok <- Arca.Storage.authorize_path(actor, path) do
      bound(actor, fn -> fun.(path) end)
    end
  end

  # The storage and rows a call reaches are its actor's CYFR's: the
  # adapter, the guest-object rows and the accounting resolve their roots
  # from the binding (`Arca.Storage.storage!/0`). `authorized/3`,
  # `mutating/5` and `written/6` are the chokepoints every entry point
  # passes, so each binds; a nested bind of the same CYFR is free.
  defp bound(%Prima.Actor{instance: instance}, fun), do: Arca.Instance.bind(instance, fun)

  # The generation objects are read and written only by
  # `Arca.ObjectRevisions`, at the key a row names: no caller reaches a
  # pending or retired generation's bytes by naming the root.
  defp not_objects(path), do: if(objects?(path), do: {:error, :forbidden}, else: :ok)

  defp objects?([root | _]), do: root == Arca.ObjectRevisions.objects_root()
  defp objects?([]), do: false

  # A write: the bytes it adds to what the path visibly held are what the
  # cap admits (a guest object's replacement charges its delta, an append
  # its suffix), and a guest object is written by generation, marked and
  # settled here or, carrying the mark of a guest's attempt, stored for
  # that attempt to settle.
  defp written(actor, path, op, content, opts, store),
    do: bound(actor, fn -> bound_written(actor, path, op, content, opts, store) end)

  defp bound_written(actor, path, op, content, opts, store) do
    mark = Keyword.get(opts, :mark)

    cond do
      Arca.ObjectRevisions.object_path?(path) ->
        mutating(actor, path, {:create, admitted(actor, path, op, content, mark)}, opts, fn p ->
          object_write(actor, p, op, content, mark, opts)
        end)

      mark != nil ->
        raise ArgumentError, "mark: is only for a path under data/"

      true ->
        mutating(actor, path, {:create, byte_size(content)}, opts, store)
    end
  end

  defp object_write(actor, path, _op, content, %Arca.ObjectRevisions.Mark{} = mark, _opts) do
    if mark.segments == path,
      do: Arca.ObjectRevisions.store(actor, mark, content),
      else: raise(ArgumentError, "mark: names another path")
  end

  defp object_write(actor, path, op, content, nil, opts),
    do: Arca.ObjectRevisions.write(actor, path, op, content, Keyword.take(opts, [:threads]))

  # The visible delta (ruling 32): an append its suffix, a replacement its
  # bytes less the settled bytes it replaces, a new path its bytes. A size
  # that cannot be read charges the whole content, the side that refuses.
  defp admitted(_actor, _path, :append, content, _mark), do: byte_size(content)

  defp admitted(_actor, _path, _op, content, %Arca.ObjectRevisions.Mark{} = mark),
    do: byte_size(content) - mark.visible_bytes

  defp admitted(actor, path, _op, content, nil) do
    case Arca.ObjectRevisions.visible_size(actor, path) do
      {:ok, %{bytes: bytes}} -> byte_size(content) - bytes
      {:error, _unread} -> byte_size(content)
    end
  end

  # What a read of `path` is asked of: the guest-object rows under `data/`,
  # the routed adapter elsewhere.
  defp reader(path) do
    if Arca.ObjectRevisions.object_path?(path), do: Arca.ObjectRevisions, else: adapter(path)
  end

  # A tenant path is resolved under the ACTOR's athanor and no other, so
  # an actor carrying none names no tree at all: refuse here, once, before
  # any adapter is asked, rather than let `Arca.Storage.tenant_segments/1`
  # raise from underneath. The empty string is refused with nil
  # (`athanor_ready?/1`): it is an identity that was never resolved, and
  # admitting it would name a directory called "" under the tenant root.
  #
  # The global and seed roots carry no athanor, which is why this asks the
  # path first: the server's own actor legitimately holds none, and
  # `authorize_path/2` is the gate that decides whether it may touch them.
  defp resolved(actor, path) do
    if Arca.Storage.classify(path) == :tenant and not Arca.Storage.athanor_ready?(actor),
      do: {:error, :no_athanor},
      else: :ok
  end

  # Seed media is read-only at this seam, whatever the context: a shipped
  # copy is read from the seed and written into the athanor, so a write
  # here is always a bug — and letting one through would mutate the
  # tracked repo tree or the operator's mount.
  #
  # For everything else: a write anywhere in the athanor's tree changes
  # what the storage cap measures, and that total is cached because walking
  # the tree on every guest write is the cost the cap was written to avoid.
  # Accounting here rather than in each writer means a new writer cannot
  # forget — every mutation already passes through. Globals are not tenant
  # bytes and touch nothing.
  defp mutating(actor, path, kind, opts, fun) do
    with :ok <- resolved(actor, path) do
      bound(actor, fn -> mutating_resolved(actor, path, kind, opts, fun) end)
    end
  end

  defp mutating_resolved(actor, path, kind, opts, fun) do
    cond do
      Arca.Storage.classify(path) == :seed ->
        {:error, :seed_read_only}

      # Reserved tenant roots mutate only within `with_internal_writes/1`:
      # the bytes a payload row names by digest are the store's to write.
      # Reads use ordinary tenant access checks.
      List.first(path) in Arca.Storage.reserved_roots() and
          not Arca.Overlay.internal_writes?() ->
        {:error, :forbidden}

      # A put/append/delete at depth 0 or 1 names the athanor root or a
      # scope root — directories, never objects. On Local, a put there
      # would rename a regular file over where the tree root belongs,
      # permanently ENOTDIR-ing the tenant. `delete_tree` is exempt: the
      # whole tree (`[]` — the purge) and a whole scope are exactly what
      # it is for. Runs on the normalized path, so a multi-level string
      # segment (`"data/notes.txt"`) counts as its real depth.
      kind != :delete_tree and length(path) < 2 ->
        {:error, :invalid_path}

      match?({:create, _}, kind) and reserved_name?(path) ->
        {:error, :reserved_name}

      # Below the storage reserve's mark nothing new lands in an athanor's
      # tree, the store's own writes included: the freed reserve is kept
      # for the authority-reducing changes the gate still admits, which
      # write rows (`Arca.StorageReserve`). A delete still reclaims space.
      kind not in [:delete, :delete_tree] and Arca.Storage.classify(path) == :tenant and
          Arca.StorageReserve.depleted?(actor.instance) ->
        {:error, Arca.StorageReserve.refusal()}

      true ->
        # The write shapes of the seeded roots and their `:bundled`
        # refusal live inside the `Arca.Overlay` decorator's own
        # callbacks — this seam only gates, checks, dispatches and
        # accounts.
        # Accounting is universal — every tenant write lands here, so a
        # new writer cannot forget — and the cap check rides the same
        # chokepoint (`check_cap/4` below): checked by default, exempt
        # only where a call site says so. `Arca.Usage` owns the cache
        # discipline, `Prima.Caps.check_storage/2` the policy.
        with :ok <- check_cap(actor, path, kind, opts) do
          result = guarded(actor, path, fun)
          accounted = accounted(path, kind, opts)
          Arca.Usage.account(actor, path, accounted, result)

          if accounted == :settled and result == :ok,
            do: Arca.ObjectRevisions.announce(actor, path)

          result
        end
    end
  end

  # A guest object's write changes what is visible only at its settlement:
  # a stored mark accounts nothing (its attempt's settlement does), and a
  # write, delete or tree delete under `data/` that settled here drops the
  # counters, so the next read loads them from the rows.
  defp accounted(path, kind, opts) do
    cond do
      not Arca.ObjectRevisions.object_path?(path) -> kind
      Keyword.has_key?(opts, :mark) -> :marked
      true -> :settled
    end
  end

  # The storage-cap gate: every tenant-scoped create is checked unless its
  # call site states `cap: :exempt` — the same visible-policy shape as
  # `Arca.Overlay.commit_unit/4`, with the default on the protective side
  # so a writer that states nothing is capped. Deletes reclaim space and
  # carry no policy; globals are not tenant bytes; the overlay's internal
  # writes were checked at unit level by `commit_unit/4` (its cap is a
  # required argument) and must not be re-checked per file.
  defp check_cap(actor, path, {:create, bytes}, opts) do
    if Arca.Storage.classify(path) == :tenant and not Arca.Overlay.internal_writes?() do
      case Keyword.get(opts, :cap, :checked) do
        # A write that adds no bytes (a guest object replaced by fewer)
        # checks nothing.
        :checked when bytes <= 0 ->
          :ok

        :checked ->
          Prima.Caps.check_storage(actor, bytes)

        :exempt ->
          :ok

        other ->
          raise ArgumentError,
                "cap: must be :checked or :exempt, got #{Prima.LoggerContext.shape(other)}"
      end
    else
      :ok
    end
  end

  # A replacement states its size with its policy, since its contents may
  # not be resolved until it is staged.
  defp check_cap(actor, path, :replace_tree, opts) do
    case Keyword.fetch!(opts, :cap) do
      {:checked, bytes} when is_integer(bytes) and bytes >= 0 ->
        if Arca.Storage.classify(path) == :tenant and not Arca.Overlay.internal_writes?(),
          do: Prima.Caps.check_storage(actor, bytes),
          else: :ok

      :exempt ->
        :ok

      other ->
        raise ArgumentError,
              "cap: must be {:checked, bytes} or :exempt, got #{Prima.LoggerContext.shape(other)}"
    end
  end

  defp check_cap(_ctx, _path, _kind, _opts), do: :ok

  # Seed media is server install media read straight from local disk
  # (the one seed tree, `:seed_path` — `Arca.Storage.seed_roots/0`), whatever
  # the CYFR's storage is: an object-store deployment provisions athanors
  # from the shipped media without the bucket ever holding a copy.
  # Every other path goes through the `Arca.Overlay` decorator (the write
  # shapes of a unit, the `:bundled` refusal — wrapping the bound CYFR's
  # adapter), which delegates verbatim for paths outside the overlaid
  # roots — one routing decision instead of a per-root classification.
  defp adapter(["seed" | _]), do: Arca.Adapters.Local
  defp adapter(_path), do: Arca.Overlay
end
