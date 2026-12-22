# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.ApplicationTest do
  use ExUnit.Case, async: true

  require Record

  # The supervisor's own state, read for its strategy and intensity:
  # neither `Supervisor.count_children/1` nor a child spec carries them.
  Record.defrecordp(
    :supervisor_state,
    :state,
    for(
      {field, _default} <- Record.extract(:state, from_lib: "stdlib/src/supervisor.erl"),
      do: {field, nil}
    )
  )

  # Every long-running child's stated stop bound: a GenServer's stop, a
  # task supervisor's longest task, the scheduler's timers. A supervisor
  # waits for its own children and keeps `:infinity`.
  @shutdowns %{
    Arca.AuditHandler => 5_000,
    Cyfr.StandingWatch => 5_000,
    Cyfr.TelemetryBridge => 5_000,
    Cyfr.Instances.Opener => 5_000,
    Cyfr.RetentionScheduler => 5_000,
    Sanctum.RunningTasks => 5_000,
    Sanctum.Gate.TaskSupervisor => 30_000,
    Compendium.Builds.TaskSupervisor => 30_000,
    Compendium.ProvisioningSupervisor => 30_000,
    Compendium.ProjectionReconciler => 5_000,
    Aqua.Files.Index => 5_000,
    Opus.Slots => 5_000,
    Opus.Events.Sequence => 5_000,
    Opus.TaskSupervisor => 30_000,
    Opus.ArchiveWatch => 5_000,
    Opus.Sweeper => 5_000,
    Opus.WorkerWatch => 5_000,
    Opus.Memory => 5_000,
    Opus.Host.Egress.Pins => 5_000,
    Opus.ToolServers.TaskSupervisor => 30_000,
    Opus.Brain.Cleanup => 5_000,
    Aqua.ScheduleNotes => 5_000,
    Aqua.ScheduleTurns => 5_000,
    Aqua.Crew => 5_000,
    Aqua.Nudge => 5_000,
    Aqua.Slots => 5_000,
    Aqua.PageCalls => 5_000,
    Aqua.Status => 5_000,
    Aqua.Loop.Worker => 5_000,
    Aqua.TaskSupervisor => 30_000,
    {Opus.Programs.Box, "local"} => 5_000,
    Opus.ToolServers.Reconciler => 5_000,
    Emissary.TaskSupervisor => 30_000,
    Opus.Schedules.TaskSupervisor => 30_000,
    Opus.Schedules.Scheduler => 10_000,
    Prism.TinctureRegistry => 5_000,
    Cyfr.Requests => 5_000,
    Prism.TaskSupervisor => 30_000,
    Cyfr.ReleaseChannel => 5_000,
    Cyfr.StorageReserve.Readings => 5_000,
    Emissary.Web.TaskSupervisor => 30_000,
    PrismWeb.SystemLayer.Askers => 5_000,
    CyfrWeb.TypedSecrets => 5_000,
    Cyfr.SeedOffer => 5_000
  }

  # A wildcard CORS origin must fail closed at boot in a real release, not
  # merely warn: every CYFR signs people in. cors_enforcement/2 is the pure
  # decision seam the boot guard uses.
  describe "cors_enforcement/2" do
    test "a wildcard in a real release => raise" do
      assert {:raise, msg} = Cyfr.Application.cors_enforcement(["*"], true)
      assert msg =~ "FATAL"
      assert msg =~ "CYFR_CORS_ALLOWED_ORIGINS"
      assert {:raise, _} = Cyfr.Application.cors_enforcement(["https://a.example", "*"], true)
    end

    test "a wildcard outside a release => warn (dev/test not blocked)" do
      assert {:warn, msg} = Cyfr.Application.cors_enforcement(["*"], false)
      assert msg =~ "suppressed outside a release"
    end

    test "an explicit allowlist => ok" do
      assert :ok = Cyfr.Application.cors_enforcement(["https://app.example"], true)
      assert :ok = Cyfr.Application.cors_enforcement([], true)
    end
  end

  # The endpoint's listeners as its adapter starts them (`CyfrWeb.Ingress`),
  # under a supervisor with the endpoint's child id, as the tree holds it:
  # the proxy listener exists when `config/runtime.exs` writes the access
  # settings' `proxy:` (with a browser address), and `extra` beside them.
  defp endpoint_tree(proxy?, extra \\ []) do
    address = [ip: {127, 0, 0, 1}, port: 0]
    proxy = if proxy?, do: [proxy: address], else: []

    servers =
      CyfrWeb.Ingress.child_specs(
        CyfrWeb.Endpoint,
        [otp_app: :cyfr, http: address ++ [startup_log: false]] ++ proxy
      )

    endpoint = %{
      id: CyfrWeb.Endpoint,
      start: {Supervisor, :start_link, [servers ++ extra, [strategy: :one_for_one]]},
      type: :supervisor
    }

    root =
      start_supervised!(%{
        id: {__MODULE__, proxy?},
        start: {Supervisor, :start_link, [[endpoint], [strategy: :one_for_one]]},
        type: :supervisor
      })

    [{CyfrWeb.Endpoint, endpoint, :supervisor, _}] = Supervisor.which_children(root)
    {root, endpoint}
  end

  describe "the endpoint's listeners" do
    test "the census holds the proxy listener with a browser address, and none without one" do
      {local, _endpoint} = endpoint_tree(false)
      assert Cyfr.Application.listeners(local) == [CyfrWeb.Endpoint]
      assert Cyfr.Application.check_listeners!(Cyfr.Application.listeners(local)) == :ok

      {exposed, _endpoint} = endpoint_tree(true)
      listeners = Cyfr.Application.listeners(exposed)

      assert Enum.sort(listeners) == Enum.sort([CyfrWeb.Endpoint, CyfrWeb.Ingress.Proxy])
      assert Cyfr.Application.check_listeners!(listeners) == :ok
    end

    test "a listener beside them the roster does not name refuses the boot, naming it alone" do
      rogue = %{
        id: Planted.RogueListener,
        start:
          {Supervisor, :start_link,
           [
             [{Bandit, plug: Plug.Head, ip: {127, 0, 0, 1}, port: 0, startup_log: false}],
             [strategy: :one_for_one]
           ]},
        type: :supervisor
      }

      {root, _endpoint} = endpoint_tree(true, [rogue])

      error =
        assert_raise RuntimeError, fn ->
          root |> Cyfr.Application.listeners() |> Cyfr.Application.check_listeners!()
        end

      assert error.message =~ "Planted.RogueListener"
      refute error.message =~ "CyfrWeb.Ingress.Proxy"
      refute error.message =~ "  - CyfrWeb.Endpoint"
    end

    test "the graceful stop finds both listeners' servers, and the loopback listener's alone with no browser address" do
      {_root, local} = endpoint_tree(false)
      assert [_loopback] = Cyfr.Application.endpoint_servers(local)

      {_root, exposed} = endpoint_tree(true)
      servers = Cyfr.Application.endpoint_servers(exposed)
      assert length(servers) == 2

      ports =
        for server <- servers do
          {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
          port
        end

      assert Enum.uniq(ports) == ports
    end
  end

  describe "supervision tiers" do
    test "root supervises exactly the infra and web tier supervisors" do
      children = Supervisor.which_children(Cyfr.Supervisor)

      assert [{Cyfr.WebSupervisor, _, :supervisor, _}, {Cyfr.InfraSupervisor, _, :supervisor, _}] =
               children
    end

    # A child of the infra tier restarts everything after it, the gate
    # among them; the web tier restarts a child alone, so an endpoint in a
    # crash loop exhausts only its own budget; the root restarts a failed
    # tier and every tier after it.
    test "the root and the infra tier restart the rest, the web tier each child alone" do
      for {supervisor, strategy} <- [
            {Cyfr.Supervisor, :rest_for_one},
            {Cyfr.InfraSupervisor, :rest_for_one},
            {Cyfr.WebSupervisor, :one_for_one}
          ] do
        state = :sys.get_state(supervisor)

        assert {supervisor_state(state, :strategy), supervisor_state(state, :intensity),
                supervisor_state(state, :period)} == {strategy, 10, 60},
               "#{inspect(supervisor)} runs with another strategy or intensity"
      end
    end

    test "data/infra children live under the infra tier" do
      ids =
        Cyfr.InfraSupervisor
        |> Supervisor.which_children()
        |> Enum.map(fn {id, _pid, _type, _mods} -> id end)

      assert Phoenix.PubSub.Supervisor in ids

      # The repo is the `arca` application's, and so is the cache table's
      # owner; this tier reaches the repo by name. The operation table is
      # a term written before the tree starts, owned by no child.
      assert is_map(Sanctum.Catalog.operations())
      refute Arca.Repo in ids
      refute CyfrWeb.Endpoint in ids
    end

    # The persistence layer's trees: the shared cache table's owner and the
    # registry each opening names its pieces in are the `arca`
    # application's, outliving every opening; the pool and the write-behind that drains
    # through it are the opening's (`Arca.Instance`). Shutdown is reverse
    # start order, so "after the repo" is what makes the bookkeeping sink
    # stop BEFORE it: the rows `terminate/2` drains are written through a
    # pool that is still open. Started the other way round, every row
    # buffered at shutdown would be lost silently.
    test "the cache owner and the openings' registry live under the arca tree, the repo and its write-behind under the opening" do
      assert Arca.Supervisor |> started_ids() == [Arca.Cache.Sweeper, Arca.Instance.Registry]

      started =
        Arca.Test.SuiteBoot.instance()
        |> Arca.Instance.whereis(Arca.Instance)
        |> started_ids()

      at = fn id -> Enum.find_index(started, &(&1 == id)) end

      assert is_integer(at.(Arca.Repo))
      assert is_integer(at.(Arca.RecordSink))

      assert at.(Arca.RecordSink) > at.(Arca.Repo),
             "the record sink must start after Arca.Repo so it drains before the repo goes down"
    end

    # The auth domain's own tree: what outlives a request that charged a
    # budget, the OAuth refreshes, and the athanors' provisioning.
    test "the invoke-budget guard lives under the sanctum tree, after its table's keeper" do
      started = Sanctum.Supervisor |> started_ids()

      at = fn id -> Enum.find_index(started, &(&1 == id)) end

      assert at.(Sanctum.Authority.BudgetCounter) < at.(Sanctum.Authority.BudgetGuard)

      assert Sanctum.OAuth.RefreshTree in started
      assert Sanctum.ProvisioningSupervisor in started
    end

    # Each domain's processes are one subtree of the infra tier, started
    # after PubSub in the order the domains call one another; the schedule
    # pair follows them, so a fire never reaches a tree that is not up,
    # and the console's children come last.
    test "the domains' subtrees start under the infra tier after PubSub, in order" do
      started = Cyfr.InfraSupervisor |> started_ids()
      pubsub = Enum.find_index(started, &(&1 == Phoenix.PubSub.Supervisor))

      order = [
        Sanctum.Gate.Supervisor,
        Compendium.Supervisor,
        Opus.Supervisor,
        Aqua.Supervisor,
        Emissary.TaskSupervisor,
        Opus.Schedules.TaskSupervisor,
        Opus.Schedules.Scheduler,
        Prism.TinctureRegistry,
        Cyfr.Requests,
        Prism.TaskSupervisor
      ]

      assert Enum.filter(started, &(&1 in order)) == order
      assert Enum.find_index(started, &(&1 == Sanctum.Gate.Supervisor)) > pubsub

      for {supervisor, children} <- [
            {Sanctum.Gate.Supervisor, [Sanctum.RunningTasks, Sanctum.Gate.TaskSupervisor]},
            {Compendium.Supervisor,
             [
               Compendium.Builds.InFlight,
               Compendium.Builds.TaskSupervisor,
               Compendium.ProvisioningSupervisor,
               Compendium.ProjectionReconciler
             ]},
            {Opus.Supervisor,
             [
               Opus.Slots,
               Opus.Tree,
               Opus.TaskSupervisor,
               Opus.ArchiveWatch,
               Opus.Sweeper,
               Opus.WorkerWatch,
               Opus.Host.Egress.Pins,
               Opus.HostListener,
               Opus.Programs,
               Opus.ToolServers.Tree,
               Opus.Browser.Tree,
               Opus.Brain.Tree,
               Opus.Brain.Cleanup,
               Opus.Memory
             ]},
            {Aqua.Supervisor,
             [
               Aqua.ScheduleNotes,
               Aqua.ScheduleTurns,
               Aqua.Crew,
               Aqua.Nudge,
               Aqua.Harness.Attending,
               Aqua.Harness.Sessions,
               Aqua.Slots,
               Aqua.WorkerTree,
               Aqua.RunnerTree,
               Aqua.PageCalls,
               Aqua.Status
             ]}
          ] do
        assert started_ids(supervisor) == children,
               "#{inspect(supervisor)} must hold #{inspect(children)} in start order"

        for child <- children, do: refute(child in started)
      end
    end

    test "execution slots, event streams and attempts start first in the execution subtree" do
      started = Opus.Supervisor |> started_ids()

      assert [Opus.Slots, Opus.Tree | _] = started

      assert [
               Opus.Registry,
               Opus.Events.Registry,
               Opus.Events.Sequence,
               Opus.Events.Supervisor,
               Opus.Attempt.Registry,
               Opus.Attempt.Supervisor
             ] = started_ids(Opus.Tree)
    end

    test "background roots and the stale-execution sweeper start after the execution group" do
      started = Opus.Supervisor |> started_ids()
      at = fn id -> Enum.find_index(started, &(&1 == id)) end

      # The sweeper is a child even where `:execution_sweeper_enabled` is off
      # and it did not start.
      for id <- [Opus.TaskSupervisor, Opus.Sweeper] do
        assert is_integer(at.(id)) and at.(id) > at.(Opus.Tree),
               "#{inspect(id)} must start under the execution subtree after Opus.Tree"
      end
    end

    # Builds run on the control plane's own task supervisor and nowhere
    # else: this server starts no builder, and a build's request, watcher and
    # registration stop before the bookkeeping they write through.
    test "the builds' task supervisor starts under the Compendium subtree, and no builder does" do
      started = Compendium.Supervisor |> started_ids()

      assert Compendium.Builds.TaskSupervisor in started
      assert is_pid(Process.whereis(Compendium.Builds.TaskSupervisor))

      for supervisor <- [Cyfr.InfraSupervisor, Compendium.Supervisor] do
        refute supervisor |> started_ids() |> Enum.any?(&(inspect(&1) =~ "Locus"))
      end
    end

    test "the host API listener starts under the execution subtree after the attempts it serves" do
      started = Opus.Supervisor |> started_ids()
      at = fn id -> Enum.find_index(started, &(&1 == id)) end

      # Shutdown is reverse start order: the listener stops taking host
      # calls before the attempt tree and the roots that wait on them go.
      assert is_integer(at.(Opus.HostListener))
      assert at.(Opus.HostListener) > at.(Opus.Tree)
      assert at.(Opus.HostListener) > at.(Opus.TaskSupervisor)

      # Bound where the configuration says, on the port the suite asked for
      # (0: one of the system's choosing), and answering as the host API.
      {_, listener, :supervisor, _} =
        Opus.Supervisor
        |> Supervisor.which_children()
        |> List.keyfind(Opus.HostListener, 0)

      assert Cyfr.RuntimeConfig.host_api_port() == 0
      port = Opus.HostListener.port(listener)
      assert port > 0
      assert Cyfr.Test.RuntimeService.host_url() == "http://127.0.0.1:#{port}"

      {:ok, %Req.Response{status: 401, body: body}} =
        Req.post("http://127.0.0.1:#{port}" <> Prima.WorkerWire.host_route(:attach),
          body: "{}",
          retry: false,
          decode_body: false
        )

      assert Jason.decode!(body) == %{"v" => 4, "error" => "lost"}
    end

    # The census the admission barrier test pins is the tree that runs:
    # every supervisor it describes is running under that id, with that
    # strategy and intensity, over exactly those children in that order.
    test "the census names exactly the running tree" do
      tiers = Cyfr.Application.tiers()
      assert started_ids(Cyfr.Supervisor) == Enum.map(tiers, &elem(&1, 0))

      for {id, _, _, _} = tier <- tiers do
        {^id, pid, :supervisor, _} =
          Cyfr.Supervisor |> Supervisor.which_children() |> List.keyfind(id, 0)

        assert_runs(tier, pid)
      end
    end

    # Each child is stopped within its stated bound, read from the child
    # spec its running supervisor holds. The boot's opening is a step that
    # answers `:ignore` once every CYFR opened, and never lives to be
    # stopped. An opening's own pieces (its lease, its reserve) are its
    # owner's, outside the census (`instances_test.exs`).
    test "every long-running child in the census stops within its stated bound" do
      children =
        for {id, _, _, _} = tier <- Cyfr.Application.tiers(),
            {^id, pid, :supervisor, _} =
              List.keyfind(Supervisor.which_children(Cyfr.Supervisor), id, 0),
            child <- running_specs(tier, pid),
            child.id != :open_at_boot,
            do: child

      for %{id: id, shutdown: shutdown, type: type, written?: written?} <- children do
        case Map.fetch(@shutdowns, id) do
          {:ok, bound} ->
            assert {shutdown, written?} == {bound, true},
                   "#{inspect(id)} does not state its bound where it is declared"

          :error ->
            assert {type, shutdown} == {:supervisor, :infinity},
                   "#{inspect(id)} is long-running and states no bound"
        end
      end

      assert Enum.sort(Map.keys(@shutdowns) -- Enum.map(children, & &1.id)) ==
               [Cyfr.SeedOffer]
    end

    # The seed offer is boot work, which the suite's boot omits, so the
    # census reads the spec the boot would start: its bound is stated in
    # the server's own declaration, not left to the default.
    test "the seed offer states its stop bound where it is declared" do
      spec = Cyfr.Application.seed_offer_spec()

      assert %{id: Cyfr.SeedOffer, restart: :temporary, shutdown: bound} = spec
      assert bound == Map.fetch!(@shutdowns, Cyfr.SeedOffer)
      assert Map.has_key?(Cyfr.SeedOffer.child_spec([]), :shutdown)
    end

    # A tier returns from its stop only once each child is down, a worker
    # within its bound. The claim holders are workers under the infra
    # tier, so none outlives it; and `:cyfr` stops before `:arca`, which
    # it depends on, so the pool they release through is still open. The
    # cell and the gate, which the suite's boot omits, are the admission
    # barrier test's.
    test "the claim holders stop inside the infra tier, before the pool closes" do
      assert :arca in Application.spec(:cyfr, :applications)

      for {path, id} <- [
            {[], Cyfr.RetentionScheduler},
            {[Opus.Supervisor], Opus.Memory},
            {[Opus.Supervisor, Opus.Programs], {Opus.Programs.Box, "local"}}
          ] do
        supervisor = child_pid(Cyfr.InfraSupervisor, path)

        assert {:ok, %{type: :worker, shutdown: bound}} =
                 :supervisor.get_childspec(supervisor, id)

        assert is_integer(bound)
      end
    end

    # The endpoint's drain is one setting in `config/config.exs`, merged
    # under every environment's `http:`, and the release's runtime
    # configuration does not set it again.
    test "the endpoint drains its connections for 30 s in every environment" do
      drain = [:thousand_island_options, :shutdown_timeout]
      assert get_in(CyfrWeb.Endpoint.config(:http), drain) == 30_000

      root = Path.expand("../../../..", __DIR__)

      for env <- [:dev, :test, :prod] do
        config = Config.Reader.read!(Path.join(root, "config/config.exs"), env: env)

        assert get_in(config, [:cyfr, CyfrWeb.Endpoint, :http | drain]) == 30_000,
               "the #{env} endpoint drains for another time"
      end

      refute File.read!(Path.join(root, "config/runtime.exs")) =~ "shutdown_timeout"
    end

    test "the endpoint lives under the web tier" do
      ids =
        Cyfr.WebSupervisor
        |> Supervisor.which_children()
        |> Enum.map(fn {id, _pid, _type, _mods} -> id end)

      assert CyfrWeb.Endpoint in ids
      refute Arca.Repo in ids
    end
  end

  defp assert_runs({id, strategy, intensity, children}, pid) do
    state = :sys.get_state(pid)

    assert {supervisor_state(state, :strategy),
            {supervisor_state(state, :intensity), supervisor_state(state, :period)}} ==
             {strategy, intensity},
           "#{inspect(id)} runs with another strategy or intensity than the census says"

    assert started_ids(pid) == Enum.map(children, &census_id/1),
           "#{inspect(id)} runs other children than the census says"

    running = Supervisor.which_children(pid)

    for {child_id, _, _, _} = nested <- children do
      {^child_id, child, :supervisor, _} = List.keyfind(running, child_id, 0)
      assert_runs(nested, child)
    end
  end

  # The child spec each running supervisor holds for every leaf of the
  # census below it, and whether the census states its shutdown rather
  # than leaving the module's default.
  defp running_specs({_id, _, _, children}, pid) do
    running = Supervisor.which_children(pid)

    Enum.flat_map(children, fn
      {child_id, _, _, _} = nested ->
        {^child_id, child, :supervisor, _} = List.keyfind(running, child_id, 0)
        running_specs(nested, child)

      child ->
        {:ok, spec} = :supervisor.get_childspec(pid, census_id(child))
        [Map.put(spec, :written?, Map.has_key?(Supervisor.child_spec(child, []), :shutdown))]
    end)
  end

  defp child_pid(supervisor, []), do: supervisor

  defp child_pid(supervisor, [id | path]) do
    {^id, pid, :supervisor, _} = supervisor |> Supervisor.which_children() |> List.keyfind(id, 0)
    child_pid(pid, path)
  end

  defp census_id({id, _strategy, _intensity, _children}), do: id
  defp census_id(child), do: Supervisor.child_spec(child, []).id

  defp started_ids(supervisor) do
    supervisor
    |> Supervisor.which_children()
    |> Enum.map(fn {id, _pid, _type, _mods} -> id end)
    |> Enum.reverse()
  end
end
