# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)

defmodule Cyfr.WorkerServiceWireTest do
  @moduledoc """
  The worker service as CYFR drives it, over the wire and with real
  runners; the Go runtime's tests (`apps/locus/keeper/internal/runtime`) are the service's own
  suite, against a scripted host, and the umbrella runs both in one VM,
  so the two carry different module names.

  A run lives only as long as what waits for it and what runs it, across
  the runner boundary: every run here runs in a runner that is an OS
  process of its own. A waiter that is killed kills its run: the attempt
  lapses at once, the worker service is asked to end its runner and
  reports the runner's exit, and the in-flight count, the execution slot
  and the charge row the run held all go back. A runner whose process
  dies is reported at once: its attempt lapses and its waiter answers,
  while a sibling run in another runner keeps running and completes. One
  that dies before it took the run it was given fails that run at once,
  as one that ran nothing, and gives back what it held. A
  reagent's runner that dies while its children run in it takes them
  with it: the service reports the parent and every child it said it
  started, every row fails, and the invoke slots, charge rows and
  execution slots they held all go back. The worker service starts only
  an assignment addressed to it, with the input its digest binds and keys
  sealed for it that open as its attempt, as CYFR asks it over the wire;
  it reads no actor, so one whose actor does not read starts, and CYFR
  refuses it at attach before it claims the attempt: nothing runs.

  The runs are the `nested-probe` reagent as a child of an admitted root,
  or as a root fanning out to children, each child asking for a catalog
  tool and held at that host call on the suite's wire until the test lets
  it go. What happened is read at the wire, the status the service
  answers and the rows.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Prima.Authority.Budget
  alias Opus.{Attempt, Keys}
  alias Prima.Slots
  alias Cyfr.Test.{AttemptFixtures, RuntimeService, TwoServices}
  alias Cyfr.Test.NestedExecution, as: Probe
  alias Sanctum.Consent.{Bootstrap}

  @moduletag timeout: 120_000

  @probe_node "r:local.nested-probe"
  @slots Opus.Slots
  @lapsed "Execution terminated: runner stopped without cleanup"
  @untaken "the execution worker's runner ended before it took the run, so nothing ran"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "worker_service_#{System.unique_integer([:positive])}")

    keys = [:test_storage]
    previous = Map.new(keys, &{&1, Application.get_env(:arca, &1)})
    Application.put_env(:arca, :test_storage, {:local, test_path})

    ctx = Sanctum.TestContext.local(:api)
    Sanctum.TestContext.ready!(ctx.athanor_id)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(@slots, Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id))
      File.rm_rf!(test_path)

      for {key, value} <- previous do
        if value,
          do: Application.put_env(:arca, key, value),
          else: Application.delete_env(:arca, key)
      end
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    :ok = Probe.publish_probe!(ctx)
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert @probe_node in minted

    {:ok, authority} = Opus.authority_for(ctx, :default, @probe_node)
    authority = %{authority | budget: Budget.new(2)}
    root_id = Prima.UUID7.execution_id()

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        ctx.instance,
        %{
          id: root_id,
          reference: Probe.probe_ref(),
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          function: "api#steps",
          origin: :programmatic
        },
        reservation: %{budget_id: authority.budget.id, cap: 2},
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
      )

    {:ok, ctx: ctx, authority: authority, root_id: root_id, attempt: attempt.attempt}
  end

  test "a killed waiter's run stops, its attempt lapses at once, its runner ends and what it held goes back",
       %{ctx: ctx, authority: authority, root_id: root_id, attempt: attempt} do
    children_before = Slots.status(@slots).child_active
    hold_children!(root_id)
    test_pid = self()

    waiter =
      spawn(fn ->
        send(test_pid, {:ran, child!(ctx, authority, root_id, attempt, [])})
      end)

    assert_receive {:held, id, _held}, 30_000
    runner = runner_of(ctx, id)

    assert Sanctum.TestContext.invoke_budget(authority).in_flight == 1
    assert Slots.status(@slots).child_active == children_before + 1
    assert [%{admitted_at: %DateTime{}}] = charges(ctx, authority)

    Process.exit(waiter, :kill)

    wait_until(fn -> row(id).status == "failed" end, 5_000)
    assert %{error_message: @lapsed} = row(id)
    assert %{state: "lapsed", outcome: "uncertain"} = attempt_row(ctx, id)
    assert "execution.lapsed" in event_types(ctx, id)

    # Its attempt stops, and the service was asked to end its runner,
    # whose exit it reports: nothing of the run is left running.
    wait_until(fn -> Attempt.whereis(ctx.instance, id) == nil end)
    wait_until(fn -> reported_exit?(runner) end, 10_000, "the runner's exit report")
    wait_until(fn -> RuntimeService.status().attempts == [] end, 10_000)
    wait_until(fn -> Slots.status(@slots).child_active == children_before end)
    assert Sanctum.TestContext.invoke_budget(authority).in_flight == 0
    assert charges(ctx, authority) == []
    refute_received {:ran, _}
  end

  test "a runner whose process dies is reported at once: its attempt lapses, and a sibling in another runner keeps running",
       %{ctx: ctx, authority: authority, root_id: root_id, attempt: attempt} do
    hold_children!(root_id)
    test_pid = self()

    for _ <- 1..2 do
      spawn_link(fn ->
        id = Prima.UUID7.execution_id()
        ran = child!(ctx, authority, root_id, attempt, execution_id: id)
        send(test_pid, {:ran, id, ran})
      end)
    end

    assert_receive {:held, exited, _held}, 30_000
    assert_receive {:held, sibling, sibling_held}, 30_000
    exited_runner = runner_of(ctx, exited)
    refute runner_of(ctx, sibling) == exited_runner
    sibling_attempt = Attempt.whereis(ctx.instance, sibling)

    kill_runner_process!(exited_runner)

    assert_receive {:ran, ^exited, {:error, {:uncertain, @lapsed}}}, 10_000
    assert %{status: "failed", error_message: @lapsed} = row(exited)
    assert %{state: "lapsed", outcome: "uncertain"} = attempt_row(ctx, exited)
    wait_until(fn -> reported_exit?(exited_runner) end, 10_000, "the runner's exit report")
    wait_until(fn -> Attempt.whereis(ctx.instance, exited) == nil end)

    assert Attempt.whereis(ctx.instance, sibling) == sibling_attempt
    assert row(sibling).status == "running"

    TwoServices.release!(sibling_held)
    assert_receive {:ran, ^sibling, {:ok, %{status: :completed}}}, 30_000
    assert row(sibling).status == "completed"
  end

  @tag :capture_log
  test "a runner killed after it was sent a start and before it took it fails the run at once",
       %{ctx: ctx, authority: authority, root_id: root_id, attempt: attempt} do
    children_before = Slots.status(@slots).child_active

    # Every runner a start could be given is stopped, so the one that is
    # given it has the assign and cannot take it.
    stopped = stop_waiting_runners!()
    id = Prima.UUID7.execution_id()
    test_pid = self()

    spawn_link(fn ->
      ran = child!(ctx, authority, root_id, attempt, execution_id: id)
      send(test_pid, {:ran, ran})
    end)

    wait_until(fn -> runner_given(id) != nil end, 10_000, "the runner given the run")
    given = runner_given(id)
    assert given.id in stopped
    held = row(id).current_attempt
    wait_until(fn -> wire(held) in RuntimeService.status().attempts end, 10_000)
    assert %{claimed_by: nil, state: "running"} = attempt_row(ctx, id)

    kill_runner_process!(given.id)

    # Well inside the lease the run would otherwise wait out.
    assert_receive {:ran, {:error, @untaken}}, 10_000
    assert %{status: "failed", error_message: @untaken} = row(id)
    assert %{state: "failed", outcome: "error", claimed_by: nil} = attempt_row(ctx, id)
    refute "execution.lapsed" in event_types(ctx, id)

    wait_until(fn -> Attempt.whereis(ctx.instance, id) == nil end)
    wait_until(fn -> Slots.status(@slots).child_active == children_before end)
    wait_until(fn -> charges(ctx, authority) == [] end)
    assert Sanctum.TestContext.invoke_budget(authority).in_flight == 0
  end

  test "a reagent's runner dying mid-fan-out takes its children with it and reclaims every hold they took",
       %{ctx: ctx} do
    children_before = Slots.status(@slots).child_active
    slots_before = Slots.status(@slots).active
    root_id = Prima.UUID7.execution_id()
    hold_children!(root_id)
    test_pid = self()

    # Three children begun side by side, each the probe asking for a
    # catalog tool, and waited for.
    child = Probe.run(Probe.held_input())

    fan_out =
      Probe.steps(List.duplicate(%{"start" => child}, 3) ++ Enum.map(0..2, &%{"wait" => &1}))

    spawn(fn ->
      send(
        test_pid,
        {:root, Opus.run_root(ctx, :default, Probe.probe_ref(), fan_out, execution_id: root_id)}
      )
    end)

    ids =
      for _ <- 1..3 do
        assert_receive {:held, id, _held}, 30_000
        id
      end

    # The children run in their parent's runner.
    runner = runner_of(ctx, root_id)
    assert Enum.all?(ids, &(runner_of(ctx, &1) == runner))
    root_authority = reserved_authority(ctx, root_id)

    assert Sanctum.TestContext.invoke_budget(root_authority).in_flight == 3
    assert length(charges(ctx, root_authority)) == 3
    assert Slots.status(@slots).child_active == children_before + 3

    # The service has heard of every child its runner started.
    held_attempts = for id <- [root_id | ids], do: row(id).current_attempt

    wait_until(fn ->
      Enum.all?(held_attempts, &(wire(&1) in RuntimeService.status().attempts))
    end)

    kill_runner_process!(runner)

    assert_receive {:root, {:error, {:uncertain, @lapsed}}}, 10_000
    assert %{status: "failed", error_message: @lapsed} = row(root_id)

    # The service reported the parent and every child it said it started.
    wait_until(fn -> reported_exit?(runner) end, 10_000, "the runner's exit report")

    reported =
      for %{callback: :runner_exited, args: %{"runner" => ^runner, "attempts" => held}} <-
            TwoServices.calls(),
          attempt <- held,
          do: attempt

    assert Enum.sort(Enum.uniq(reported)) == Enum.sort(Enum.map(held_attempts, &wire/1))

    for id <- ids do
      wait_until(fn -> row(id).status == "failed" end, 10_000)
      wait_until(fn -> Attempt.whereis(ctx.instance, id) == nil end)
    end

    wait_until(fn -> Slots.status(@slots).child_active == children_before end)
    wait_until(fn -> Slots.status(@slots).active == slots_before end)

    wait_until(fn -> Sanctum.TestContext.invoke_budget(root_authority).in_flight == 0 end)
    wait_until(fn -> charges(ctx, root_authority) == [] end)
  end

  describe "start, over the wire" do
    setup do
      %{service: service, boot: boot} = RuntimeService.status()
      {:ok, service: service, boot: boot}
    end

    test "refuses an assignment addressed to another worker service, or another boot of this one",
         %{service: service, boot: boot} do
      assert service != "wrk_other"

      other_service =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          service_id: "wrk_other",
          boot_id: boot,
          attach: false
        )

      assert {:error, :malformed} =
               RuntimeService.start!(
                 other_service.assignment,
                 input(other_service),
                 sealed(other_service)
               )

      other_boot =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          service_id: service,
          boot_id: "boot_other",
          attach: false
        )

      assert {:error, :malformed} =
               RuntimeService.start!(
                 other_boot.assignment,
                 input(other_boot),
                 sealed(other_boot)
               )

      Attempt.refuse(other_service.pid, "not started")
      Attempt.refuse(other_boot.pid, "not started")
    end

    test "refuses input its assignment's digest does not bind", %{service: service, boot: boot} do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          service_id: service,
          boot_id: boot,
          attach: false
        )

      # A call document, but not the one the assignment's digest binds.
      other = ~s({"function":"api#run","args":{"trap":true}})

      assert {:error, :malformed} =
               RuntimeService.start!(fixture.assignment, other, sealed(fixture))

      Attempt.refuse(fixture.pid, "not started")
    end

    test "refuses keys that do not open as the assignment's attempt on this worker service", %{
      service: service,
      boot: boot
    } do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          service_id: service,
          boot_id: boot,
          attach: false
        )

      other =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          service_id: service,
          boot_id: boot,
          attach: false
        )

      elsewhere = Prima.WorkerAuth.dispatch_seal_key(worker_key!("wrk_other"))
      signing = Prima.WorkerAuth.dispatch_key(worker_key!(service))

      for sealed <- [
            sealed(other),
            sealed(fixture, elsewhere),
            sealed(fixture, signing),
            "not sealed"
          ] do
        assert {:error, :malformed} =
                 RuntimeService.start!(fixture.assignment, input(fixture), sealed)
      end

      assert %{runners: %{busy: 0}, attempts: []} = RuntimeService.status()
      Attempt.refuse(fixture.pid, "not started")
      Attempt.refuse(other.pid, "not started")
    end

    test "accepts an assignment whose actor does not read, which CYFR refuses at attach before it claims the attempt, and nothing runs",
         %{service: service, boot: boot} do
      fixture =
        AttemptFixtures.attached!(
          ctx: Sanctum.TestContext.local(:api),
          service_id: service,
          boot_id: boot,
          attach: false
        )

      TwoServices.watch!()

      # Signed with CYFR's own key, its actor carrying a member no actor
      # has: the service reads no actor, and CYFR's verify refuses it.
      token =
        resigned(fixture.assignment, fn wire ->
          Map.update!(wire, "actor", &Map.put(&1, "anonymous", true))
        end)

      assert {:error, :malformed} =
               Prima.Assignment.verify(token, Keys.assign_key(), System.system_time(:millisecond))

      assert :ok = RuntimeService.start!(token, input(fixture), sealed(fixture))

      id = fixture.record.id
      wait_until(fn -> attempt_row(fixture.ctx, id).state != "running" end, 10_000)
      assert %{status: "failed", error_message: @untaken} = row(id)

      assert %{state: "failed", outcome: "error", claimed_by: nil} = attempt_row(fixture.ctx, id)

      assert event_types(fixture.ctx, id) == ["execution.started", "execution.failed"]
      wait_until(fn -> Attempt.whereis(fixture.ctx.instance, id) == nil end)
      assert %{runners: %{busy: 0}, attempts: []} = RuntimeService.status()

      # The runner asked CYFR to attach, once, and CYFR refused it.
      TwoServices.settled!()
      assert [%{answer: %{"v" => 4, "error" => "malformed"}}] = TwoServices.calls(:attach, id)
    end
  end

  # `token` with its payload changed by `change` and MAC'd again with CYFR's
  # assign key, its payload canonical as Prima.Assignment.sign/2 writes it.
  defp resigned(token, change) do
    [payload, _mac] = String.split(token, ".")

    {:ok, bytes} =
      payload
      |> Base.url_decode64!(padding: false)
      |> Jason.decode!()
      |> change.()
      |> Prima.JCS.encode()

    mac = :crypto.mac(:hmac, :sha256, Keys.assign_key(), bytes)
    Base.url_encode64(bytes, padding: false) <> "." <> Base.url_encode64(mac, padding: false)
  end

  # A child of the root: the probe asking for a catalog tool, held there.
  defp child!(ctx, authority, root_id, attempt, opts) do
    Opus.run_child(
      authority,
      Probe.probe_ref(),
      nil,
      Probe.held_input(),
      Keyword.merge(
        [
          ctx: Sanctum.Context.enter_guest(ctx),
          attempt: attempt,
          parent_execution_id: root_id,
          root_execution_id: root_id,
          declared_needs: []
        ],
        opts
      )
    )
  end

  # Children of `root_id` are held at their catalog tool call: the test
  # receives `{:held, id, held}` for each and lets the call go with
  # `Cyfr.Test.TwoServices.release!/1`.
  defp hold_children!(root_id) do
    TwoServices.hold!(
      :tool_call,
      fn row, _call -> row != nil and row.parent_execution_id == root_id end,
      []
    )
  end

  # The runner that claimed the run's attempt, as its host calls present it.
  defp runner_of(ctx, id), do: attempt_row(ctx, id).claimed_by

  # Whether the runtime reported `runner`'s exit over the wire.
  defp reported_exit?(runner) do
    Enum.any?(
      TwoServices.calls(),
      &match?(%{callback: :runner_exited, args: %{"runner" => ^runner}}, &1)
    )
  end

  # The runner's process dies as a crashed or OOM-killed one does: killed
  # outright, with nothing written on its channel.
  defp kill_runner_process!(runner) do
    RuntimeService.signal_runner!(runner, "KILL")
    :ok
  end

  # The runner the pool handed the run to, whether or not it took it.
  defp runner_given(id),
    do: Enum.find(RuntimeService.runners(), &(&1.state == :busy and &1.execution_id == wire(id)))

  # Every runner waiting for a subtree, stopped as it stands and let go on
  # when the test ends: their ids. Every idle runner is
  # ended first: the floor's fresh runner stands only on a free uid, and
  # runners kept for other athanors may hold every one for their idle time.
  # An idle runner holds no subtree, so its end is the pool's alone. The
  # pool lists an ended runner, idle, until it hears of the end, so the
  # waiting runners are read only once it has released every one.
  defp stop_waiting_runners! do
    ended =
      for %{id: id, state: :idle} <- RuntimeService.runners() do
        RuntimeService.signal_runner!(id, "KILL")
        id
      end

    wait_until(
      fn ->
        runners = RuntimeService.runners()

        not Enum.any?(runners, &(&1.id in ended)) and
          Enum.any?(runners, &(&1.state == :fresh and is_integer(&1.pid)))
      end,
      60_000,
      "the idle runners' ends and a runner waiting for a subtree"
    )

    waiting =
      for %{id: id, pid: os_pid, state: state} <- RuntimeService.runners(),
          state in [:fresh, :idle] and is_integer(os_pid),
          do: id

    for id <- waiting do
      :ok = RuntimeService.stop_runner!(id)
      id
    end
  end

  # The bytes of the fixture's call document, which its assignment's
  # `input_digest` binds.
  defp input(fixture) do
    {:ok, bytes} = Prima.Call.encode(fixture.input)
    bytes
  end

  # The fixture's attempt keys, sealed with `key` (default the dispatch seal
  # key of the worker service the attempt is dispatched to).
  defp sealed(fixture, key \\ nil) do
    key = key || Prima.WorkerAuth.dispatch_seal_key(worker_key!(fixture.service))
    {:ok, sealed} = Prima.WorkerAuth.seal_attempt_keys(key, fixture.keys)
    sealed
  end

  defp worker_key!(worker) do
    {:ok, key} = Keys.locus_runtime_key(worker)
    key
  end

  defp row(id), do: Arca.Repo.get!(Arca.Schemas.Execution, id)

  # An authority naming the invocation reservation a root was admitted
  # with, for reading its budget.
  defp reserved_authority(ctx, root_id) do
    import Ecto.Query, only: [from: 2]

    reservation =
      Arca.Repo.one!(
        from(r in Arca.Schemas.BudgetReservation,
          where: r.athanor_id == ^ctx.athanor_id and r.root_execution_id == ^root_id
        )
      )

    %{Prima.Authority.zero() | budget: %Budget{id: reservation.id, cap: reservation.cap}}
  end

  defp attempt_row(ctx, id),
    do: Arca.ExecutionAttempts.get(Sanctum.Context.actor(ctx), row(id).current_attempt)

  defp event_types(ctx, id) do
    {:ok, rows} = Arca.ExecutionEvents.since(Sanctum.Context.actor(ctx), id, 0)
    Enum.map(rows, & &1.type)
  end

  defp charges(ctx, authority) do
    {:ok, charges} =
      Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), authority.budget.id)

    charges
  end

  # An execution or attempt id of the suite's CYFR as the worker names it.
  defp wire(id), do: Prima.Instance.Wire.encode(Arca.Test.SuiteBoot.instance(), id)
end
