# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Ingress do
  @moduledoc """
  The endpoint's listeners, and the ingress each one tags its requests
  with. The listener that accepted a request is the boundary: no header,
  `Host` or `Origin` stands in for it.

  The endpoint's Phoenix adapter (`adapter:` in `config/config.exs`)
  starts them as server children of the endpoint's own supervisor, so they
  start after its configuration, stop after Phoenix's socket drainer has
  closed the sockets they carry, and neither starts under `server: false`:

    * the loopback listener, the endpoint's `http:` options, in every
      mode: the address this machine's loopback reaches
      (`CYFR_BIND_ADDRESS:CYFR_PORT`). It is Phoenix's own child,
      `{endpoint, :http}`.
    * the proxy listener, the endpoint's `proxy:` options (its `ip:` and
      `port:`), with a browser address alone: the address Tailscale
      Serve, Caddy or the person's own proxy forwards to (`CYFR_PROXY_BIND_ADDRESS:CYFR_PROXY_PORT`).
      It runs under its own supervisor, the child `CyfrWeb.Ingress.Proxy`
      the admission roster names, so the census tells it from the loopback
      listener (`Cyfr.Application.listeners/1`). It takes every Bandit
      option of the loopback listener but its address and port, so the
      drain, the read timeout and HTTP/1.1 alone hold on both.
    * the tunnel listener, the endpoint's `tunnel:` option (a socket's
      path), while the link is on: the Unix socket the link service
      carries its admitted installations' requests to
      (`CYFR_LINK_SOCKET`), in a directory only the one user cyfr and the
      link service run as enters. It runs under its own supervisor, the
      child `CyfrWeb.Ingress.Tunnel`, takes the loopback listener's Bandit
      options but its address, and removes a socket a stopped boot left
      before it listens.

  `config/runtime.exs` writes all three from the home's access settings
  (`Cyfr.RuntimeConfig.resolve_access/1`). The endpoint serves no TLS
  listener of its own: TLS is the proxy's.

  Each listener's plug is this module around the endpoint, and its first
  act tags the request with the listener (`Sanctum.ClientIp.put_ingress/2`):
  in `conn.private`, and as the one `x-cyfr-ingress` request header after
  every copy the client sent is deleted, so a socket transport's
  `connect_info` carries the listener's tag and never a client's. It runs
  before the endpoint's `call/2`, and so before `socket_dispatch` hands
  the request to a socket transport.

  Every socket transport is a WebSocket upgrade (`socket_transports/1`),
  and one whose `Origin` is not its listener's address (`Sanctum.address/1`:
  the private address on the loopback and tunnel listeners, the browser
  address on the proxy listener) is refused 403 through `CyfrWeb.ApiError`
  (`:origin_rejected`, the API origin check's refusal), so a page at one
  address opens no socket at the other. An upgrade with no `Origin`, a program's and not a browser's,
  passes, as Phoenix's own check passes it; the endpoint's `check_origin`
  is off, since it cannot see the listener.

  A refused upgrade writes one line to the server's log, the origin it
  was sent from and the address its listener answers, a few a minute at
  most, since the page that opened it shows nothing.

  On the proxy listener it also sets the request's scheme to `https`
  and, once the CYFR is chosen, its port to that CYFR's browser
  address's port: the proxy terminated the TLS
  the client spoke, so a URL the request names itself by
  (`Plug.Conn.request_url/1`, the OAuth grant callback's) is the home's
  own address. And it registers the endpoint's HSTS
  (`CyfrWeb.Plugs.ApiSecurityHeaders.maybe_hsts/1`) on every response the
  listener sends, success, error and a refusal made before any pipeline
  alike, its own socket refusal among them.

  ## The CYFR a request reaches

  Straight after the tag, before the endpoint reads anything of the
  request, a cookie among it, and before the origin check, the route (the listener, the request's host as its routing
  key and, on the tunnel, the peer, `Cyfr.Instances.Route`) is resolved
  through the port (`Cyfr.Instances.Resolver.acquire/1`), and the
  request takes a request ticket of that opening's gate
  (`Cyfr.Instances.Gate.admit/2`), returned when the endpoint's call
  returns and kept by an upgraded connection for its socket's life. A
  route no CYFR here answers to is refused 404 with a body that names
  nothing; one whose CYFR is closing 503 with `Retry-After: 5`, "This
  CYFR is resting. Try again in a moment."; one whose CYFR cannot be
  served now 503, "This CYFR is being looked after. Try again later.",
  a refusal logged as the admission decision a lost lease always made
  (class `not_owner`, under request and call ids minted here). While an
  opening is live and its gate is shut, the decision is recorded in its
  file; between openings this server holds no file and writes nothing to
  one, so the refusal is counted (`[:cyfr, :sanctum, :decision, :lost]`)
  and logged, and no row is written.
  On the proxy listener the host is the one the trusted proxy forwards,
  so a request for any host but a CYFR's browser address is refused
  there, and one whose request target names another host than its `Host`
  header (an absolute-form target), or whose host has an empty label, is
  refused 404 before any CYFR is asked. The one request no CYFR is chosen
  for is the machine's health on the loopback listener (`/api/health` and below), which a probe reads
  whatever is open: it takes no ticket and says why it is not ready
  rather than being refused. On the proxy and tunnel listeners health is
  resolved like every other request. Choosing the CYFR discharges no other check: the origin check
  above and the tunnel's below run after it. A socket's connect is
  admitted as a request is, from its `connect_info` (`admit_connect/1`):
  its process takes a ticket of the gate of the CYFR the connect reaches
  and holds it for the socket's life.

  ## The tunnel listener

  The tunnel listener decides every request before it routes it, a
  socket's upgrade among them (`tests/fixtures/link.json`'s `control`):

    * `/link/control` is the link service's control channel
      (`CyfrWeb.Ingress.LinkControl`), the one request that carries no peer:
      one that names a peer, or does not carry the link's secret, is
      refused 403.
    * Every other request names its peer in exactly one well-formed
      `x-cyfr-link-peer` header (`Sanctum.ClientIp.put_peer/1`), read on
      each request and never from the connection, or is refused 400.
    * Then the peer's standing decides (`Sanctum.Link.reach/2`): a peer on
      the device list is served; while no person is set up here any peer
      is provisional and is served the setup surface alone (`/setup`,
      `/login`, the live socket, the device channel and the static
      assets, each of which admits nothing without the setup token); a
      joining peer is served the joining surface alone (below); every
      other request is refused 403, the one answer for a path that
      exists and for one that does not, so it shows no route.

  ## The joining surface

  A joining peer, one on no install row while this CYFR is open to
  joining, is served an allow list of exact requests, and every other is
  refused 403 as above:

    * `GET` or `HEAD` of `/login`, the account service's discovery: a
      document that names the directory (`data-account-directory`,
      `Sanctum.directory_url/0`) and nothing else, no page, no session
      and no LiveView, from which the CYFR app learns where its account
      lives;
    * the device channel's upgrade (`/device/websocket`), whose connection
      takes a hello and its answer and refuses a connect or a renewal
      while its peer stands on no install row
      (`Emissary.Web.DeviceChannel`).

  Its sockets are bounded for each CYFR: at most 8 at once among all
  joining peers, and 2 for any one of them (`Sanctum.Link.joining_socket/4`),
  a seat a live joining socket's alone: a request not upgraded gives its
  seat back as it is answered, and a socket its seat as its device is
  admitted or it ends. Past either bound a newcomer is refused 429
  before it is upgraded: past all of them as too many joining at once
  (`:joining_full`), past its own as asking too often
  (`:asking_too_often`). A socket that stays unproven past its challenge's
  lifetime, or its hello's request, is closed by the channel. And a
  joining peer's requests are bounded, 30 a minute, the rest refused
  429 as its own (`:asking_too_often`).

  A served peer's socket upgrade then meets the origin check above, as on
  every listener: its `Origin` is the private address or none, and a
  refused one is logged alike. A socket a served peer upgrades is tracked
  by its peer (`Sanctum.Link.track/3`), so a change that ends the peer's
  standing closes it at once.
  """

  @behaviour Plug

  import Plug.Conn,
    only: [
      get_req_header: 2,
      halt: 1,
      put_private: 3,
      put_resp_header: 3,
      register_before_send: 2,
      send_resp: 3
    ]

  require Logger

  alias Cyfr.Instances.{Gate, Resolver, Route}
  alias CyfrWeb.Plugs.{ApiSecurityHeaders, CallIdentity}

  # The proxy and tunnel listeners' child ids under the endpoint's
  # supervisor, the names the admission roster and the listener census
  # know them by.
  @proxy __MODULE__.Proxy
  @tunnel __MODULE__.Tunnel

  # The tunnel listener's setup surface: what a provisional peer is
  # served while no person is set up here.
  @setup_pages [["setup"], ["login"]]
  @setup_sockets [["live", "websocket"], ["device", "websocket"]]
  @static_paths CyfrWeb.static_paths()

  # The joining surface's bounds (the module doc): its sockets at once
  # among every joining peer of a CYFR, and for any one of them.
  @joining_sockets 8
  @joining_sockets_per_peer 2
  # A joining peer's requests a minute (the module doc).
  @joining_requests 30

  # How many lines a minute a refusal's warning writes per key: a client's
  # flood of refused requests cannot fill the log.
  @refusals_logged 5

  # The ticket a socket's connect took inside the request that carries
  # its upgrade, in that request's process: kept for the socket's life
  # when the request ends upgraded, returned with the request's own
  # ticket when it does not (`holding/3`).
  @connect_ticket {__MODULE__, :connect_ticket}

  # Where a request carries the CYFR it was admitted for (`instance!/1`).
  @instance :cyfr_instance

  @doc false
  # Phoenix's adapter callback: the endpoint's listeners as children of
  # its supervisor, the loopback listener always and the proxy listener
  # when the endpoint is configured with `proxy:`.
  @spec child_specs(module(), keyword()) :: [Supervisor.child_spec()]
  def child_specs(endpoint, config) do
    if config[:https] do
      raise ArgumentError,
            "the endpoint is configured with https:, but it serves no TLS listener " <>
              "of its own: TLS is the proxy's in front of its proxy listener"
    end

    http = Keyword.fetch!(config, :http)
    plug = endpoint_plug(config[:code_reloader], endpoint)
    base = [display_plug: endpoint, scheme: :http, otp_app: Keyword.fetch!(config, :otp_app)]

    loopback =
      [plug: {__MODULE__, {:loopback, plug, endpoint}}]
      |> Kernel.++(base)
      |> Kernel.++(http)
      |> Bandit.child_spec()
      |> Supervisor.child_spec(id: {endpoint, :http})

    proxy =
      case config[:proxy] do
        nil ->
          []

        address ->
          server =
            [plug: {__MODULE__, {:proxy, plug, endpoint}}]
            |> Kernel.++(base)
            |> Kernel.++(Keyword.drop(http, [:ip, :port]))
            |> Kernel.++(Keyword.take(address, [:ip, :port]))
            |> Bandit.child_spec()

          [
            %{
              id: @proxy,
              start: {Supervisor, :start_link, [[server], [strategy: :one_for_one]]},
              type: :supervisor
            }
          ]
      end

    tunnel =
      case config[:tunnel] do
        nil ->
          []

        path ->
          server =
            [plug: {__MODULE__, {:tunnel, plug, endpoint}}]
            |> Kernel.++(base)
            |> Kernel.++(Keyword.drop(http, [:ip, :port]))
            |> Kernel.++(ip: {:local, path}, port: 0)
            |> Bandit.child_spec()

          [
            %{
              id: @tunnel,
              start: {__MODULE__, :start_tunnel, [path, server]},
              type: :supervisor
            }
          ]
      end

    [loopback | proxy] ++ tunnel
  end

  @doc false
  # The tunnel listener's supervisor, started once the socket a stopped
  # boot left at `path` is gone: a Unix socket's listen fails on a path
  # that exists. The path is the compose file's, in a directory only the
  # one user cyfr and the link service run as enters.
  @spec start_tunnel(Path.t(), Supervisor.child_spec()) :: Supervisor.on_start()
  def start_tunnel(path, server) do
    # arca:bypass-ok=D — the tunnel listener's own Unix socket, an OS endpoint and no athanor's file.
    _ = File.rm(path)
    Supervisor.start_link([server], strategy: :one_for_one)
  end

  @doc """
  Whether the folder of the tunnel listener's socket `path` is there for
  this server to make the socket in: `:ok`, or `{:error, sentence}`,
  naming the folder, why it does not serve and who makes it, with which
  the boot is refused before anything starts (`Cyfr.Application`). The
  image makes `/run/cyfr-link`, which the compose file shares with the
  link service; another folder, or a release run outside the image, is
  its operator's to make.
  """
  @spec tunnel_folder(Path.t()) :: :ok | {:error, String.t()}
  def tunnel_folder(path) when is_binary(path) do
    folder = Path.dirname(path)

    # arca:bypass-ok=D — the folder of the tunnel listener's own Unix socket, an OS endpoint and no athanor's file.
    case File.stat(folder) do
      {:ok, %File.Stat{type: :directory, access: access}} when access in [:write, :read_write] ->
        :ok

      {:ok, %File.Stat{type: :directory}} ->
        {:error, unfit_folder(path, folder, "is not this server's to write")}

      {:ok, %File.Stat{}} ->
        {:error, unfit_folder(path, folder, "is not a folder")}

      {:error, :enoent} ->
        {:error, unfit_folder(path, folder, "does not exist")}

      {:error, reason} ->
        # arca:bypass-ok=D — the words of the stat's own error above; it touches no file.
        {:error, unfit_folder(path, folder, "could not be read (#{:file.format_error(reason)})")}
    end
  end

  defp unfit_folder(path, folder, why) do
    "CYFR_LINK is on, and the folder of the link's socket (CYFR_LINK_SOCKET, #{path}), " <>
      "#{folder}, #{why}, so the endpoint could not listen for the link service. " <>
      "Nothing started. The image makes /run/cyfr-link, which the compose file shares with " <>
      "the link service; for another folder, or a release run outside the image, its " <>
      "operator makes the folder one the user the server runs as can reach and write, or " <>
      "runs `cyfr access link off`."
  end

  @doc false
  # Phoenix's adapter callback, `c:Phoenix.Endpoint.server_info/1`: the
  # loopback listener is Phoenix's own `{endpoint, :http}` child.
  @spec server_info(module(), :http | :https) ::
          {:ok, ThousandIsland.Transport.socket_info()} | :error | {:error, :no_server_found}
  def server_info(endpoint, scheme), do: Bandit.PhoenixAdapter.server_info(endpoint, scheme)

  # The plug a listener hands its requests to, as Phoenix's Bandit adapter
  # picks it: the endpoint, behind the code reloader's sync when that is on.
  defp endpoint_plug(code_reload?, endpoint) do
    if code_reload?, do: {Phoenix.Endpoint.SyncCodeReloadPlug, {endpoint, []}}, else: endpoint
  end

  @doc """
  The routed path (`path_info`) of each socket transport `endpoint`
  mounts (its `__sockets__/0`): a mount's path joined with its WebSocket's
  `:path`. Every one is a WebSocket. A long-poll transport resumes its
  socket by a token from any listener, with no `Origin` a page at its own
  address sends, so a mount that enables one is refused here, at the
  endpoint's start.
  """
  @spec socket_transports(module()) :: [[String.t()]]
  def socket_transports(endpoint) do
    # Long-poll is looked for on every mount, whatever its WebSocket says:
    # Phoenix enables the two transports apart.
    Enum.flat_map(endpoint.__sockets__(), fn {path, _socket, opts} ->
      if transport_config(opts, :longpoll, false) != false,
        do:
          raise(
            ArgumentError,
            "the socket #{path} enables long-poll: every socket is a WebSocket"
          )

      case transport_config(opts, :websocket, true) do
        false ->
          []

        config ->
          [String.split(path <> Keyword.get(config, :path, "/websocket"), "/", trim: true)]
      end
    end)
  end

  defp transport_config(opts, transport, default) do
    case Keyword.get(opts, transport, default) do
      true -> []
      config -> config
    end
  end

  @impl Plug
  def init({ingress, plug, endpoint}) when ingress in [:loopback, :proxy, :tunnel] do
    {module, opts} =
      case plug do
        {module, opts} -> {module, opts}
        module -> {module, []}
      end

    sockets = socket_transports(endpoint)

    {ingress, module, module.init(opts), sockets}
  end

  @impl Plug
  def call(conn, {:tunnel, module, opts, sockets}) do
    conn = Sanctum.ClientIp.put_ingress(conn, :tunnel)

    # The peer is put on the request the CYFR is admitted for, so the
    # admitted request, the one served, carries both.
    {conn, peered} =
      case Sanctum.ClientIp.put_peer(conn) do
        {:ok, peered} -> {peered, :ok}
        none_or_invalid -> {conn, none_or_invalid}
      end

    # The CYFR is chosen first; the link's own checks run after the
    # choice, as they ran before it.
    admitted(conn, Route.new(:tunnel, conn.host, Sanctum.ClientIp.peer(conn)), fn conn ->
      case {conn.path_info, peered} do
        {["link", "control"], _peered} ->
          CyfrWeb.Ingress.LinkControl.call(conn)

        {path, :ok} ->
          tunnel(conn, path, module, opts, sockets)

        {_path, _none_or_invalid} ->
          CyfrWeb.ApiError.halt(conn, 400, :link_peer_invalid, nil)
      end
    end)
  end

  def call(conn, {ingress, module, opts, sockets}) do
    conn = conn |> Sanctum.ClientIp.put_ingress(ingress) |> listener(ingress)

    cond do
      machine_health?(ingress, conn.path_info) ->
        module.call(conn, opts)

      route = route(conn, ingress) ->
        admitted(conn, route, fn conn ->
          conn = proxied_port(conn, ingress)

          case socket_origin(conn, ingress, sockets) do
            :ok ->
              module.call(conn, opts)

            {:refused, origin} ->
              refuse_origin(conn, ingress, origin)
          end
        end)

      true ->
        refuse_route(conn, :unknown)
    end
  end

  # The route a request names. On the proxy listener its host is the one
  # the trusted proxy forwards: the one `Host` header, whose routing key
  # an absolute-form request target's authority (the host Bandit chose)
  # must share. A host with no key (`Cyfr.Instances.Route.routing_host/1`:
  # an empty label, a malformed authority) is no browser address's.
  # Either refusal is `nil`: no CYFR is asked.
  defp route(conn, :loopback), do: Route.new(:loopback, conn.host)

  defp route(conn, :proxy) do
    route = Route.new(:proxy, conn.host)

    with [forwarded] <- get_req_header(conn, "host"),
         key when is_binary(key) and key != "" <- route.host,
         ^key <- Route.routing_host(forwarded) do
      route
    else
      _disagrees_or_no_key -> nil
    end
  end

  @doc false
  # The machine's health, asked on its own listener: answered whatever
  # CYFR is open, with no ticket, so a probe reads why it is not ready (the
  # lease lost, no opening live) and not a refusal. Elsewhere health is a
  # CYFR's request like any other. The endpoint's test seam asks it too,
  # so it chooses no CYFR where the ingress chooses none.
  @spec machine_health?(Sanctum.ClientIp.ingress() | nil, [String.t()]) :: boolean()
  def machine_health?(:loopback, ["api", "health" | _rest]), do: true
  def machine_health?(_ingress, _path), do: false

  @doc """
  The CYFR the ingress admitted `conn` or a LiveView's `socket` for: put
  in the request by the ingress before any plug reads it, and carried
  into a LiveView in its `connect_info` (`CyfrWeb.LiveSocket`), on its
  dead render (the request) as on its live mount. It is the one source of
  a request's CYFR before authentication; an authenticated pipeline reads
  its context's. Raises where no CYFR was admitted: the loopback
  listener's machine health, which no CYFR admits, never asks.
  """
  @spec instance!(Plug.Conn.t() | Phoenix.LiveView.Socket.t()) :: Prima.Instance.t()
  def instance!(conn_or_socket) do
    case instance(conn_or_socket) do
      %Prima.Instance{} = instance -> instance
      nil -> raise ArgumentError, "no CYFR was admitted for this request"
    end
  end

  @doc """
  The CYFR the ingress admitted `conn` or `socket` for (`instance!/1`), or
  nil where none was: a request the ingress refused before choosing one,
  and the machine's health.
  """
  @spec instance(Plug.Conn.t() | Phoenix.LiveView.Socket.t()) :: Prima.Instance.t() | nil
  def instance(%Plug.Conn{private: private}), do: Map.get(private, @instance)

  def instance(%Phoenix.LiveView.Socket{private: %{connect_info: %Plug.Conn{} = conn}}),
    do: instance(conn)

  def instance(%Phoenix.LiveView.Socket{private: %{connect_info: %{} = connect_info}}),
    do: Map.get(connect_info, :instance)

  def instance(%Phoenix.LiveView.Socket{}), do: nil

  @doc false
  # The admitted CYFR, put on the request: the ingress's own step, and the
  # endpoint's test seam's for a request `Phoenix.ConnTest` hands it past
  # every listener (`CyfrWeb.Endpoint`).
  @spec put_instance(Plug.Conn.t(), Prima.Instance.t()) :: Plug.Conn.t()
  def put_instance(%Plug.Conn{} = conn, %Prima.Instance{} = instance),
    do: put_private(conn, @instance, instance)

  @doc """
  Admit a socket's connect, as a request is admitted: the CYFR its
  `connect_info` reaches (the listener's tag in `:x_headers`, the
  request's `:uri` and, on the tunnel, the peer), and a ticket of that
  opening's gate for the calling process, the socket's, which holds it
  for the socket's life (its death returns it). Inside a listener's
  request the ticket is the upgrade's: a request that does not end
  upgraded, its upgrade failing after the connect, returns it when the
  endpoint's call returns. Answers the instance the
  connect was admitted for, or why none: a `connect_info` that names no
  listener or no host reaches no CYFR, and a gate that admits nothing
  (shut, or its lease past its countdown) refuses the connect though the
  route still names its opening.
  """
  @spec admit_connect(map()) ::
          {:ok, Prima.Instance.t()}
          | {:error, Cyfr.Instances.Resolver.refusal() | :closing | :closed}
  def admit_connect(connect_info) when is_map(connect_info) do
    with entry when entry != nil <- Sanctum.ClientIp.ingress_from_connect_info(connect_info),
         %URI{host: host} when is_binary(host) <- Map.get(connect_info, :uri),
         route = Route.new(entry, host, Sanctum.ClientIp.peer_from_connect_info(connect_info)),
         {:ok, instance} <- Resolver.acquire(route),
         {:ok, ticket} <- Gate.admit(instance, :request) do
      Process.put(@connect_ticket, ticket)
      {:ok, instance}
    else
      {:error, refusal} -> {:error, refusal}
      _no_listener_or_host -> {:error, :unknown}
    end
  end

  # The route's CYFR and a ticket of its gate, then `serve`, before any
  # plug reads a cookie; or the refusal a person reads, the endpoint
  # untouched. A gate that ended between the choice and the ticket is
  # refused as unavailable: the next opening serves.
  defp admitted(conn, route, serve) do
    case Resolver.acquire(route) do
      {:ok, instance} ->
        case Gate.admit(instance, :request) do
          {:ok, ticket} ->
            holding(put_instance(conn, instance), ticket, serve)

          # A live opening whose gate admits nothing: the refusal is
          # recorded in that opening's file.
          {:error, :closed} ->
            conn |> not_admitting(route.entry, instance) |> refuse_route(:unavailable)

          {:error, reason} ->
            refuse_route(conn, reason)
        end

      {:error, :unavailable} ->
        conn |> not_admitting(route.entry, nil) |> refuse_route(:unavailable)

      {:error, reason} ->
        refuse_route(conn, reason)
    end
  end

  # No opening admits the request: the lease is lost, or no opening is
  # live. That is an admission refusal made before any pipeline, so it is
  # logged, and recorded once while an opening is live and its gate shut,
  # as the stale owner's refusal always was, under a request and call id
  # minted here: class not_owner, no actor, a null tenant
  # (`CyfrWeb.Plugs.CallIdentity`). Between openings no decision writer
  # runs, since no file is held: the refusal is counted and logged, and
  # no row is written. A host no CYFR answers to records nothing.
  defp not_admitting(conn, ingress, instance) do
    if Prima.RateLimiter.check({__MODULE__, :not_admitting, ingress}, @refusals_logged, 60_000) ==
         :ok do
      Logger.warning(
        "[CyfrWeb.Ingress] refused a request on the #{ingress} listener: no opening of " <>
          "this CYFR admits it now (its lease is lost, or no opening is live)"
      )
    end

    conn
    |> then(&if(instance, do: put_instance(&1, instance), else: &1))
    |> CallIdentity.mint()
    |> CallIdentity.refused(Sanctum.Refusals.classify(:control_plane_lost))
  end

  # The ticket is returned when the endpoint's call returns, a raise
  # among the ways it returns, with the one a socket's connect took in
  # the request. An upgraded connection keeps both: its process lives as
  # long as its socket, and its death returns them.
  defp holding(conn, ticket, serve) do
    conn =
      try do
        serve.(conn)
      catch
        kind, reason ->
          release([ticket | List.wrap(Process.delete(@connect_ticket))])
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    tickets = [ticket | List.wrap(Process.delete(@connect_ticket))]
    if conn.state != :upgraded, do: release(tickets)
    conn
  end

  defp release(tickets), do: Enum.each(tickets, &Gate.release/1)

  # The three answers a route can be refused with, as a person reads
  # them. The 404 names nothing, so a host that is no CYFR's learns
  # nothing of the ones that are.
  defp refuse_route(conn, :unknown), do: refusal(conn, 404, "Not found.")

  defp refuse_route(conn, :closing) do
    conn
    |> put_resp_header("retry-after", "5")
    |> refusal(503, "This CYFR is resting. Try again in a moment.")
  end

  defp refuse_route(conn, :unavailable),
    do: refusal(conn, 503, "This CYFR is being looked after. Try again later.")

  defp refusal(conn, status, sentence) do
    conn
    |> put_resp_header("content-type", "text/plain; charset=utf-8")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, sentence)
    |> halt()
  end

  # A tunnel peer's request, decided before it is routed: a peer on the
  # device list is served, a provisional one the setup surface alone, a
  # joining one the joining surface alone, and every other request is
  # refused alike. A served upgrade is tracked by
  # its peer, so a standing change closes it.
  defp tunnel(conn, path, module, opts, sockets) do
    peer = Sanctum.ClientIp.peer(conn)
    instance = instance!(conn)

    served =
      case Sanctum.Link.reach(instance, peer) do
        {:standing, _install} -> true
        :provisional -> setup_surface?(path)
        :joining -> joining_surface(conn, path, instance, peer)
        :refused -> false
      end

    case served do
      :discovery ->
        discovery(conn)

      :seated ->
        conn = serve_tunnel(conn, instance, peer, module, opts, sockets)
        # A request that was not upgraded holds no seat.
        if conn.state != :upgraded, do: Sanctum.Link.unseat(instance, peer)
        conn

      {:refused, bound} when bound in [:joining_full, :asking_too_often] ->
        CyfrWeb.ApiError.halt(conn, 429, bound, nil)

      true ->
        serve_tunnel(conn, instance, peer, module, opts, sockets)

      false ->
        CyfrWeb.ApiError.halt(conn, 403, :link_refused, nil)
    end
  end

  defp serve_tunnel(conn, instance, peer, module, opts, sockets) do
    case socket_origin(conn, :tunnel, sockets) do
      :ok ->
        conn = module.call(conn, opts)
        if conn.state == :upgraded, do: Sanctum.Link.track(instance, peer, self())
        conn

      {:refused, origin} ->
        refuse_origin(conn, :tunnel, origin)
    end
  end

  # The joining surface (the module doc): the discovery, and the device
  # channel's upgrade while its sockets are within their bounds, each
  # within the peer's requests a minute.
  defp joining_surface(conn, path, instance, peer) do
    if Prima.RateLimiter.check(
         {__MODULE__, :joining, instance.id, peer},
         @joining_requests,
         60_000
       ) == :ok,
       do: joining_path(conn, path, instance, peer),
       else: {:refused, :asking_too_often}
  end

  defp joining_path(%Plug.Conn{method: method}, ["login"], _instance, _peer)
       when method in ["GET", "HEAD"],
       do: :discovery

  defp joining_path(_conn, ["device", "websocket"], instance, peer) do
    case Sanctum.Link.joining_socket(instance, peer, @joining_sockets, @joining_sockets_per_peer) do
      :ok -> :seated
      {:error, bound} -> {:refused, bound}
    end
  end

  defp joining_path(_conn, _path, _instance, _peer), do: false

  # The account service's discovery for a joining peer: the directory
  # its account lives at, in the one attribute the CYFR app reads, and
  # nothing else.
  defp discovery(conn) do
    directory = Phoenix.HTML.attributes_escape("data-account-directory": Sanctum.directory_url())

    page =
      ~s(<!doctype html><html lang="en"><head><meta charset="utf-8"><title>CYFR</title></head>) <>
        ~s(<body ) <> Phoenix.HTML.safe_to_string(directory) <> ~s(></body></html>)

    conn
    |> put_resp_header("content-type", "text/html; charset=utf-8")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(200, page)
    |> halt()
  end

  defp setup_surface?(path) do
    path in @setup_pages or path in @setup_sockets or
      match?([static | _] when static in @static_paths, path)
  end

  # A socket's upgrade from a page at another address than its listener's:
  # the origin is compared with the entry's address alone.
  defp socket_origin(conn, ingress, sockets) do
    with true <- conn.path_info in sockets,
         [origin | _] <- get_req_header(conn, "origin"),
         false <- origin == Sanctum.address(instance!(conn), ingress) do
      {:refused, origin}
    else
      _not_a_socket_no_origin_or_its_own -> :ok
    end
  end

  # A refused upgrade, on any listener the tunnel's among them: its line in
  # the log (`log_refused_origin/3`), then the API origin check's 403.
  defp refuse_origin(conn, ingress, origin) do
    log_refused_origin(ingress, origin, fn quoted ->
      "[CyfrWeb.Ingress] refused a live connection on the #{ingress} listener: its page is " <>
        "at #{quoted}, and this listener answers " <>
        "#{Sanctum.address(instance!(conn), ingress) || "no address"}. A page opens a live connection only " <>
        "at the address it was served from; behind a proxy, give cyfr access the address " <>
        "the browser shows, port included."
    end)

    CyfrWeb.ApiError.halt(conn, 403, :origin_rejected, nil)
  end

  @origin_bytes 200

  @doc """
  Logs a refused Origin as a warning, the line `line` makes of it: the
  origin is a client's text, so the line takes it quoted and cut to its
  first #{@origin_bytes} bytes, each byte that is not UTF-8 there (a
  character the cut split) replaced, so the line stays well formed
  whatever was sent; and at most #{@refusals_logged} lines a minute are
  written per `key` (`Prima.RateLimiter`), so a flood of refusals cannot
  fill the log. A socket's upgrade refused here logs by its listener; the
  API Origin check (`CyfrWeb.Plugs.ApiOrigin`) logs through it too.

  A refused socket upgrade is why a page's live connection fails with
  nothing in the browser to say so: its line names the origin the upgrade
  was sent from and the address its listener answers.
  """
  @spec log_refused_origin(term(), String.t(), (String.t() -> String.t())) :: :ok
  def log_refused_origin(key, origin, line) when is_binary(origin) and is_function(line, 1) do
    if Prima.RateLimiter.check({__MODULE__, :origin_refused, key}, @refusals_logged, 60_000) ==
         :ok do
      quoted =
        origin
        |> binary_part(0, min(byte_size(origin), @origin_bytes))
        |> String.replace_invalid()

      Logger.warning(line.(inspect(quoted)))
    end

    :ok
  end

  defp listener(conn, :loopback), do: conn

  # The proxy listener's request is https, its every answer carrying the
  # HSTS; it names itself by its CYFR's browser address once that CYFR is
  # chosen (`proxied_port/1`).
  defp listener(conn, :proxy) do
    %{conn | scheme: :https}
    |> register_before_send(&ApiSecurityHeaders.maybe_hsts/1)
  end

  # On the proxy listener, the admitted CYFR's browser address's port (443
  # with none, as a test's proxy listener may have).
  defp proxied_port(%Plug.Conn{scheme: :https} = conn, :proxy) do
    %URI{port: port} = URI.parse(Sanctum.browser_address(instance!(conn)) || "https:")
    %{conn | port: port}
  end

  defp proxied_port(conn, _ingress), do: conn
end
