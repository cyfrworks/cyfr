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
  `Compendium.Tincture.Rules`) and the grant revision a frame opens
  under; a canvas's versions and what a canvas may read
  (`Compendium.Canvas`); entry inspection, resolution, activation and
  blobs for the execution domain; the facts the assistant reads — its
  agents, skills and agent sources and the athanor's own entries — with
  the path grammars of those trees. Every fact is read under the caller's
  context and names nothing it did not read. Nothing here runs a reagent,
  and nothing here knows a model or a reagent's own interface: the
  Compendium lists what an entry exports, and its callers choose.
  """

  use Boundary,
    deps: [Cyfr, Sanctum, Arca],
    exports: [
      AquaPath,
      EntryPath,
      ConsentFacts,
      Providers.Entry,
      Supervisor
    ],
    check: [aliases: true]

  alias Compendium.{
    Activation,
    AgentIndex,
    AgentSource,
    AquaAgent,
    AquaPath,
    Catalogue,
    Entry,
    EntryPath,
    Packs,
    Tincture
  }

  alias Compendium.Tincture.Rules
  alias Sanctum.Context

  @typedoc "One agent source: its ref, its name, and whether it is the soul."
  @type agent_source :: %{ref: String.t(), name: String.t(), soul?: boolean()}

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

  @doc "The SDK's bytes, the bundle every page CYFR hands over holds (`Compendium.Tincture.sdk/0`)."
  @spec tincture_sdk() :: binary()
  defdelegate tincture_sdk(), to: Tincture, as: :sdk

  @doc "An entry page given the `<base>` and the SDK (`Compendium.Tincture.head_tags/3`)."
  @spec tincture_head_tags(binary(), String.t(), String.t()) :: binary()
  defdelegate tincture_head_tags(html, href, nonce), to: Tincture, as: :head_tags

  @doc "A plain page's entry given a head first (`Compendium.Tincture.plain_entry/1`)."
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
  A manifest's frame, streams and system actions, held to the rules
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
  The origins a tincture's page connects to beyond its endpoint
  (`Compendium.Tincture.Rules.connect_origins/1`).
  """
  @spec tincture_connect_origins(term()) :: [String.t()]
  defdelegate tincture_connect_origins(manifest), to: Rules, as: :connect_origins

  @doc """
  Whether every stream a declaration opens is one a provider declares, with
  a subject it takes (`Compendium.Tincture.Rules.check_streams/2`). A
  stream with a shape is a canvas's alone: a declaration without the
  canvas block naming one is refused.
  """
  @spec tincture_check_streams(Prima.Manifest.Tincture.t(), [Prima.Provider.Stream.t()]) ::
          :ok | {:error, Rules.refusal()}
  defdelegate tincture_check_streams(declaration, streams), to: Rules, as: :check_streams

  @doc """
  Whether a desktop's controls run only what it may offer and each pick
  reads what the desktop reads (`Compendium.Tincture.Rules.check_desktop/2`).
  """
  @spec tincture_check_desktop(Prima.Manifest.Tincture.t(), [Prima.Provider.Stream.t()]) ::
          :ok | {:error, Rules.refusal()}
  defdelegate tincture_check_desktop(declaration, streams), to: Rules, as: :check_desktop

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

  @doc """
  The grant revision a tincture version's frame opens under: the head
  revision of the tincture's one active owner profile, the consent the
  shell's invocations root on, held to the version `reference` names
  (`t:<publisher>.<name>:<version>`) by the decision a run is held
  to (`Sanctum.Consent.tincture_grant/2`).

  `{:error, :ungranted}` while the person has to consent: the owner
  profile waits for them, the tincture holds no grant at all, or the
  version reads more than the consent's shape. So nothing opens or
  activates under a grant that does not name what the version reads.
  `{:error, :unavailable}` when consent cannot be read, and
  `{:error, {:refused, reason}}` for damage no consent repairs.
  """
  @spec tincture_grant_revision(Context.t(), String.t()) ::
          {:ok, pos_integer()} | {:error, :ungranted | :unavailable | {:refused, term()}}
  def tincture_grant_revision(%Context{} = ctx, reference) when is_binary(reference) do
    case Sanctum.Consent.tincture_grant(ctx, reference) do
      {:ok, %{revision: revision}} -> {:ok, revision}
      {:error, _refusal} = refused -> refused
    end
  end

  @doc """
  Whether a frame's credential still stands on what it was minted under,
  read now: the version `reference` names must still carry the release
  digest `digest` (`inspect_entry/2`) and the grant it opens under must
  still be at `revision` (`tincture_grant_revision/2`). Answers the
  version's manifest, or the refusal: `forbidden` (`frame_moved`) for
  another release, a version no longer installed or another grant
  revision; `consent_required` while the tincture holds no grant that
  covers the version; `unavailable` when either cannot be read. The one
  comparison a frame's admission and the check of a canvas's acts
  (`desktop_card/4`) make.
  """
  @spec tincture_frame_version(Context.t(), map(), String.t(), non_neg_integer()) ::
          {:ok, map()} | {:error, Prima.Refusal.t()}
  def tincture_frame_version(
        %Context{} = ctx,
        %{publisher: publisher, name: name, version: version},
        digest,
        revision
      ) do
    reference = Prima.EntryRef.build("t", publisher, name, version)

    with {:ok, manifest} <- frame_release(ctx, reference, digest),
         :ok <- frame_grant(ctx, reference, revision) do
      {:ok, manifest}
    end
  end

  defp frame_release(ctx, reference, digest) do
    case inspect_entry(ctx, reference) do
      {:ok, %{"release_digest" => ^digest} = row} -> {:ok, frame_manifest(row["manifest"])}
      {:ok, _another_digest} -> {:error, frame_moved()}
      {:error, {:not_found, _reference}} -> {:error, frame_moved()}
      {:error, _unanswered} -> {:error, Prima.Refusal.classify(:unavailable)}
    end
  end

  # A version that reads more than the grant names, or a tincture with no
  # grant, waits for the person and reaches nothing.
  defp frame_grant(ctx, reference, revision) do
    case tincture_grant_revision(ctx, reference) do
      {:ok, ^revision} -> :ok
      {:ok, _another_revision} -> {:error, frame_moved()}
      {:error, :ungranted} -> {:error, Prima.Refusal.classify(:consent_required)}
      {:error, :unavailable} -> {:error, Prima.Refusal.classify(:unavailable)}
      {:error, {:refused, reason}} -> {:error, Sanctum.Refusals.classify(reason)}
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

  defp frame_moved do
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
  The call a desktop's control `id` makes when the person presses it with
  `value`, run directly or once the person approves it, or its refusal
  (`Compendium.Desktop.control/4`): checked against the served version's
  declaration, the control rule and, for a pick, the stream's current
  state. Nothing is run.
  """
  @spec desktop_control(
          Context.t(),
          Prima.Manifest.Tincture.Desktop.t() | nil,
          String.t(),
          String.t() | nil
        ) ::
          {:ok, {:direct, Compendium.Desktop.call()} | {:asks, Compendium.Desktop.ask()}}
          | {:error, term()}
  defdelegate desktop_control(ctx, desktop, id, value), to: Compendium.Desktop, as: :control

  @doc """
  A canvas's send of acts on cards held to what its frame may send: its
  thread, its credential's standing on the release and grant in
  `standing`, its declared acts, the cards and choices its thread's stream
  publishes now and each act's fields, or the refusal
  (`Compendium.Desktop.card/4`). Nothing is run.
  """
  @spec desktop_card(Context.t(), Prima.Manifest.Tincture.Desktop.t() | nil, [map()], %{
          required(:version_digest) => String.t(),
          required(:grant_revision) => non_neg_integer(),
          optional(atom()) => term()
        }) ::
          {:ok, [map()]} | {:error, term()}
  defdelegate desktop_card(ctx, desktop, acts, standing), to: Compendium.Desktop, as: :card

  @doc """
  What a frame's request asks the person for, a grant of an installed
  reagent or one of their own acts with the preview they approve it
  on, or its refusal (`Compendium.Desktop.request/3`). Nothing is run.
  """
  @spec desktop_request(Context.t(), String.t(), map()) ::
          {:ok, {:grant, String.t()} | {:asks, Compendium.Desktop.ask()}} | {:error, term()}
  defdelegate desktop_request(ctx, operation, args), to: Compendium.Desktop, as: :request

  @doc """
  How a desktop's control of `operation` runs: directly on the person's
  tap, or once the person approves it, or its refusal
  (`Compendium.Tincture.Rules.control_runs/1`).
  """
  @spec tincture_control_runs(String.t()) ::
          {:ok, :direct | :asks} | {:error, Rules.refusal()}
  defdelegate tincture_control_runs(operation), to: Rules, as: :control_runs

  @doc """
  The builds service's report of who used what after `after_rev`, for
  CYFR's record of it (`Compendium.Builds.Client.pool/1`).
  """
  @spec builds_pool(non_neg_integer()) ::
          {:ok, Prima.LocusPool.report()} | {:error, term()}
  defdelegate builds_pool(after_rev), to: Compendium.Builds.Client, as: :pool

  @doc """
  Whether a frame may ask the person for `operation` through a request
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

  @doc """
  The athanor's indexed agents that are consent sources: Aqua alone,
  whose grant is the crew's (`Compendium.AgentSource`), as
  `{:ok, [%{ref, name, soul?}]}`, empty while the index holds no Aqua.
  An index behind its tree, or a store that cannot answer, is
  `{:error, :unavailable}`; a context that names no athanor is
  `{:error, :forbidden}`.
  """
  @spec agent_source_refs(Context.t()) ::
          {:ok, [agent_source()]} | {:error, :unavailable | :forbidden}
  def agent_source_refs(%Context{} = ctx) do
    case AgentIndex.list(ctx) do
      {:ok, rows} ->
        soul = AquaAgent.soul_type()

        {:ok,
         for %{kind: ^soul} = row <- rows do
           %{ref: Prima.AgentRef.ref(row.name), name: row.name, soul?: true}
         end}

      {:error, :no_athanor} ->
        {:error, :forbidden}

      {:error, _behind_or_unreadable} ->
        {:error, :unavailable}
    end
  end

  @doc """
  The athanor's own entries that a consent status reports on, whatever
  their kind, as the name-level refs a fill consents:
  `{:ok, ["r:local.<name>", "t:local.<name>"]}`, sorted. Such an entry
  declares `dependencies`, a closure an install can widen and whose parts
  a grant can leave out, or `caps.tools`, its own actions a grant can
  leave out (`Aqua.ConsentStatus`). A name is read at its
  latest version, the one its consent is judged against
  (`Sanctum.Consent.ShapeDerivation.manifest_blocks/2`). A stored
  manifest whose blocks do not read is listed, so its damage is reported
  where the consent is read, never taken for an entry that declares
  neither. A store that cannot answer is `{:error, :unavailable}`; a
  context that names no athanor is `{:error, :forbidden}`.
  """
  @spec local_source_refs(Context.t()) ::
          {:ok, [String.t()]} | {:error, :unavailable | :forbidden}
  def local_source_refs(%Context{} = ctx) do
    case Arca.EntryStorage.list_entries(Context.actor(ctx),
           publisher: Prima.EntryPath.default_publisher(),
           limit: :none
         ) do
      {:ok, rows} ->
        {:ok,
         rows
         |> Enum.group_by(&{&1.kind, &1.name})
         |> Enum.map(fn {_name, versions} -> Prima.EntryRow.latest_of(versions) end)
         |> Enum.filter(&reaches?/1)
         |> Enum.map(&Prima.EntryRow.node_key/1)
         |> Enum.sort()}

      {:error, :no_athanor} ->
        {:error, :forbidden}

      {:error, _unreadable} ->
        {:error, :unavailable}
    end
  end

  # Whether a stored row's manifest declares a static dependency or a
  # tool. One whose manifest or blocks do not read cannot be said to
  # declare neither.
  defp reaches?(%{manifest: manifest}) do
    with {:ok, decoded} <- Prima.Manifest.decode_strict(manifest),
         {:ok, deps} <- Prima.Manifest.Dependencies.from_manifest(decoded),
         %{tools: tools} <- declared_caps(decoded) do
      deps != [] or tools != []
    else
      _damaged -> true
    end
  end

  defp declared_caps(%{"caps" => _} = manifest),
    do: Prima.Manifest.Caps.from_manifest(manifest, &Arca.Storage.valid_guest_path?/1)

  defp declared_caps(_none), do: Prima.Manifest.Caps.empty()

  # ---------------------------------------------------------------------------
  # Entries: inspection, resolution, activation and blobs
  # ---------------------------------------------------------------------------

  @doc """
  An entry's row by reference, with its functions and their schemas
  (`Compendium.Entry.inspect_entry/2`).
  """
  @spec inspect_entry(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  defdelegate inspect_entry(ctx, reference), to: Entry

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

  # ---------------------------------------------------------------------------
  # The assistant's agents and skills
  # ---------------------------------------------------------------------------

  @doc "The athanor's agents and the files that did not parse (`Compendium.AquaAgent.list/1`)."
  @spec agents(Context.t()) :: {:ok, [AquaAgent.t()], [{String.t(), term()}]} | {:error, term()}
  defdelegate agents(ctx), to: AquaAgent, as: :list

  @doc "One agent of the athanor by name (`Compendium.AquaAgent.get/2`)."
  @spec agent(Context.t(), String.t()) :: {:ok, AquaAgent.t()} | {:error, term()}
  defdelegate agent(ctx, name), to: AquaAgent, as: :get

  @doc """
  The athanor's rules file, which every brain's instructions carry
  (`Compendium.AquaPath.rules_file/0`).
  """
  @spec aqua_rules_file() :: [String.t()]
  defdelegate aqua_rules_file(), to: AquaPath, as: :rules_file

  @doc "An agent's type: the soul's or a crew member's (`Compendium.AquaAgent.type_of/1`)."
  @spec agent_type_of(AquaAgent.t()) :: String.t()
  defdelegate agent_type_of(agent), to: AquaAgent, as: :type_of

  @doc """
  A `tools` list against the grammar the `aqua` tool's write applies
  (`Compendium.AquaAgent.check_tools/1`): what the Aqua page may offer to
  put on the list.
  """
  @spec agent_tools_check(term()) :: :ok | {:error, AquaAgent.tools_error()}
  defdelegate agent_tools_check(tools), to: AquaAgent, as: :check_tools

  @doc "The type a crew member carries (`Compendium.AquaAgent.crew_type/0`)."
  @spec agent_crew_type() :: String.t()
  defdelegate agent_crew_type(), to: AquaAgent, as: :crew_type

  @doc "The type the soul carries (`Compendium.AquaAgent.soul_type/0`)."
  @spec agent_soul_type() :: String.t()
  defdelegate agent_soul_type(), to: AquaAgent, as: :soul_type

  @doc "The digest of an agent's declared capabilities (`Compendium.AquaAgent.capability_digest/1`)."
  @spec agent_capability_digest(AquaAgent.t()) :: {:ok, String.t()} | {:error, term()}
  defdelegate agent_capability_digest(agent), to: AquaAgent, as: :capability_digest

  @doc """
  An agent as it runs from its file's bytes: parsed, a crew member under
  the soul's policy (`Compendium.AquaAgent.resolve/3`).
  """
  @spec resolve_agent(Context.t(), String.t(), binary()) ::
          {:ok, AquaAgent.t()} | {:error, term()}
  defdelegate resolve_agent(ctx, name, binary), to: AquaAgent, as: :resolve

  @doc "An agent file's frontmatter and body (`Compendium.AquaAgent.parse_frontmatter/1`)."
  @spec parse_agent_frontmatter(binary()) :: {:ok, map(), String.t()} | {:error, term()}
  defdelegate parse_agent_frontmatter(binary), to: AquaAgent, as: :parse_frontmatter

  @doc """
  An agent as it stands now, with the revision it was read at and its
  capability digest (`Compendium.AgentIndex.snapshot/2`).
  """
  @spec agent_snapshot(Context.t(), String.t()) ::
          {:ok,
           %{
             agent: AquaAgent.t(),
             revision_digest: String.t(),
             capability_digest: String.t()
           }}
          | {:error, term()}
  defdelegate agent_snapshot(ctx, name), to: AgentIndex, as: :snapshot

  @doc """
  The consent row of the crew's one grant, Aqua's, as the tree stands
  now (`Compendium.AgentSource.latest_row/2`).
  """
  @spec crew_grant_row(Context.t()) :: {:ok, map()} | {:error, term()}
  def crew_grant_row(%Context{} = ctx), do: AgentSource.latest_row(ctx, AquaPath.soul_name())

  @doc """
  The scrolls of the packs switched on, at most `limit` of them
  (`Compendium.Packs.index/2`).
  """
  @spec skills_index(Context.t(), pos_integer() | :all) ::
          {:ok, %{entries: [Packs.entry()], more: non_neg_integer()}} | {:error, term()}
  defdelegate skills_index(ctx, limit), to: Packs, as: :index

  @doc """
  One scroll by its full name, `<pack>:<scroll>`, read under the caller's
  actor (`Compendium.Packs.skill/2`): the one read of a scroll by its
  name, which `aqua.skill_get` and a job's scrolls make alike. A bare name
  is refused with a sentence naming the full names that match it.
  """
  @spec skill(Context.t(), term()) :: {:ok, Packs.scroll()} | {:error, term()}
  defdelegate skill(ctx, name), to: Packs

  @doc """
  A scroll's bound (`Compendium.Packs`): the most bytes its manifest
  holds and the most characters its description holds.
  """
  @spec skill_bound() :: %{bytes: pos_integer(), description: pos_integer()}
  def skill_bound, do: %{bytes: Packs.max_bytes(), description: Packs.max_description()}

  @doc "The most skills a prompt lists (`Compendium.Packs.index_limit/0`)."
  @spec skills_index_limit() :: pos_integer()
  defdelegate skills_index_limit(), to: Packs, as: :index_limit

  @doc "The name of a person's first pack of their own, `mine` (`Compendium.Packs.mine/0`)."
  @spec first_pack() :: String.t()
  defdelegate first_pack(), to: Packs, as: :mine

  @doc "The most bytes an archive a pack is brought in by may hold (`Compendium.PackArchive.max_input/0`)."
  @spec pack_archive_bound() :: pos_integer()
  defdelegate pack_archive_bound(), to: Compendium.PackArchive, as: :max_input

  @doc "Every pack the athanor holds, switched on or off (`Compendium.Packs.list/1`)."
  @spec packs(Context.t()) :: {:ok, [map()]} | {:error, term()}
  defdelegate packs(ctx), to: Packs, as: :list

  @doc """
  One scroll of any pack, switched on or off, as the Scrolls page shows it
  (`Compendium.Packs.view_scroll/3`).
  """
  @spec scroll_view(Context.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  defdelegate scroll_view(ctx, pack, folder), to: Packs, as: :view_scroll

  @doc "The sheet an archive's pack is brought in after (`Compendium.Packs.sheet/4`)."
  @spec pack_sheet(Context.t(), binary(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  defdelegate pack_sheet(ctx, archive, filename, opts), to: Packs, as: :sheet

  @doc """
  Bring a pack in, or take an update of a brought one, as the sheet showed
  it (`Compendium.Packs.bring_in/4`).
  """
  @spec bring_in_pack(Context.t(), binary(), String.t(), map()) ::
          {:ok, String.t()} | {:error, term()}
  defdelegate bring_in_pack(ctx, archive, filename, params), to: Packs, as: :bring_in

  @doc "Switch a pack on or off (`Compendium.Packs.switch/3`)."
  @spec switch_pack(Context.t(), String.t(), boolean()) :: :ok | {:error, term()}
  defdelegate switch_pack(ctx, pack, on?), to: Packs, as: :switch

  @doc "Copy a scroll into a pack of the person's own (`Compendium.Packs.copy/3`)."
  @spec copy_scroll(Context.t(), String.t(), String.t()) :: :ok | {:error, term()}
  defdelegate copy_scroll(ctx, name, to), to: Packs, as: :copy

  @doc "A pack as the archive it would be brought in by (`Compendium.Packs.download/2`)."
  @spec download_pack(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  defdelegate download_pack(ctx, pack), to: Packs, as: :download

  @doc """
  The set's digest of the athanor's packs, read from the units' rows
  alone (`Compendium.Packs.pack_digest/2`).
  """
  @spec pack_digest(Context.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  defdelegate pack_digest(ctx, athanor), to: Packs

  @doc """
  The packs a set digest names, or `{:moved, current}`
  (`Compendium.Packs.pack_view/3`).
  """
  @spec pack_view(Context.t(), String.t(), String.t()) ::
          {:ok, map()} | {:moved, String.t()} | {:error, term()}
  defdelegate pack_view(ctx, athanor, digest), to: Packs

  @doc "One file of a pack by its path inside it (`Compendium.Packs.pack_file/4`)."
  @spec pack_file(Context.t(), String.t(), String.t(), String.t()) ::
          {:ok, binary()} | {:error, term()}
  defdelegate pack_file(ctx, athanor, pack, path), to: Packs

  @doc "The storage path of an agent's file (`Compendium.AquaPath.agent_file/1`)."
  @spec agent_file_path(String.t()) :: [String.t()]
  defdelegate agent_file_path(name), to: AquaPath, as: :agent_file

  @doc "The storage path of a pack's folder (`Compendium.AquaPath.pack_dir/1`)."
  @spec pack_dir(String.t()) :: [String.t()]
  defdelegate pack_dir(pack), to: AquaPath
end
