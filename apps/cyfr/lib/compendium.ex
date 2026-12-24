# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium do
  @moduledoc """
  The Compendium, the catalogue of everything a person can run or open
  here: its entries, the reagent (`r:`) and the tincture (`t:`), named by
  `Prima.EntryRef`. It registers, resolves and activates them, keeps
  them in local and OCI storage, reads their manifests and dependencies,
  and talks to the registry at cyfr.run.

  The functions below are the domain's door for callers outside it: the
  tincture rules (`Compendium.Tincture` and the frame's,
  `Compendium.Tincture.Rules`) and the release a frame opens on; a
  canvas's versions and what a canvas may read
  (`Compendium.Canvas`); entry inspection, resolution, activation and
  blobs for the execution domain; the athanor's own entries the assistant
  reads, with the path grammar of their tree. Every fact is read under the caller's
  context and names nothing it did not read. Nothing here runs a reagent,
  and nothing here knows a model or a reagent's own interface: the
  Compendium lists what an entry exports, and its callers choose.
  """

  use Boundary,
    deps: [Cyfr, Sanctum, Arca],
    exports: [
      EntryPath,
      ConsentFacts,
      ProjectionReconciler,
      Providers.Entry,
      Supervisor
    ],
    check: [aliases: true]

  alias Compendium.{
    Activation,
    Catalogue,
    Entry,
    EntryPath,
    Tincture
  }

  alias Compendium.Tincture.Rules
  alias Sanctum.Context

  @doc "The entry a tincture serves. See `Compendium.Tincture.entry/1`."
  @spec tincture_entry(term()) :: {:ok, String.t()} | {:error, :no_entry | :invalid_entry}
  defdelegate tincture_entry(tincture), to: Tincture, as: :entry

  @doc "A tincture version's discovered media. See `Compendium.Tincture.media/2`."
  @spec tincture_media(Context.t(), [String.t()]) ::
          %{icon: String.t() | nil, previews: [String.t()]}
  defdelegate tincture_media(ctx, version_segs), to: Tincture, as: :media

  @doc "The immutable tincture asset rules. See `Compendium.Tincture.asset_rules/0`."
  @spec tincture_asset_rules() :: Tincture.asset_rules()
  defdelegate tincture_asset_rules(), to: Tincture, as: :asset_rules

  @doc "The type a version's file is served as (`Compendium.Tincture.served_type/1`)."
  @spec tincture_served_type([String.t()]) :: {:ok, String.t()} | :error
  defdelegate tincture_served_type(file), to: Tincture, as: :served_type

  @doc """
  A tincture version's files as the endpoint reads them, admitted as
  `source` admits a path and held to a bound before they are read
  (`Compendium.Tincture.files/3`).
  """
  @spec tincture_files(Context.t(), String.t(), Tincture.bound()) ::
          {:ok, %{name: String.t(), entry: String.t(), files: [Tincture.file()]}}
          | {:error, term()}
  defdelegate tincture_files(ctx, reference, bound), to: Tincture, as: :files

  @doc "A documentation guide's markdown by its name, or nil (`Compendium.Guides.guide/1`)."
  @spec guide(String.t()) :: String.t() | nil
  defdelegate guide(name), to: Compendium.Guides

  @doc "The SDK's bytes, the bundle every page CYFR hands over holds (`Compendium.Tincture.sdk/0`)."
  @spec tincture_sdk() :: binary()
  defdelegate tincture_sdk(), to: Tincture, as: :sdk

  @doc "An entry page given the `<base>` and the SDK (`Compendium.Tincture.head_tags/3`)."
  @spec tincture_head_tags(binary(), String.t(), String.t()) :: binary()
  defdelegate tincture_head_tags(html, href, nonce), to: Tincture, as: :head_tags

  @doc "A plain page's entry given a doctype first (`Compendium.Tincture.plain_entry/1`)."
  @spec plain_entry(binary()) :: binary()
  defdelegate plain_entry(document), to: Tincture

  # ---------------------------------------------------------------------------
  # The tincture frame's rules (`Compendium.Tincture.Rules`)
  # ---------------------------------------------------------------------------

  @doc "The served file types, extension to MIME type (`Compendium.Tincture.Rules.served_types/0`)."
  @spec tincture_served_types() :: %{String.t() => String.t()}
  defdelegate tincture_served_types(), to: Rules, as: :served_types

  @doc "A frame's `sandbox` tokens for its granted capabilities (`Compendium.Tincture.Rules.sandbox_tokens/1`)."
  @spec tincture_sandbox_tokens([String.t()]) :: {:ok, [String.t()]} | {:error, Rules.refusal()}
  defdelegate tincture_sandbox_tokens(granted), to: Rules, as: :sandbox_tokens

  @doc "A frame's `allow` attribute for its granted capabilities (`Compendium.Tincture.Rules.allow_attribute/1`)."
  @spec tincture_allow_attribute([String.t()]) :: {:ok, String.t()} | {:error, Rules.refusal()}
  defdelegate tincture_allow_attribute(granted), to: Rules, as: :allow_attribute

  @doc """
  A tincture document's policy, its entry CSP with the `sandbox` directive
  its declaration opens (`Compendium.Tincture.Rules.frame_policy/2`).
  """
  @spec tincture_frame_policy(map(), Rules.csp_opts()) :: String.t()
  defdelegate tincture_frame_policy(manifest, opts), to: Rules, as: :frame_policy

  @doc "The templates a tincture starts from (`Compendium.Tincture.Rules.templates/0`)."
  @spec tincture_templates() :: [Rules.template()]
  defdelegate tincture_templates(), to: Rules, as: :templates

  @doc "The templates a canvas is written on (`Compendium.Tincture.Rules.canvas_templates/0`)."
  @spec tincture_canvas_templates() :: [Rules.template()]
  defdelegate tincture_canvas_templates(), to: Rules, as: :canvas_templates

  @doc "Whether a tincture is built and so ships its lockfile (`Compendium.Tincture.Rules.lockfile_required?/1`)."
  @spec tincture_lockfile_required?(term()) :: boolean()
  defdelegate tincture_lockfile_required?(manifest), to: Rules, as: :lockfile_required?

  @doc """
  A manifest's frame and streams, held to the rules
  (`Compendium.Tincture.Rules.validate_declaration/1`).
  """
  @spec tincture_declaration(term()) ::
          {:ok, Prima.Manifest.Tincture.t()} | {:error, Rules.refusal()}
  defdelegate tincture_declaration(manifest), to: Rules, as: :validate_declaration

  @doc """
  Whether a tincture's manifest may invoke a reagent, the rule a frame's
  invoke is admitted by (`Compendium.Tincture.Rules.invokes?/2`).
  """
  @spec tincture_invokes?(term(), term()) :: boolean()
  defdelegate tincture_invokes?(manifest, ref), to: Rules, as: :invokes?

  @doc """
  A reagent as a tincture's manifest names it, at the version it pins
  (`Compendium.Tincture.Rules.named/2`).
  """
  @spec tincture_named(term(), term()) :: {:ok, String.t()} | :error
  defdelegate tincture_named(manifest, ref), to: Rules, as: :named

  @doc """
  Whether every stream a declaration opens is one a provider declares
  (`Compendium.Tincture.Rules.check_streams/2`). A
  declaration without the canvas block naming a stream that is not bound
  to its frame is refused: every other stream is a canvas's alone.
  """
  @spec tincture_check_streams(Prima.Manifest.Tincture.t(), [Prima.Provider.Stream.t()]) ::
          :ok | {:error, Rules.refusal()}
  defdelegate tincture_check_streams(declaration, streams), to: Rules, as: :check_streams

  @doc """
  A desktop's chrome declaration held to its grammar and the files it
  names, answered as its tokens (`Compendium.Tincture.Rules.check_chrome/2`).
  """
  @spec tincture_check_chrome(
          Prima.Manifest.Tincture.t(),
          (String.t() -> {:ok, binary()} | :error)
        ) :: {:ok, Prima.Manifest.Chrome.tokens() | nil} | {:error, Rules.refusal()}
  defdelegate tincture_check_chrome(declaration, read), to: Rules, as: :check_chrome

  @doc """
  Whether a canvas version's files hold its page, its entry
  (`Compendium.Tincture.Rules.check_canvas_files/2`).
  """
  @spec tincture_check_canvas_files(term(), [String.t()]) :: :ok | {:error, Rules.refusal()}
  defdelegate tincture_check_canvas_files(manifest, paths),
    to: Rules,
    as: :check_canvas_files

  @doc "A canvas page's one Content Security Policy (`Compendium.Tincture.Rules.canvas_page_csp/1`)."
  @spec tincture_canvas_page_csp(Rules.canvas_csp_opts()) :: String.t()
  defdelegate tincture_canvas_page_csp(opts), to: Rules, as: :canvas_page_csp

  @doc """
  A canvas page's `Connection-Allowlist` header value
  (`Compendium.Tincture.Rules.canvas_connection_allowlist/0`).
  """
  @spec tincture_canvas_connection_allowlist() :: String.t()
  defdelegate tincture_canvas_connection_allowlist(),
    to: Rules,
    as: :canvas_connection_allowlist

  @doc "A canvas frame's `sandbox` tokens (`Compendium.Tincture.Rules.canvas_sandbox_tokens/0`)."
  @spec tincture_canvas_sandbox_tokens() :: [String.t()]
  defdelegate tincture_canvas_sandbox_tokens(), to: Rules, as: :canvas_sandbox_tokens

  @doc "The playground page's Content Security Policy (`Compendium.Tincture.Rules.playground_page_csp/1`)."
  @spec tincture_playground_page_csp(%{required(:shell) => String.t()}) :: String.t()
  defdelegate tincture_playground_page_csp(opts), to: Rules, as: :playground_page_csp

  @doc "The playground frame's `sandbox` tokens (`Compendium.Tincture.Rules.playground_sandbox_tokens/0`)."
  @spec tincture_playground_sandbox_tokens() :: [String.t()]
  defdelegate tincture_playground_sandbox_tokens(), to: Rules, as: :playground_sandbox_tokens

  @doc "The playground page's `Connection-Allowlist` (`Compendium.Tincture.Rules.playground_connection_allowlist/0`)."
  @spec tincture_playground_connection_allowlist() :: String.t()
  defdelegate tincture_playground_connection_allowlist(),
    to: Rules,
    as: :playground_connection_allowlist

  @doc """
  The release a frame's credential still stands on, read now, given the
  frame's `binding` as `Sanctum.TinctureAuth.frame_binding/2` answers it
  (`%{thread, share, reference, version_digest}`): the one comparison a frame's
  admission and the check of a canvas's acts (`desktop_card/4`) make, so
  a frame opens on its release alone.

  A frame bound to a shared thread reads the thread alone: the thread,
  read through the context's person's own seat, must name as its page the
  binding's digest, and the manifest is the one in the thread's copy
  (`Sanctum.SharedThreads.page/3`), whatever the person installed or
  removed. A visit's frame, bound to a share, reads the owner's release
  through the share at the version `reference` names, which must still
  carry the binding's digest (`Sanctum.TinctureAccess.get_shared/3`), never
  the person's registry nor the owner's newest. Any other frame reads the
  registry: the version `reference` names must still carry the binding's
  digest (`inspect_entry/2`).

  Answers the version's manifest, or the refusal: `forbidden`
  (`frame_moved`) for another release, a page replaced, a version no
  longer installed, a seat no longer held or a share that no longer
  admits the person; `unavailable` when it cannot be read.
  """
  @spec frame_version(Context.t(), %{
          required(:thread) => String.t() | nil,
          optional(:share) => String.t() | nil,
          required(:reference) => map(),
          required(:version_digest) => String.t(),
          optional(atom()) => term()
        }) :: {:ok, map()} | {:error, Prima.Refusal.t()}
  def frame_version(%Context{} = ctx, %{share: share, version_digest: digest} = binding)
      when is_binary(share) and is_binary(digest),
      do: visit_release(ctx, share, binding.reference, digest)

  def frame_version(%Context{} = ctx, %{thread: thread, version_digest: digest} = binding)
      when is_binary(digest) do
    if is_binary(thread) and Prima.UUID7.id?(thread, "sth"),
      do: page_release(ctx, thread, digest),
      else: frame_release(ctx, binding.reference, digest)
  end

  defp frame_release(ctx, %{publisher: publisher, name: name, version: version}, digest) do
    case inspect_entry(ctx, Prima.EntryRef.build("t", publisher, name, version)) do
      {:ok, %{"release_digest" => ^digest} = row} -> {:ok, frame_manifest(row["manifest"])}
      {:ok, _another_digest} -> {:error, frame_moved()}
      {:error, {:not_found, _reference}} -> {:error, frame_moved()}
      {:error, _unanswered} -> {:error, Prima.Refusal.classify(:unavailable)}
    end
  end

  # A shared thread's page, as the person's own seat reads it
  # (`Sanctum.SharedThreads.page/3`): the binding's digest must be the
  # page's, and the manifest is the thread's copy's. A thread with no seat
  # of theirs, no page or another page is a frame whose release moved.
  defp page_release(%Context{instance: instance, user_id: user_id}, thread, digest)
       when is_binary(user_id) do
    case Sanctum.SharedThreads.page(instance, user_id, thread) do
      {:ok, %{version_digest: ^digest, manifest: manifest}} -> {:ok, frame_manifest(manifest)}
      {:ok, _another_page} -> {:error, frame_moved()}
      {:error, {:unavailable, _what}} -> {:error, Prima.Refusal.classify(:unavailable)}
      {:error, _not_seated_or_no_page} -> {:error, frame_moved()}
    end
  end

  defp page_release(%Context{}, _thread, _digest), do: {:error, frame_moved()}

  # A share's tincture at the frame's pin, read in its owner's athanor
  # while the share admits the context's person: any refusal there is a
  # frame whose release moved.
  defp visit_release(
         %Context{} = ctx,
         share,
         %{publisher: publisher, name: name, version: version},
         digest
       ) do
    case Sanctum.TinctureAccess.get_shared(ctx, share, %{version: version, version_digest: digest}) do
      {:ok, %{tincture: %{publisher: ^publisher, name: ^name, manifest: manifest}}} ->
        {:ok, frame_manifest(manifest)}

      {:error, :unavailable} ->
        {:error, Prima.Refusal.classify(:unavailable)}

      _own_not_offered_another_or_moved ->
        {:error, frame_moved()}
    end
  end

  defp frame_manifest(manifest) when is_map(manifest), do: manifest

  defp frame_manifest(manifest) when is_binary(manifest) do
    case Jason.decode(manifest) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  defp frame_manifest(_manifest), do: %{}

  @doc "The refusal of a frame whose release moved, or whose visit ended: `forbidden`, `frame_moved`."
  @spec frame_moved() :: Prima.Refusal.t()
  def frame_moved do
    %Prima.Refusal{
      class: :forbidden,
      reason: :frame_moved,
      message: "This tincture changed since its frame opened — open it again"
    }
  end

  # ---------------------------------------------------------------------------
  # Canvases (`Compendium.Canvas`)
  # ---------------------------------------------------------------------------

  @doc """
  The versions document of the canvas `reference` names, by its canonical
  versionless reference of any publisher, and its revision, read under
  the caller's context (`Compendium.Canvas.versions/2`): which version a
  frame opens, which one is kept and which validation last failed.
  Refusals are the `canvas` tool's.
  """
  @spec canvas_versions(Context.t(), String.t()) ::
          {:ok,
           %{
             canvas: String.t(),
             document: Arca.CanvasVersions.document(),
             revision: non_neg_integer()
           }}
          | {:error, term()}
  defdelegate canvas_versions(ctx, reference), to: Compendium.Canvas, as: :versions

  @doc """
  A canvas's send of acts on cards held to what its frame may send: its
  thread, its credential's standing on the release its `binding` names
  (`frame_version/2`), its declared acts, the cards and choices its
  thread's stream publishes now and each act's fields, or the refusal
  (`Compendium.Desktop.card/4`). Nothing is run.
  """
  @spec desktop_card(
          Context.t(),
          Prima.Manifest.Tincture.Desktop.t() | nil,
          [map()],
          Compendium.Desktop.binding()
        ) :: {:ok, [map()]} | {:error, term()}
  defdelegate desktop_card(ctx, desktop, acts, binding), to: Compendium.Desktop, as: :card

  @doc """
  The card a frame's thread publishes now under `id`, at `revision`, for
  a canvas's `open` of a link in its text, or `{:error, :not_found}`
  (`Compendium.Desktop.link/3`).
  """
  @spec desktop_link(Context.t(), String.t(), non_neg_integer()) ::
          {:ok, map()} | {:error, term()}
  defdelegate desktop_link(ctx, id, revision), to: Compendium.Desktop, as: :link

  @doc """
  What an app's request about a schedule asks the person for, with
  the preview they approve it on, or its refusal
  (`Compendium.Desktop.request/4`). Nothing is run.
  """
  @spec desktop_request(Context.t(), String.t(), map(), Compendium.Desktop.binding()) ::
          {:ok, {:asks, Compendium.Desktop.ask()}} | {:error, term()}
  defdelegate desktop_request(ctx, operation, args, binding),
    to: Compendium.Desktop,
    as: :request

  @doc """
  The builds of the context's athanor that run now
  (`Compendium.Builds.in_flight/1`): what the Builds page names as it
  opens and as each build starts and stops.
  """
  @spec builds_in_flight(Sanctum.Context.t()) :: [
          %{build_id: String.t(), reference: String.t() | nil}
        ]
  defdelegate builds_in_flight(ctx), to: Compendium.Builds, as: :in_flight

  @doc """
  The builds service's report of who used what after `after_rev`, for
  CYFR's record of it (`Compendium.Builds.Client.pool/1`).
  """
  @spec builds_pool(non_neg_integer()) ::
          {:ok, Prima.LocusPool.report()} | {:error, term()}
  defdelegate builds_pool(after_rev), to: Compendium.Builds.Client, as: :pool

  @doc """
  Whether an app may ask the person for `operation` through a request
  (`Compendium.Tincture.Rules.request_operation/1`).
  """
  @spec tincture_request_operation(String.t()) :: :ok | {:error, Rules.refusal()}
  defdelegate tincture_request_operation(operation), to: Rules, as: :request_operation

  @doc """
  The caller's preferences for the canvas whose key is `canvas_key`
  (`Prima.EntryRef.canvas_key/2`), reduced to the schema of its canvas
  block, with their revision (`Compendium.Desktop.prefs/3`).
  """
  @spec desktop_prefs(Context.t(), String.t(), Prima.Manifest.Tincture.Desktop.t()) ::
          {:ok, Compendium.Desktop.stored_prefs()} | {:error, term()}
  defdelegate desktop_prefs(ctx, canvas_key, desktop), to: Compendium.Desktop, as: :prefs

  @doc """
  Write the caller's preferences for the canvas whose key is `canvas_key`
  (`Prima.EntryRef.canvas_key/2`) over the revision they hold
  (`Compendium.Desktop.put_prefs/5`).
  """
  @spec put_desktop_prefs(
          Context.t(),
          String.t(),
          Prima.Manifest.Tincture.Desktop.t(),
          map(),
          non_neg_integer()
        ) :: {:ok, Compendium.Desktop.stored_prefs()} | {:error, term()}
  defdelegate put_desktop_prefs(ctx, canvas_key, desktop, incoming, revision),
    to: Compendium.Desktop,
    as: :put_prefs

  @doc """
  The versions this install's seed bundle ships for the local entry
  `name` of `kind` (its letter), newest first
  (`Compendium.Provenance.shipped_versions/3`): what the fallback's
  shipped canvas is read from.
  """
  @spec shipped_versions(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, term()}
  defdelegate shipped_versions(instance, kind, name), to: Compendium.Provenance

  @doc """
  What the person is offered of the canvases CYFR ships, against the
  athanor's listing `held` (`Compendium.Canvas.offers/2`): each one the
  athanor lacks, to install, and each one it holds older, to update,
  marked `changed` where the person changed it. One never changed also
  follows the release by itself at the next start.
  """
  @spec canvas_offers(Context.t(), [Compendium.Canvas.held()]) :: [Compendium.Canvas.offer()]
  defdelegate canvas_offers(ctx, held), to: Compendium.Canvas, as: :offers

  # ---------------------------------------------------------------------------
  # The layout (`Compendium.Providers.Layout`)
  # ---------------------------------------------------------------------------

  @doc """
  The caller's layout as the screen places it: the whole document, its
  revision and digest (the shipped default, with `shipped_default:
  true`, when the person never arranged one or their stored document
  names a version this code does not read), whose `daily` and
  `workspace` name the daily thread's canvas and the default for
  workspace threads, and `posture`'s arrangement, the daily thread's
  apps in that posture by order, then reference.
  Read under the caller's context for the person it names; an edit is
  never made here, only through the gate's `layout.edit`. Refusals are
  the `layout` tool's.
  """
  @spec layout(Context.t(), Prima.Layout.posture_name()) ::
          {:ok,
           %{
             document: Prima.Layout.t(),
             revision: non_neg_integer(),
             digest: String.t(),
             shipped_default: boolean(),
             arrangement: [Prima.Layout.app()]
           }}
          | {:error, term()}
  def layout(%Context{} = ctx, posture) do
    with {:ok, layout} <- Compendium.Providers.Layout.read(ctx),
         {:ok, arrangement} <- Compendium.Providers.Layout.arrangement(layout.document, posture) do
      {:ok, Map.put(layout, :arrangement, arrangement)}
    end
  end

  # ---------------------------------------------------------------------------
  # Entries: inspection, resolution, activation and blobs
  # ---------------------------------------------------------------------------

  @doc """
  The manifest CYFR ships for the release `reference` names (a reference
  with its version), while the athanor's copy of it is byte for byte what
  ships (`Compendium.Provenance.shipped_manifest/2`): `{:ok, manifest}`,
  read from the seed. `:not_shipped` for a copy that differs, a release
  of the athanor's own or from a registry, one not installed and a
  reference that names no version; `{:error, term}` when the tree or the
  registry cannot be read.
  """
  @spec shipped_manifest(Context.t(), String.t()) ::
          {:ok, map()} | :not_shipped | {:error, term()}
  def shipped_manifest(%Context{} = ctx, reference) when is_binary(reference) do
    with {:ok, %{version: version} = ref} when is_binary(version) <-
           Prima.EntryRef.parse(reference),
         {:ok, entry} <-
           Compendium.Registry.get(ctx, ref.name, ref.version, ref.namespace, ref.kind) do
      Compendium.Provenance.shipped_manifest(ctx, entry)
    else
      {:ok, _versionless} -> :not_shipped
      {:error, :not_found} -> :not_shipped
      {:error, _unread} = error -> error
    end
  end

  @doc """
  An entry's row by reference, with its functions and their schemas
  (`Compendium.Entry.inspect_entry/2`).
  """
  @spec inspect_entry(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  defdelegate inspect_entry(ctx, reference), to: Entry

  @doc """
  What a person's uninstall of the release `reference` names would take
  with it, and the sentences that say so, read before they confirm
  (`Compendium.Cascade.related/2`); the delete takes only what it named.
  """
  @spec removal_preview(Context.t(), String.t()) ::
          {:ok, Compendium.Cascade.preview()} | {:error, term()}
  defdelegate removal_preview(ctx, reference), to: Compendium.Cascade, as: :related

  @doc "The concrete reference a flexible one resolves to (`Compendium.Resolver.resolve/2`)."
  @spec resolve(Context.t(), String.t()) ::
          {:ok, String.t(), Compendium.Resolver.resolution_metadata()} | {:error, term()}
  defdelegate resolve(ctx, reference), to: Compendium.Resolver

  @doc "An activation graph's canonical encoding (`Compendium.Activation.encode_graph/1`)."
  @spec encode_activation_graph(Activation.graph()) ::
          {:ok, String.t()} | {:error, Activation.error()}
  defdelegate encode_activation_graph(graph), to: Activation, as: :encode_graph

  @doc "An entry's activation over the current projection (`Compendium.Activation.resolve/2`)."
  @spec resolve_activation(Context.t(), map()) ::
          {:ok, Activation.t()} | {:error, Activation.error()}
  defdelegate resolve_activation(ctx, entry), to: Activation, as: :resolve

  @doc "An entry's activation with every node's integrity verified (`Compendium.Activation.resolve_verified/2`)."
  @spec resolve_verified_activation(Context.t(), map()) ::
          {:ok,
           %{
             digest: String.t(),
             graph: Activation.graph(),
             nodes: %{String.t() => Activation.verified_node()}
           }}
          | {:error, Activation.error()}
  defdelegate resolve_verified_activation(ctx, entry), to: Activation, as: :resolve_verified

  @doc "Whether one row's release digest re-derives from its digest and manifest (`Compendium.Activation.integrity/1`)."
  @spec release_integrity(map()) :: :ok | :mismatch
  defdelegate release_integrity(entry), to: Activation, as: :integrity

  @doc "A reagent's raw bytes by digest (`Compendium.Entry.get_blob/2`)."
  @spec get_blob(Context.t(), String.t()) :: {:ok, binary()} | {:error, :blob_not_found | term()}
  defdelegate get_blob(ctx, digest), to: Entry

  @doc "Every manifest path the entry tree holds (`Compendium.AutoIndexer.discover/1`)."
  @spec discover_entries(Context.t()) :: {:ok, [[String.t()]]} | {:error, term()}
  defdelegate discover_entries(ctx), to: Compendium.AutoIndexer, as: :discover

  @doc """
  Whether a build compiles the local entry a reference names
  (`Compendium.Builds.compiles?/2`): what Builds' picker offers.
  """
  @spec compiles?(Context.t(), String.t()) :: boolean()
  defdelegate compiles?(ctx, reference), to: Compendium.Builds

  @doc "Merged-search rows grouped one per entry (`Compendium.Catalogue.group_search_results/1`)."
  @spec group_search_results([map()]) :: [map()]
  defdelegate group_search_results(rows), to: Catalogue

  @doc "Installed rows grouped by their name ref, newest first (`Compendium.Catalogue.group_by_entry/1`)."
  @spec group_by_entry([map()]) :: [map()]
  defdelegate group_by_entry(rows), to: Catalogue

  @doc "The entry a storage path names, or `:error` (`Compendium.EntryPath.parse/1`)."
  @spec parse_entry_path([String.t()]) ::
          {:ok,
           %{
             kind: String.t(),
             publisher: String.t(),
             name: String.t(),
             version: String.t(),
             rest: [String.t()]
           }}
          | :error
  defdelegate parse_entry_path(segments), to: EntryPath, as: :parse

  @doc "Walked leaves filtered down to manifest files (`Compendium.EntryPath.manifest_leaves/1`)."
  @spec manifest_leaves([[String.t()]]) :: [[String.t()]]
  defdelegate manifest_leaves(leaves), to: EntryPath

  @doc """
  The projection epoch the athanor's `root` has acknowledged, after its
  barrier unless `await: false` (`Compendium.ProjectionReconciler.acknowledged_epoch/3`).
  """
  @spec acknowledged_projection_epoch(Context.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  defdelegate acknowledged_projection_epoch(ctx, root, opts \\ []),
    to: Compendium.ProjectionReconciler,
    as: :acknowledged_epoch

  @doc """
  Every module of the Compendium that holds work for a CYFR between
  requests (`Prima.InstanceParticipant`): the builds started and the
  requests to the builds service, the fills of an athanor, and the
  reconciler of the seeded roots' projections.
  """
  @spec participants() :: [module()]
  def participants,
    do: [Compendium.Builds, Compendium.Provisioning, Compendium.ProjectionReconciler]

  @doc "Refresh every filled athanor's seeded entries of `instance` (`Compendium.Provisioning.sync_seeds/1`)."
  @spec sync_seeds(Prima.Instance.t()) :: :ok
  defdelegate sync_seeds(instance), to: Compendium.Provisioning

  @doc """
  Complete a registry request the person's passkey signed at the account
  pages, as the sign-in page took its answer
  (`Compendium.Providers.Registry.complete/2`).
  """
  @spec complete_registry(Context.t(), map()) :: {:ok, term()} | {:error, term()}
  defdelegate complete_registry(ctx, outcome), to: Compendium.Providers.Registry, as: :complete
end
