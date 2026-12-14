# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.EntryStorage do
  @moduledoc """
  Storage operations for the Compendium's entries.

  Provides CRUD operations for the `entries` table via the
  `Arca.Schemas.Entry` schema. An entry is keyed by its publisher,
  kind, name and version; the kind is its letter
  (`Prima.EntryRef.kinds/0`), `"r"` a reagent and `"t"` a tincture,
  and every read, write and removal that names a kind names that letter.
  Reads return each row as a plain map (`Arca.Data`); the `Compendium`
  layer normalizes them into its own document representation (which it
  also builds from remote-registry responses).

  All public functions take a `%Prima.Actor{}` as the first argument
  to enforce tenant isolation via `where_tenant/3`.

  The rows are the `entries` root's projection: what the tree derives
  is written by `replace_projection/3`, against a snapshot of that root,
  and acknowledged in the same transaction. `put_entry/3`,
  `insert_entry/3` and `delete_entry/5` are the direct writes of
  the ingresses whose rows the tree cannot derive (a publish, a pull) and
  of an explicit removal.

  A row a provisioning attempt writes — a fill's dependency pull —
  carries the attempt's claim (`:claim` in `put_entry/3`'s and
  `insert_entry/3`'s opts, `%{owner: owner, fence: fence, slot:
  slot}`): the write's own transaction verifies that slot and holds that
  claim (`Arca.ProvisioningClaims.hold?/4`) before the row moves, and an
  attempt that lost either writes nothing and answers
  `{:error, :not_owner}`. A row a person's publish or pull writes names no
  claim.
  """

  import Ecto.Query
  import Arca.QueryHelpers, only: [where_tenant: 2]

  alias Arca.Schemas.Entry
  alias Arca.StorageProjectionChanges

  # The entry tree's root, which names its projection root.
  @entries_root hd(Prima.EntryPath.base_prefix())

  @typedoc """
  Which rows a projection removes: every row of one kind, publisher, name
  and version, narrowed to one `source` when it is given. A removal always
  names its kind: a name and version can stand under both kinds.
  """
  @type removal :: %{
          required(:kind) => String.t(),
          required(:publisher) => String.t(),
          required(:name) => String.t(),
          required(:version) => String.t(),
          optional(:source) => String.t() | nil
        }

  @doc """
  Get an entry of `kind` by name and version, of `publisher` when one is
  given (nil for any publisher).

  Returns `{:ok, row}` or `{:error, :not_found}`.
  """
  def get_entry(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        name,
        version,
        publisher,
        kind
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(name) and is_binary(version) do
    # `limit: 1` over a filter that may match two rows (one kind's
    # name:version under two publishers, when no publisher is given) — the
    # order_by keeps the pick deterministic.
    query =
      from(c in Entry,
        where: c.name == ^name and c.version == ^version,
        order_by: [desc: c.inserted_at, asc: c.id],
        limit: 1
      )
      |> where_tenant(actor)

    query = if publisher, do: from(c in query, where: c.publisher == ^publisher), else: query
    query = from(c in query, where: c.kind == ^kind)

    rescuing_db(actor, "get_entry", fn ->
      case Arca.Repo.one(query) do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
  end

  def get_entry(%Prima.Actor{}, _name, _version, _publisher, _kind),
    do: {:error, :no_athanor}

  @doc """
  Hold an installed release of the entry `publisher`, `kind` and `name`
  in the actor's athanor that declares the action `action` under exactly
  `digest` (`Prima.Manifest.Asks.digest/1` of its name and title), inside
  the caller's transaction and until it ends: `:ok` when one does,
  `{:error, :not_found}` when none does, whatever else is installed. Any
  reagent may declare actions (`Prima.Manifest.Asks`), so a kind whose
  manifests declare none holds nothing.

  A standing answer is written only while this holds, inside its own
  write (`Arca.Questions.put_standing/3`'s and `Arca.Questions.answer/5`'s
  `verify`): the declaration itself is read under the hold, not a
  release's coordinates, so a release removed, or removed and published
  again under the same version with other words, fails it. A removal
  that comes while the answer is written waits for it and then sees what
  it wrote, which it deletes with the last release of its kind. The
  caller's transaction holds the database's one write lock from its
  start, so the read is the hold: a removal
  (`Arca.Questions.lock_entry!/3`) and a publication, which rewrites a
  release in place, each run wholly before it or after it ends.
  """
  @spec hold_declaring(
          Prima.Actor.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: :ok | {:error, :not_found}
  # arca:db-raise-ok inside the caller's transaction
  def hold_declaring(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        publisher,
        kind,
        name,
        action,
        digest
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(publisher) and
             is_binary(kind) and is_binary(name) and is_binary(action) and is_binary(digest) do
    Arca.Repo.Errors.bound!(actor)

    query =
      from(c in Entry,
        where: c.name == ^name and c.publisher == ^publisher and c.kind == ^kind,
        select: c.manifest
      )
      |> where_tenant(actor)

    if Enum.any?(Arca.Repo.all(query), &declares?(&1, action, digest)),
      do: :ok,
      else: {:error, :not_found}
  end

  # A stored manifest declares `action` under exactly `digest`; one that
  # does not decode declares nothing.
  defp declares?(manifest, action, digest) do
    case Prima.Manifest.decode_strict(manifest) do
      {:ok, decoded} ->
        decoded
        |> Prima.Manifest.Asks.from_manifest()
        |> Enum.any?(&(&1.name == action and Prima.Manifest.Asks.digest(&1) == digest))

      {:error, :malformed_manifest} ->
        false
    end
  end

  @doc """
  Get an entry by its artifact's digest (SHA256 hash).

  Returns `{:ok, row}` or `{:error, :not_found}`.
  This is a direct index lookup, avoiding O(n) scan of all entries.
  """
  def get_by_digest(%Prima.Actor{athanor_id: athanor_id} = actor, digest)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(digest) do
    query =
      from(c in Entry, where: c.digest == ^digest, limit: 1)
      |> where_tenant(actor)

    rescuing_db(actor, "get_by_digest", fn ->
      case Arca.Repo.one(query) do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
  end

  def get_by_digest(%Prima.Actor{}, _digest), do: {:error, :no_athanor}

  @doc """
  Save or update an entry.

  Uses ON CONFLICT for upsert behavior on the entry's key (publisher,
  kind, name and version). Persists already-validated attributes —
  entry-identity validation is the registry's responsibility
  (`Compendium.Registry`), not the storage layer's. Ensures tenant fields
  from the context.
  """
  def put_entry(actor, attrs, opts \\ [])

  def put_entry(%Prima.Actor{athanor_id: athanor_id} = actor, attrs, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) and is_list(opts) do
    attrs = attrs |> validate_source!() |> then(&ensure_tenant_fields(actor, &1))

    rescuing_db(actor, "put_entry", fn ->
      under_claim(actor, Keyword.get(opts, :claim), fn -> do_put_entry(attrs) end)
    end)
  end

  def put_entry(%Prima.Actor{}, _attrs, _opts), do: {:error, :no_athanor}

  # A direct row write, inside a locking transaction that first holds the
  # attempt's claim and verifies its slot when the write names one. With
  # none, the write stands on its own, as a person's does.
  defp under_claim(_actor, nil, write), do: write.()

  defp under_claim(actor, %{owner: owner, fence: fence, slot: slot}, write) do
    Arca.Repo.locking_transaction(fn ->
      if Arca.ProvisioningClaims.hold?(actor, owner, fence, slot) do
        write.() |> Arca.Repo.committed()
      else
        Arca.Repo.rollback(:not_owner)
      end
    end)
    |> case do
      {:ok, written} -> {:ok, written}
      {:error, _} = refused -> refused
    end
  end

  # arca:unscoped-ok the attrs arrive with the athanor set by the caller-facing entry (ensure_tenant_fields).
  defp do_put_entry(attrs) do
    Arca.Repo.insert_all(
      Entry,
      [attrs],
      on_conflict:
        {:replace,
         [
           :description,
           :tags,
           :category,
           :license,
           :digest,
           :release_digest,
           :size,
           :exports,
           :functions,
           :imports,
           :manifest,
           :publisher_id,
           :source,
           :signature_verified,
           :signer_identity,
           :signer_issuer,
           :updated_at
         ]},
      conflict_target: [:athanor_id, :publisher, :kind, :name, :version]
    )
    |> case do
      {1, _} -> {:ok, attrs}
      {0, _} -> {:ok, attrs}
      error -> {:error, error}
    end
  end

  @doc """
  Replace the rows the `entries` root's projection derives, against
  `token`, that root's snapshot (`Arca.StorageProjectionChanges.snapshot/3`):
  in one transaction the rows each `delete:` removal names go, each
  `put:` row is written (an upsert on its identity, as `put_entry/3`),
  and every unit the token names that is ready is acknowledged — the
  root's epoch too, when all of them are. A row removed here went with
  its unit, not by its person's uninstall, so the standing answers given
  for its entry stay (`delete_entry/5` forgets them).
  Removals are made before puts.

  The transaction holds the root's row and the token's unit rows first
  (`Arca.StorageProjectionChanges.replace/4`): a change the token did not
  see — a unit created after the snapshot included — writes nothing and
  answers `{:error, :generation_conflict}`, so the rows and their
  acknowledgment commit together or not at all. A token of another
  athanor is `{:error, :cross_tenant}`. Answers the rows written and the
  rows removed, as they stood.
  """
  @spec replace_projection(
          Prima.Actor.t(),
          StorageProjectionChanges.token(),
          %{put: [map()], delete: [removal()]}
        ) ::
          {:ok, %{put: [map()], deleted: [map()]}}
          | {:error,
             :no_athanor
             | :cross_tenant
             | :invalid_token
             | :generation_conflict
             | :database_error
             | :instance_closed}
  def replace_projection(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        token,
        %{put: puts, delete: removals}
      )
      when is_binary(athanor_id) and athanor_id != "" and is_map(token) and is_list(puts) and
             is_list(removals) do
    puts =
      Enum.map(
        puts,
        &(&1 |> validate_source!() |> then(fn row -> ensure_tenant_fields(actor, row) end))
      )

    rescuing_db(actor, "replace_projection", fn ->
      StorageProjectionChanges.replace(actor, @entries_root, token, fn ->
        Arca.Questions.lock_entries!(actor, Enum.map(removals, &{&1.publisher, &1.name}))
        deleted = Enum.flat_map(removals, &remove_matching!(actor, &1))
        Enum.each(puts, &do_put_entry/1)
        %{put: puts, deleted: deleted}
      end)
    end)
  end

  def replace_projection(%Prima.Actor{}, _token, _rows), do: {:error, :no_athanor}

  # The rows as they stood, then gone.
  defp remove_matching!(
         actor,
         %{kind: kind, publisher: publisher, name: name, version: version} = removal
       )
       when is_binary(kind) do
    query =
      from(c in Entry,
        where:
          c.kind == ^kind and c.publisher == ^publisher and c.name == ^name and
            c.version == ^version
      )
      |> where_tenant(actor)

    query =
      case Map.get(removal, :source) do
        nil -> query
        source -> from(c in query, where: c.source == ^source)
      end

    case Arca.Repo.all(query) do
      [] ->
        []

      rows ->
        ids = Enum.map(rows, & &1.id)
        Arca.Repo.delete_all(from(c in Entry, where: c.id in ^ids) |> where_tenant(actor))
        rows
    end
  end

  @doc """
  Insert a new entry, failing if it already exists.

  Uses `ON CONFLICT DO NOTHING` to atomically detect duplicates.
  Returns `{:ok, attrs}` on success, `{:error, :already_exists}` if the
  athanor/publisher/kind/name/version combination already exists.
  """
  def insert_entry(actor, attrs, opts \\ [])

  # arca:unscoped-ok ensure_tenant_fields/2 stamps the context's athanor onto the row before the write.
  def insert_entry(%Prima.Actor{athanor_id: athanor_id} = actor, attrs, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) and is_list(opts) do
    attrs = attrs |> validate_source!() |> then(&ensure_tenant_fields(actor, &1))

    rescuing_db(actor, "insert_entry", fn ->
      under_claim(actor, Keyword.get(opts, :claim), fn ->
        case Arca.Repo.insert_all(Entry, [attrs], on_conflict: :nothing) do
          {1, _} -> {:ok, attrs}
          {0, _} -> {:error, :already_exists}
          error -> {:error, error}
        end
      end)
    end)
  end

  def insert_entry(%Prima.Actor{}, _attrs, _opts), do: {:error, :no_athanor}

  # The closed source roster (`Prima.EntrySource.values/0`), enforced
  # where rows are WRITTEN — an unrostered value would silently skew
  # provenance derivation and the signature verifier's fail-closed
  # branch. A raise, not a tuple: every legitimate ingress already
  # speaks the roster, so an outsider value is programmer error.
  defp validate_source!(attrs) do
    source = Map.get(attrs, :source) || Map.get(attrs, "source")

    unless source in Prima.EntrySource.values() do
      raise ArgumentError,
            "unknown entry source #{Prima.LoggerContext.shape(source)}; " <>
              "the roster is #{inspect(Prima.EntrySource.values())}"
    end

    attrs
  end

  @doc """
  Delete an entry of `kind` by name and version, of `publisher` when one
  is given (nil for any publisher): a person's uninstall. In the same
  transaction the standing answers of its publisher, kind and name go
  once no release of them is installed (`Arca.Questions.delete_entry!/4`),
  whether or not the row was still there: the reconciler may have removed
  it with its unit between the uninstall's deletion of the files and
  this call. `forget_answers: false` keeps them: the person was told
  another version stays and nothing else goes.

  A tincture's (`"t"`) active shares go in the same transaction once no
  release of its publisher and name is installed
  (`Arca.Shares.revoke_by_tincture!/3`): a share confirmed while the
  uninstall ran never outlives the tincture, and none is made after it.
  Answers `{:ok, revoked}`, the shares revoked and their visits, with
  `forgotten`, how many standing answers it forgot.
  """
  def delete_entry(actor, name, version, publisher, kind, opts \\ [])

  def delete_entry(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        name,
        version,
        publisher,
        kind,
        opts
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(name) and is_binary(version) do
    forget? = Keyword.get(opts, :forget_answers, true)

    query =
      from(c in Entry, where: c.name == ^name and c.version == ^version)
      |> where_tenant(actor)

    query = if publisher, do: from(c in query, where: c.publisher == ^publisher), else: query
    query = from(c in query, where: c.kind == ^kind)

    rescuing_db(actor, "delete_entry", fn ->
      {:ok, revoked} =
        Arca.Repo.locking_transaction(fn ->
          locked = lock_removing!(actor, name, publisher, query)
          removing = query |> where([c], c.publisher in ^locked) |> Arca.Repo.all()
          ids = Enum.map(removing, & &1.id)
          Arca.Repo.delete_all(from(c in Entry, where: c.id in ^ids) |> where_tenant(actor))

          forgotten =
            if forget?,
              do:
                forget_answers!(
                  actor,
                  for(p <- locked, do: %{publisher: p, kind: kind, name: name})
                ),
              else: 0

          Map.put(unshare_last!(actor, kind, name, locked), :forgotten, forgotten)
        end)

      {:ok, revoked}
    end)
  end

  def delete_entry(%Prima.Actor{}, _name, _version, _publisher, _kind, _opts),
    do: {:error, :no_athanor}

  # The shares of each locked publisher's tincture of `name` no release of
  # which remains, revoked in the caller's transaction.
  defp unshare_last!(actor, "t", name, publishers) do
    publishers
    |> Enum.reject(&remaining_in_tx?(actor, name, &1, "t"))
    |> Enum.map(&Arca.Shares.revoke_by_tincture!(actor, &1, name))
    |> Enum.reduce(%{share_ids: [], frames: [], shares: []}, fn one, all ->
      %{
        share_ids: all.share_ids ++ one.share_ids,
        frames: all.frames ++ one.frames,
        shares: all.shares ++ one.shares
      }
    end)
  end

  defp unshare_last!(_actor, _kind, _name, _publishers),
    do: %{share_ids: [], frames: [], shares: []}

  defp remaining_in_tx?(actor, name, publisher, kind) do
    from(c in Entry,
      where: c.name == ^name and c.publisher == ^publisher and c.kind == ^kind,
      select: c.id
    )
    |> where_tenant(actor)
    |> Arca.Repo.exists?()
  end

  @doc """
  Check if any versions of an entry exist for the given name, publisher,
  kind and tenant. Used during an entry's removal to determine if its
  name-level grants/policies, which its kind keys too, should be cleaned
  up.
  """
  def has_remaining_versions?(%Prima.Actor{athanor_id: athanor_id} = actor, name, publisher, kind)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(name) and
             is_binary(publisher) and is_binary(kind) do
    query =
      from(c in Entry,
        where: c.name == ^name and c.publisher == ^publisher and c.kind == ^kind,
        select: c.id,
        limit: 1
      )
      |> where_tenant(actor)

    # Fail safe: on a store outage or a closed opening assume versions
    # remain, so name-level grants/policies are never deleted on an
    # unanswerable read.
    Arca.Repo.Errors.on_file(actor, "EntryStorage.has_remaining_versions?", true, fn ->
      Arca.Repo.one(query) != nil
    end)
  end

  def has_remaining_versions?(%Prima.Actor{}, _name, _publisher, _kind),
    do: Arca.QueryHelpers.no_athanor!("Arca.EntryStorage.has_remaining_versions?/4")

  # A removal's first step: the lock of every name it may remove a
  # release of (`Arca.Questions.lock_entry!/3`, which says why), before
  # it reads a release. A removal that names no publisher reads which
  # publishers it matches to name them, then reads its rows again under
  # the locks, of those publishers only: one that appeared in between is
  # unlocked here and left for a later removal. Answers the publishers
  # locked.
  # arca:db-raise-ok inside the caller's transaction
  defp lock_removing!(actor, name, publisher, _query) when is_binary(publisher) do
    :ok = Arca.Questions.lock_entry!(actor, publisher, name)
    [publisher]
  end

  defp lock_removing!(actor, name, nil, query) do
    publishers = query |> select([c], c.publisher) |> distinct(true) |> Arca.Repo.all()
    :ok = Arca.Questions.lock_entries!(actor, Enum.map(publishers, &{&1, name}))
    publishers
  end

  # An uninstall's last step, under the name's lock, once its removal is
  # applied: an entry's standing answers go when no release of its
  # publisher, kind and name is installed, so an entry of another kind and
  # the same name keeps its own. Nothing commits between the removal and
  # this read, so a release published again after it finds no answer of
  # the one removed.
  # arca:db-raise-ok inside the caller's transaction
  defp forget_answers!(actor, removed) do
    removed
    |> Enum.map(&{&1.publisher, &1.kind, &1.name})
    |> Enum.uniq()
    |> Enum.reject(fn {publisher, kind, name} -> installed?(actor, publisher, kind, name) end)
    |> Enum.map(fn {publisher, kind, name} ->
      Arca.Questions.delete_entry!(actor, publisher, kind, name)
    end)
    |> Enum.sum()
  end

  # arca:db-raise-ok inside the caller's transaction
  defp installed?(actor, publisher, kind, name) do
    from(c in Entry,
      where: c.name == ^name and c.publisher == ^publisher and c.kind == ^kind,
      select: c.id,
      limit: 1
    )
    |> where_tenant(actor)
    |> Arca.Repo.one()
    |> is_binary()
  end

  @doc """
  List entries with optional filters.

  ## Options

  - `:name` - Filter by exact name
  - `:kind` - Filter by kind, its letter (`"r"` a reagent, `"t"` a tincture)
  - `:query` - Text search in name/description
  - `:category` - Filter by category
  - `:limit` - Max results (default 100); `:none` returns every row —
    callers that feed completeness-sensitive answers (provenance maps,
    prune) must use it, a page here silently truncates
  """
  def list_entries(actor, opts \\ [])

  def list_entries(%Prima.Actor{athanor_id: athanor_id} = actor, opts)
      when is_binary(athanor_id) and athanor_id != "" do
    limit = Keyword.get(opts, :limit, 100)

    # Stable baseline ordering so row order (and thus limit truncation) is
    # deterministic. Semver-aware "latest" cannot be expressed in SQL —
    # callers that need it sort in Elixir (Prima.EntryRow.latest_of/1);
    # this order_by only removes the store's own nondeterminism.
    query =
      from(c in Entry,
        order_by: [desc: c.inserted_at, asc: c.name, asc: c.version, asc: c.id]
      )
      |> where_tenant(actor)

    query =
      if limit == :none do
        query
      else
        from(c in query, limit: ^limit)
      end

    query =
      if name = Keyword.get(opts, :name) do
        from(c in query, where: c.name == ^name)
      else
        query
      end

    query =
      if kind = Keyword.get(opts, :kind) do
        from(c in query, where: c.kind == ^kind)
      else
        query
      end

    query =
      if category = Keyword.get(opts, :category) do
        from(c in query, where: c.category == ^category)
      else
        query
      end

    query =
      if source = Keyword.get(opts, :source) do
        from(c in query, where: c.source == ^source)
      else
        query
      end

    query =
      if publisher = Keyword.get(opts, :publisher) do
        from(c in query, where: c.publisher == ^publisher)
      else
        query
      end

    query =
      if search = Keyword.get(opts, :query) do
        # Fold ASCII case on both sides (SQLite's `lower/1` folds ASCII alone).
        # Escape LIKE metacharacters so search text is matched literally.
        escaped =
          search
          |> String.downcase()
          |> String.replace("\\", "\\\\")
          |> String.replace("%", "\\%")
          |> String.replace("_", "\\_")

        pattern = "%#{escaped}%"

        from(c in query,
          where:
            fragment("lower(?) LIKE ? ESCAPE '\\'", c.name, ^pattern) or
              fragment("lower(?) LIKE ? ESCAPE '\\'", c.description, ^pattern)
        )
      else
        query
      end

    rescuing_db(actor, "list_entries", fn -> {:ok, Arca.Repo.all(query)} end)
  end

  def list_entries(%Prima.Actor{}, _opts), do: {:error, :no_athanor}

  @doc """
  Check if an entry of `kind` exists by name and version, of `publisher`
  when one is given (nil for any publisher).
  """
  def exists?(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        name,
        version,
        publisher,
        kind
      )
      when is_binary(athanor_id) and athanor_id != "" do
    case get_entry(actor, name, version, publisher, kind) do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  def exists?(%Prima.Actor{}, _name, _version, _publisher, _kind),
    do: Arca.QueryHelpers.no_athanor!("Arca.EntryStorage.exists?/5")

  # The row's athanor is the context's; a caller cannot write into another.
  # One spelling for the whole storage layer: Arca.QueryHelpers.stamp_tenant!/2.
  defp ensure_tenant_fields(%Prima.Actor{} = actor, attrs),
    do: Arca.QueryHelpers.stamp_tenant!(actor, attrs)

  # One rescue for the module's typed-refusal contract, bound to the
  # actor's CYFR: DB errors log with the operation's name and answer
  # `{:error, :database_error}`, a closed opening `{:error, :instance_closed}`
  # (`has_remaining_versions?/3` uses the default-returning variant — its
  # fallback is `true`, not an error tuple).
  # Every entry point answers through here, so a row leaves as the plain
  # map `Arca.Data` projects.
  defp rescuing_db(actor, op, fun) do
    actor
    |> Arca.Repo.Errors.on_file("EntryStorage.#{op}", fun)
    |> Arca.Data.project()
  end
end
