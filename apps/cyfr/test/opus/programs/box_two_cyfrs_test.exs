# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.BoxTwoCyfrsTest do
  @moduledoc """
  With two CYFRs open in one BEAM (`Cyfr.Test.Instances`), the one program
  box (`Opus.Programs.Box`) renews the owners of each CYFR whose store
  answers, against the scripted backends service
  (`Cyfr.Test.ScriptedBackends`): one CYFR's failing store holds back its
  own owners alone.
  """
  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Opus.Programs

  @root :crypto.strong_rand_bytes(32)

  setup_all do
    {:ok, b: Instances.open_b!()}
  end

  setup %{b: b} do
    Arca.Cache.init()
    _owners = Instances.checkout!()

    # B's seed holds A's local ids: the same person and athanor, in B's file.
    a_ctx = Sanctum.TestContext.local()
    b_ctx = %{a_ctx | instance: b}
    Cyfr.Test.Lease.keep!(a_ctx.instance)
    Cyfr.Test.Lease.keep!(b)

    fake = Scripted.start(self(), @root)
    controller = Scripted.supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000)
    assert_receive {:control, "hello", %{"g" => _generation}, _fields}, 2_000
    assert_receive {:control, "reconcile", %{"keep" => []}, _fields}, 2_000
    await_idle(controller)
    {:ok, a: a_ctx, b: b_ctx, controller: controller}
  end

  # Until the controller has nothing in flight, beside it or queued.
  defp await_idle(controller, deadline \\ System.monotonic_time(:millisecond) + 3_000) do
    state = :sys.get_state(controller)

    cond do
      state.inflight == nil and state.beside == %{} and :queue.is_empty(state.urgent) and
          :queue.is_empty(state.queue) ->
        state

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the controller did not settle")

      true ->
        # sleep-ok: poll interval of await_idle's bounded wait (3 s) for the controller to settle
        Process.sleep(10)
        await_idle(controller, deadline)
    end
  end

  # An owner the test process holds in `ctx`'s CYFR: a scratch program with
  # no vault entry.
  defp held_owner(ctx, name) do
    {:ok, row} =
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        transport: "program",
        mark: "mcp",
        url: nil,
        config_json: Jason.encode!(%{"command" => "npx -y @modelcontextprotocol/server-github"})
      })

    {:ok, _grant} =
      Programs.hold(%{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: row.id,
        epoch: row.epoch
      })

    assert_receive {:control, "sync", _sync, _fields}, 2_000
    row
  end

  defp flush_control do
    receive do
      {:control, _type, _message, _fields} -> flush_control()
    after
      0 -> :ok
    end
  end

  # B's programs table is renamed in the test's transaction, so B's fence
  # read fails while A's answers.
  test "one CYFR's failing store holds back its own owners' renewal alone",
       %{a: a, b: b, controller: controller} do
    a_row = held_owner(a, "two-cyfrs-a")
    _b_row = held_owner(b, "two-cyfrs-b")
    await_idle(controller)
    flush_control()

    Arca.Instance.bind(b.instance, fn ->
      Arca.Repo.query!("ALTER TABLE mcp_servers RENAME TO mcp_servers_unread")
    end)

    send(controller, :tick)

    assert_receive {:control, "renew", %{"owners" => owners}, _fields}, 2_000
    assert owners == [%{"athanor" => a.athanor_id, "server" => a_row.id, "e" => a_row.epoch}]
  end
end
