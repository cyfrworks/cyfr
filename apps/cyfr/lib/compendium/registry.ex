# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Registry do
  @moduledoc """
  The athanor's entry index: rows (`Arca.EntryStorage`, on
  `Arca.Repo`) over bytes the overlay serves
  (`entries/{publisher}/{kind}/{name}/{version}/` —
  `Compendium.EntryPath` owns the shape, the tenant is never in the
  path). A row makes an entry addressable by its
  `kind:namespace.name:version` reference; the bytes stay the tree's.

  ## An entry's kind

  An entry is keyed by its publisher, kind, name and version, the kind
  its letter: `r` a reagent, `t` a tincture, so `r:alice.weather` and
  `t:alice.weather` are two entries. The kind comes from where the entry
  is registered — its directory's letter, the ingress a pull takes — and
  its manifest's blocks must declare the same one
  (`Prima.Manifest.kind/1`); a manifest that declares another kind is
  refused `{:manifest_identity_mismatch, sentence}`.

  ## A reagent's functions

  A reagent's row carries its functions document (`Prima.JsonForm`), its
  exports and its imports (`Prima.Wasm`). Every registration of a reagent
  derives them from the bytes it registers: the component's and its WIT
  folder's (`wit/`) `wasm-tools component wit --json`, compared by
  `Prima.JsonForm.functions/2`, which gives the docs from the folder. A
  folder that does not describe the component — no world of its own
  exporting exactly the component's exports, or a function whose types
  differ, or no folder at all — is refused `{:wit_mismatch, path}`; nothing
  of the reagent's own interface is read beyond that comparison.

  ## The four ingresses

  Everything that mints a row converges on one builder:

  - `publish_bytes/4` (`source: "oci"`) — a pulled reagent's component
    and the unit files it lands with, its WIT folder among them
    (`Compendium.OCI.Client`); `origin: :remote` may never mint into
    `local` (`Compendium.NamespacePolicy`).
  - `publish_tincture_archive/4` (`source: "oci"`) — a tar+gzip tincture
    bundle, decompression-bounded (`Compendium.Archive.gunzip_bounded/2`),
    symlink-refusing, validated as the unit it installs (the archive with
    the publish's own files and manifest laid over it) before a byte is
    stored.
  - `register_from_arca/3` (`source: "filesystem"`) — a unit of the tree
    derived and written through the projection reconciler
    (`Compendium.ProjectionReconciler`, `projection_plan/3`), as every
    change of a unit under `entries/` is; `local` publisher only.
  - the OCI pull (`Compendium.OCI.Client`) — stores files then registers
    with `allow_overwrite`, never into `local`.

  ## Delete vs reset — provenance decides

  `delete/6` asks `Compendium.Provenance` first (`removable/5`, which the
  removal read asks too): a `:bundled` entry is the release's, not the
  athanor's (refused, edited or not — "delete" never means "revert"); the
  revert is `reset/5`, which copies what ships
  over the athanor's copy (`Arca.Overlay.pull_shipped/2`). A
  `:user`/`:remote` entry deletes bytes FIRST, then rows, so the DB can
  never claim a deletion the tree didn't make.

  ## Reads pass the projection barrier

  The rows are the `entries` root's projection, so `search/2`, `get/5`,
  `get_latest/4`, `latest_row/4`, `get_blob/2`, `delete/6` and `reset/5`
  first wait for it (`Compendium.ProjectionReconciler.await/2`): a read
  after a successful write to the tree observes that write, or answers
  `{:error, :projection_unavailable}` — never a silently stale row.

  ## What the tree derives, and what it does not

  A unit of the `local` namespace is derived from its tree: a derived row
  replaces the unit's filesystem rows, an unchanged one is kept, one whose
  derivation fails (a broken dependency, a missing artifact, an invalid
  manifest) keeps the existing row, and a unit with no manifest, or
  deleted, loses its rows. A row that was published or pulled
  (`Compendium.Source.remote?/1`) is not derivable from the tree: a change
  of its unit keeps it while the unit stands and removes it when the unit
  is deleted, and its ingress writes it directly. Registering the unit by
  name (`register_from_arca/3`, a scan) derives it as any unit of the
  `local` namespace.

  A row that goes with its unit (its manifest deleted, its unit's files
  deleted or pruned) takes nothing of its person's with it: the schedules,
  feeds and webhooks aimed at it stay, each fire, read or call of a version
  that is not registered refused as the entry not found, and the person's
  standing answers for it stay, so the same version registering again
  works with nothing done. A person's uninstall (`delete/6`) of a name's
  last version takes them with it: its schedules and feeds removed, its
  webhooks disabled (`Compendium.Cascade`), and the standing answers given
  for it in the athanor forgotten (`Arca.EntryStorage`).

  Hostname normalization uses `Compendium.RegistryHost`, and archive
  handling uses `Compendium.Archive`.
  """

  require Logger

  alias Sanctum.Context
  alias Prima.Wasm, as: Validator
  alias Compendium.DependencyResolver
  alias Compendium.EntryPath
  alias Compendium.ProjectionReconciler

  @root hd(Prima.EntryPath.base_prefix())

  # A publish's manifest that is no text at all.
  @not_json_text "it is not JSON text; a manifest is one JSON object of its keys, " <>
                   "such as name and version"

  # ============================================================================
  # Public API
  # ============================================================================

  @doc """
  Publish a reagent's component to the local registry.

  ## Parameters

  - `ctx` - User context
  - `wasm_bytes` - The reagent's component
  - `metadata` - The entry's metadata map:
    - `:name` - Entry name (required)
    - `:version` - Semantic version (required)
    - `:publisher` - Its namespace (`local` when absent)
    - `:manifest` - Its `cyfr-manifest.json` as JSON text
    - `:description` - Human-readable description
    - `:tags` - List of tags for search
    - `:category` - Category name
    - `:license` - SPDX license identifier

  The entry is a reagent (`r`): a manifest whose blocks declare another
  kind is refused with `{:error, {:manifest_identity_mismatch, _}}`. Its
  WIT folder is the unit files under `wit/` (`:unit_files`), and its
  functions are derived from it and the component as every registration
  derives them; a folder that does not describe the component is refused
  `{:error, {:wit_mismatch, path}}`.

  For `local` publisher, allows overwriting an existing version.
  Other publishers reject duplicate name:version combinations unless
  `allow_overwrite: true` is passed in opts (used by OCI pull).

  ## Options

  - `:allow_overwrite` - When true, overwrites existing entries instead of
    rejecting duplicates. Used by OCI pull to update cached entries.
  - `:origin` - `:remote` marks the bytes as sourced from a remote registry
    (the OCI pull path). Remote content may never mint into the `local`
    publisher namespace — that namespace is reserved for entries
    registered from the filesystem.
  - `:unit_files` - `{relative_segments, bytes}` the unit carries beside
    the component: its WIT folder under `wit/`, and a pull's README and
    `src/` tree
  - `:claim` - a provisioning claim and the member slot it was taken under
    (a fill's pull): the unit commits only while both are still the
    fill's (`Arca.Overlay.commit_unit/4`), refused `:not_owner` otherwise.

  ## Returns

  - `{:ok, entry}` - The published entry's row
  - `{:error, reason}` - Publication failed
  """
  def publish_bytes(%Context{} = ctx, wasm_bytes, metadata, opts \\ [])
      when is_binary(wasm_bytes) and is_map(metadata) do
    allow_overwrite = Keyword.get(opts, :allow_overwrite, false)
    unit_files = Keyword.get(opts, :unit_files, [])

    with {:ok, name} <- get_required(metadata, :name),
         {:ok, version} <- get_required(metadata, :version),
         :ok <- validate_name(name),
         :ok <- validate_version(version),
         publisher = EntryPath.normalize_publisher(Map.get(metadata, :publisher)),
         # Before the unit is committed: the publisher is a path segment.
         :ok <- validate_publisher(publisher),
         :ok <- validate_publish_namespace(publisher, ctx),
         :ok <- validate_publish_origin(publisher, Keyword.get(opts, :origin)),
         manifest_bytes = Map.get(metadata, :manifest) || Map.get(metadata, "manifest"),
         {:ok, manifest_map} <- decode_manifest_strict(manifest_bytes),
         :ok <- validate_manifest_grammar(manifest_map, {"r", publisher, name, version}),
         :ok <- validate_manifest_kind(manifest_map, "r"),
         {:ok, validation} <- validate_reagent(wasm_bytes, wit_files(unit_files), manifest_map),
         # Before the unit commit: a refused republish must leave no bytes
         # behind for the scanner to pick up.
         :ok <-
           check_release_immutable(
             ctx,
             {"r", publisher, name, version},
             validation.digest,
             manifest_bytes
           ),
         {:ok, _written} <-
           commit_reagent_unit(
             ctx,
             {publisher, name, version},
             wasm_bytes,
             manifest_bytes,
             unit_files,
             Keyword.take(opts, [:claim])
           ),
         {:ok, entry} <-
           land_row(ctx, {"r", publisher, name, version}, metadata, validation,
             manifest: manifest_bytes,
             manifest_map: manifest_map,
             allow_overwrite: allow_overwrite,
             source: Compendium.Source.oci(),
             rollback_unit: EntryPath.version_dir("r", publisher, name, version),
             claim: Keyword.get(opts, :claim)
           ) do
      {:ok, entry}
    end
  end

  # One unit commit before the row: the component, the unit's other files
  # (its WIT folder, a pull's README and src/ tree), and the manifest
  # sentinel — synthesized minimal when the publish carries none, so every
  # published unit reads complete and completeness and rows can never
  # disagree. The storage cap sees the whole incoming unit, not just the
  # component.
  defp commit_reagent_unit(ctx, {publisher, name, version}, wasm_bytes, manifest, extras, claim) do
    version_dir = EntryPath.version_dir("r", publisher, name, version)

    total =
      byte_size(wasm_bytes) + Enum.sum(for {_rel, bytes} <- extras, do: byte_size(bytes))

    sentinel =
      manifest ||
        Jason.encode!(%{"name" => name, "version" => version, "publisher" => publisher})

    Sanctum.Context.actor(ctx)
    |> Arca.Overlay.commit_unit(
      version_dir,
      {:files, [{[EntryPath.wasm_name()], wasm_bytes} | extras]},
      [cap: {:checked, total}, sentinel: sentinel] ++ claim
    )
    |> commit_outcome(:wasm_write_failed)
  end

  # What a unit commit answered, as the publish's own answer. A commit's
  # typed refusals are already the vocabulary every surface renders and
  # are passed through rather than flattened into one write failure —
  # `:unit_busy`, `:stale_writer` and `:stale_revision` are another writer, not a
  # broken store, and `:outcome_unknown` says the unit is not the
  # publish's to clean up: a commit whose outcome the store could not
  # state may stand. Nothing here deletes the unit after it — a delete
  # would retire a row that may stand — and no entry row lands, so
  # the tree and the rows disagree only until the indexer registers what
  # it finds.
  defp commit_outcome(answer, write_failure) do
    case answer do
      {:ok, _written} = ok ->
        ok

      {:error, {:limit_reached, _, _}} = cap ->
        cap

      {:error, :storage_unverifiable} = unverifiable ->
        unverifiable

      {:error, reason} = refusal ->
        if Prima.Refusal.reason?(reason),
          do: refusal,
          else: {:error, {write_failure, reason}}
    end
  end

  # The one way a publish's row lands: build → validate dependency refs →
  # save → invalidate the executor caches, in that order for every
  # ingress — a row must never land before its refs are known good. On
  # any failure, `rollback_unit:` deletes the just-committed unit so
  # completeness and rows can never disagree (the scanner never passes
  # it: its bytes are the user's source). A fill's publish names its
  # `claim:`, and then the row and the cleanup land only while the fill
  # still holds that claim and the slot it was taken under: a resumed
  # stale fill neither rewrites nor removes what its successor published.
  defp land_row(ctx, key, metadata, validation, opts) do
    build_opts = Keyword.take(opts, [:source, :manifest, :manifest_map])

    result =
      with {:ok, entry} <- build_entry(ctx, key, metadata, validation, build_opts),
           :ok <- validate_dependencies(entry, opts[:manifest]),
           {:ok, _} <- save_entry(ctx, entry, opts[:allow_overwrite], opts[:claim]) do
        invalidate_executor_caches(ctx)
        {:ok, entry}
      end

    with {:error, _} = error <- result do
      rollback_unit(ctx, opts[:rollback_unit], opts[:claim])
      error
    end
  end

  defp rollback_unit(_ctx, nil, _claim), do: :ok

  defp rollback_unit(ctx, version_dir, claim) do
    case Arca.Overlay.with_claim(claim, fn ->
           Arca.delete_tree(Sanctum.Context.actor(ctx), version_dir)
         end) do
      :ok ->
        :ok

      {:error, cleanup} ->
        Logger.warning(
          "[Compendium.Registry] unit cleanup after refused row failed for " <>
            "#{Enum.join(version_dir, "/")}: #{inspect(cleanup)}"
        )
    end
  end

  @doc """
  Publish a tincture from a tar+gzip archive (used by OCI pull).

  Extracts the archive to a temp directory, lays the publish's own files
  over it — each of `:unit_files`, then the metadata's manifest in place
  of the archive's — validates that tree with `TinctureValidator`, stores
  exactly that tree to Arca, and registers the tincture (`t`) in the
  database. What is installed is what was validated, the manifest
  included.

  Unlike `publish_bytes/4`, this handles directory-based tincture packages
  rather than a reagent's component.

  ## Parameters

  - `ctx` - User context
  - `archive_bytes` - Gzipped tar archive of the tincture directory
  - `metadata` - The entry's metadata map (name, version, publisher,
    etc.); `:manifest` (JSON text) is required, and its blocks declare a
    tincture (a manifest that declares another kind is refused with
    `{:error, {:manifest_identity_mismatch, _}}`)
  - `opts` - Options:
    - `:allow_overwrite` - Allow overwriting existing versions (default: false)
    - `:unit_files` - `{relative_segments, bytes}` the unit carries beside
      the archive (a pull's README and src/ tree)
    - `:claim` - as `publish_bytes/4`'s: a fill's pull commits the unit
      only while the fill still holds its claim and slot
  """
  def publish_tincture_archive(%Context{} = ctx, archive_bytes, metadata, opts \\ [])
      when is_binary(archive_bytes) and is_map(metadata) do
    allow_overwrite = Keyword.get(opts, :allow_overwrite, false)

    with {:ok, name} <- get_required(metadata, :name),
         {:ok, version} <- get_required(metadata, :version),
         :ok <- validate_name(name),
         :ok <- validate_version(version),
         publisher = EntryPath.normalize_publisher(Map.get(metadata, :publisher)),
         # Before the unit is committed: the publisher is a path segment.
         :ok <- validate_publisher(publisher),
         :ok <- validate_publish_namespace(publisher, ctx),
         # This ingress only ever carries registry-sourced archives (local
         # tinctures register from the filesystem), so the local-namespace
         # refusal is unconditional here — no origin marker to forget.
         :ok <- validate_publish_origin(publisher, :remote),
         # The metadata manifest — the pull path's authoritative config
         # blob — is the one manifest of this publish: its blocks are held
         # to their grammar here, the tree is validated with it in place of
         # the archive's own, and the unit installs it and the row records it.
         {:ok, manifest_bytes} <- required_manifest(metadata),
         {:ok, manifest_map} <- decode_manifest_strict(manifest_bytes),
         :ok <- validate_manifest_grammar(manifest_map, {"t", publisher, name, version}),
         :ok <- validate_manifest_kind(manifest_map, "t"),
         {:ok, validation} <-
           extract_and_store_tincture(ctx, archive_bytes, publisher, name, version,
             # The unit commit itself checks the storage cap against the
             # measured decompressed total (the extracted tree is what
             # actually lands); this hook keeps only release immutability,
             # still after validation and before any Arca write.
             before_store: fn validation ->
               check_release_immutable(
                 ctx,
                 {"t", publisher, name, version},
                 validation.digest,
                 manifest_bytes
               )
             end,
             manifest: manifest_bytes,
             # Extra unit files (a pull's README and src/ tree) are laid
             # over the archive before validation, so a layer wins any name
             # collision with an archived file and is checked as it lands.
             unit_files: Keyword.get(opts, :unit_files, []),
             claim: Keyword.get(opts, :claim)
           ),
         {:ok, entry} <-
           land_row(ctx, {"t", publisher, name, version}, metadata, validation,
             source: Compendium.Source.oci(),
             manifest: manifest_bytes,
             manifest_map: manifest_map,
             allow_overwrite: allow_overwrite,
             rollback_unit: EntryPath.version_dir("t", publisher, name, version),
             claim: Keyword.get(opts, :claim)
           ) do
      {:ok, entry}
    end
  end

  @doc """
  Register the entry a version directory of the tree holds: derive its
  row from the manifest and artifact there and write it through the
  projection reconciler, which acknowledges the unit in the same
  transaction (`Compendium.ProjectionReconciler.reconcile/3`). Every other
  pending change of the root is reconciled with it.

  The directory names the entry's identity, its kind's letter included. A
  manifest may omit `name`/`version`/`publisher`, but one that disagrees
  with its directory — those fields, or the kind its blocks declare — is
  refused with `{:error, {:manifest_identity_mismatch, _}}`. A reagent's
  directory carries its component (`reagent.wasm`) and the WIT folder
  that describes it (`wit/`); one whose folder does not is refused with
  `{:error, {:wit_mismatch, path}}`.

  Answers the row written, `{:ok, :unchanged}` when the derivation equals
  the row that stands (or the row is a published or pulled one the tree
  does not derive), or why the unit derives no row — the existing row is
  kept, except for a unit with no manifest, whose rows go.
  `{:error, :projection_unavailable}` when the unit's change is still
  pending or three replacements conflicted.

  ## Parameters

  - `ctx` - User context (used by Arca for tenant scoping)
  - `segments` - Path segments for the entry's version directory, e.g.
    `["entries", "local", "r", "my-tool", "0.1.0"]`
  - `opts` - `:force` re-registers an unchanged entry
  """
  def register_from_arca(%Context{} = ctx, segments, opts \\ []) when is_list(segments) do
    with {:ok, {_kind, publisher, _name, _version}} <- infer_segment_metadata(segments),
         :ok <- validate_register_namespace(publisher) do
      {@root, key} = Arca.Storage.UnitLocator.unit_key(segments)
      force = if Keyword.get(opts, :force, false), do: [key], else: []

      case ProjectionReconciler.reconcile(ctx, @root, units: [key], force: force) do
        {:ok, %{outcomes: outcomes}} -> registered(Map.get(outcomes, key, :pending))
        {:error, _} = error -> error
      end
    end
  end

  defp registered({:registered, entry}), do: {:ok, entry}
  defp registered(:unchanged), do: {:ok, :unchanged}
  defp registered({:kept, :direct}), do: {:ok, :unchanged}
  defp registered({:kept, {:error, reason}}), do: {:error, reason}
  defp registered({:removed, reason}), do: {:error, reason}
  defp registered(:pending), do: {:error, :projection_unavailable}

  @doc false
  # The registry's part of an `entries` reconciliation: for every ready
  # unit `token` names, what becomes of its rows — `put:` rows to write,
  # `delete:` removals, the `outcomes` by unit key and the keys whose rows
  # `changed`. A unit still pending is `:pending` and left as it is.
  # Reads the rows and the tree directly: this runs behind the barrier.
  @spec projection_plan(Context.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def projection_plan(%Context{} = ctx, %{units: units}, opts) do
    force = MapSet.new(Keyword.get(opts, :force, []))
    asked = MapSet.new(Keyword.get(opts, :units, []))

    with {:ok, rows} <-
           Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx), limit: :none) do
      held = Enum.group_by(rows, &row_key/1)

      steps =
        for unit <- units do
          if unit.ready,
            do: {unit.unit_key, plan_unit(ctx, unit, held, force, asked)},
            else: {unit.unit_key, {:pending, []}}
        end

      {:ok,
       %{
         outcomes: Map.new(steps, fn {key, {outcome, _ops}} -> {key, outcome} end),
         put: for({_key, {_outcome, ops}} <- steps, {:put, row} <- ops, do: row),
         delete: for({_key, {_outcome, ops}} <- steps, {:delete, removal} <- ops, do: removal),
         changed: for({key, {_outcome, [_ | _]}} <- steps, do: key)
       }}
    end
  end

  # A row's key, as its version directory names it.
  defp row_key(row),
    do: {row.kind, EntryPath.normalize_publisher(row.publisher), row.name, row.version}

  # A unit a caller asked for by name (a register, a scan) is derived
  # whatever its row's source, as the registration it asks for always
  # was; a change the tree merely made keeps a published or pulled row.
  defp plan_unit(ctx, %{unit_key: key, tombstone: tombstone?}, held, force, asked) do
    segments = Arca.Storage.UnitLocator.unit_path(@root, key)

    case EntryPath.parse(segments) do
      {:ok, %{rest: [], kind: kind, publisher: publisher, name: name, version: version}} ->
        identity = %{kind: kind, publisher: publisher, name: name, version: version}
        existing = Map.get(held, {kind, publisher, name, version}, [])

        cond do
          tombstone? ->
            {{:removed, missing_manifest()}, removal(existing, identity)}

          validate_register_namespace(publisher) != :ok ->
            {{:kept, :not_derivable}, []}

          not MapSet.member?(asked, key) and
              Enum.any?(existing, &Compendium.Source.remote?(&1.source)) ->
            {{:kept, :direct}, []}

          true ->
            derived(ctx, segments, identity, existing, MapSet.member?(force, key))
        end

      _not_a_version_dir ->
        {{:kept, :not_a_unit}, []}
    end
  end

  defp derived(ctx, segments, identity, existing, force?) do
    filesystem = Map.put(identity, :source, Compendium.Source.filesystem())

    # The unit's directory is the entry's whole key, its kind included, so
    # a derived row replaces only what that key held: every row a
    # derivation may replace — a published one only when the unit was
    # asked for, since only then is one there to replace.
    replaced =
      if Enum.any?(existing, &Compendium.Source.remote?(&1.source)),
        do: identity,
        else: filesystem

    case derive_unit(ctx, segments) do
      {:ok, entry} ->
        if not force? and Enum.any?(existing, &same_release?(&1, entry)),
          do: {:unchanged, []},
          else: {{:registered, entry}, [{:delete, replaced}, {:put, entry}]}

      {:error, {:missing_manifest, _} = reason} ->
        {{:removed, reason}, removal(existing, filesystem)}

      {:error, reason} ->
        {{:kept, {:error, reason}}, []}
    end
  end

  defp removal([], _identity), do: []
  defp removal(_existing, identity), do: [{:delete, identity}]

  defp missing_manifest,
    do:
      {:missing_manifest,
       "the version's folder holds no #{EntryPath.manifest_name()}; add one beside its files"}

  defp same_release?(row, entry) do
    row.kind == entry.kind and row.digest == entry.digest and
      row.manifest == entry.manifest and row.functions == entry.functions
  end

  @doc false
  # After an `entries` replacement committed: the install announcement for
  # each row written, and this node's execution caches swept.
  @spec projected(Context.t(), map()) :: :ok
  def projected(%Context{} = ctx, plan) do
    for {:registered, entry} <- Map.values(plan.outcomes) do
      :telemetry.execute(
        [:cyfr, :compendium, :entry, :install],
        %{system_time: System.system_time()},
        %{
          name: entry.name,
          version: entry.version,
          publisher: entry.publisher,
          kind: entry.kind,
          digest: entry.digest,
          instance: ctx.instance,
          athanor_id: ctx.athanor_id,
          user_id: ctx.user_id
        }
      )
    end

    invalidate_executor_caches(ctx)
    :ok
  end

  # The row a version directory's tree derives, or why it derives none.
  # The path is read first, then the manifest, then the artifact.
  defp derive_unit(ctx, segments) do
    with {:ok, {kind, publisher, name, version} = key} <- infer_segment_metadata(segments),
         {:ok, manifest} <- read_manifest_arca(ctx, segments),
         :ok <- validate_register_namespace(publisher),
         :ok <- validate_manifest_identity(manifest, publisher, name, version),
         :ok <- validate_manifest_grammar(manifest, key),
         :ok <- validate_manifest_kind(manifest, kind),
         :ok <- validate_name(name),
         :ok <- validate_version(version),
         {:ok, validation} <- validate_artifact_arca(ctx, segments, kind, manifest) do
      metadata = manifest_metadata(manifest)
      {:ok, manifest_json} = Jason.encode(manifest)

      with {:ok, entry} <-
             build_entry(ctx, key, metadata, validation,
               source: Compendium.Source.filesystem(),
               manifest: manifest_json,
               manifest_map: manifest
             ),
           # Refs validate before any row moves: a manifest gone
           # dep-broken keeps the existing row standing.
           :ok <- validate_dependencies(entry, manifest),
           do: {:ok, entry}
    end
  end

  # The path is the identity; the manifest is metadata about it. A manifest
  # naming a different name/version than its directory would mint a row whose
  # blob path points nowhere. Disagreement is refused, never resolved in the
  # manifest's favor; the kind is `validate_manifest_kind/2`'s.
  defp validate_manifest_identity(manifest, publisher, name, version) do
    declared_publisher =
      case manifest["publisher"] do
        nil -> nil
        value -> EntryPath.normalize_publisher(value)
      end

    mismatch =
      Enum.find(
        [
          {"name", manifest["name"], name},
          {"version", manifest["version"], version},
          {"publisher", declared_publisher, publisher}
        ],
        fn {_field, declared, actual} -> declared != nil and declared != actual end
      )

    case mismatch do
      nil ->
        :ok

      {field, declared, actual} ->
        {:error, {:manifest_identity_mismatch, identity_words(field, declared, actual)}}
    end
  end

  # The field as the manifest gives it and as the entry's folder names it,
  # each as a refusal names a value (`Prima.Manifest.show/1`).
  defp identity_words(field, declared, actual) when is_binary(declared),
    do:
      "its #{field} is #{Prima.Manifest.show(declared)}, and its folder names " <>
        "#{Prima.Manifest.show(actual)}: make them the same"

  defp identity_words(field, declared, actual),
    do:
      "its #{field} is #{Prima.Manifest.show(declared)}, and must be text: " <>
        "#{Prima.Manifest.show(actual)}, as its folder names it"

  # An entry's manifest declares the kind it registers as: its blocks
  # (`Prima.Manifest.kind/1`) and the letter its directory or ingress gives
  # are one kind, or the entry is refused — a page's bundle registered as a
  # reagent, or a reagent's component as a page, would be offered to every
  # reader as the other. It runs after the grammar check, which refuses a
  # manifest of two kinds and a malformed block in the block's own words,
  # so a manifest reaching it declares one kind.
  defp validate_manifest_kind(manifest, kind) do
    case Prima.Manifest.kind(manifest) do
      {:ok, ^kind} ->
        :ok

      {:ok, declared} ->
        {:error,
         {:manifest_identity_mismatch,
          "the manifest declares #{kind_words(declared)}, and its reference's #{kind}: " <>
            "names #{kind_words(kind)}"}}
    end
  end

  defp kind_words("r"), do: "a reagent"
  defp kind_words("t"), do: "a tincture"
  defp kind_words("agent"), do: "an agent"

  @doc """
  Search for entries in the local registry.

  ## Filter Options

  - `:query` - Text search in name/description
  - `:kind` - An entry kind's letter (`r` or `t`)
  - `:category` - Category filter
  - `:tags` - Tags filter (AND logic)
  - `:license` - License filter
  - `:embeddable` - `true` for only the reagents another may embed
    (`Prima.Manifest.Embeds.why_not/3`, decided from each row's manifest
    and imports as they are stored)
  - `:limit` - Max results (default 20)

  Answers `%{entries: rows, total: count}`. Every row this module
  answers (`search/2`, `get/5`, `get_latest/4`) carries its kind's letter
  as `:kind` and its pinned reference as `:entry_ref`.
  """
  def search(%Context{} = ctx, filters \\ %{}) do
    limit = Map.get(filters, :limit, 20)

    # Apply tag/license filters before the result limit. Fetch the full
    # candidate set when these filters run in memory.
    post_filtered? =
      filters[:tags] not in [nil, []] or not is_nil(filters[:license]) or
        filters[:embeddable] == true

    opts =
      [limit: if(post_filtered?, do: :none, else: limit)]
      |> put_filter(:kind, filters[:kind])
      |> put_filter(:category, filters[:category])
      |> put_filter(:query, filters[:query])

    with :ok <- valid_kind_filter(filters[:kind]),
         :ok <- ProjectionReconciler.await(ctx, @root) do
      search_rows(ctx, opts, filters, limit)
    end
  end

  defp put_filter(opts, _key, nil), do: opts
  defp put_filter(opts, key, value), do: Keyword.put(opts, key, value)

  defp valid_kind_filter(nil), do: :ok

  defp valid_kind_filter(kind) do
    case Prima.EntryRef.validate_kind(kind) do
      :ok -> :ok
      {:error, msg} -> {:error, {:invalid_kind, msg}}
    end
  end

  defp search_rows(ctx, opts, filters, limit) do
    case Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx), opts) do
      {:ok, results} ->
        results =
          results
          |> decode_json_fields()
          |> filter_by_tags(filters[:tags])
          |> filter_by_license(filters[:license])
          |> filter_embeddable(filters[:embeddable])
          |> Enum.take(limit)

        {:ok, %{entries: results, total: length(results)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Get a specific entry by its kind, name and explicit version.

  The version must be an explicit semver string (e.g., `"1.0.0"`). Passing
  `"latest"` is not supported — callers must resolve the concrete version
  first (see `get_latest/4`). The kind is the entry kind's letter its
  reference carries (`Prima.EntryRef.parse/1`), so `r:alice.x` and
  `t:alice.x` are never read for each other; a publisher of `nil` reads
  the `local` namespace's.
  """
  def get(%Context{} = ctx, name, version, publisher, kind)
      when is_binary(name) and is_binary(kind),
      do: versioned_row(ctx, name, version, publisher, kind)

  defp versioned_row(ctx, name, version, publisher, kind) do
    if version == nil do
      {:error, :version_required}
    else
      with :ok <- ProjectionReconciler.await(ctx, @root) do
        get_row(ctx, name, version, publisher, kind)
      end
    end
  end

  defp get_row(ctx, name, version, publisher, kind) do
    case Arca.EntryStorage.get_entry(
           Sanctum.Context.actor(ctx),
           name,
           version,
           EntryPath.normalize_publisher(publisher),
           kind
         ) do
      {:ok, row} -> {:ok, decode_row_json_fields(row)}
      {:error, :not_found} -> {:error, :not_found}
      # Propagate database faults unchanged.
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Get the most recently published version of an entry by its kind and
  name, under its publisher (`local` when `nil`).

  Returns `{:ok, entry}` or `{:error, :not_found}`.
  """
  def get_latest(%Context{} = ctx, name, publisher, kind)
      when is_binary(name) and is_binary(kind),
      do: latest(ctx, name, publisher, kind)

  defp latest(ctx, name, publisher, kind) do
    case latest_row(ctx, name, publisher, kind) do
      {:ok, row} -> {:ok, decode_row_json_fields(row)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Get the latest version's raw storage row for an entry by its kind and
  name, under its publisher (`local` when `nil`).

  The single "latest" ordering every resolver shares: semver-aware sort in
  Elixir over the complete version set (the database's row order is never
  the authority — `"1.10.0"` sorts before `"1.2.0"` lexically but after it
  semantically), with `inserted_at` as the tiebreak. Activation digests are
  computed from this pick, so it must be deterministic.

  Returns the undecoded row (as `Arca.EntryStorage` produced it);
  `get_latest/4` wraps it in the decoded document shape.
  """
  @spec latest_row(Context.t(), String.t(), String.t() | nil, String.t()) ::
          {:ok, map()} | {:error, :not_found | term()}
  def latest_row(%Context{} = ctx, name, publisher, kind)
      when is_binary(name) and is_binary(kind) do
    with :ok <- ProjectionReconciler.await(ctx, @root),
         do: entry_latest_row(ctx, name, publisher, kind)
  end

  defp entry_latest_row(ctx, name, publisher, kind) do
    case entry_rows(ctx, name, publisher, kind) do
      {:ok, []} -> {:error, :not_found}
      {:ok, rows} -> {:ok, latest_of(rows)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  What this athanor holds of each entry named as `{name, publisher,
  kind}` (`local` when the publisher is `nil`), after one wait on the
  index: every version held, and the newest, picked as `latest_row/4`
  picks it (`latest_of/1`), from one read of the entry's rows. An entry
  with no version held maps to no versions and no newest.
  """
  @spec holdings(Context.t(), [{String.t(), String.t() | nil, String.t()}]) ::
          {:ok, %{optional(tuple()) => %{versions: [String.t()], newest: String.t() | nil}}}
          | {:error, term()}
  def holdings(%Context{} = ctx, entries) when is_list(entries) do
    with :ok <- ProjectionReconciler.await(ctx, @root) do
      Enum.reduce_while(entries, {:ok, %{}}, fn {name, publisher, kind} = entry, {:ok, held} ->
        case entry_rows(ctx, name, publisher, kind) do
          {:ok, rows} ->
            newest = if rows == [], do: nil, else: latest_of(rows).version
            holding = %{versions: Enum.map(rows, & &1.version), newest: newest}
            {:cont, {:ok, Map.put(held, entry, holding)}}

          {:error, _} = refused ->
            {:halt, refused}
        end
      end)
    end
  end

  # Every version's row of one entry: the name, publisher and kind exact.
  defp entry_rows(ctx, name, publisher, kind)
       when is_binary(name) and is_binary(kind) do
    opts = [
      name: name,
      publisher: EntryPath.normalize_publisher(publisher),
      kind: kind,
      limit: :none
    ]

    Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx), opts)
  end

  @doc """
  The semver-latest of a list of rows, `inserted_at` as the tiebreak —
  the one place ROWS (not bare strings) are ordered. Registered versions
  are validated semver; the comparator (`Prima.Semver`) is total
  regardless. The ordering is `Prima.EntryRow`'s, where the consent
  bootstrap picks a name's newest row with the same rule.
  """
  @spec latest_of([map()]) :: map() | nil
  defdelegate latest_of(rows), to: Prima.EntryRow

  @doc """
  Get a reagent's component by its digest, read from its canonical path
  and verified against the digest asked for. A tincture's row answers
  `{:error, :not_applicable}`: its artifact is a tree, not one blob.
  """
  def get_blob(%Context{} = ctx, digest) when is_binary(digest) do
    with :ok <- ProjectionReconciler.await(ctx, @root), do: blob(ctx, digest)
  end

  defp blob(ctx, digest) do
    # Direct digest lookup via indexed query (replaces O(n) linear scan)
    case Arca.EntryStorage.get_by_digest(Sanctum.Context.actor(ctx), digest) do
      {:ok, %{kind: "t"}} ->
        # Tinctures are directory-based, not single binary blobs
        {:error, :not_applicable}

      {:ok, entry} ->
        path = EntryPath.wasm_path(entry.publisher, entry.name, entry.version)

        Logger.debug(
          "[Registry.get_blob] Found #{entry.name}:#{entry.version}, reading path=#{inspect(path)}"
        )

        case Arca.get(Sanctum.Context.actor(ctx), path) do
          {:ok, content} ->
            # The caller asked BY DIGEST, so the answer is verified against
            # it here — the row and blob planes can diverge (an
            # allow_overwrite republish, an overlay materialization), and
            # verifying inside the one reader means every caller inherits
            # the guarantee instead of one (the executor) re-doing it.
            actual = Prima.Digest.sha256(content)

            if actual == digest do
              Logger.debug("[Registry.get_blob] OK: read #{byte_size(content)} bytes")
              {:ok, content}
            else
              Logger.error(
                "[Registry.get_blob] digest mismatch for #{entry.name}:#{entry.version} — " <>
                  "row says #{digest}, bytes hash to #{actual}"
              )

              {:error, :digest_mismatch}
            end

          {:error, reason} ->
            Logger.warning(
              "[Registry.get_blob] FAIL: file read failed for #{inspect(path)}, reason=#{inspect(reason)}"
            )

            {:error, :blob_not_found}
        end

      {:error, _} ->
        Logger.warning("[Registry.get_blob] FAIL: digest not found: #{digest}")
        {:error, :blob_not_found}
    end
  end

  @doc """
  Delete an entry from the registry — and "deleted" means GONE.

  The entry is named by its key: name, version, publisher (`local` when
  `nil`) and kind's letter, so deleting `r:alice.x:1.0.0` never touches
  `t:alice.x:1.0.0`.

  Returns `{:error, :bundled}` for a bundled entry, edited or not;
  `reset/5` restores one. User and remote entries are deleted from
  storage before their rows and associations; storage failure retains the
  row. A member whose slot is not live removes nothing and is answered
  the ownership refusal itself, `{:error, :not_owner}`, never a storage
  failure. The uninstall of a name's last version takes everything that
  goes with it first (`Compendium.Cascade.take/3`: a tincture's shares,
  then its schedules, feeds and webhooks), then the files, then the row,
  whose transaction forgets the standing answers and revokes a share
  confirmed meanwhile, and answers what it took, by kind and name, as
  `removed_with`, and how many standing answers it forgot, as
  `answers_forgotten`; a version removed while another remains takes
  nothing.

  Each failure says what went and what stayed, and the entry stays for a
  second press until its files go: a share made, revoked or moved since
  the card is `{:error, :shares_changed}` and a revocation that fails
  `{:error, {:unshare_failed, reason}}`, each with nothing taken; a
  schedule, feed or webhook refused is `{:error, {:registrations_kept,
  taken, kept}}`; the files refused after something went `{:error,
  {:files_kept, taken, reason}}`; the row refused after the files went
  `{:error, {:row_kept, taken, reason}}`, the reconciler then clearing the
  row, and a second press, finding the release gone, clears what the
  row's transaction would have (`{:error, :not_found}`).

  `shown`, what the person was shown before confirming
  (`Compendium.Cascade.related/2`), `%{registrations: ids, answers:
  boolean, shares: digest | nil}`: only those registrations are taken,
  each only while it still points at the component, the shares only when
  they stand as shown (nil: none were), and the standing answers are
  forgotten only when it said so and no release of the name remains.
  Whatever else is related by then stays, under its own governance.
  """
  @spec delete(
          Context.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          String.t(),
          %{
            required(:registrations) => [String.t()],
            required(:answers) => boolean(),
            optional(:shares) => String.t() | nil
          }
        ) ::
          {:ok,
           %{
             removed_with: [Compendium.Cascade.registration()],
             answers_forgotten: non_neg_integer()
           }}
          | {:error,
             :not_found
             | :bundled
             | :not_owner
             | :shares_changed
             | {:unshare_failed, term()}
             | {:registrations_kept, [Compendium.Cascade.registration()],
                [Compendium.Cascade.kept()]}
             | {:files_kept | :row_kept, [Compendium.Cascade.registration()], term()}
             | term()}
  def delete(
        %Context{} = ctx,
        name,
        version,
        publisher,
        kind,
        %{registrations: ids, answers: answers} = shown
      )
      when is_binary(name) and is_binary(version) and is_binary(kind) and is_list(ids) and
             is_boolean(answers) do
    publisher = EntryPath.normalize_publisher(publisher)

    with :ok <- ProjectionReconciler.await(ctx, @root),
         do: delete_row(ctx, name, version, publisher, kind, shown)
  end

  @doc """
  Whether the release named by its key can be uninstalled here: its row,
  when it exists and is not one CYFR ships (`{:error, :bundled}`, which
  `reset/5` restores instead), or `{:error, :not_found}`. The one check
  `delete/6` runs and `Compendium.Cascade.related/2` asks before it names
  anything as going, so a preview never promises what the delete refuses.
  """
  @spec removable(Context.t(), String.t(), String.t(), String.t() | nil, String.t()) ::
          {:ok, map()} | {:error, :not_found | :bundled | term()}
  def removable(%Context{} = ctx, name, version, publisher, kind) do
    publisher = EntryPath.normalize_publisher(publisher)

    with {:ok, entry} <-
           Arca.EntryStorage.get_entry(Sanctum.Context.actor(ctx), name, version, publisher, kind),
         :ok <- delete_disposition(ctx, entry),
         do: {:ok, entry}
  end

  # What goes with the entry goes first (`Compendium.Cascade.take/3`), so
  # the entry stays until its dependents are gone; then its files, then
  # its row, whose transaction revokes a share confirmed meanwhile. A
  # failure once something went answers what went beside it. A release no
  # longer here still has its row's leftovers cleared: a first press whose
  # row delete failed after its files went leaves the row for the
  # reconciler, and the second press, finding it gone, forgets the answers
  # and revokes any share of the name as that delete would have.
  defp delete_row(ctx, name, version, publisher, kind, shown) do
    case removable(ctx, name, version, publisher, kind) do
      {:ok, entry} ->
        case Compendium.Cascade.take(ctx, entry, shown) do
          {:ok, %{taken: taken}} -> remove_taken(ctx, entry, shown, taken)
          {:error, :changed} -> {:error, :shares_changed}
          {:error, {:unshared, reason}} -> {:error, {:unshare_failed, reason}}
          {:error, {:kept, taken, kept}} -> {:error, {:registrations_kept, taken, kept}}
        end

      {:error, :not_found} ->
        _ = clear_leftovers(ctx, name, version, publisher, kind, shown)
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp remove_taken(ctx, entry, shown, taken) do
    with {:files, :ok} <- {:files, cleanup_entry_associations(ctx, entry)},
         {:row, {:ok, revoked}} <- {:row, remove_row(ctx, entry, shown)} do
      {forgotten, revoked} = Map.pop(revoked, :forgotten, 0)
      {:ok, late} = Sanctum.Shares.revoked_with_tincture(ctx, revoked)
      invalidate_executor_caches(ctx)

      :telemetry.execute(
        [:cyfr, :compendium, :entry, :remove],
        %{system_time: System.system_time()},
        %{
          name: entry.name,
          version: entry.version,
          publisher: EntryPath.normalize_publisher(Map.get(entry, :publisher)),
          kind: entry.kind,
          instance: ctx.instance,
          athanor_id: ctx.athanor_id,
          user_id: ctx.user_id
        }
      )

      {:ok,
       %{
         removed_with: taken ++ Enum.map(late, &%{kind: "share", name: &1.audience}),
         answers_forgotten: forgotten
       }}
    else
      # Nothing went yet: the refusal reads as itself.
      {:files, {:error, reason}} when taken == [] ->
        {:error, reason}

      {:files, {:error, reason}} ->
        {:error, {:files_kept, taken, reason}}

      {:row, {:error, reason}} ->
        {:error, {:row_kept, taken, reason}}
    end
  end

  defp clear_leftovers(ctx, name, version, publisher, kind, shown) do
    with {:ok, revoked} <-
           Arca.EntryStorage.delete_entry(
             Sanctum.Context.actor(ctx),
             name,
             version,
             publisher,
             kind,
             forget_answers: shown.answers
           ),
         do: Sanctum.Shares.revoked_with_tincture(ctx, Map.delete(revoked, :forgotten))
  end

  # Exactly the row that was dispositioned and whose bytes were just
  # removed: its whole key, kind included.
  defp remove_row(ctx, entry, shown) do
    Arca.EntryStorage.delete_entry(
      Sanctum.Context.actor(ctx),
      entry.name,
      entry.version,
      EntryPath.normalize_publisher(Map.get(entry, :publisher)),
      entry.kind,
      forget_answers: shown.answers
    )
  end

  # Provenance decides the refusals: a shipped copy is restored rather
  # than deleted; the athanor's own work and a pulled entry delete
  # outright.
  defp delete_disposition(ctx, entry) do
    case Compendium.Provenance.of(ctx, entry) do
      {:ok, :bundled} -> {:error, :bundled}
      {:ok, own_or_remote} when own_or_remote in [:user, :remote] -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Restore a bundled entry to exactly what the release ships: copy the
  shipped unit over the athanor's copy, whatever was written into it, and
  re-register so the row matches the shipped bytes. The entry is named by
  its key, as `delete/6` names it.
  `{:error, :not_bundled}` for the athanor's own or a pulled one — nothing
  shipped to restore.
  """
  @spec reset(Context.t(), String.t(), String.t(), String.t() | nil, String.t()) ::
          {:ok, :reset} | {:error, term()}
  def reset(%Context{} = ctx, name, version, publisher, kind)
      when is_binary(name) and is_binary(version) and is_binary(kind) do
    with :ok <- ProjectionReconciler.await(ctx, @root),
         {:ok, entry} <-
           Arca.EntryStorage.get_entry(
             Sanctum.Context.actor(ctx),
             name,
             version,
             EntryPath.normalize_publisher(publisher),
             kind
           ) do
      unit = Compendium.Provenance.version_dir(entry)

      case Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), unit) do
        :ok ->
          # The re-registration invalidates the executor caches when the
          # shipped bytes differ from the row; an `:unchanged` answer
          # means nothing moved and nothing needs sweeping.
          with {:ok, _} <- register_from_arca(ctx, unit), do: {:ok, :reset}

        {:error, refused} when refused in [:not_shipped, :not_a_unit, :not_overlaid] ->
          {:error, :not_bundled}

        {:error, _} = error ->
          error
      end
    end
  end

  # ============================================================================
  # Storage Operations
  # ============================================================================

  # Extract a tincture tar+gzip archive, lay the publish's own files over
  # it (`lay_unit_files/2`), validate the tree that results and store
  # exactly that tree to Arca. Returns {:ok, %{digest, size, exports}} on
  # success.
  defp extract_and_store_tincture(ctx, archive_bytes, publisher, name, version, opts) do
    # Hook between validation and the first Arca write. Callers use it to
    # refuse a publish without leaving extracted files behind.
    before_store = Keyword.get(opts, :before_store, fn _validation -> :ok end)

    # The manifest last, so it replaces the archive's own and any layer's.
    laid =
      Keyword.get(opts, :unit_files, []) ++
        [{[EntryPath.manifest_name()], Keyword.fetch!(opts, :manifest)}]

    # The scratch name is unguessable, not merely varied: `File.mkdir_p!/1`
    # succeeds on a directory that already exists — including one an attacker
    # planted in this world-writable dir — and the extraction would then write
    # into it, with the `rm_rf!` below removing their tree instead of ours.
    tmp_dir = Path.join(System.tmp_dir!(), "cyfr_tincture_#{Compendium.Archive.scratch_id()}")

    # `:erl_tar.extract` requires a real local FS to write to. After
    # extraction the publish's own files are laid over the bundle, and the
    # tree is validated and committed back through Arca. Entry-path traversal is
    # OTP's own guarantee, not ours: erl_tar routes every entry through
    # `filelib:safe_relative_path/2` and throws `unsafe_path`/`unsafe_symlink`
    # — an invisible dependency worth naming, since nothing here re-checks it.
    #
    # arca:bypass-ok=D — the scratch dir those extracted bytes land in.
    File.mkdir_p!(tmp_dir)

    try do
      # Bound the decompressed size — a small gzip can expand to many GB
      # (decompression bomb) and OOM the node. The tar that follows can hold no
      # more bytes than the gunzip output, so this also caps total extracted
      # content.
      case Compendium.Archive.gunzip_bounded(archive_bytes, tincture_max_decompressed_bytes()) do
        {:ok, tar_binary} ->
          # arca:bypass-ok=D — tar extraction into the scratch dir above.
          case :erl_tar.extract({:binary, tar_binary}, [{:cwd, String.to_charlist(tmp_dir)}]) do
            :ok ->
              with :ok <- lay_unit_files(tmp_dir, laid),
                   {:ok, validation} <- Compendium.TinctureValidator.validate(tmp_dir),
                   :ok <- before_store.(validation),
                   {:ok, entries} <- collect_tincture_entries(tmp_dir, tmp_dir) do
                version_dir = EntryPath.version_dir("t", publisher, name, version)

                # One unit commit of the tree just validated, so the
                # recorded digest and size cover exactly what is stored:
                # the files stream from the scratch dir one at a time
                # (lazy reads keep the memory bound), the tree's manifest
                # is the sentinel and lands last, a partial write rolls
                # back — the registry never records a healthy entry
                # whose stored files miss its digest.
                source =
                  {:files,
                   Enum.map(entries, fn {rel, path} ->
                     {rel, fn -> read_scratch(tmp_dir, path) end}
                   end)}

                Sanctum.Context.actor(ctx)
                |> Arca.Overlay.commit_unit(
                  version_dir,
                  source,
                  [cap: {:checked, validation.size}] ++ claims(Keyword.get(opts, :claim))
                )
                |> commit_outcome(:tincture_store_failed)
                |> case do
                  {:ok, _written} -> {:ok, validation}
                  {:error, _} = refusal -> refusal
                end
              end

            {:error, reason} ->
              Logger.warning(
                "[Compendium.Registry] tincture archive not extracted: #{inspect(reason)}"
              )

              {:error, "Failed to extract tincture archive"}
          end

        {:error, :too_large} ->
          {:error,
           "Tincture archive decompresses beyond the allowed limit " <>
             "(#{tincture_max_decompressed_bytes()} bytes)"}

        {:error, _reason} ->
          {:error, "Failed to decompress tincture archive"}
      end
    rescue
      # Log failures from validation, before_store or commit; return a generic error.
      e ->
        Logger.error(
          "[Compendium.Registry] tincture publish raised: " <>
            Prima.LogFilter.format_exception(:error, e, __STACKTRACE__)
        )

        {:error, "Tincture publish failed unexpectedly — see the server log"}
    after
      # arca:bypass-ok=D — clean up the tar-extract tmp dir.
      File.rm_rf!(tmp_dir)
    end
  end

  # Default cap for a decompressed tincture archive (256 MB). Tinctures are
  # frontend bundles — typically a few MB — so this is generous headroom while
  # still bounding a decompression bomb. No release sets
  # `config :cyfr, :tincture_max_decompressed_bytes`; tests lower it to
  # reach the ceiling without a 256 MB archive.
  @default_tincture_max_decompressed 256 * 1024 * 1024

  @doc """
  The decompressed-tincture ceiling. Public because it
  is also the largest blob any pull may legitimately carry, so the OCI blob
  transport uses it as its wire-size ceiling, and the bound a pull's src/
  layer inflates under.
  """
  @spec tincture_max_decompressed_bytes() :: pos_integer()
  def tincture_max_decompressed_bytes do
    Application.get_env(
      :cyfr,
      :tincture_max_decompressed_bytes,
      @default_tincture_max_decompressed
    )
  end

  # The publish's own files written into the extracted archive's scratch
  # tree, each over any archived file of its name, before the tree is
  # validated. A path that is not a safe relative one is refused before
  # anything is written, and nothing is written through a link the archive
  # placed: the validator refuses a link, but only after the write.
  defp lay_unit_files(base_dir, files) do
    Enum.reduce_while(files, :ok, fn {segments, bytes}, :ok ->
      case lay_unit_file(base_dir, segments, bytes) do
        :ok -> {:cont, :ok}
        {:error, _} = refusal -> {:halt, refusal}
      end
    end)
  end

  defp lay_unit_file(_base_dir, [], _bytes),
    do: {:error, {:invalid_path, "a unit file names no path"}}

  defp lay_unit_file(base_dir, segments, bytes) do
    with :ok <- unit_file_path(segments),
         :ok <- no_link_on(base_dir, segments) do
      path = Path.join([base_dir | segments])
      # arca:bypass-ok=D — lay a publish's file into its scratch tree.
      File.mkdir_p!(Path.dirname(path))
      # arca:bypass-ok=D — same scratch tree, its parent made just above.
      File.write!(path, bytes)
    end
  end

  defp unit_file_path(segments) do
    case Prima.PathSafety.validate_segments(segments) do
      :ok -> :ok
      {:error, {_reason, message}} -> {:error, {:invalid_path, message}}
    end
  end

  # lstat each prefix of the path, the file's own included: a write follows
  # a link wherever it sits on the path.
  defp no_link_on(base_dir, segments) do
    1..length(segments)
    |> Enum.map(&Path.join([base_dir | Enum.take(segments, &1)]))
    # arca:bypass-ok=D — stat the tar-extract scratch entries.
    |> Enum.find(&match?({:ok, %File.Stat{type: :symlink}}, File.lstat(&1)))
    |> case do
      nil -> :ok
      link -> {:error, {:tincture_symlink_rejected, Path.relative_to(link, base_dir)}}
    end
  end

  # arca:bypass-ok=D — read a tar-extract scratch file for the commit's
  # lazy write; a vanished or unreadable scratch entry aborts the commit.
  defp read_scratch(base_dir, path) do
    case File.read(path) do
      {:ok, content} ->
        {:ok, content}

      {:error, reason} ->
        {:error, {:tincture_read_failed, Path.relative_to(path, base_dir), reason}}
    end
  end

  # Collect relative paths for unit commit, applying exclusions, symlink
  # checks, and a file-count cap in addition to the 256 MB gunzip limit.
  @max_tincture_entries 5_000

  defp collect_tincture_entries(base_dir, current_dir) do
    case do_collect_tincture_entries(base_dir, current_dir, {[], 0}) do
      {:ok, {acc, _n}} -> {:ok, Enum.reverse(acc)}
      {:error, _} = error -> error
    end
  end

  defp do_collect_tincture_entries(base_dir, current_dir, acc) do
    current_dir
    # arca:bypass-ok=D — list the tar-extract scratch dir.
    |> File.ls!()
    |> Enum.reduce_while({:ok, acc}, fn entry, {:ok, {list, n}} ->
      path = Path.join(current_dir, entry)

      cond do
        n >= @max_tincture_entries ->
          {:halt, {:error, {:tincture_too_many_files, @max_tincture_entries}}}

        # lstat, not stat: File.dir?/File.read follow symlinks, so a link
        # here would recurse into itself or copy a host file into Arca.
        # The validator refuses links too; this is the store-side backstop.
        # arca:bypass-ok=D — stat the tar-extract scratch entries.
        match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path)) ->
          {:halt, {:error, {:tincture_symlink_rejected, Path.relative_to(path, base_dir)}}}

        # arca:bypass-ok=D — walk the scratch tree.
        File.dir?(path) ->
          case do_collect_tincture_entries(base_dir, path, {list, n}) do
            {:ok, sub_acc} -> {:cont, {:ok, sub_acc}}
            {:error, _} = error -> {:halt, error}
          end

        true ->
          rel = Path.relative_to(path, base_dir)
          {:cont, {:ok, {[{String.split(rel, "/"), path} | list], n + 1}}}
      end
    end)
  end

  # ============================================================================
  # Dependency validation
  # ============================================================================
  #
  # A manifest's dependency refs must parse; the edges themselves are read
  # from the manifest at activation time (`Compendium.Activation`), so
  # nothing is stored here — a bad ref simply refuses the registration.

  defp validate_dependencies(_entry, nil), do: :ok

  defp validate_dependencies(entry, manifest) when is_binary(manifest) do
    case Jason.decode(manifest) do
      {:ok, decoded} ->
        validate_dependencies(entry, decoded)

      {:error, err} ->
        Logger.warning(
          "[Registry] Failed to decode manifest for dependency validation: #{inspect(err)}"
        )

        :ok
    end
  end

  defp validate_dependencies(entry, manifest) when is_map(manifest) do
    entry_id = entry[:id] || entry["id"]

    case DependencyResolver.extract_from_manifest(manifest, entry_id) do
      {:ok, _deps} ->
        :ok

      {:error, reason} ->
        Logger.warning("[Compendium.Registry] Failed to extract dependencies: #{inspect(reason)}")
        {:error, {:dependency_extraction_failed, reason}}
    end
  end

  # ============================================================================
  # MCP Boundary Helpers
  # ============================================================================

  # For local publisher, allow overwrite (skip check_not_exists).
  # Other publishers reject duplicates.
  defp put_entry(ctx, entry, claim) do
    Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), entry, claims(claim))
  end

  # A fill's claim, when the publish carries one, as a write's option.
  defp claims(nil), do: []
  defp claims(claim), do: [claim: claim]

  # Atomically insert or upsert depending on allow_overwrite.
  # For local publisher, always upsert (allow_overwrite semantics).
  # For non-local, use insert_entry to detect duplicates atomically.
  defp save_entry(ctx, entry, true = _allow_overwrite, claim) do
    put_entry(ctx, entry, claim)
  end

  defp save_entry(ctx, entry, false, claim) do
    if EntryPath.local_publisher?(entry.publisher) do
      put_entry(ctx, entry, claim)
    else
      case Arca.EntryStorage.insert_entry(
             Sanctum.Context.actor(ctx),
             entry,
             claims(claim)
           ) do
        {:ok, _} = ok ->
          ok

        {:error, :already_exists} ->
          {:error, {:already_exists, entry.name, entry.version}}

        error ->
          error
      end
    end
  end

  # ============================================================================
  # Index Operations
  # ============================================================================

  # The row of an entry's key, from what its ingress validated: a reagent's
  # validation carries its functions, exports and imports (`validate_reagent/3`),
  # a tincture's none of them, stored null.
  defp build_entry(ctx, {kind, publisher, name, version}, metadata, validation, opts) do
    now = DateTime.utc_now()
    source = Keyword.fetch!(opts, :source)
    manifest = Keyword.get(opts, :manifest)

    # Arca.EntryStorage validates the source value when writing the row.

    # Every ingress converges here, so this is the one place activation
    # identity is computed. Callers pass the already-decoded manifest so the
    # digest sees exactly what validation saw.
    with {:ok, release_digest} <-
           Compendium.ReleaseDigest.compute(validation.digest, Keyword.get(opts, :manifest_map)),
         {:ok, tags_json} <- Jason.encode(Map.get(metadata, :tags, [])),
         {:ok, described} <- described_columns(kind, validation) do
      entry =
        Map.merge(described, %{
          id: Compendium.EntryId.compute(kind, publisher, name, version, ctx.athanor_id),
          name: name,
          version: version,
          kind: kind,
          description: Map.get(metadata, :description, ""),
          tags: tags_json,
          category: Map.get(metadata, :category),
          license: Map.get(metadata, :license),
          digest: validation.digest,
          release_digest: release_digest,
          size: validation.size,
          manifest: manifest,
          publisher: publisher,
          publisher_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          source: source,
          signature_verified: Map.get(metadata, :signature_verified, false),
          signer_identity: Map.get(metadata, :signer_identity),
          signer_issuer: Map.get(metadata, :signer_issuer),
          inserted_at: now,
          updated_at: now
        })

      # Validate entry identity here — in the registry (the entry domain)
      # — so Arca.EntryStorage persists already-validated attributes. A
      # validation error returns directly (not wrapped as a JSON-encode
      # failure, which only the `<-` clauses above produce).
      with :ok <- validate_attrs(entry), do: {:ok, entry}
    else
      # A manifest the canonicalizer refuses (a float or null in a security
      # block) is a malformed release, not an encoding accident — keep the
      # typed reason so the publisher can see which field is at fault.
      {:error, {:invalid_manifest, _} = reason} -> {:error, reason}
      {:error, {:invalid_artifact_digest, _} = reason} -> {:error, reason}
      {:error, reason} -> {:error, {:json_encode_failed, reason}}
    end
  end

  # The JSON-text columns that describe a reagent, null for a tincture.
  defp described_columns("t", _validation),
    do: {:ok, %{functions: nil, exports: nil, imports: nil}}

  defp described_columns("r", validation) do
    with {:ok, functions} <- Jason.encode(validation.functions),
         {:ok, exports} <- Jason.encode(validation.exports),
         {:ok, imports} <- Jason.encode(validation.imports) do
      {:ok, %{functions: functions, exports: exports, imports: imports}}
    end
  end

  # ============================================================================
  # JSON Field Helpers
  # ============================================================================

  defp decode_json_fields(rows) when is_list(rows) do
    Enum.map(rows, &decode_row_json_fields/1)
  end

  # Local entries arrive as the plain, atom-keyed rows
  # `Arca.EntryStorage` answers and remote entries as maps; either has
  # its JSON-text columns decoded here, and its pinned reference added as
  # `:entry_ref`. A reagent's functions, exports and imports decode to
  # lists; a tincture's stay nil, since it has none.
  defp decode_row_json_fields(row) when is_map(row) do
    row
    |> add_entry_ref()
    |> Map.update(:tags, [], &decode_json/1)
    |> Map.update(:functions, nil, &decode_described/1)
    |> Map.update(:exports, nil, &decode_described/1)
    |> Map.update(:imports, nil, &decode_imports(&1, row))
    |> Map.update(:manifest, nil, &decode_manifest_json(&1, row))
  end

  # Imports that do not decode are unknown, never none: they reach every
  # reader as the text storage holds, which no reader takes for a list of
  # names (`Prima.Manifest.Embeds.why_not/3`). The line names the entry,
  # never the column's bytes.
  defp decode_imports(value, row) when is_binary(value) do
    case Prima.Json.decode(value) do
      {:ok, list} when is_list(list) ->
        list

      _malformed ->
        Logger.warning("[Compendium.Registry] imports malformed: #{entry_ref(row)}")
        value
    end
  end

  defp decode_imports(value, _row), do: value

  defp decode_described(nil), do: nil
  defp decode_described(value), do: decode_json(value)

  defp decode_manifest_json(nil, _row), do: nil
  defp decode_manifest_json(value, _row) when is_map(value), do: value

  # A manifest that does not decode is damage, and reaches every reader as
  # the bytes storage holds: `Prima.Manifest.decode_strict/1` refuses them,
  # where nil would read as an entry that declares nothing. The line
  # names the entry, never the manifest's bytes.
  defp decode_manifest_json(value, row) when is_binary(value) do
    case Prima.Json.decode(value) do
      {:ok, map} when is_map(map) ->
        map

      _malformed ->
        Logger.warning("[Compendium.Registry] manifest malformed: #{entry_ref(row)}")
        value
    end
  end

  defp add_entry_ref(entry), do: Map.put(entry, :entry_ref, entry_ref(entry))

  defp entry_ref(entry) do
    Prima.EntryRef.build(
      entry[:kind],
      EntryPath.normalize_publisher(entry[:publisher]),
      entry[:name],
      entry[:version]
    )
  end

  defp decode_json(nil), do: []
  defp decode_json(value) when is_list(value), do: value

  defp decode_json(value) when is_binary(value) do
    case Prima.Json.decode(value) do
      {:ok, list} when is_list(list) ->
        list

      other ->
        Logger.warning("[Registry] Failed to decode JSON list field: #{inspect(other)}")
        []
    end
  end

  # ============================================================================
  # Filter Functions
  # ============================================================================

  defp filter_by_tags(entries, nil), do: entries
  defp filter_by_tags(entries, []), do: entries

  defp filter_by_tags(entries, tags) do
    Enum.filter(entries, fn c ->
      entry_tags = Map.get(c, :tags, [])
      Enum.all?(tags, &(&1 in entry_tags))
    end)
  end

  # A library is a reagent, embeddable as its row says: derived on read,
  # never stored.
  defp filter_embeddable(entries, true) do
    Enum.filter(entries, fn entry ->
      entry.kind == "r" and Prima.Manifest.Embeds.embeddable?(entry.manifest, entry.imports)
    end)
  end

  defp filter_embeddable(entries, _not_asked), do: entries

  defp filter_by_license(entries, nil), do: entries

  defp filter_by_license(entries, license) do
    Enum.filter(entries, &(&1.license == license))
  end

  # ============================================================================
  # Validation
  # ============================================================================

  defp get_required(map, key) do
    case Map.get(map, key) || Map.get(map, to_string(key)) do
      nil -> {:error, {:missing_required, key}}
      "" -> {:error, {:missing_required, key}}
      value -> {:ok, value}
    end
  end

  # Only platform-scoped callers may publish in the reserved "cyfr"
  # namespace. Other namespaces, including "local", pass this check.
  defp validate_publish_namespace("cyfr", %Context{scope: :platform}), do: :ok
  defp validate_publish_namespace("cyfr", %Context{platform_admin: true}), do: :ok

  defp validate_publish_namespace("cyfr", %Context{}) do
    {:error, {:namespace_reserved, "the 'cyfr' namespace is reserved for CYFR's own entries"}}
  end

  defp validate_publish_namespace(_publisher, _ctx), do: :ok

  # Remote (registry-sourced) content must never mint into `local`,
  # however the ref was spelled on the way in — the policy is
  # `Compendium.NamespacePolicy`'s; this wraps its refusal in the publish
  # surface's error shape. Direct local publishes (no `:remote` origin)
  # are unaffected — same-machine callers, equivalent in trust to the
  # register path.
  defp validate_publish_origin(publisher, :remote) do
    case Compendium.NamespacePolicy.refuse_remote_ingress(publisher) do
      :ok -> :ok
      {:error, message} -> {:error, {:namespace_rejected, message}}
    end
  end

  defp validate_publish_origin(_publisher, _origin), do: :ok

  defp validate_name(name) do
    case Prima.EntryRef.validate_name(name) do
      :ok -> :ok
      {:error, msg} -> {:error, {:invalid_name, msg}}
    end
  end

  defp validate_publisher(publisher) do
    case Prima.EntryRef.validate_publisher(publisher) do
      :ok -> :ok
      {:error, msg} -> {:error, {:invalid_publisher, msg}}
    end
  end

  defp validate_version(version) do
    case Prima.EntryRef.validate_version(version) do
      :ok -> :ok
      {:error, msg} -> {:error, {:invalid_version, msg}}
    end
  end

  @doc """
  Validate entry-identity attributes before storage.

  Entry-identity rules live here, with the registry (the entry domain) —
  not in the Arca storage layer, which persists already-validated bytes. Checks
  that name/version/kind/publisher are present and each passes its
  `Prima.EntryRef` field validator. Returns `:ok` or `{:error, reason}`.
  """
  @spec validate_attrs(map()) :: :ok | {:error, term()}
  def validate_attrs(attrs) when is_map(attrs) do
    with {:ok, name} <- require_field(attrs, :name),
         {:ok, version} <- require_field(attrs, :version),
         {:ok, kind} <- require_field(attrs, :kind),
         {:ok, publisher} <- require_field(attrs, :publisher),
         :ok <- Prima.EntryRef.validate_name(name),
         :ok <- Prima.EntryRef.validate_version(version),
         :ok <- Prima.EntryRef.validate_kind(kind),
         :ok <- Prima.EntryRef.validate_publisher(publisher) do
      :ok
    end
  end

  defp require_field(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, to_string(key)) do
      nil -> {:error, {:missing_required, key}}
      "" -> {:error, {:missing_required, key}}
      value -> {:ok, value}
    end
  end

  # Every register path decodes the manifest strictly before this runs, so
  # the input is always nil or a map — a malformed manifest is rejected
  # upstream instead of silently passing validation with zero declarations.
  defp decode_manifest_strict(text) when is_binary(text), do: Prima.Manifest.parse(text)

  defp decode_manifest_strict(manifest) do
    case Prima.Manifest.decode_strict(manifest) do
      {:ok, map} -> {:ok, map}
      {:error, :malformed_manifest} -> {:error, {:invalid_manifest, @not_json_text}}
    end
  end

  # A tincture publish's manifest, as the JSON text the unit installs.
  defp required_manifest(metadata) do
    case get_required(metadata, :manifest) do
      {:ok, manifest} when is_binary(manifest) -> {:ok, manifest}
      {:ok, _not_text} -> {:error, {:invalid_manifest, @not_json_text}}
      {:error, _} = missing -> missing
    end
  end

  # The needs/caps blocks are digest-covered manifest vocabulary; a manifest
  # carrying a malformed block is refused at every register/publish ingress
  # — through the ONE validator, `Prima.Manifest.validate/3` (closed key
  # roster, needs/caps owners), with the storage layer's guest-path
  # predicate. Its refusal is this surface's, as the validator answers it,
  # and `Prima.Refusal` words it (`Prima.Manifest.words/1`).
  # The blocks' grammar alone: what a unit the tree registers is held to,
  # its dependencies registered in whatever order the scan meets them. A
  # reagent's embeds pins no reference of its own, which its manifest
  # alone shows only when it declares all of its identity, so the block is
  # held to the reference the entry registers as, from its folder or its
  # publish.
  defp validate_manifest_grammar(manifest, {kind, publisher, name, version}),
    do:
      Prima.Manifest.validate(manifest, &Arca.Storage.valid_guest_path?/1,
        reference: Prima.EntryRef.build(kind, publisher, name, version)
      )

  # ============================================================================
  # Registration Helpers
  # ============================================================================

  defp validate_register_namespace(publisher) do
    case Compendium.NamespacePolicy.require_local_register(publisher) do
      :ok -> :ok
      {:error, message} -> {:error, {:namespace_rejected, message}}
    end
  end

  # ---------------------------------------------------------------------------
  # Arca-based readers: the tree a unit's row is derived from
  # ---------------------------------------------------------------------------

  defp read_manifest_arca(ctx, segments) do
    case Arca.get(Sanctum.Context.actor(ctx), segments ++ [EntryPath.manifest_name()]) do
      {:ok, content} ->
        Prima.Manifest.parse(content)

      {:error, :not_found} ->
        {:error, missing_manifest()}

      {:error, reason} ->
        {:error, {:manifest_read_error, reason}}
    end
  end

  defp read_wasm_binary_arca(ctx, segments) do
    case Arca.get(Sanctum.Context.actor(ctx), segments ++ [EntryPath.wasm_name()]) do
      {:ok, bytes} ->
        {:ok, bytes}

      {:error, :not_found} ->
        {:error, {:missing_wasm, "#{EntryPath.wasm_name()} not found"}}

      {:error, reason} ->
        {:error, {:wasm_read_error, reason}}
    end
  end

  # A reagent's WIT folder in its version directory, as files relative to
  # it: none when the directory has no `wit/`.
  defp read_wit_arca(ctx, segments) do
    case Arca.read_subtree(Sanctum.Context.actor(ctx), segments ++ [EntryPath.wit_name()]) do
      {:ok, pairs} -> {:ok, pairs}
      {:error, :not_found} -> {:ok, []}
      {:error, reason} -> {:error, {:wit_read_error, reason}}
    end
  end

  defp validate_artifact_arca(ctx, segments, "t", _manifest) do
    case Arca.read_subtree(Sanctum.Context.actor(ctx), segments) do
      {:ok, pairs} -> Compendium.TinctureValidator.validate_from_pairs(pairs)
      {:error, reason} -> {:error, {:tincture_read_error, reason}}
    end
  end

  defp validate_artifact_arca(ctx, segments, "r", manifest) do
    with {:ok, wasm_bytes} <- read_wasm_binary_arca(ctx, segments),
         {:ok, wit_files} <- read_wit_arca(ctx, segments) do
      validate_reagent(wasm_bytes, wit_files, manifest)
    end
  end

  # A publish's unit files under `wit/`, relative to the folder.
  defp wit_files(unit_files) do
    wit = EntryPath.wit_name()
    for {[^wit | rel], bytes} <- unit_files, rel != [], do: {rel, bytes}
  end

  # A reagent's component checked and described, as every ingress of one
  # registers it: `Prima.Wasm.validate/1` (size, preamble, refused
  # features, the names of its exports and imports), the libraries its
  # manifest's `embeds` pins proved from these bytes
  # (`Prima.Manifest.Embeds.verify/2`), then its functions (`functions/2`).
  # Answers the validation with `:functions` beside its `:exports` and
  # `:imports`. Every row a reagent lands as is built from this answer and
  # the manifest it checked, so a row's pins are always ones its own
  # digest's bytes hold: the count admission signs (`Opus.Admission`)
  # comes from no manifest these bytes did not prove, a same-version
  # rebuild's included.
  defp validate_reagent(wasm_bytes, wit_files, manifest) do
    with {:ok, validation} <- Validator.validate(wasm_bytes),
         :ok <- names_read_whole(validation),
         {:ok, _count} <-
           Prima.Manifest.Embeds.verify(validation, Prima.Manifest.Embeds.from_manifest(manifest)),
         {:ok, functions} <- functions(wasm_bytes, wit_files) do
      {:ok, Map.put(validation, :functions, functions)}
    end
  end

  # The stored imports are what a reader decides by (an embeddable library
  # names only WASI's), so a component whose names were not all read is
  # refused rather than described by part of them.
  defp names_read_whole(%{complete: true}), do: :ok
  defp names_read_whole(%{digest: digest}), do: {:error, {:reagent_unreadable, digest}}

  # The functions document of a reagent version: the component's and its
  # WIT folder's `wasm-tools component wit --json`, compared by
  # `Prima.JsonForm.functions/2`, whose first difference is the refusal
  # `{:wit_mismatch, path}`. A version with no folder is read as a folder
  # with no world, which describes no component.
  defp functions(wasm_bytes, wit_files) do
    with {:ok, binary} <- Prima.ReagentFeatures.wit(wasm_bytes),
         {:ok, folder} <- folder_wit(wit_files) do
      Prima.JsonForm.functions(folder, binary)
    end
  end

  defp folder_wit([]), do: {:ok, %{"worlds" => []}}
  defp folder_wit(wit_files), do: Prima.ReagentFeatures.wit({:folder, wit_files})

  # Infer the entry's key from Arca segments — the one parser
  # (`Compendium.EntryPath.parse/1`), no Path.split, no filesystem
  # lookup.
  defp infer_segment_metadata(segments) do
    case EntryPath.parse(segments) do
      {:ok, %{rest: [], kind: kind, publisher: publisher, name: name, version: version}} ->
        {:ok, {kind, publisher, name, version}}

      _not_a_version_dir ->
        {:error,
         {:invalid_path,
          "expected entries/{publisher}/{kind}/{name}/{version}/, got #{Enum.join(segments, "/")}"}}
    end
  end

  @doc false
  # A published release is immutable: the same (publisher, kind, name,
  # version) may never come to mean different code or different declared
  # capability. Re-publishing identical content is allowed — an OCI re-pull
  # is idempotent and legitimately refreshes signature metadata — but
  # anything else is refused.
  #
  # Deliberately compares artifact bytes AND the manifest verbatim rather
  # than the release digest: the release digest covers only the
  # security-relevant manifest subset, so a digest-keyed check would let a
  # republish silently rewrite a release's description in place.
  #
  # The directory/scanner ingress does not call this. That exemption is
  # keyed on the ingress path, never on the publisher string: a local
  # rebuild legitimately produces new bytes at an unchanged version, and it
  # takes a new activation identity to say so.
  defp check_release_immutable(ctx, {kind, publisher, name, version} = key, digest, manifest_json) do
    case release_status(ctx, key, digest, manifest_json) do
      :absent ->
        :ok

      :identical ->
        :ok

      {:error, reason} ->
        # A database fault must not read as "no prior release" — that would
        # let a republish overwrite an existing version with different bytes
        # during the exact window this check exists to close.
        {:error, {:release_status_unavailable, reason}}

      :differs ->
        {:error,
         {:release_immutable, %{publisher: publisher, kind: kind, name: name, version: version}}}
    end
  end

  defp release_status(ctx, {kind, publisher, name, version}, digest, manifest_json) do
    case Arca.EntryStorage.get_entry(
           Sanctum.Context.actor(ctx),
           name,
           version,
           publisher,
           kind
         ) do
      {:ok, existing} ->
        if existing.digest == digest and existing.manifest == manifest_json,
          do: :identical,
          else: :differs

      {:error, :not_found} ->
        :absent

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  # What a manifest says of its entry, the row's columns read from it.
  @spec manifest_metadata(map()) :: %{
          description: String.t(),
          tags: [term()],
          category: String.t() | nil,
          license: String.t() | nil
        }
  def manifest_metadata(manifest) do
    %{
      description: manifest["description"] || "",
      tags: manifest_tags(manifest),
      category: manifest["category"],
      license: manifest["license"]
    }
  end

  defp manifest_tags(manifest) do
    case manifest["tags"] do
      tags when is_list(tags) -> tags
      _ -> []
    end
  end

  # ============================================================================
  # Cleanup Helpers
  # ============================================================================

  defp cleanup_entry_associations(ctx, entry) do
    kind = entry.kind
    publisher = EntryPath.normalize_publisher(Map.get(entry, :publisher))

    # Delete entire version directory (wasm, wit/, manifest, README, src/,
    # etc.) — and PROPAGATE a failure: the caller keeps the row when the
    # bytes survive, so DB and storage cannot diverge. (A missing tree is
    # `:ok` by the delete_tree contract.)
    version_dir = EntryPath.version_dir(kind, publisher, entry.name, entry.version)

    case Arca.delete_tree(Sanctum.Context.actor(ctx), version_dir) do
      :ok ->
        # Clean up empty parent directories (name, kind, then publisher)
        maybe_remove_empty_dir(ctx, EntryPath.name_dir(kind, publisher, entry.name))
        maybe_remove_empty_dir(ctx, EntryPath.kind_dir(kind, publisher))
        maybe_remove_empty_dir(ctx, EntryPath.publisher_dir(publisher))

        :ok

      # The member's slot is not live: the unit's retirement refused it with
      # nothing removed, and the caller is told so as itself.
      {:error, :not_owner} = refused ->
        refused

      {:error, reason} ->
        {:error, {:storage_delete_failed, reason}}
    end
  end

  @doc false
  def invalidate_executor_caches(%Context{athanor_id: athanor_id, instance: instance}) do
    # Every writer keys through Arca.Cache.Keys, so the sweep matches exactly
    # what was written: entry metadata (Opus.Admission) and resolved
    # activations (Compendium.Activation) — both functions of this athanor's
    # registry. Compiled components are keyed by digest and need no sweep: a
    # changed component is a changed digest. The registry's epoch moves
    # first: an activation derived from what the registry held
    # before this change, stored before or after this sweep, answers no read
    # that begins after it (`Arca.Cache.Epoch`); the drops are cleanup.
    actor = Prima.Actor.in_athanor(instance, athanor_id)

    Arca.Cache.Epoch.advance(Arca.Cache.Keys.registry_epoch(actor))

    Arca.Cache.delete_match(Arca.Cache.Keys.match_entry_meta(actor))

    Arca.Cache.delete_match(Arca.Cache.Keys.match_activation(actor))

    Logger.debug(
      "[Compendium.Registry] Invalidated entry execution caches for athanor #{athanor_id}"
    )
  end

  # Local directory cleanup is a non-atomic list-then-delete. A concurrent
  # publish between those operations can be removed by the delete.
  defp maybe_remove_empty_dir(ctx, dir_path) do
    case Arca.list(Sanctum.Context.actor(ctx), dir_path) do
      {:ok, []} ->
        Arca.delete_tree(Sanctum.Context.actor(ctx), dir_path)

      _ ->
        :ok
    end
  end
end
