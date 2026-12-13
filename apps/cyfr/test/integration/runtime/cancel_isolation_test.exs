# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.CancelIsolationTest do
  @moduledoc """
  A cancel decides by the tenant's record first: a foreign tenant's cancel
  is refused before anything of the run is stopped, and the owning
  tenant's ends the row and stops what runs it.
  """

  use ExUnit.Case, async: false

  alias Arca.Execution
  alias Arca.Test.Writers

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  describe "cancel/2 tenant isolation" do
    test "a foreign tenant cannot cancel another tenant's running execution" do
      exec_id = "exec_cancel_xtenant_#{System.unique_integer([:positive])}"

      {:ok, _} =
        Writers.record_start(%{
          id: exec_id,
          reference: "r:local.test:1.0.0",
          user_id: "user_b",
          athanor_id: "ath_b",
          started_at: DateTime.utc_now(),
          status: "running",
          function: "api#run"
        })

      # A live process registered under the id, as if the execution were running.
      target = register_fake_execution(exec_id)

      foreign_ctx =
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: "user_a",
          permissions: [:storage_read, :execute],
          athanor_id: "ath_a",
          scope: :athanor,
          auth_method: :api_key,
          namespace: "ns_a",
          authenticated: true,
          via: :screen
        )

      assert {:error, :not_found} = Opus.Dispatch.cancel(foreign_ctx, exec_id)

      # The destructive kill must NOT happen before the tenant check.
      assert Process.alive?(target)

      # The execution's own record is left running and untouched.
      platform_ctx =
        Sanctum.TestContext.platform(
          user_id: "user_b",
          permissions: [:storage_read],
          auth_method: :session,
          namespace: "ns_b"
        )

      assert Execution.get_tenant(Sanctum.Context.actor(platform_ctx), exec_id).status ==
               "running"

      Process.exit(target, :kill)
    end

    test "the owning tenant can cancel its running execution" do
      exec_id = "exec_cancel_owner_#{System.unique_integer([:positive])}"

      {:ok, _} =
        Writers.record_start(%{
          id: exec_id,
          reference: "r:local.test:1.0.0",
          user_id: "user_b",
          athanor_id: "ath_b",
          started_at: DateTime.utc_now(),
          status: "running",
          function: "api#run"
        })

      target = register_fake_execution(exec_id)
      ref = Process.monitor(target)

      owner_ctx =
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: "user_b",
          permissions: [:storage_read, :execute],
          athanor_id: "ath_b",
          scope: :athanor,
          auth_method: :api_key,
          namespace: "ns_b",
          authenticated: true,
          via: :screen
        )

      assert {:ok, %{cancelled: true}} = Opus.Dispatch.cancel(owner_ctx, exec_id)

      # The running process is killed and the record is no longer running.
      assert_receive {:DOWN, ^ref, :process, ^target, _}, 1000

      platform_ctx =
        Sanctum.TestContext.platform(
          user_id: "user_b",
          permissions: [:storage_read],
          auth_method: :session,
          namespace: "ns_b"
        )

      refute Execution.get_tenant(Sanctum.Context.actor(platform_ctx), exec_id).status ==
               "running"
    end
  end

  # Spawn a process that registers itself in Opus.Registry under the
  # given id, as a running execution of the suite's CYFR registers, and
  # idles until killed.
  defp register_fake_execution(execution_id) do
    test_pid = self()
    instance = Arca.Test.SuiteBoot.instance()
    entry = {instance, :running}

    target =
      spawn(fn ->
        key = Opus.Attempt.registry_key(instance, execution_id)
        {:ok, _} = Registry.register(Opus.Registry, key, entry)
        send(test_pid, :registered)
        Process.sleep(:infinity)
      end)

    assert_receive :registered, 1000
    target
  end
end
