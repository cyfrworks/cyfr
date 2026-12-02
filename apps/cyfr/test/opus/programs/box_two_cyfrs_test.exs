# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.BoxTwoCyfrsTest do
  @moduledoc """
  With two CYFRs open in one BEAM (`Cyfr.Test.Instances`), the one program
  box (`Opus.Programs.Box`) renews the owners of each CYFR whose store
  answers, against the scripted backends service
  (`Cyfr.Test.ScriptedBackends`): the same athanor and row held in each
  CYFR are two owners on the service, each named under its own CYFR; one
  CYFR's failing store holds back its own owners alone, and one CYFR's
  lost lease releases its own owners alone.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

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
  # no vault entry, its row under `id` when one is given. Its sync names
  # the athanor under the CYFR.
  defp held_owner(ctx, name, id \\ nil) do
    {:ok, row} =
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        transport: "program",
        mark: "mcp",
        url: nil,
        config_json: Jason.encode!(%{"command" => "npx -y @modelcontextprotocol/server-github"})
      })

    row = if id, do: renumbered!(ctx, row, id), else: row

    {:ok, _grant} =
      Programs.hold(%{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: row.id,
        epoch: row.epoch
      })

    athanor = Prima.Instance.Wire.encode(ctx.instance, ctx.athanor_id)
    server = row.id

    assert_receive {:control, "sync", %{"owner" => %{"athanor" => ^athanor, "server" => ^server}},
                    _fields},
                   2_000

    row
  end

  defp renumbered!(ctx, row, id) do
    Arca.Instance.bind(ctx.instance, fn ->
      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.McpServer, where: r.id == ^row.id),
          set: [id: id]
        )
    end)

    %{row | id: id}
  end

  defp flush_control do
    receive do
      {:control, _type, _message, _fields} -> flush_control()
    after
      0 -> :ok
    end
  end

  test "the same athanor and row held in each CYFR are two owners, each under its own CYFR",
       %{a: a, b: b, controller: controller} do
    a_row = held_owner(a, "same-row")
    flush_control()

    # B's sync is its own, though its local athanor and row are A's.
    b_row = held_owner(b, "same-row", a_row.id)
    assert b.athanor_id == a.athanor_id and b_row.id == a_row.id
    await_idle(controller)
    flush_control()

    send(controller, :tick)
    assert_receive {:control, "renew", %{"owners" => owners}, _fields}, 2_000

    assert Enum.sort(owners) ==
             Enum.sort([
               %{
                 "athanor" => Prima.Instance.Wire.encode(a.instance, a.athanor_id),
                 "server" => a_row.id,
                 "e" => a_row.epoch
               },
               %{
                 "athanor" => Prima.Instance.Wire.encode(b.instance, b.athanor_id),
                 "server" => b_row.id,
                 "e" => b_row.epoch
               }
             ])
  end

  # A's lease lost, A's opening no longer acts: its owner is released at
  # the service, which this box alone controls, and its claim renewed no
  # more. No one is greeted, and B's owner of the same athanor and row is
  # renewed and stays.
  test "one CYFR's lease lost releases its own owners alone, and greets no one",
       %{a: a, b: b, controller: controller} do
    a_row = held_owner(a, "lease-lost")
    b_row = held_owner(b, "lease-lost", a_row.id)
    await_idle(controller)
    flush_control()

    Arca.ControlPlane.record(a.instance, :lost)
    send(controller, :tick)

    a_owner = %{
      "athanor" => Prima.Instance.Wire.encode(a.instance, a.athanor_id),
      "server" => a_row.id,
      "e" => a_row.epoch
    }

    b_owner = %{
      "athanor" => Prima.Instance.Wire.encode(b.instance, b.athanor_id),
      "server" => b_row.id,
      "e" => b_row.epoch
    }

    assert_receive {:control, "release", %{"owners" => [^a_owner]}, _fields}, 2_000
    assert_receive {:control, "renew", %{"owners" => [^b_owner]}, _fields}, 2_000
    state = await_idle(controller)
    refute_received {:control, "hello", _hello, _fields}
    assert Map.keys(state.owners) == [{b_owner["athanor"], b_row.id}]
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
    athanor = Prima.Instance.Wire.encode(a.instance, a.athanor_id)
    assert owners == [%{"athanor" => athanor, "server" => a_row.id, "e" => a_row.epoch}]
  end
end
