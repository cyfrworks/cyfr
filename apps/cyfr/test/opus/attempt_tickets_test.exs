# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.AttemptTicketsTest do
  @moduledoc """
  A run's attempt (`Opus.Attempt`) is work of its CYFR's opening: it holds
  a ticket of that opening's gate (`Cyfr.Instances.Gate`) for its whole
  life and gives it back however it ends, and a closing opening admits
  no run, writing nothing, and opens no attempt. With A and B open in one
  BEAM holding identical local ids (`Cyfr.Test.Instances`), B is the one
  closed: it is this module's own, and A's attempts open meanwhile.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Cyfr.Instances.Gate
  alias Cyfr.Test.{AttemptFixtures, Instances}
  alias Opus.Attempt

  setup_all do
    {:ok, b: Instances.open_b!()}
  end

  setup %{b: b} = tags do
    Arca.Cache.init()
    _owners = Instances.checkout!(tags)
    a = Sanctum.TestContext.local(:api)
    Cyfr.Test.Lease.keep!(a.instance)
    Cyfr.Test.Lease.keep!(b)

    on_exit(fn -> Gate.reopen(b) end)
    assert {:ok, _out} = Gate.begin_close(b)

    {:ok, a: a, b: %{a | instance: b}}
  end

  defp executions(instance),
    do:
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.aggregate(Arca.Schemas.Execution, :count)
      end)

  # Whether `pid` holds a ticket of `instance`'s gate: the gate monitors
  # each holder.
  defp holds_ticket?(instance, pid) do
    {:ok, gate, _state} = Cyfr.Instances.Registry.lookup({:gate, instance.id})
    {:monitored_by, by} = Process.info(pid, :monitored_by)
    gate in by
  end

  test "a closing opening admits no run: :closing, and nothing is written", %{b: b} do
    before = executions(b.instance)

    assert {:error, :closing} =
             Opus.Admission.admit(
               b,
               "r:local.attempt-tickets:0.1.0",
               %{"function" => "api#run", "args" => %{}},
               authority: Prima.Authority.zero()
             )

    assert executions(b.instance) == before
  end

  test "a closing opening opens no attempt: :closing, and none is registered", %{b: b} do
    id = "exe_attempt_tickets_#{System.unique_integer([:positive])}"

    assert {:error, :closing} = Attempt.open(execution_id: id, ctx: b)
    assert Attempt.whereis(b.instance, id) == nil
  end

  test "A's attempt opens while B closes and holds a ticket of A's opening for its life, given back when it is refused or killed",
       %{a: a} do
    base = Gate.tickets(a.instance)

    refused = AttemptFixtures.attached!(ctx: a, attach: false)
    assert holds_ticket?(a.instance, refused.pid)
    ref = Process.monitor(refused.pid)
    _closed = Attempt.refuse(refused.pid, "the test refuses it")
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000

    killed = AttemptFixtures.attached!(ctx: a, attach: false)
    assert holds_ticket?(a.instance, killed.pid)
    Process.exit(killed.pid, :kill)

    wait_until(fn -> Gate.tickets(a.instance) <= base end, 5_000, "the attempts' tickets")
  end
end
