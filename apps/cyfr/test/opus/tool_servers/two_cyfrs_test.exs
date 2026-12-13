# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ToolServers.TwoCyfrsTest do
  @moduledoc """
  What the outside tool servers keep for one of two CYFRs open in the same
  BEAM: B is seeded with A's local ids (`Cyfr.Test.Instances`), so a case
  that finds one CYFR's connection process from the other's side, stops
  it at the other's close, or reconciles the other's row has crossed a
  CYFR, not an id.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances
  alias Opus.ToolServers.{Reconciler, Server, ServerSupervisor}
  alias Sanctum.Vault

  setup_all do
    Instances.open_b!()
    :ok
  end

  setup tags do
    Instances.checkout!(tags)
    Arca.Cache.init()
    :ok
  end

  describe "a connection's server process" do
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
    test "stops the connections' server processes A's opening started, and no other opening's" do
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
  end

  describe "the tool servers' reconciler" do
    setup do
      Prima.Test.Env.put_app_env(:cyfr, :tool_server_reconciler_enabled, true)

      test_pid = self()
      handler_id = "two-cyfrs-reconciled-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:cyfr, :opus, :tool_servers, :reconciled],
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
               Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx_b), "twinsrv")

      assert {:ok, %{epoch: 1}} =
               Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx_a), "twinsrv")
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
      assert {:ok, %{epoch: 2}} = Arca.ConnectionStorage.get(actor_b, "twinsrv")

      assert {:ok, %{epoch: 1}} =
               Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx_a), "twinsrv")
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
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "twinsrv",
        url: "https://127.0.0.1:9/mcp",
        headers: %{"authorization" => "vault:twin-token"},
        timeout_ms: 1_000
      })

    entry
  end
end
