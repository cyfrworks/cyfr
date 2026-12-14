# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.FeasibleAnswersTest do
  @moduledoc """
  The runs', feeds', programs' and connections' declarations say what
  each handler can answer, and each entry's examples are answers its
  handler can give (`Prima.Operation.example_answer/3`): a reader handed
  one meets nothing a running CYFR never sends.
  """

  use ExUnit.Case, async: false

  alias Opus.Programs.Operations
  alias Prima.Operation

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  defp operation(name),
    do: Enum.find(Mix.Tasks.Ops.Gen.Cli.all_operations(), &("#{&1.tool}.#{&1.action}" == name))

  defp least(name, entry), do: Operation.example_answer(operation(name), entry, :least)
  defp full(name, entry), do: Operation.example_answer(operation(name), entry, :full)

  defp refused(name, entry, answer),
    do: assert(Operation.answer_error(operation(name), entry, answer), "#{name} #{entry} took it")

  describe "a program's get" do
    test "answers a saved program whose stored hosts do not read, their text as stored",
         %{ctx: ctx} do
      {:ok, _} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "broken",
          talk: "terminal",
          command: "hello",
          hosts: "not a list"
        })

      answer = Operations.handle("programs", ctx, %{"action" => "get", "name" => "broken"})
      Prima.Test.Answers.assert_answer(Operations, "programs", "get", "program", answer)
      assert {:ok, %{config: %{"hosts" => "not a list"}}} = answer
    end

    test "always carries the settings every stored row has", %{ctx: ctx} do
      {:ok, _} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "good",
          talk: "terminal",
          command: "hello"
        })

      {:ok, got} = Operations.handle("programs", ctx, %{"action" => "get", "name" => "good"})

      for key <- ~w(talk home env timeout_ms),
          do: refused("programs.get", "program", %{got | config: Map.delete(got.config, key)})
    end
  end

  test "a sign-in's way and a brain's account are the brain wire's" do
    sign_in = least("programs.sign_in", "sign_in")
    assert sign_in.way in Opus.Brain.Wire.ways()
    refused("programs.sign_in", "sign_in", %{sign_in | way: "invalid"})

    %{programs: [row]} = listed = full("programs.list", "programs")
    assert row.account in Opus.Brain.Wire.accounts()
    refused("programs.list", "programs", %{listed | programs: [%{row | account: "invalid"}]})

    assert least("programs.sign_in_code", "signed_in").account == :signed_in
  end

  test "a run answers completed under the policy CYFR built" do
    for {name, entry} <- [{"execution.run", "run"}, {"feed.press", "run"}] do
      answer = least(name, entry)
      assert answer.status == "completed"
      refused(name, entry, %{answer | status: "failed"})
    end

    run = least("execution.run", "run")
    refused("execution.run", "run", %{run | policy_applied: "not a policy"})

    refused("execution.run", "run", %{
      run
      | policy_applied: Map.delete(run.policy_applied, :timeout)
    })
  end

  test "an empty turn lists nothing, and unread slots count nothing" do
    assert %{executions: [], count: 0} = full("execution.list", "turn_empty")

    for entry <- ~w(slots_unread instance_unread) do
      answer = full("execution.status", entry)
      assert {answer.active, answer.max, answer.error} == {0, 0, "unavailable"}
    end

    assert %{holders: [], keys: %{}} = full("execution.status", "instance_unread")

    for entry <- ~w(slots instance slots_unread instance_unread) do
      assert least("execution.status", entry).queued_by_class |> Map.keys() |> Enum.sort() ==
               [:background, :child, :root]
    end
  end

  test "a cancel, a feed's removal and a retry answer what they did" do
    assert least("execution.cancel", "cancelled").cancelled
    assert least("feed.remove", "receipt").removed
    assert least("execution.retry", "accepted").status == "accepted"
  end

  test "a written program answers its branch: only an mcp program connects or fails" do
    for name <- ~w(programs.create programs.update programs.restart) do
      assert %{talk: "terminal", status: "ready"} = least(name, "ready")
      assert %{talk: "mcp", status: "ready"} = least(name, "connected")
      assert %{talk: "mcp", status: "error"} = least(name, "failed")
    end

    assert least("programs.update", "disabled").status == "disabled"
    assert least("programs.test", "checked").status == "ready"

    for name <- ~w(connections.create connections.update) do
      assert least(name, "connected").status == "ready"
      assert least(name, "failed").status == "error"
    end
  end

  test "an enable turns on and ends nothing; a disable turns off" do
    for entry <- ~w(unchanged changed) do
      assert %{enabled: true, action: "enabled"} = least("programs.enable", entry)
      assert %{enabled: false, action: "disabled"} = full("programs.disable", entry)
    end

    assert %{changed: true, ended: [], unconfirmed: []} = full("programs.enable", "changed")
    refute full("programs.enable", "unchanged").changed
    assert %{enabled: true, action: "enabled"} = least("connections.enable", "toggled")
    assert %{enabled: false, action: "disabled"} = full("connections.disable", "toggled")
  end

  test "a refresh by name names the one refreshed" do
    for tool <- ~w(programs connections),
        do: assert([_] = least("#{tool}.refresh", "one").refreshed)
  end

  # The reset's receipt (`described_reset_home/3`) reads only what the
  # reset's least answer carries.
  test "a reset's receipt reads its least answer", %{ctx: ctx} do
    reset = least("programs.reset_home", "reset")
    folder = reset.emptied

    assert {:ok, %{details: %{"emptied" => ^folder}, kept: %{emptied: ^folder}}} =
             Operations.described_reset_home(ctx, %{}, reset)
  end
end
