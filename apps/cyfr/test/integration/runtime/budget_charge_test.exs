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
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Cyfr.Test.{AttemptFixtures, FormulaHost, HostCaller}
  alias Locus.Runtime.Test.NestedExecution, as: Probe
  alias Prima.Authority.Budget
  alias Prima.Authority.Transition
  alias Sanctum.Consent.Bootstrap

  @moduletag timeout: 120_000
  @moduletag :capture_log

  @probe_node "formula:local.nested-probe"
  @cap 2

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "budget_charge_#{System.unique_integer([:positive])}")

    previous = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    on_exit(fn ->
      File.rm_rf!(test_path)

      if previous,
        do: Application.put_env(:arca, :base_path, previous),
        else: Application.delete_env(:arca, :base_path)
    end)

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
