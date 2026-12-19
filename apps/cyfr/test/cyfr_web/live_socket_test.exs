# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.LiveSocketTest do
  @moduledoc """
  The console's socket with two CYFRs open in one BEAM
  (`Cyfr.Test.Instances`, B seeded with A's local ids): a closing gate
  and a disconnect of one opening reach that opening's sockets alone, and a
  LiveView's signed session is good only at the CYFR it was rendered for,
  public pages included, whatever its cookie says.
  """

  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import CyfrWeb.ConnCase, only: [at: 2]

  alias Cyfr.Instances.Gate
  alias Cyfr.Test.Instances
  alias CyfrWeb.LiveSocket

  @endpoint CyfrWeb.Endpoint

  @moduletag :capture_log

  defmodule SignedIn do
    @moduledoc false
    use Phoenix.LiveView

    on_mount {CyfrWeb.ContextGuard, :protected}

    @impl true
    def mount(_params, _session, socket), do: {:ok, socket}

    @impl true
    def render(assigns), do: ~H"<p>signed in</p>"
  end

  setup_all do
    %{b: Instances.open_b!()}
  end

  setup %{b: b} = tags do
    Instances.checkout!(tags)
    Instances.route_hosts!()
    %{a: Instances.a(), b: b}
  end

  # A connect as the proxy listener's upgrade carries it, at `side`'s host.
  defp connect_info(side) do
    %{
      peer_data: %{address: {127, 0, 0, 1}, port: 50_000, ssl_cert: nil},
      x_headers: [{"x-cyfr-ingress", "proxy"}],
      uri: URI.parse("https://#{Instances.host(side)}/live/websocket")
    }
  end

  # A socket's process: it connects (or, for an opening that is not the
  # open one, registers as a connect would), tells the test, and then
  # handles what it receives as Phoenix's socket does
  # (`Phoenix.Socket.__info__/2`), ending on a stop.
  defp socket!(register) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:connected, self(), register.()})
        serve()
      end)

    assert_receive {:connected, ^pid, result}, 5_000
    {result, pid}
  end

  defp serve do
    receive do
      message ->
        case Phoenix.Socket.__info__(message, :state) do
          {:stop, reason, _state} -> exit(reason)
          _otherwise -> serve()
        end
    end
  end

  defp live_socket!(side),
    do: socket!(fn -> LiveSocket.connect(%{}, %Phoenix.Socket{}, connect_info(side)) end)

  describe "a closing gate" do
    test "of A refuses A's connects and admits B's", %{a: a, b: b} do
      {connected, pid} = live_socket!(:a)
      assert {:ok, %Phoenix.Socket{assigns: %{instance: ^a}}} = connected
      Process.exit(pid, :kill)

      # The gate is the suite's opening's: it admits again after the test.
      on_exit(fn -> Gate.reopen(a) end)
      assert {:ok, _tickets} = Gate.begin_close(a)
      assert Gate.state(a) == :closing
      assert Gate.state(b) == :open

      assert :error = LiveSocket.connect(%{}, %Phoenix.Socket{}, connect_info(:a))

      {connected, pid} = live_socket!(:b)
      assert {:ok, %Phoenix.Socket{assigns: %{instance: ^b}}} = connected
      Process.exit(pid, :kill)
    end
  end

  describe "disconnect/1" do
    test "of A's opening ends A's sockets and leaves B's connected", %{a: a, b: b} do
      {{:ok, _}, a_socket} = live_socket!(:a)
      {{:ok, _}, b_socket} = live_socket!(:b)
      a_ref = Process.monitor(a_socket)
      b_ref = Process.monitor(b_socket)

      :ok = LiveSocket.disconnect(a)

      assert_receive {:DOWN, ^a_ref, :process, ^a_socket, {:shutdown, :restart}}, 5_000

      # B's socket handled every message sent before the check: it stands.
      assert Process.alive?(b_socket)
      refute_received {:DOWN, ^b_ref, _, _, _}
      assert CyfrWeb.LiveInstances.pids(:socket, b) == [b_socket]

      Process.exit(b_socket, :kill)
    end

    test "of an earlier activation leaves the current opening's sockets connected", %{a: a} do
      earlier = %{a | activation: Prima.Instance.new_activation()}
      {{:ok, _}, current_socket} = live_socket!(:a)

      :ok = LiveSocket.disconnect(earlier)
      :ok = LiveSocket.close(earlier)

      assert Process.alive?(current_socket)
      assert CyfrWeb.LiveInstances.pids(:socket, a) == [current_socket]
      Process.exit(current_socket, :kill)
    end
  end

  describe "an opening's end" do
    test "waits for its connections to go, and ends one that does not answer, however many " <>
           "there are, within its bound",
         %{a: a, b: b} do
      test = self()

      # Connections whose processes read nothing, as one blocked sending to
      # a client that reads nothing.
      stuck =
        for _n <- 1..3 do
          pid =
            spawn(fn ->
              :ok = CyfrWeb.LiveInstances.register(:socket, a)
              send(test, {:stuck, self()})
              Process.sleep(:infinity)
            end)

          on_exit(fn -> Process.exit(pid, :kill) end)
          assert_receive {:stuck, ^pid}, 5_000
          Process.monitor(pid)
        end

      {{:ok, _}, answers} = live_socket!(:a)
      {{:ok, _}, beside} = live_socket!(:b)
      answers = Process.monitor(answers)

      began = System.monotonic_time(:millisecond)
      :ok = LiveSocket.close(a)
      assert System.monotonic_time(:millisecond) - began < 2_500

      assert_receive {:DOWN, ^answers, :process, _, {:shutdown, :restart}}, 5_000
      for ref <- stuck, do: assert_receive({:DOWN, ^ref, :process, _, :killed}, 5_000)
      assert CyfrWeb.LiveInstances.pids(:socket, b) == [beside]
      Process.exit(beside, :kill)
    end

    test "ends a connection admitted before it that registers after", %{a: a} do
      ended = %{a | activation: Prima.Instance.new_activation()}

      # Monitored from its start, so the end it names is the one asserted.
      {socket, ref} =
        spawn_monitor(fn ->
          :ok = CyfrWeb.LiveInstances.register(:socket, ended)
          serve()
        end)

      assert_receive {:DOWN, ^ref, :process, ^socket, {:shutdown, :restart}}, 5_000
    end
  end

  # The check is the routes' own: a live route mounts at a CYFR only
  # through `CyfrWeb.ContextGuard`'s hook, and its session carries the CYFR
  # it was rendered for, public pages included. A live route put outside
  # both live sessions fails here.
  test "every live route runs the CYFR check and signs its CYFR into its session" do
    routes =
      for %{path: path, metadata: %{phoenix_live_view: {view, _action, _opts, session}}} <-
            Cyfr.Boundaries.routes(),
          do: {path, view, session[:extra] || %{}}

    # The walk reaches the public and the protected pages.
    paths = Enum.map(routes, &elem(&1, 0))
    assert "/login" in paths and "/" in paths

    for {path, view, extra} <- routes do
      hooks = Enum.map(extra[:on_mount] || [], & &1.id)

      assert Enum.any?(
               hooks,
               &(&1 in [{CyfrWeb.ContextGuard, :instance}, {CyfrWeb.ContextGuard, :protected}])
             ),
             "#{path} (#{inspect(view)}) mounts without the CYFR check: #{inspect(hooks)}"

      assert extra[:session] == {CyfrWeb.ContextGuard, :view_session, []},
             "#{path} (#{inspect(view)}) signs no CYFR into its session: #{inspect(extra[:session])}"
    end
  end

  describe "a LiveView's signed session" do
    test "of a public page rendered at A is refused at B's socket" do
      rendered = build_conn() |> at(:a) |> get("/login")
      assert html_response(rendered, 200)

      # The control: at A's socket it mounts.
      assert {:ok, _view, _html} = rendered |> admitted_by(Instances.a()) |> live()

      assert {:error, {:redirect, %{to: "/"}}} =
               rendered |> admitted_by(Instances.b()) |> live()
    end

    test "of a protected page rendered at B is refused at A's socket, whatever its cookie",
         %{a: a, b: b} do
      token = session!(b)

      rendered =
        build_conn() |> at(:b) |> put_req_cookie("_cyfr_key", cookie(b, token)) |> get("/")

      assert html_response(rendered, 200)

      # The control: at B's socket it mounts.
      assert {:ok, _view, _html} = rendered |> admitted_by(b) |> live()

      assert {:error, {:redirect, %{to: "/"}}} = rendered |> admitted_by(a) |> live()
    end

    # The two keys apart: a view's signed session names the CYFR it was
    # rendered for, and the cookie names the CYFR that issued its sign-in.
    # A cookie A issued for a token whose hash B holds signs no one in at
    # B, though the view's own session is B's. Were the signed key the
    # cookie's issuer key, the view's would replace the cookie's on
    # LiveView's merge and A's cookie would sign in at B. The view is one
    # protected view with no nested one: a test build reads a nested view's
    # CYFR from the cookie's issuer (`CyfrWeb.ContextGuard`).
    test "keeps the cookie's issuer: A's cookie signs no one in on a view B rendered",
         %{a: a, b: b} do
      token = session!(b)

      mount = fn issuer ->
        build_conn()
        |> at(:b)
        |> init_test_session(%{})
        |> CyfrWeb.SessionCookie.put(issuer, token)
        |> admitted_by(b)
        |> live_isolated(SignedIn, session: CyfrWeb.ContextGuard.view_session(b))
      end

      # The control: B's own cookie mounts.
      assert {:ok, _view, html} = mount.(b)
      assert html =~ "signed in"

      assert {:error, {:redirect, %{to: "/login"}}} = mount.(a)
    end
  end

  # The CYFR the socket's connect is admitted for: LiveView's test client
  # hands the conn as its connect info, which the ingress reads it from.
  defp admitted_by(conn, instance), do: CyfrWeb.Ingress.put_instance(conn, instance)

  # A session of the test athanor's owner at B's browser address, as B's
  # sign-in mints it: answers its token.
  defp session!(b) do
    person = person!(b)

    ctx =
      Sanctum.Context.build(
        instance: b,
        user_id: person.id,
        provider: "local",
        athanor_id: Sanctum.TestContext.athanor_id(),
        permissions: Sanctum.Context.person_permissions(),
        auth_method: :session,
        via: :screen
      )

    {:ok, %{token: token}} = Sanctum.TestContext.create_session(ctx, Instances.origin(:b))
    token
  end

  # The test athanor's owner in B's own file (B is seeded with A's local
  # ids), with their account's identity row.
  defp person!(b) do
    id = Arca.Test.Actor.owner_id()

    case Sanctum.Tenancy.Users.get(b, id) do
      {:ok, person} ->
        _account = Arca.Instance.bind(b, fn -> Sanctum.TestContext.account!(id, instance: b) end)
        person

      {:error, :not_found} ->
        now = DateTime.utc_now()

        {:ok, person} =
          Arca.Instance.bind(b, fn ->
            Arca.Test.People.mint(Prima.Actor.system(b), %{
              id: id,
              namespace: Sanctum.TestContext.local().namespace,
              prefs: "{}",
              first_seen_at: now,
              last_seen_at: now,
              created_at: now,
              updated_at: now
            })
          end)

        _account = Arca.Instance.bind(b, fn -> Sanctum.TestContext.account!(id, instance: b) end)
        person
    end
  end

  # The session cookie `instance`'s sign-in writes for `token`, signed with
  # the server's secret, which no CYFR owns.
  defp cookie(instance, token) do
    conn =
      build_conn()
      |> Map.put(:secret_key_base, CyfrWeb.Endpoint.config(:secret_key_base))
      |> Plug.Session.call(Plug.Session.init(CyfrWeb.Endpoint.session_options()))
      |> Plug.Conn.fetch_session()
      |> CyfrWeb.SessionCookie.put(instance, token)
      |> Plug.Conn.send_resp(200, "")

    conn.resp_cookies["_cyfr_key"].value
  end
end
