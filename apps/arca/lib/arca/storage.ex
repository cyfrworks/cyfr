# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Storage do
  @moduledoc """
  Behaviour for storage adapters.

  All paths are lists of segments, e.g. `["data", "notes.txt"]`.
  The adapter handles joining to the actual storage location.

  ## Single seam policy

  All file/blob/cache I/O in CYFR flows through this behaviour. Adding a new
  `File.*` / `Path.wildcard` call elsewhere in `apps/cyfr/lib` is a
  regression — the same code would then behave differently on the local
  filesystem and on a configured object-store adapter. Locus
  (`apps/locus/keeper`) holds no tenant state and reaches storage only
  through the control plane; the files it touches are a runner's, a
  build's or a program's own sandbox.

  The seam is the filesystem row of `Cyfr.Boundaries` (`filesystem_seam/0`),
  and `Cyfr.BoundariesTest` holds every application's `lib` to it: a direct
  filesystem call fails unless a comment `# arca:bypass-ok=<group>` is on
  its line or within the four lines above it, or a comment of its module
  says `# arca:bypass-ok=<group> — entire module` once. The words in a
  string or a document are not a marker. To intentionally bypass, mark the
  call with a comment like `# arca:bypass-ok=B` (matching the group
  letter).

  | Group | When | Why bypass is OK | Examples |
  |-------|------|------------------|----------|
  | A | Inside the adapter itself | The adapter IS the layer that translates segments to bytes. | `Arca.Adapters.Local`, any configured object-store adapter |
  | B | Pre-Arca bootstrap | Code runs before `Arca.Repo` / config is up; chicken-and-egg. | `Arca.Instance`'s directory and writability probe before it opens a file, `Arca.Instance.Offline`'s exclusive creation of one, `Cyfr.EnvFiles` reading the operator's `.env` |
  | C | Compile-time embedded resources | Module attribute `@external_resource` — not runtime I/O. | `@sdk_source`, `@reagent_guide`, `@wit_files_*` |
  | D | Local-only sandbox / OS toolchain / user-import boundary / the host's own files | Tar extraction tmp dirs, cargo build sandbox, user-supplied filesystem paths during publish. After validation, content rejoins Arca. The host's state and the storage reserve's file lie outside every athanor's tree and every adapter. | `Compendium.Registry.extract_and_store_tincture`, `Cyfr.HostState`, `Cyfr.StorageReserve` |
  | E | Repo-local code generation | The output is a source file under version control, never an athanor's tree; there is no tenant, adapter or context in reach. | `Mix.Tasks.Ops.Gen.Cli` |

  Any code that doesn't fit one of these groups must use `Arca` (which dispatches
  to the bound CYFR's adapter, `configured_adapter/0`).

  ## Path Scoping

  Every logical path is tenant-relative: the athanor always comes from the
  context, never from the segments. Scoping keys on the first segment:

  - **Seed media**: `["seed", root | rest]` — the install media every
    athanor is provisioned from (`seed/entries` the bundle,
    `seed/aqua` the Aqua template; `seed_roots/0` is the roster). Read in
    place from the one seed tree (`:seed_path`), reachable only by
    system contexts, never stored through an adapter.
  - **Global paths**: `cache`, `system`, `shared` → stored at root level
  - **Tenant-scoped paths**: the closed roster in `tenant_roots/0` →
    stored verbatim under the context's athanor (see `tenant_segments/1`).
    Naming another athanor's tree is structurally impossible — there is no
    place in the path to put an athanor; platform code opens an athanor
    the way it does for rows, with a context focused on it. Each scope has
    exactly one spelling module for its intra-root shapes:
    `entries/` → `Compendium.EntryPath`; `aqua/` →
    `Compendium.AquaPath`; `threads/` →
    `Arca.ThreadStorage.blob_root/1` (the thread domain's one
    module owns both planes' spellings); `data/` — what reagents
    store — has none by design (the guest names its own paths inside it;
    `guest_scopes/0` says which roots a guest may name at all, applied by
    `Opus.GuestStorage` at the guest boundary, so a `data/` grant can
    never see a host scope). The
    global roots keep their literal at their single consumer, with a
    roster-membership witness in that consumer's test.
  - **Anything else** → refused (`authorize_path/2`): an unknown first
    segment is never silently minted as a new subtree.

  `namespace` is a user-identity field and is NOT part of the path.

  `physical_segments/2` is the single translation from this logical
  vocabulary to the stored layout; every adapter joins its output under one
  storage root, so publishing in one athanor never overwrites another's
  blobs. A new athanor is
  provisioned with its own copy of the shipped baseline (`Arca.Overlay`).

  ## Storage Structure

  One runtime root per CYFR, its storage (`storage!/0`): a local root, or
  an object store that mirrors the same key shape under its prefix:

      data/
      ├── cyfr.db                        # SQLite database (all structured data)
      ├── cache/                         # Global: immutable cached artifacts
      │   └── oci/                       # blobs/sha256/{hex}; manifests/{registry}/{repo}/{tag}.json
      ├── system/                        # Global: server-internal scratch (health probe)
      ├── shared/{thread_id}/            # Global: a shared thread's attachments
      └── athanors/{athanor_id}/         # Tenant-scoped: everything the athanor owns
          ├── entries/{publisher}/{kind}/{name}/{version}/
          ├── aqua/                      # the athanor's Aqua agent definitions
          ├── threads/                   # chat attachment blobs
          ├── notes/                     # host-only notes kept out of a thread
          ├── payloads/                  # retained execution bodies — tenant-reserved, system-written
          ├── staging/                   # content staged for a fenced publication — tenant-reserved
          └── data/                      # what reagents store — the guest's `data/` scope

  Per-athanor settings are rows, never blobs — the `athanors.settings`
  document, and retention settings in their own `retention_settings` rows;
  the tree holds only content.

  The seed media every athanor is provisioned from is not stored state —
  each root is a same-named subdirectory of the one seed tree
  (`:seed_path`, the repo's `seed/` on a checkout, `/app/seed` in Docker),
  copied into the athanor at provisioning and on a pull: the entry
  bundle at `seed/entries` (baked into the image) and the Aqua template
  at `seed/aqua` (the operator-editable mount).

  ## The volume vs. the seed tree

  Two trees, two lifetimes — the split is load-bearing, never merge them:

  - everything under a CYFR's storage root is **mutable state**: volume-mounted,
    backed up, gitignored (CI asserts it), owned by athanors or the server.
  - everything under `:seed_path` is **install media**: git-tracked or
    image-baked, read-only at this facade and at every adapter. A new
    image ships a new default; what an athanor holds is its own copy,
    offered the newer version and never changed under it. The operator's
    Aqua mount (`./aqua` → `/app/seed/aqua` in compose) is operator input,
    not athanor state.

  At-rest encryption of the volume or bucket is the operator's concern
  (disk/volume encryption, S3 default SSE) — the blob plane holds content
  only; secrets are always `Sanctum.Cipher`-sealed database rows and never
  become blobs.

  ## Structured Logs (database only)

  MCP request logs, execution records, and policy consultation logs are stored
  exclusively in database tables (`mcp_logs`, `executions`, `policy_logs`).
  They are NOT written to disk files.

  ## Implementations

  - `Arca.Adapters.Local` - filesystem storage, for a CYFR whose storage
    is a local root
  - `Arca.Adapters.S3` - S3-compatible storage, for a CYFR whose storage
    is an object store

  `configured_adapter/0` picks one by the bound CYFR's storage
  (`storage!/0`).

  > #### Deployment isolation {: .warning}
  >
  > **Two CYFRs must not share a storage root.** Each opening names its
  > own filesystem path or object-store bucket/prefix
  > (`Arca.Instance.Target`).

  ## Tenancy

  Tenant-scoped paths use the athanor id built by `tenant_segments/1`.
  Every athanor of a CYFR shares that CYFR's storage root (filesystem path
  or object-store bucket prefix); isolation comes from the athanor segment.

  `Prima.Actor.user_id` (a person's `usr_…`, or a synthetic principal
  such as `"webhook:<slug>"`) and `namespace` are identity
  fields (attribution, display, tincture tokens) — they are *not* path
  primitives. Only `athanor_id` shapes the on-disk layout, so members of an
  athanor share its storage.

  ## Usage

  Services use the main `Arca` module which dispatches to the bound CYFR's adapter:

      actor = Prima.Actor.in_athanor(instance, "ath_test")

      # Tenant-scoped (auto-prefixed with {athanor_id}/)
      Arca.put(actor, ["data", "notes.txt"], content)

      # Global (no tenant prefix)
      Arca.put(actor, ["cache", "oci", "sha256_abc"], wasm_binary)
  """

  @type path :: [String.t()]

  @typedoc """
  What an adapter callback answers besides success. Common reasons:
  `:not_found`; `:symlink_denied` (Local refuses links); `:enotdir`
  (listing a file); `:object_too_large` (S3's append past its ceiling);
  `{:s3_error, status}` and raw `File.posix()` atoms for transport and
  filesystem failures. A directory is not a readable object: `get/2` and
  `serve_to_conn/4` on one answer `:not_found` on every adapter. The
  facade adds its own vocabulary on top — see the Errors section in
  `Arca`'s moduledoc.
  """
  @type error ::
          {:error,
           :not_found
           | :symlink_denied
           | :enotdir
           | :object_too_large
           | {:s3_error, non_neg_integer()}
           | atom()
           | term()}

  # The one layout table: every root this layer knows, one row each —
  # `{root, class, guest-facing name, seed relationship, console tier}`.
  # The rosters below (`tenant_roots/0`, `global_prefixes/0`,
  # `guest_scopes/0`, `seed_roots/0`, `overlay_roots/0`,
  # `reserved_roots/0`, `console_folders/0`) are derived views of this
  # table, so a new kind of state is a new row — never another list to
  # keep in step, and a typo cannot desynchronize one roster from the
  # others.
  #
  # - class: `:tenant` roots live under `athanors/{athanor_id}/`;
  #   `:tenant_reserved` roots live there too but only the server's own
  #   machinery may mutate them (`Arca.Overlay`'s internal-write scope or
  #   a `system: true` actor);
  #   `:global` roots stay at the storage root.
  # - guest name: what a WASM guest may call the root (`nil` = host-only,
  #   invisible at the guest boundary). A guest scope is a physical
  #   SIBLING of the host scopes, never their parent, so a `data/` grant
  #   can never see them.
  # - seed: how the root relates to the seed tree (`seed/{root}`) — one
  #   model: `:overlay` names a root whose shipped default lives there
  #   (`Arca.Overlay`): the athanor's tree holds its own copy of every
  #   shipped unit, taken at provisioning or by a pull, marked by origin
  #   and marked again on edit; a release changes nothing the athanor
  #   holds — a newer shipped unit reads as available until pulled. The
  #   unit granularity IS the copy and upgrade granularity (an aqua file,
  #   an entry's version directory).
  #   The unit shapes themselves are the domain's: each overlaid root
  #   has an `Arca.Storage.UnitLocator` in the registry the boot installs
  #   (`Compendium.EntryPath`, `Compendium.AquaPath`), and
  #   `locate/1` below is the one lookup. `nil` — no seed counterpart.
  #   A future overlaid root is one row here plus one locator module
  #   (and, if its media has validity rules, a provisioning seed-check).
  # - console tier: how the Files page and the `file` tool show the root
  #   to a person (`Arca.Files`). `:open` is theirs to fill and clear;
  #   `:shaped` holds units a grammar shapes — files are edited in
  #   place, units are made and removed by the domain's own verbs;
  #   `:removable` is shown, downloaded and deleted here, written only by
  #   its own surface;
  #   `:read` is shown and downloaded here, managed on its own page;
  #   `:system` is the server's own and is not shown at all.
  #
  # The volume holds more than Arca paths: `cyfr.db` (+ WAL/SHM) lives
  # inside a local storage root (`storage!/0`), and Caddy keeps its own named volumes — none of
  # them are, or should become, rows here.
  # Arca addresses tenant and global blobs; everything else on the volume
  # is another program's file.
  require Prima.TestSeam

  @entries_root hd(Prima.EntryPath.base_prefix())

  @layout [
    {"aqua", :tenant, nil, :overlay, :shaped},
    # The entry tree, at the one spelling of its root
    # (`Prima.EntryPath.base_prefix/0`).
    {@entries_root, :tenant, @entries_root, :overlay, :shaped},
    {"threads", :tenant, nil, nil, :removable},
    # Host-only notes belong to the athanor in focus and survive thread
    # deletion. Guests have no direct storage scope for this root.
    {"notes", :tenant, nil, nil, :read},
    # An execution's retained input and result bytes, referenced by an
    # `execution_payloads` row. Host-only: what a run was given and
    # what it answered is the athanor's record, never a path a guest
    # writes — and reserved, so only the payload store's own writes
    # (`Arca.ExecutionPayloads`, under the internal-write scope) change
    # bytes a row names by digest. Two prefixes under it are a file
    # offer's (`Arca.FileOffers`): `payloads/offers/<offer id>/`, the
    # sender's snapshot a `file_offers` row owns until the offer ends, and
    # `payloads/receipts/<offer id>/<attempt>/`, the recipient's custody
    # copy a `file_receipts` row names until its publication completes. Both are
    # released by their rows and their own retention kinds, never by the
    # staging sweep, which reads only `staging/`.
    {"payloads", :tenant_reserved, nil, nil, :system},
    # Content staged for a fenced publication (`stage/3`), each attempt
    # under a key of its own and referenced in place once published
    # (`Arca.FencedPublication`). Host-only and reserved: only the
    # staging store's own writes change bytes a `storage_staging` row
    # names.
    {"staging", :tenant_reserved, nil, nil, :system},
    # Each guest object's generations, `objects/<generation>/<path>`, one
    # object per generation of a path under `data/` (`Arca.ObjectRevisions`).
    # Host-only and reserved, and refused to every reader of the facade:
    # a path's visible bytes are the generation its row settled on, read
    # through the row, never a generation named here.
    {"objects", :tenant_reserved, nil, nil, :system},
    {"data", :tenant, "data", nil, :open},
    {"cache", :global, nil, nil, :system},
    {"system", :global, nil, nil, :system},
    # A shared thread's attachments, `shared/{thread_id}/…`: no athanor's,
    # opened by the system actor alone, as `cache/` and `system/` are.
    # Who may read or write one is the thread's seat check in Sanctum.
    {"shared", :global, nil, nil, :system}
  ]

  @doc """
  The adapter of the CYFR the calling process is bound to, by its storage
  (`storage!/0`): `Arca.Adapters.Local` for a local root,
  `Arca.Adapters.S3` for the object store. The one spelling, shared by
  the `Arca` facade and the `Arca.Overlay` decorator so the two can never
  disagree. A test build may name another (`:test_storage_adapter`, a
  test seam: `Prima.TestSeam`), for a fault double.
  """
  @spec configured_adapter() :: module()
  def configured_adapter do
    Prima.TestSeam.value(nil, fn -> Application.get_env(:arca, :test_storage_adapter) end) ||
      adapter_of(storage!())
  end

  defp adapter_of({:local, _root}), do: Arca.Adapters.Local
  defp adapter_of({:s3, _options}), do: Arca.Adapters.S3

  @doc """
  The storage of the CYFR the calling process is bound to
  (`Arca.Instance.binding/0`), as its opening was given it
  (`Arca.Instance.Target`): `{:local, root}` or `{:s3, options}`. Every
  root a storage call resolves comes from here, so one CYFR's call never
  reaches another's tree. Raises `ArgumentError` outside a binding of an
  open CYFR, as a repo call does. A test build may name another
  (`:test_storage`, a test seam: `Prima.TestSeam`).
  """
  @spec storage!() :: Arca.Instance.Target.storage()
  def storage! do
    Prima.TestSeam.value(nil, fn -> Application.get_env(:arca, :test_storage) end) ||
      bound_storage!()
  end

  defp bound_storage! do
    with {:ok, %Prima.Instance{} = instance, _role} <- Arca.Instance.binding(),
         {:ok, %Arca.Instance.Target{storage: storage}} <- Arca.Instance.target(instance) do
      storage
    else
      _unbound_or_closed ->
        raise ArgumentError, "a storage call outside a binding of an open CYFR"
    end
  end

  @doc """
  Global path prefixes that are NOT tenant-scoped.

  These paths are stored at the root level — they bypass the
  `athanors/{athanor_id}/` prefix that `tenant_segments/1` builds for
  everything else.

  - `cache` — global cache (OCI blobs, etc.) under `data/cache/`
  - `system` — server-internal scratch (the storage health probe) under
    `data/system/`
  - `shared` — a shared thread's attachments under `data/shared/{thread_id}/`

  The Aqua soul, crew and packs of scrolls (`aqua/aqua.md`,
  `aqua/crew/*.md`, `aqua/scrolls/<pack>/`) are the athanor's own — an
  ordinary tenant path, served through the seed overlay like
  `entries/`.
  """
  @global_prefixes for {root, :global, _guest, _seed, _tier} <- @layout, do: root

  def global_prefixes, do: @global_prefixes

  # The closed roster of tenant scopes. Every athanor tree holds exactly
  # these subtrees; an unknown first segment is refused, never silently
  # minted as a new subtree. A new kind of tenant state is a new row in
  # `@layout`.
  @tenant_roots for {root, class, _guest, _seed, _tier} <- @layout,
                    class in [:tenant, :tenant_reserved],
                    do: root

  @doc """
  The tenant scopes: the first segments a tenant-scoped path may start
  with, each a subtree of `athanors/{athanor_id}/`. `authorize_path/2`
  refuses everything outside this roster (and outside the seed/global
  vocabularies), so a typo'd or invented root is a typed refusal instead
  of a brand-new subtree.
  """
  @spec tenant_roots() :: [String.t()]
  def tenant_roots, do: @tenant_roots

  # What a narrow storage key reads through the `arca://files/` resource:
  # the roots an agent or a thread could have filled. A person reads every
  # tenant root; the athanor's entries, its assistant tree, its notes
  # and its payloads stay out of a key's reach.
  @key_read_roots ["threads", "data"]

  unless Enum.all?(@key_read_roots, &(&1 in @tenant_roots)),
    do: raise(CompileError, description: "a key read root is not a tenant root")

  @doc """
  The tenant roots a key holding `:storage_read` without `:admin` reads
  through the `arca://files/` resource — `threads/` and `data/`, a subset
  of `tenant_roots/0`. The caller that admitted the read chooses between
  the two lists; the reader intersects whatever it is given with
  `tenant_roots/0`.
  """
  @spec key_read_roots() :: [String.t()]
  def key_read_roots, do: @key_read_roots

  # Tenant roots only the server's own machinery may mutate: `payloads/`
  # holds bytes an `execution_payloads` row names by digest, `staging/`
  # bytes a `storage_staging` row does and `objects/` the generations an
  # `object_generations` row does, so a member-level write there could put
  # other bytes behind a recorded digest or generation. Reads stay
  # ordinary tenant reads, but for `objects/`, which the facade refuses.
  @reserved_roots for {root, :tenant_reserved, _guest, _seed, _tier} <- @layout, do: root

  @doc """
  The reserved tenant roots: subtrees of the athanor's tree that only the
  overlay's internal-write scope (`Arca.Overlay.with_internal_writes/1`)
  or a `system: true` actor may mutate — `Arca.mutating/4`
  enforces it. They live and die with the tree (an athanor purge deletes
  them like any tenant bytes); only who may write them differs.
  """
  @spec reserved_roots() :: [String.t()]
  def reserved_roots, do: @reserved_roots

  # The guest (WASM) storage vocabulary: the roots a guest may name, each
  # mapped to the tenant scope it stores under — the athanor's root of the
  # same name, a physical sibling of the host scopes (aqua/,
  # threads/) so a `data/` grant can never see them.
  @guest_scopes Map.new(
                  for {root, _class, guest, _seed, _tier} <- @layout,
                      guest != nil,
                      do: {guest, root}
                )

  @doc """
  The guest storage scopes: what a WASM guest may name in a path, mapped
  to the tenant scope each one stores under. `Opus.GuestStorage`
  applies this at the guest boundary; keeping the map here means the
  roots a guest may reach are written down in the one layout table.
  """
  @spec guest_scopes() :: %{String.t() => String.t()}
  def guest_scopes, do: @guest_scopes

  # What a person sees of the tree: the roots of the open, shaped and read
  # tiers, by name; the system tier is not a folder at all.
  @tier_order [:open, :shaped, :removable, :read]
  @console_folders for tier <- @tier_order,
                       {root, class, _guest, _seed, ^tier} <- @layout,
                       class in [:tenant, :tenant_reserved],
                       do: %{name: root, root: root, tier: tier}

  @console_scopes Map.new(@console_folders, &{&1.name, &1.root})
  @tiers Map.new(@layout, fn {root, _class, _guest, _seed, tier} -> {root, tier} end)

  @typedoc """
  How a root is shown to a person: `:open` (theirs to fill and clear),
  `:shaped` (units a grammar shapes, edited in place), `:removable` (shown,
  downloaded and deleted, written only by its own surface), `:read` (shown
  and downloaded, managed on its own page), `:system` (not shown).
  """
  @type tier :: :open | :shaped | :removable | :read | :system

  @doc """
  The folders the Files page and the `file` tool show, in tier order:
  each with its console `name`, its physical `root` and its `tier`. The
  system tier is absent by construction.
  """
  @spec console_folders() :: [%{name: String.t(), root: String.t(), tier: tier()}]
  def console_folders, do: @console_folders

  @doc """
  The console's folder vocabulary mapped to the tenant root each folder
  stores under — `%{"data" => "data", "entries" => "entries", …}`.
  """
  @spec console_scopes() :: %{String.t() => String.t()}
  def console_scopes, do: @console_scopes

  @doc "The console tier of a root; `nil` for a name the layout does not know."
  @spec tier(String.t()) :: tier() | nil
  def tier(root) when is_binary(root), do: Map.get(@tiers, root)

  @doc """
  Whether `name` is spelled like an in-flight atomic write (`<file>.tmp.<n>`,
  the shape `Arca.Adapters.Local` renames over its target, and the staged
  and retired trees of its `replace_tree/3`). One predicate, two consumers:
  the facade reserves the shape on writes so no adapter ever stores content
  a Local listing would hide, and the Local adapter — the only one that
  creates the shape — hides it from listings and walks (S3 never stores
  one, so it filters nothing).
  """
  @spec tmp_name?(String.t()) :: boolean()
  def tmp_name?(name) when is_binary(name), do: name =~ ~r/\.tmp\.\d+$/

  @doc """
  Classify a logical path by its first segment: `:seed` (install media),
  `:global` (`cache/`, `system/`, `shared/`), `:tenant` (the closed roster in
  `tenant_roots/0`, plus the empty path — the athanor's whole tree), or
  `:invalid` (everything else — refused at the `Arca` gate).

  The one classification `physical_segments/2`, `authorize_path/2` and
  `Arca`'s usage-cache invalidation all share.
  """
  @spec classify(path()) :: :seed | :global | :tenant | :invalid
  def classify(["seed" | _]), do: :seed
  def classify([root | _]) when root in @global_prefixes, do: :global
  def classify([root | _]) when root in @tenant_roots, do: :tenant
  def classify([]), do: :tenant
  def classify(_), do: :invalid

  # Seed roots are local subdirectories of :seed_path. They use the same
  # :overlay layout filter as overlay_roots/0.
  @seed_roots for {root, _class, _guest, :overlay, _tier} <- @layout, do: root

  @doc """
  The seed-media roots: the logical `["seed", root | rest]` prefixes, each a
  same-named subdirectory of the one seed tree (`:seed_path`). `Arca` pins
  them to the Local adapter, `authorize_path/2` admits only system contexts,
  and `Arca.Adapters.Local.build_path/2` routes them under the seed tree —
  outside the storage root.
  """
  @spec seed_roots() :: [String.t()]
  def seed_roots, do: @seed_roots

  @doc """
  The logical prefix of one seed root — `["seed", root]`, the one spelling
  of the seed vocabulary (`Arca.Overlay`, `Compendium.AquaTemplate` and
  `Sanctum.Provisioning`'s bundle-presence probe consume it). A root
  outside `seed_roots/0` raises (fail closed, like the rest of this
  module).

  ## Examples

      iex> Arca.Storage.seed_prefix("entries")
      ["seed", "entries"]
  """
  @spec seed_prefix(String.t()) :: path()
  def seed_prefix(root) when root in @seed_roots, do: ["seed", root]

  @doc """
  The inverse of `seed_prefix/1`'s vocabulary: strip the `"seed"` head
  from a seed-side path, back to logical segments — the one spelling of
  that strip, so no consumer hand-patterns the literal.

  ## Examples

      iex> Arca.Storage.seed_logical(["seed", "aqua", "aqua.md"])
      ["aqua", "aqua.md"]
  """
  @spec seed_logical(path()) :: path()
  def seed_logical(["seed" | rest]), do: rest

  # The overlay roots, from the layout table. Their unit shapes live with
  # the domain locators (`locate/1`).
  @overlay_roots for {root, _class, _guest, :overlay, _tier} <- @layout, do: root

  @doc """
  The seeded roots: the ones whose shipped default lives in the seed tree
  and is copied into the athanor unit by unit (`Arca.Overlay`). How each
  root's units are shaped is its locator's answer — `locate/1`.
  """
  @spec overlay_roots() :: [String.t()]
  def overlay_roots, do: @overlay_roots

  @typedoc """
  Where a path sits relative to a shadow unit: `:not_overlaid` (the root
  has no seed union at all — including the empty path), `:above_unit`
  (inside an overlaid root but above any unit — listings union here), or
  at/below one unit, shaped as its locator declares it
  (`Arca.Storage.UnitLocator`).
  """
  @type location ::
          :not_overlaid
          | :above_unit
          | {:file, unit :: path()}
          | {:dir, unit :: path(), sentinel :: String.t()}

  @doc """
  Locate `path` against the overlay's unit grammar: the one lookup from a
  logical path to its shadow unit and shape, answered by the root's
  installed `Arca.Storage.UnitLocator` (pure — no I/O, so batch walks
  can classify every leaf without a probe). A non-overlaid root — `data/`,
  `notes/`, the empty path — is `:not_overlaid`. The registry is asserted
  and installed at boot (`Arca.Storage.UnitLocator.install!/1`); an
  overlaid path asked before then raises
  `Arca.Storage.UnitLocator.NotInstalledError`.
  """
  @spec locate(path()) :: location()
  def locate([root | _] = path) when root in @overlay_roots do
    Map.fetch!(Arca.Storage.UnitLocator.impl!(), root).locate(path)
  end

  def locate(_path), do: :not_overlaid

  @doc """
  Whether a guest-facing storage path names a guest scope: the empty string
  (the scope listing), a bare scope (`"data"`, `"entries"`), or anything
  under one (`"data/notes.txt"`). One predicate shared by the manifest
  validator (`Prima.Manifest.validate/2`) and the guest storage boundary
  (`Opus.GuestStorage`), so a grant no runtime
  would honor is refused at parse — and the two layers cannot drift.

  ## Examples

      iex> Arca.Storage.valid_guest_path?("data/notes.txt")
      true

      iex> Arca.Storage.valid_guest_path?("aqua/agent.json")
      false
  """
  @spec valid_guest_path?(String.t()) :: boolean()
  def valid_guest_path?(""), do: true

  def valid_guest_path?(path) when is_binary(path) do
    Enum.any?(Map.keys(@guest_scopes), fn scope ->
      path == scope or String.starts_with?(path, scope <> "/")
    end)
  end

  # The athanor-id grammar for storage: strictly alphanumeric plus `_`/`-`.
  # No dots at all — an id of `"."` would join to `athanors/.` and expand to
  # the ALL-athanors root; `".."`, slashes and percent-encodings are refused
  # by the same stroke. `Arca.Schemas.Athanor` enforces the same shape on
  # the row.
  @athanor_id_format ~r/\A[A-Za-z0-9_-]+\z/

  @doc "The athanor-id grammar shared with `Arca.Schemas.Athanor`."
  @spec athanor_id_format() :: Regex.t()
  def athanor_id_format, do: @athanor_id_format

  @doc """
  Whether this actor can name a tenant tree at all: a resolved
  `athanor_id` — neither nil nor the empty string — matching the id
  grammar. The boundary spelling of the invariant `tenant_segments/1`
  enforces by raising, and what `Arca`'s own gate answers
  `{:error, :no_athanor}` on; total predicates (`Arca.exists?/2`) and
  guest-facing refusals (`Opus.GuestStorage`) consume this,
  and everything else keeps the fail-closed raise.
  """
  @spec athanor_ready?(Prima.Actor.t()) :: boolean()
  def athanor_ready?(%Prima.Actor{athanor_id: id}) when is_binary(id) and id != "",
    do: id =~ @athanor_id_format

  def athanor_ready?(%Prima.Actor{}), do: false

  @doc """
  Build the tenant segment list `[athanor_id]` used by every storage adapter
  for tenant-scoped paths.

  Layout: `{athanor_id}/...`. A resolved `athanor_id` is required; an
  actor without one raises (fail closed) — naming a directory is a
  separate concern from tenant-access control (where `scope: :platform`
  legitimately bypasses): a platform or system task must still carry the
  athanor whose files it touches.
  """
  @spec tenant_segments(Prima.Actor.t()) :: [String.t()]
  def tenant_segments(%Prima.Actor{athanor_id: athanor_id})
      when is_binary(athanor_id) and athanor_id != "" do
    # Defense-in-depth: athanor ids are minted by trusted code, but a
    # corrupted row or a future code path that bypasses those validations
    # could inject `..`, `"."` or a slash — each of which would name a
    # directory outside the athanor's own tree.
    unless athanor_id =~ @athanor_id_format do
      raise ArgumentError,
            "invalid athanor_id for storage: #{Prima.LoggerContext.shape(athanor_id)} " <>
              "(must match #{inspect(@athanor_id_format)})"
    end

    [athanor_id]
  end

  def tenant_segments(%Prima.Actor{} = actor) do
    raise ArgumentError,
          "Arca.Storage.tenant_segments/1: a resolved athanor_id is required " <>
            "(user_id=#{Prima.LoggerContext.shape(actor.user_id)} scope=#{Prima.LoggerContext.shape(actor.scope)} " <>
            "system=#{Prima.LoggerContext.shape(actor.system)})"
  end

  # The one physical directory every athanor tree lives under. Spelled as
  # an attribute so `physical_segments/2` and the Local sweep walk share
  # it — the layout's one spelling of where tenants are stored.
  @tenant_physical_root "athanors"

  @doc """
  The physical directory every athanor tree lives under — the layout's one
  spelling. `physical_segments/2` prefixes tenant paths with it; the Local
  adapter's stale-tmp sweep walks it.
  """
  @spec tenant_physical_root() :: String.t()
  def tenant_physical_root, do: @tenant_physical_root

  @doc """
  Map logical segments to the physical segments every adapter stores under
  its one root — the single place the stored layout is written down.

  Everything an athanor owns lives under `athanors/{athanor_id}/`, logical
  segments verbatim — and the athanor is always the context's, never named
  in the path. The empty path is the athanor's whole tree (the storage
  cap's one walk). Globals (`cache/`, `system/`, `shared/`) stay at the root. Seed
  media never reaches an adapter (`Arca` routes each root to its
  configured directory). There is no all-athanors location — roster-driven
  code enumerates athanor rows and works inside each one's context.

  The raises here are unreachable through the `Arca` facade — the seed
  branch is refused earlier as `:seed_read_only` on writes (and routed to
  the seed tree on reads), and an unknown root as `:forbidden` by
  `authorize_path/2` — so they are the fail-closed backstop for code that
  reaches an adapter directly.
  """
  @spec physical_segments(Prima.Actor.t(), path()) :: path()
  def physical_segments(actor, segments) do
    case classify(segments) do
      :seed ->
        raise ArgumentError,
              "seed media is not tenant storage; Arca routes it to its configured root"

      :global ->
        segments

      :tenant ->
        [@tenant_physical_root | tenant_segments(actor)] ++ segments

      :invalid ->
        raise ArgumentError,
              "unknown storage root #{Prima.LoggerContext.shape(hd(segments))}; " <>
                "tenant scopes are #{inspect(@tenant_roots)} (see Arca.Storage.tenant_roots/0)"
    end
  end

  @doc """
  Whether `actor` may touch `path` at all.

  Every tenant path takes its athanor from the actor, so there is nothing
  cross-tenant to refuse here: an actor physically cannot name another
  athanor's tree. What this gate refuses is (a) the server's own reserved
  vocabularies for every actor that is not the system itself — the seed
  media `seed/…` (the shipped defaults) and the global roots `cache/`
  (OCI blobs), `system/` (health probes) and `shared/` (shared threads'
  attachments) — and (b) any first segment
  outside the closed rosters, for everyone: an unknown root is a typo or
  an invented subtree, never storage. `Arca` runs this before dispatching
  to any adapter. Writability is a separate gate — seed media is
  read-only at the `Arca` facade whatever the actor.

  The authority read here is `Prima.Actor.system`, and it is a different
  question from `scope`: `system` opens a shared path, `scope` widens a
  read across tenants, and neither implies the other. `system` is not a
  wire member, so nothing a worker returns can claim it.
  """
  @spec authorize_path(Prima.Actor.t(), [String.t()]) :: :ok | {:error, :forbidden}
  def authorize_path(%Prima.Actor{system: system?}, path) do
    case classify(path) do
      :tenant -> :ok
      :invalid -> {:error, :forbidden}
      _seed_or_global -> if system?, do: :ok, else: {:error, :forbidden}
    end
  end

  @doc """
  Refuse a seed write at the adapter itself — one raise, one message,
  whichever adapter is asked. Seed media is read-only at the `Arca`
  facade for every context; this is the backstop that keeps a direct
  adapter call from writing into (or `rm_rf`-ing out of) the operator's
  install media, spelled once so the adapters cannot drift apart in how
  they refuse.
  """
  @spec refuse_seed_write!(path()) :: :ok
  def refuse_seed_write!(["seed" | _]) do
    raise ArgumentError, "seed media is read-only; no adapter accepts seed writes"
  end

  def refuse_seed_write!(_path), do: :ok

  @doc """
  Validate that path segments contain no traversal attacks.

  Delegates to `Prima.PathSafety.validate_segments!/1` (the canonical
  denylist, shared with the runtime's storage policy boundary). Called once
  per operation, from the adapter's single path/key builder
  (`Arca.Adapters.Local.build_path/2`, the S3 adapter's key builder) —
  never per callback on top.

  The limits are logical: 32 segments and 1,024 bytes of path. A guest
  object's generation key, `objects/<generation>/<path>`, is held to its
  path's limits, never to them plus its own segments. What a store adds
  around the logical path is the store's: on S3 the key is the tenant
  prefix plus `objects/<generation>/<path>`, and S3 caps a key at 1,024
  bytes, so the longest logical path S3 stores is shorter than the
  logical limit by the prefix and the key's overhead
  (`Arca.Adapters.S3`).

  ## Examples

      iex> Arca.Storage.validate_path!(["data", "notes.txt"])
      :ok

      iex> Arca.Storage.validate_path!(["data", "..", "..", "etc", "passwd"])
      ** (ArgumentError) Path traversal rejected: segment \"..\" is not allowed
  """
  # A guest object's generation key, `objects/<generation>/<path>`
  # (`Arca.ObjectRevisions`), is held to the logical limits of its path
  # under `data/`, never to them plus its own two segments: every path a
  # guest may write has a key every adapter admits.
  @spec validate_path!([String.t()]) :: :ok
  def validate_path!(["objects", generation, "data" | _] = segments) when is_binary(generation) do
    if generation =~ ~r/\A[1-9][0-9]{0,18}\z/ do
      [_objects, _generation | logical] = segments
      Prima.PathSafety.validate_segments!(logical)
    else
      Prima.PathSafety.validate_segments!(segments)
    end
  end

  def validate_path!(segments), do: Prima.PathSafety.validate_segments!(segments)

  @doc "Read content from storage"
  @callback get(Prima.Actor.t(), path()) :: {:ok, binary()} | error()

  @doc "Write content to storage (overwrites existing)"
  @callback put(Prima.Actor.t(), path(), binary()) :: :ok | error()

  @doc """
  Append content to storage, creating the path when it does not exist.

  `get/2` returns the whole object afterwards, on every adapter, and
  concurrent appends to one path all land. An adapter with no atomic
  append implements this as a read-modify-write made conditional on the
  version it read (`c:put_if_match/4`), retrying a definite conflict
  within a bound: one still losing after the last attempt is
  `{:error, :precondition_failed}`, where nothing was appended and asking
  again is safe, and one the store may have applied is
  `{:error, :unknown}` and is never sent twice. Such an adapter also
  refuses an oversized object; the local filesystem's `O_APPEND` write
  has neither limit.
  """
  @callback append(Prima.Actor.t(), path(), binary()) :: :ok | error()

  @doc "Delete content from storage"
  @callback delete(Prima.Actor.t(), path()) :: :ok | error()

  @doc """
  List the entries directly under a path prefix, each with its kind.

  The kind is the adapter's to know: on a filesystem it is a stat, on an
  object store it is whether the key has anything below it. A caller that
  needs to tell a directory from a file asks here rather than reaching for a
  particular adapter's path layout.

  A path that is itself a file answers `{:error, :enotdir}` on every adapter;
  a path with nothing under it answers `{:ok, []}`.
  """
  @callback list_typed(Prima.Actor.t(), path()) ::
              {:ok, [{String.t(), :file | :dir}]} | error()

  @doc "Check if path exists"
  @callback exists?(Prima.Actor.t(), path()) :: boolean()

  @doc """
  Recursively delete a directory tree at path.

  Idempotent: deleting a tree that does not exist is `:ok` — the
  postcondition already holds. `{:error, :not_found}` is `delete/2`'s
  answer for a missing single object, never this callback's.
  """
  @callback delete_tree(Prima.Actor.t(), path()) :: :ok | error()

  @doc """
  Recursively list all leaf paths under a prefix.

  Returns a list of full segment lists (not relative paths) so callers can
  pass them straight to `get/2` without reassembly. Order is unspecified.
  Implementations must call `validate_path!/1` on the input prefix.
  """
  @callback list_recursive(Prima.Actor.t(), path()) :: {:ok, [path()]} | error()

  @doc """
  Recursive file count and byte total at and under a path: a directory's
  whole subtree, or one file's own size.

  Quota enforcement reads this — it must reflect every leaf in the subtree,
  not just the top level, or a nested write evades the ceiling.
  Implementations must call `validate_path!/1` on the input prefix.
  """
  @callback usage(Prima.Actor.t(), path()) ::
              {:ok, %{files: non_neg_integer(), bytes: non_neg_integer()}} | error()

  @doc """
  Make a directory exist at `path`, holding nothing. A filesystem creates
  it (parents included) so the tree a person browses shows every folder
  from the first day; an object store has no directories and answers
  `:ok` without a request — a folder there exists when a key sits under
  it. Idempotent.
  """
  @callback ensure_dir(Prima.Actor.t(), path()) :: :ok | error()

  @doc """
  Read a whole subtree through any adapter, as `{relative_path, binary}`
  pairs — ONE algorithm (`list_recursive/2` + concurrent `get/2`) instead
  of a per-adapter callback, so the vanished-file rule and the file-path
  contract exist exactly once. `relative_path` is the segment list
  relative to the input prefix; listing order is kept.

  Contract: a file path answers `{:error, :enotdir}` (a file is not a
  subtree — an empty listing is disambiguated with one `list_typed/2`);
  a missing prefix is `{:ok, []}`; a leaf that vanishes between the
  listing and its read is skipped (concurrent deletion is not an error
  for a tree dump); any other per-leaf error halts.

  Memory-bounded: bytes are buffered in-memory. Use `serve_to_conn/4` for
  large single-file streaming. Concurrency comes from the
  `:read_subtree_concurrency` config (default 10), overridable per call
  with `:concurrency`; the per-leaf read deadline is `:timeout` (default
  30s). A leaf read that hangs past the deadline or crashes answers
  `{:error, {:subtree_read_failed, leaf, reason}}` — never an exit in the
  caller.
  """
  @spec read_subtree_via(module(), Prima.Actor.t(), path(), keyword()) ::
          {:ok, [{path(), binary()}]} | error()
  def read_subtree_via(adapter, %Prima.Actor{} = actor, path, opts \\ []),
    do: Arca.Instance.bind(actor.instance, fn -> subtree_via(adapter, actor, path, opts) end)

  defp subtree_via(adapter, actor, path, opts) do
    with {:ok, leaf_segments} <- adapter.list_recursive(actor, path) do
      case leaf_segments do
        [] ->
          case adapter.list_typed(actor, path) do
            {:error, :enotdir} -> {:error, :enotdir}
            _directory_or_missing -> {:ok, []}
          end

        leaves ->
          concurrency =
            Keyword.get(opts, :concurrency) ||
              Application.get_env(:arca, :read_subtree_concurrency, 10)

          # `:kill_task` (with `:zip_input_on_exit` naming the leaf) turns a
          # hung or crashed per-leaf read into a typed error instead of
          # killing the caller — the contract promises a tuple, and the
          # callers of a bulk read are request handlers, not supervisors.
          # A binding is the process's own, so each task binds again.
          leaves
          |> Task.async_stream(
            fn segs ->
              {segs, Arca.Instance.bind(actor.instance, fn -> adapter.get(actor, segs) end)}
            end,
            max_concurrency: concurrency,
            timeout: Keyword.get(opts, :timeout, 30_000),
            on_timeout: :kill_task,
            zip_input_on_exit: true,
            ordered: true
          )
          |> Enum.reduce_while([], fn
            {:ok, {segs, result}}, acc ->
              case result do
                {:ok, content} -> {:cont, [{Enum.drop(segs, length(path)), content} | acc]}
                {:error, :not_found} -> {:cont, acc}
                {:error, reason} -> {:halt, {:error, reason}}
              end

            {:exit, {segs, reason}}, _acc ->
              {:halt, {:error, {:subtree_read_failed, segs, reason}}}
          end)
          |> case do
            {:error, _} = error -> error
            pairs -> {:ok, Enum.reverse(pairs)}
          end
      end
    end
  end

  @doc """
  Stream a stored object to a `Plug.Conn`.

  The adapter chooses the streaming strategy. The caller still owns
  Content-Type, CSP, caching headers, and any body transformation
  (e.g. SDK injection done before serving the index HTML).

  Returns `{:ok, conn}` on success or `{:error, term()}` so callers can
  produce a proper error response on Local-vs-S3 differences. Implementations
  must call `validate_path!/1` on the input prefix.
  """
  @callback serve_to_conn(
              Plug.Conn.t(),
              Prima.Actor.t(),
              path(),
              opts :: keyword()
            ) :: {:ok, Plug.Conn.t()} | {:error, term()}

  @stale_tmp_max_age_seconds 86_400

  @doc "How old a `.tmp.<n>` artifact must be before the sweep reclaims it."
  @spec stale_tmp_max_age_seconds() :: non_neg_integer()
  def stale_tmp_max_age_seconds, do: @stale_tmp_max_age_seconds

  # Build droppings a checked-out entry tree may carry (someone ran
  # cargo or npm inside src/). Never part of an entry; every tree copy
  # (overlay materialization, fork) excludes them by this one predicate.
  @build_droppings ~w(target node_modules .git)

  @doc """
  Whether a relative path runs through a build-droppings directory
  (`target/`, `node_modules/`, `.git/`) — the shared exclusion every
  entry tree copy applies.
  """
  @spec build_dropping?(path()) :: boolean()
  def build_dropping?(relative) when is_list(relative),
    do: Enum.any?(relative, &(&1 in @build_droppings))

  @doc """
  Optional: reclaim stale atomic-write temp artifacts older than the given
  age in seconds, answering how many were removed. Local's write-then-
  rename discipline leaves `.tmp.<n>` files behind on a crash; an adapter
  with no in-flight artifacts to reclaim (an object store) simply does not
  export this — `Arca.sweep_stale_tmp/1` answers `{:ok, 0}` without
  asking.
  """
  @callback sweep_stale_tmp(non_neg_integer()) :: {:ok, non_neg_integer()} | {:error, term()}

  @typedoc """
  One file of a replacement tree: its path relative to the tree, and its
  bytes or a function answering them (resolved while the tree is staged,
  one file at a time).
  """
  @type tree_file :: {path(), binary() | (-> {:ok, binary()} | {:error, term()})}

  @doc """
  Optional: replace the directory tree at `path` with `files` so a reader
  sees the previous tree until the new one is whole, then the new one.

  The adapter stages every file where no reader looks and swaps the staged
  tree in for the one at `path`. A failure before the swap — a file
  function's error, a write error — answers that error, leaves the tree at
  `path` as it was and leaves nothing staged. A path with no tree becomes
  the new tree.

  An adapter that cannot hide a partial tree from its readers does not
  export this: `Arca.replace_tree/4` then refuses with
  `{:error, :atomic_replace_unsupported}` and writes nothing.
  Implementations must validate every path through their one path
  builder, as for any other callback.
  """
  @callback replace_tree(Prima.Actor.t(), path(), [tree_file()]) :: :ok | error()

  @typedoc """
  An adapter's proof of the object version a conditional write saw — an
  ETag on an object store, a content digest or version on a filesystem.
  Opaque: minted and compared by the one adapter, never parsed by a
  caller and never carried from one adapter to another.
  """
  @type precondition :: term()

  # The conditional writes, the read that mints a precondition and the
  # prefix listing are required of every adapter: a unit's publication and
  # a serialized read-modify-write rest on them, and an adapter that
  # approximated one with an unconditional write would lose a writer's
  # bytes silently. An adapter whose STORE cannot honour a precondition
  # for one call answers `{:error, :unsupported}` at runtime, which is a
  # refusal like any other — never a last-writer-wins fallback.

  @doc """
  Create the object at `path` only when nothing is there, answering the
  precondition of what was written. `{:error, :exists}` when an object is
  already at `path`, which is left as it was.

  Fail closed: the check and the write are one step at the adapter — a
  create that raced another and lost answers `:exists`, never a
  last-writer-wins overwrite. An adapter whose store cannot make the
  create conditional answers `{:error, :unsupported}` and writes nothing.
  """
  @callback put_if_none_match(Prima.Actor.t(), path(), iodata()) ::
              {:ok, precondition()} | {:error, :exists | :unsupported | term()}

  @doc """
  Replace the object at `path` only while its version is still
  `precondition` — the value the caller's last read (`c:get_for_update/2`)
  or write of the object answered — answering the precondition of what was
  written. `{:error, :precondition_failed}` when the object has changed
  since and `{:error, :missing}` when nothing is at `path`; in both cases
  nothing is written.

  Fail closed: an adapter that cannot compare the precondition refuses
  rather than writing, and one whose store cannot honour preconditions at
  all answers `{:error, :unsupported}`. Never last-writer-wins.
  """
  @callback put_if_match(Prima.Actor.t(), path(), iodata(), precondition()) ::
              {:ok, precondition()}
              | {:error, :precondition_failed | :missing | :unsupported | term()}

  @doc """
  Read the object at `path` with the precondition a conditional replace of
  exactly those bytes must carry — `c:get/2` and the proof of the version
  it read, in one call, so a read-modify-write can be a compare-and-set
  (`Arca.Overlay.update/3`).

  The precondition is the adapter's own (an ETag, a digest): only the
  adapter that minted it can compare it, so a caller carries it back
  unread. `{:error, :not_found}` where `c:get/2` answers it, and
  `{:error, :unsupported}` from a store that read the object but can give
  no proof of its version — a conditional replace of it is not possible,
  and no caller may fall back to an unconditional one.
  """
  @callback get_for_update(Prima.Actor.t(), path()) ::
              {:ok, binary(), precondition()} | {:error, :not_found | :unsupported | term()}

  @doc """
  Every object at or below `prefix`, as full segment lists, order
  unspecified — a key listing for a staging registry. Unlike
  `list_typed/2` it answers keys, never kinds, and has no `:enotdir`: a
  prefix that is itself one object answers that object alone, and a
  prefix with nothing under it answers `{:ok, []}`.
  """
  @callback list_prefix(Prima.Actor.t(), path()) :: {:ok, [path()]} | {:error, term()}

  @doc """
  Optional: when the object at `path` was last written, on the store's
  own clock — a filesystem's modification time, an object store's
  `Last-Modified`. `{:error, :not_found}` where nothing is at `path`.

  The staging sweep (`Arca.Retention.FencedStaging`) dates bytes no row
  names by it. An adapter that does not export it has its row-less bytes
  kept, never swept on a guess.
  """
  @callback last_modified(Prima.Actor.t(), path()) ::
              {:ok, DateTime.t()} | {:error, :not_found | term()}

  @optional_callbacks sweep_stale_tmp: 1, replace_tree: 3, last_modified: 2

  @doc """
  `c:put_if_none_match/3` on the adapter of the actor's CYFR, bound to it.
  A thin dispatch: the
  caller owns path authorization, the storage cap and usage accounting,
  as `Arca.mutating/5` does for a plain write. A gated conditional write
  is `Arca.put_if_match/5`.
  """
  @spec put_if_none_match(Prima.Actor.t(), path(), iodata()) ::
          {:ok, precondition()} | {:error, :exists | :unsupported | term()}
  def put_if_none_match(%Prima.Actor{} = actor, path, content),
    do: on_storage(actor, & &1.put_if_none_match(actor, path, content))

  @doc "`c:put_if_match/4` on the actor's adapter: a thin dispatch, as `put_if_none_match/3`."
  @spec put_if_match(Prima.Actor.t(), path(), iodata(), precondition()) ::
          {:ok, precondition()}
          | {:error, :precondition_failed | :missing | :unsupported | term()}
  def put_if_match(%Prima.Actor{} = actor, path, content, precondition),
    do: on_storage(actor, & &1.put_if_match(actor, path, content, precondition))

  @doc "`c:get_for_update/2` on the actor's adapter: a thin dispatch, as `put_if_none_match/3`."
  @spec get_for_update(Prima.Actor.t(), path()) ::
          {:ok, binary(), precondition()} | {:error, :not_found | :unsupported | term()}
  def get_for_update(%Prima.Actor{} = actor, path),
    do: on_storage(actor, & &1.get_for_update(actor, path))

  @doc "`c:list_prefix/2` on the actor's adapter: a thin dispatch, as `put_if_none_match/3`."
  @spec list_prefix(Prima.Actor.t(), path()) :: {:ok, [path()]} | {:error, term()}
  def list_prefix(%Prima.Actor{} = actor, prefix),
    do: on_storage(actor, & &1.list_prefix(actor, prefix))

  @doc """
  `c:last_modified/2` on the actor's CYFR's adapter, `{:error, :unsupported}`
  from one that does not export it. A thin dispatch, as
  `put_if_none_match/3`.
  """
  @spec last_modified(Prima.Actor.t(), path()) ::
          {:ok, DateTime.t()} | {:error, :not_found | :unsupported | term()}
  def last_modified(%Prima.Actor{} = actor, path) do
    on_storage(actor, fn adapter ->
      if Code.ensure_loaded?(adapter) and function_exported?(adapter, :last_modified, 2),
        do: adapter.last_modified(actor, path),
        else: {:error, :unsupported}
    end)
  end

  # A dispatch runs bound to the actor's CYFR, whose storage names the
  # adapter and its root; `{:error, :instance_closed}` when that opening
  # is not open here.
  defp on_storage(%Prima.Actor{instance: instance}, fun),
    do: Arca.Instance.bind(instance, fn -> fun.(configured_adapter()) end)

  # ---------------------------------------------------------------------------
  # Staging for a fenced publication
  # ---------------------------------------------------------------------------

  @staging_root "staging"

  # How long a staging attempt may take from its reservation to its
  # publication, on the database's clock; and how old bytes no row names
  # must be, on the store's own clock, before the sweep takes them for an
  # orphan.
  @reservation_ms :timer.minutes(15)

  @crockford ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"

  @doc "The reserved root staged content lives under."
  @spec staging_root() :: String.t()
  def staging_root, do: @staging_root

  @doc """
  The prefix of a file offer's snapshots under the reserved `payloads/`
  root (`payloads/offers/<offer id>/`), in the sender's athanor.
  """
  @spec offers_prefix() :: path()
  def offers_prefix, do: ["payloads", "offers"]

  @doc """
  The prefix of an accepted offer's custody copies under the reserved
  `payloads/` root (`payloads/receipts/<offer id>/<attempt>/`, one
  directory per acceptance), in the recipient's athanor.
  """
  @spec receipts_prefix() :: path()
  def receipts_prefix, do: ["payloads", "receipts"]

  @doc """
  The reservation window: how long a `stage/3` attempt stays publishable
  from its reservation (database time), and how old bytes under
  `staging/` that no row names must be (the store's own time) before the
  sweep removes them.
  """
  @spec reservation_ms() :: pos_integer()
  def reservation_ms, do: @reservation_ms

  @doc """
  Stage `content` for a fenced publication (`Arca.FencedPublication`),
  answering the staging id a publication names.

  In this order, so no byte is ever stored without a row naming it:

    1. a `reserved` `storage_staging` row, expiring `reservation_ms/0`
       from now on the database's clock;
    2. the bytes, immutable, at `staging/<id>` in the actor's athanor,
       `<id>` a ULID minted for this attempt alone — a stream is gathered
       after the reservation and written whole;
    3. the bytes' digest (`Prima.Digest.sha256/1`), recorded on the row.

  The bytes never move: a publication references them where they are, and
  a database reference is the commit on every adapter.

  `attempt` names the writer's purpose and is opaque here. The write is
  checked against the athanor's storage cap. A refusal after the
  reservation cancels it, and `{:error, :expired}` means the reservation
  was reclaimed before the digest was recorded; either way the sweep
  (`Arca.Retention.FencedStaging`) removes whatever reached the store.
  """
  @spec stage(Prima.Actor.t(), String.t(), binary() | Enumerable.t()) ::
          {:ok, String.t()}
          | {:error, :no_athanor | :expired | :database_error | :instance_closed | term()}
  def stage(%Prima.Actor{athanor_id: athanor_id} = actor, attempt, content)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(attempt) and attempt != "" do
    if athanor_ready?(actor) do
      id = ulid()
      path = [@staging_root, id]

      Arca.Instance.bind(actor.instance, fn ->
        with :ok <- reserve(actor, id, attempt, path),
             :ok <- stage_bytes(actor, id, path, content) do
          {:ok, id}
        end
      end)
    else
      {:error, :no_athanor}
    end
  end

  def stage(%Prima.Actor{}, attempt, _content) when is_binary(attempt) and attempt != "",
    do: {:error, :no_athanor}

  @doc """
  Cancel a `reserved` staging attempt: its reservation ends now on the
  database's clock, so no publication can name it and the next sweep
  reclaims its row and bytes. `{:error, :not_found}` when the actor's
  athanor holds no reserved attempt under `id` — published, already
  reclaimed, or never staged.
  """
  @spec cancel_stage(Prima.Actor.t(), String.t()) ::
          :ok | {:error, :not_found | :no_athanor | :database_error | :instance_closed}
  def cancel_stage(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.Storage.cancel_stage", fn ->
      now = Arca.ServerMetaStorage.now!()

      reserved(actor, id)
      |> Arca.Repo.update_all(set: [expires_at: now, updated_at: now])
      |> case do
        {1, _} -> :ok
        {0, _} -> {:error, :not_found}
      end
    end)
  end

  def cancel_stage(%Prima.Actor{}, id) when is_binary(id), do: {:error, :no_athanor}

  # The row goes first, so bytes a live attempt wrote always have one.
  defp reserve(%Prima.Actor{athanor_id: athanor_id}, id, attempt, path) do
    Arca.Repo.Errors.with_db_rescue("Arca.Storage.stage", fn ->
      now = Arca.ServerMetaStorage.now!()

      row = %{
        id: id,
        athanor_id: athanor_id,
        attempt: attempt,
        key: Enum.join(path, "/"),
        state: "reserved",
        expires_at: DateTime.add(now, @reservation_ms, :millisecond),
        inserted_at: now,
        updated_at: now
      }

      {1, _} = Arca.Repo.insert_all(Arca.Schemas.StorageStaging, [row])
      :ok
    end)
  end

  defp stage_bytes(actor, id, path, content) do
    bytes = gathered(content)
    digest = Prima.Digest.sha256(bytes)

    with :ok <- Prima.Caps.check_storage(actor, byte_size(bytes)) |> or_cancel(actor, id),
         :ok <- write_staged(actor, path, bytes) |> or_cancel(actor, id) do
      record_digest(actor, id, digest)
    end
  end

  defp gathered(content) when is_binary(content), do: content
  defp gathered(content), do: content |> Enum.to_list() |> IO.iodata_to_binary()

  # The staging root is reserved: only this scope writes it. The cap was
  # checked above, as a reserved root's writes skip the facade's check.
  defp write_staged(actor, path, bytes),
    do: Arca.Overlay.with_internal_writes(fn -> Arca.put(actor, path, bytes) end)

  # A refused attempt ends its reservation at once rather than holding
  # the window; the sweep takes what reached the store.
  defp or_cancel(:ok, _actor, _id), do: :ok

  defp or_cancel({:error, _} = refusal, actor, id) do
    _ = cancel_stage(actor, id)
    refusal
  end

  # Only while the row is still `reserved`: a row the sweep claimed is
  # its to finish, and the bytes just written go with it or as an orphan.
  defp record_digest(actor, id, digest) do
    Arca.Repo.Errors.with_db_rescue("Arca.Storage.stage", fn ->
      reserved(actor, id)
      |> Arca.Repo.update_all(set: [digest: digest, updated_at: Arca.ServerMetaStorage.now!()])
      |> case do
        {1, _} -> :ok
        {0, _} -> {:error, :expired}
      end
    end)
  end

  defp reserved(%Prima.Actor{athanor_id: athanor_id}, id) do
    import Ecto.Query, only: [from: 2]

    from(s in Arca.Schemas.StorageStaging,
      where: s.athanor_id == ^athanor_id and s.id == ^id and s.state == "reserved"
    )
  end

  # A ULID: 48 bits of milliseconds and 80 random bits, Crockford base32.
  # Sortable by the attempt's start, and never shared by two attempts, so
  # identical content staged twice lands under two keys.
  defp ulid do
    time = System.os_time(:millisecond)
    bits = <<0::2, time::unsigned-48, :crypto.strong_rand_bytes(10)::binary>>

    for <<index::5 <- bits>>, into: "", do: <<Enum.at(@crockford, index)>>
  end
end
