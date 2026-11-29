# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)
Code.require_file("support/formula_host_helper.exs", __DIR__)

defmodule Cyfr.BudgetChargeTest do
  @moduledoc """
  Every live child of a running root, a called one included, and every
  tool call it makes holds one slot of the root's invoke budget until it
  settles. Under a cap of 2, a formula's attempt asks over the wire as its
  runner asks (`Cyfr.Test.FormulaHost`): a called child takes a slot and
  its charge row, a tool call made beside it runs and gives its slot back
  when it answers, a second called child fills the budget, and then a tool
  call and a third child are each refused `invoke_budget_exhausted`. The
  first child failing gives its slot back, so the third is admitted after
  all, and once every child closes the budget holds nothing.

  A root is not a child. A tincture's dependency runs as the root
  execution (`Opus.Admission.root_edge/4`), so its run holds no slot of
  its own budget: under a budget of 2 it holds two children at once, and
  under a budget of 0 it is admitted and its first child is refused. Its
  run is the attempt a runner holds under the root edge's authority.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Cyfr.Test.{AttemptFixtures, FormulaHost, HostCaller}
  alias Locus.Runtime.Test.NestedExecution, as: Probe
  alias Prima.Authority.Budget
  alias Prima.Authority.Transition
  alias Sanctum.Consent.Bootstrap
  alias Sanctum.Test.ConsentFixtures

  @moduletag timeout: 120_000
  @moduletag :capture_log

  @probe_node "formula:local.nested-probe"
  @cap 2

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "budget_charge_#{System.unique_integer([:positive])}")

    # The restore is registered before the change, so a test killed at its
    # timeout leaves the setting as it found it.
    Prima.Test.Env.put_app_env(:arca, :base_path, test_path)
    on_exit(fn -> File.rm_rf!(test_path) end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    ctx = Sanctum.TestContext.local(:api)
    :ok = Probe.publish_probe!(ctx)
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert @probe_node in minted

    {:ok, authority} = Opus.authority_for(ctx, :default, @probe_node)
    authority = %{authority | budget: Budget.new(@cap)}

    formula =
      FormulaHost.attached!(ctx: ctx, authority: authority, component_ref: Probe.probe_ref())

    {:ok, ctx: ctx, authority: authority, formula: formula}
  end

  test "a called child and a tool call each hold a slot until they settle",
       %{ctx: ctx, authority: authority, formula: formula} do
    exhausted = "Invocation denied: " <> Transition.deny_message(:invoke_budget_exhausted)

    first = admit!(formula, 1)
    assert in_flight(authority) == 1
    assert charged(ctx, authority) == 1

    # A tool call beside it takes the second slot while it runs and gives
    # it back when it answers.
    assert {:ok, _found} = search(formula)
    wait_until(fn -> in_flight(authority) == 1 end)
    assert charged(ctx, authority) == 1

    second = admit!(formula, 2)
    assert in_flight(authority) == @cap
    assert charged(ctx, authority) == @cap

    # The budget is full: a tool call and a third child are refused.
    assert {:error, "guest_error", %{"message" => tool_refusal}} = search(formula)
    assert tool_refusal =~ Transition.deny_message(:invoke_budget_exhausted)

    assert {:error, "guest_error", %{"type" => "resource_limit", "message" => ^exhausted}} =
             FormulaHost.admit_child(formula, Probe.probe_ref(), "call", input(3))

    assert in_flight(authority) == @cap
    assert charged(ctx, authority) == @cap

    # The first child fails, and its slot comes back.
    outcome = AttemptFixtures.outcome(first, "failed", %{"error" => "stop", "abandoned" => false})
    assert {:ok, _message} = FormulaHost.call(first, :fail, %{"outcome" => outcome})
    assert %{status: "failed"} = Arca.Repo.get!(Arca.Schemas.Execution, first.execution_id)
    wait_until(fn -> in_flight(authority) == 1 and charged(ctx, authority) == 1 end)

    third = admit!(formula, 3)
    assert in_flight(authority) == @cap

    for child <- [second, third] do
      outcome = AttemptFixtures.outcome(child, "completed", %{"output" => %{"echoed" => true}})
      assert {:ok, _recorded} = FormulaHost.call(child, :complete, %{"outcome" => outcome})
    end

    wait_until(fn -> in_flight(authority) == 0 and charged(ctx, authority) == 0 end)

    assert {:ok, []} =
             Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), authority.budget.id)
  end

  describe "a root edge" do
    test "under a budget of 2, its run holds two children at once", %{ctx: ctx} do
      {run, authority} = root_edge_run!(ctx, 2)

      children = for n <- 1..2, do: admit!(run, n)
      assert in_flight(authority) == 2
      assert charged(ctx, authority) == 2

      assert {:error, "guest_error", %{"type" => "resource_limit", "message" => message}} =
               FormulaHost.admit_child(run, Probe.probe_ref(), "call", input(3))

      assert message == "Invocation denied: " <> deny()

      for child <- children do
        outcome = AttemptFixtures.outcome(child, "completed", %{"output" => %{"echoed" => true}})
        assert {:ok, _recorded} = FormulaHost.call(child, :complete, %{"outcome" => outcome})
      end

      wait_until(fn -> in_flight(authority) == 0 and charged(ctx, authority) == 0 end)
    end

    test "under a budget of 0, it is admitted and its first child is refused", %{ctx: ctx} do
      {run, authority} = root_edge_run!(ctx, 0)
      assert in_flight(authority) == 0

      assert {:error, "guest_error", %{"type" => "resource_limit", "message" => message}} =
               FormulaHost.admit_child(run, Probe.probe_ref(), "call", input(1))

      assert message == "Invocation denied: " <> deny()
      assert charged(ctx, authority) == 0
    end
  end

  # A page whose consent gives its root a budget of `cap`, and the run of
  # its dependency, the nested probe, as the runner that runs it holds it:
  # the attempt of the root execution, under the root edge's authority and
  # holding its reservation.
  defp root_edge_run!(ctx, cap) do
    name = "budget-page-#{System.unique_integer([:positive])}"
    node = "reagent:local.#{name}"

    {:ok, page} =
      Compendium.Registry.publish_bytes(
        Sanctum.TestContext.local(),
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: name, version: "0.1.0", type: "reagent", description: "A page with a budget"}
      )

    limits = %{
      "timeout" => "1m",
      "max_memory_bytes" => 67_108_864,
      "max_request_size" => 1_048_576,
      "max_response_size" => 5_242_880,
      "rate_limit" => %{"requests" => 100, "window" => "1m"},
      "max_concurrent_tasks" => cap,
      "batch_timeout" => "1m"
    }

    policy =
      Jason.encode!(%{
        "canonical" => "jcs-1",
        "nodes" => %{node => %{"limits" => limits, "edges" => %{"@ingress" => %{}}}}
      })

    :ok =
      ConsentFixtures.seed_head!(
        ctx,
        %{id: "prof-#{name}", kind: :owner, source_ref: node, label: "default", status: :active},
        %{
          id: "consent-#{name}",
          revision: 1,
          scope: :versionless,
          pinned_version: "",
          invoke_mode: :open_inert,
          shape_digest: "sha256:shape-#{name}",
          commit_digest: "sha256:commit-#{name}",
          resolved_policy: policy,
          activation: %{node => page.release_digest},
          vault_refs: []
        }
      )

    assert {:ok, %{decision: %{authority: authority}}} =
             Opus.Admission.root_edge(ctx, node, Probe.probe_ref(), route: :protected)

    assert authority.budget.cap == cap

    run =
      FormulaHost.attached!(ctx: ctx, authority: authority, component_ref: Probe.probe_ref())

    {run, authority}
  end

  defp deny, do: Transition.deny_message(:invoke_budget_exhausted)

  # A child of the formula made with `call`, admitted, as the runner it is
  # handed to holds it.
  defp admit!(formula, n) do
    assert {:ok, admitted} =
             FormulaHost.admit_child(formula, Probe.probe_ref(), "call", input(n))

    HostCaller.child(formula, admitted)
  end

  defp input(n), do: %{"input" => %{"op" => "echo", "n" => n}}

  defp search(formula),
    do: FormulaHost.tool_call(formula, "component", "search", %{"query" => "probe"}, "call")

  defp in_flight(authority), do: Sanctum.TestContext.invoke_budget(authority).in_flight

  defp charged(ctx, authority),
    do: Arca.BudgetReservations.lookup(Sanctum.Context.actor(ctx), authority.budget.id).charged
end
