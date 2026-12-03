# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.TwoCyfrsTest do
  @moduledoc """
  What Emissary reaches of a second CYFR open in the same BEAM: B is
  seeded with A's local ids (`Cyfr.Test.Instances`), so a case that finds
  one CYFR's row or process from the other's side has crossed a CYFR, not
  an id.
  """

  use ExUnit.Case, async: false

  import CyfrWeb.ConnCase, only: [at: 2]
  import Ecto.Query, only: [from: 2]
  import Phoenix.ConnTest

  alias Cyfr.Test.FrameSocket, as: Socket
  alias Cyfr.Test.Instances
  alias Emissary.External.{Reconciler, Server, ServerSupervisor}
  alias Emissary.Web.{DeviceChannel, FrameAdmission}
  alias Prima.TinctureWire
  alias Sanctum.{TinctureAuth, Vault}

  @endpoint CyfrWeb.Endpoint

  # The stream a twin frame reads, and how long an admission or a
  # delivery may take on a loaded host.
  @stream "mcp_servers.changes"
  @answer_ms 10_000

  setup_all do
    Instances.open_b!()
    :ok
  end

  setup tags do
    Instances.checkout!(tags)
    Arca.Cache.init()
    :ok
  end

  describe "an external server process" do
    test "of one CYFR and another's of the same name and athanor run apart" do
      config = fn instance ->
        [
          id: "srv_twin",
          name: "twin",
          url: "https://127.0.0.1:9/mcp",
          epoch: 1,
          instance: instance,
          athanor_id: "ath_twin"
        ]
      end

      on_exit(fn ->
        for instance <- [Instances.a(), Instances.b()],
            do: ServerSupervisor.stop(instance, "twin", "ath_twin")
      end)

      {:ok, a_pid} = ServerSupervisor.ensure_started(config.(Instances.a()))
      watched = Process.monitor(a_pid)
      {:ok, b_pid} = ServerSupervisor.ensure_started(config.(Instances.b()))

      refute b_pid == a_pid
      assert :sys.get_state(a_pid).instance == Instances.a()
      assert :sys.get_state(b_pid).instance == Instances.b()

      # Each start finds its own CYFR's process again.
      assert {:ok, ^a_pid} = ServerSupervisor.ensure_started(config.(Instances.a()))
      assert {:ok, ^b_pid} = ServerSupervisor.ensure_started(config.(Instances.b()))
      assert {"twin", "ath_twin", a_pid} in ServerSupervisor.live(Instances.a())
      refute {"twin", "ath_twin", b_pid} in ServerSupervisor.live(Instances.a())
      assert {"twin", "ath_twin", b_pid} in ServerSupervisor.live(Instances.b())
      refute {"twin", "ath_twin", a_pid} in ServerSupervisor.live(Instances.b())

      # B's archived athanor and B's stop end B's process alone.
      b_watched = Process.monitor(b_pid)
      :ok = ServerSupervisor.stop_athanor(Instances.b(), "ath_twin")
      assert_receive {:DOWN, ^b_watched, :process, ^b_pid, _reason}, 2_000
      {:ok, b_pid} = ServerSupervisor.ensure_started(config.(Instances.b()))
      :ok = ServerSupervisor.stop(Instances.b(), "twin", "ath_twin")
      refute Process.alive?(b_pid)

      refute_received {:DOWN, ^watched, :process, ^a_pid, _reason}
      assert Process.alive?(a_pid)
      assert {"twin", "ath_twin", a_pid} in ServerSupervisor.live(Instances.a())
    end

    test "of an earlier opening of A is replaced at A's live opening's start, and its call reads A's vault" do
      ctx = Sanctum.TestContext.local()
      a = ctx.instance
      earlier = %{a | activation: Prima.Instance.new_activation()}
      on_exit(fn -> ServerSupervisor.stop(a, "earlier", ctx.athanor_id) end)

      {:ok, _entry} =
        Arca.Instance.bind(a, fn ->
          Sanctum.TestContext.create_vault(ctx, %{
            name: "earlier-token",
            kind: "api_key",
            fields: %{"token" => "t1"},
            destination: %{"hosts" => ["127.0.0.1"]}
          })
        end)

      config = fn instance ->
        [
          id: "srv_earlier",
          name: "earlier",
          url: "http://127.0.0.1:9/mcp",
          epoch: 1,
          headers: %{"authorization" => "vault:earlier-token"},
          instance: instance,
          athanor_id: ctx.athanor_id
        ]
      end

      {:ok, old} = ServerSupervisor.ensure_started(config.(earlier))
      watched = Process.monitor(old)
      {:ok, now} = ServerSupervisor.ensure_started(config.(a))

      refute now == old
      assert_receive {:DOWN, ^watched, :process, ^old, _reason}, 2_000
      assert :sys.get_state(now).instance == a

      # Its connect resolved A's vault under A's live opening: what refuses
      # it is the unreachable upstream, not the vault.
      assert {:error, refusal} = Server.get_tools(a, "earlier", ctx.athanor_id)
      refute refusal =~ "Vault is unavailable"
    end

    test "of an earlier opening of A is no process of A's live opening before any start" do
      a = Instances.a()
      earlier = %{a | activation: Prima.Instance.new_activation()}
      on_exit(fn -> ServerSupervisor.stop(a, "earlier-idle", "ath_twin") end)

      {:ok, old} =
        ServerSupervisor.ensure_started(
          name: "earlier-idle",
          id: "srv_earlier_idle",
          url: "http://127.0.0.1:9/mcp",
          epoch: 1,
          instance: earlier,
          athanor_id: "ath_twin"
        )

      assert Server.status(a, "earlier-idle", "ath_twin") == :disconnected
      assert Server.get_tools(a, "earlier-idle", "ath_twin") == {:error, :not_running}

      # An earlier opening's process is still the CYFR's to stop.
      assert {"earlier-idle", "ath_twin", old} in ServerSupervisor.live(a)
    end
  end

  describe "an opening's close" do
    setup do
      Prima.Test.RateLimiter.reset!()
      on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
      Instances.route_hosts!()
      :ok
    end

    test "stops the external server processes A's opening started, and no other opening's" do
      a = Instances.a()
      earlier = %{a | activation: Prima.Instance.new_activation()}

      config = fn instance, name ->
        [
          id: "srv_" <> name,
          name: name,
          url: "https://127.0.0.1:9/mcp",
          epoch: 1,
          instance: instance,
          athanor_id: "ath_twin"
        ]
      end

      on_exit(fn ->
        for instance <- [a, Instances.b()],
            name <- ["closing", "closing-earlier"],
            do: ServerSupervisor.stop(instance, name, "ath_twin")
      end)

      {:ok, a_pid} = ServerSupervisor.ensure_started(config.(a, "closing"))
      {:ok, b_pid} = ServerSupervisor.ensure_started(config.(Instances.b(), "closing"))
      {:ok, earlier_pid} = ServerSupervisor.ensure_started(config.(earlier, "closing-earlier"))
      watched = Process.monitor(a_pid)

      assert :ok = ServerSupervisor.close(a)

      assert_receive {:DOWN, ^watched, :process, ^a_pid, _reason}, 2_000
      assert Process.alive?(b_pid) and Process.alive?(earlier_pid)
      assert {"closing", "ath_twin", b_pid} in ServerSupervisor.live(Instances.b())
      assert {"closing-earlier", "ath_twin", earlier_pid} in ServerSupervisor.live(a)
    end

    test "ends A's opening's frame connections, and no other opening's, however often it is asked" do
      a = Instances.a()
      earlier = %{a | activation: Prima.Instance.new_activation()}
      at_a = Socket.connect(:shared, Prima.UUID7.request_id(), instance: a)

      at_b =
        Socket.connect(:shared, Prima.UUID7.request_id(), instance: Instances.b(), entry: :proxy)

      at_earlier = Socket.connect(:shared, Prima.UUID7.request_id(), instance: earlier)

      # Each answers once its start has run, so each is registered.
      for socket <- [at_a, at_b, at_earlier], do: Socket.state(socket)
      assert CyfrWeb.LiveInstances.pids(:frame, a) == [at_a]

      assert :ok = Emissary.Web.FrameSocket.quiesce(a)
      assert_receive {:socket_closed, ^at_a, 1001, "closing"}, @answer_ms

      assert :ok = Emissary.Web.FrameSocket.quiesce(a)
      assert %{instance: b} = Socket.state(at_b)
      assert b == Instances.b()
      assert %{instance: ^earlier} = Socket.state(at_earlier)
      refute_received {:socket_closed, _socket, _code, _reason}
    end

    test "ends A's opening's device channels on the disconnect its live sockets are sent, and not B's" do
      a_pid = device_process(:a)
      b_pid = device_process(:b)

      assert CyfrWeb.LiveInstances.pids(:device, Instances.a()) == [a_pid]
      assert CyfrWeb.LiveInstances.pids(:device, Instances.b()) == [b_pid]

      disconnect = %Phoenix.Socket.Broadcast{topic: nil, event: "disconnect", payload: %{}}
      for pid <- CyfrWeb.LiveInstances.pids(:device, Instances.a()), do: send(pid, disconnect)

      assert_receive {:device_answer, ^a_pid, {:stop, :normal, {1001, "closing"}, _state}},
                     @answer_ms

      refute_received {:device_answer, ^b_pid, _answer}
      assert Process.alive?(b_pid)
    end
  end

  describe "a frame's stream connection" do
    setup do
      Prima.Test.RateLimiter.reset!()
      on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
      Instances.route_hosts!()
      :ok
    end

    test "of A reconnecting replaces A's older connection and none of B's frame of the same athanor and id" do
      frame_id = "frm_twin_#{System.unique_integer([:positive])}"
      a = frame_in!(Instances.a(), :loopback, frame_id)
      b = frame_in!(Instances.b(), :proxy, frame_id)

      # B's row of the frame is A's row's id: the two frames hold identical
      # local ids, and B's bearer is B's own, signed for B's row.
      :ok = rename_frame!(Instances.b(), b.id, a.id)
      {:ok, %{credential: b_bearer}} = TinctureAuth.renew_frame(b.source, a.id)

      at_b =
        Socket.connect(:shared, Prima.UUID7.request_id(), instance: Instances.b(), entry: :proxy)

      Socket.subscribe(at_b, 1, b_bearer, @stream)
      assert %{"type" => "subscribed"} = answer(at_b, 1)

      older = Socket.connect(:shared)
      Socket.subscribe(older, 1, a.bearer, @stream)
      assert %{"type" => "subscribed"} = answer(older, 1)

      # The control: A's newer connection replaces A's older one.
      newer = Socket.connect(:shared)
      Socket.subscribe(newer, 1, a.bearer, @stream)
      assert %{"type" => "subscribed"} = answer(newer, 1)

      replaced = TinctureWire.close_code(:replaced)
      assert_receive {:socket_closed, ^older, ^replaced, _reason}, @answer_ms

      # B's connection of the same athanor and frame stands: it answers
      # after A's replacement reached every connection it named.
      assert %{bound: bound, subs: subs} = Socket.state(at_b)
      assert bound == a.id
      assert Map.has_key?(subs, 1)
      refute_received {:socket_closed, ^at_b, _code, _reason}
    end
  end

  describe "a frame's invocation rate" do
    setup do
      Prima.Test.RateLimiter.reset!()
      on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
      :ok
    end

    test "is each CYFR's own: B's frame spends nothing of A's frame of the same row id" do
      # One request a minute in each CYFR, so a bucket the two shared
      # would be spent by either one's charge.
      for instance <- [Instances.a(), Instances.b()] do
        put_setting!(instance, "frame_invocation_max", 1)
        put_setting!(instance, "frame_invocation_window_ms", 60_000)
      end

      a = Sanctum.TestContext.local()
      b = %{a | instance: Instances.b()}
      caller = fn ctx -> %{rate_key: {:frame, "frc_twin"}, ctx: ctx} end

      # B's frame spends its own budget first.
      assert :ok = FrameAdmission.charge(caller.(b))

      # A's frame of the same row id still has its one request, and then
      # none.
      assert :ok = FrameAdmission.charge(caller.(a))
      assert {:error, %Prima.Refusal{}} = FrameAdmission.charge(caller.(a))
    end
  end

  describe "readiness at a CYFR's address" do
    setup do
      Instances.route_hosts!()
      Cyfr.Test.Settings.put("health_ready_cache_ms", 60_000)
      bust_ready_caches()
      on_exit(&bust_ready_caches/0)
      :ok
    end

    test "B's probe is never answered with A's kept result" do
      b = Instances.b()
      saved = Arca.ControlPlane.cached_state(b)
      on_exit(fn -> Arca.ControlPlane.restore_cached_state(b, saved) end)

      assert %{"status" => "ready"} =
               json_response(get(at(build_conn(), :a), "/api/health/ready"), 200)

      Arca.ControlPlane.record(b, :lost)

      lost = get(at(build_conn(), :b), "/api/health/ready")
      assert %{"status" => "not_ready"} = body = json_response(lost, 503)
      assert body["checks"]["control_plane"] == "failed"
    end

    test "a result kept for another activation of the CYFR is not its opening's" do
      a = Instances.a()
      saved = Arca.ControlPlane.cached_state(a)
      on_exit(fn -> Arca.ControlPlane.restore_cached_state(a, saved) end)

      # An earlier opening's ready, as the probe keeps it.
      ready =
        Map.new(
          ~w(database cache pubsub storage tool_registry resource_registry control_plane execution)a,
          &{&1, :ok}
        )

      :ok =
        Arca.Cache.put(
          {{Emissary.Web.HealthController, :ready_cache}, a.id},
          {"act_earlier", ready},
          60_000
        )

      Arca.ControlPlane.record(a, :lost)

      lost = get(at(build_conn(), :a), "/api/health/ready")
      assert %{"status" => "not_ready"} = body = json_response(lost, 503)
      assert body["checks"]["control_plane"] == "failed"
    end
  end

  describe "the device channel" do
    setup do
      Prima.Test.RateLimiter.reset!()
      on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
      Instances.route_hosts!()
      :ok
    end

    test "joins the CYFR its route names, and challenges the client that CYFR holds" do
      # One client id in both files, each CYFR's row under its own device
      # key: a connect naming a CYFR's key is challenged at that CYFR's
      # route with that key, and at the other's is refused unchallenged.
      client_id = "pcl_twin_#{System.unique_integer([:positive])}"

      keys =
        for side <- [:a, :b], into: %{} do
          {pub, _private} = :crypto.generate_key(:eddsa, :ed25519)
          :ok = paired_client!(apply(Instances, side, []), client_id, pub)
          {side, pub}
        end

      for {side, other} <- [a: :b, b: :a] do
        instance = apply(Instances, side, [])
        connect = device_connect(client_id, Prima.Identity.Key.kid(keys[side]))

        state = device_channel(side)
        assert state.instance == instance
        assert state.ctx.instance == instance

        assert {:reply, :ok, {:text, json}, _state} =
                 DeviceChannel.handle_in({connect, [opcode: :text]}, state)

        assert {:ok, {:challenge, %{challenge: challenge}}} =
                 Prima.Device.decode(Jason.decode!(json), :home)

        assert challenge.device_key == keys[side]

        assert {:stop, :normal, {4401, "unauthenticated"}, %{closed: true}} =
                 DeviceChannel.handle_in({connect, [opcode: :text]}, device_channel(other))
      end
    end
  end

  describe "readiness on the loopback entry" do
    # The probe of the machine names no CYFR: it is ready only when every
    # open CYFR is. The one lost is the one sorted last, so a probe that
    # asked only the first open CYFR would answer ready.
    test "is not ready while one open CYFR has lost its lease, and ready once it holds again" do
      [_first, last] = Cyfr.Instances.open_instances()
      saved = Arca.ControlPlane.cached_state(last)
      on_exit(fn -> Arca.ControlPlane.restore_cached_state(last, saved) end)
      bust_ready_caches()
      on_exit(&bust_ready_caches/0)

      Arca.ControlPlane.record(last, :lost)

      lost = get(build_conn(), "/api/health/ready")
      assert %{"status" => "not_ready"} = body = json_response(lost, 503)
      assert body["checks"]["control_plane"] == "failed"

      Arca.ControlPlane.restore_cached_state(last, saved)
      bust_ready_caches()

      assert %{"status" => "ready"} = json_response(get(build_conn(), "/api/health/ready"), 200)
    end
  end

  describe "the external reconciler" do
    setup do
      Prima.Test.Env.put_app_env(:cyfr, :external_server_reconciler_enabled, true)

      test_pid = self()
      handler_id = "two-cyfrs-reconciled-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:cyfr, :emissary, :external_server, :reconciled],
        fn _event, _measure, metadata, _cfg -> send(test_pid, {:reconciled, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
      start_supervised!(Reconciler)
      :ok
    end

    test "acts in the CYFR its signal names, and leaves the other's row of the same ids" do
      ctx_a = Sanctum.TestContext.local()
      ctx_b = %{ctx_a | instance: Instances.b()}

      # Each CYFR's fixtures in its own file: the test's process is bound
      # to neither (`Instances.checkout!/1`).
      [_entry_a, entry_b] =
        for ctx <- [ctx_a, ctx_b] do
          Arca.Instance.bind(ctx.instance, fn -> twin_server!(ctx) end)
        end

      {:ok, _} = Vault.revoke(ctx_b, entry_b.id)
      _ = :sys.get_state(Reconciler)

      assert_receive {:reconciled, %{server: "twinsrv"}}, 2_000

      assert {:ok, %{epoch: 2}} =
               Arca.McpServerStorage.get(Sanctum.Context.actor(ctx_b), "twinsrv")

      assert {:ok, %{epoch: 1}} =
               Arca.McpServerStorage.get(Sanctum.Context.actor(ctx_a), "twinsrv")
    end

    # The periodic pass walks every open CYFR: B's credential rotated with
    # no announcement restarts B's server, and A's of the same name and
    # athanor, whose credential stands, serves on.
    test "the periodic pass restarts a server whose credential moved unannounced in its own CYFR alone" do
      ctx_a = Sanctum.TestContext.local()
      ctx_b = %{ctx_a | instance: Instances.b()}

      [{pid_a, _entry_a}, {pid_b, entry_b}] =
        for ctx <- [ctx_a, ctx_b] do
          entry = Arca.Instance.bind(ctx.instance, fn -> twin_server!(ctx) end)
          {resolved!(ctx), entry}
        end

      watched_a = Process.monitor(pid_a)
      watched_b = Process.monitor(pid_b)

      actor_b = Sanctum.Context.actor(ctx_b)
      {:ok, row} = Arca.VaultStorage.get(actor_b, entry_b.id)
      {payload_rev, _digest} = :sys.get_state(pid_b).vault_revisions["twin-token"]
      :ok = Arca.VaultStorage.rotate_payload(actor_b, entry_b.id, payload_rev, row.sealed_payload)

      send(Reconciler, :sweep)
      _ = :sys.get_state(Reconciler)

      assert_receive {:DOWN, ^watched_b, :process, ^pid_b, _reason}, 2_000
      assert_receive {:reconciled, %{server: "twinsrv", entry_id: nil}}, 2_000
      refute_receive {:DOWN, ^watched_a, :process, ^pid_a, _reason}, 200
      assert {:ok, %{epoch: 2}} = Arca.McpServerStorage.get(actor_b, "twinsrv")

      assert {:ok, %{epoch: 1}} =
               Arca.McpServerStorage.get(Sanctum.Context.actor(ctx_a), "twinsrv")
    end
  end

  # `ctx`'s "twinsrv" process, connected and resolved against its entry's
  # revision token, as a connect records it.
  defp resolved!(ctx) do
    {:ok, pid} =
      ServerSupervisor.ensure_started(
        name: "twinsrv",
        url: "https://127.0.0.1:9/mcp",
        headers: %{"authorization" => "vault:twin-token"},
        instance: ctx.instance,
        athanor_id: ctx.athanor_id
      )

    {:ok, %{"twin-token" => revision}} =
      Sanctum.VaultReader.revisions(ctx.instance, ctx.athanor_id, ["twin-token"])

    :sys.replace_state(pid, &%{&1 | status: :ready, vault_revisions: %{"twin-token" => revision}})
    pid
  end

  # A vault entry "twin-token" and a server "twinsrv" whose header names
  # it, in `ctx`'s athanor; answers the entry.
  defp twin_server!(ctx) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "twin-token",
        kind: "api_key",
        fields: %{"token" => "t1"},
        destination: %{"hosts" => ["api.example.com"]}
      })

    {:ok, _server} =
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "twinsrv",
        url: "https://127.0.0.1:9/mcp",
        config_json:
          Jason.encode!(%{
            "headers" => %{"authorization" => "vault:twin-token"},
            "timeout_ms" => 1_000
          })
      })

    entry
  end

  # The test athanor's owner in `instance`'s file, with their account's
  # identity row, and the account's head cached there: B is seeded with
  # A's local ids, so the owner's id is the same in both.
  defp owner!(instance) do
    id = Arca.Test.Actor.owner_id()

    person =
      case Sanctum.Tenancy.Users.get(instance, id) do
        {:ok, person} ->
          person

        {:error, :not_found} ->
          now = DateTime.utc_now()

          {:ok, person} =
            Arca.Instance.bind(instance, fn ->
              Arca.Test.People.mint(Prima.Actor.system(instance), %{
                id: id,
                namespace: Sanctum.TestContext.local().namespace,
                prefs: "{}",
                first_seen_at: now,
                last_seen_at: now,
                created_at: now,
                updated_at: now
              })
            end)

          person
      end

    account =
      Arca.Instance.bind(instance, fn -> Sanctum.TestContext.account!(id, instance: instance) end)

    {person, account.head}
  end

  # A live frame of the app `twin-frame`, granted, minted under the owner's
  # session in `instance` at `entry`, in the test athanor, with the shell's
  # `frame_id`: its source context, bearer and row id.
  defp frame_in!(instance, entry, frame_id) do
    {person, _head} = owner!(instance)
    Arca.Instance.bind(instance, fn -> twin_frame!(instance, entry, frame_id, person) end)
  end

  defp twin_frame!(instance, entry, frame_id, person) do
    ctx =
      Sanctum.Context.build(
        instance: instance,
        user_id: person.id,
        provider: "local",
        athanor_id: Sanctum.TestContext.athanor_id(),
        permissions: Sanctum.Context.person_permissions(),
        auth_method: :session
      )

    address =
      if entry == :proxy, do: Instances.origin(:b), else: Sanctum.private_address(instance)

    {:ok, %{token: token}} = Sanctum.TestContext.create_session(ctx, address)
    {:ok, source} = Sanctum.Caller.establish(instance, token, entry: entry)

    digest = app!(source, "twin-frame")
    Sanctum.Test.ConsentFixtures.grant_tincture!(source, "t:local.twin-frame")
    reference = %{publisher: "local", name: "twin-frame", version: "1.0.0"}

    {:ok, %{credential: bearer, id: id}} =
      TinctureAuth.mint_frame_credential(source, reference, digest, 1, frame_id)

    %{source: source, bearer: bearer, id: id}
  end

  defp app!(ctx, name) do
    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html", "streams" => [%{"name" => @stream}]}
    }

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
        id: "cmp_#{name}",
        name: name,
        version: "1.0.0",
        kind: "t",
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|testns",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    release_digest
  end

  # `instance`'s frame credential row `old_id` takes the id `new_id`.
  defp rename_frame!(instance, old_id, new_id) do
    {1, _} =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.update_all(
          from(f in Arca.Schemas.FrameCredential, where: f.id == ^old_id),
          set: [id: new_id]
        )
      end)

    :ok
  end

  defp answer(socket, sub) do
    assert_receive {:socket, ^socket, %{"sub" => ^sub} = message}, @answer_ms
    message
  end

  # A device client `client_id` of the owner in `instance`'s test athanor,
  # its device key `pub`.
  defp paired_client!(instance, client_id, pub) do
    {person, head} = owner!(instance)

    {:ok, _row} =
      Arca.PairedClients.record(
        Prima.Actor.in_athanor(instance, Sanctum.TestContext.athanor_id()),
        %{
          id: client_id,
          user_id: person.id,
          source_kind: "device_cert",
          source_id: "dcs_" <> client_id,
          device_public_key: pub,
          kid: Prima.Identity.Key.kid(pub),
          head: head
        }
      )

    :ok
  end

  # A device channel upgraded on the proxy listener at `side`'s host,
  # joined and started as the transport does.
  defp device_channel(side) do
    {:ok, state} =
      DeviceChannel.connect(%{
        endpoint: CyfrWeb.Endpoint,
        transport: :websocket,
        options: [],
        params: %{},
        connect_info: %{
          peer_data: %{address: {127, 0, 0, 1}, port: 50_000, ssl_cert: nil},
          x_headers: [{"x-cyfr-ingress", "proxy"}],
          uri: URI.parse("https://#{Instances.host(side)}/device/websocket")
        }
      })

    {:ok, state} = DeviceChannel.init(state)
    state
  end

  # A device channel at `side`'s host in a process of its own, as the
  # transport runs one: connected and started there, it hands the first
  # message it receives to `handle_info/2` and reports the answer.
  defp device_process(side) do
    test = self()

    pid =
      spawn(fn ->
        state = device_channel(side)
        send(test, {:device_up, self()})

        receive do
          message ->
            send(test, {:device_answer, self(), DeviceChannel.handle_info(message, state)})
        end
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:device_up, ^pid}, @answer_ms
    pid
  end

  # A `connect` naming `client_id` under a certificate of the test
  # athanor naming `kid`, signed by a key of no CYFR: the challenge is
  # answered before any signature is read.
  defp device_connect(client_id, kid) do
    now = System.system_time(:millisecond)
    {_pub, private} = :crypto.generate_key(:eddsa, :ed25519)

    {:ok, cert} =
      Prima.DeviceCert.new(
        kid: kid,
        client_id: client_id,
        identifier: "per_" <> String.duplicate("a", 64),
        head: "sha256:" <> String.duplicate("b", 64),
        athanor: Sanctum.TestContext.athanor_id(),
        audience: Instances.origin(:b),
        not_before: now,
        expires_at: now + 3_600_000
      )

    connect =
      {:connect, %{client_id: client_id, certificate: Prima.DeviceCert.sign(cert, private)}}

    connect |> Prima.Device.encode() |> Jason.encode!()
  end

  # `key` stored as `value` in `instance`'s file, as
  # `Cyfr.Test.Settings.put/2` stores it in the suite's.
  defp put_setting!(instance, key, value) do
    {:ok, %{revision: revision}} = Arca.PlatformSettings.all(instance)
    {:ok, _next} = Arca.PlatformSettings.put(instance, key, value, revision, "test")
    Arca.PlatformSettings.invalidate(instance, key)
  end

  defp bust_ready_caches do
    for instance <- Cyfr.Instances.open_instances(),
        do: Arca.Cache.invalidate({{Emissary.Web.HealthController, :ready_cache}, instance.id})

    :ok
  end
end
