# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.BoxTwoCyfrsTest do
  @moduledoc """
  With two CYFRs open in one BEAM (`Cyfr.Test.Instances`), the one program
  box (`Opus.Programs.Box`) renews the owners of each CYFR whose store
  answers, against the scripted backends service
  (`Cyfr.Test.ScriptedBackends`): the same athanor and row held in each
  CYFR are two owners on the service, each named under its own CYFR; one
  CYFR's failing store holds back its own owners alone, one CYFR's lost
  lease releases its own owners alone, and one CYFR's drain lets its own
  owners go and answers only once the service has confirmed each of their
  sessions closed, after which the final usage read (`Opus.Memory`)
  carries the last counter of each.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Cyfr.Test.Instances
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Opus.Programs
  alias Prima.Instance.Wire

  @root :crypto.strong_rand_bytes(32)
  @usage "programs_two_cyfrs"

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
    {:ok, a: a_ctx, b: b_ctx, controller: controller, fake: fake}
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

  defp held_owner(ctx, name, id \\ nil), do: held(ctx, name, id).row

  # An owner the test process holds in `ctx`'s CYFR: a scratch program with
  # no vault entry, its row under `id` when one is given, and its grant.
  # Its sync names the athanor under the CYFR.
  defp held(ctx, name, id) do
    {:ok, row} = program_row(ctx, name)
    row = if id, do: renumbered!(ctx, row, id), else: row

    {:ok, grant} = Programs.hold(owner(ctx, row))

    athanor = Prima.Instance.Wire.encode(ctx.instance, ctx.athanor_id)
    server = row.id

    assert_receive {:control, "sync", %{"owner" => %{"athanor" => ^athanor, "server" => ^server}},
                    _fields},
                   2_000

    %{row: row, grant: grant}
  end

  # A scratch program row with no vault entry in `ctx`'s athanor.
  defp program_row(ctx, name) do
    Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
      cap: 0,
      name: name,
      talk: "mcp",
      command: "npx -y @modelcontextprotocol/server-github"
    })
  end

  defp renumbered!(ctx, row, id) do
    Arca.Instance.bind(ctx.instance, fn ->
      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^row.id),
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

  # A person's one sign-in of a program is one in its CYFR: the same row's
  # in another CYFR neither ends it nor is found in its place.
  test "a program's sign-in in B leaves A's of the same athanor and row running", %{a: a, b: b} do
    {:ok, a_row} = program_row(a, "signs-in")
    {:ok, b_row} = program_row(b, "signs-in")
    b_row = renumbered!(b, b_row, a_row.id)
    start = %{rows: 24, cols: 80, args: [Programs.Definition.sign_in_word()]}

    assert {:ok, a_login} = Programs.start(a, a_row.id, start)
    assert {:ok, b_login} = Programs.start(b, b_row.id, start)
    assert {:ok, [%{session: ^a_login, sign_in: true}]} = Programs.running(a)
    assert {:ok, [%{session: ^b_login, sign_in: true}]} = Programs.running(b)

    :ok = Programs.end_sign_in(b, "signs-in")
    monitor = Process.monitor(login(b, b_row))
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, 5_000
    assert {:ok, [%{session: ^a_login}]} = Programs.running(a)
    assert {:ok, []} = Programs.running(b)
  end

  defp login(ctx, row) do
    key = Programs.Terminal.sign_in_key(ctx.instance, row.id)

    case Registry.lookup(Programs.Registry, key) do
      [{pid, _instance}] -> pid
      [] -> spawn(fn -> :ok end)
    end
  end

  # A program's holder holds a ticket of its owner's opening while it holds
  # the owner, so a close's count includes it: an idle close is busy.
  test "a program held in B is a ticket of B's opening a close counts, given back at its release",
       %{b: b} do
    base = Cyfr.Instances.Gate.tickets(b.instance)
    %{row: row} = held(b, "counted", nil)
    assert Cyfr.Instances.Gate.tickets(b.instance) == base + 1

    on_exit(fn -> Cyfr.Instances.Gate.reopen(b.instance) end)
    assert {:ok, out} = Cyfr.Instances.Gate.begin_close(b.instance)
    assert out == base + 1
    :ok = Cyfr.Instances.Gate.reopen(b.instance)

    :ok = Programs.release(owner(b, row))
    assert Cyfr.Instances.Gate.tickets(b.instance) == base
  end

  test "a hold in a closing CYFR is refused :closing and never reaches the box, while A's holds",
       %{a: a, b: b, controller: controller} do
    {:ok, row} = program_row(b, "refused")
    flush_control()

    on_exit(fn -> Cyfr.Instances.Gate.reopen(b.instance) end)
    assert {:ok, out} = Cyfr.Instances.Gate.begin_close(b.instance)

    assert Programs.hold(owner(b, row)) == {:error, :closing}
    await_idle(controller)
    refute_received {:control, "sync", _message, _fields}
    assert Cyfr.Instances.Gate.tickets(b.instance) == out

    assert %{grant: _grant} = held(a, "holds", nil)
  end

  defp owner(ctx, row),
    do: %{instance: ctx.instance, athanor_id: ctx.athanor_id, server_id: row.id, epoch: row.epoch}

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
      Arca.Repo.query!("ALTER TABLE programs RENAME TO programs_unread")
    end)

    send(controller, :tick)

    assert_receive {:control, "renew", %{"owners" => owners}, _fields}, 2_000
    athanor = Prima.Instance.Wire.encode(a.instance, a.athanor_id)
    assert owners == [%{"athanor" => athanor, "server" => a_row.id, "e" => a_row.epoch}]
  end

  # The service holds a session's place after its owner's route is gone,
  # as Locus's role does while the keeper's release of the place is
  # written: A's release drops A's owner at once and a status names it no
  # more, while A's close is refused `unavailable`. Neither answers the
  # drain, so no final read starts. Once the place is back the close is
  # confirmed, the drain answers, and the read carries the session's last
  # counter. B's owner of the same athanor and row, and its session, stay.
  test "a CYFR's final usage read waits for the service's closed of every session it gave",
       %{a: a, b: b, controller: controller, fake: fake} do
    a_held = held(a, "drained", nil)
    b_held = held(b, "drained", a_held.row.id)
    server = a_held.row.id
    a_lifetime = opened(a_held.grant)
    b_lifetime = opened(b_held.grant)
    usage = usage(a, b, server)
    await_idle(controller)
    flush_control()

    Scripted.set(fake, :places_held, true)
    a_id = a_lifetime.id
    athanor_id = a.athanor_id
    a_athanor = Wire.encode(a.instance, athanor_id)
    a_owner = %{"athanor" => a_athanor, "server" => server, "e" => a_held.row.epoch}

    assert {:error, :unanswered} = Programs.drain(a.instance, 5_000)
    assert_receive {:session, "close", %{"lifetime" => ^a_id}, _fields}, 2_000
    assert_received {Opus.Programs, :stand_down, {^athanor_id, ^server}}
    refute_received {Opus.Programs, :stand_down, _named}

    assert_receive {:control, "release", %{"owners" => [^a_owner]}, _fields}, 2_000
    assert await_idle(controller).releases == %{}
    assert {:ok, nil} = Programs.status(a.instance, athanor_id, server)
    assert {:error, :unanswered} = Programs.drain(a.instance, 5_000)
    assert_receive {:session, "close", %{"lifetime" => ^a_id}, _fields}, 2_000
    refute Scripted.closed?(fake, a_lifetime)

    b_key = {Wire.encode(b.instance, athanor_id), server}
    state = await_idle(controller)
    assert [{^b_key, %{live?: true}}] = Map.to_list(state.owners)
    assert Map.keys(state.sessions) == [b_lifetime]

    assert [%{running: true}] =
             for(
               {_id, s} <- Scripted.sessions(fake, server),
               elem(s.owner, 0) == elem(b_key, 0),
               do: s
             )

    # The place is back, and the keeper has counted the session's last use.
    Scripted.set(fake, :places_held, false)
    Agent.update(usage, &(&1 ++ [used(3, a, server, 0, 900)]))
    assert :ok = Programs.drain(a.instance, 5_000)
    assert Scripted.closed?(fake, a_lifetime)
    assert :ok = Opus.Memory.read_now(a.instance, 30_000)

    assert [%{rev: 3, bytes: 0, mib_ms: 900}] = stored(a.instance)
    assert [%{rev: 2, bytes: 2_048}] = stored(b.instance)
  end

  # The close's final read is Opus.Memory's flush: it fails while the
  # service has not confirmed A's session closed, and reads nothing then;
  # once the service confirms it, the read carries the session's last
  # counter.
  test "the close's flush reads A's use only once every session A was given is confirmed closed",
       %{a: a, b: b, controller: controller, fake: fake} do
    a_held = held(a, "flushed", nil)
    server = a_held.row.id
    a_lifetime = opened(a_held.grant)
    usage = usage(a, b, server)
    await_idle(controller)
    flush_control()

    Scripted.set(fake, :places_held, true)
    Agent.update(usage, &(&1 ++ [used(3, a, server, 0, 900)]))

    assert {:error, :unanswered} = Opus.Memory.flush(a.instance)
    refute Scripted.closed?(fake, a_lifetime)
    assert [%{rev: 1}] = stored(a.instance)

    Scripted.set(fake, :places_held, false)
    assert :ok = Opus.Memory.flush(a.instance)
    assert Scripted.closed?(fake, a_lifetime)
    assert [%{rev: 3, bytes: 0, mib_ms: 900}] = stored(a.instance)
  end

  # A session the box gives the test process under `grant`.
  defp opened(grant) do
    lifetime = Programs.lifetime(grant, %{program: "github", key: "k"})
    deadline = System.system_time(:millisecond) + 5_000
    {:ok, %{resumed: false}} = Programs.box_open(lifetime, self(), %{}, deadline)
    lifetime
  end

  # The backends service's report of who used what as its keeper counts
  # it, for a poller of the test's own under its name: A's session and
  # B's, each under its CYFR's athanor. Answers the counters, which the
  # test adds to; the poller's first poll has stored them.
  defp usage(a, b, server) do
    counted = [used(1, a, server, 4_096, 100), used(2, b, server, 2_048, 50)]
    usage = start_supervised!(Supervisor.child_spec({Agent, fn -> counted end}, id: :usage))

    ask = fn after_rev ->
      counters = Enum.filter(Agent.get(usage, & &1), &(&1.rev > after_rev))

      {:ok,
       %{
         boot: String.duplicate("c", 32),
         budget: 8_000_000,
         work: 6_000_000,
         floor: 40,
         used: 2_000,
         wall: :given,
         counters: counters,
         next: nil
       }}
    end

    poller =
      start_supervised!({Opus.Memory, endpoints: [%{name: @usage, service: :backends, ask: ask}]})

    _state = :sys.get_state(poller)
    assert [%{rev: 1}] = stored(a.instance)
    usage
  end

  defp used(rev, ctx, server, bytes, mib_ms) do
    %{
      rev: rev,
      day: Date.utc_today(),
      athanor: Wire.encode(ctx.instance, ctx.athanor_id),
      kind: "program",
      subject: server,
      bytes: bytes,
      mib_ms: mib_ms,
      measured_ms: 0,
      cpu_ms: 0,
      peak_bytes: 4_096,
      cap: 0,
      machine: 0,
      either: 0
    }
  end

  defp stored(instance) do
    {:ok, counters} = Arca.MemoryRecord.counters(Prima.Actor.system(instance))
    Enum.filter(counters, &(&1.endpoint == @usage))
  end
end
