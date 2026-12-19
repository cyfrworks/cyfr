# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Application do
  @moduledoc false

  use Boundary,
    top_level?: true,
    deps: [
      Arca,
      Sanctum,
      Cyfr,
      Compendium,
      Aqua,
      Opus,
      Emissary,
      # For `Emissary.Web.participants/0`: the composition root installs
      # every web layer's participants.
      Emissary.Web,
      Prism,
      PrismWeb,
      CyfrWeb,
      CyfrWeb.Endpoint
    ],
    exports: [],
    check: [aliases: true]

  require Logger
  require Prima.TestSeam

  use Application

  @impl true
  def start(_type, _args) do
    # The six ports' one write each, before every domain this
    # application starts: each declaring module reads its implementation
    # from the term written here, and an uninstalled port raises where it
    # is asked rather than answering as though nothing were there. The
    # storage and counted caps, asked on the first tenant byte; the
    # entry facts a consent rests on; the proxied `server:tool` tools
    # the table resolves on a miss and a grant names; the packs a
    # program session mounts; the overlaid roots' unit locators,
    # asserted against the layout here before Bootstrap or the tincture
    # registry scans the union; and the resolver of the CYFRs this
    # release holds, before the endpoint routes anything to one.
    Prima.Caps.install!(Sanctum.Tenancy.Caps)
    Sanctum.Consent.Entries.install!(Compendium.ConsentFacts)
    Sanctum.Proxy.install!(Opus.ToolServers.Proxy)
    Opus.Packs.install!(Aqua.Files.Packs)

    Arca.Storage.UnitLocator.install!(%{
      "aqua" => Aqua.Files.Path,
      Compendium.EntryPath.root() => Compendium.EntryPath
    })

    Cyfr.Instances.Resolver.install!(Application.fetch_env!(:cyfr, :instance_resolver))

    # What every opening's close waits for, settles and deletes: the
    # domains first, then Sanctum, then Arca (`Prima.InstanceParticipant`).
    Cyfr.Instances.install_participants!(
      Cyfr.participants() ++
        CyfrWeb.participants() ++
        Emissary.Web.participants() ++
        Opus.participants() ++
        Aqua.participants() ++
        Compendium.participants() ++
        Emissary.participants() ++
        Prism.participants() ++
        Sanctum.participants() ++
        Arca.participants()
    )

    # The validator every reagent passes before it is stored as
    # runnable: checked here, so a member that cannot validate does not
    # start.
    :ok = Prima.ReagentFeatures.install!()

    # The platform settings' defaults and this server's environment pins,
    # the host's and read by every CYFR: installed into Arca's accessor. A
    # CYFR's own rows are read through it once it opens (`Cyfr.Instances.Owner`).
    Cyfr.Platform.Settings.install!()

    # The operation table and its resource index, built from the
    # configured providers and written once into the gate's term — after
    # the ports its audit and its providers read, before any process that
    # dispatches, derives a consent shape or serves `tools/list` exists.
    # A provider that cannot load, or a declaration the gates cannot
    # classify, refuses the boot here.
    Sanctum.Catalog.load!()

    # Every stream the table holds rides a topic the bus declares, one a
    # grant can scope: checked before any process that could open one
    # exists, and a stream naming anything else refuses the boot naming
    # its provider, the stream and the topic.
    check_stream_topics!()

    # Every socket the endpoint mounts is a path an intent enters by, so
    # each is on the admission roster (`Cyfr.Admission`) before the
    # endpoint starts: one that is not refuses the boot, naming it. The
    # host reads the roster; no listener asks it.
    check_endpoint_sockets!()

    link_socket_check!()

    # One redaction vocabulary: Phoenix's inbound request-param filter is
    # fed from its owner (config/config.exs deliberately does not spell a
    # list — config files run before this module exists).
    Application.put_env(:phoenix, :filter_parameters, Prima.Sanitizer.filter_parameters())

    # This boot's name, before any row can carry it, and the worker root
    # every assignment, worker and attempt key this boot issues derives
    # from.
    Prima.Boot.mint()
    Opus.Keys.mint()

    # This boot's generation for the programs controller, above every
    # earlier boot's (`Cyfr.HostState`): minted once, before the
    # controller's first hello, so a controller its supervisor restarts
    # speaks the same one.
    Cyfr.HostState.mint_generation()

    # OpenTelemetry instrumentation for Phoenix and Bandit, once the SDK is
    # known to export through the configured exporter.
    if Application.get_env(:cyfr, :opentelemetry_enabled, false) do
      ensure_configured_traces_exporter!()
      OpentelemetryBandit.setup()
      OpentelemetryPhoenix.setup(adapter: :bandit)
    end

    # Every deployment signs people in, so it names the cross-origin
    # callers it admits: no wildcard CORS allowlist.
    enforce_cors_not_wildcard()

    # A webhook's body cap above a host call's body would read more than
    # an unauthenticated caller may send; refused here, not clamped.
    validate_webhook_max_body_bytes!()

    # Attach OTEL tenant handler if OpenTelemetry is enabled
    if Application.get_env(:cyfr, :opentelemetry_enabled, false) do
      Cyfr.OtelTenantHandler.attach()
    end

    # Webhook verify-failed → log at :warning. Operators can disable by
    # detaching `"cyfr-webhook-verify-failed-log"` if they prefer an
    # alternative sink (e.g. forwarding to SIEM via a Telemetry Metrics
    # consumer).
    attach_webhook_verify_failed_logger()

    # Two tiers under a :rest_for_one root so each has its own restart budget:
    # a crash-looping endpoint exhausts only the web tier (infra keeps running,
    # then the root restarts just the web tier), while an infra collapse
    # restarts infra AND the web tier so endpoints rebind to fresh
    # PubSub and registries instead of holding dead references. The
    # database's pools are an opening's (`Cyfr.Instances.Owner`), started
    # in the infra tier before every child that reads a row; everything
    # here reaches them by name. Shutdown is reverse start order:
    # endpoints drain before infra goes down, and every child that holds a
    # claim stops before the openings do, so each opening still has its
    # pools open for every claim they release, and releases its lease
    # before its pools close. Every
    # long-running child states its stop bound (`shutdown:`) in the spec
    # that declares it; a supervisor waits for its own children and keeps
    # `:infinity`.
    children = Enum.map(layout(), &tier/1)

    opts = [strategy: :rest_for_one, name: Cyfr.Supervisor, max_restarts: 10, max_seconds: 60]

    with {:ok, pid} <- Supervisor.start_link(children, opts) do
      # A listener is known by what it runs, so the tree's are read once
      # the tree has started them, the HostAPI's once `Opus.Supervisor`
      # has: each is on the admission roster, or the tree is stopped and
      # the boot refused, naming it.
      refuse_unrostered_listeners!(pid)
      {:ok, pid}
    end
  end

  # How long a graceful stop waits for the endpoint to stop accepting
  # before it goes on without it: lookup, suspension and refusal
  # confirmation share this budget, so none can hold the stop indefinitely.
  @suspend_deadline_ms 5_000
  @listener_address_child {__MODULE__, :listener_address}

  @impl true
  def prep_stop(state) do
    # A graceful stop refuses before it drains. Here, before the tree
    # stops, the gate of each open CYFR turns closing, so every new request
    # and connect is refused ("This CYFR is resting. Try again in a
    # moment.") while the ones it admitted finish, and then
    # the endpoint's listening ports close: a new connection is refused at
    # once, and every connection already open stays. The tree then stops:
    # the LiveView socket's drainer tells the tabs it holds to reconnect,
    # and each meets the closed port, or on a connection already open the
    # gate's refusal, and rejoins the restarted server, never this one, while the requests in flight finish within
    # the endpoint's drain (`shutdown_timeout`, `config/config.exs`). This
    # also runs when the tree has already died, where the endpoint serves
    # nothing and there is nothing to close.
    :ok = close_gates()
    _ = suspend_endpoint(CyfrWeb.Endpoint)
    state
  end

  # Each open CYFR's gate turned closing (`Cyfr.Instances.Gate.stop/1`):
  # the server is stopping, and nothing opens the gates again, a failed
  # close's among them. A tree that already died holds no openings'
  # registry, and admits nothing.
  defp close_gates do
    Cyfr.Instances.Gate.stop(Cyfr.Instances.open_instances())
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Stop `endpoint` accepting: each socket server it serves on, its loopback
  listener and, with a browser address, its proxy listener
  (`endpoint_servers/1`), is suspended (`suspend_server/1`). With none,
  there is nothing to do and the answer is `:ok`.

  It never raises and never outlasts `deadline_ms`: the lookup and the
  suspensions run in a process of their own, and one that fails, crashes
  or is still running at the deadline, which kills it, is logged and
  answered `:error`.
  """
  @spec suspend_endpoint(module(), timeout()) :: :ok | :error
  def suspend_endpoint(endpoint, deadline_ms \\ @suspend_deadline_ms) do
    # Monitored and never linked: `prep_stop/1` runs in the application
    # master, which traps exits, so a link would leave an exit message in
    # its mailbox. The outcome is the process's exit reason, and the
    # monitor is flushed on the deadline, so nothing is left behind.
    {pid, ref} =
      spawn_monitor(fn ->
        suspended = Enum.map(endpoint_servers(endpoint), &suspend_server/1)
        if Enum.all?(suspended, &(&1 == :ok)), do: :ok, else: exit({:shutdown, :not_suspended})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, :normal} ->
        :ok

      # `suspend_server/1` has logged each server it could not suspend.
      {:DOWN, ^ref, :process, ^pid, {:shutdown, :not_suspended}} ->
        :error

      {:DOWN, ^ref, :process, ^pid, reason} ->
        Logger.warning(
          "[Cyfr] graceful stop: #{inspect(endpoint)} could not stop accepting " <>
            "(#{Prima.LogFilter.inspect_reason(reason)}); it drains while it still accepts"
        )

        :error
    after
      deadline_ms ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])

        Logger.warning(
          "[Cyfr] graceful stop: #{inspect(endpoint)} did not stop accepting within " <>
            "#{deadline_ms} ms; it drains while it still accepts"
        )

        :error
    end
  end

  @doc """
  The socket servers `endpoint` serves on: every socket server in its
  supervision tree, found as the listener census finds one
  (`listeners/1`), so the loopback listener Phoenix runs as the endpoint's
  own child and the proxy listener under its supervisor
  (`CyfrWeb.Ingress`) are both found. Empty when it serves no listener, as
  under `server: false`, or is not running.
  """
  @spec endpoint_servers(Supervisor.supervisor()) :: [pid()]
  def endpoint_servers(endpoint), do: socket_servers(endpoint)

  defp socket_servers(supervisor) do
    {servers, others} = supervisor |> children() |> Enum.split_with(&socket_server?/1)

    for({_id, pid, _type, _modules} <- servers, is_pid(pid), do: pid) ++
      for {_id, pid, :supervisor, _modules} <- others,
          is_pid(pid),
          server <- socket_servers(pid),
          do: server
  end

  @doc """
  Suspend the socket server `server` (`ThousandIsland.suspend/1`): its
  acceptors end and its listening port closes, so a new connection is
  refused at once, while every connection already open stays until the
  server itself stops. Each call confirms the refusal afresh, including
  after an earlier confirmation failed. A server that cannot be suspended,
  whose refusal cannot be confirmed, or is gone, is logged and answered
  `:error`; this never raises.
  """
  @spec suspend_server(Supervisor.supervisor()) :: :ok | :error
  def suspend_server(server) do
    case safely_suspend(server) do
      :ok ->
        :ok

      failure ->
        Logger.warning(
          "[Cyfr] graceful stop: the socket server #{inspect(server)} could not stop " <>
            "accepting (#{inspect(failure)}); it drains while it still accepts"
        )

        :error
    end
  end

  defp safely_suspend(server) do
    deadline = System.monotonic_time(:millisecond) + @suspend_deadline_ms

    with {:ok, _address} = listener <- suspension_address(server),
         :ok <- ThousandIsland.suspend(server) do
      await_listener_refusal(listener, deadline)
    end
  catch
    kind, reason -> {kind, reason}
  end

  # Retain only the address, never a closure result. It must survive a
  # listener exit or a caller's timeout, and die with the server supervisor.
  # A resumed listener supplies its current address before another suspend.
  defp suspension_address(server) do
    case ThousandIsland.listener_info(server) do
      {:ok, _address} = listener ->
        child = %{
          id: @listener_address_child,
          start: {Agent, :start_link, [fn -> listener end]},
          restart: :temporary
        }

        case Supervisor.start_child(server, child) do
          {:ok, _pid} ->
            listener

          {:error, {:already_started, pid}} ->
            :ok = Agent.update(pid, fn _previous -> listener end)
            listener

          error ->
            error
        end

      :error ->
        case List.keyfind(Supervisor.which_children(server), @listener_address_child, 0) do
          {_, pid, _, _} when is_pid(pid) -> Agent.get(pid, & &1)
          _ -> {:error, :listener_address_unavailable}
        end
    end
  end

  # Process exit schedules the ports' cleanup without awaiting it. Even
  # explicit port_close can defer the Unix driver's OS close to stop_select.
  # Only an observed refusal establishes that the member no longer listens.
  # All of a Thousand Island server's listen sockets share this address.
  # A reset or an `:epipe` is a connection a still-listening socket took and
  # then dropped as it closed: Linux reports a reset that follows the peer's
  # close as EPIPE, which a loaded node whose connect is read late sees.
  defp await_listener_refusal({:ok, address} = listener, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :listener_close_timeout}
    else
      {ip, port} = listener_probe_address(address)

      case :gen_tcp.connect(ip, port, [:binary, active: false], min(remaining, 100)) do
        {:error, :econnrefused} ->
          :ok

        {:ok, socket} ->
          :gen_tcp.close(socket)
          retry_listener_refusal(listener, deadline)

        {:error, reason} when reason in [:econnreset, :epipe, :timeout] ->
          retry_listener_refusal(listener, deadline)

        error ->
          error
      end
    end
  end

  defp retry_listener_refusal(listener, deadline) do
    Process.sleep(1)
    await_listener_refusal(listener, deadline)
  end

  defp listener_probe_address({{0, 0, 0, 0}, port}), do: {{127, 0, 0, 1}, port}

  defp listener_probe_address({{0, 0, 0, 0, 0, 0, 0, 0}, port}),
    do: {{0, 0, 0, 0, 0, 0, 0, 1}, port}

  defp listener_probe_address({:local, path}), do: {{:local, path}, 0}
  defp listener_probe_address(address), do: address

  @doc """
  Refuse the boot when a socket the endpoint mounts (`sockets`, its
  `__sockets__/0`) is on no admission path (`Cyfr.Admission.socket_findings/1`).
  """
  @spec check_endpoint_sockets!([{String.t(), module(), keyword()}]) :: :ok
  def check_endpoint_sockets!(sockets \\ CyfrWeb.Endpoint.__sockets__()) do
    case Cyfr.Admission.socket_findings(sockets) do
      [] ->
        :ok

      findings ->
        raise "the endpoint mounts sockets the admission roster does not name; " <>
                "refusing to boot:\n" <> Enum.map_join(findings, "\n", &("  - " <> &1))
    end
  end

  @doc """
  Refuse the boot when a listener in `listeners` (`listeners/1` of the
  running tree) is on no admission path (`Cyfr.Admission.listener_findings/1`).
  """
  @spec check_listeners!([term()]) :: :ok
  def check_listeners!(listeners) do
    case Cyfr.Admission.listener_findings(listeners) do
      [] ->
        :ok

      findings ->
        raise "listeners run under the supervision tree that the admission roster " <>
                "does not name; refusing to boot:\n" <>
                Enum.map_join(findings, "\n", &("  - " <> &1))
    end
  end

  @doc """
  Refuse the boot when a span processor of the SDK's effective
  configuration (`app_env`, the `:opentelemetry` application environment,
  merged with the operating-system environment as the SDK merges it)
  exports through anything but the `traces_exporter` the runtime
  configuration names. That exporter is the credential scrub wrapping
  OTLP's, and the SDK lets `OTEL_TRACES_EXPORTER` replace it: a replaced
  exporter sends every span as recorded, request paths and all.
  """
  @spec ensure_configured_traces_exporter!(keyword()) :: :ok
  def ensure_configured_traces_exporter!(app_env \\ Application.get_all_env(:opentelemetry)) do
    configured = Keyword.get(app_env, :traces_exporter)

    case :otel_configuration.merge_with_os(app_env) do
      %{sdk_disabled: true} ->
        :ok

      %{processors: processors} ->
        stray =
          for {processor, opts} <- processors,
              not (is_map(opts) and Map.get(opts, :exporter) == configured),
              do: processor

        # The refusal names modules alone: an exporter's options can carry
        # the collector's headers, which a crash report must not print.
        if stray != [] do
          raise "OpenTelemetry is enabled but span processors #{inspect(stray)} do not " <>
                  "export through the configured traces exporter " <>
                  "#{inspect(exporter_module(configured))} " <>
                  "(is OTEL_TRACES_EXPORTER set?); refusing to boot"
        end

        :ok
    end
  end

  defp exporter_module({module, _opts}) when is_atom(module), do: module
  defp exporter_module(module) when is_atom(module), do: module
  defp exporter_module(_other), do: :unknown

  # The socket servers a listener runs: a Bandit server, or a bare
  # ThousandIsland one.
  @socket_servers [Bandit, ThousandIsland]

  @doc """
  The listeners running under `supervisor`: each supervisor in its tree
  that runs a socket server as a direct child, named by its own child id
  (`Opus.HostListener`; `CyfrWeb.Endpoint`, whose own child is the
  loopback listener; `CyfrWeb.Ingress.Proxy`, the proxy listener's), or by
  `supervisor` itself for a socket server started directly under it. A
  server's own subtree is not read, and a child that is gone by the time
  it is asked is skipped: it listens on nothing.
  """
  @spec listeners(Supervisor.supervisor()) :: [term()]
  def listeners(supervisor), do: listeners(supervisor, supervisor)

  defp listeners(supervisor, id) do
    {servers, others} = supervisor |> children() |> Enum.split_with(&socket_server?/1)
    own = if servers == [], do: [], else: [id]

    own ++
      for {child_id, pid, :supervisor, _modules} <- others,
          is_pid(pid),
          listener <- listeners(pid, child_id),
          do: listener
  end

  defp children(supervisor) do
    Supervisor.which_children(supervisor)
  catch
    :exit, _gone -> []
  end

  defp socket_server?({_id, _pid, _type, modules}) when is_list(modules),
    do: Enum.any?(modules, &(&1 in @socket_servers))

  defp socket_server?(_child), do: false

  # Once the tree has started: a listener off the roster stops the tree
  # this start began, then refuses the boot.
  defp refuse_unrostered_listeners!(pid) do
    check_listeners!(listeners(Cyfr.Supervisor))
  rescue
    exception ->
      Supervisor.stop(pid)
      reraise exception, __STACKTRACE__
  end

  @typedoc """
  A supervisor as the census describes it: its id, its strategy, its
  restart intensity (`{max_restarts, max_seconds}`) and its children in
  start order, each a child spec or a supervisor described the same way.
  """
  @type census() ::
          {term(), Supervisor.strategy(), {non_neg_integer(), pos_integer()},
           [census() | Supervisor.child_spec()]}

  # The domains' subtrees: the census reads each one's children through
  # its own `init/1`, the definition its start runs.
  @owners [
    Sanctum.Gate.Supervisor,
    Compendium.Supervisor,
    Opus.Supervisor,
    Opus.Programs,
    Aqua.Supervisor
  ]

  @doc """
  The two tiers in start order, each with its children in start order,
  down through every subtree the tree names. It is read from the child
  specs `start/2` starts, each supervisor's children through the same
  `init/1` its start runs, so no description of the tree can differ from
  the tree a boot starts.
  """
  @spec tiers() :: [census()]
  def tiers, do: Enum.map(layout(), &(&1 |> tier() |> census()))

  # The tiers as the boot builds them: id, strategy, intensity and
  # children in start order.
  defp layout do
    [
      # Every child holds something a later one needs: a subscription in
      # `Cyfr.PubSub`, the open CYFR, its settings. So a restart takes down
      # everything after the child and starts it again in order, and the
      # CYFR is opened again before the first child that admits work.
      {Cyfr.InfraSupervisor, :rest_for_one, {10, 60},
       List.flatten([pre_gate(), instances(), post_gate(), seed_offer()])},
      {Cyfr.WebSupervisor, :one_for_one, {10, 60}, web()}
    ]
  end

  # Emissary's webhook task supervisor (an inbound webhook's delivery)
  # starts before the endpoint and so stops after it: the listeners have
  # closed before the tree stops (`prep_stop/1`), and a delivery already in
  # flight is ended after the endpoint. The endpoint's listeners, the
  # loopback listener and with a browser address the proxy listener
  # (`CyfrWeb.Ingress`), drain their open connections for the
  # `thousand_island_options` `shutdown_timeout` in `config/config.exs`.
  defp web do
    [
      # 30 s: the longest webhook delivery it lets finish.
      Supervisor.child_spec({Task.Supervisor, name: Emissary.Web.TaskSupervisor},
        shutdown: 30_000
      ),
      # The console's sockets and views by the opening they serve
      # (`CyfrWeb.LiveInstances`), and the live processes that asked for a
      # fresh confirmation, by its record (`PrismWeb.SystemLayer`'s
      # askers), before the endpoint whose views register in them.
      CyfrWeb.LiveInstances,
      {Registry, keys: :duplicate, name: PrismWeb.SystemLayer.Askers},
      # The secrets typed into the console's forms, held for the pages that
      # open them, before the endpoint whose sockets hold them. 5 s: its
      # stop, which holds no work in flight.
      Supervisor.child_spec(CyfrWeb.TypedSecrets, shutdown: 5_000),
      CyfrWeb.Endpoint
    ]
  end

  # Before the CYFRs open: only what an opening's declared restore needs,
  # and what must hear its announcements. None of these runs tenant work,
  # projects a credential, dispatches to a provider, starts a backend or
  # recovers anything; each only answers once something else calls it.
  defp pre_gate do
    [
      # The audit roster is the catalog's, read here and handed down: an
      # event is audited exactly when `Cyfr.Telemetry.Catalog` names
      # `:audit` among its consumers. The storage layer holds the handler
      # and the sinks; naming the catalog is the host's part.
      # 5 s: its stop, which holds no work in flight.
      Supervisor.child_spec(
        {Arca.AuditHandler, events: Cyfr.Telemetry.Catalog.consumed_by(:audit)},
        shutdown: 5_000
      ),
      # The web tier's metrics and poller
      CyfrWeb.Telemetry,
      # The bus's server (`Cyfr.Bus`): nothing else names it.
      {Phoenix.PubSub, name: Cyfr.PubSub},
      # Drops this member's cached authorization decisions when any member
      # says one is no longer good. Right after PubSub, and before
      # anything that establishes a caller. 5 s: its stop, which holds no
      # work in flight.
      Supervisor.child_spec(Cyfr.StandingWatch, shutdown: 5_000),
      # The host's telemetry-to-bus bridge, attached before the gate
      # announces a revocation, so the announcement reaches mounted views.
      # 5 s: its stop, which holds no work in flight.
      Supervisor.child_spec(Cyfr.TelemetryBridge, shutdown: 5_000)
    ]
  end

  # The CYFRs this release holds: the openings' registry, their owners'
  # supervisor and the one decider of openings (5 s: its stop, which waits
  # for no decision), then the opening of every CYFR the resolver names
  # for the boot (`open_at_boot/0`), synchronous and a checked success or
  # no boot.
  # Each opening makes the checks the boot made before its gate opens, in
  # the same order (`Cyfr.Instances.Owner`).
  defp instances do
    [
      Cyfr.Instances.Registry,
      Cyfr.Instances.Supervisor,
      Supervisor.child_spec(Cyfr.Instances.Opener, shutdown: 5_000),
      %{
        id: :open_at_boot,
        start: {__MODULE__, :open_at_boot, []},
        restart: :transient,
        type: :worker
      }
    ]
  end

  @doc """
  Open every CYFR the resolver names for the boot
  (`Cyfr.Instances.Resolver.boot/0`), then say how a CYFR with no person
  yet is set up and whether one athanor can fill the execution slots.
  Answers `:ignore` once each opened, so the supervisor starts the next
  child and keeps nothing running for it; a restart of the openings'
  supervisor runs it again, joining an opening still live. A refusal
  answers `{:error, {:not_opened, id, reason}}` after logging the
  refusal's sentence, so the supervisor's start fails and the application
  does not boot, and nothing admits work over a CYFR that did not open.
  """
  @spec open_at_boot() :: :ignore | {:error, {:not_opened, String.t(), term()}}
  def open_at_boot do
    Enum.reduce_while(Cyfr.Instances.Resolver.boot(), {:ok, []}, fn description, {:ok, opened} ->
      case Cyfr.Instances.open(description) do
        {:ok, instance} ->
          {:cont, {:ok, [instance | opened]}}

        {:error, reason} ->
          Logger.error("[Cyfr] FATAL: CYFR #{description.id} did not open: " <> refusal(reason))
          {:halt, {:error, {:not_opened, description.id, reason}}}
      end
    end)
    |> case do
      {:ok, opened} ->
        Enum.each(Enum.reverse(opened), &notice_if_no_person/1)
        warn_if_one_athanor_fills_the_slots()
        :ignore

      refused ->
        refused
    end
  end

  # The sentence an opening's refusal is read by: a check's own, an
  # exception's message, else the reason's shape alone, never its value.
  defp refusal({_step, sentence}) when is_binary(sentence), do: sentence
  defp refusal(sentence) when is_binary(sentence), do: sentence
  defp refusal({%{__exception__: true} = e, _stack}), do: Exception.message(e)
  defp refusal(%{__exception__: true} = e), do: Exception.message(e)
  defp refusal(reason), do: Prima.LoggerContext.shape(reason)

  # After the CYFRs open: everything that admits work — fires a schedule,
  # recovers a turn, starts a backend, serves a host call, dispenses a
  # credential or publishes a result.
  defp post_gate do
    [
      # 5 s: its stop, which leaves a cycle's claim to lapse on its lease.
      Supervisor.child_spec(Cyfr.RetentionScheduler, shutdown: 5_000),
      # The SSE stream slots (`CyfrWeb.SSE.claim_slot/3`): one entry per open
      # stream, which dies with its conn process, so a vanished client frees
      # its slot without bookkeeping.
      CyfrWeb.SSE.Registry,
      # The domains' subtrees, in order: the gate's handlers, the
      # Compendium, execution, the assistant, then the MCP surface.
      Sanctum.Gate.Supervisor,
      Compendium.Supervisor,
      # The slots' caps and the host API's bind and port
      # (`CYFR_HOST_API_BIND`, `CYFR_HOST_API_PORT`) are read here and
      # handed down: a domain's subtree reads no configuration. The
      # listener's drain is the time an open host call has to finish once
      # it stops accepting. The programs controller's local box is the
      # backends service `.env` names (`CYFR_LOCUS_BACKENDS_URL`,
      # `CYFR_LOCUS_BACKENDS_KEY`), spoken to at this boot's generation,
      # with the host's state holding its athanor ledger.
      {Opus.Supervisor,
       slot_caps: Cyfr.RuntimeConfig.execution_slots(),
       bind: Cyfr.RuntimeConfig.host_api_bind(),
       port: Cyfr.RuntimeConfig.host_api_port(),
       drain_ms: 5_000,
       programs: [
         url: Application.get_env(:cyfr, :locus_backends_url),
         root: Application.get_env(:cyfr, :locus_backends_key),
         generation: Cyfr.HostState.generation(),
         host_state: Cyfr.HostState.root()
       ]},
      # Off in the test env: suites drive runners directly, and start the
      # status watch they read.
      {Aqua.Supervisor,
       thread_recovery:
         Prima.TestSeam.value(true, fn -> Application.get_env(:cyfr, :thread_recovery, true) end),
       status_watch:
         switch!(
           :status_watch_enabled,
           Prima.TestSeam.value(true, fn ->
             Application.get_env(:cyfr, :status_watch_enabled, true)
           end)
         )},
      # Aqua's agent index follows its root's changes as the Compendium's
      # registry follows its own (`Compendium.ProjectionReconciler`):
      # every read passes the index's barrier, so nothing waits on this
      # child to be right. 5 s: its terminate detaching its handler.
      Supervisor.child_spec(Aqua.Files.Index, shutdown: 5_000),
      # The inbound `/mcp` calls' tasks (`Emissary.MCP.Router`). 30 s: the
      # longest call it lets finish.
      Supervisor.child_spec({Task.Supervisor, name: Emissary.TaskSupervisor}, shutdown: 30_000),
      # Recurring runs: the runs the scheduler fires are
      # tasks of their own, monitored by it. Last among the domains, so a
      # fire never reaches a tree that is not up, and the first to stop at
      # shutdown. 30 s: the longest run it lets finish.
      Supervisor.child_spec({Task.Supervisor, name: Opus.Schedules.TaskSupervisor},
        shutdown: 30_000
      ),
      # 10 s: its terminate cancelling the timers of every schedule it
      # holds, before a fire can reach a stopping tree.
      Supervisor.child_spec(Opus.Schedules.Scheduler, shutdown: 10_000),
      # The console's: the tincture registry, the requests its shells hold
      # (`Cyfr.Requests`), and the task supervisor its pages start their
      # asynchronous work on. 5 s: each registry's stop, which holds no
      # work in flight; 30 s: the longest page task it lets finish.
      Supervisor.child_spec(Prism.TinctureRegistry, shutdown: 5_000),
      Supervisor.child_spec(Cyfr.Requests, shutdown: 5_000),
      Supervisor.child_spec({Task.Supervisor, name: Prism.TaskSupervisor}, shutdown: 30_000),
      # The table of free-space readings the openings' storage reserve
      # monitors share (`Cyfr.StorageReserve.Readings`). Each monitor reads
      # alone without it, so it starts after the CYFRs open, and its
      # restart restarts nothing that admits work. 5 s: its stop, which
      # holds no work in flight.
      Supervisor.child_spec(Cyfr.StorageReserve.Readings, shutdown: 5_000),
      # The release channel `cyfr update` reads, asked by the status a
      # canvas reads; it never reads in the test env. Last, so its restart
      # restarts nothing that admits work. 5 s: its stop, which holds no
      # work in flight.
      Supervisor.child_spec({Cyfr.ReleaseChannel, release_channel()}, shutdown: 5_000)
    ]
  end

  defp release_channel do
    enabled = Application.get_env(:cyfr, :release_channel_enabled, true)
    if switch!(:release_channel_enabled, enabled), do: [], else: [fetch: false]
  end

  # A boot switch is true or false, and anything else refuses the boot.
  defp switch!(_key, value) when is_boolean(value), do: value

  defp switch!(key, other) do
    raise ArgumentError,
          "config :cyfr, :#{key} must be true or false, got #{Prima.LoggerContext.shape(other)}"
  end

  # Last in the infra tier, and optional: offers new seed media to the
  # athanors that exist, at boot and at each CYFR's later opening. Its
  # start returns before the offer runs, so the
  # web tier does not wait for it; its failure is logged and never stops
  # the boot, and as a temporary child it restarts nothing. The sandboxed
  # test boot omits it with the gate.
  defp seed_offer do
    if boot_work?(), do: [seed_offer_spec()], else: []
  end

  @doc false
  # The seed offer's child spec, read by the shutdown census, which the
  # suite's boot (boot work off) does not start.
  def seed_offer_spec do
    Supervisor.child_spec({Cyfr.SeedOffer, sync: &__MODULE__.sync_seeds/1, follow: true},
      restart: :temporary
    )
  end

  @doc false
  # The seed offer's work for a CYFR, each domain's facade entry: the
  # Compendium's seeded entries made whole against the release, then
  # Aqua's files.
  @spec sync_seeds(Prima.Instance.t()) :: :ok
  def sync_seeds(instance) do
    :ok = Compendium.sync_seeds(instance)
    Aqua.sync_seeds(instance)
  end

  # The seed offer and the no-person notice are boot work, which a test
  # build may turn off with the opening's own (`Cyfr.Instances.Owner.boot_work?/0`).
  defp boot_work?, do: Cyfr.Instances.Owner.boot_work?()

  # The execution slots (`Opus.Slots`) boot on the caps the operator
  # configured (`Cyfr.RuntimeConfig.execution_slots/0`). The ratio warning
  # is said once here, at boot, where an operator can act on it.
  defp warn_if_one_athanor_fills_the_slots do
    {max, key_max} = Cyfr.RuntimeConfig.execution_slots()

    case execution_slot_footprint(max, key_max) do
      :ok -> :ok
      {:warn, message} -> Logger.warning(message)
    end
  end

  @doc """
  The boot's warning for an execution-slot configuration under which one
  athanor can hold every slot of the machine: `max` slots against `key_max`
  roots per athanor. Answers `:ok`, or `{:warn, message}`, which the boot
  logs.

  One athanor's roots each carry a chain down to the authority depth cap,
  and children are exempt from the per-athanor cap by design (a chain
  that cannot get a child slot waits while holding its root slot, which
  is a deadlock, not a limit), so the cap bounds an athanor's roots and
  not its footprint. Capping children is not the fix; the lever is the
  ratio.
  """
  @spec execution_slot_footprint(pos_integer(), pos_integer()) :: :ok | {:warn, String.t()}
  def execution_slot_footprint(max, key_max) do
    footprint = Prima.Slots.max_key_footprint(key_max)

    if footprint >= max do
      {:warn,
       "[Opus.Slots] one athanor can hold every slot on this machine: " <>
         "#{key_max} roots x depth #{Prima.Authority.depth_cap()} = #{footprint} >= " <>
         "#{max} slots. Children are exempt from the per-athanor cap by design (a chain " <>
         "must be able to finish), so the cap bounds roots, not footprint. Lower " <>
         "CYFR_OPUS_MAX_CONCURRENT_PER_TENANT or raise " <>
         "CYFR_OPUS_MAX_CONCURRENT to keep one athanor off the whole pool."}
    else
      :ok
    end
  end

  defp tier({name, strategy, {max_restarts, max_seconds}, children}) do
    %{
      id: name,
      start:
        {Supervisor, :start_link,
         [
           children,
           [
             strategy: strategy,
             name: name,
             max_restarts: max_restarts,
             max_seconds: max_seconds
           ]
         ]},
      type: :supervisor
    }
  end

  # A child as the census describes it: a supervisor the tree builds
  # (a tier or a group, started through `Supervisor.start_link/2`) or a
  # domain's subtree is read through the `init/1` its start runs; any
  # other child is its spec.
  defp census(child) do
    case Supervisor.child_spec(child, []) do
      %{id: id, start: {Supervisor, :start_link, [children, opts]}} ->
        flags = Keyword.take(opts, [:strategy, :max_restarts, :max_seconds])
        described(id, Supervisor.init(children, flags))

      %{id: id, start: {owner, :start_link, [opts]}} when owner in @owners ->
        described(id, owner.init(opts))

      spec ->
        spec
    end
  end

  defp described(id, {:ok, {flags, children}}),
    do: {id, flags.strategy, {flags.intensity, flags.period}, Enum.map(children, &census/1)}

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    CyfrWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  # With the link on, the endpoint makes the tunnel listener's socket in a
  # folder the image makes: a boot whose folder is missing, or not this
  # server's to write, is refused before anything starts, in a sentence
  # naming it (`CyfrWeb.Ingress.tunnel_folder/1`).
  defp link_socket_check! do
    case Keyword.get(Application.get_env(:cyfr, CyfrWeb.Endpoint, []), :tunnel) do
      nil ->
        :ok

      path ->
        case CyfrWeb.Ingress.tunnel_folder(path) do
          :ok -> :ok
          {:error, sentence} -> raise "[Cyfr] FATAL: " <> sentence
        end
    end
  end

  defp attach_webhook_verify_failed_logger do
    handler_id = "cyfr-webhook-verify-failed-log"

    # Detaching first makes the call idempotent across application restarts
    # in iex `:application.stop/start` cycles. Errors from detach when no
    # handler is attached are explicitly safe per :telemetry docs.
    _ = :telemetry.detach(handler_id)

    :telemetry.attach(
      handler_id,
      [:cyfr, :emissary, :webhook, :verify_failed],
      &__MODULE__.log_webhook_verify_failed/4,
      nil
    )
  end

  @doc false
  def log_webhook_verify_failed(_event, _measurements, metadata, _config) do
    Logger.warning(
      "[Webhook] verify_failed slug=#{inspect(metadata[:slug])} reason=#{metadata[:reason]}"
    )
  end

  # The CORS allowlist is an explicit one, never the wildcard. Fail closed
  # at boot in a real release (gated on RELEASE_ROOT, so dev/test are never
  # blocked); warn loudly otherwise.
  defp enforce_cors_not_wildcard do
    decision =
      cors_enforcement(
        Cyfr.RuntimeConfig.cors_allowed_origins(),
        Cyfr.RuntimeConfig.release?()
      )

    case decision do
      :ok -> :ok
      {:raise, message} -> raise message
      {:warn, message} -> Logger.warning(message)
    end
  end

  @doc """
  The boot's decision on the CORS allowlist: a deployment names its CORS
  origins in an explicit allowlist, never the wildcard, since every one
  signs people in. With the wildcard, a release (`real_release?`, a
  `RELEASE_ROOT` boot) answers `{:raise, message}` and any other boot
  `{:warn, message}`; every other configuration answers `:ok`.
  """
  @spec cors_enforcement(term(), boolean()) :: :ok | {:raise, String.t()} | {:warn, String.t()}
  def cors_enforcement(origins, real_release?) do
    if "*" in List.wrap(origins) do
      message =
        "[Cyfr] FATAL: CORS wildcard \"*\" is configured, and CYFR admits only the " <>
          "origins it names. Set CYFR_CORS_ALLOWED_ORIGINS (comma-separated origins) — or " <>
          ":cyfr, :cors_allowed_origins in config — to an explicit origin allowlist."

      if real_release? do
        {:raise, message}
      else
        {:warn, message <> " (boot-raise suppressed outside a release)"}
      end
    else
      :ok
    end
  end

  # A CYFR with no person yet is set up by its first person, its
  # administrator: through its setup link (`cyfr up` prints it, a hosting
  # machine's create answers it), or Open CYFR in the CYFR app that set it
  # up. Said at boot, under `mix phx.server` and in releases alike,
  # after `not_set_up_marker/0`, which `cyfr up` reads from the log; never
  # with the token. The sandboxed test boot, which holds no database
  # connection here, skips it, and a store that cannot answer says
  # nothing rather than blocking the boot.
  defp notice_if_no_person(instance) do
    if boot_work?() do
      case Sanctum.Tenancy.Users.list_by_id(instance, limit: 1) do
        {:ok, []} -> Logger.warning(not_set_up_notice(instance))
        _people_or_unanswered -> :ok
      end
    end
  end

  @doc """
  What the boot's notice for a CYFR with no person yet begins with: the
  line `cyfr` looks for in the service's log. It means no one was set up
  at this boot. Its counterpart, `Arca.InstallationClaims.set_up_marker/0`
  ("[Cyfr] Set up:"), is logged once the installation gains its first
  person, by the mint that made them; after it this line no longer
  stands.
  """
  @spec not_set_up_marker() :: String.t()
  def not_set_up_marker, do: "[Cyfr] Not set up:"

  @doc """
  The boot's line for a CYFR with no person yet. While its setup link can
  set it up, or no token is set, it begins with `not_set_up_marker/0`; a
  spent link's line begins otherwise, so `cyfr` offers no link that no
  longer works. It never carries the token.
  """
  @spec not_set_up_notice(Prima.Instance.t()) :: String.t()
  def not_set_up_notice(%Prima.Instance{} = instance) do
    case Sanctum.Newcomer.setup_state(instance) do
      {:ok, :none} ->
        not_set_up_marker() <>
          " no one is set up on this CYFR yet, and CYFR_SETUP_TOKEN is unset, so no one can " <>
          "set it up: run `cyfr down`, then `cyfr up`, which writes one into .env."

      {:ok, :spent} ->
        "[Cyfr] Setup link spent: no one is set up on this CYFR yet, and its setup link is " <>
          "spent (a restore spends it), so no one can set it up with it: take CYFR_SETUP_TOKEN " <>
          "out of .env, then run `cyfr down` and `cyfr up`, which writes a new one."

      _open_or_unanswered ->
        not_set_up_marker() <>
          " no one is set up on this CYFR yet. Its first person, who administers it, opens " <>
          "its setup link (#{Sanctum.shared_address(instance)}/setup#…), or presses Open CYFR " <>
          "in the CYFR app that set it up."
    end
  end

  @doc """
  Refuse the boot when a declared stream (`Sanctum.Catalog.stream_entries/0`,
  or `entries`) names a topic `Cyfr.Bus` does not roster, one no grant can
  scope, or a refresh no module exports (`stream_topic_findings/1`).
  """
  @spec check_stream_topics!([{module(), Prima.Provider.Stream.t()}]) :: :ok
  def check_stream_topics!(entries \\ Sanctum.Catalog.stream_entries()) do
    case stream_topic_findings(entries) do
      [] ->
        :ok

      findings ->
        raise "declared streams name topics the bus cannot carry or refreshes that do not " <>
                "exist; refusing to boot:\n" <> Enum.map_join(findings, "\n", &("  - " <> &1))
    end
  end

  @doc """
  One sentence per declared stream whose topic is not on the `Cyfr.Bus`
  roster (`Cyfr.Bus.topic?/1`), is on it but cannot carry the stream's
  grant (`Cyfr.Bus.grantable?/2`), or whose `refresh` is not a function
  of arity 2 its module exports, naming the provider, the stream and the
  topic. A filtering stream's subject selects payloads on one topic, so
  its grant is checked as one that takes no subject. Empty when every
  stream rides a topic a grant can scope and refreshes through a function
  that exists, so a missing refresh refuses the boot rather than a
  delivery.
  """
  @spec stream_topic_findings([{module(), Prima.Provider.Stream.t()}]) :: [String.t()]
  def stream_topic_findings(entries) when is_list(entries) do
    for {provider, %Prima.Provider.Stream{} = stream} <- entries,
        finding = stream_topic_finding(stream),
        do: "#{inspect(provider)} declares #{stream.name} on #{inspect(stream.topic)}: #{finding}"
  end

  defp stream_topic_finding(stream) do
    topic_subject? = not is_nil(stream.subject) and is_nil(stream.filter)

    cond do
      not Cyfr.Bus.topic?(stream.topic) ->
        "the bus declares no such topic"

      not Cyfr.Bus.grantable?(stream.topic, topic_subject?) ->
        "the topic is not a tenant topic of the stream's subject shape"

      not refresh_exported?(stream.refresh) ->
        "its refresh is not a function of arity 2 its module exports"

      true ->
        nil
    end
  end

  defp refresh_exported?(nil), do: true

  defp refresh_exported?({module, function}) when is_atom(module) and is_atom(function),
    do: Code.ensure_loaded?(module) and function_exported?(module, function, 2)

  defp refresh_exported?(_refresh), do: false

  defp validate_webhook_max_body_bytes! do
    case Cyfr.RuntimeConfig.webhook_max_body_bytes() do
      {:ok, _bytes} -> :ok
      {:error, message} -> raise "[Cyfr] FATAL: #{message}"
    end
  end
end
