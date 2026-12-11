# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ProgramsMountsTest do
  @moduledoc """
  A kept program's folder is its row's, against a scripted backends
  service (`Cyfr.Test.ScriptedBackends`): its sessions and terminals run in
  the home named by the row's id, with no login entry anywhere; a reset
  names the row; a deleted row ends its terminals at once and then retires
  its home; an archived athanor retires no home; a terminal ends with its
  program and shows none of its output in its status; and the periodic
  sweep retires every kept home the box holds that no kept row holds,
  an archived athanor's row among those that do, while a store that
  cannot answer retires nothing; with two CYFRs open each judges only the
  homes that name it.
  """
  use ExUnit.Case, async: false

  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Opus.Programs
  alias Opus.Programs.{Mcp, Operations}
  alias Prima.Instance.Wire

  @root :crypto.strong_rand_bytes(32)

  setup do
    Cyfr.Test.Sandbox.setup!()
    Arca.Cache.init()

    ctx = Sanctum.TestContext.local()
    Cyfr.Test.Lease.keep!(ctx.instance)
    fake = Scripted.start(self(), @root)
    controller = start_controller(fake)
    {:ok, ctx: ctx, fake: fake, controller: controller}
  end

  defp start_controller(fake) do
    controller =
      Scripted.supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000)

    assert_receive {:control, "hello", %{"g" => 1}, %{boot: "-"}}, 2_000
    assert_receive {:control, "reconcile", %{"keep" => []}, _fields}, 2_000
    await_idle(controller)
    controller
  end

  defp tick(controller) do
    send(controller, :tick)
    await_idle(controller)
  end

  defp await_idle(controller, deadline \\ System.monotonic_time(:millisecond) + 3_000) do
    state = :sys.get_state(controller)

    cond do
      state.inflight == nil and :queue.is_empty(state.urgent) and :queue.is_empty(state.queue) ->
        state

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the controller did not settle")

      true ->
        # sleep-ok: poll interval of await_idle's bounded wait (3 s) for the controller to settle
        Process.sleep(10)
        await_idle(controller, deadline)
    end
  end

  # A kept mcp program, with no vault reference in its env.
  defp kept_mcp_row(ctx) do
    {:ok, row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "gh",
        talk: "mcp",
        home: "kept",
        command: "gh mcp",
        env: %{"NODE_ENV" => "production"}
      })

    row
  end

  # A program talked to through its terminal alone.
  defp terminal_row(ctx, name \\ "claude", home \\ "kept") do
    {:ok, row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        talk: "terminal",
        home: home,
        command: "npx -y @anthropic-ai/claude-code",
        env: %{}
      })

    row
  end

  defp start_reconciler do
    Prima.Test.Env.put_app_env(:cyfr, :external_server_reconciler_enabled, true)
    start_supervised!(Emissary.External.Reconciler)
  end

  defp admin(ctx), do: %{ctx | permissions: MapSet.new([:*])}

  # The row's terminal, opened as a person opens it, and attached to here.
  defp open!(ctx, row) do
    assert {:ok, %{session: session, program: name}} =
             Operations.handle("programs", admin(ctx), %{"action" => "open", "name" => row.name})

    assert name == row.name
    assert {:ok, _attached} = Programs.attach(admin(ctx), session)
    session
  end

  describe "a kept row's folder" do
    test "an mcp program's session runs in the home its row's id names, and its tools are " <>
           "the program's own names",
         %{ctx: ctx} do
      row = kept_mcp_row(ctx)
      assert {:ok, [%{"name" => "search"}]} = Mcp.ensure_started(row, ctx)

      home_id = Wire.encode_home(ctx.instance, row.id)

      assert_receive {:session, "open", %{"home_id" => ^home_id, "mode" => "run"} = open, _},
                     2_000

      assert open["program"] == Opus.Programs.Definition.program_name()
    end

    test "a terminal runs in the row's home, and ends with its program", %{
      ctx: ctx,
      fake: fake
    } do
      row = terminal_row(ctx)
      session = open!(ctx, row)

      home_id = Wire.encode_home(ctx.instance, row.id)

      assert_receive {:session, "open", %{"home_id" => ^home_id, "mode" => "terminal"}, _fields},
                     2_000

      Scripted.end_sessions(fake, row.id, 0)
      assert_receive {Programs, ^session, {:ended, :exited}}, 5_000
    end

    test "a reset names the program, and empties its row's home", %{ctx: ctx} do
      row = terminal_row(ctx)

      assert {:ok, %{reset: "claude"}} =
               Operations.handle("programs", admin(ctx), %{
                 "action" => "reset_home",
                 "name" => "claude"
               })

      home_id = Wire.encode_home(ctx.instance, row.id)
      assert_receive {:control, "home", %{"op" => "reset", "home_id" => ^home_id}, _fields}, 2_000
    end

    test "a renewal keeps a kept row's owner: nothing outside the row decides its folder", %{
      ctx: ctx,
      controller: controller
    } do
      row = kept_mcp_row(ctx)
      assert {:ok, _tools} = Mcp.ensure_started(row, ctx)

      tick(controller)
      assert_receive {:control, "renew", %{"owners" => [%{"server" => server}]}, _fields}, 3_000
      assert server == row.id
      refute_received {:control, "release", _message, _fields}
    end
  end

  describe "a deleted row" do
    test "ends its running terminal at once, then retires its home", %{ctx: ctx} do
      start_reconciler()
      row = terminal_row(ctx)
      session = open!(ctx, row)

      assert {:ok, %{deleted: "claude"}} =
               Sanctum.TestContext.confirming(admin(ctx), fn person ->
                 Operations.handle("programs", person, %{
                   "action" => "delete",
                   "name" => "claude"
                 })
               end)

      assert_receive {Opus.Programs, ^session, {:ended, :row_changed}}, 3_000
      home_id = Wire.encode_home(ctx.instance, row.id)

      assert_receive {:control, "home", %{"op" => "retire", "home_id" => ^home_id} = retire, _},
                     3_000

      assert retire["athanor"] == Wire.encode(ctx.instance, ctx.athanor_id)
    end

    # A confirmed change to a program's definition ends what runs under
    # the old one at once, as a removal does, and keeps its folder.
    test "a confirmed change ends its running terminal at once and keeps its home",
         %{ctx: ctx} do
      start_reconciler()
      row = terminal_row(ctx)
      session = open!(ctx, row)

      assert {:ok, %{epoch: 2}} =
               Sanctum.TestContext.confirming(admin(ctx), fn person ->
                 Operations.handle("programs", person, %{
                   "action" => "update",
                   "name" => "claude",
                   "epoch" => row.epoch,
                   "config" => %{
                     "home" => "kept",
                     "command" => "npx -y @anthropic-ai/claude-code --another",
                     "env" => %{}
                   }
                 })
               end)

      assert_receive {Opus.Programs, ^session, {:ended, :row_changed}}, 3_000
      home_id = Wire.encode_home(ctx.instance, row.id)
      refute_receive {:control, "home", %{"op" => "retire", "home_id" => ^home_id}, _}, 300
    end

    test "with a scratch home retires nothing", %{ctx: ctx} do
      start_reconciler()
      terminal_row(ctx, "scratchy", "scratch")

      assert {:ok, _deleted} =
               Sanctum.TestContext.confirming(admin(ctx), fn person ->
                 Operations.handle("programs", person, %{
                   "action" => "delete",
                   "name" => "scratchy"
                 })
               end)

      :sys.get_state(Emissary.External.Reconciler)
      refute_receive {:control, "home", _message, _fields}, 300
    end
  end

  test "an archived athanor retires no home: a person who comes back finds their programs signed in",
       %{ctx: ctx} do
    start_reconciler()
    _kept = terminal_row(ctx)
    _mcp = kept_mcp_row(ctx)
    _scratch = terminal_row(ctx, "scratchy", "scratch")

    Cyfr.Bus.broadcast_global(
      ctx.instance,
      Cyfr.Bus.athanor_archived_global(),
      Cyfr.Bus.AthanorArchived.new(ctx.athanor_id)
    )

    :sys.get_state(Emissary.External.Reconciler)
    refute_receive {:control, "home", _message, _fields}, 1_000
  end

  describe "a kept row's status" do
    test "names its stderr's length and never its text", %{ctx: ctx, fake: fake} do
      row = kept_mcp_row(ctx)
      assert {:ok, _tools} = Mcp.ensure_started(row, ctx)
      Scripted.set(fake, :stderr_bytes, 12)

      assert {:ok, %{"programs" => [program]}} =
               Programs.status(ctx.instance, ctx.athanor_id, row.id)

      assert %{"home" => "kept", "stderr_bytes" => 12} = program
      refute Map.has_key?(program, "stderr_tail")
    end
  end

  describe "a terminal's status" do
    test "shows none of the output it holds or the words its program was started with",
         %{ctx: ctx, fake: fake} do
      row = terminal_row(ctx)

      assert {:ok, session} =
               Programs.start(admin(ctx), row.id, %{
                 rows: 24,
                 cols: 80,
                 args: ["--token-word-canary"]
               })

      # Held for whatever attaches later.
      Scripted.write(fake, row.id, "token sk-signin-canary-0123456789")

      [{terminal, _}] = Registry.lookup(Opus.Programs.Registry, {:terminal, session})

      eventually(fn -> :sys.get_state(terminal).tail.bytes != "" end)
      status = inspect(:sys.get_status(terminal), limit: :infinity, printable_limit: :infinity)

      refute status =~ "sk-signin-canary"
      refute status =~ "token-word-canary"
      assert status =~ "#Opus.Programs.Output<"
      assert {:ok, :closed} = Programs.close(admin(ctx), session)
    end
  end

  defp eventually(check, deadline \\ System.monotonic_time(:millisecond) + 3_000) do
    cond do
      check.() -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("timed out")
      # sleep-ok: poll interval of eventually's bounded wait (3 s)
      true -> Process.sleep(10) && eventually(check, deadline)
    end
  end

  describe "the sweep of kept homes" do
    test "retires every home the box holds that no kept row holds, and keeps the rest",
         %{ctx: ctx, fake: fake} do
      kept = terminal_row(ctx)
      scratch = terminal_row(ctx, "scratchy", "scratch")
      gone = terminal_row(ctx, "gone")
      {:ok, _} = Arca.ProgramStorage.delete(Sanctum.Context.actor(ctx), "gone")

      [kept_home, scratch_home, gone_home] =
        for row <- [kept, scratch, gone], do: Wire.encode_home(ctx.instance, row.id)

      athanor = Wire.encode(ctx.instance, ctx.athanor_id)
      Scripted.set(fake, :homes, Map.new([kept_home, scratch_home, gone_home], &{&1, athanor}))

      assert :ok = Emissary.External.Reconciler.sweep_homes()

      retired =
        for _ <- 1..2 do
          assert_receive {:control, "home", %{"op" => "retire", "home_id" => id} = message, _},
                         3_000

          {id, message["athanor"]}
        end

      assert Enum.sort(retired) == Enum.sort([{scratch_home, athanor}, {gone_home, athanor}])
      refute_receive {:control, "home", %{"home_id" => ^kept_home}, _fields}, 200

      # The scripted role, as Locus, retires a folder only under the athanor
      # whose disk holds it: the deleted row's is gone with the row.
      assert Scripted.homes(fake) == %{kept_home => athanor}
    end

    # A database that ran an adapter reagent is recreated, not
    # cleaned: the box still holds the homes its rows kept, a reagent's
    # sessions and its sign-in among them, under ids and an athanor this
    # database never had. The periodic sweep, run while the reconciler
    # holds the control plane, retires each such home whole, under the
    # athanor the box names for it, and keeps the home of the new row the
    # recreated install made under the same name.
    test "the periodic sweep retires a recreated database's old home under the athanor the box " <>
           "names, and keeps the new row's of the same name",
         %{ctx: ctx, fake: fake} do
      old_home = "mcp_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      assert {:ok, [^old_home]} = Programs.orphaned_homes(ctx.instance, [old_home])
      live = terminal_row(ctx, "claude")

      [old_kept, live_kept] =
        for id <- [old_home, live.id], do: Wire.encode_home(ctx.instance, id)

      old_athanor =
        Wire.encode(ctx.instance, "ath_" <> Base.encode16(:crypto.strong_rand_bytes(8)))

      live_athanor = Wire.encode(ctx.instance, ctx.athanor_id)
      Scripted.set(fake, :homes, %{old_kept => old_athanor, live_kept => live_athanor})
      assert Arca.ControlPlane.held?(ctx.instance)

      reconciler = start_reconciler()
      send(reconciler, :sweep)

      assert_receive {:control, "home", %{"op" => "retire", "home_id" => ^old_kept} = retire, _},
                     3_000

      assert retire["athanor"] == old_athanor
      live_id = live.id
      refute_receive {:control, "home", %{"home_id" => ^live_kept}, _fields}, 300

      assert {:ok, %{id: ^live_id, home: "kept"}} =
               Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), "claude")
    end

    # A and B open with identical local ids: the box holds a folder of
    # that id for each, and one for C, a CYFR no opening here holds, of a
    # local id no file holds a row of. A's row stands, B's file has none:
    # B's folder alone is retired, under B's CYFR. C's folder is no open
    # CYFR's to judge: read by its local id alone, it would be A's and B's
    # to retire.
    test "with two CYFRs open, each retires only its own homes whose rows are gone",
         %{ctx: ctx, fake: fake} do
      b = Cyfr.Test.Instances.open_b!()
      _owner = Arca.Test.Sandbox.owner!(b, %{})
      :ok = Cyfr.Test.Lease.keep!(b)
      closed = Prima.Instance.new_id()

      id = terminal_row(ctx).id
      [a_home, b_home] = for cyfr <- [ctx.instance, b], do: Wire.encode_home(cyfr, id)
      unheld = "mcp_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      c_home = Wire.encode_home(closed, unheld)

      Scripted.set(fake, :homes, %{
        a_home => Wire.encode(ctx.instance, ctx.athanor_id),
        b_home => Wire.encode(b, ctx.athanor_id),
        c_home => Wire.encode(closed, ctx.athanor_id)
      })

      assert :ok = Emissary.External.Reconciler.sweep_homes()

      assert_receive {:control, "home", %{"op" => "retire", "home_id" => ^b_home} = retire, _},
                     3_000

      assert retire["athanor"] == Wire.encode(b, ctx.athanor_id)

      # No other folder is retired, and B's once.
      later = retired_homes()
      assert Enum.reject(later, &(&1 == b_home)) == []
      assert later == []
    end

    # B's file holds no row of these ids, so each folder would be B's to
    # retire, but only the one the box names under B's own athanor is: one
    # named under A's athanor, or under an athanor that names no CYFR, is
    # judged by no CYFR, and nothing of it reaches the log.
    test "a folder the box names under another CYFR's athanor, or none, is not acted on",
         %{ctx: ctx, fake: fake} do
      b = Cyfr.Test.Instances.open_b!()
      _owner = Arca.Test.Sandbox.owner!(b, %{})
      :ok = Cyfr.Test.Lease.keep!(b)

      [own, as_a, as_none] =
        for _ <- 1..3,
            do:
              Wire.encode_home(
                b,
                "mcp_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
              )

      unnamed = "ath_unnamed_" <> Base.encode16(:crypto.strong_rand_bytes(4))

      Scripted.set(fake, :homes, %{
        own => Wire.encode(b, ctx.athanor_id),
        as_a => Wire.encode(ctx.instance, ctx.athanor_id),
        as_none => unnamed
      })

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Emissary.External.Reconciler.sweep_homes()

          assert_receive {:control, "home", %{"op" => "retire", "home_id" => ^own}, _fields},
                         3_000

          assert retired_homes() == []
        end)

      refute log =~ as_a or log =~ as_none or log =~ unnamed
      assert Map.keys(Scripted.homes(fake)) |> Enum.sort() == Enum.sort([as_a, as_none])
    end

    test "a store that cannot answer retires nothing", %{ctx: ctx, fake: fake} do
      Scripted.set(fake, :homes, %{
        Wire.encode_home(ctx.instance, "mcp_no-row-left") =>
          Wire.encode(ctx.instance, ctx.athanor_id)
      })

      # The programs' table cannot be read: renamed inside the sandbox's
      # transaction, which rolls it back.
      Arca.Repo.query!("ALTER TABLE programs RENAME TO programs_unavailable")
      assert :ok = Emissary.External.Reconciler.sweep_homes()

      refute_receive {:control, "home", _message, _fields}, 300
    end

    test "orphaned_homes/2 names each home no kept program holds, and keeps an archived " <>
           "athanor's",
         %{ctx: ctx} do
      kept = terminal_row(ctx)
      scratch = terminal_row(ctx, "scratchy", "scratch")
      gone = terminal_row(ctx, "gone")
      {:ok, _} = Arca.ProgramStorage.delete(Sanctum.Context.actor(ctx), "gone")

      assert {:ok, orphans} =
               Programs.orphaned_homes(ctx.instance, [kept.id, scratch.id, gone.id])

      assert Enum.sort(orphans) == Enum.sort([scratch.id, gone.id])

      Arca.Test.Actor.archive!(ctx.athanor_id)
      assert {:ok, []} = Programs.orphaned_homes(ctx.instance, [kept.id])
    end
  end

  # The folders of the retires that reach the test, each within 300 ms of
  # the one before.
  defp retired_homes do
    receive do
      {:control, "home", %{"op" => "retire", "home_id" => home}, _fields} ->
        [home | retired_homes()]
    after
      300 -> []
    end
  end
end
