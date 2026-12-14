# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)
Code.require_file("support/caller_host_helper.exs", __DIR__)

defmodule Cyfr.BudgetChargeTest do
  @moduledoc """
  Every live child of a running root, a called one included, and every
  tool call it makes holds one slot of the root's invoke budget until it
  settles. Under a cap of 2, a reagent's attempt asks over the wire as its
  runner asks (`Cyfr.Test.CallerHost`): a child takes a slot and its
  charge row, a tool call made beside it runs and gives its slot back when
  it answers, a second child fills the budget, and then a tool call and a
  third child are each refused `invoke_budget_exhausted`. The
  first child failing gives its slot back, so the third is admitted after
  all, and once every child closes the budget holds nothing.

  The slot is guarded from the instant it is taken: a holder killed
  before anything else ran gives it back.

  A root is not a child. A tincture's dependency runs as the root
  execution (`Opus.run_root_edge/5`), so its run holds no slot of its own
  budget: under a budget of 2 it holds two children at once and settles
  leaving them theirs, and under a budget of 1, the least a manifest
  declares, it holds its first child and its second is refused. The
  dependency is run by a scripted worker, and the test admits its
  children as that runner does.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Cyfr.Test.{AttemptFixtures, CallerHost, HostCaller, ScriptedWorker}
  alias Cyfr.Test.NestedExecution, as: Probe
  alias Prima.Authority.Budget
  alias Prima.Authority.Transition

  @moduletag timeout: 120_000
  @moduletag :capture_log

  @probe_node "r:local.nested-probe"
  @cap 2

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "budget_charge_#{System.unique_integer([:positive])}")

    # The restore is registered before the change, so a test killed at its
    # timeout leaves the setting as it found it.
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    on_exit(fn -> File.rm_rf!(test_path) end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    ctx = Sanctum.TestContext.local(:api)
    :ok = Probe.publish_probe!(ctx)
    {:ok, %{authority: authority}} = Opus.Admission.root(ctx, @probe_node)
    authority = %{authority | budget: Budget.new(@cap)}

    parent =
      CallerHost.attached!(ctx: ctx, authority: authority, entry_ref: Probe.probe_ref())

    {:ok, ctx: ctx, authority: authority, parent: parent}
  end

  test "a child and a tool call each hold a slot until they settle",
       %{ctx: ctx, authority: authority, parent: parent} do
    exhausted = "Invocation denied: " <> Transition.deny_message(:invoke_budget_exhausted)

    first = admit!(parent, 1)
    assert in_flight(authority) == 1
    assert charged(ctx, authority) == 1

    # A tool call beside it takes the second slot while it runs and gives
    # it back when it answers.
    assert {:ok, _found} = search(parent)
    wait_until(fn -> in_flight(authority) == 1 end)
    assert charged(ctx, authority) == 1

    second = admit!(parent, 2)
    assert in_flight(authority) == @cap
    assert charged(ctx, authority) == @cap

    # The budget is full: a tool call and a third child are refused.
    assert {:error, "guest_error", %{"message" => tool_refusal}} = search(parent)
    assert tool_refusal =~ Transition.deny_message(:invoke_budget_exhausted)

    assert {:error, "guest_error", %{"type" => "resource_limit", "message" => ^exhausted}} =
             CallerHost.admit_child(parent, Probe.probe_ref(), call(3))

    assert in_flight(authority) == @cap
    assert charged(ctx, authority) == @cap

    # The first child fails, and its slot comes back.
    outcome = AttemptFixtures.outcome(first, "failed", %{"error" => "stop", "abandoned" => false})
    assert {:ok, _message} = CallerHost.call(first, :fail, %{"outcome" => outcome})
    assert %{status: "failed"} = Arca.Repo.get!(Arca.Schemas.Execution, first.execution_id)
    wait_until(fn -> in_flight(authority) == 1 and charged(ctx, authority) == 1 end)

    third = admit!(parent, 3)
    assert in_flight(authority) == @cap

    for child <- [second, third] do
      outcome = AttemptFixtures.outcome(child, "completed", %{"output" => %{"echoed" => true}})
      assert {:ok, _recorded} = CallerHost.call(child, :complete, %{"outcome" => outcome})
    end

    wait_until(fn -> in_flight(authority) == 0 and charged(ctx, authority) == 0 end)

    assert {:ok, []} =
             Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), authority.budget.id)
  end

  test "a holder that dies once its child's slot is taken gives the slot back",
       %{ctx: ctx, authority: authority} do
    test = self()

    # The step takes the slot; nothing after it has run when its holder
    # dies, so only the slot's guard can give it back.
    {holder, ref} =
      spawn_monitor(fn ->
        send(
          test,
          {:stepped,
           Opus.Admission.step_invoke(authority, Probe.probe_ref(), nil,
             ctx: Sanctum.Context.enter_guest(ctx),
             charge: %{id: Prima.UUID7.generate_id("chg")}
           )}
        )

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:stepped, {:ok, _decision}}, 10_000
    assert in_flight(authority) == 1

    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^ref, :process, ^holder, :killed}
    wait_until(fn -> in_flight(authority) == 0 end)
  end

  describe "a root edge's run" do
    test "under a budget of 2, its dependency holds two children, and its end settles them " <>
           "with their slots",
         %{ctx: ctx} do
      {run, budget, task} = run_root_edge!(ctx, 2)

      children = for n <- 1..2, do: admit!(run, n)
      assert in_flight(budget) == 2
      assert charged(ctx, budget) == 2

      assert {:error, "guest_error", %{"type" => "resource_limit", "message" => message}} =
               CallerHost.admit_child(run, Probe.probe_ref(), call(3))

      assert message == "Invocation denied: " <> deny()

      # The root completes while its children are outstanding: its end
      # settles them, their rows, charges and slots with them, and their own
      # closes after it are answered ended: the root's end ended their rows
      # under their runner's claim.
      assert {:ok, _result} = finish!(run, task)
      wait_until(fn -> in_flight(budget) == 0 and charged(ctx, budget) == 0 end)

      for child <- children do
        assert %{status: "failed", error_message: "Parent execution ended"} =
                 Arca.Repo.get!(Arca.Schemas.Execution, child.execution_id)

        outcome = AttemptFixtures.outcome(child, "completed", %{"output" => %{"echoed" => true}})

        assert {:error, "ended", _fields} =
                 CallerHost.call(child, :complete, %{"outcome" => outcome})
      end

      assert in_flight(budget) == 0 and charged(ctx, budget) == 0
    end

    test "under a budget of 1, its dependency starts and holds its first child, and its " <>
           "second is refused",
         %{ctx: ctx} do
      {run, budget, task} = run_root_edge!(ctx, 1)
      assert in_flight(budget) == 0

      _first = admit!(run, 1)
      assert in_flight(budget) == 1

      assert {:error, "guest_error", %{"type" => "resource_limit", "message" => message}} =
               CallerHost.admit_child(run, Probe.probe_ref(), call(2))

      assert message == "Invocation denied: " <> deny()
      assert charged(ctx, budget) == 1
      assert {:ok, _result} = finish!(run, task)
      wait_until(fn -> in_flight(budget) == 0 and charged(ctx, budget) == 0 end)
    end
  end

  test "a step's decision names the slot it took: a child's did, a root edge's did not",
       %{ctx: ctx, authority: authority} do
    assert {:ok, %{slot: slot}} =
             Opus.Admission.step_invoke(authority, Probe.probe_ref(), nil,
               ctx: Sanctum.Context.enter_guest(ctx),
               charge: %{id: Prima.UUID7.generate_id("chg")}
             )

    assert in_flight(authority) == 1
    assert is_binary(slot)
    :ok = Sanctum.Authority.release_invoke(ctx.instance, authority.budget.id, slot)

    node = page!(2)

    assert {:ok, %{decision: %{slot: nil, authority: edge}}} =
             Opus.Admission.root_edge(ctx, node, Probe.probe_ref())

    assert in_flight(edge) == 0
  end

  test "a root edge whose dependency is not installed is refused and releases nothing",
       %{ctx: ctx, authority: authority} do
    test = self()
    missing = "r:local.budget-missing"
    node = page!(2, [missing])
    budget = Budget.new(2)

    # Another holder keeps a slot of a budget of its own: the root edge
    # runs under a budget it was minted with, and holds no slot of it.
    holder =
      spawn(fn ->
        :ok =
          Sanctum.Authority.guarded_acquire_invoke(
            ctx.instance,
            %{authority | budget: budget},
            "chg_other"
          )

        send(test, :held)

        receive do
          :never -> :ok
        end
      end)

    assert_receive :held

    assert {:error, {:not_found, {:entry, ^missing}}} =
             Opus.run_root_edge(ctx, node, "#{missing}:0.1.0", Probe.echo(), [])

    assert in_flight(budget) == 1

    Process.exit(holder, :kill)
    wait_until(fn -> in_flight(budget) == 0 end)
  end

  # A page whose manifest gives its root a budget of `cap`, and its
  # dependency, the nested probe, run through the page's route
  # (`Opus.run_root_edge/5`) by a scripted worker that holds it once it
  # attached. Answers the dependency's attempt as its runner holds it, the
  # root's budget as its reservation names it, and the run's task.
  defp run_root_edge!(ctx, cap) do
    node = page!(cap)

    start_supervised!(
      {ScriptedWorker,
       ref: [Probe.probe_ref()], script: [{:hold, self()}, {:output, %{"done" => true}}]}
    )

    task =
      Task.async(fn ->
        Opus.run_root_edge(ctx, node, Probe.probe_ref(), Probe.echo(), [])
      end)

    assert_receive {:scripted_probe, player, root_id}, 30_000
    Process.put({:player, root_id}, player)

    reservation =
      Arca.Repo.get_by!(Arca.Schemas.BudgetReservation, root_execution_id: root_id)

    assert reservation.cap == cap

    {CallerHost.current!(ctx.athanor_id, root_id), %Budget{id: reservation.id, cap: cap}, task}
  end

  # A published page whose manifest gives its root a budget of `cap`, with
  # `dependencies` its static dependencies, each an invoke it declares.
  # Answers its reference.
  defp page!(cap, dependencies \\ [@probe_node]) do
    name = "budget-page-#{System.unique_integer([:positive])}"

    manifest = %{
      "name" => name,
      "version" => "0.1.0",
      "caps" => %{"limits" => %{"max_concurrent_tasks" => cap}},
      "dependencies" => %{"static" => dependencies}
    }

    {:ok, _page} =
      Compendium.Registry.publish_bytes(
        Sanctum.TestContext.local(),
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: name,
          version: "0.1.0",
          description: "A page with a budget",
          manifest: Jason.encode!(manifest)
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    "r:local.#{name}"
  end

  # The held dependency let go: it answers, and the root settles.
  defp finish!(run, task) do
    send(Process.get({:player, run.execution_id}), :continue)
    Task.await(task, 30_000)
  end

  defp deny, do: Transition.deny_message(:invoke_budget_exhausted)

  # A child of the parent, admitted, as the runner it is handed to holds it.
  defp admit!(parent, n) do
    assert {:ok, admitted} = CallerHost.admit_child(parent, Probe.probe_ref(), call(n))
    HostCaller.child(parent, admitted)
  end

  # The child's call: the probe's echo of `n`.
  defp call(n), do: Probe.echo(%{"n" => n})

  defp search(parent),
    do: CallerHost.tool_call(parent, "entry", "search", %{"query" => "probe"})

  defp in_flight(held), do: Sanctum.TestContext.invoke_budget(held).in_flight

  defp charged(ctx, held),
    do: Arca.BudgetReservations.lookup(Sanctum.Context.actor(ctx), budget(held).id).charged

  defp budget(%Prima.Authority{budget: budget}), do: budget
  defp budget(%Budget{} = budget), do: budget
end
