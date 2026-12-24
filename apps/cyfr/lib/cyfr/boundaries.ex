# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Boundaries do
  @moduledoc """
  The one catalog of the architectural boundaries this repository holds
  itself to, and the pure checks that read a tree against it.

  The catalog names every module it judges, from the gate to the routers,
  so it is a boundary of its own beside the host rather than a host
  module: its dependencies are the boundaries its rows name, and nothing
  depends on it.

  The Boundary declarations make an edge between two boundaries of one
  application a compile error, and a reference to a module the target
  boundary does not export is one too, which keeps every boundary's reach
  into another to the modules that one exports. A surface row the
  compiler holds whole is not here: its plant in
  `Cyfr.BoundariesTest.CompilerPlants` is its
  proof. The catalog holds what that compiler cannot see: the edges out of
  Prima, which runs no Boundary compiler, and out of a
  foundation, whose build does not see the boundaries above it; a roster
  narrower than its target's exports, since Boundary's exports are global,
  the security stores among them; a name in a route provider's or the
  shared tier's quote, which Boundary traces only in the composition router
  it expands in; functions rather than modules; and module names, keys,
  routes, sites and calls that are data, configuration or runtime terms
  rather than references. `Cyfr.BoundariesTest` is the one reader: it
  plants a violation of each kind and shows it reported, and it refuses a
  scan that read nothing, because a roster that stops reading passes
  every assertion it makes.

  Five kinds of row, and five registers beside them:

    * `applications/0` — what each umbrella application may depend on, as
      its `mix.exs` declares it, and the layer each module namespace sits
      in. This is the dependency check: `arca` names nothing above the
      contracts and `sanctum` nothing above Arca. Beside
      it, `adapter_names/0`: no application but Arca names a database
      adapter module.
    * `surfaces/0` — the directed reaches inside an application, which a
      dependency graph cannot express: which Sanctum namespaces the
      console may name, what the auth domain may name of the transport,
      what reaches back up into the Compendium, and which storage
      modules hold security rows only Sanctum may read
      (`sanctum_only_storage/0`). Beside them, `http_free/0` names the
      domain trees no line of which names an HTTP type, `bus_free/0`
      the bus's own tree, which names no identity, domain or surface
      module, `sanctum_exports/0` the identity domain's functions the
      host application calls, one by one, and `surface_reads/0` and
      `surface_writes/0` what each surface calls of the storage layer,
      function by function, the reads apart from the writes.
    * `route_postures/0` and `public_routes/0` — how every HTTP route is
      authenticated. The posture travels with the route (each route
      provider declares it as route metadata); this catalog
      owns the vocabulary and the roster of routes that are public by
      design.
    * `config_key_classes/0` — the configuration schema: every
      application key the code reads that no configuration file declares,
      and what each one is.
    * `filesystem_seam/0` — the storage seam: a direct filesystem call in
      an application's `lib` goes through `Arca.Storage` or carries the
      bypass marker that names its group.

  Every row is settled: a row names only what the tree reaches now, and
  the stale checks hold each one to being reached, so a row written ahead
  of its caller fails as surely as a caller without a row.

  And the registers:

    * `ports/0` — the six ports of `ARCHITECTURE.md`; `sanctum_behaviours/0`
      names those Sanctum declares.
    * `admission_entries/0` — every site that decides a request before, or
      instead of, the gate and records the decision itself.
    * `actor_paths/0` — every way a `%Prima.Actor{}` is constructed, with
      the reason for each. Four is how you get six.
    * `system_responsibilities/0` — every write the server makes on work
      whose standing it does not require, and every read it makes before
      any caller is known, with the module that makes it and why: a system
      responsibility is rostered, never a caller's flag.

  Every check here takes a tree already read through
  `Prima.Test.CodeLines`: the module names a file names, for the namespace
  rows, and its code lines for the rest — beside the file's text for the
  filesystem seam, whose marker is a comment the filter drops and the
  reader hands over apart. A name is
  read from the token stream rather than matched in a line, so a module
  named in a log sentence or a tool description is not a dependency and a
  call on a root module is. The rules live here; the filter is the
  reader's, which is what keeps a catalog that ships in `lib` off the
  test support.
  """

  use Boundary,
    top_level?: true,
    deps: [
      Sanctum,
      Opus,
      Emissary,
      Emissary.Router,
      Emissary.Web,
      Prism.Router,
      CyfrWeb,
      CyfrWeb.Router
    ],
    exports: [],
    check: [aliases: true]

  # ---------------------------------------------------------------------------
  # 1. The applications
  # ---------------------------------------------------------------------------

  @typedoc """
  A layer of the dependency graph, `:enterprise` for the one FSL zone
  above every layer, or `:outside` for everything else.
  """
  @type layer :: :prima | :arca | :sanctum | :host | :enterprise | :outside

  @applications [
    %{
      app: :prima,
      layer: :prima,
      lib: "apps/prima/lib",
      umbrella_deps: [],
      note: "pure contracts and the explicit shared runtime primitives; no owned processes"
    },
    %{
      app: :arca,
      layer: :arca,
      lib: "apps/arca/lib",
      umbrella_deps: [:prima],
      note: "persistence, at the bottom of the graph"
    },
    %{
      app: :sanctum,
      layer: :sanctum,
      lib: "apps/sanctum/lib",
      umbrella_deps: [:arca, :prima],
      note: "identity, tenancy, authority, consent and the vault, over Arca's rows"
    },
    %{
      app: :cyfr,
      layer: :host,
      lib: "apps/cyfr/lib",
      umbrella_deps: [:arca, :prima, :sanctum],
      note:
        "the host and everything above it. Locus is no application of the umbrella: " <>
          "`Opus` is the seam to its runtime, and `Prima.BuilderProtocol` and " <>
          "`Prima.LocusBackends` to its builds and backends, each reached over its wire"
    }
  ]

  @doc """
  Every umbrella application, the layer it is, the `lib` tree its code
  lives in, and the umbrella dependencies its `mix.exs` may declare.

  The dependency rule falls out of the list: an application may name a
  module of its own layer, of the layers its declared dependencies are,
  and of nothing else product-side. Boundary cannot hold it: a build does
  not see the boundaries of an application it does not depend on, whose
  call is an undefined-module warning naming no boundary and whose bare
  name compiles, and Prima runs no Boundary compiler.
  """
  @spec applications() :: [map()]
  def applications, do: @applications

  @doc """
  The one FSL zone (`LICENSE`): the hosting application, `apps/enterprise`,
  above every layer and named by none. It is no row of `applications/0`:
  no row's reachable layers hold `:enterprise`, so a core module that
  names an `Enterprise` module is a dependency violation, and a core
  `mix.exs` that declares `:enterprise` is a declaration violation. The
  root release definition and this catalogue may name it.
  """
  @spec fsl_zone() :: %{app: atom(), root: String.t(), lib: Path.t()}
  def fsl_zone, do: %{app: :enterprise, root: "Enterprise", lib: "apps/enterprise/lib"}

  @doc "The application row for `app`."
  @spec application!(atom()) :: map()
  def application!(app) do
    Enum.find(@applications, &(&1.app == app)) || raise "no boundary row for #{inspect(app)}"
  end

  @doc """
  The layers `app`'s code may name, derived from its declared umbrella
  dependencies: its own, its dependencies' (transitively), and
  `:outside`, which is Elixir, OTP and the fetched dependencies.
  """
  @spec reachable_layers(atom()) :: [layer()]
  def reachable_layers(app) do
    row = application!(app)

    deps =
      row.umbrella_deps
      |> Enum.flat_map(&[application!(&1).layer | reachable_layers(&1)])
      |> Enum.reject(&(&1 == :outside))

    Enum.uniq([row.layer | deps] ++ [:outside])
  end

  # The product namespaces, so a scan can tell a module of this repository
  # from one of Elixir, OTP or a fetched dependency. Boundary knows each
  # boundary's modules, not which names are this repository's.
  @product_roots ~w(
    Arca Sanctum Aqua Compendium Opus Emissary
    Prism PrismWeb Cyfr CyfrWeb Locus Codex Prima Enterprise
  )

  @doc "The namespace roots this repository owns."
  @spec product_roots() :: [String.t()]
  def product_roots, do: @product_roots

  @doc """
  The layer a module name sits in.

  `prima` is the set of module names Prima defines, read from the tree
  rather than listed here: `Prima.Actor` is Prima's and
  `Compendium.Registry` is the host's, and only the tree knows which is
  which.
  """
  @spec layer(String.t(), MapSet.t(String.t())) :: layer()
  def layer(module, prima) do
    cond do
      MapSet.member?(prima, module) -> :prima
      root?(module, "Sanctum") -> :sanctum
      root?(module, "Arca") -> :arca
      root?(module, "Enterprise") -> :enterprise
      (module |> String.split(".") |> hd()) in @product_roots -> :host
      true -> :outside
    end
  end

  defp root?(module, root), do: module == root or String.starts_with?(module, root <> ".")

  @typedoc """
  A scanned tree: each file with the module names it names and the lines
  it names them on, as `Prima.Test.CodeLines.aliases/1` returns them.

  Every namespace check below takes one of these rather than raw sources,
  so this module holds the rules and the one reader holds the filter — and
  a planted source, run through the same filter, proves a rule reports
  what it should.
  """
  @type named :: [{Path.t(), [{String.t(), pos_integer()}]}]

  @typedoc "A scanned tree of code lines, for the checks that read a line's text."
  @type scanned :: [{Path.t(), [{String.t(), pos_integer()}]}]

  # Every product-namespace name in `named`, as `{path, line, module}`.
  defp product_reaches(named) do
    for {path, names} <- named,
        {module, number} <- names,
        (module |> String.split(".") |> hd()) in @product_roots,
        uniq: true,
        do: {path, number, module}
  end

  @doc """
  The reaches in `scanned` that `app` may not name, each rendered with its
  file, line, module and the layer it lands in.
  """
  @spec dependency_violations(atom(), named(), MapSet.t(String.t())) :: [String.t()]
  def dependency_violations(app, named, contracts) do
    allowed = reachable_layers(app)

    for {path, line, module} <- product_reaches(named),
        found = layer(module, contracts),
        found not in allowed,
        do: "#{path}:#{line} names #{module} (#{found}); #{app} may name #{inspect(allowed)}"
  end

  @doc """
  The umbrella dependencies `source`, the text of `app`'s `mix.exs`,
  declares against the catalog's row, each one more or one less rendered
  as a violation naming `app`. The FSL zone's application counts as
  declared whatever its options say (`in_umbrella:`, `path:` or any
  other), so no form of the dependency reaches the core.
  """
  @spec declaration_violations(atom(), String.t()) :: [String.t()]
  def declaration_violations(app, source) when is_binary(source) do
    zone = Atom.to_string(fsl_zone().app)

    umbrella =
      ~r/\{:([a-z_0-9]+), in_umbrella: true/
      |> Regex.scan(source, capture: :all_but_first)
      |> List.flatten()

    declared =
      if Regex.match?(~r/\{\s*:#{zone}\s*,/, source),
        do: Enum.uniq([zone | umbrella]),
        else: Enum.uniq(umbrella)

    expected = Enum.map(application!(app).umbrella_deps, &Atom.to_string/1)

    Enum.sort(
      for(
        dep <- declared -- expected,
        do: "apps/#{app}/mix.exs declares :#{dep}, which the catalog's row does not"
      ) ++
        for(
          dep <- expected -- declared,
          do: "apps/#{app}/mix.exs does not declare :#{dep}, which the catalog's row names"
        )
    )
  end

  # The database adapter is Arca's to name: its repository and its rows
  # are built for it, and a layer above asks Arca what it needs to know of
  # the database.
  @adapter_names %{
    namespace: "Ecto.Adapters",
    owner: "apps/arca/lib",
    reason:
      "nothing above Arca names the database adapter: a layer above asks Arca. The " <>
        "dependency graph cannot hold this, since every application that depends on Arca " <>
        "reaches Ecto through it, and an adapter module sits outside every layer."
  }

  @doc """
  Where the database adapter's modules may be named: `namespace` is theirs,
  `owner` the one tree that names them.
  """
  @spec adapter_names() :: map()
  def adapter_names, do: @adapter_names

  @doc """
  Every name in `named`, outside Arca's tree, of a database adapter module,
  as `path:line names Module`.
  """
  @spec adapter_violations(named()) :: [String.t()]
  def adapter_violations(named) do
    for {path, names} <- named,
        not String.starts_with?(path, @adapter_names.owner <> "/"),
        {module, number} <- names,
        root?(module, @adapter_names.namespace),
        uniq: true,
        do: "#{path}:#{number} names #{module}"
  end

  @doc """
  The one file the source scans skip: this catalog, which names each
  namespace it rosters and would report itself as a reach into all of
  them. Nothing else is skipped, and the compiled scan — which reads what
  the compiler emitted rather than what a line says — covers this file
  with no exception at all. The filesystem seam skips nothing: the call
  pattern this file writes down is not a call.
  """
  @spec scan_exclusions() :: [Path.t()]
  def scan_exclusions, do: ["apps/cyfr/lib/cyfr/boundaries.ex"]

  # ---------------------------------------------------------------------------
  # 2. The surfaces
  # ---------------------------------------------------------------------------

  # The storage modules whose rows are security rows, and the `lib` trees
  # that may name them: Sanctum, their one reader, and Arca, which holds
  # them.
  @sanctum_only_storage ~w(
    Arca.VaultStorage Arca.SessionStorage Arca.ApiKeyStorage Arca.RegistryTokenStorage
    Arca.ProviderCredentialStorage Arca.WebhookStorage Arca.FrameCredentials
    Arca.PairedClients Arca.Users Arca.Athanors Arca.Doors
    Arca.PersonIdentities
    Arca.DirectoryHeads Arca.DeviceCertificates
    Arca.PendingConfirmations Arca.InstallationClaims Arca.Questions
    Arca.Invitations Arca.RequestRateWindows Arca.Shares Arca.ShareUsage
    Arca.SharedThreads Arca.SharedThreadMembers Arca.SharedMessages
    Arca.DecisionLog Arca.CallLog Arca.PolicyLog Arca.SecurityTransitions
    Arca.BudgetReservations
  )
  @security_row_readers ["apps/sanctum/lib", "apps/arca/lib"]

  # The host files that run the declared restore's two halves through
  # `Arca.SecurityTransitions`, each a release-time entry with no person's
  # context to call Sanctum under: a CYFR's opening, which consumes the
  # marker before its gate opens, and the release task that writes it.
  @restore_entries ["apps/cyfr/lib/cyfr/instances/owner.ex", "apps/cyfr/lib/cyfr/release.ex"]

  @surfaces [
    # --- the auth domain's callers ---
    %{
      from: ["apps/cyfr/lib/aqua/**/*.ex", "apps/cyfr/lib/aqua.ex"],
      into: "Sanctum",
      allow: ~w(
        Sanctum Sanctum.Annotations Sanctum.Catalog Sanctum.Context
        Sanctum.Decisions Sanctum.Egress Sanctum.ExecutionStanding Sanctum.Gate
        Sanctum.Provisioning Sanctum.Proxy Sanctum.Questions Sanctum.Refusals
        Sanctum.RunningTasks Sanctum.SharedThreads Sanctum.Tenancy Sanctum.Vault
        Sanctum.VirtualTools
      ),
      reason:
        "`Sanctum.Provisioning` is `Aqua.AgentConfig`'s in-process agent read " <>
          "alone — the first-need hook: a turn reads its athanor's tree in-process " <>
          "rather than through the `aqua` tool, and the bundle an unfilled athanor " <>
          "is filled with on first read has to be there before a turn's runs root " <>
          "in it — and the athanor's claim Aqua's own seed holds " <>
          "(`Aqua.Files.Seed`). `Sanctum`'s root is the system context the shipped " <>
          "soul is read under (`Aqua.Files.Template`). `Sanctum.Decisions` records the " <>
          "decision of a schedule's fire Aqua runs. `Sanctum.ExecutionStanding` is the " <>
          "athanor standing a turn starts under (`Aqua.Loop`) and `Aqua.Tape`'s check " <>
          "over the stamp the turn stores, handed to the turn's writes. " <>
          "`Sanctum.Questions` asks a manual turn's step, reads its decision and the " <>
          "rule its card's words are written to (`Aqua.Loop`), and reads the entries a " <>
          "person's standing answers allow a launch (`Aqua.Hands`) and those a card " <>
          "would offer a brain's need " <>
          "(`Aqua.Models`), and asks whether the host would allow each line of a brain's " <>
          "console read at once (`Aqua.Models`); `Sanctum.Vault` is the launch's read of " <>
          "the person's own " <>
          "entries by name (`Aqua.Hands`) and of whether a refused key was replaced since " <>
          "(`Aqua.Models`), never a value. " <>
          "`Sanctum.Gate` is the gate a turn's tool calls pass. `Sanctum.Catalog` is the " <>
          "table's declarations, kinds and actions the assistant reads, and " <>
          "`Sanctum.Annotations` an action's declared kind and recovery. " <>
          "`Sanctum.RunningTasks` cancels and releases a call a turn runs, and wakes " <>
          "a call that waits when a post arrives (`wake/1`), and " <>
          "`Sanctum.Refusals` renders a refusal's one sentence. `Sanctum.Egress` is the " <>
          "control plane's pinned transport, which fetches the archive of a pack an Aqua " <>
          "offered when the person opens its sheet (`Aqua.Files.Packs.fetch/2`): Aqua's " <>
          "one call of it. `Sanctum.VirtualTools` " <>
          "declares the assistant's virtual tools, which its hands, kinds and policy read. " <>
          "`Sanctum.SharedThreads` is the one place the person's own assistant meets a " <>
          "shared thread, under the person's own seat: the lines its tool reads of one " <>
          "(`Aqua.RoomExcerpt`), a line said aloud into one " <>
          "(`Aqua.Aloud`), and the shared threads on the person's list of threads " <>
          "(`Aqua.ThreadList`). " <>
          "`Sanctum.Proxy` is the port a turn reads the person's own servers through, " <>
          "under the turn's context and asking only the servers its list names: their " <>
          "tools with the digest of the revision each was read from " <>
          "(`list_external_tools/2`), so a turn hands one with the revision its call " <>
          "stands on (`Aqua.Loop.Turn.tools/4`), and what each exposes, from the same " <>
          "reading; and " <>
          "the names a proxied call never carries to its server (`host_stamped/0`), " <>
          "which no tool it hands may name. " <>
          "Boundary's exports are global, and `Sanctum` exports more than this roster to " <>
          "every boundary that lists it, so no declaration can say it."
    },
    %{
      from: ["apps/cyfr/lib/compendium/**/*.ex", "apps/cyfr/lib/compendium.ex"],
      into: "Sanctum",
      allow: ~w(
        Sanctum Sanctum.Caller Sanctum.Catalog Sanctum.Consent Sanctum.Context Sanctum.Egress
        Sanctum.Network Sanctum.Namespace Sanctum.Provisioning Sanctum.Refusals
        Sanctum.RegistryCredentials Sanctum.SharedThreads Sanctum.Shares Sanctum.SignIn
        Sanctum.Streams Sanctum.TinctureAccess Sanctum.TinctureAuth Sanctum.Webhook
      ),
      reason:
        "`Sanctum.Provisioning` is the first-need hook and the half of filling an " <>
          "athanor that is identity's: the claim it runs under and the readiness and " <>
          "failure writes on the row. `Compendium.Provisioning` owns " <>
          "the work on entries and calls down into it. OCI and registry transports " <>
          "use Sanctum.Network and Sanctum.Egress for validated outbound requests. " <>
          "A person's push tokens are sealed and read by `Sanctum.RegistryCredentials`, " <>
          "which also decides the fresh confirmation issuing another one needs. " <>
          "A registry operation a key of the person's account signs is minted and its " <>
          "answer taken by `Sanctum.SignIn` (`binding/1`, `request/3`, `answer/3`), the " <>
          "namespace a token mint names recorded by it (`record_namespace/2`), and the " <>
          "caller's standing read again by `Sanctum.Caller` (`revalidate_session/1`) " <>
          "before the answer's tokens are stored. " <>
          "A person's uninstall of an entry's last version names its webhooks " <>
          "before they confirm (`Sanctum.Webhook.for_entry/2`) and disables them " <>
          "(`Sanctum.Webhook.disable_for_entry/3`), and a tincture's shares the same way " <>
          "(`Sanctum.Shares.of_tincture/3`, `Sanctum.Shares.revoke_tincture/4`), and " <>
          "announces a share its row's delete revoked (`Sanctum.Shares.revoked_with_tincture/2`). " <>
          "`Sanctum.TinctureAuth` is a canvas activation's spend of the validation " <>
          "credential its trial ran under (`consume_validation/3`, from " <>
          "`Compendium.Canvas`), and nothing else of the frame credentials: the shell " <>
          "mints them. `Sanctum.Consent` is the preview an app's request is shown on " <>
          "(`request_preview/4`, from `Compendium.Desktop`) and the entry-facts port the " <>
          "Compendium implements (`Sanctum.Consent.Entries`). `Compendium` never names " <>
          "`Sanctum.Tenancy`. " <>
          "`Sanctum.Catalog` is the stream declarations a tincture's and a canvas's " <>
          "checks read, and " <>
          "`Sanctum.Streams` the subject an opening admits, which a canvas's acts on " <>
          "cards read their thread's cards for (`admitted_subject/3`), and " <>
          "`Sanctum.Refusals` renders a refusal's one sentence. " <>
          "A shared thread's frame reads its release from the thread's page as the " <>
          "viewer's seat reads it (`Sanctum.SharedThreads.page/3`). " <>
          "A visit's frame reads its release from the share's owner as the share admits " <>
          "the visitor now (`Sanctum.TinctureAccess.get_shared/3`, from " <>
          "`Compendium.frame_version/2`), and nothing else of `Sanctum.TinctureAccess`. " <>
          "Boundary's exports are global, and `Sanctum` exports more than this roster to " <>
          "every boundary that lists it, so no declaration can say it."
    },
    %{
      from: [
        "apps/cyfr/lib/cyfr/**/*.ex",
        "apps/cyfr/lib/opus/**/*.ex",
        "apps/cyfr/lib/opus.ex"
      ],
      into: "Sanctum",
      allow: ~w(
        Sanctum Sanctum.ApiKey Sanctum.Attach Sanctum.Authority Sanctum.CallLog
        Sanctum.Caller Sanctum.Catalog Sanctum.Cipher Sanctum.Consent Sanctum.Context Sanctum.Decisions
        Sanctum.Egress Sanctum.ExecutionStanding Sanctum.Gate Sanctum.IdentityFreshness
        Sanctum.Invitations Sanctum.Link Sanctum.Network Sanctum.Newcomer Sanctum.Policy
        Sanctum.Provisioning
        Sanctum.Proxy Sanctum.Questions Sanctum.Refusals Sanctum.RunningTasks
        Sanctum.Session Sanctum.Shares Sanctum.SharedThreads Sanctum.Streams Sanctum.Tenancy
        Sanctum.TinctureAccess Sanctum.ToolServerDigest Sanctum.Vault Sanctum.VaultReader
      ),
      reason:
        "the glue and application namespace: boot wiring, the operation table, " <>
          "admission, the invoke budget, the vault edge a run is attached with, and " <>
          "the policy record of every admission. A declared restore's commit ends what " <>
          "the link held open (`Sanctum.Link.changed_all/1`). An opening and " <>
          "`Cyfr.Instances.put_setup_token/2` write the setup token's digest to the file, " <>
          "and the boot's notice reads its state (`Sanctum.Newcomer`). The programs controller " <>
          "(`Opus.Programs`) posts to the backends service through `Sanctum.Egress` and " <>
          "checks a program's env templates from the vault's metadata " <>
          "(`Sanctum.Vault.disclosed?/2`) before it unseals any. A program's definition is a " <>
          "fresh confirmation (`Sanctum.Consent.confirm_program_definition/2`), held to the " <>
          "digest of its row (`Sanctum.ToolServerDigest.definition/1`). " <>
          "The outside tool servers (`Opus.ToolServers`) post to a connection through " <>
          "`Sanctum.Network` and `Sanctum.Egress`, check a connection's headers against the " <>
          "vault entries they name, metadata only (`Sanctum.Vault.destination_matches?/3`), " <>
          "before unsealing any (`Sanctum.VaultReader`), and are the implementation of " <>
          "the proxy port (`Sanctum.Proxy`). " <>
          "`Sanctum.Session` is the boot's sweep of the server's addresses before " <>
          "the endpoint serves (`Cyfr.Application`): the end of every session and " <>
          "certificate made at an address the server no longer has " <>
          "(`retire_elsewhere/0`); and an opening's step before it admits anyone, the " <>
          "open invitations an app's request bound revoked " <>
          "(`Sanctum.Invitations.retire_bound/1`), and the calls stored before " <>
          "typed values were kept out deleted (`Sanctum.CallLog.retire/1`). " <>
          "`Sanctum` bare is the domain's own " <>
          "entry point — `system_context/0` mints the context the server's own work " <>
          "runs under, and `build_tincture_context/2` the one a tincture frame's " <>
          "call runs under (`Opus.Tincture`). A call on the root is a reach like any other and is rostered " <>
          "like one. `Sanctum.Caller` is " <>
          "here for `drop_memo/1` alone: the identity domain announces that an " <>
          "established-caller memo is no longer good and never broadcasts, so the " <>
          "host's own watch (`Cyfr.StandingWatch`) is what carries the drop to " <>
          "every server and calls back down to make it. `Sanctum.ExecutionStanding` " <>
          "decides whether an admitted execution's grant still stands: admission, " <>
          "every host effect, the in-chain gate and the sweep ask it. " <>
          "`Sanctum.Catalog` is the composition root's load of the operation table and its " <>
          "check of every declared stream's topic, and the actions an attempt's host " <>
          "intercepts (`Opus.Assignments`); `Sanctum.Proxy` is the proxy port the root " <>
          "installs. `Sanctum.Gate` is the gate's admission entries: the admission roster " <>
          "names its heads, execution's in-chain calls pass it, and the root starts its " <>
          "supervisor. `Sanctum.Refusals` classifies and renders a refusal for execution " <>
          "and for the bridge's announcements. `Sanctum.SharedThreads` is the bridge's " <>
          "one read beside an event's metadata: what each person a shared thread's " <>
          "change names now lists of it (`listings/2`), since the thread is no " <>
          "athanor's and its event names only who to tell. " <>
          "`Sanctum.ApiKey` is the root admission's one question of the key a run is " <>
          "started with (`admit_tool/2`): a key narrowed to named tools starts no other " <>
          "root, a run's or a tincture route's, and sets no other to run later, a " <>
          "schedule's or a feed's. " <>
          "`Sanctum.Provisioning` is the run gate's readiness question: `Opus.run_root/4` " <>
          "asks whether the athanor is filled before it admits a run, as a turn does, " <>
          "and the fill is asked for when it is not. The settings roster reads the " <>
          "mint rate's bounds there (`mint_per_hour_range/0`), the one definition its " <>
          "validator and the mint's own check share. " <>
          "`Sanctum.RunningTasks` is where `program.wait`'s handler (`Opus.Programs`) " <>
          "says it waits, past its own checks, so the gate answers the wait early only " <>
          "then (`waiting/0`). " <>
          "`Sanctum.Questions` decides a reagent's ask and its wait for the host's side " <>
          "of the call (`Opus.Host.Question`: `find/4`, `ask/4`, `wait/4`), which checks " <>
          "the attempt is live and paces the asks, hears the questions a write that " <>
          "ended a run closed (`ended/3`, from `Opus.Record`), and says whether a run of " <>
          "a root waited on its person to the end (`root_waited?/3`, from " <>
          "`Opus.Attempt`'s count of kills), and offers the keys that fit a line a " <>
          "schedule's runs would ask and says what stands for it (`offered_entries/3`, " <>
          "`standing/4`, `Opus.Schedules.Asks`). " <>
          "`Sanctum.Network` is `Opus.Host.Egress`'s one resolution of a guest's " <>
          "outbound host, which it pins under the attempt's authority. " <>
          "`Sanctum.TinctureAccess` is that invocation's reread of the tincture it " <>
          "roots at: its private-access policy. " <>
          "`Sanctum.IdentityFreshness` is `Cyfr.RetentionScheduler`'s periodic sweep of " <>
          "the account heads a sign-in read for no one here (`sweep/1`), which names no " <>
          "store. " <>
          "`Sanctum.Shares` is " <>
          "`Cyfr.RetentionScheduler`'s periodic sweep of share usage days (`sweep_usage/0`), " <>
          "which names no share and no person; and an opening's announcement of " <>
          "the shares a declared restore revoked, from what its transition answered " <>
          "(`announce_each/3`). " <>
          "`Sanctum.Decisions` is `Cyfr.RetentionScheduler`'s purge of the host's own " <>
          "decisions, the rows without a tenant, under the platform's system actor " <>
          "(`purge_global/2`), which reaches no athanor's row, and the decision an entry " <>
          "that decides on its own records: a schedule's fire and an in-chain child " <>
          "refused before the gate (`open/2,3`, `close/3`, `refused/3`). " <>
          "`Sanctum.Attach` is `Opus.Host.AttachedFetch`'s one resolution of the value " <>
          "an attached request carries (`check/4`, `attach/5`): the vault decides, and " <>
          "the control plane attaches and performs. " <>
          "`Sanctum.Questions` is attention's refresh of the person's open questions " <>
          "(`waiting/1`, from `Cyfr.Providers.Attention`), as " <>
          "`Sanctum.Consent.waiting_confirmations/1` is of their confirmations. " <>
          "Boundary's exports are global, and `Sanctum` exports more than this roster to " <>
          "every boundary that lists it, so no declaration can say it."
    },
    %{
      from: ["apps/cyfr/lib/emissary/**/*.ex", "apps/cyfr/lib/emissary.ex"],
      into: "Sanctum",
      depth: 3,
      allow: ~w(
        Sanctum Sanctum.Caller Sanctum.Catalog
        Sanctum.Catalog.NotLoadedError Sanctum.ClientIp Sanctum.Consent
        Sanctum.Context Sanctum.Decisions Sanctum.DeviceCerts
        Sanctum.DeviceUnlock Sanctum.Gate Sanctum.Link
        Sanctum.Refusals Sanctum.Resources
        Sanctum.RunningTasks
        Sanctum.TinctureAuth Sanctum.Unauthorized
        Sanctum.UnauthorizedError Sanctum.Vault.OAuthGrant
        Sanctum.Visibility Sanctum.Webhook
      ),
      reason:
        "the auth fabric's own entry point, where a wide roster is the entry point doing " <>
          "its job. The MCP transport carries tenancy, and the MCP " <>
          "controller answers a `Sanctum.UnauthorizedError` raised in the request " <>
          "process as a JSON-RPC refusal. The HTTP adapters read the bearer token, " <>
          "the caller and the session, the tincture credentials and access policy, the " <>
          "vault's OAuth grant and a webhook's row. A device's hello and " <>
          "its admission are `Sanctum.DeviceUnlock`'s, and the device channel checks each " <>
          "certificate and proof through `Sanctum.DeviceCerts` and slides, and at its end " <>
          "retires, the sessions its unlocks reserved and holds its device's storage report " <>
          "through `Sanctum.DeviceUnlock`; through the tunnel it takes a connect or a " <>
          "renewal only from a peer that stands on the link's roster " <>
          "(`Sanctum.Link.reach/2`), a joining one saying hello alone, and gives its " <>
          "joining seat and its key's place back once its device is admitted " <>
          "(`admitted/2`). " <>
          "`Sanctum.Gate` is the gate every MCP and HTTP call the adapters make passes. " <>
          "`Sanctum.Catalog` is the table the adapters serve: `tools/list` and a call's " <>
          "tool definition, the stream declarations the tincture data routes read, and " <>
          "the readiness probe's check that the table is written; the probe answers the " <>
          "table's refusal to be read before boot (`Sanctum.Catalog.NotLoadedError`) as " <>
          "not written. `Sanctum.Resources` is the resource index `resources/list` and " <>
          "`resources/read` serve and the probe checks, and `Sanctum.Visibility` narrows " <>
          "`tools/list` to its caller. `Sanctum.Decisions` is the decision an entry that " <>
          "decides on its own records: a webhook's delivery and its outcome, and a " <>
          "refusal the router or the device channel makes before the gate. " <>
          "`Sanctum.RunningTasks` cancels the calls a request whose caller went away still " <>
          "runs. `Sanctum.Refusals` is the gate's refusal classification and renderer the adapters " <>
          "answer a refusal with. " <>
          "Boundary's exports are global, and `Sanctum` exports more than this roster to " <>
          "every boundary that lists it, so no declaration can say it."
    },
    %{
      from: ["apps/cyfr/lib/prism/**/*.ex", "apps/cyfr/lib/prism.ex"],
      into: "Sanctum",
      allow:
        ~w(Sanctum.Context Sanctum.Decisions Sanctum.Streams Sanctum.Tenancy Sanctum.TinctureAuth),
      reason:
        "console domain code: the tenancy carrier. The tray's messages arrive on " <>
          "`Cyfr.Bus` as its own structs, so the console names none of the identity " <>
          "domain's announcement vocabulary. The shell's frames (`Prism.Frames`) mint, " <>
          "suspend, resume and revoke each frame credential through " <>
          "`Sanctum.TinctureAuth`, and a canvas's validation " <>
          "(`Prism.CanvasValidation`) mints its validation credential there " <>
          "(`mint_validation_credential/4`). `Sanctum.Streams` says which of a canvas's " <>
          "streams a shared thread admits (`shared_thread_reads?/1`), and nothing else. " <>
          "`Sanctum.Decisions` is the row each frame the shell opens, or cannot open, " <>
          "leaves in the person's Activities (`open/3`, `close/3`, `refused/3`). " <>
          "Boundary's exports are global, and `Sanctum` exports more than this roster to " <>
          "every boundary that lists it, so no declaration can say it."
    },
    %{
      from: [
        "apps/cyfr/lib/prism_web/**/*.ex",
        "apps/cyfr/lib/prism_web.ex",
        "apps/cyfr/lib/cyfr_web/**/*.ex",
        "apps/cyfr/lib/cyfr_web.ex"
      ],
      into: "Sanctum",
      allow: ~w(
        Sanctum Sanctum.ApiKey Sanctum.BearerToken Sanctum.Caller
        Sanctum.Catalog Sanctum.ClientIp
        Sanctum.Context Sanctum.Decisions
        Sanctum.DeviceUnlock Sanctum.Door Sanctum.Gate Sanctum.Handle
        Sanctum.Invitations Sanctum.Link
        Sanctum.Newcomer Sanctum.Pairing Sanctum.PolicyLog
        Sanctum.Refusals Sanctum.CallLog Sanctum.Session
        Sanctum.Shares Sanctum.SharedThreads Sanctum.SignIn
        Sanctum.Tenancy Sanctum.TinctureAccess Sanctum.TinctureAuth Sanctum.Webhook
      ),
      reason:
        "the console, its browser sign-in (`PrismWeb.LoginLive`, which mints a request " <>
          "and takes its answer into a session, `Sanctum.SignIn`), its context guard " <>
          "(`CyfrWeb.ContextGuard`, which names " <>
          "`Sanctum.Caller` and `Sanctum.Context` alone) and the web tier's shared " <>
          "ingress plugs (`CyfrWeb.Plugs.*`), which are the auth fabric's own " <>
          "ingress — a wide roster is the entry point doing its job. " <>
          "`Sanctum.Link` is the tunnel listener's decision of each peer's reach, its " <>
          "control channel (`CyfrWeb.Ingress.LinkControl`), and the link and a pasted " <>
          "request the console shows and reads. " <>
          "`Sanctum.Door` is the sign-in page's one refusal sentence (`refusal_message/0`) " <>
          "and whether only an invitation lets a newcomer in (`invitation_only?/1`), " <>
          "which it says and decides nothing by. " <>
          "`Sanctum` bare is the address of the listener a request came in by " <>
          "(`address/1`): the one origin the ingress lets a socket's request carry " <>
          "(`CyfrWeb.Ingress`) and the API origin check allows beside its extras " <>
          "(`CyfrWeb.Plugs.ApiOrigin`). " <>
          "`Sanctum.SharedThreads` is the shared-thread download's seat check and read " <>
          "(`PrismWeb.SharedAttachmentController`, `attachment/4`), the " <>
          "files page's read of the people a person shares a thread with " <>
          "(`people_in_threads_with/1`), and the pane's per-file bound (`limits/0`); every " <>
          "change of a thread goes through the `shared_thread` tool. " <>
          "`Sanctum.TinctureAccess` is the shell's read of a visit as the person may " <>
          "make it now (`get_shared/3` at `:active`, `PrismWeb.ShellLive`), at a visit's " <>
          "address, and `Sanctum.Shares` the shell's list of " <>
          "the tinctures shared with the person (`offered/1`), its read of a card's " <>
          "visit link with the person's seat in the card's thread (`visit_in/3`) and " <>
          "the sharing sheet's chats by the names a share's card gives them (`chats/1`); " <>
          "each reads and grants " <>
          "nothing more: the visit's frame is minted by `Prism.Frames`. " <>
          "`Sanctum.Pairing` is the system layer's reading of the action table and of " <>
          "whether this client has a person behind it who can confirm, which hides a " <>
          "control and never decides: the operation a confirmation dispatches decides; " <>
          "and its read of the person's checklist after a declared restore " <>
          "(`restore_checklist/1`), what it lists for them to re-enable and rotate; each " <>
          "re-enable it offers is an operation, decided there; and an administrator's " <>
          "putting away its word that a restore let people in again " <>
          "(`put_away_people/2`), their own preference, which grants nothing. " <>
          "`Sanctum.DeviceUnlock` is a protected device's unlock page: the ticket its " <>
          "shell's channel was answered, spent once, at its own listener, for the " <>
          "session (`redeem/2`), which " <>
          "decides in the issuance transaction. " <>
          "`Sanctum.Newcomer` is the setup page's read of whether the setup link's token " <>
          "opens setup now (`setup_open/2`), before it offers anything. " <>
          "`Sanctum.SignIn` is the sign-in, setup and invitation pages' request, bound to " <>
          "the browser, holding the setup token's digest or an invitation's hash (`request/2,3`), " <>
          "and the sign-in page's answer to it (`answer/3`, with the browser's user agent " <>
          "the session records in words), which decides for itself and " <>
          "admits or signs in only under the door, the setup token or the invitation. " <>
          "`Sanctum.Invitations` is the invitation page's read of who invited and to which " <>
          "athanor, or that the code admits no one (`lookup/2`), which grants nothing, " <>
          "the hash it keeps (`code_hash/1`), and, for somebody already in, the chat " <>
          "the code names (`thread_of/2`), which opens only where they sit. " <>
          "In the console, `Sanctum.ClientIp` is `PrismWeb.AuthHelpers.socket_client_ip/1`: " <>
          "the `/live` socket is handled by the endpoint BEFORE the router, so " <>
          "it passes no rate-limit plug, which makes the console the only per-address " <>
          "bound on the anonymous sign-in requests it mints; and the guard's read of " <>
          "the listener a page came in by (`CyfrWeb.ContextGuard.entry/1`). " <>
          "`Sanctum.Gate` is the gate the console's and the web tier's calls pass. " <>
          "`Sanctum.Handle` is the threads panel's question whether an account holds the " <>
          "handle typed into a new group (`identifier/2`), asked before the group is made, " <>
          "which grants nothing: the add that follows decides. " <>
          "`Sanctum.Catalog` is the stream ingress's read of a stream's declaration " <>
          "(`CyfrWeb.SSE`) and the Aqua page's read of the table's declarations and of " <>
          "what a chain reaches. `Sanctum.Refusals` classifies and renders a refusal " <>
          "for the console's pages and the web tier's answers. " <>
          "`Sanctum.Decisions`, `Sanctum.CallLog` and `Sanctum.PolicyLog` are the " <>
          "activity page's reads of the decision record, the call log and the policy " <>
          "log under its fresh context (`PrismWeb.ActivitiesLive`): security rows, read " <>
          "only through Sanctum. " <>
          "`Sanctum.Decisions` is also the decision the identity plug and the console's " <>
          "guard record for a refusal they make before the gate. " <>
          "Boundary's exports are global, and `Sanctum` exports more than this roster to " <>
          "every boundary that lists it, so no declaration can say it."
    },
    %{
      from: ["apps/cyfr/lib/compendium/**/*.ex", "apps/cyfr/lib/compendium.ex"],
      into: "Sanctum.Consent",
      depth: 3,
      allow: ~w(Sanctum.Consent Sanctum.Consent.Entries),
      reason:
        "the Compendium names two things of consent: `Sanctum.Consent.Entries`, the " <>
          "entry-facts port it implements, and `Sanctum.Consent` itself, the preview an " <>
          "app's request is shown on (`request_preview/4`). " <>
          "`Sanctum.Consent` is no boundary of its own, and `Sanctum`'s exports, which are " <>
          "global, name more of it than this roster, so no declaration can say it."
    },

    # --- what the layers below name of the layers above ---
    %{
      from: ["apps/sanctum/lib/**/*.ex", "apps/arca/lib/**/*.ex"],
      into: "Phoenix.PubSub",
      allow: [],
      reason:
        "a foundation below the host emits `:telemetry` and never broadcasts: the host's " <>
          "bridge (`Cyfr.TelemetryBridge`) is the one place an announcement becomes a " <>
          "bus message, after the fact it announces committed. " <>
          "No boundary declares `Phoenix.PubSub`, neither foundation's `check: apps` lists " <>
          "its application, and Sanctum's build carries it, so no compiler refuses the reach."
    },
    %{
      from: ["apps/sanctum/lib/**/*.ex", "apps/arca/lib/**/*.ex"],
      into: "Cyfr.PubSub",
      allow: [],
      reason:
        "the PubSub server's name is the host's: only `Cyfr.Application` starts it and " <>
          "only `Cyfr.Bus` publishes on it. " <>
          "`Cyfr.PubSub` is a process name, not a module, and a foundation's build does not " <>
          "see the host's boundaries, so no compiler sees the reach."
    },
    %{
      from: ["apps/sanctum/lib/**/*.ex", "apps/arca/lib/**/*.ex"],
      into: "Cyfr.Bus",
      allow: [],
      reason:
        "the topics, their payloads and their tenant checks are the host's bus; a " <>
          "foundation below it names none of them and keeps no topic vocabulary. " <>
          "A foundation's build does not see the host's boundaries: its pruned code path " <>
          "makes a call an undefined-module warning that names no boundary, and a bare name " <>
          "compiles."
    },
    %{
      from: ["apps/arca/lib/**/*.ex"],
      into: "Compendium",
      allow: [],
      reason:
        "the overlay's locators are wired through `Arca.Storage.UnitLocator` so the " <>
          "storage layer does not compile against the Compendium; the closed " <>
          "`source` roster it enforces on write is `Prima.EntrySource`. " <>
          "A foundation's build does not see the host's boundaries: its pruned code path " <>
          "makes a call an undefined-module warning that names no boundary, and a bare name " <>
          "compiles."
    },
    %{
      from: ["apps/cyfr/lib/aqua/**/*.ex", "apps/cyfr/lib/aqua.ex"],
      into: "Opus",
      allow: ~w(Opus Opus.Brain Opus.Browser Opus.Packs),
      reason:
        "the assistant runs what it runs through the execution domain's root facade " <>
          "alone: a turn's runs root there, each under its own grant, and are cancelled " <>
          "and settled there, and a turn reads the root authority a brain's run stands " <>
          "on there (`Opus.authority_for/3`); nothing of " <>
          "admission, dispatch or the attempt's rows is the assistant's to name. " <>
          "Its packs implement the port a program session mounts them through " <>
          "(`Opus.Packs`). " <>
          "Its browser tool acts through Aqua's browser's holder (`Opus.Browser`), which " <>
          "proves the caller and holds the person's browser session, and stops it when " <>
          "the person's browser setting goes off. " <>
          "A program used as a brain is a session its holder (`Opus.Brain`) keeps, which " <>
          "Aqua's program harness (`Aqua.Harness.Program`) opens, writes and reads, each write " <>
          "checked " <>
          "there against the work it is bound to; a thread's deletion closes at once the " <>
          "holders of the program sessions it owed their removal (`Opus.Brain.forgotten/3`). " <>
          "Boundary's exports are global, and `Opus` exports `Brain`, `Browser`, `Host.Children`, " <>
          "`Keys`, `Packs`, `Programs`, `Programs.Definition`, `Programs.Session`, " <>
          "`Programs.Words`, `Schedules.Scheduler`, `Supervisor` and `ToolServers.Proxy` " <>
          "beside its " <>
          "root to every boundary that lists it, so no declaration can say it."
    },
    %{
      from: ["apps/cyfr/lib/aqua/**/*.ex", "apps/cyfr/lib/aqua.ex"],
      into: "Compendium",
      allow: ~w(Compendium Compendium.ProjectionReconciler),
      reason:
        "the assistant reads the athanor's entries and its brains through the " <>
          "Compendium's root facade alone, and the agent-reference and version " <>
          "vocabularies it reads are Prima's. Its files are its own (`Aqua.Files`), and " <>
          "its agent index is a projection of its `aqua/` root that the Compendium's " <>
          "reconciler keeps (`Compendium.ProjectionReconciler`): the index implements " <>
          "the reconciler's behaviour, passes its barrier and starts its process, and " <>
          "the Compendium names nothing of Aqua's. " <>
          "Boundary's exports are global, and `Compendium` exports its path, " <>
          "`ConsentFacts`, `ProjectionReconciler`, `Providers.Entry` and `Supervisor` " <>
          "beside its root to every boundary that lists it, so no declaration can say it."
    },
    %{
      from: ["apps/cyfr/lib/compendium/**/*.ex", "apps/cyfr/lib/compendium.ex"],
      into: "Aqua",
      allow: [],
      reason:
        "Aqua's files and operations are Aqua's: the Compendium names nothing of the " <>
          "assistant. The agent index hands itself to the reconciler as a projection " <>
          "(`Compendium.ProjectionReconciler`), and the seed and its boot re-sync are " <>
          "Aqua's own. The Compendium's boundary does not list `Aqua`, so Boundary " <>
          "refuses a call into it, but not a module named as a value: a projection, a " <>
          "child spec or a provider named as data."
    },
    %{
      from: ["apps/cyfr/lib/opus/**/*.ex", "apps/cyfr/lib/opus.ex"],
      into: "Compendium",
      allow: ~w(Compendium),
      reason:
        "execution resolves, inspects and activates what it runs through the " <>
          "Compendium's root facade alone: the reference, the manifest, the activation graph " <>
          "and an artifact's bytes are entry facts Compendium answers, and the " <>
          "source and agent-reference vocabularies it reads are Prima's. " <>
          "Boundary's exports are global, and `Compendium` exports its path, " <>
          "`ConsentFacts`, `ProjectionReconciler`, `Providers.Entry` and `Supervisor` " <>
          "beside its root to every boundary that lists it, so no declaration can say it."
    },
    %{
      from: [
        "apps/cyfr/lib/emissary/**/*.ex",
        "apps/cyfr/lib/emissary.ex"
      ],
      into: "Aqua",
      allow: [],
      reason:
        "Emissary reaches the assistant only as operations through the gate " <>
          "(the `aqua` and thread tools); it names no function of the domain. " <>
          "Boundary traces a quote only where it expands, and `Emissary.Router.routes/0` " <>
          "expands in the composition router, whose deps admit `Aqua`: only this row reads " <>
          "the quoted names."
    },
    %{
      from: [
        "apps/cyfr/lib/emissary/**/*.ex",
        "apps/cyfr/lib/emissary.ex"
      ],
      into: "Opus",
      allow: ~w(Opus),
      reason:
        "Emissary follows executions, serves webhooks, reports health and reads an " <>
          "athanor's feeds for a canvas's validation answers (`Opus.feeds/1`) through " <>
          "the execution domain's root facade, and names nothing else of it: the outside " <>
          "tool servers are Opus's (`Opus.ToolServers`), reached as operations through " <>
          "the gate. " <>
          "Boundary's exports are global, and `Opus` exports `Brain`, `Browser`, `Host.Children`, " <>
          "`Keys`, `Packs`, `Programs`, `Programs.Definition`, `Programs.Session`, " <>
          "`Programs.Words`, `Schedules.Scheduler`, `Supervisor` and `ToolServers.Proxy` " <>
          "beside its " <>
          "root to every boundary that lists it, so no declaration can say it."
    },
    %{
      from: [
        "apps/cyfr/lib/prism/**/*.ex",
        "apps/cyfr/lib/prism.ex",
        "apps/cyfr/lib/prism_web/**/*.ex",
        "apps/cyfr/lib/prism_web.ex"
      ],
      into: "Opus",
      allow: ~w(Opus Opus.Browser Opus.Programs),
      reason:
        "the console reads executions, invokes tinctures, checks the executor and reads " <>
          "who used what memory (`Opus.memory/2`) through the execution domain's root " <>
          "facade under the caller's context, and " <>
          "shows the person's program terminals through the programs controller's facade " <>
          "(`Opus.Programs.attach/2`, `taken/3`, `detach/2`, `input/3`, `resize/4`, `keep/3`, " <>
          "`close/2`, `running/1`) under the person's own context, prefills the program " <>
          "form with Aqua's browser's definition (`Opus.Programs.Definition.browser/0`), " <>
          "shows the person's browser windows in the workspace's browser view through the " <>
          "browser's facade (`Opus.Browser.windows/3`, `say/2`, `say/4`, `unwatch/1`, " <>
          "and the `{Opus.Browser, watch, event}` messages it sends), and names none of " <>
          "their internals. " <>
          "Boundary's exports are global, and `Opus` exports `Brain`, `Browser`, `Host.Children`, " <>
          "`Keys`, `Packs`, `Programs`, `Programs.Definition`, `Programs.Session`, " <>
          "`Programs.Words`, `Schedules.Scheduler`, `Supervisor` and `ToolServers.Proxy` " <>
          "beside its " <>
          "root to every boundary that lists it, so no declaration can say it."
    },
    %{
      from: [
        "apps/cyfr/lib/emissary/**/*.ex",
        "apps/cyfr/lib/emissary.ex"
      ],
      into: "Compendium",
      allow: ~w(Compendium),
      reason:
        "Emissary reaches the Compendium's root facade alone: tinctures' files " <>
          "and data routes are its adapters, and they read a tincture's entry and " <>
          "declaration, what it invokes, the version an asset credential names, the " <>
          "served types, a document's policy and sandbox and a canvas page's policy " <>
          "through it (`Compendium.tincture_asset_rules/0`, " <>
          "`Compendium.inspect_entry/2`, `Compendium.tincture_frame_policy/2`, " <>
          "`Compendium.tincture_canvas_page_csp/1`). Every entry operation MCP serves " <>
          "is a gate operation, reached through the operation table. " <>
          "Boundary's exports are global, and `Compendium` exports its path, " <>
          "`ConsentFacts`, `ProjectionReconciler`, `Providers.Entry` and `Supervisor` " <>
          "beside its root to every boundary that lists it, so no declaration can say it."
    },
    %{
      from: [
        "apps/cyfr/lib/prism/**/*.ex",
        "apps/cyfr/lib/prism.ex",
        "apps/cyfr/lib/prism_web/**/*.ex",
        "apps/cyfr/lib/prism_web.ex"
      ],
      into: "Aqua",
      allow: ~w(Aqua),
      reason:
        "the console reads threads, attachments, notes, the virtual-tool " <>
          "catalogue and the reply stream through the assistant's root facade, and " <>
          "follows a thread on `Cyfr.Bus`. Boundary's exports are global, and `Aqua` " <>
          "exports `Supervisor` and `Text` beside its root to every boundary that " <>
          "lists it, so no declaration can say it."
    },
    %{
      from: [
        "apps/cyfr/lib/prism/**/*.ex",
        "apps/cyfr/lib/prism.ex",
        "apps/cyfr/lib/prism_web/**/*.ex",
        "apps/cyfr/lib/prism_web.ex"
      ],
      into: "Compendium",
      allow: ~w(Compendium),
      reason:
        "the console reads entries, agents, path grammars, the projection epoch " <>
          "and the registry's legal pages through the Compendium's root facade, " <>
          "and the sign-in page completes a registry request a passkey signed there " <>
          "(`Compendium.complete_registry/2`), whose request was minted through the " <>
          "gate; a " <>
          "registry refusal reaches it as a `%Prima.Refusal{}`; " <>
          "the publisher and version vocabularies it reads are Prima's. " <>
          "Boundary's exports are global, and `Compendium` exports its path, " <>
          "`ConsentFacts`, `ProjectionReconciler`, `Providers.Entry` and `Supervisor` " <>
          "beside its root to every boundary that lists it, so no declaration can say it."
    },
    %{
      from: [
        "apps/cyfr/lib/cyfr/**/*.ex",
        "apps/cyfr/lib/cyfr_web/**/*.ex",
        "apps/cyfr/lib/cyfr_web.ex"
      ],
      except: ["apps/cyfr/lib/cyfr/application.ex"],
      into: "Aqua",
      allow: [],
      reason:
        "the host names no domain: the bus, telemetry, runtime configuration and the " <>
          "web tier's glue sit below the domains, which reach them downward. The " <>
          "composition root (`Cyfr.Application`) names what it starts, and is " <>
          "excepted. " <>
          "The composition router and the endpoint this row reads are boundaries whose deps " <>
          "admit `Aqua`, and the shared tier's router macros expand in the first, so the " <>
          "compiler admits what this row refuses."
    },
    %{
      from: [
        "apps/cyfr/lib/cyfr/**/*.ex",
        "apps/cyfr/lib/cyfr_web/**/*.ex",
        "apps/cyfr/lib/cyfr_web.ex"
      ],
      except: ["apps/cyfr/lib/cyfr/application.ex"],
      into: "Compendium",
      allow: [],
      reason:
        "the host names nothing of the Compendium: the seed offer " <>
          "(`Cyfr.SeedOffer`) runs the work the composition root hands it " <>
          "(`Compendium.sync_seeds/1`), and the composition root is excepted. " <>
          "The composition router and the endpoint this row reads are boundaries whose deps " <>
          "admit `Compendium`, and the shared tier's router macros expand in the first, so " <>
          "the compiler admits what this row refuses."
    },
    %{
      from: [
        "apps/cyfr/lib/cyfr/**/*.ex",
        "apps/cyfr/lib/cyfr_web/**/*.ex",
        "apps/cyfr/lib/cyfr_web.ex"
      ],
      except: ["apps/cyfr/lib/cyfr/application.ex"],
      into: "Opus",
      allow: [],
      reason:
        "the host names nothing of execution: the server slot, the bus and the web " <>
          "tier's glue sit below it. The composition root (`Cyfr.Application`) starts " <>
          "execution's trees, and is excepted. " <>
          "The composition router and the endpoint this row reads are boundaries whose deps " <>
          "admit `Opus`, and the shared tier's router macros expand in the first, so " <>
          "the compiler admits what this row refuses."
    },
    %{
      from: [
        "apps/cyfr/lib/cyfr/**/*.ex",
        "apps/cyfr/lib/cyfr_web/**/*.ex",
        "apps/cyfr/lib/cyfr_web.ex"
      ],
      except: [
        "apps/cyfr/lib/cyfr/application.ex",
        "apps/cyfr/lib/cyfr_web/router.ex",
        "apps/cyfr/lib/cyfr_web/endpoint.ex"
      ],
      into: "Emissary",
      allow: [],
      reason:
        "the host names nothing of the MCP surface: a surface sits above it and is " <>
          "wired only by the composition root (`Cyfr.Application`), which installs " <>
          "its participants and its web layer's and starts the task supervisors its " <>
          "inbound `/mcp` calls and webhook deliveries run on, and is excepted. " <>
          "The composition router (`CyfrWeb.Router`, which invokes `Emissary.Router`) " <>
          "and the endpoint (`CyfrWeb.Endpoint`, whose parser wrapper answers `/mcp` " <>
          "in `Emissary.Web.MCPError`) are composition boundaries beside it, and are " <>
          "excepted too. " <>
          "Boundary traces a quote only where it expands, and `use CyfrWeb, :router` and " <>
          "`CyfrWeb.Pipelines`' macros expand in the composition router, whose deps admit " <>
          "`Emissary`: only this row reads the quoted names."
    },
    %{
      from: ["apps/cyfr/lib/compendium/**/*.ex"],
      except: [
        "apps/cyfr/lib/compendium/tincture/rules.ex",
        "apps/cyfr/lib/compendium/tincture_validator.ex"
      ],
      into: "Compendium.Tincture",
      depth: 3,
      only: ["Compendium.Tincture.Rules"],
      allow: [],
      reason:
        "the tincture frame's rules — served types, capabilities, the sandbox and " <>
          "allow map, the CSP, templates, the lockfile rule and the declaration grammar " <>
          "— are read by the publish check (`Compendium.TinctureValidator`) and by the " <>
          "root facade (`apps/cyfr/lib/compendium.ex`, outside this row's tree), and by " <>
          "nothing else of the domain, so no sandbox token or CSP directive is spelled " <>
          "twice. Every tree outside the domain is already held to the root facade by the " <>
          "rows above. Boundary checks between boundaries, and a module inside one is " <>
          "every other module's neighbour, so no declaration can say it."
    },
    %{
      from: ["apps/sanctum/lib/**/*.ex"],
      into: "Compendium",
      allow: [],
      reason:
        "everything identity reads about an entry comes through the " <>
          "`Sanctum.Consent.Entries` port, and the one question a sign-in asks the " <>
          "registry, the account's name, is Sanctum's own request (`Sanctum.Handle`). " <>
          "A foundation's build does not see the host's boundaries: its pruned code path " <>
          "makes a call an undefined-module warning that names no boundary, and a bare name " <>
          "compiles."
    },

    # --- the console and the web layer ---
    %{
      from: [
        "apps/cyfr/lib/prism/**/*.ex",
        "apps/cyfr/lib/prism.ex",
        "apps/cyfr/lib/prism_web/**/*.ex",
        "apps/cyfr/lib/prism_web.ex"
      ],
      into: "CyfrWeb",
      depth: 3,
      allow: ~w(
        CyfrWeb CyfrWeb.ContextGuard CyfrWeb.Endpoint CyfrWeb.Ingress CyfrWeb.MinimalPage
        CyfrWeb.Pipelines CyfrWeb.Plugs.ApiSecurityHeaders CyfrWeb.Plugs.AuthRateLimit
        CyfrWeb.Plugs.CallIdentity CyfrWeb.Plugs.FrameRequest
        CyfrWeb.Router CyfrWeb.SessionCookie CyfrWeb.SignInResponse CyfrWeb.TypedSecrets
      ),
      reason:
        "the console reads the host's shared web tier and the composition triple its " <>
          "verified routes need, and never another adapter. Browser sign-in answers its " <>
          "refusals on the no-session page (`CyfrWeb.MinimalPage`), records each as the " <>
          "request's refused decision under the identity its pipeline mints, as every " <>
          "admission entry does (`CyfrWeb.Plugs.CallIdentity`). A route before " <>
          "authentication names the CYFR the ingress admitted it to " <>
          "(`CyfrWeb.Ingress.instance!/1`), and a reader of the session cookie takes its " <>
          "token only for that CYFR (`CyfrWeb.SessionCookie`). A page opens there the secret its " <>
          "own socket took out of a form's event (`CyfrWeb.TypedSecrets`). " <>
          "`PrismWeb.verified_routes/0` " <>
          "names the endpoint and the router beside `CyfrWeb.static_paths/0`, because " <>
          "that is the triple `use Phoenix.VerifiedRoutes` takes, and `Prism.Router` " <>
          "declares its pipelines from the shared browser definition and plugs. " <>
          "Boundary's exports are global, and `CyfrWeb` exports more of the shared tier than " <>
          "this roster to every surface that lists it, so no declaration can say it."
    },
    %{
      from: [
        "apps/cyfr/lib/prism/**/*.ex",
        "apps/cyfr/lib/prism.ex",
        "apps/cyfr/lib/prism_web/**/*.ex",
        "apps/cyfr/lib/prism_web.ex"
      ],
      into: "Emissary",
      allow: [],
      reason:
        "an adapter names no other surface: the console and Emissary's adapters meet " <>
          "only below them, in the host's shared web tier and the domains. " <>
          "Boundary traces a quote only where it expands, and `Prism.Router.routes/0` expands " <>
          "in the composition router, whose deps admit `Emissary`: only this row reads the " <>
          "quoted names."
    },
    %{
      from: [
        "apps/prima/lib/**/*.ex",
        "apps/arca/lib/**/*.ex",
        "apps/cyfr/lib/compendium/**/*.ex",
        "apps/cyfr/lib/compendium.ex",
        "apps/sanctum/lib/**/*.ex",
        "apps/cyfr/lib/aqua/**/*.ex",
        "apps/cyfr/lib/aqua.ex"
      ],
      into: "Prism",
      allow: [],
      reason:
        "an engine does not depend on a user interface. A shared primitive both the " <>
          "engine and the console need lives in Prima, as `Prima.UUID7` does, or in " <>
          "the host's glue, as `Cyfr.Bus` does. " <>
          "Prima runs no Boundary compiler, and a foundation's build does not " <>
          "see the host's boundaries: a call is an undefined-module warning that names none, " <>
          "and a bare name compiles."
    },
    %{
      from: [
        "apps/prima/lib/**/*.ex",
        "apps/arca/lib/**/*.ex",
        "apps/cyfr/lib/compendium/**/*.ex",
        "apps/cyfr/lib/compendium.ex",
        "apps/sanctum/lib/**/*.ex",
        "apps/cyfr/lib/aqua/**/*.ex",
        "apps/cyfr/lib/aqua.ex"
      ],
      into: "PrismWeb",
      allow: [],
      reason:
        "the console is two namespaces and an engine may name neither: `Prism` is " <>
          "its domain and `PrismWeb` its LiveViews, layouts and hooks. " <>
          "Prima runs no Boundary compiler, and a foundation's build does not " <>
          "see the host's boundaries: a call is an undefined-module warning that names none, " <>
          "and a bare name compiles."
    },
    %{
      from: [
        "apps/prima/lib/**/*.ex",
        "apps/arca/lib/**/*.ex",
        "apps/sanctum/lib/**/*.ex",
        "apps/cyfr/lib/compendium/**/*.ex",
        "apps/cyfr/lib/compendium.ex",
        "apps/cyfr/lib/aqua/**/*.ex",
        "apps/cyfr/lib/aqua.ex"
      ],
      into: "CyfrWeb",
      allow: [],
      reason:
        "`CyfrWeb` is the web tier's own: the context guard, the plugs and the " <>
          "renderers the surfaces' adapters turn a domain's answer into an HTTP " <>
          "response with. A domain hands a " <>
          "surface plain data and a typed refusal and never names the adapter " <>
          "that renders it. " <>
          "Prima runs no Boundary compiler, and a foundation's build does not " <>
          "see the host's boundaries: a call is an undefined-module warning that names none, " <>
          "and a bare name compiles."
    },
    %{
      from: ["apps/cyfr/lib/emissary/**/*.ex", "apps/cyfr/lib/emissary.ex"],
      into: "PrismWeb",
      allow: [],
      reason:
        "an adapter names no other surface: Emissary's adapters and the console meet " <>
          "only below them, in the host's shared web tier and the domains. The OAuth " <>
          "grant callback renders its own no-session page (`CyfrWeb.MinimalPage`) and " <>
          "the API's sign-out drops the cookie session through the shared sign-in " <>
          "response, so neither names the console's browser sign-in. " <>
          "Boundary traces a quote only where it expands, and `Emissary.Router.routes/0` " <>
          "expands in the composition router, whose deps admit `PrismWeb`: only this row " <>
          "reads the quoted names."
    },
    %{
      from: ["apps/cyfr/lib/emissary/**/*.ex", "apps/cyfr/lib/emissary.ex"],
      into: "CyfrWeb",
      depth: 3,
      allow: ~w(
        CyfrWeb.ApiError CyfrWeb.ContextGuard CyfrWeb.ErrorRenderer CyfrWeb.Ingress
        CyfrWeb.LiveInstances CyfrWeb.MinimalPage CyfrWeb.Plugs.ApiSecurityHeaders CyfrWeb.Plugs.AuthRateLimit
        CyfrWeb.Plugs.Authenticate CyfrWeb.Plugs.CORS CyfrWeb.Plugs.CallIdentity
        CyfrWeb.Plugs.FrameRequest CyfrWeb.Plugs.ApiOrigin CyfrWeb.Plugs.ApiRateLimit
        CyfrWeb.Plugs.ParserErrors CyfrWeb.Plugs.RawBodyReader
        CyfrWeb.Plugs.ScrubTinctureCredentials CyfrWeb.Plugs.TinctureRateLimit
        CyfrWeb.Plugs.VerifyWebhookSignature CyfrWeb.Plugs.WebhookIdempotency
        CyfrWeb.Plugs.WebhookRateLimit CyfrWeb.SSE CyfrWeb.SSE.Registry
      ),
      reason:
        "Emissary's adapters read the host's shared web tier and never its root router, " <>
          "its endpoint or another adapter: the HTTP API renders its refusals " <>
          "(`CyfrWeb.ApiError`) and the OAuth grant callback its no-session page " <>
          "(`CyfrWeb.MinimalPage`). The device channel's connect asks the ingress which " <>
          "CYFR its upgrade reached and takes its gate's ticket " <>
          "(`CyfrWeb.Ingress.admit_connect/1`), as every socket connect is admitted, and the " <>
          "device channel and a frame's stream connection register under the opening they " <>
          "serve (`CyfrWeb.LiveInstances`), so its close ends them. The MCP pipeline parses its body behind the transport's " <>
          "rate limit and authentication with the host's one parser definition " <>
          "(`CyfrWeb.Plugs.ParserErrors` under `CyfrWeb.Plugs.RawBodyReader`'s options and " <>
          "caps), which the endpoint parses every other body with. " <>
          "Boundary's exports are global, and `CyfrWeb` exports more of the shared tier than " <>
          "this roster to every surface that lists it, so no declaration can say it."
    },

    # --- the admission roster is the host's ---
    %{
      from: [
        "apps/prima/lib/**/*.ex",
        "apps/arca/lib/**/*.ex",
        "apps/sanctum/lib/**/*.ex",
        "apps/cyfr/lib/compendium/**/*.ex",
        "apps/cyfr/lib/compendium.ex",
        "apps/cyfr/lib/aqua/**/*.ex",
        "apps/cyfr/lib/aqua.ex",
        "apps/cyfr/lib/opus/**/*.ex",
        "apps/cyfr/lib/opus.ex",
        "apps/cyfr/lib/emissary/**/*.ex",
        "apps/cyfr/lib/emissary.ex",
        "apps/cyfr/lib/prism/**/*.ex",
        "apps/cyfr/lib/prism.ex",
        "apps/cyfr/lib/prism_web/**/*.ex",
        "apps/cyfr/lib/prism_web.ex"
      ],
      into: "Cyfr.Admission",
      allow: [],
      reason:
        "the admission paths are the host's roster (`Cyfr.Admission`, beside " <>
          "`admission_entries/0`): the composition root checks every listener against " <>
          "it at boot, so no domain, surface or foundation names it and a listener " <>
          "cannot admit itself. A foundation's build does not see the host's " <>
          "boundaries, and the host's boundary admits every domain, so no compiler " <>
          "refuses the reach."
    },

    # --- the security rows: Sanctum is their only reader ---
    %{
      from:
        for(%{lib: lib} <- @applications, lib not in @security_row_readers, do: lib <> "/**/*.ex"),
      except: @restore_entries,
      into: "Arca",
      only: @sanctum_only_storage,
      allow: [],
      reason:
        "vault entries, sessions, API keys, tincture frame credentials, paired " <>
          "clients and their device certificates, registry push tokens, " <>
          "provider credentials, webhooks, " <>
          "the identities, athanors and sign-in permissions that decide standing, " <>
          "the invitations that admit a person and seat them, a " <>
          "person's identity row, the cached heads of the accounts it reads, " <>
          "pending confirmations, the installation claim, " <>
          "the pre-authentication rate windows, shares and " <>
          "their use counts, the admission decisions and the call rows " <>
          "that project them, the policy consultation log, and a root's budget " <>
          "reservation with the charge rows held against it " <>
          "are security rows, and the security transitions retire, suspend and " <>
          "answer them. A domain or a surface learns about them only " <>
          "through Sanctum's entries, which scope by the caller's context. Arca holds " <>
          "the rows and Sanctum reads them; no other tree names the stores. " <>
          "Boundary's exports are global and its membership is by name, so no declaration " <>
          "exports these stores to Sanctum alone. The declared restore's two release-time " <>
          "entries are the next row's."
    },
    %{
      from: @restore_entries,
      into: "Arca",
      only: @sanctum_only_storage,
      allow: ~w(Arca.SecurityTransitions),
      reason:
        "the declared restore runs at release time with no person's context: the " <>
          "release task (`Cyfr.Release.mark_restore/0`) writes its marker before the " <>
          "application starts, and a CYFR's opening (`Cyfr.Instances.Owner`) consumes it " <>
          "under its lease before its gate opens, each through the transitions that own it " <>
          "(`Arca.SecurityTransitions.mark_restore/2`, `restore/1`). Every other security " <>
          "store stays Sanctum's to read from these files too. " <>
          "Boundary's exports are global and its membership is by name, so no declaration " <>
          "exports the transitions to two files alone."
    }
  ]

  @doc """
  Every directed namespace reach this repository has decided on: where it
  is read from, the namespace it is into, the roster it may name and the
  reason the roster reads as it does.

  A row's `depth` is how many segments a reach is rostered by — two
  (`Sanctum.Context`) unless it says otherwise. A row's `only`, when it
  has one, narrows it to those namespaces under `into`: every other reach
  into `into` is some other row's business. A row's `except`, when it has
  one, lists globs of files under `from` the row does not read — a file
  the composition root owns, whose reaches another row decides. Every row
  is one the Boundary compiler cannot hold, and its reason ends saying why.
  """
  @spec surfaces() :: [map()]
  def surfaces, do: @surfaces

  @doc """
  The storage modules whose rows only Sanctum may read: the `only` of the
  surface row every `lib` tree but Sanctum's and Arca's is held to.
  """
  @spec sanctum_only_storage() :: [String.t()]
  def sanctum_only_storage, do: @sanctum_only_storage

  @doc """
  Which namespaces `named` reaches into, for a surface row: the reach
  truncated to the row's depth, so `Sanctum.Context.focus/2` is
  `Sanctum.Context`. A call on the root itself
  (`CyfrWeb.static_paths/0`) is the root.
  """
  @spec surface_reaches(map(), named()) :: MapSet.t(String.t())
  def surface_reaches(row, named) do
    depth = Map.get(row, :depth, 2)
    into = row.into
    only = Map.get(row, :only)

    for {_path, names} <- named,
        {module, _number} <- names,
        module == into or String.starts_with?(module, into <> "."),
        reach = module |> String.split(".") |> Enum.take(depth) |> Enum.join("."),
        is_nil(only) or reach in only,
        into: MapSet.new(),
        do: reach
  end

  @doc "The namespaces `named` reaches that the row's `allow` does not name."
  @spec surface_violations(map(), named()) :: [String.t()]
  def surface_violations(row, named) do
    row
    |> surface_reaches(named)
    |> MapSet.difference(MapSet.new(row.allow))
    |> Enum.sort()
  end

  @doc "The namespaces the row's `allow` names and `named` no longer reaches."
  @spec stale_surface_entries(map(), named()) :: [String.t()]
  def stale_surface_entries(row, named) do
    row.allow
    |> MapSet.new()
    |> MapSet.difference(surface_reaches(row, named))
    |> Enum.sort()
  end

  # The domain trees an HTTP type never enters, and what a line that names
  # one looks like: a module of `Plug`, or a `conn`.
  @http_free %{
    from: [
      "apps/cyfr/lib/compendium/**/*.ex",
      "apps/cyfr/lib/compendium.ex",
      "apps/cyfr/lib/aqua/**/*.ex",
      "apps/cyfr/lib/aqua.ex",
      "apps/sanctum/lib/sanctum/tincture_access.ex"
    ],
    pattern: ~r/\bPlug\.|\bconn\b/,
    reason:
      "a domain answers plain data and a typed refusal; the connection, the " <>
        "response and its headers are the surface adapter's. The tincture rules " <>
        "are Compendium's and the public tenancy Sanctum's, and neither takes a " <>
        "request or sends one. The compiler sees neither a `conn` binding nor a call " <>
        "into `Plug`, whose application no domain's `check: apps` lists."
  }

  @doc """
  The domain trees no line of which names an HTTP type: `from` is where to
  read, `pattern` what a line that names one matches.
  """
  @spec http_free() :: map()
  def http_free, do: @http_free

  @doc "The code lines in `scanned` that name an HTTP type, as `path:line: code`."
  @spec http_violations(scanned()) :: [String.t()]
  def http_violations(scanned) do
    for {path, lines} <- scanned,
        {line, n} <- lines,
        line =~ @http_free.pattern,
        do: "#{path}:#{n}: #{String.trim(line)}"
  end

  # The bus is the host's primitive every layer above it publishes through:
  # it names its own payloads, the actor and Phoenix, and nothing of the
  # identity domain, a domain or a surface — so no topic can come to
  # depend on who publishes or hears it.
  @bus_free %{
    from: ["apps/cyfr/lib/cyfr/bus.ex", "apps/cyfr/lib/cyfr/bus/**/*.ex"],
    roots: ~w(Sanctum Aqua Compendium Opus Emissary Prism PrismWeb CyfrWeb),
    namespaces: ~w(Opus Opus.Schedules),
    reason:
      "`Cyfr.Bus` owns every topic and payload and checks every publish against the " <>
        "actor it is handed; naming the identity domain, a domain or a surface would " <>
        "make the one shared carrier depend on its own publishers and subscribers. " <>
        "The roster names them as text (`Cyfr.Bus.topics/0`), which is not a reach. " <>
        "Boundary cannot hold this: the bus sits in the host's boundary, whose deps " <>
        "admit `Sanctum` for the rest of the host."
  }

  @doc """
  The bus's own tree and what it may not name: `from` is where to read,
  `roots` the product namespaces and `namespaces` the host's domain
  namespaces it stays clear of.
  """
  @spec bus_free() :: map()
  def bus_free, do: @bus_free

  @doc "Every name in `named` the bus may not reach, as `path:line names Module`."
  @spec bus_violations(named()) :: [String.t()]
  def bus_violations(named) do
    for {path, names} <- named,
        {module, number} <- names,
        forbidden_by_bus?(module),
        uniq: true,
        do: "#{path}:#{number} names #{module}"
  end

  defp forbidden_by_bus?(module) do
    (module |> String.split(".") |> hd()) in @bus_free.roots or
      Enum.any?(@bus_free.namespaces, &(module == &1 or String.starts_with?(module, &1 <> ".")))
  end

  # What a surface calls of the storage layer, function by function. A
  # console page, a console controller, a web-tier plug or one of the MCP
  # surface's web adapters reads Arca directly only where a row here names
  # the call and says why; every other
  # read goes through the domain that owns the rows, and a security row is
  # Sanctum's whatever this roster says (the security-row surface above).
  # The compiled beams of the surface trees are the reader: a call a
  # surface starts making without a row fails, and a row naming a function
  # its surface no longer calls is reported stale. A read row names reads
  # alone; a call that changes what the store holds is a write, rostered
  # beside the reads as an infrastructure exception with its own reason, and
  # no function is both.
  @surface_trees [
    "apps/cyfr/lib/prism/**/*.ex",
    "apps/cyfr/lib/prism.ex",
    "apps/cyfr/lib/prism_web/**/*.ex",
    "apps/cyfr/lib/prism_web.ex",
    "apps/cyfr/lib/cyfr_web/**/*.ex",
    "apps/cyfr/lib/cyfr_web.ex",
    "apps/cyfr/lib/emissary/web/**/*.ex"
  ]

  @surface_reads [
    %{
      from: "CyfrWeb.SSE",
      into: "Arca.PlatformSettings",
      functions: [:effective],
      reason:
        "a stream's lifetime bounds are platform settings, read when the stream " <>
          "opens; no athanor's row."
    },
    %{
      from: "Prism.Frames",
      into: "Arca.ThreadStorage",
      functions: [:get, :get_message],
      reason:
        "a thread's canvas shows a file only of a card of the thread its credential " <>
          "is bound to: the shell reads the post, its card and the card's thread under " <>
          "the caller's actor; the assistant owns every thread write."
    },
    %{
      from: "Prism.TinctureRegistry",
      into: "Arca.ControlPlane",
      functions: [:owner],
      reason:
        "work no request carries asks whether its opening owns the CYFR before it " <>
          "scans: a changed tincture's scan is dropped once the activation that " <>
          "announced it no longer holds the file."
    },
    %{
      from: "Prism.TinctureRegistry",
      into: "Arca",
      functions: [:get, :list_recursive],
      reason:
        "the shell discovers an athanor's tinctures from the files under its " <>
          "entries and reads each manifest, under the caller's actor through the " <>
          "storage facade's tenant-relative reads."
    },
    %{
      from: "PrismWeb.AquaPanelLive",
      into: "Arca.Cache",
      functions: [:get],
      reason:
        "the panel's open state and placement are kept per browser session " <>
          "under a hash of its token; a read answers them or a miss, and drops an expired entry as " <>
          "it finds it, which is the cache's own housekeeping."
    },
    %{
      from: "PrismWeb.AquaPanelLive",
      into: "Arca.ThreadStorage",
      functions: [:adjacent_day, :day, :day_title, :get, :messages],
      reason:
        "the panel reads today's daily thread without making it, names today's date by the " <>
          "title its making writes before the thread exists, the day a step either " <>
          "way, the thread a destination names and, once, the rows " <>
          "of today's thread past the person's read mark when its announcement is how the " <>
          "closed panel learns of it, so the line that made it floats, all under the " <>
          "caller's actor; the assistant owns every thread write."
    },
    %{
      from: "PrismWeb.AttachmentController",
      into: "Arca.ThreadStorage",
      functions: [:get_message],
      reason:
        "an attachment is served for a message the caller's actor can read, found " <>
          "first under that actor; the assistant owns every thread write."
    },
    %{
      from: "PrismWeb.AttachmentController",
      into: "Arca",
      functions: [:serve_to_conn],
      reason:
        "the attachment's bytes stream from the storage facade under the caller's " <>
          "actor, tenant-relative, once its message is found."
    },
    %{
      from: "PrismWeb.ExecutionsLive",
      into: "Arca.Execution",
      functions: [:statuses],
      reason:
        "the status filter offers the execution row's status vocabulary, a constant " <>
          "that reads no row."
    },
    %{
      from: "PrismWeb.FileController",
      into: "Arca.Files",
      functions: [:locate],
      reason:
        "the download route resolves a console path to the physical segments of a " <>
          "shown folder under the caller's actor, so only a shown folder serves."
    },
    %{
      from: "PrismWeb.FileController",
      into: "Arca",
      functions: [:serve_to_conn],
      reason:
        "the located file's bytes stream from the storage facade under the caller's " <>
          "actor, tenant-relative."
    },
    %{
      from: "PrismWeb.FilesLive",
      into: "Arca.Files",
      functions: [:max_write],
      reason:
        "the upload control's size bound is the files API's own write bound, a " <>
          "constant that reads no row, so the page and the files API refuse at one size."
    },
    %{
      from: "PrismWeb.SetupLive",
      into: "Arca.ControlPlane",
      functions: [:held?],
      reason:
        "a server that does not hold its control-plane slot signs nobody in: the setup " <>
          "page asks whether this server holds the slot right now before a passkey ceremony."
    },
    %{
      from: "PrismWeb.InviteLive",
      into: "Arca.ControlPlane",
      functions: [:held?],
      reason:
        "a server that does not hold its control-plane slot signs nobody in: the " <>
          "invitation page asks whether this server holds the slot right now before a " <>
          "passkey ceremony."
    },
    %{
      from: "PrismWeb.LoginLive",
      into: "Arca.ControlPlane",
      functions: [:held?],
      reason:
        "a server that does not hold its control-plane slot signs nobody in: the page " <>
          "asks whether this server holds the slot right now before it starts a flow."
    },
    %{
      from: "PrismWeb.ModelCatalog",
      into: "Arca.Cache",
      functions: [:get],
      reason:
        "a run's model catalogue is kept per athanor for a while; a read answers it or " <>
          "a miss, and drops an expired entry as it finds it, which is the cache's own " <>
          "housekeeping."
    },
    %{
      from: "PrismWeb.SchedulesLive",
      into: "Arca.ThreadStorage",
      functions: [:get],
      reason:
        "the Schedules page names the workspace thread a schedule fires in by its title, " <>
          "read under the caller's actor; the assistant owns every thread write."
    },
    %{
      from: "PrismWeb.ShellLive",
      into: "Arca.Cache",
      functions: [:get],
      reason:
        "the shell's tincture scan is marked running per athanor so two refreshes " <>
          "start one scan; a read answers the mark or a miss, and drops an expired mark " <>
          "as it finds it, which is the cache's own housekeeping."
    },
    %{
      from: "PrismWeb.ShellLive",
      into: "Arca.Cache.Keys",
      functions: [:tincture_scan_running],
      reason:
        "the scan mark's key is the cache's own spelling for the actor's athanor, so " <>
          "the shell and the scan name one entry; it reads nothing."
    },
    %{
      from: "PrismWeb.ThreadPaneLive",
      into: "Arca.ThreadStorage",
      functions: [
        :adjacent_day,
        :children,
        :day_title,
        :get,
        :get_message,
        :latest_messages,
        :messages,
        :payload,
        :post_kinds
      ],
      reason:
        "the pane opens a thread, its latest messages, the packs and shares its turns offered from " <>
          "where those begin, read as such by their status, and a room's crew threads under " <>
          "the pane's actor, and decodes a message's stored payload, and the kinds of row " <>
          "that are posts, with the store's own projections, which read no row; and, for " <>
          "a daily thread drawn as one timeline, the daily thread of the day before each " <>
          "day it draws and the title a day's divider says; the " <>
          "assistant owns every thread write."
    },
    # --- the MCP surface's web adapters ---
    %{
      from: "Emissary.Web.ExecutionEventsController",
      into: "Arca.Execution",
      functions: [:get_tenant],
      reason:
        "an execution's event stream opens only on an execution the caller's actor " <>
          "finds in its own tenant, read once before the read is authorized; the " <>
          "engine owns every execution write."
    },
    %{
      from: "Emissary.Web.HealthController",
      into: "Arca.Cache",
      functions: [:get, :table_name],
      reason:
        "the readiness probe answers from its last checks within the cache window, " <>
          "and checks that the cache's table exists: server-local memory, never a row."
    },
    %{
      from: "Emissary.Web.HealthController",
      into: "Arca.ControlPlane",
      functions: [:held?],
      reason:
        "a server that lost its control-plane slot is not ready: the probe asks " <>
          "whether this server holds the slot, which reads its own lease state and no row."
    },
    %{
      from: "Emissary.Web.HealthController",
      into: "Arca.Health",
      functions: [:check],
      reason:
        "the probe asks the storage layer whether the database answers, which " <>
          "`Arca.Health` owns and which reads no table."
    },
    %{
      from: "Emissary.Web.HealthController",
      into: "Arca.PlatformSettings",
      functions: [:effective],
      reason:
        "the probe's cache window is a platform setting, read as it stands; no " <>
          "athanor's row."
    },
    %{
      from: "Emissary.Web.TinctureAssets",
      into: "Arca",
      functions: [:get, :serve_to_conn],
      reason:
        "a tincture's files are read and streamed from the storage facade under the " <>
          "frame credential's actor, tenant-relative, once the asset server has found " <>
          "the version and its served type; a thread's playground page, its one file, " <>
          "under the playground credential's."
    },
    %{
      from: "Emissary.Web.FrameAdmission",
      into: "Arca.PlatformSettings",
      functions: [:effective],
      reason:
        "the frame invocation rate's bounds are platform settings, read as they stand " <>
          "on each request and each stream connection's bind; no athanor's row."
    },
    %{
      from: "Emissary.Web.FrameSocket",
      into: "Arca.PlatformSettings",
      functions: [:effective],
      reason:
        "a frame's put shares its invocation rate, whose bounds are platform settings " <>
          "read as they stand on each put; no athanor's row."
    }
  ]

  @surface_writes [
    %{
      from: "Emissary.Web.HealthController",
      into: "Arca.Cache",
      functions: [:put],
      reason:
        "the readiness probe keeps its checks for the cache window, so several " <>
          "monitors' probes cost one check: server-local memory, never a row."
    },
    %{
      from: "Emissary.Web.HealthController",
      into: "Arca",
      functions: [:delete, :put],
      reason:
        "the storage check writes and removes one fixed probe object under the " <>
          "`system/` global root, so a full disk, a read-only volume or a broken " <>
          "object-store credential flips readiness; it holds no athanor's data."
    },
    %{
      from: "Emissary.Web.WebhookController",
      into: "Arca.WebhookDeliveryStorage",
      functions: [:settle],
      reason:
        "the delivery task settles the idempotency claim the ingress plug staked " <>
          "(`CyfrWeb.Plugs.WebhookIdempotency`), the one code that knows how the " <>
          "delivery ended: kept when it succeeded, re-deliverable when it failed. " <>
          "The claim holds no athanor's data."
    },
    %{
      from: "CyfrWeb.Plugs.WebhookIdempotency",
      into: "Arca.WebhookDeliveryStorage",
      functions: [:record, :release],
      reason:
        "a delivery's idempotency key is claimed before the delivery is admitted and " <>
          "released when it is not taken up, so a retried delivery runs once: the claim " <>
          "is the ingress plug's own, keyed by the webhook and the sender's key, and " <>
          "holds no athanor's data."
    },
    %{
      from: "PrismWeb.AquaPanelLive",
      into: "Arca.Cache",
      functions: [:put],
      reason:
        "the panel keeps its open state and placement per browser session, under " <>
          "a hash of its token, for a bounded time: server-local memory, never a row."
    },
    %{
      from: "PrismWeb.LoginLive",
      into: "Arca.Cache",
      functions: [:put],
      reason:
        "the login page leaves a single-use ticket, bound to the browser, for the " <>
          "callback that completes the sign-in, for a bounded time: server-local memory, " <>
          "never a row."
    },
    %{
      from: "PrismWeb.ModelCatalog",
      into: "Arca.Cache",
      functions: [:invalidate, :put],
      reason:
        "a run's model catalogue is kept per athanor for a bounded time and dropped " <>
          "when a key is bound or removed: server-local memory, never a row."
    },
    %{
      from: "PrismWeb.PasskeyController",
      into: "Arca.Cache",
      functions: [:take],
      reason:
        "a sign-in ticket is taken once by the request that completes it, so a ticket " <>
          "cannot be replayed: server-local memory, never a row."
    },
    %{
      from: "PrismWeb.ShellLive",
      into: "Arca.Cache",
      functions: [:delete_match, :put],
      reason:
        "the shell marks its tincture scan running per athanor for a bounded time, so " <>
          "two refreshes start one scan, and clears the mark when the scan ends: " <>
          "server-local memory, never a row."
    }
  ]

  @doc """
  The source trees a surface is: the console's domain code, its pages and
  controllers, the web tier's shared plugs, and the MCP surface's web
  adapters (`Emissary.Web`: its controllers, plugs, channel and asset
  server). Their compiled modules are
  what `surface_reads/0` and `surface_writes/0` read.
  """
  @spec surface_trees() :: [String.t()]
  def surface_trees, do: @surface_trees

  @doc """
  Every read a surface makes of the storage layer, as
  `%{from: surface_module, into: storage_module, functions: [atom], reason:}`.
  A row names the functions its surface calls of one storage module, and
  only reads.
  """
  @spec surface_reads() :: [map()]
  def surface_reads, do: @surface_reads

  @doc """
  Every call a surface makes that changes what the storage layer holds,
  rostered as an infrastructure exception in the shape of `surface_reads/0`.
  """
  @spec surface_writes() :: [map()]
  def surface_writes, do: @surface_writes

  @typedoc "A surface's call into Arca as the compiled scan reads it: caller, callee, function."
  @type surface_reach :: {String.t(), String.t(), atom()}

  @doc """
  The calls in `reaches` into Arca that no read or write row names, as
  `Caller -> Module.function`.
  """
  @spec surface_read_violations([surface_reach()]) :: [String.t()]
  def surface_read_violations(reaches) do
    rostered = rostered_surface_calls()

    reaches
    |> Enum.filter(fn {_from, into, _function} -> arca_module?(into) end)
    |> Enum.reject(&MapSet.member?(rostered, &1))
    |> Enum.map(&surface_label/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "The rostered surface calls `reaches` no longer holds, as `Caller -> Module.function`."
  @spec stale_surface_reads([surface_reach()]) :: [String.t()]
  def stale_surface_reads(reaches) do
    reached = MapSet.new(reaches)

    rostered_surface_calls()
    |> Enum.reject(&MapSet.member?(reached, &1))
    |> Enum.map(&surface_label/1)
    |> Enum.sort()
  end

  @doc """
  The functions of one storage module a row of `reads` names and a row of
  `writes` names too, as `Module.function`: a write admitted as a read.
  `surface_reads/0` and `surface_writes/0` hold none.
  """
  @spec surface_read_writes([map()], [map()]) :: [String.t()]
  def surface_read_writes(reads, writes) do
    written =
      for %{into: into, functions: functions} <- writes,
          function <- functions,
          into: MapSet.new(),
          do: {into, function}

    for %{into: into, functions: functions} <- reads,
        function <- functions,
        MapSet.member?(written, {into, function}),
        uniq: true,
        do: "#{into}.#{function}"
  end

  defp rostered_surface_calls do
    for %{from: from, into: into, functions: functions} <- @surface_reads ++ @surface_writes,
        function <- functions,
        into: MapSet.new(),
        do: {from, into, function}
  end

  defp arca_module?(module), do: module == "Arca" or String.starts_with?(module, "Arca.")

  defp surface_label({from, into, function}), do: "#{from} -> #{into}.#{function}"

  # What the host application calls of the identity domain, function by
  # function. The namespace rows above say which Sanctum namespaces a tree
  # may name; this says which functions of them `apps/cyfr/lib` calls at
  # all, so the domain's export set is a reviewed list rather than whatever
  # is public. The compiled beams are its reader: a call the host starts
  # making without a row here fails, and a row nothing calls any longer is
  # reported stale. Boundary checks modules, never functions.
  @sanctum_exports %{
    "Sanctum" => [
      # The address of a request's listener, which the ingress, the MCP
      # origin check and a tincture's frame policy hold a request to.
      address: 2,
      # This CYFR's origins, against which the shell tells a card's web
      # link from one of its own (`Prima.Links.kind/2`).
      addresses: 1,
      # Settings' How this CYFR is reached shows the browser address and
      # its kind (`PrismWeb.SettingsLive.SetupLive`).
      browser: 1,
      browser_address: 1,
      # A tincture frame's call runs as its tincture under this context
      # (`Opus.Tincture`); any other caller's runs on its own.
      build_tincture_context: 2,
      # A CYFR's opening hands Sanctum its description's values and its
      # end takes them back (`Cyfr.Instances.Owner`); a maintenance command
      # does the same around its own file (`Cyfr.Release`).
      close: 1,
      # The sign-in page names the directory (`PrismWeb.LoginLive`), and so
      # does a joining peer's discovery (`CyfrWeb.Ingress`).
      directory_url: 0,
      open: 2,
      # The modules the composition root names as holding work for a CYFR
      # (`Cyfr.Instances.install_participants!/1`).
      participants: 0,
      # A page asked for under another host is sent to the private address
      # (`CyfrWeb.Plugs.PrivateName`).
      private_address: 1,
      registry_base_url: 1,
      # The one address a copied URL and the setup notice name.
      shared_address: 1,
      system_context: 1
    ],
    "Sanctum.Annotations" => [kind: 2, recovery: 2],
    "Sanctum.ApiKey" => [admit_tool: 2, lets: 0, permissions: 0, presets: 0],
    "Sanctum.Attach" => [attach: 5, check: 4],
    "Sanctum.Authority" => [
      charge_identity: 2,
      give_back_charge: 3,
      release_invoke: 3,
      release_settled: 2,
      step: 5,
      sweep_charges: 1,
      take_charge: 5,
      take_over_invoke: 4
    ],
    "Sanctum.Authority.Manifest" => [build: 4],
    "Sanctum.BearerToken" => [read: 1],
    # `stands?/1`: a program's terminal session belongs to a person, not
    # to a browser credential, and ends when that person no longer stands,
    # read from the store and from no context (`Opus.Programs.Terminal`).
    "Sanctum.Caller" => [
      drop_memo: 2,
      establish: 3,
      establish_context: 2,
      fresh?: 1,
      revalidate_session: 1,
      stands?: 2
    ],
    # `authorize_stream/2`: a canvas's acts on cards read their thread's
    # cards' current state, admitted as the stream's open would be
    # (`Compendium.Desktop`). `validate_arguments/2`:
    # a frame's request is held to its operation's declaration before the
    # person is asked, so an approval never meets a refusal the request
    # could have had; `describe/3`: and described by its operation's owner,
    # whose details the person approves and whose values the call takes;
    # `receipt/4`: what the owner says the approved call took, on the
    # card the person closes. `follows_setting?/2`: the actions that follow the
    # person's browser setting are offered as it says (`Aqua.Offered`), and
    # the Aqua page leaves them out of the capability list. `waits?/2`: a
    # turn's loop wakes a running call that waits when a post arrives
    # (`Aqua.Loop`), read from the operation's one definition.
    "Sanctum.Catalog" => [
      action_declaration: 1,
      authorize_stream: 2,
      chain_reachable?: 2,
      configured_providers: 0,
      describe: 3,
      follows_setting?: 2,
      get_tool: 1,
      list_tools: 0,
      load!: 0,
      lookup_stream: 1,
      operations: 0,
      receipt: 4,
      stream_entries: 0,
      streams: 0,
      tool_actions: 1,
      tool_kind: 2,
      validate_arguments: 2,
      waits?: 2,
      words: 1
    ],
    "Sanctum.Cipher.Rotation" => [audit: 1, reencrypt_all: 3],
    "Sanctum.ClientIp" => [
      from_connect_info: 1,
      ingress: 1,
      ingress_from_connect_info: 1,
      peer: 1,
      peer?: 1,
      peer_from_connect_info: 1,
      put_ingress: 2,
      put_peer: 1,
      resolve: 1
    ],
    # A person's attention stream lists their open confirmations by ref,
    # operation and opening alone. A frame's request is shown the person
    # on the preview the identity domain builds of exactly the call that
    # runs once they approve it (`request_preview/4`).
    # Every other confirmed operation is decided inside the Sanctum module
    # that owns its data (vault, shares, api keys, pairing),
    # while a program row is written by `Opus.Programs.Operations` through Arca,
    # so no Sanctum module decides it; `confirm_program_definition/2` asks
    # for and consumes that one action only. A person's disk is removed by
    # `Opus.Programs.remove_disk/2`, which no Sanctum module may name;
    # `confirm_disk_removal/2` asks for and consumes `disk_removal` only.
    # `authorize_interactive/1`: a program's terminal session is reached
    # only by its person at a screen, as the gate reads an interactive
    # caller (`Opus.Programs`); `authorize_interactive_in_chain/1`: or by
    # the turn that started it, whose chain the gate reads as a person's
    # own there. `withdraw/1`: the MCP boundary withdraws a pending
    # confirmation for the client that opened it, by its secret and the
    # credential that opened it, without running the tool.
    "Sanctum.Consent" => [
      authorize_interactive: 1,
      authorize_interactive_in_chain: 1,
      confirm_disk_removal: 2,
      confirm_program_definition: 2,
      request_preview: 4,
      waiting_confirmations: 1,
      withdraw: 1
    ],
    "Sanctum.Consent.Entries" => [install!: 1],
    "Sanctum.Context" => [
      actor: 1,
      athanor!: 1,
      authorize: 3,
      build: 1,
      enter_guest: 1,
      focus: 2,
      for_scheduled: 3,
      internal: 2,
      key_bound?: 1,
      require_permission: 2,
      require_tenant!: 1,
      stamp_launch: 2
    ],
    "Sanctum.Decisions" => [
      background: 0,
      close: 3,
      correlate: 2,
      count: 2,
      list: 2,
      open: 2,
      open: 3,
      purge_global: 2,
      refused: 3
    ],
    "Sanctum.DeviceCerts" => [challenge_key: 3, now: 0, verify_connect: 4, verify_request: 2],
    "Sanctum.DeviceUnlock" => [
      admit: 5,
      closed: 4,
      hello: 6,
      redeem: 4,
      report_storage: 2,
      slide: 2
    ],
    # The sign-in page's one refusal sentence, and whether only an invitation
    # lets a newcomer in, which it says.
    "Sanctum.Door" => [invitation_only?: 1, refusal_message: 0],
    "Sanctum.Egress" => [pinned_request: 5],
    "Sanctum.ExecutionStanding" => [capture: 1, retired_attempts: 3, stamp_only: 1, verify: 2],
    "Sanctum.Gate" => [
      call_external: 3,
      call_external: 4,
      call_in_chain: 5,
      call_in_turn: 4,
      open_stream: 2,
      open_stream: 3
    ],
    # A handle typed into a new group, asked before the group is made, so
    # one no account holds makes none.
    "Sanctum.Handle" => [identifier: 2],
    "Sanctum.IdentityFreshness" => [sweep: 2],
    # The invitation page reads an invitation through the peer it came by;
    # a shared thread's pane shows the link only where its person may
    # invite.
    "Sanctum.Invitations" => [code_hash: 1, lookup: 2, retire_bound: 1, thread_of: 2],
    # The device list's roster: the tunnel listener decides each peer's
    # reach, seats a joining peer's sockets and tracks them, its control
    # channel answers the link service, the console shows the link and
    # reads a pasted request, and a declared restore's commit ends what the
    # link held open.
    "Sanctum.Link" => [
      admit: 2,
      admitted: 2,
      changed_all: 1,
      channel_open: 2,
      joining_socket: 4,
      link: 1,
      reach: 2,
      reconcile: 2,
      refusal: 2,
      request_key: 1,
      secret?: 1,
      track: 3,
      unseat: 2
    ],
    "Sanctum.Namespace" => [lookup_status: 2],
    "Sanctum.Network" => [pin: 2, validate_redirect_url: 2],
    # The setup page's and the not-set-up notice's reads of the setup token,
    # and the opening's and an operator's write of it (`Cyfr.Instances`).
    "Sanctum.Newcomer" => [put_setup_token: 2, setup_open: 2, setup_state: 1],
    "Sanctum.Pairing" => [
      actions: 0,
      can_confirm?: 1,
      put_away_people: 2,
      restore_checklist: 1
    ],
    "Sanctum.Policy.Ceiling" => [platform_ceiling: 0],
    "Sanctum.Policy.Enforcement" => [record: 1],
    "Sanctum.PolicyLog" => [list: 2],
    "Sanctum.Provisioning" => [
      athanor: 2,
      await_claim: 6,
      bounded_work: 3,
      filled_athanors: 1,
      lost: 1,
      mark_filled: 2,
      mint_per_hour_range: 0,
      record_failure: 5,
      seed_ctx: 2,
      settle: 5,
      start_provisioning: 1,
      under_claim: 4
    ],
    "Sanctum.Proxy" => [host_stamped: 0, impl!: 0, install!: 1],
    "Sanctum.Refusals" => [classify: 1, classify: 2, code_override: 1, known?: 1, render: 1],
    "Sanctum.RegistryCredentials" => [
      confirm_issuance: 4,
      delete_push_token: 4,
      get: 3,
      list: 2,
      put_push_token: 6
    ],
    "Sanctum.CallLog" => [list: 2, not_kept: 2, retire: 1],
    "Sanctum.Resources" => [list_resource_templates: 0, list_resources: 0, resolve: 1, table: 0],
    # `wake/1`: a turn's loop wakes a call that waits when a post arrives
    # (`Aqua.Loop`); `waiting/0`: that call's handler says it waits, past
    # its own checks (`Aqua.Providers.Aqua`, `Opus.Programs`), so the
    # gate answers it early only then (`Sanctum.Dispatch`).
    "Sanctum.RunningTasks" => [
      cancel: 2,
      cancel_handle: 2,
      release_handle: 2,
      waiting: 0,
      wake: 1
    ],
    # A reagent's ask is decided and waited on for the host's side of the
    # call (`Opus.Host.Question`), and a run's end announces the questions
    # it closed or left (`Opus.Record`); a person's open questions are attention's
    # refresh (`Cyfr.Providers.Attention`). Aqua reads the entries a
    # person's standing answers allow a launch (`Aqua.Hands`), asks a
    # manual turn's step and reads its decision and the rule its card's
    # words are written to (`text_rule/0`, `Aqua.Loop`), and reads
    # the entries a card would offer a brain's need, the card's own rule,
    # for a model's row, as a schedule's form offers a line's and reads the
    # answer it stands by (`standing/4`, `Opus.Schedules.Asks`), and whether
    # the host would allow each line of a brain's console read at once
    # (`allows/4`, `Aqua.Models`); and whether
    # a run of a root waited on its person to its time (`root_waited?/3`,
    # `Opus.Attempt`), which is no kill whose work may still run.
    "Sanctum.Questions" => [
      allowed_entries: 3,
      allows: 4,
      ask: 4,
      ask_step: 3,
      decision: 2,
      ended: 4,
      left: 3,
      offered_entries: 3,
      recipient: 1,
      root_waited?: 3,
      standing: 4,
      step_asked?: 3,
      text_rule: 0,
      wait: 4,
      waiting: 1
    ],
    "Sanctum.Session" => [
      cleanup: 1,
      destroy: 3,
      load_by_hash: 3,
      retire_elsewhere: 1,
      token_hash: 1
    ],
    "Sanctum.Shares" => [
      announce_each: 4,
      chats: 1,
      of_tincture: 3,
      offered: 1,
      revoke_tincture: 4,
      revoked_with_tincture: 2,
      sweep_usage: 1,
      visit_in: 3
    ],
    "Sanctum.SharedThreads" => [
      attachment: 5,
      get: 3,
      # What a leave takes, read by the chat's page before the person is
      # asked (`PrismWeb.SharedThreadLive`'s Leave).
      leave_effect: 3,
      limits: 0,
      listed: 2,
      listings: 3,
      mark_read: 3,
      # The crew finds the seats a canvas change marked (`Aqua.Crew`).
      marked: 2,
      marked_athanors: 1,
      max_line_bytes: 0,
      # The panel's header parts a thread's one name at what tells it
      # apart, by the rule that made the name.
      name_parts: 2,
      # A shared thread's page: read by a frame's release check
      # (`Compendium.frame_version/2`) and Aqua's card read, placed by
      # Aqua's `threads.page`.
      page: 3,
      # The people the door admits, read by the panel in its own process,
      # which holds each id behind a ref it draws (the operation answers
      # names alone).
      people_here: 3,
      people_in_threads_with: 2,
      # A paste's line, under the paste's identity (`Aqua.Aloud`).
      post: 7,
      # Whether the chat can take a line, asked of every line of a paste
      # before its first is posted (`Aqua.Aloud`): the one rule a post holds to.
      postable: 2,
      # Aqua's `threads.search` of the chat a question was asked beside.
      search: 4,
      set_page: 4,
      tail: 4
    ],
    "Sanctum.SignIn" => [
      answer: 4,
      binding: 1,
      directory_host: 0,
      record_namespace: 3,
      request: 4
    ],
    # A frame's state reads its scope from the frame's credential row, and
    # the shell names a shared thread's canvas the streams it is admitted.
    "Sanctum.Streams" => [admitted_subject: 3, scope: 1, shared_thread_reads?: 1],
    "Sanctum.Tenancy" => [channel_active?: 3, continuation: 5, revalidate: 1],
    # The status a canvas reads names the athanor's storage cap.
    "Sanctum.Tenancy.Caps" => [get: 2],
    "Sanctum.Tenancy.Athanors" => [
      active?: 2,
      by_route_slug: 2,
      get: 2,
      get_by_owner: 2,
      list_active: 1,
      provisioning_failure: 1,
      route_slug: 1
    ],
    "Sanctum.Tenancy.Users" => [
      get: 2,
      identifier: 2,
      list_by_id: 2,
      own_athanor?: 3,
      prefs: 1,
      public_name: 2,
      put_prefs: 3
    ],
    "Sanctum.TinctureAccess" => [get_private: 3, get_shared: 3],
    "Sanctum.TinctureAuth" => [
      consume_validation: 3,
      frame_binding: 2,
      mint_asset_credential: 2,
      # A shared thread's page: its files' credential names the thread
      # (`Prism.Frames.open_thread/4`), and the routes read the thread's
      # copy through the credential (`shared_page/3`).
      mint_asset_credential: 3,
      mint_frame_credential: 4,
      mint_frame_credential: 5,
      mint_playground_credential: 2,
      mint_validation_credential: 4,
      page_frame: 3,
      renew_frame: 2,
      resume_frame: 2,
      revoke_frame: 2,
      shared_page: 3,
      suspend_frame: 2,
      verify_asset_credential: 3,
      verify_playground_credential: 3
    ],
    # `definition/1`: the one digest a program's confirmation is held to,
    # which `Opus.Programs.Operations` compares to decide whether a
    # program's definition moved.
    "Sanctum.ToolServerDigest" => [
      definition: 1,
      from_server: 1,
      normalize_input_schema: 1,
      recorded: 1,
      tool_patterns: 1
    ],
    "Sanctum.Unauthorized" => [reason?: 1],
    "Sanctum.Vault" => [destination_matches?: 3, disclosed?: 2, list: 1],
    "Sanctum.Vault.OAuthGrant" => [complete: 4, redirect_uri: 1],
    "Sanctum.VaultReader" => [
      revisions: 3,
      secret: 3,
      token: 3,
      unseal_disclosed: 3,
      unseal_for: 4
    ],
    "Sanctum.VirtualTools" => [
      action: 2,
      action_kinds: 0,
      reagent_for: 1,
      reagents: 0,
      recovery: 2,
      table: 0,
      tool?: 1
    ],
    "Sanctum.Visibility" => [external_tools: 1, filter_for_context: 2],
    "Sanctum.Webhook" => [
      decode_args_template: 1,
      disable_for_entry: 3,
      for_entry: 2,
      resolve_ingress: 2,
      verify_with_grace: 5
    ]
  }

  @doc """
  Every Sanctum function the host application's `lib` calls, as the
  namespace module to its sorted `{function, arity}` list: remote calls
  and external captures (`&Sanctum.Egress.pinned_request/5`) alike. A
  typespec or a struct pattern is not a call and is not listed.
  """
  @spec sanctum_exports() :: %{String.t() => [{atom(), non_neg_integer()}]}
  def sanctum_exports, do: @sanctum_exports

  @typedoc "A remote function as the compiled scan reads it: module name, function, arity."
  @type reach :: {String.t(), atom(), non_neg_integer()}

  @doc "The Sanctum functions `reaches` holds that the roster does not, as `Module.function/arity`."
  @spec sanctum_export_violations([reach()]) :: [String.t()]
  def sanctum_export_violations(reaches) do
    rostered = rostered_sanctum_exports()

    reaches
    |> Enum.filter(fn {module, _function, _arity} -> sanctum_module?(module) end)
    |> Enum.reject(&MapSet.member?(rostered, &1))
    |> Enum.map(&reach_label/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "The rostered Sanctum functions `reaches` no longer holds, as `Module.function/arity`."
  @spec stale_sanctum_exports([reach()]) :: [String.t()]
  def stale_sanctum_exports(reaches) do
    reached = MapSet.new(reaches)

    rostered_sanctum_exports()
    |> Enum.reject(&MapSet.member?(reached, &1))
    |> Enum.map(&reach_label/1)
    |> Enum.sort()
  end

  defp rostered_sanctum_exports do
    for {module, functions} <- @sanctum_exports,
        {function, arity} <- functions,
        into: MapSet.new(),
        do: {module, function, arity}
  end

  defp sanctum_module?(module), do: module == "Sanctum" or String.starts_with?(module, "Sanctum.")

  defp reach_label({module, function, arity}), do: "#{module}.#{function}/#{arity}"

  # ---------------------------------------------------------------------------
  # 3. The routes
  # ---------------------------------------------------------------------------

  @route_postures %{
    authenticate_plug: %{
      admits: :credential,
      why: "a bearer-credential plug on the pipeline resolves the caller before the controller"
    },
    webhook_hmac: %{
      admits: :credential,
      why: "the sender's HMAC over the raw body, verified on the pipeline"
    },
    tincture_handler_auth: %{
      admits: :credential,
      why:
        "resolved in the tincture controllers: the SDK a canvas page loads " <>
          "(`/_c/v1/sdk/`) admits anyone to it; a private tincture version's files " <>
          "(`/_s/`) and a canvas's page (`/_c/v1/`) admit the asset credential in their path, " <>
          "verified on every request (`Sanctum.TinctureAuth.verify_asset_credential/2`), " <>
          "and a thread's playground page (`/_p/v1/`) its playground credential " <>
          "(`Sanctum.TinctureAuth.verify_playground_credential/3`), " <>
          "and redacted from the request path by " <>
          "`CyfrWeb.Plugs.ScrubTinctureCredentials`; the page also holds the path's " <>
          "frame id to a standing frame of that credential's person and version " <>
          "(`Sanctum.TinctureAuth.page_frame/3`). No " <>
          "session cookie: a tincture page is embeddable cross-origin, and an ambient " <>
          "cookie credential on a cross-origin surface is the CSRF food the design refuses"
    },
    frame_credential: %{
      admits: :credential,
      why:
        "the tincture data routes: a frame's per-open credential as a bearer, established " <>
          "at every request in the request's CYFR " <>
          "(`Sanctum.Caller.establish(instance, {:frame_credential, bearer}, …)`) " <>
          "and held to the tincture version it names. A canvas reads on its " <>
          "own open's path alone (`/_f/v1/o/<frame>/socket`), whose frame id the bearer " <>
          "must name before anything else of it is read. " <>
          "No session cookie and " <>
          "no CSRF token: the bearer is the only credential, and the `null` origin of a " <>
          "sandboxed frame is answered on these routes alone"
    },
    browser_authenticated: %{
      admits: :session,
      why:
        "the `:athanor` live_session's on_mount pair: `CyfrWeb.ContextGuard` requires " <>
          "a session and keeps it current, and `PrismWeb.Focus` narrows the context to " <>
          "the URL's athanor"
    },
    browser_focus_handler: %{
      admits: :session,
      why:
        "the session cookie for who, the URL's athanor for where, focused in the " <>
          "controller exactly as a LiveView mount focuses it"
    },
    public_oauth_state: %{
      admits: :flow_state,
      why: "the OAuth state token the callback carries is the credential"
    },
    browser_oauth_flow: %{
      admits: :flow_state,
      why: "a device-flow ticket or a post-acceptance hop, each single-use and consumed on lookup"
    },
    public_health: %{
      admits: :nothing,
      why: "a load balancer's probe, throttled per address"
    },
    browser_public_login: %{
      admits: :nothing,
      why: "the sign-in page, which is what an anonymous caller comes for"
    },
    browser_public_auth: %{
      admits: :nothing,
      why:
        "the sign-out post drops whatever session the browser has and needs none to " <>
          "be told to; POST and not GET, so the browser pipeline's CSRF token guards it"
    },
    device_unlock_ticket: %{
      admits: :credential,
      why:
        "a protected device's unlock (`Sanctum.DeviceUnlock`): the GET is a page that " <>
          "creates nothing and carries the ticket in its fragment, which no request sends; " <>
          "the POST, under the browser pipeline's CSRF token, spends a 32-byte ticket the " <>
          "device's own channel was answered once its proof of an unlock challenge " <>
          "verified, held 60 seconds and taken once, and creates the session in the " <>
          "issuance transaction that rereads the device's standing"
    },
    browser_session: %{
      admits: :session,
      why:
        "the browser's own cookie session, established and revalidated in the controller, " <>
          "with no athanor focused, since what the route reaches is the person's own or " <>
          "decided by Sanctum for them: linking a sign-in method, posted with the browser " <>
          "pipeline's CSRF token, or a shared thread's file, served only to a person " <>
          "seated in the thread (`Sanctum.SharedThreads.attachment/5`)"
    }
  }

  @public_routes [
    {:get, "/api/health"},
    {:get, "/api/health/ready"},
    {:post, "/auth/logout"},
    {:get, "/invite"},
    {:get, "/login"},
    {:get, "/setup"}
  ]

  @doc """
  Every auth posture a route may declare, what admits a caller to it, and
  why.

  The posture itself is declared where the route is
  (`metadata: %{auth: …}` in its provider), so it travels with the
  route and a deleted route takes its posture with it. What lives here is
  the vocabulary.

  `admits` is the tier: `:credential`, a token or signature the caller
  presented; `:session`, the browser's own cookie; `:flow_state`, a
  single-use token or pending sign-in the server itself issued, which
  authenticates the step and nothing else; and `:nothing`, a route
  reachable by anyone, whose routes are rostered one by one in
  `public_routes/0`. A posture is route metadata, a term no compiler
  checks.
  """
  @spec route_postures() :: %{
          atom() => %{
            required(:admits) => atom(),
            required(:why) => String.t()
          }
        }
  def route_postures, do: @route_postures

  @doc "The postures that admit a caller who presented nothing at all."
  @spec public_postures() :: [atom()]
  def public_postures, do: for({p, %{admits: :nothing}} <- @route_postures, do: p)

  @doc """
  Every route anyone can reach, as `{verb, path}`.

  A new one fails `Cyfr.BoundariesTest` until it is named here: a route
  must not become reachable by anyone through inheriting a pipeline. A
  route's reach is data in the route table, which no compiler reads.
  """
  @spec public_routes() :: [{atom(), String.t()}]
  def public_routes, do: @public_routes

  # Every posture, public-roster and `route_info` consumer reads the route
  # table through this one name, so splitting the route providers and
  # changing the root router are each made here, in one place.
  @router CyfrWeb.Router

  @doc "The composition router: the one module whose table is every HTTP route."
  @spec router() :: module()
  def router, do: @router

  # The route providers the composition router invokes, so another cannot
  # appear silently: each hands its routes to the root by macro.
  @routers [Emissary.Router, Prism.Router]

  @doc "The route providers whose routes the composition router's table holds."
  @spec routers() :: [module()]
  def routers, do: @routers

  @doc "The total route table, `router/0`'s `__routes__/0`."
  @spec routes() :: [map()]
  def routes, do: @router.__routes__()

  @doc """
  What is wrong with `routes`, a router's `__routes__/0`: a route with no
  declared posture, a posture outside the vocabulary, or a public route
  the roster does not name.
  """
  @spec route_violations([map()]) :: [String.t()]
  def route_violations(routes) do
    Enum.flat_map(routes, fn route ->
      where = "#{route.verb} #{route.path}"

      case route.metadata[:auth] do
        nil ->
          ["#{where}: no declared auth posture (add `metadata: %{auth: …}`)"]

        posture when is_map_key(@route_postures, posture) ->
          if posture in public_postures() and {route.verb, route.path} not in @public_routes,
            do: ["#{where}: declares the public posture #{inspect(posture)} and is not rostered"],
            else: []

        other ->
          ["#{where}: auth posture #{inspect(other)} is not in the vocabulary"]
      end
    end)
  end

  @doc "The rostered public routes no route in `routes` declares any more."
  @spec stale_public_routes([map()]) :: [{atom(), String.t()}]
  def stale_public_routes(routes) do
    live = MapSet.new(routes, &{&1.verb, &1.path})
    Enum.reject(@public_routes, &MapSet.member?(live, &1))
  end

  # ---------------------------------------------------------------------------
  # 4. The configuration schema
  # ---------------------------------------------------------------------------

  @config_key_classes %{
    # Test seams: a hook a test sets and no release does.
    tenancy_resolver_override: :seam,
    record_sink_inline: :seam,
    # Pauses a test holds Arca's lease standing and a job claim's stages
    # at, to place a renewal or a reopening inside a takeover.
    control_plane_before_standing: :seam,
    job_claims_pause: :seam,
    # The storage root and adapter a test build names in place of a CYFR's
    # description (`Arca.Storage`).
    test_storage: :seam,
    test_storage_adapter: :seam,
    # The directory client's resolver and trusted certificates
    # (`Sanctum.Directory.Client`), which a suite sets to reach its
    # scripted directory through paths that pass no options; a caller's
    # options win, and only a test build reads it, so a release uses the
    # system's.
    directory_client: :seam,
    # The resolver a guest's outbound pin resolves through
    # (`Opus.Host.Egress`), which a suite sets to a scripted resolver so a
    # pin's names never reach the network; only a test build reads it
    # (`Prima.TestSeam.value/2`), so a release's names resolve through `:inet`.
    egress_resolver: :seam,
    # How long a program's terminal runs with nothing attached and nothing
    # printed (`Opus.Programs.Terminal`), a day in every release; only a
    # test build reads it (`Prima.TestSeam.value/2`), and a test sets it so
    # the real timer ends a session in it.
    program_idle_ms: :seam,
    # How long a program's question to its person waits
    # (`Aqua.Loop.ask_wait_ms/0`), the watched call's day in every release;
    # only a test build reads it (`Prima.TestSeam.value/2`), and a test sets
    # it so the real timer ends a question in it.
    ask_wait_ms: :seam,
    # How long a person's press waits for its reply to be written
    # (`Aqua.Harness.Program`), 30 seconds in every release; only a test
    # build reads it (`Prima.TestSeam.value/2`), and a test sets it so a
    # press outlasts it.
    reply_wait_ms: :seam,
    # How long a confirmed change's page, its connection lost, has to come
    # back and make it (`PrismWeb.SystemLayer`), 30 seconds in every release;
    # only a test build reads it (`Prima.TestSeam.value/2`), and a test sets
    # it so the real timer ends the wait in it.
    asker_comes_back_ms: :seam,
    # The harness a program row's turn runs on (`Aqua.Harness.of/1`), the
    # program's in every release; only a test build reads it
    # (`Prima.TestSeam.value/2`), and a test stands a harness of its own
    # in to show that the engine holds for one it does not know.
    program_harness: :seam,
    # An OAuth provider a suite scripts (`Sanctum.Vault.OAuth`): a preset for
    # a hint no shipped preset holds and that preset's token endpoint, which
    # a code exchange and a refresh both reach, never replacing a shipped
    # one; only a test build reads it, so a release holds the shipped
    # presets alone.
    scripted_oauth_provider: :seam,
    # Compiled in by `config/test.exs` alone, shortening the transports'
    # retry backoff base (`Compendium.Transport.Retry`); never read at runtime.
    transport_retry_base_ms: :seam,
    # Compiled in by `config/test.exs` alone, shortening one directory
    # request's bound (`Sanctum.Directory.Client`); never read at runtime.
    directory_request_ms: :seam,
    # Set by `config/test.exs` alone, lengthening the decision log's
    # database budget (`Arca.DecisionLog`) so a slow audit write does not
    # close a sync test's one sandbox connection, and by the budget's own
    # tests, which wait out the production figure; a release never sets it.
    decision_log_budget_ms: :seam,
    # The test permission, `:prima`'s, compiled in by the test
    # configurations alone — `config/test.exs` and, for the Sanctum and
    # Arca islands, their own `config/config.exs`. It lets every test seam
    # run (`Prima.TestSeam.value/2`): the host's boot switches below and the
    # hooks a suite points at its stand-ins, Sanctum's (with its resolution
    # override and an issuance's generation snapshot) and Arca's claim, pool
    # and turns. Every release compiles them out.
    test_seams_permitted: :seam,

    # The sandboxed suite's boot switches, each on by default: the boot
    # gate's work, the database checks, the timers and watches, and the
    # recovery and status watch a sandbox connection cannot lend itself
    # to. Only a test build reads one (`Prima.TestSeam.value/2`), so a release runs
    # all of them whatever its configuration says.
    cron_scheduler_enabled: :seam,
    brain_cleanup_enabled: :seam,
    schedule_turns_enabled: :seam,
    crew_delivery_enabled: :seam,
    nudge_enabled: :seam,
    status_watch_enabled: :seam,
    execution_sweeper_enabled: :seam,
    execution_archive_watch_enabled: :seam,
    worker_watch_enabled: :seam,
    memory_enabled: :seam,
    tool_server_reconciler_enabled: :seam,
    provisioning_boot_enabled: :seam,
    retention_scheduler_enabled: :seam,
    database_checks_enabled: :seam,
    thread_recovery: :seam,

    # Arca's sandbox switches, each on by default: the member's claim on
    # its control-plane slot, the control plane's own pool and SQLite's
    # write turns, which the SQL sandbox cannot lend itself to. Only a test
    # build reads one (`Prima.TestSeam.value/2`), so a release claims its
    # slot, writes on its own pool and takes turns whatever its
    # configuration says.
    control_plane_claim_enabled: :seam,
    control_plane_pool: :seam,
    write_turn: :seam,

    # A boot switch with an in-code default; flipping it is a code change.
    telemetry_console_enabled: :default,

    # Values the code owns, read with its own default and set by no
    # deployment: the execution payload store, the shared subtree read's
    # concurrency, the shared cache's budgets, the tincture archive's
    # decompression ceiling, and a returning sign-in's wait on the cyfr.run
    # probe.
    execution_payload_store: :default,
    read_subtree_concurrency: :default,
    cache_max_binary_bytes: :default,
    tincture_max_decompressed_bytes: :default,

    # Operator-shaped, with nothing to set them from. Each has a sensible
    # in-code default, so this is a gap in reach, not a broken deployment.
    oci_max_blob_bytes: :missing_lever,
    webhook_max_body_bytes: :missing_lever,
    platform_ceiling: :missing_lever
  }

  @test_only_config_key_classes %{
    # The namespace cache's bound (`Sanctum.Namespace`), its code's own in
    # every release, which reads no setting for it; the suite turns it off.
    namespace_cache_ttl_ms: :seam,
    # The caller memo's bound (`Sanctum.Caller`), its code's own 2 s in
    # every release, which reads no setting for it; the suite turns the
    # memo off.
    caller_memo_ttl_ms: :seam,
    # The registry probe's switch, read by `Compendium.Provider.status/0`;
    # only a test build reads it (`Prima.TestSeam.value/2`), so a release probes.
    registry_health_probe: :seam,
    # The tincture pipelines' rate ceiling the suite raises
    # (`CyfrWeb.Plugs.TinctureRateLimit`); only a test build reads it
    # (`Prima.TestSeam.value/2`), so a release meters at each pipeline's own ceiling.
    tincture_rate_limit_max: :seam
  }

  @doc """
  What every application key the code reads and no configuration file
  declares is.

  Four classes: `:operator`, a real lever `config/runtime.exs` reads a
  `CYFR_*` variable into; `:default`, a value the code owns; `:seam`, a
  test hook deliberately not published in `runtime.exs`; and
  `:missing_lever`, a knob that reads like an operator's and has no
  variable to set it with — the honest record of the gap, not an
  endorsement. A key is an atom read at runtime, which no compiler sees.
  A fifth class, `:machine`, is the machine settings' and is computed
  from their roster (`config_key_classes/1`).
  """
  @spec config_key_classes() :: %{atom() => atom()}
  def config_key_classes, do: @config_key_classes

  @doc """
  `config_key_classes/0` with the machine settings' keys classed
  `:machine`: the `{application, key}` pairs in `settings`, which the
  machine settings (`Cyfr.Platform.Settings.Roster.machine/0`) are written
  under, within the schema's applications.

  The caller reads the roster and hands it in: this catalog is a boundary
  of its own beside the host's and names none of the host's modules, so
  the class is computed where the roster can be read, and held equal to it
  there, rather than copied here as a second list.
  """
  @spec config_key_classes([{atom(), atom()}]) :: %{atom() => atom()}
  def config_key_classes(settings) when is_list(settings) do
    for {app, key} <- settings,
        app in config_applications(),
        into: @config_key_classes,
        do: {key, Map.get(@config_key_classes, key, :machine)}
  end

  @doc "The same, for keys only `config/test.exs` declares."
  @spec test_only_config_key_classes() :: %{atom() => atom()}
  def test_only_config_key_classes, do: @test_only_config_key_classes

  @doc """
  The applications whose keys this schema covers. Alphabetical, which also
  keeps a three-atom list beginning `:cyfr` out of the tree — the
  telemetry roster reads one as an event name.
  """
  @spec config_applications() :: [atom()]
  def config_applications, do: [:arca, :cyfr, :prima, :sanctum]

  @doc """
  The keys `declared` names under an application that `scanned` never
  reads under that application.

  A configuration file that sets `:arca, :some_key` while the code reads
  `:cyfr, :some_key` sets nothing: the umbrella build reads the root
  file, an application's own build reads its own, and a key in the wrong
  one of them is inert in both. A name-keyed roster cannot see it, because
  by name the key is declared.
  """
  @spec unread_config_keys(named_keys :: [{String.t(), String.t()}], scanned()) ::
          [{String.t(), String.t()}]
  def unread_config_keys(declared, scanned) do
    read = config_pairs_read(scanned)

    declared
    |> Enum.reject(&MapSet.member?(read, &1))
    |> Enum.sort()
  end

  @config_pair ~r/Application\.(?:get_env|fetch_env!?|compile_env!?)\(\s*:([a-z_]+),\s*:([a-z_0-9]+)/

  # Every `{application, key}` pair `scanned` reads by a literal name, as
  # the names it spells: a key the scan finds in a module that is not
  # loaded has no atom, and the checks report exactly such keys.
  defp config_pairs_read(scanned) do
    for {_path, lines} <- scanned,
        code = Enum.map_join(lines, "\n", &elem(&1, 0)),
        [app, key] <- Regex.scan(@config_pair, code, capture: :all_but_first),
        into: MapSet.new(),
        do: {app, key}
  end

  @doc """
  Every key of this repository's three applications that `scanned` reads,
  by its name.
  """
  @spec config_keys_read(scanned()) :: MapSet.t(String.t())
  def config_keys_read(scanned) do
    applications = Enum.map(config_applications(), &Atom.to_string/1)

    for {app, key} <- config_pairs_read(scanned),
        app in applications,
        into: MapSet.new(),
        do: key
  end

  @doc """
  The keys `scanned` reads that no configuration file declares and this
  schema does not classify, by name.

  `declared` is `%{key => [file, …]}`, each key by its name.
  """
  @spec config_violations(scanned(), %{String.t() => [String.t()]}) :: [String.t()]
  def config_violations(scanned, declared) do
    declared = for {key, [_ | _]} <- declared, into: MapSet.new(), do: key
    classified = MapSet.new(Map.keys(@config_key_classes), &Atom.to_string/1)

    scanned
    |> config_keys_read()
    |> Enum.reject(&(MapSet.member?(declared, &1) or MapSet.member?(classified, &1)))
    |> Enum.sort()
  end

  # ---------------------------------------------------------------------------
  # 5. The ports, and the behaviours that are not ports
  # ---------------------------------------------------------------------------

  # Each port is installed the one way: its declaring module's
  # `install!/1` writes `{Module, :impl}` into `:persistent_term`, its
  # `impl!/0` reads it and raises `Module.NotInstalledError` when nothing
  # was written, and `Cyfr.Application.start/2` is the one caller of
  # `install!/1`, from literals, before its supervisor starts.
  @boot_writer "Cyfr.Application"
  @boot_file "apps/cyfr/lib/cyfr/application.ex"

  @ports [
    %{
      behaviour: "Prima.Caps",
      what: "the storage and counted cap decision",
      declared_by: :prima,
      implemented_by: "Sanctum.Tenancy.Caps",
      written_at_boot_by: @boot_writer
    },
    %{
      behaviour: "Sanctum.Consent.Entries",
      what:
        "entry facts for the gate's stream admission and a new shared thread's canvas, " <>
          "and filling an athanor",
      declared_by: :sanctum,
      implemented_by: "Compendium.ConsentFacts",
      written_at_boot_by: @boot_writer
    },
    %{
      behaviour: "Sanctum.Proxy",
      what: "proxied tool resolution",
      declared_by: :sanctum,
      implemented_by: "Opus.ToolServers.Proxy",
      written_at_boot_by: @boot_writer
    },
    %{
      behaviour: "Opus.Packs",
      what: "the packs a program session mounts",
      declared_by: :opus,
      implemented_by: "Aqua.Files.Packs",
      written_at_boot_by: @boot_writer
    },
    %{
      behaviour: "Arca.Storage.UnitLocator",
      what: "where a storage unit's bytes live",
      declared_by: :arca,
      implemented_by: "Compendium.EntryPath and Aqua.Files.Path",
      written_at_boot_by: @boot_writer
    },
    %{
      behaviour: "Cyfr.Instances.Resolver",
      what: "which CYFR a route reaches, and whether the machine is ready",
      declared_by: :cyfr,
      implemented_by: "Cyfr.Instances.Configured",
      written_at_boot_by: @boot_writer
    }
  ]

  @doc """
  The six ports of `ARCHITECTURE.md`, and only these. A seventh is an
  architecture change. A port's implementation is written at boot and read
  from `:persistent_term`, so Boundary sees no edge from the declaring
  module to it.
  """
  @spec ports() :: [map()]
  def ports, do: @ports

  # The admission entries: every site that decides a request before, or
  # instead of, the gate, and so records the decision itself. Each row is
  # the deciding module, the function (a plug's `call/2`, a controller
  # action, a gate head, a server's message handler), the plane its
  # refusals are recorded on, and the origin of the context it builds
  # (`Prima.Origin`): `:inherits` for an in-chain entry, whose context
  # carries its root's, and `:none` for one that builds no context.
  # `CyfrWeb.Plugs.CallIdentity` is not a row: it mints the identity and
  # decides nothing. Which function decides is behaviour, not a reference,
  # so no compiler sees it.
  @admission_entries [
    # The gate's heads: refusals made before its own checks and identity.
    # The external head takes the context its surface built.
    %{module: Sanctum.Gate, site: :call_external, plane: :external, origin: :none},
    %{module: Sanctum.Gate, site: :call_in_chain, plane: :in_chain, origin: :inherits},
    %{module: Sanctum.Gate, site: :call_in_turn, plane: :in_chain, origin: :inherits},
    # The gate's stream entry: an open is decided and recorded there, and
    # MCP `subscriptions/listen` admits through it.
    %{module: Sanctum.Gate, site: :open_stream, plane: :external, origin: :none},
    # The JSON-RPC router's pre-gate refusals: a request naming no tool or
    # an unknown one, a read naming no resource, an unknown method.
    %{module: Emissary.MCP.Router, site: :dispatch, plane: :external, origin: :programmatic},
    # The MCP transport: a batch, a method the endpoint does not serve, an
    # authorization refusal raised in the request process.
    %{module: Emissary.Web.MCPController, site: :handle, plane: :external, origin: :none},
    %{
      module: Emissary.Web.MCPController,
      site: :method_not_allowed,
      plane: :external,
      origin: :none
    },
    # The MCP pipeline's plugs, after routing. The authenticating plug
    # builds the context of the HTTP API and MCP, whatever credential it
    # holds.
    %{module: CyfrWeb.Plugs.Authenticate, site: :call, plane: :external, origin: :programmatic},
    %{module: CyfrWeb.Plugs.FrameRequest, site: :call, plane: :external, origin: :none},
    %{module: CyfrWeb.Plugs.ApiOrigin, site: :call, plane: :external, origin: :none},
    %{module: CyfrWeb.Plugs.ApiRateLimit, site: :call, plane: :external, origin: :none},
    %{
      module: Emissary.Web.Plugs.MCPRequestMetadata,
      site: :call,
      plane: :external,
      origin: :none
    },
    # The ingress: a request no opening admits, its gate shut by a lost
    # lease or no opening live, is the lost lease's admission refusal,
    # class not_owner, recorded before the endpoint reads anything.
    %{
      module: CyfrWeb.Ingress,
      site: :call,
      plane: :external,
      origin: :none
    },
    # The tincture routes' rate limit.
    %{module: CyfrWeb.Plugs.TinctureRateLimit, site: :call, plane: :external, origin: :none},
    # The tincture data routes: a request with no frame credential, a
    # credential that no longer stands, an undeclared operation, a canvas
    # off its own path, and the per-frame limits. A frame's call is an
    # interactive admission. A stream connection's upgrade admits nothing
    # and builds no context: it refuses a request that is no upgrade, and
    # the connection admits each subscription (`Emissary.Web.FrameSocket`).
    # `Emissary.Web.TinctureController` serves a private tincture version's
    # files under the asset credential, its pipeline mints no call
    # identity, and it is no entry, as the canvas's page is not.
    %{
      module: Emissary.Web.TinctureDataController,
      site: :invoke,
      plane: :external,
      origin: :interactive
    },
    %{
      module: Emissary.Web.TinctureDataController,
      site: :system_action,
      plane: :external,
      origin: :interactive
    },
    %{
      module: Emissary.Web.TinctureDataController,
      site: :socket,
      plane: :external,
      origin: :none
    },
    %{
      module: Emissary.Web.TinctureDataController,
      site: :canvas_socket,
      plane: :external,
      origin: :none
    },
    # A frame's stream connection: each subscription it refuses before the
    # gate, and a message that does not read.
    %{module: Emissary.Web.FrameSocket, site: :handle_in, plane: :external, origin: :interactive},
    # The webhook route: the caller the row establishes, its signature,
    # its idempotency key and its rate limit.
    %{module: Emissary.Web.WebhookController, site: :invoke, plane: :external, origin: :webhook},
    %{
      module: CyfrWeb.Plugs.VerifyWebhookSignature,
      site: :call,
      plane: :external,
      origin: :none
    },
    %{module: CyfrWeb.Plugs.WebhookIdempotency, site: :call, plane: :external, origin: :none},
    %{module: CyfrWeb.Plugs.WebhookRateLimit, site: :call, plane: :external, origin: :none},
    # The execution-events stream: an execution the caller may not read (or
    # that does not exist), an unauthenticated caller, and the stream limit.
    %{
      module: Emissary.Web.ExecutionEventsController,
      site: :stream,
      plane: :external,
      origin: :none
    },
    # The OAuth callback, which completes a `vault.authorize` the gate
    # admitted: a state no admission left, a provider's denial, and the
    # grant's refusals once the originating context's standing is read
    # again.
    %{
      module: Emissary.Web.OAuthCallbackController,
      site: :callback,
      plane: :external,
      origin: :none
    },
    # The browser's sign-in, which establishes a person's sign-in or
    # completes it rather than act under a context the gate admitted: the
    # ticket that sets a sign-in's session cookie and a device's unlock
    # ticket. The browser's sign-out decides nothing and is no entry.
    # Cyfr's boundary does not depend on PrismWeb, so these rows name their
    # controllers by string, as this module's other rosters name PrismWeb's.
    %{
      module: Module.concat(["PrismWeb", "PasskeyController"]),
      site: :complete,
      plane: :external,
      origin: :none
    },
    %{
      module: Module.concat(["PrismWeb", "DeviceUnlockController"]),
      site: :redeem,
      plane: :external,
      origin: :none
    },
    # The pre-session throttle on the routes whose pipeline mints a call
    # identity: restore, the OAuth callback, a device's certificate
    # renewal, and the browser's sign-in.
    %{module: CyfrWeb.Plugs.AuthRateLimit, site: :call, plane: :external, origin: :none},
    # The scheduler's fire: its own admission is the occurrence claimed
    # under a held generation, and a run admission refusal is that fire's
    # failed completion.
    %{
      module: Opus.Schedules.Scheduler,
      site: :handle_info,
      plane: :external,
      origin: :schedule
    },
    # The HostAPI's in-chain entry: a tool call whose attempt refuses it
    # before any chain exists.
    %{module: Opus.Host.Children, site: :call, plane: :in_chain, origin: :inherits},
    # The device channel: a paired device's connection proof and each
    # discrete intent it sends, a person acting on an interactive surface.
    %{
      module: Emissary.Web.DeviceChannel,
      site: :handle_in,
      plane: :external,
      origin: :interactive
    }
  ]

  @typedoc """
  The origin an admission entry gives the context it builds: a
  `Prima.Origin`, `:inherits` for an in-chain entry, whose context carries
  its root's, or `:none` for one that builds no context.
  """
  @type admission_origin :: Prima.Origin.t() | :inherits | :none

  @doc """
  The admission entries: every site that decides a request before, or
  instead of, the gate, and records the decision itself — one
  `%{module, site, plane, origin}` row per entry. Host owns the roster;
  the seam test drives each row to its refusal and finds exactly one
  decision.
  """
  @spec admission_entries() :: [
          %{
            required(:module) => module(),
            required(:site) => atom(),
            required(:plane) => :external | :in_chain,
            required(:origin) => admission_origin()
          }
        ]
  def admission_entries, do: @admission_entries

  @doc "Every behaviour name Sanctum may declare: a port's."
  @spec sanctum_behaviours() :: [String.t()]
  def sanctum_behaviours do
    Enum.sort(for p <- @ports, p.declared_by == :sanctum, p.behaviour != nil, do: p.behaviour)
  end

  @doc """
  Each port's one installation: the call that writes its implementation
  and the file it is written in, as `{behaviour, call, file}`, in the
  order the boot writes them.
  """
  @spec boot_writes() :: [{String.t(), String.t(), Path.t()}]
  def boot_writes,
    do: for(p <- @ports, do: {p.behaviour, p.behaviour <> ".install!(", @boot_file})

  # ---------------------------------------------------------------------------
  # 6. The actor construction paths
  # ---------------------------------------------------------------------------

  @actor_paths [
    %{
      path: "Sanctum.Context.actor/1",
      file: "apps/sanctum/lib/sanctum/context.ex",
      reason:
        "the projection of an established context, and the only way a request's " <>
          "actor is made. `scope` travels as it stands and `system` is " <>
          "`auth_method == :system`; a hand-assembled actor could claim either."
    },
    %{
      path: "Prima.Actor.system/1",
      file: "apps/prima/lib/prima/actor.ex",
      reason:
        "the control plane acting as itself, for work no caller asked for. It carries " <>
          "no tenant and no person, and its authority is the `system` flag rather than " <>
          "a credential someone presented."
    },
    %{
      path: "Prima.Actor.in_athanor/2",
      file: "apps/prima/lib/prima/actor.ex",
      reason:
        "row work inside one athanor for a caller established by other means than a " <>
          "context — a MAC-verified host call naming its attempt, a schedule's own " <>
          "occurrence row, a recovery scan already narrowed to one athanor. The " <>
          "athanor and nothing else: `scope: :athanor`, `system: false`."
    },
    %{
      path: "Sanctum.VaultReader.tenant_actor/2",
      file: "apps/sanctum/lib/sanctum/vault_reader.ex",
      reason:
        "private, and inside the layer that owns tenancy: `usable/4`, `unseal_for/4` " <>
          "and `unseal_disclosed/3` are reached by host-side callers that hold a " <>
          "resolved tenant and no context. It names the tenant it was already given " <>
          "and widens nothing."
    }
  ]

  @doc """
  Every way a `%Prima.Actor{}` is constructed in production code, with the
  reason for each.

  There are four. Each is defensible and in the right layer, and four is
  how you get six — so a fifth is argued for here before it appears.
  """
  @spec actor_paths() :: [map()]
  def actor_paths, do: @actor_paths

  # ---------------------------------------------------------------------------
  # 6b. The system responsibilities
  # ---------------------------------------------------------------------------

  @system_responsibilities [
    %{
      responsibility: "retire execution work under its stored grant",
      modules: ~w(
        Sanctum.ExecutionStanding Opus.Record Opus.Lapse Aqua.Tape
      ),
      check: "Sanctum.ExecutionStanding.stamp_only/1",
      reason:
        "a failure, a cancel, a lease lapse and the sweep's cancellation of an " <>
          "archived athanor's work end an admitted execution without asking whether " <>
          "its grant still stands: the attempt must carry the grant's stored stamp " <>
          "and be the current one, and the server must hold its slot, but retiring " <>
          "work its athanor no longer admits is exactly when these run. None of them " <>
          "can report success, and none can write over a successor's attempt. A " <>
          "completion, new output, a renewal, a resume and a recovery each need the " <>
          "grant to stand (`Sanctum.ExecutionStanding.verify/2`)."
    },
    %{
      responsibility: "resolve an inbound webhook delivery's slug before any caller is known",
      modules: ~w(
        Sanctum.Webhook CyfrWeb.Plugs.WebhookRateLimit
        CyfrWeb.Plugs.VerifyWebhookSignature
      ),
      check: "Sanctum.Webhook.resolve_ingress/2",
      reason:
        "a webhook delivery authenticates by its signature, not by a caller: the slug " <>
          "it is posted to is the only thing that names the row, so the lookup reads " <>
          "across tenants by that one indexed column, and the athanor every later step " <>
          "is scoped by is the one read off the row. The rate limiter reads it to pick " <>
          "a bucket and the signature plug to verify. Its secrets are opened only by " <>
          "that verification, and the function that opens them leaves the connection " <>
          "once it is done."
    },
    %{
      responsibility: "probe that storage still takes a write, before any caller is known",
      modules: ~w(Emissary.Web.HealthController Arca),
      check: "Arca.Storage.authorize_path/2",
      reason:
        "the readiness probe is anonymous and asks whether the store still takes a " <>
          "write, so it runs before any caller is known and in no athanor: `ready/2` " <>
          "puts one fixed key under the global `system/` root " <>
          "(`system/health/.write_probe`) and deletes it again, under " <>
          "the platform's internal context, whose system actor is the only kind " <>
          "`Arca.Storage.authorize_path/2` opens a global root to. `Arca` runs that " <>
          "check on every put and delete. The probe names no tenant path and reads " <>
          "nothing back, and its one key means a stranded write is overwritten, never " <>
          "accumulated."
    },
    %{
      responsibility: "reconcile storage projections before any caller is known",
      modules: ~w(Arca.StorageProjectionChanges Compendium.ProjectionReconciler Aqua.Files.Index),
      check: "Arca.StorageProjectionChanges.pending_athanors/2",
      reason:
        "the athanor's entries and Aqua's agent index must catch up with a change whose " <>
          "writer died or whose notification was lost, and nobody is asking yet: the " <>
          "reconciler's recovery, in the entries' process and the index's alike, reads, " <>
          "under the platform-scope actor alone, which athanors hold a seeded root " <>
          "whose projection is behind its epoch — one column of " <>
          "the root rows and nothing of any tenant's content. Every athanor it names is " <>
          "then reconciled inside that athanor's own context, and every replacement is " <>
          "checked against the generations it read, so a recovery can do no more than a " <>
          "reader of that athanor would."
    },
    %{
      responsibility:
        "apply each active athanor's retention policy on the server's cadence, with no caller",
      modules: ~w(Cyfr.RetentionScheduler),
      check: "Arca.Retention.cleanup_athanor/2",
      reason:
        "retention deletes what each athanor's own settings say it no longer keeps and " <>
          "archives the threads they say have gone quiet, and " <>
          "nobody asks for it: the scheduler, holding the server's retention claim and its " <>
          "slot, walks the athanors the identity domain names active, asks again before " <>
          "each, and hands the storage layer one actor per athanor — the server's, narrowed " <>
          "to that athanor, reading and writing storage and nothing else. The storage " <>
          "layer refuses any other actor, and refuses the whole athanor when its settings " <>
          "are corrupt or cannot be read. An archived athanor is passed over, so its " <>
          "records freeze with it."
    },
    %{
      responsibility: "Host purges null-tenant decision rows under its held claim",
      modules: ~w(Cyfr.RetentionScheduler),
      check: "Sanctum.Decisions.purge_global/2",
      storage: "Arca.DecisionLog.purge_global/2",
      reason:
        "a decision refused before any caller or tenant was established is appended " <>
          "with no athanor, so no athanor's retention reaches it and no tenant reads it: " <>
          "the scheduler's `decisions_global` step, holding the server's retention claim " <>
          "and its slot, deletes those rows once they are older than " <>
          "CYFR_DECISION_RETENTION_DAYS, through Sanctum's decision record, the rows' one " <>
          "reader. The storage layer takes only the platform's own " <>
          "system actor for it and matches only rows without an athanor, so the purge " <>
          "can reach no athanor's decisions, which go with the athanor or its own policy."
    }
  ]

  @doc """
  Every write the server makes on work whose standing it does not
  require, and every read it makes before any caller is known, with the
  modules that make it, the check they pass in place of the standing one,
  and why. A check that reaches storage through its module names the
  storage function (`storage`), which no other module reaches. A new one
  is argued for here before it appears. Boundary admits a system-scope
  call like any other: what it may do is the check, not the edge.
  """
  @spec system_responsibilities() :: [map()]
  def system_responsibilities, do: @system_responsibilities

  # ---------------------------------------------------------------------------
  # 8. The filesystem seam
  # ---------------------------------------------------------------------------

  @filesystem_seam %{
    owner: "Arca.Storage",
    from: "apps/*/lib/**/*.ex",
    exempt: ["*/arca/adapters/*", "apps/arca/lib/arca/storage.ex"],
    entire_module: ~r/arca:bypass-ok=[A-E] — entire module/,
    marker: ~r/arca:bypass-ok=[A-E](?!\w)/,
    window: 4,
    call:
      ~r/(^|[^A-Za-z0-9_.])File\.[a-z]|Path\.wildcard|(^|[^A-Za-z0-9_]):(file|filelib|erl_tar|prim_file)\./,
    reason:
      "file and blob I/O goes through `Arca.Storage`, so the local filesystem and a " <>
        "configured object store behave alike. A direct call fits one of the bypass " <>
        "groups `Arca.Storage` documents and names it in a comment: the marker on the " <>
        "call's line or within the window above it, or once for a module whose every call is " <>
        "sandbox or compile-time work. The adapters and the behaviour itself are the " <>
        "seam, not callers of it. A filesystem call is a call into Elixir and OTP, " <>
        "which no boundary declares or refuses."
  }

  @typedoc """
  A scanned tree with each file's comments beside its code lines, as
  `{path, comments, code_lines}`, both `[{text, n}]` as
  `Prima.Test.CodeLines` reads them. The seam's marker is a comment, which
  the code-line view drops, so the marker is read from the comments and
  the calls from the code lines: a marker's words in a string or a
  document are not a marker.
  """
  @type texts :: [{Path.t(), [{String.t(), pos_integer()}], [{String.t(), pos_integer()}]}]

  @doc """
  The storage seam: every file under `from` whose path matches no
  `exempt` pattern (`*` spans any characters, `/` included, as in a shell
  `case`) and whose comments carry no `entire_module` marker makes a
  direct filesystem call — a code line `call` matches — only with a
  comment matching `marker` on that line or on one of the `window` lines
  above it.
  """
  @spec filesystem_seam() :: map()
  def filesystem_seam, do: @filesystem_seam

  # Whether the seam exempts the whole file, by where it is or by what a
  # comment of it says.
  defp filesystem_exempt?(path, comments) do
    Enum.any?(@filesystem_seam.exempt, &shell_match?(&1, path)) or
      module_marked?(comments)
  end

  defp module_marked?(comments),
    do: Enum.any?(comments, fn {text, _n} -> text =~ @filesystem_seam.entire_module end)

  @doc """
  The direct filesystem calls in `tree` that no marker covers, each
  rendered as `path:line: code`.
  """
  @spec filesystem_violations(texts()) :: [String.t()]
  def filesystem_violations(tree) do
    %{call: call, marker: marker, window: window} = @filesystem_seam

    for {path, comments, lines} <- tree,
        not filesystem_exempt?(path, comments),
        marked = marked_lines(comments, marker),
        {line, n} <- lines,
        line =~ call,
        not Enum.any?((n - window)..n//1, &MapSet.member?(marked, &1)),
        do: "#{path}:#{n}: #{String.trim(line)}"
  end

  @doc """
  The exemptions the row names that exempt no file in `tree`: each
  `exempt` pattern no path matches, and the `entire_module` marker's
  pattern when no file's comment carries it.
  """
  @spec stale_filesystem_exemptions(texts()) :: [String.t()]
  def stale_filesystem_exemptions(tree) do
    %{exempt: exempt, entire_module: entire_module} = @filesystem_seam

    patterns =
      for pattern <- exempt,
          not Enum.any?(tree, fn {path, _comments, _lines} -> shell_match?(pattern, path) end),
          do: pattern

    marked? = Enum.any?(tree, fn {_path, comments, _lines} -> module_marked?(comments) end)
    if marked?, do: patterns, else: patterns ++ [Regex.source(entire_module)]
  end

  defp marked_lines(comments, marker) do
    for {text, n} <- comments, text =~ marker, into: MapSet.new(), do: n
  end

  defp shell_match?(pattern, path) do
    body = pattern |> String.split("*") |> Enum.map_join(".*", &Regex.escape/1)
    Regex.match?(Regex.compile!("\\A" <> body <> "\\z"), path)
  end
end
