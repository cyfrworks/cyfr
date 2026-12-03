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

  import Phoenix.ConnTest

  alias Cyfr.Test.Instances
  alias Emissary.External.{Reconciler, ServerSupervisor}
  alias Sanctum.Vault

  @endpoint CyfrWeb.Endpoint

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
    test "of one CYFR is never handed to another CYFR's start of the same server and athanor" do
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

      {:ok, a_pid} = ServerSupervisor.ensure_started(config.(Instances.a()))
      watched = Process.monitor(a_pid)
      on_exit(fn -> ServerSupervisor.stop(Instances.b(), "twin", "ath_twin") end)

      {:ok, b_pid} = ServerSupervisor.ensure_started(config.(Instances.b()))

      refute b_pid == a_pid
      assert :sys.get_state(b_pid).instance == Instances.b()
      assert_receive {:DOWN, ^watched, :process, ^a_pid, _reason}, 2_000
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

  defp bust_ready_caches do
    for instance <- Cyfr.Instances.open_instances(),
        do: Arca.Cache.invalidate({{Emissary.Web.HealthController, :ready_cache}, instance.id})

    :ok
  end
end
