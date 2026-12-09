# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.BoundaryDeclarationsTest do
  @moduledoc """
  The `use Boundary` declarations of `arca`, `sanctum` and `cyfr`, read
  from their source and held to the architecture: every module belongs to
  exactly one boundary, each boundary's `deps` is the settled edge set,
  no boundary switches a check off, the one exception is the console's,
  and what Arca, Sanctum and each domain export is the facade
  roster's entries (`test/support/facade_roster.exs`) plus the additions
  rostered here, each with its reason. Nothing under `apps`, `tests`,
  `scripts` or `.github` reads the untracked design material beside the
  checkout.

  The Boundary compiler enforces the declarations in the dev build
  (`mix compile --force --warnings-as-errors`); this test pins what they
  say, so a widened edge or a new export is a reviewed change here.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @apps ~w(arca sanctum cyfr)

  # The composition set: what the composition root may name to wire it.
  @composition [
    Arca,
    Sanctum,
    Cyfr,
    Compendium,
    Aqua,
    Opus,
    Emissary,
    Prism,
    PrismWeb,
    CyfrWeb,
    CyfrWeb.Endpoint
  ]

  @deps %{
    Arca => [],
    Sanctum => [Arca],
    Cyfr => [Sanctum, Arca],
    # The composition root installs Emissary's web layer's participants.
    Cyfr.Application => @composition ++ [Emissary.Web],
    # The endpoint plugs the root router and answers `/mcp` parser
    # failures in the MCP adapter's JSON-RPC renderer.
    CyfrWeb.Endpoint => (@composition -- [CyfrWeb.Endpoint]) ++ [CyfrWeb.Router, Emissary.Web],
    # The router expands each adapter's route provider, whose routes name
    # the adapter's controllers and plugs. The endpoint plugs the router,
    # so the router cannot name the endpoint.
    CyfrWeb.Router =>
      (@composition -- [CyfrWeb.Endpoint]) ++ [Emissary.Router, Emissary.Web, Prism.Router],
    CyfrWeb => [Sanctum, Arca, Cyfr],
    Compendium => [Cyfr, Sanctum, Arca],
    Opus => [Compendium, Cyfr, Sanctum, Arca],
    Aqua => [Compendium, Opus, Cyfr, Sanctum, Arca],
    Emissary => [Sanctum, Arca, Cyfr, Opus, CyfrWeb],
    Emissary.Web => [Emissary, Sanctum, Arca, Cyfr, Compendium, Opus, CyfrWeb],
    Emissary.Router => [],
    Prism => [Sanctum, Arca, Cyfr, Compendium, Aqua, Opus, CyfrWeb],
    Prism.Router => [],
    PrismWeb => [Prism, CyfrWeb, Sanctum, Arca, Cyfr, Compendium, Aqua, Opus],
    Cyfr.Mix => [Sanctum],
    Cyfr.Boundaries => [
      Sanctum,
      Opus,
      Emissary,
      Emissary.Router,
      Emissary.Web,
      Prism.Router,
      CyfrWeb,
      CyfrWeb.Router
    ]
  }

  @top_level [
    Cyfr.Application,
    CyfrWeb.Endpoint,
    CyfrWeb.Router,
    Emissary.Web,
    Emissary.Router,
    Prism.Router,
    Cyfr.Mix,
    Cyfr.Boundaries
  ]

  # Compile-time route verification in the console needs the root router
  # and endpoint, and the root names the console: an edge either way is a
  # cycle, so this is the one boundary exception.
  @dirty_xrefs %{PrismWeb => [CyfrWeb.Endpoint, CyfrWeb.Router]}

  # Exports beyond the facade manifest's rows, each group with its reason.
  @export_additions %{
    Arca => [
      {~w(ApiKeyStorage Athanors ConsentProofStorage ConsentStorage DecisionLog
          DecisionLog.AuditFailure Doors FrameCredentials McpLog PairedClients
          ProfileStorage ProviderCredentialStorage Questions RegistryTokenStorage
          SessionStorage ShareUsage SharedMessages SharedThreadMembers SharedThreads Shares
          Users VaultStorage WebhookStorage),
       "the security rows, which Sanctum reads; that no other layer reads them is " <>
         "`Cyfr.Boundaries`' security row"},
      {~w(DeviceCertificates DirectoryHeads
          Invitations PendingConfirmations PersonIdentities
          RequestRateWindows),
       "the identity, device, confirmation, " <>
         "admission invitation and pre-authentication rate rows Sanctum " <>
         "reads; that no other layer reads them is " <>
         "`Cyfr.Boundaries`' security row"},
      {~w(AgentRevisions AgentStorage BudgetReservations BuildRecords Cache Cache.Keys
          CipherRotation EntryStorage ConsumerReceipts ControlPlane CredentialBindings
          CronSchedule Execution ExecutionAttempts ExecutionEvents ExecutionPayloads
          ExecutionStanding Health JobClaims McpServerStorage MemoryRecord Outbox Overlay
          PolicyLog
          ProvisioningClaims RateWindows RecordSink ScheduleOccurrences SecurityTransitions
          ServerMetaStorage Storage StorageProjectionChanges StorageProjectionRoots TenantTables
          ThreadStorage TurnStorage Usage VaultDefaults
          WebhookDeliveryStorage),
       "the storage, lease, claim, outbox and cache facades the layers above call downward"},
      {~w(Cache.Epoch),
       "the cache's one epoch rule, which Sanctum's shape derivation and Compendium read " <>
         "beside Cache and Cache.Keys"},
      {~w(InstallationClaims), "whether this CYFR is set up, which Sanctum's setup check reads"},
      {~w(Instance Instance.Target),
       "one opening's file, which the host's owner starts as a piece of each opening"},
      {~w(Instance.Offline),
       "a maintenance command's hands on one CYFR's file, which the release's tasks reach " <>
         "with no opening running"},
      {~w(StorageReserve),
       "the storage reserve's latch, which the host's monitor sets and Sanctum's gate reads"},
      {~w(ObjectRevisions),
       "the guest objects' generations, whose paths the guest storage door tells apart so " <>
         "a write's store call takes the generation its intent marked"},
      {~w(Providers.Records),
       "the records door the gate's resources read through, whose execution and policy-log " <>
         "projections the request log's correlation renders with"},
      {~w(Repo.Errors), "the row plane's error convention, which callers rescue by"},
      {~w(SchemaFingerprint AuditHandler Storage.UnitLocator),
       "the composition root and the release task: the schema check, the audit " <>
         "handler and the overlay port it installs"}
    ],
    Sanctum => [
      {~w(ApiKey Authority Authority.BudgetCounter BearerToken Caller
          Cipher Cipher.Rotation ClientIp Consent.Loader Consent.Proof
          Consent.RegistrationBinding Consent.ShapeDerivation Consent.ShapeDiff Context
          Door Door.Store Egress ExecutionStanding Namespace Network Notify
          Policy.Enforcement PolicyLog Provisioning Session SignIn Tenancy Tenancy.Athanors
          Tenancy.Users TinctureAuth ToolServerDigest Unauthorized
          UnauthorizedError Vault Vault.OAuthGrant VaultReader),
       "the identity, authority, consent and vault entries the layers above call " <>
         "downward, each rostered for its callers in `Cyfr.Boundaries`' surface rows"},
      {~w(Link),
       "the device list's roster, which the tunnel listener, its control channel, the " <>
         "console and the declared restore's commit read, rostered in `Cyfr.Boundaries`"},
      {~w(DeviceUnlock),
       "a protected device's enrollment, unlock ticket, lock and storage report, which the " <>
         "enrollment ingress, the device channel and the unlock page call, each rostered " <>
         "for its callers in `Cyfr.Boundaries`' surface rows"},
      {~w(Newcomer),
       "the setup page's first-person admission, rostered for its callers in " <>
         "`Cyfr.Boundaries`' surface rows"},
      {~w(Consent.Entries Proxy Tenancy.Caps),
       "the ports the composition root installs: entry facts, proxied tool " <>
         "resolution and the storage cap"},
      {~w(Catalog Gate.Supervisor),
       "the composition root loads the table and starts the gate, and the layers above " <>
         "read the table on the catalog itself, never through a second name"},
      {~w(Catalog.NotLoadedError),
       "the operation table's refusal to be read before boot, which the readiness probe " <>
         "answers as not written"},
      {~w(Refusals),
       "the gate's refusal classification and renderer, which the layers above answer " <>
         "a refusal with"},
      {~w(Streams),
       "the subject a stream's opening admits, which a canvas's acts on cards read their " <>
         "thread's cards for, rostered for its callers in `Cyfr.Boundaries`' surface rows"},
      {~w(Directory.Client IdentityFreshness),
       "the directory client and identity freshness, which the identity domain composes " <>
         "and the host's suites drive"},
      {~w(Consent.Accounts),
       "the assistant's read of which named accounts an app's own ingress binds and " <>
         "which entry a name resolves to, never a value, never a write"},
      {~w(Handle),
       "the allowlist's read of the account a name names before it asks to confirm a " <>
         "deny, which writes no entry, rostered for it in `Cyfr.Boundaries`' surface rows"},
      {~w(Invitations),
       "the invitation page's read of who invited and to which athanor, before any " <>
         "ceremony, rostered for it in `Cyfr.Boundaries`' surface rows"},
      {~w(Mount),
       "a login entry's mount and its home, which the programs controller and Emissary's " <>
         "stdio servers and reconciler read, never material, each rostered for its " <>
         "callers in `Cyfr.Boundaries`' surface rows"},
      {~w(SharedThreads),
       "a shared thread read under the person's own seat: the download's seat check, the " <>
         "assistant's excerpt and say-aloud, and the people a person shares a thread with, " <>
         "rostered for their callers in `Cyfr.Boundaries`' surface rows"}
    ],
    Compendium => [
      {~w(EntryPath ConsentFacts), "the port implementations the composition root installs"},
      {~w(ProjectionReconciler),
       "the reconciler another domain's projection is handed to: Aqua's agent index " <>
         "implements its behaviour and starts a process of it, rostered in " <>
         "`Cyfr.Boundaries`' surface rows"},
      {~w(Supervisor), "the tree the composition root starts"}
    ],
    Opus => [
      {~w(Packs), "the port the composition root installs, which Aqua's packs implement"},
      {~w(Keys Schedules.Scheduler Supervisor),
       "the worker root the composition root mints and the trees it starts"},
      {~w(Host.Children), "an admission entry `Cyfr.Boundaries` rosters"},
      {~w(Programs Programs.Definition Programs.Session Programs.StatusRedaction),
       "the programs controller and its session client, which Emissary's servers and " <>
         "the console's program terminal call downward, rostered in `Cyfr.Boundaries`"},
      {~w(Programs.Words),
       "the words a person typed after a program's command, which the gate's open " <>
         "wraps as they enter so no status or crash report prints them"},
      {~w(Brain),
       "the holder of a program used as a brain, whose session Aqua's program harness " <>
         "(`Aqua.Harness.Program`) opens, writes and reads, rostered in `Cyfr.Boundaries`"},
      {~w(Browser),
       "Aqua's browser's holder, which the assistant's browser tool acts through and the " <>
         "workspace's browser view shows the person's windows through, rostered for both in " <>
         "`Cyfr.Boundaries`' surface rows"}
    ],
    Aqua => [
      {~w(Supervisor), "the tree the composition root starts"},
      {~w(Files.Index Files.Packs Files.Path Files.Seed),
       "the modules the composition root names: the agent index's process, the packs " <>
         "port's implementation, the unit locator and the seed offer's re-sync"}
    ]
  }

  @manifest_rows ~w(Arca Sanctum Compendium Opus Aqua)
  @roster_path Path.join(@root, "apps/cyfr/test/support/facade_roster.exs")

  defp sources(app), do: Path.wildcard(Path.join(@root, "apps/#{app}/lib/**/*.ex"))

  # Every module a file defines, with its `use Boundary` options when it
  # declares any, walking nested `defmodule`s and `defimpl`s. Each is a
  # compiled module of a loaded application, so its name is an atom
  # already, and a name read from source never makes a new one.
  defp defined(path), do: path |> Prima.Test.SourceTree.quoted() |> walk(nil)

  defp walk({:defmodule, _, [name, [do: body]]}, parent) do
    module = module_name(name, parent)
    [%{module: module, kind: kind(module), boundary: boundary_opts(body)} | walk(body, module)]
  end

  defp walk({:defimpl, _, [protocol, opts]}, parent) when is_list(opts) do
    {body, opts} = Keyword.pop(opts, :do)
    walk({:defimpl, [], [protocol, opts, [do: body]]}, parent)
  end

  defp walk({:defimpl, _, [protocol, opts, [do: body]]}, parent) do
    for_module = opts |> Keyword.fetch!(:for) |> module_name(nil)
    module = Module.safe_concat(module_name(protocol, nil), for_module)
    _ = parent
    [%{module: module, kind: :impl, boundary: boundary_opts(body)}]
  end

  defp walk({_, _, args}, parent) when is_list(args), do: Enum.flat_map(args, &walk(&1, parent))
  defp walk({left, right}, parent), do: walk(left, parent) ++ walk(right, parent)
  defp walk(list, parent) when is_list(list), do: Enum.flat_map(list, &walk(&1, parent))
  defp walk(_other, _parent), do: []

  defp module_name({:__aliases__, _, [{:__MODULE__, _, _} | rest]}, parent),
    do: Module.safe_concat([parent | rest])

  defp module_name({:__aliases__, _, parts}, nil), do: Module.safe_concat(parts)
  defp module_name({:__aliases__, _, parts}, parent), do: Module.safe_concat([parent | parts])

  defp kind(module) do
    if String.starts_with?(inspect(module), "Mix.Tasks."), do: :mix_task, else: :module
  end

  defp boundary_opts({:__block__, _, exprs}), do: Enum.find_value(exprs, &use_boundary/1)
  defp boundary_opts(expr), do: use_boundary(expr)

  defp use_boundary({:use, _, [{:__aliases__, _, [:Boundary]}]}), do: []

  # An export is named relative to its boundary, so it keeps its alias
  # parts until `exports/2` joins them to the boundary's name.
  defp use_boundary({:use, _, [{:__aliases__, _, [:Boundary]}, opts]}) do
    for {key, value} <- opts do
      case key do
        :exports -> {key, Enum.map(value, &export_parts/1)}
        _key -> {literal(key), literal(value)}
      end
    end
  end

  defp use_boundary(_expr), do: nil

  defp export_parts({:__aliases__, _, parts}), do: parts
  defp export_parts(export), do: literal(export)

  defp literal({:__aliases__, _, parts}), do: Module.safe_concat(parts)
  defp literal(list) when is_list(list), do: Enum.map(list, &literal/1)
  defp literal({key, value}), do: {literal(key), literal(value)}
  defp literal(value) when is_atom(value) or is_number(value) or is_binary(value), do: value

  defp inventory do
    for app <- @apps, path <- sources(app), entry <- defined(path) do
      Map.merge(entry, %{app: app, file: Path.relative_to(path, @root)})
    end
  end

  defp boundaries(inventory) do
    for %{boundary: opts, kind: :module} = entry <- inventory,
        is_list(opts),
        not Keyword.has_key?(opts, :classify_to),
        into: %{},
        do: {entry.module, Map.put(Map.new(opts), :app, entry.app)}
  end

  defp exports(name, opts) do
    for export <- Map.get(opts, :exports, []) do
      is_list(export) || flunk("#{inspect(name)} mass-exports #{inspect(export)}")
      Module.safe_concat([name | export])
    end
  end

  # The boundary a module's name places it in: the longest declared prefix
  # among its own application's boundaries.
  defp owner(module, app, boundaries) do
    name = inspect(module)

    boundaries
    |> Enum.filter(fn {b, opts} ->
      opts.app == app and (name == inspect(b) or String.starts_with?(name, inspect(b) <> "."))
    end)
    |> Enum.max_by(fn {b, _} -> String.length(inspect(b)) end, fn -> nil end)
  end

  test "the scan reads every application's declarations" do
    inv = inventory()
    bounds = boundaries(inv)

    for app <- @apps do
      assert Enum.any?(inv, &(&1.app == app)), "read no module of #{app}"
    end

    assert Map.keys(bounds) |> Enum.sort() == Map.keys(@deps) |> Enum.sort()
  end

  test "every module belongs to exactly one boundary of its own application" do
    inv = inventory()
    bounds = boundaries(inv)

    unowned =
      for %{kind: kind} = entry <- inv, kind == :module do
        case owner(entry.module, entry.app, bounds) do
          nil -> "#{entry.file}: #{inspect(entry.module)}"
          {_b, _} -> nil
        end
      end

    assert Enum.reject(unowned, &is_nil/1) == []

    reclassified =
      for %{kind: kind} = entry <- inv, kind in [:impl, :mix_task] do
        target = entry.boundary && entry.boundary[:classify_to]

        if match?(%{app: app} when app == entry.app, bounds[target]),
          do: nil,
          else: "#{entry.file}: #{inspect(entry.module)} classifies to #{inspect(target)}"
      end

    assert Enum.reject(reclassified, &is_nil/1) == [],
           "a protocol implementation or Mix task is checked only once it is classified"
  end

  test "a boundary under another's namespace stands on its own" do
    bounds = boundaries(inventory())

    nested =
      for {name, _opts} <- bounds,
          Enum.any?(bounds, fn {parent, _} ->
            String.starts_with?(inspect(name), inspect(parent) <> ".")
          end),
          do: name

    # A nested boundary would inherit its parent's edges and be reachable
    # only through it; each of these is a boundary beside its namespace.
    assert Enum.sort(nested) == Enum.sort(@top_level)

    for name <- @top_level, do: assert(bounds[name][:top_level?] == true, inspect(name))
  end

  test "each boundary's deps are the settled edge set" do
    bounds = boundaries(inventory())

    for {name, settled} <- @deps do
      declared = bounds |> Map.fetch!(name) |> Map.get(:deps, [])

      assert Enum.sort(declared) == Enum.sort(settled),
             "#{inspect(name)} declares deps #{inspect(declared)}; settled: #{inspect(settled)}"
    end
  end

  test "no check is off, every boundary checks aliases, and the one exception is the console's" do
    bounds = boundaries(inventory())

    for {name, opts} <- bounds do
      check = Map.get(opts, :check, [])
      assert check[:aliases] == true, "#{inspect(name)} does not check aliases"
      refute Keyword.get(check, :in) == false, "#{inspect(name)} turns its in-check off"
      refute Keyword.get(check, :out) == false, "#{inspect(name)} turns its out-check off"
      refute Map.has_key?(opts, :type), "#{inspect(name)} sets a type"

      assert Map.get(opts, :dirty_xrefs, []) == Map.get(@dirty_xrefs, name, []),
             "#{inspect(name)} carries #{inspect(opts[:dirty_xrefs])}"
    end

    assert bounds[Sanctum].check[:apps] == [:ecto, :ecto_sql, :exqlite, :ecto_sqlite3]
  end

  test "Arca, Sanctum and each domain export the manifest's rows and the rostered additions" do
    bounds = boundaries(inventory())
    manifest = manifest_exports()

    for key <- @manifest_rows do
      name = Module.safe_concat([key])
      declared = bounds |> Map.fetch!(name) |> then(&exports(name, &1)) |> Enum.sort()

      additions =
        for {modules, _reason} <- Map.get(@export_additions, name, []),
            m <- modules,
            do: Module.safe_concat(name, m)

      assert MapSet.disjoint?(MapSet.new(additions), MapSet.new(manifest[key])),
             "#{key}: an addition the manifest already lists"

      assert declared == Enum.sort(manifest[key] ++ additions),
             """
             #{key} exports differ from the manifest plus the additions:
               declared only: #{inspect(declared -- (manifest[key] ++ additions))}
               missing: #{inspect((manifest[key] ++ additions) -- declared)}
             """
    end
  end

  test "a row with no roster entry fails naming the row" do
    roster = @roster_path |> load_roster() |> Map.delete("Opus")

    assert_raise ExUnit.AssertionError, ~r/no entry for Opus/, fn ->
      check_roster(roster)
    end
  end

  test "a roster entry naming a module that does not exist fails naming the module" do
    roster = @roster_path |> load_roster() |> Map.update!("Aqua", &["Aqua.NoSuchFacade" | &1])

    assert_raise ExUnit.AssertionError, ~r/Aqua\.NoSuchFacade/, fn -> check_roster(roster) end
  end

  test "an absent roster fails naming its path" do
    path = Path.join(@root, "apps/cyfr/test/support/no_such_roster.exs")

    assert_raise ExUnit.AssertionError, ~r/#{Regex.escape(path)}/, fn -> load_roster(path) end
  end

  # A path into the design material outside the checkout, anchored so a
  # URL segment such as `/en-US/docs/` is not one; built so this file does
  # not name it.
  @docs_path Regex.compile!("(^|[^A-Za-z0-9_./-])" <> "docs" <> "/")
  @scanned ~w(apps tests scripts .github)
  @unscanned ~w(/vendor/ /priv/static/ /node_modules/ /_build/ /deps/ /.elixir_ls/)

  test "no file under apps, tests, scripts or .github names a docs path outside a comment" do
    offending =
      for dir <- @scanned,
          path <- Path.wildcard(Path.join([@root, dir, "**"]), match_dot: true),
          rel = Path.relative_to(path, @root),
          not String.ends_with?(rel, ".md"),
          not String.contains?("/" <> rel, @unscanned),
          File.regular?(path),
          {line, n} <-
            path |> Prima.Test.SourceTree.read() |> String.split("\n") |> Enum.with_index(1),
          not comment?(line),
          Regex.match?(@docs_path, line),
          do: "#{rel}:#{n}: #{String.trim(line)}"

    assert offending == [], "a docs path outside a comment:\n" <> Enum.join(offending, "\n")
  end

  defp comment?(line) do
    trimmed = String.trim_leading(line)
    String.starts_with?(trimmed, "#") or String.starts_with?(trimmed, "//")
  end

  # The facade roster's module names under each key's own namespace.
  defp manifest_exports, do: @roster_path |> load_roster() |> check_roster()

  # The loaded module `name` spells, or `nil`: a name no module holds is
  # never made an atom.
  defp existing_module(name) do
    module = Module.safe_concat([name])
    if Code.ensure_loaded?(module), do: module
  rescue
    ArgumentError -> nil
  end

  defp load_roster(path) do
    File.regular?(path) || flunk("the facade roster #{path} is absent")
    {roster, _binding} = Code.eval_file(path)
    roster
  end

  defp check_roster(roster) do
    for key <- @manifest_rows, into: %{} do
      names =
        case Map.fetch(roster, key) do
          {:ok, names} -> names
          :error -> flunk("the facade roster has no entry for #{key}")
        end

      modules =
        for name <- names do
          existing_module(name) ||
            flunk("the facade roster's #{key} entry names #{name}, which does not exist")
        end

      {key, modules}
    end
  end
end
