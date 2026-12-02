# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.AttemptRecoveryTest do
  @moduledoc """
  A runner that died mid-execution leaves an attempt whose lease lapses:
  the sweeper retires it and fails the row, its late result is refused by
  the fence, and a successor opens with the next fence and the pointer.

  The lease is written and read on the cell's clock, never the sweeping
  member's: two members could disagree about whether it has run out, and
  the disagreement would let both take the attempt over.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ExecutionAttempts
  alias Opus.Record

  @ref "r:local.test:1.0.0"
  @call %{"function" => "api#run", "args" => %{"x" => 1}}

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Sanctum.TestContext.athanor!()
    {:ok, ctx: Sanctum.TestContext.local(:api)}
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  test "a lapsed attempt under a foreign runner is swept, refused, and succeeded", %{ctx: ctx} do
    record = Record.new(ctx, @ref, @call, function: "api#run")
    :ok = Record.write_started(ctx, record)

    {1, _} =
      Arca.Repo.update_all(
        from(a in Arca.Schemas.ExecutionAttempt, where: a.attempt == ^record.attempt),
        set: [
          boot_id: "boot-that-died",
          lease_until: DateTime.add(DateTime.utc_now(), -5, :second)
        ]
      )

    :ok = Opus.Sweeper.sweep()

    assert %{state: "lapsed", outcome: "uncertain"} =
             ExecutionAttempts.get(Sanctum.Context.actor(ctx), record.attempt)

    assert %{status: "failed"} = Arca.Repo.get!(Arca.Schemas.Execution, record.id)

    # The dead runner's result arrives late and is refused by the fence.
    assert {:error, :not_running} =
             Record.write_completed(Record.complete(record, %{"late" => true}),
               retention_class: "api"
             )

    assert %{status: "failed", output: nil} = Arca.Repo.get!(Arca.Schemas.Execution, record.id)

    {:ok, %{attempt: successor}} =
      ExecutionAttempts.takeover(Sanctum.Context.actor(ctx), record.id,
        boot_id: Arca.Test.SuiteBoot.activation(),
        lease_until: Record.lease_until(instance()),
        grant: :stored,
        verify: &Sanctum.ExecutionStanding.verify(instance(), &1)
      )

    assert successor.fence == 2
    assert Arca.Repo.get!(Arca.Schemas.Execution, record.id).current_attempt == successor.attempt
    assert :lost = Record.renew_lease(instance(), record.id, record.attempt)
    assert {:ok, _} = Record.renew_lease(instance(), record.id, successor.attempt)
  end

  test "an attempt's lease is written and read on the cell's clock, never the member's", %{
    ctx: ctx
  } do
    record = Record.new(ctx, @ref, @call, function: "api#run")
    :ok = Record.write_started(ctx, record)

    # The lease a member writes is `lease_seconds` past the CELL's clock.
    # A member reading its own would fold its drift from the database into
    # every lease it issued, and a member whose clock runs slow would go on
    # believing it held a row that had already become takeable.
    now = Arca.ServerMetaStorage.now!()
    until = ExecutionAttempts.lease_until(instance())

    assert_in_delta DateTime.diff(until, now, :millisecond),
                    ExecutionAttempts.lease_seconds() * 1000,
                    2_000

    # A lease that stands on the cell's clock is not takeable...
    assert ExecutionAttempts.list_stale(instance(), Arca.ServerMetaStorage.now!())
           |> Enum.find(&(&1.attempt == record.attempt)) == nil

    assert Arca.Execution.list_stale_running(instance(), Arca.ServerMetaStorage.now!())
           |> Enum.find(&(&1.id == record.id)) == nil

    assert :ok = Opus.Sweeper.sweep()
    assert %{status: "running"} = Arca.Repo.get!(Arca.Schemas.Execution, record.id)

    # ...and a member whose own clock ran fast would find it takeable,
    # which is the disagreement the cell's clock exists to prevent: the
    # same scan, an instant past the lease, lists live work.
    skewed = DateTime.add(now, ExecutionAttempts.lease_seconds() + 60, :second)

    assert %{attempt: _} =
             Enum.find(
               ExecutionAttempts.list_stale(instance(), skewed),
               &(&1.attempt == record.attempt)
             )

    # A lease that has run out on the cell's clock is takeable.
    {1, _} =
      Arca.Repo.update_all(
        from(a in Arca.Schemas.ExecutionAttempt, where: a.attempt == ^record.attempt),
        set: [lease_until: DateTime.add(Arca.ServerMetaStorage.now!(), -1, :second)]
      )

    assert %{attempt: _} =
             Enum.find(
               ExecutionAttempts.list_stale(instance(), Arca.ServerMetaStorage.now!()),
               &(&1.attempt == record.attempt)
             )

    assert :ok = Opus.Sweeper.sweep()
    assert %{status: "failed"} = Arca.Repo.get!(Arca.Schemas.Execution, record.id)
  end

  test "the sweep tick of a boot that does not own the control plane marks nothing", %{ctx: ctx} do
    record = Record.new(ctx, @ref, @call, function: "api#run")
    :ok = Record.write_started(ctx, record)

    {1, _} =
      Arca.Repo.update_all(
        from(a in Arca.Schemas.ExecutionAttempt, where: a.attempt == ^record.attempt),
        set: [
          boot_id: "boot-that-died",
          lease_until: DateTime.add(DateTime.utc_now(), -5, :second)
        ]
      )

    :ok = Cyfr.Test.Lease.keep!()
    Arca.ControlPlane.record(instance(), :lost)

    assert {:noreply, %{}} = Opus.Sweeper.handle_info(:sweep, %{})
    assert %{status: "running"} = Arca.Repo.get!(Arca.Schemas.Execution, record.id)

    Arca.ControlPlane.record(instance(), :unclaimed)
    assert {:noreply, %{}} = Opus.Sweeper.handle_info(:sweep, %{})
    assert %{status: "failed"} = Arca.Repo.get!(Arca.Schemas.Execution, record.id)
  end

  test "a reopening not yet declared open lapses nothing, by its sweep tick or a lapse asked directly",
       %{ctx: ctx} do
    record = Record.new(ctx, @ref, @call, function: "api#run")
    :ok = Record.write_started(ctx, record)

    {1, _} =
      Arca.Repo.update_all(
        from(a in Arca.Schemas.ExecutionAttempt, where: a.attempt == ^record.attempt),
        set: [
          boot_id: "boot-that-died",
          lease_until: DateTime.add(DateTime.utc_now(), -5, :second)
        ]
      )

    [stale] =
      Enum.filter(
        Arca.Execution.list_stale_running(instance(), Arca.ServerMetaStorage.now!()),
        &(&1.attempt == record.attempt)
      )

    _open = Cyfr.Test.Lease.held_undeclared!()
    assert Arca.ControlPlane.held?(instance())

    assert {:noreply, %{}} = Opus.Sweeper.handle_info(:sweep, %{})
    refute Opus.Lapse.lapse(instance(), stale)
    assert %{status: "running"} = Arca.Repo.get!(Arca.Schemas.Execution, record.id)
  end

  test "a completion closes the attempt with the row, and a cancel from a read-back record closes the current one",
       %{ctx: ctx} do
    record = Record.new(ctx, @ref, @call, function: "api#run")
    :ok = Record.write_started(ctx, record)

    assert {:ok, _read_threads} =
             Record.write_completed(Record.complete(record, %{"ok" => true}),
               retention_class: "api"
             )

    assert %{state: "completed", outcome: "ok"} =
             ExecutionAttempts.get(Sanctum.Context.actor(ctx), record.attempt)

    other = Record.new(ctx, @ref, @call, function: "api#run")
    :ok = Record.write_started(ctx, other)
    {:ok, read_back} = Record.get(ctx, other.id)
    assert read_back.attempt == other.attempt
    assert {:ok, %{status: :cancelled}} = Record.cancel(ctx, other.id)

    assert %{state: "cancelled", outcome: "cancelled"} =
             ExecutionAttempts.get(Sanctum.Context.actor(ctx), other.attempt)

    assert {:error, :not_cancellable} = Record.cancel(ctx, other.id)
  end
end
