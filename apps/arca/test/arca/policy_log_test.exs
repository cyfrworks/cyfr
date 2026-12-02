# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.PolicyLogTest do
  use ExUnit.Case, async: false

  alias Arca.PolicyLog

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  defp log_attrs(overrides \\ %{}) do
    Map.merge(
      %{
        id: "pl_#{:rand.uniform(1_000_000)}",
        user_id: "user_1",
        athanor_id: "ath_test",
        timestamp: DateTime.utc_now(),
        event_type: "policy_consultation",
        entry_ref: "r:local.math:1.0.0",
        decision: "allowed",
        decision_reason: "default policy"
      },
      overrides
    )
  end

  describe "record/2" do
    test "inserts a valid policy log" do
      attrs = log_attrs()
      assert {:ok, log} = PolicyLog.record(Arca.Test.SuiteBoot.instance(), attrs)
      assert log.id == attrs.id
      assert log.user_id == "user_1"
      assert log.event_type == "policy_consultation"
      assert log.decision == "allowed"
    end

    test "rejects missing required fields" do
      assert {:error, {:invalid, errors}} = PolicyLog.record(Arca.Test.SuiteBoot.instance(), %{})
      assert errors != %{}
    end
  end

  describe "list/2" do
    test "returns logs ordered by timestamp desc" do
      t1 = DateTime.add(DateTime.utc_now(), -60, :second)
      t2 = DateTime.utc_now()

      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_list_1", timestamp: t1})
        )

      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_list_2", timestamp: t2})
        )

      {:ok, logs} = PolicyLog.list(Arca.Test.Actor.in_athanor("ath_test"), [])
      ids = Enum.map(logs, & &1.id)
      assert "pl_list_2" in ids
      assert "pl_list_1" in ids
      # Most recent first
      idx1 = Enum.find_index(ids, &(&1 == "pl_list_2"))
      idx2 = Enum.find_index(ids, &(&1 == "pl_list_1"))
      assert idx1 < idx2
    end

    test "filters by user_id" do
      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_u1", user_id: "alice"})
        )

      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_u2", user_id: "bob"})
        )

      {:ok, logs} = PolicyLog.list(Arca.Test.Actor.in_athanor("ath_test"), user_id: "alice")
      assert Enum.map(logs, & &1.id) == ["pl_u1"]
    end

    test "filters by request_id" do
      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_r1", request_id: "req_123"})
        )

      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_r2", request_id: "req_456"})
        )

      {:ok, logs} = PolicyLog.list(Arca.Test.Actor.in_athanor("ath_test"), request_id: "req_123")
      assert logs != []
      assert Enum.all?(logs, &(&1.request_id == "req_123"))
    end

    test "filters by execution_id" do
      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_e1", execution_id: "exec_1"})
        )

      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_e2", execution_id: "exec_2"})
        )

      {:ok, logs} = PolicyLog.list(Arca.Test.Actor.in_athanor("ath_test"), execution_id: "exec_1")
      assert logs != []
      assert Enum.all?(logs, &(&1.execution_id == "exec_1"))
    end

    test "filters by event_type" do
      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_et1", event_type: "denied"})
        )

      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_et2", event_type: "violation"})
        )

      {:ok, logs} = PolicyLog.list(Arca.Test.Actor.in_athanor("ath_test"), event_type: "denied")
      assert logs != []
      assert Enum.all?(logs, &(&1.event_type == "denied"))
    end

    test "respects limit" do
      now = DateTime.utc_now()

      for i <- 1..5 do
        {:ok, _} =
          PolicyLog.record(
            Arca.Test.SuiteBoot.instance(),
            log_attrs(%{id: "pl_lim_#{i}", timestamp: DateTime.add(now, i, :second)})
          )
      end

      {:ok, logs} = PolicyLog.list(Arca.Test.Actor.in_athanor("ath_test"), limit: 2)
      assert Enum.map(logs, & &1.id) == ["pl_lim_5", "pl_lim_4"]
    end

    test "the athanor is the actor's, whatever the options name" do
      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_opt_a", athanor_id: "ath_a"})
        )

      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_opt_b", athanor_id: "ath_b"})
        )

      actor_a = Arca.Test.Actor.local(athanor_id: "ath_a")

      {:ok, logs} = PolicyLog.list(actor_a, athanor_id: "ath_b", limit: 100)
      assert Enum.map(logs, & &1.id) == ["pl_opt_a"]
    end

    test "an actor with no athanor is refused, whatever its scope" do
      {:ok, _} = PolicyLog.record(Arca.Test.SuiteBoot.instance(), log_attrs(%{id: "pl_none"}))

      assert PolicyLog.list(Arca.Test.Actor.platform(user_id: "admin"), []) ==
               {:error, :no_athanor}

      assert PolicyLog.list(
               %Prima.Actor{
                 instance: Arca.Test.Actor.instance(),
                 athanor_id: "",
                 scope: :athanor
               },
               []
             ) ==
               {:error, :no_athanor}
    end
  end

  describe "delete_before/2 and count_before/2" do
    test "count and delete only the actor's athanor's rows before the cutoff" do
      old = DateTime.add(DateTime.utc_now(), -7200, :second)

      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_old_a", athanor_id: "ath_a", timestamp: old})
        )

      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_old_b", athanor_id: "ath_b", timestamp: old})
        )

      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_new_a", athanor_id: "ath_a"})
        )

      actor_a = Arca.Test.Actor.local(athanor_id: "ath_a")
      cutoff = DateTime.add(DateTime.utc_now(), -60, :second)

      assert PolicyLog.count_before(actor_a, cutoff) == {:ok, 1}
      assert PolicyLog.delete_before(actor_a, cutoff) == {:ok, 1}
      assert PolicyLog.count_before(actor_a, cutoff) == {:ok, 0}

      platform = Arca.Test.Actor.platform(user_id: "admin")
      assert is_nil(PolicyLog.get_tenant(platform, "pl_old_a"))
      assert %{id: "pl_old_b"} = PolicyLog.get_tenant(platform, "pl_old_b")
      assert %{id: "pl_new_a"} = PolicyLog.get_tenant(platform, "pl_new_a")
    end

    test "an actor with no athanor matches no head" do
      cutoff = DateTime.utc_now()
      platform = Arca.Test.Actor.platform(user_id: "admin")

      assert_raise FunctionClauseError, fn -> PolicyLog.delete_before(platform, cutoff) end
      assert_raise FunctionClauseError, fn -> PolicyLog.count_before(platform, cutoff) end
    end
  end

  describe "get_tenant/2" do
    test "platform scope returns log without tenant filtering" do
      {:ok, log} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_plat", athanor_id: "ath_x"})
        )

      platform_actor = Arca.Test.Actor.platform(user_id: "admin")

      assert %{id: "pl_plat"} = PolicyLog.get_tenant(platform_actor, log.id)
    end

    test "athanor scope filters by tenant" do
      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_t1", athanor_id: "ath_a"})
        )

      actor_match = %Prima.Actor{
        instance: Arca.Test.Actor.instance(),
        user_id: "u",
        athanor_id: "ath_a",
        authenticated: true,
        scope: :athanor,
        system: false
      }

      actor_miss = %{actor_match | athanor_id: "ath_b"}

      assert %{id: _} = PolicyLog.get_tenant(actor_match, "pl_t1")
      assert is_nil(PolicyLog.get_tenant(actor_miss, "pl_t1"))
    end
  end

  describe "get_by_request_id_tenant/2" do
    test "platform scope returns log by request_id" do
      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_br1", request_id: "req_plat"})
        )

      platform_actor = Arca.Test.Actor.platform(user_id: "admin")

      assert %{request_id: "req_plat"} =
               PolicyLog.get_by_request_id_tenant(platform_actor, "req_plat")
    end

    test "athanor scope filters by tenant" do
      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{
            id: "pl_br2",
            request_id: "req_scoped",
            athanor_id: "ath_a"
          })
        )

      actor_match = %Prima.Actor{
        instance: Arca.Test.Actor.instance(),
        user_id: "u",
        athanor_id: "ath_a",
        authenticated: true,
        scope: :athanor,
        system: false
      }

      actor_miss = %{actor_match | athanor_id: "ath_b"}

      assert %{id: _} = PolicyLog.get_by_request_id_tenant(actor_match, "req_scoped")
      assert is_nil(PolicyLog.get_by_request_id_tenant(actor_miss, "req_scoped"))
    end
  end

  describe "tenant isolation" do
    test "list/2 only returns logs from the actor's athanor" do
      actor_a = Arca.Test.Actor.local(athanor_id: "ath_a", user_id: "user_a")
      actor_b = Arca.Test.Actor.local(athanor_id: "ath_b", user_id: "user_b")

      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_iso_a", athanor_id: actor_a.athanor_id})
        )

      {:ok, _} =
        PolicyLog.record(
          Arca.Test.SuiteBoot.instance(),
          log_attrs(%{id: "pl_iso_b", athanor_id: actor_b.athanor_id})
        )

      {:ok, logs_a} = PolicyLog.list(actor_a, [])
      {:ok, logs_b} = PolicyLog.list(actor_b, [])

      ids_a = Enum.map(logs_a, & &1.id)
      ids_b = Enum.map(logs_b, & &1.id)

      assert "pl_iso_a" in ids_a
      refute "pl_iso_b" in ids_a
      assert "pl_iso_b" in ids_b
      refute "pl_iso_a" in ids_b
    end
  end
end
