# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.OpeningEndTest do
  @moduledoc """
  What an opening that ends leaves of its connections: none.

  A CYFR of the case's own loses its lease, as a computer frozen past the
  lease loses it, or is stopped by the openings' supervisor under listeners
  that stay up, and opens again under a new activation. Every
  connection here is a real one, to the product's endpoint on its own
  listeners: the link service's control channel on the tunnel listener's
  Unix socket, a page's live socket, a device's channel and a frame's
  stream on the loopback listener, and the same of a second CYFR on the
  proxy listener, whose opening stands throughout.

  The claim switch, the resolver and the link's secret are the BEAM's, so
  this file runs alone.
  """

  use ExUnit.Case, async: false

  import Cyfr.Test.FrameSocket, only: [ws_open: 3, ws_send: 2, ws_recv: 1]
  import Ecto.Query, only: [from: 2]

  alias Cyfr.Bus.InstanceEvent
  alias Cyfr.Instances
  alias Cyfr.Instances.{Gate, Route}
  alias Cyfr.Test.Instances, as: Cases
  alias Sanctum.{Invitations, Link}

  @moduletag :capture_log

  @secret String.duplicate("5e", 32)
  @link "cyfr://link/1/4000/opening-end-test"

  setup do
    :ok = Cases.forget_restarts!()
    on_exit(&Cases.forget_restarts!/0)
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
    Prima.Test.Env.put_app_env(:cyfr, :database_checks_enabled, false)
    Prima.Test.Env.put_app_env(:cyfr, :provisioning_boot_enabled, false)
    Prima.Test.Env.put_app_env(:sanctum, :link_secret, @secret)
    Arca.Cache.init()

    {a, a_description} = open!(:ended)
    {b, _description} = open!(:beside)

    CyfrWeb.ServedInstance.serve(
      acquire: fn %Route{entry: entry}, _served ->
        id = if entry == :proxy, do: b.id, else: a.id

        with {:ok, instance} <- Instances.fetch(id), :open <- Gate.state(instance) do
          {:ok, instance}
        else
          _none_open -> {:error, :unavailable}
        end
      end
    )

    # A socket's address holds at most 107 bytes and its terminating NUL.
    dir = Path.join(System.tmp_dir!(), "cyfr-end-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    tunnel = Path.join(dir, "t.sock")

    [loopback, proxy, link] =
      CyfrWeb.Ingress.child_specs(CyfrWeb.Endpoint,
        otp_app: :cyfr,
        http: [ip: {127, 0, 0, 1}, port: 0, startup_log: false],
        proxy: [ip: {127, 0, 0, 1}, port: 0],
        tunnel: tunnel
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(start_supervised!(loopback))
    proxies = start_supervised!(proxy)
    [{_id, server, _type, _modules}] = Supervisor.which_children(proxies)
    {:ok, {_ip, beside_port}} = ThousandIsland.listener_info(server)
    start_supervised!(link)

    :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())

    %{
      a: a,
      a_description: a_description,
      b: b,
      tunnel: {:local, tunnel},
      port: port,
      beside_port: beside_port
    }
  end

  defp open!(name) do
    {description, folder} = Cases.description(name)
    on_exit(fn -> Cases.close!(description.id, folder) end)
    {:ok, instance} = Instances.open(description)
    {instance, description}
  end

  # `instance` loses its lease as a holder frozen past it does, its
  # renewal finding the row no longer its own, and opens again: answers
  # the next opening.
  defp reopened!(%Prima.Instance{id: id} = instance) do
    {:ok, owner, _footprint} = Instances.Registry.lookup({:owner, id})

    lease =
      Enum.find_value(Supervisor.which_children(:sys.get_state(owner).opening), fn
        {Cyfr.Instances.Lease, pid, _type, _modules} -> pid
        _other -> nil
      end)

    past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

    {1, _} =
      on_file(instance, fn ->
        Arca.Repo.update_all(Arca.Schemas.Lease, set: [lease_until: past])
      end)

    send(lease, :renew)
    assert_receive %InstanceEvent{kind: :closed, instance: ^instance}, 10_000
    assert_receive %InstanceEvent{kind: :opened, instance: %{id: ^id} = next}, 10_000
    refute next.activation == instance.activation
    next
  end

  defp on_file(instance, fun), do: Arca.Instance.bind(instance, fun)

  defp key, do: :crypto.strong_rand_bytes(32)
  defp hex(key), do: Base.encode16(key, case: :lower)

  # The link service's end of its control channel: opened with its link,
  # as the service opens one.
  defp dialled!(tunnel) do
    channel =
      ws_open(tunnel, "/link/control", [
        {"sec-websocket-protocol", "cyfr-link-control/v1"},
        {"x-cyfr-link-secret", @secret}
      ])

    :ok = ws_send(channel, Jason.encode!(%{type: "link", text: @link}))
    channel
  end

  # Whether the computer holding `peer` is let in, as the service learns
  # it: asked on the channel it holds, or, that one closed, on the one it
  # opens in its place. Answers the channel it ends on.
  defp let_in?(channel, tunnel, peer) do
    channel = if closed?(channel), do: dialled!(tunnel), else: channel
    :ok = ws_send(channel, Jason.encode!(%{type: "admit", key: peer}))
    assert {1, answer} = ws_recv(channel)
    assert %{"type" => "answer", "key" => ^peer, "admit" => admit} = Jason.decode!(answer)
    {admit, channel}
  end

  # Whether the server has closed `socket`, which holds nothing unread: its
  # close frame, 1001 and nothing before it, or its end.
  defp closed?(socket) do
    case :gen_tcp.recv(socket, 0, 0) do
      {:error, :timeout} -> false
      {:ok, <<0x88, _size, 1001::16, "closing">>} -> true
      {:error, :closed} -> true
    end
  end

  test "a new computer is let in by the link once its CYFR has opened again, with no restart",
       %{a: a, tunnel: tunnel} do
    channel = dialled!(tunnel)
    assert {true, channel} = let_in?(channel, tunnel, hex(key()))

    next = reopened!(a)

    assert {true, again} = let_in?(channel, tunnel, hex(key()))
    refute again == channel
    assert Link.link(next) == @link
  end

  describe "with a person set up" do
    setup %{a: a} do
      ctx =
        on_file(a, fn ->
          person = Sanctum.Test.People.first!()
          Sanctum.Test.People.admit!(person.id)

          Sanctum.Context.build(
            instance: a,
            user_id: person.id,
            athanor_id: Sanctum.Test.People.athanor!(person.id).id,
            provider: "github",
            permissions: [:*],
            scope: :athanor,
            auth_method: :session,
            authenticated: true,
            platform_admin: true,
            via: :screen
          )
        end)

      %{ctx: ctx}
    end

    defp invited!(ctx) do
      {:ok, %{invitation: %{id: id}, code: code}} = Invitations.create(ctx, nil, nil)
      %{id: id, code: code}
    end

    defp spent!(%{instance: instance} = ctx, %{code: code}, key) do
      {:ok, hash} = Invitations.code_hash(code)
      {:ok, _spent} = Invitations.redeem_for(instance, hash, ctx.user_id, hex(key))

      {:ok, %{id: install}} =
        Arca.PairedClients.standing_install(Prima.Actor.system(instance), key)

      install
    end

    test "an invitation nobody used lets a new computer in after its CYFR opened again",
         %{a: a, tunnel: tunnel, ctx: ctx} do
      channel = dialled!(tunnel)
      assert {false, channel} = let_in?(channel, tunnel, hex(key()))
      invitation = invited!(ctx)

      next = reopened!(a)

      assert {true, _again} = let_in?(channel, tunnel, hex(key()))
      assert {:ok, _open} = Invitations.lookup(next, invitation.code)
    end

    test "nobody is let in who was not before: a used, a cancelled and an expired invitation " <>
           "and a removed computer are refused across it, and a listed one comes back",
         %{a: a, tunnel: tunnel, ctx: ctx} do
      channel = dialled!(tunnel)
      assert {false, channel} = let_in?(channel, tunnel, hex(key()))

      [listed, removed] = [key(), key()]
      used = invited!(ctx)
      _install = spent!(ctx, used, listed)
      install = spent!(ctx, invited!(ctx), removed)

      actor = Prima.Actor.in_athanor(a, ctx.athanor_id)
      {:ok, %{standing: "removed"}} = Arca.PairedClients.remove(actor, install)

      cancelled = invited!(ctx)
      {:ok, _revoked} = Invitations.revoke(ctx, cancelled.id)
      expired = invited!(ctx)

      {1, _} =
        on_file(a, fn ->
          Arca.Repo.update_all(from(i in Arca.Schemas.Invitation, where: i.id == ^expired.id),
            set: [expires_at: DateTime.add(DateTime.utc_now(), -1, :second)]
          )
        end)

      :ok = Link.changed_all(a)
      codes = [used.code, cancelled.code, expired.code]

      answers = fn channel, instance ->
        {stranger, channel} = let_in?(channel, tunnel, hex(key()))
        {out, channel} = let_in?(channel, tunnel, hex(removed))
        {back, channel} = let_in?(channel, tunnel, hex(listed))
        {[stranger, out, back, Enum.map(codes, &Invitations.lookup(instance, &1))], channel}
      end

      {before, channel} = answers.(channel, a)
      assert [false, false, true, [{:error, _}, {:error, _}, {:error, _}]] = before

      next = reopened!(a)

      {now, again} = answers.(channel, next)
      refute again == channel
      assert now == before
    end
  end

  test "every connection of the ended opening is closed, and another CYFR's are not",
       %{a: a, b: b, tunnel: tunnel} = ctx do
    channel = dialled!(tunnel)
    assert {true, ^channel} = let_in?(channel, tunnel, hex(key()))

    ended = [channel | connected!(ctx.port)]
    beside = connected!(ctx.beside_port)
    assert length(CyfrWeb.LiveInstances.connections(a)) == 4
    stand = CyfrWeb.LiveInstances.connections(b)
    assert length(stand) == 3

    next = reopened!(a)

    # A page's 1012, a restart's, has it connect again where it stands; at
    # 1000 LiveView would load it afresh.
    assert [1001, 1012, 1001, 1001] =
             for(socket <- ended, {8, <<code::16, _why::binary>>} = ws_recv(socket), do: code)

    assert CyfrWeb.LiveInstances.connections(a) == []
    assert CyfrWeb.LiveInstances.connections(b) == stand
    for socket <- beside, do: refute(closed?(socket))

    # Opened again, each is the next opening's.
    [_live, _device, _frame] = connected!(ctx.port)
    assert length(CyfrWeb.LiveInstances.connections(next)) == 3
  end

  # As when a process the openings start after fails: the openings' own
  # supervisor stops each owner and the CYFR opens again, while the
  # listeners and the connections they hold stay up.
  test "an opening its supervisor stopped leaves no connection either, and the next lets a " <>
         "new computer in",
       %{a: a, a_description: description, b: b, tunnel: tunnel} = ctx do
    channel = dialled!(tunnel)
    assert {true, ^channel} = let_in?(channel, tunnel, hex(key()))
    ended = connected!(ctx.port)
    beside = connected!(ctx.beside_port)
    assert length(CyfrWeb.LiveInstances.connections(a)) == 4
    stand = CyfrWeb.LiveInstances.connections(b)

    {:ok, owner, _footprint} = Instances.Registry.lookup({:owner, a.id})
    :ok = DynamicSupervisor.terminate_child(Instances.Supervisor, owner)

    # Gone before the CYFR opens again: the stop waited for them.
    assert CyfrWeb.LiveInstances.connections(a) == []
    assert_receive %InstanceEvent{kind: :closed, instance: ^a}, 10_000
    refute_received %InstanceEvent{kind: :closed}

    assert [1012, 1001, 1001] =
             for(socket <- ended, {8, <<code::16, _why::binary>>} = ws_recv(socket), do: code)

    {:ok, next} = Instances.open(description)
    refute next.activation == a.activation

    assert {true, again} = let_in?(channel, tunnel, hex(key()))
    refute again == channel
    assert CyfrWeb.LiveInstances.connections(b) == stand
    for socket <- beside, do: refute(closed?(socket))
  end

  # A page's live socket, a device's channel and a frame's stream, at the
  # listener at `port`, each registered once this answers.
  defp connected!(port) do
    sockets = [
      ws_open(port, "/live/websocket?vsn=2.0.0", []),
      ws_open(port, "/device/websocket", []),
      ws_open(port, Prima.TinctureWire.socket_path(), [{"Origin", "null"}])
    ]

    # A ping is answered by the process that holds the socket, which has
    # registered before it reads one.
    for socket <- sockets do
      :ok = :gen_tcp.send(socket, <<0x89, 0x80, 0::32>>)
      assert {10, ""} = ws_recv(socket)
    end

    sockets
  end
end
