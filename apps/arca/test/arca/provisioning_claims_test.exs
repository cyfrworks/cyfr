# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ProvisioningClaimsTest do
  @moduledoc """
  The athanor's one claim row: taken at a new fence, held against another
  owner while its lease stands, re-entered by its own owner, taken over
  once the lease ran out or the outcome settled — and written only by
  the owner and fence it still reads.
  """
  # Eight writers race one claim row: eight write transactions queueing
  # on one lock for as long as the busy timeout allows, which is long
  # enough that a neighbouring case's write is told the database is busy —
  # so this one runs alone.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Arca.ProvisioningClaims, as: Claims
  alias Arca.Schemas.Lease

  @lease_ms 60_000

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    athanor_id = "ath_claims_#{System.unique_integer([:positive])}"
    slot = slot!()
    Process.put({__MODULE__, :slot}, slot)

    {:ok,
     actor: %Prima.Actor{instance: Arca.Test.Actor.instance(), athanor_id: athanor_id},
     athanor_id: athanor_id,
     slot: slot}
  end

  # Every case claims as a member holding a slot of its own, written
  # straight to its row; the cases about the member's slot name theirs.
  defp claim(actor, owner, entry_kind, lease_ms),
    do: Claims.claim(actor, owner, entry_kind, lease_ms, slot())

  defp slot, do: Process.get({__MODULE__, :slot})

  defp slot! do
    node = "node-claims-#{System.unique_integer([:positive])}"
    now = Arca.ServerMetaStorage.now!()

    row = %{
      id: 1,
      node: node,
      # The activation every case's claim owner (`boot_1/<token>`) names.
      owner: "boot_1",
      generation: 1,
      fence: 1,
      lease_until: DateTime.add(now, 60_000, :millisecond),
      taken_at: now,
      release: "0.0.0-test",
      inserted_at: now,
      updated_at: now
    }

    {1, _} = Arca.Repo.insert_all(Lease, [row])
    %{node: node, owner: row.owner, generation: 1, fence: 1}
  end

  describe "the member's slot" do
    test "a slot taken over is refused before the row is read, and nothing is taken", %{
      actor: actor,
      slot: slot
    } do
      {1, _} =
        Arca.Repo.update_all(from(l in Lease, where: l.node == ^slot.node),
          set: [owner: slot.node <> "#boot_b", generation: 2, fence: 2]
        )

      assert {:error, :not_owner} =
               Claims.claim(actor, "boot_1/a", "first_need", @lease_ms, slot)

      assert {:error, :not_found} = Claims.current(actor)
    end

    test "an owner of an ended opening is refused under this opening's slot, and nothing is taken",
         %{actor: actor, slot: slot} do
      # `boot_1` holds the slot; `boot_0` is the opening before it, whose
      # attempt kept its owner through a reopening.
      assert {:error, :not_owner} =
               Claims.claim(actor, "boot_0/a", "first_need", @lease_ms, slot)

      assert {:error, :not_found} = Claims.current(actor)
    end

    test "a slot that ran out with no successor is refused", %{actor: actor, slot: slot} do
      past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

      {1, _} =
        Arca.Repo.update_all(from(l in Lease, where: l.node == ^slot.node),
          set: [lease_until: past]
        )

      assert {:error, :not_owner} =
               Claims.claim(actor, "boot_1/a", "first_need", @lease_ms, slot)

      assert {:error, :not_found} = Claims.current(actor)
    end

    test "no slot takes a claim only where no claimant runs", %{actor: actor} do
      previous = Application.get_env(:arca, :control_plane_claim_enabled)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:arca, :control_plane_claim_enabled),
          else: Application.put_env(:arca, :control_plane_claim_enabled, previous)
      end)

      Application.put_env(:arca, :control_plane_claim_enabled, true)

      assert {:error, :not_owner} =
               Claims.claim(actor, "boot_1/a", "first_need", @lease_ms, :none)

      assert {:error, :not_found} = Claims.current(actor)

      Application.put_env(:arca, :control_plane_claim_enabled, false)

      assert {:ok, %{fence: 1}} =
               Claims.claim(actor, "boot_1/a", "first_need", @lease_ms, :none)
    end
  end

  describe "a member that lost the slot its claim was taken under" do
    # The case's slot row taken over by a successor boot, as a takeover past
    # the lease writes it.
    defp take_over!(slot) do
      {1, _} =
        Arca.Repo.update_all(from(l in Lease, where: l.node == ^slot.node),
          set: [owner: slot.node <> "#boot_b", generation: slot.generation + 1, fence: 2]
        )

      :ok
    end

    test "renews nothing, and the lease stays where it was", %{actor: actor, slot: slot} do
      {:ok, claim} = claim(actor, "boot_1/a", "sign_in", @lease_ms)
      :ok = take_over!(slot)

      assert {:error, :not_owner} =
               Claims.renew(actor, claim.owner, claim.fence, @lease_ms, slot)

      assert {:ok, still} = Claims.current(actor)
      assert still.lease_until == claim.lease_until
      assert still.updated_at == claim.updated_at
      assert still.outcome == nil
    end

    test "renews nothing under a slot that ran out with no successor", %{
      actor: actor,
      slot: slot
    } do
      {:ok, claim} = claim(actor, "boot_1/a", "sign_in", @lease_ms)
      past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

      {1, _} =
        Arca.Repo.update_all(from(l in Lease, where: l.node == ^slot.node),
          set: [lease_until: past]
        )

      assert {:error, :not_owner} =
               Claims.renew(actor, claim.owner, claim.fence, @lease_ms, slot)

      assert {:ok, %{lease_until: lease_until}} = Claims.current(actor)
      assert lease_until == claim.lease_until
    end

    test "renews nothing once the same member took the claim over under a new fence", %{
      actor: actor,
      slot: slot
    } do
      old = lapsed!(actor, "boot_1/a")
      {:ok, new} = claim(actor, "boot_1/b", "provision", @lease_ms)
      assert new.fence == old.fence + 1

      assert :stale = Claims.renew(actor, old.owner, old.fence, @lease_ms, slot)
      assert {:ok, %{owner: "boot_1/b", lease_until: lease_until}} = Claims.current(actor)
      assert lease_until == new.lease_until
    end

    test "settles no verdict and stamps nothing on the athanor", %{
      actor: actor,
      athanor_id: athanor_id,
      slot: slot
    } do
      Arca.Test.Actor.ensure_athanor_row(athanor_id)
      {:ok, claim} = claim(actor, "boot_1/a", "first_need", @lease_ms)
      :ok = take_over!(slot)
      now = DateTime.utc_now()

      assert {:error, :not_owner} =
               Claims.settle(actor, claim.owner, claim.fence, "ready", nil, slot,
                 provisioned_at: now
               )

      assert {:error, :not_owner} =
               Claims.settle(actor, claim.owner, claim.fence, "failed", "late", slot,
                 provisioning_failed_at: now
               )

      assert {:ok, %{outcome: nil, outcome_detail: nil}} = Claims.current(actor)
      assert %{provisioned_at: nil, provisioning_failed_at: nil} = athanor_row(athanor_id)
    end

    test "holds nothing inside a writer's transaction", %{actor: actor, slot: slot} do
      {:ok, claim} = claim(actor, "boot_1/a", "first_need", @lease_ms)

      assert {:ok, true} =
               Arca.Repo.locking_transaction(fn ->
                 Claims.hold?(actor, claim.owner, claim.fence, slot)
               end)

      :ok = take_over!(slot)

      assert {:ok, false} =
               Arca.Repo.locking_transaction(fn ->
                 Claims.hold?(actor, claim.owner, claim.fence, slot)
               end)
    end
  end

  test "a verdict lands with the athanor's stamps, and a stale one with neither", %{
    actor: actor,
    athanor_id: athanor_id
  } do
    Arca.Test.Actor.ensure_athanor_row(athanor_id)
    old = lapsed!(actor, "boot_1/a")
    {:ok, new} = claim(actor, "boot_1/b", "provision", @lease_ms)
    now = DateTime.utc_now()

    assert :stale =
             Claims.settle(actor, old.owner, old.fence, "failed", "late", slot(),
               provisioning_failed_at: now
             )

    assert %{provisioning_failed_at: nil} = athanor_row(athanor_id)

    assert :ok =
             Claims.settle(actor, new.owner, new.fence, "ready", nil, slot(), provisioned_at: now)

    assert {:ok, %{outcome: "ready"}} = Claims.current(actor)
    assert %{provisioned_at: %DateTime{}, provisioning_failed_at: nil} = athanor_row(athanor_id)
  end

  # A stamp the row refuses rolls the verdict back with it.
  test "a stamp the athanor row refuses leaves the claim unsettled", %{actor: actor} do
    {:ok, claim} = claim(actor, "boot_1/a", "first_need", @lease_ms)

    assert {:error, :not_found} =
             Claims.settle(actor, claim.owner, claim.fence, "ready", nil, slot(),
               provisioned_at: DateTime.utc_now()
             )

    assert {:ok, %{outcome: nil}} = Claims.current(actor)
  end

  defp athanor_row(athanor_id),
    do: Arca.Repo.one(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor_id))

  # A claim with a lease this short has run out by the time anyone looks.
  defp lapsed!(actor, owner, entry_kind \\ "first_need") do
    {:ok, claim} = claim(actor, owner, entry_kind, 1)

    wait_until(
      fn -> not Claims.live?(Arca.Test.SuiteBoot.instance(), claim) end,
      2_000,
      "the lease to run out"
    )

    claim
  end

  test "an actor without an athanor is refused by every function, before any query" do
    nobody = %Prima.Actor{
      instance: Arca.Test.Actor.instance(),
      athanor_id: nil,
      user_id: "someone"
    }

    handler = "claims-no-athanor-#{System.unique_integer([:positive])}"
    parent = self()

    :telemetry.attach(
      handler,
      [:arca, :repo, :query],
      # The event fires in the querying process; a neighbour's query is not
      # this test's.
      fn _event, _measure, _meta, _config -> if self() == parent, do: send(parent, :queried) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:error, :no_athanor} = claim(nobody, "boot_1/a", "provision", @lease_ms)
    assert {:error, :no_athanor} = Claims.renew(nobody, "boot_1/a", 1, @lease_ms, slot())
    assert {:error, :no_athanor} = Claims.settle(nobody, "boot_1/a", 1, "ready", nil, slot())
    assert {:error, :no_athanor} = Claims.release(nobody, "boot_1/a", 1)
    assert {:error, :no_athanor} = Claims.current(nobody)
    refute_received :queried

    # The probe is live: an actor with an athanor does query.
    assert {:error, :not_found} =
             Claims.current(%Prima.Actor{
               instance: Arca.Test.Actor.instance(),
               athanor_id: "ath_claims_probe"
             })

    assert_received :queried
  end

  test "a lease is compared on the database's one clock, and this module keeps no copy of it", %{
    actor: actor
  } do
    # The lease `claim/5` wrote is bracketed by two readings of the shared
    # clock, so it was taken on that clock and on no other. A member whose
    # own clock had drifted would land outside the bracket.
    before = Arca.ServerMetaStorage.now!()
    assert {:ok, claim} = claim(actor, "boot_1/a", "first_need", @lease_ms)
    later = Arca.ServerMetaStorage.now!()

    assert DateTime.compare(claim.lease_until, DateTime.add(before, @lease_ms, :millisecond)) !=
             :lt

    assert DateTime.compare(claim.lease_until, DateTime.add(later, @lease_ms, :millisecond)) !=
             :gt

    # `age_ms/2` is measured on the same clock: the row was written between
    # the two readings, so its age cannot exceed the span between them.
    assert Claims.age_ms(Arca.Test.SuiteBoot.instance(), claim) <=
             DateTime.diff(Arca.ServerMetaStorage.now!(), before, :millisecond)

    # And the clock is read, not reimplemented: a second copy of it here
    # is a second answer to which member holds a row.
    source = File.read!(Path.expand("../../lib/arca/provisioning_claims.ex", __DIR__))
    assert source =~ "Arca.ServerMetaStorage.now!()"
    refute source =~ "Arca.Repo.query!"
  end

  test "the first claim is fence 1, and reads back as the athanor's current claim", %{
    actor: actor,
    athanor_id: athanor_id
  } do
    assert {:error, :not_found} = Claims.current(actor)

    assert {:ok, claim} = claim(actor, "boot_1/a", "sign_in", @lease_ms)
    assert claim.athanor_id == athanor_id
    assert claim.owner == "boot_1/a"
    assert claim.entry_kind == "sign_in"
    assert claim.fence == 1
    assert claim.outcome == nil
    assert "att_" <> _ = claim.attempt
    assert Claims.live?(Arca.Test.SuiteBoot.instance(), claim)

    assert {:ok, current} = Claims.current(actor)
    assert current.id == claim.id
  end

  test "a live claim is busy to another owner and re-entrant to its own", %{actor: actor} do
    {:ok, claim} = claim(actor, "boot_1/a", "first_need", @lease_ms)

    assert {:busy, holder} = claim(actor, "boot_1/b", "provision", @lease_ms)
    assert holder.owner == "boot_1/a"
    assert holder.fence == 1

    # The same owner gets its own claim back: same attempt, same fence, and
    # the entry kind it came in through first.
    assert {:ok, again} = claim(actor, "boot_1/a", "install_shipped", @lease_ms)
    assert again.attempt == claim.attempt
    assert again.fence == 1
    assert again.entry_kind == "first_need"
  end

  test "one athanor's claim is nothing to another's", %{actor: actor} do
    other = %Prima.Actor{
      instance: Arca.Test.Actor.instance(),
      athanor_id: "ath_claims_other_#{System.unique_integer([:positive])}"
    }

    {:ok, _} = claim(actor, "boot_1/a", "first_need", @lease_ms)
    assert {:ok, %{fence: 1}} = claim(other, "boot_1/b", "first_need", @lease_ms)

    # And an owner's writes land only on the athanor its actor names.
    assert :stale = Claims.settle(other, "boot_1/a", 1, "ready", nil, slot())
    assert {:ok, %{outcome: nil}} = Claims.current(actor)
  end

  test "a settled claim is taken at the next fence, under a new attempt", %{actor: actor} do
    {:ok, first} = claim(actor, "boot_1/a", "first_need", @lease_ms)

    assert :ok =
             Claims.settle(actor, "boot_1/a", first.fence, "failed", "closure: :timeout", slot())

    assert {:ok, %{outcome: "failed", outcome_detail: "closure: :timeout"} = settled} =
             Claims.current(actor)

    refute Claims.live?(Arca.Test.SuiteBoot.instance(), settled)

    assert {:ok, second} = claim(actor, "boot_1/b", "provision", @lease_ms)
    assert second.id == first.id
    assert second.fence == 2
    assert second.owner == "boot_1/b"
    assert second.entry_kind == "provision"
    assert second.attempt != first.attempt
    assert second.outcome == nil
    assert second.outcome_detail == nil
  end

  test "a claim whose lease ran out is taken over, and its old owner is stale everywhere", %{
    actor: actor
  } do
    old = lapsed!(actor, "boot_1/a")

    assert {:ok, new} = claim(actor, "boot_1/b", "first_need", @lease_ms)
    assert new.fence == old.fence + 1

    # The old owner renews nothing, settles nothing and releases nothing —
    assert :stale = Claims.renew(actor, old.owner, old.fence, @lease_ms, slot())
    assert :stale = Claims.settle(actor, old.owner, old.fence, "ready", nil, slot())
    assert :stale = Claims.settle(actor, old.owner, old.fence, "failed", "late", slot())
    assert :stale = Claims.release(actor, old.owner, old.fence)

    # — not under the successor's fence either: owner and fence both bind.
    assert :stale = Claims.settle(actor, old.owner, new.fence, "ready", nil, slot())
    assert :stale = Claims.settle(actor, new.owner, old.fence, "ready", nil, slot())

    assert {:ok, %{owner: "boot_1/b", outcome: nil, outcome_detail: nil}} = Claims.current(actor)
  end

  test "a stale owner cannot overwrite its successor's failure", %{actor: actor} do
    old = lapsed!(actor, "boot_1/a")
    {:ok, new} = claim(actor, "boot_1/b", "provision", @lease_ms)
    :ok = Claims.settle(actor, new.owner, new.fence, "failed", "seed: :bundle_missing", slot())

    assert :stale = Claims.settle(actor, old.owner, old.fence, "ready", nil, slot())
    assert :stale = Claims.settle(actor, old.owner, old.fence, "failed", "mine", slot())

    assert {:ok, %{outcome: "failed", outcome_detail: "seed: :bundle_missing"}} =
             Claims.current(actor)
  end

  test "a renewal keeps a claim that would have run out", %{actor: actor} do
    {:ok, claim} = claim(actor, "boot_1/a", "sign_in", 1)
    assert :ok = Claims.renew(actor, claim.owner, claim.fence, @lease_ms, slot())

    {:ok, renewed} = Claims.current(actor)
    assert DateTime.compare(renewed.lease_until, claim.lease_until) == :gt
    assert Claims.live?(Arca.Test.SuiteBoot.instance(), renewed)
    assert {:busy, _} = claim(actor, "boot_1/b", "provision", @lease_ms)
  end

  test "a claim settles once: the outcome it carries is not settled over", %{actor: actor} do
    {:ok, claim} = claim(actor, "boot_1/a", "install_shipped", @lease_ms)
    assert :ok = Claims.release(actor, claim.owner, claim.fence)
    assert {:ok, %{outcome: "released"}} = Claims.current(actor)

    assert :stale = Claims.settle(actor, claim.owner, claim.fence, "ready", nil, slot())
    assert :stale = Claims.renew(actor, claim.owner, claim.fence, @lease_ms, slot())
    assert {:ok, %{outcome: "released"}} = Claims.current(actor)
  end

  test "of several first claims at once, one wins and the rest are busy", %{actor: actor} do
    slot = slot()

    results =
      1..8
      |> Task.async_stream(
        fn n -> Claims.claim(actor, "boot_1/racer-#{n}", "first_need", @lease_ms, slot) end,
        max_concurrency: 8,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert [{:ok, winner}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert winner.fence == 1
    assert Enum.count(results, &match?({:busy, _}, &1)) == 7
  end

  test "an entry kind or an outcome the schema does not name is a caller's bug", %{actor: actor} do
    assert_raise ArgumentError, fn -> claim(actor, "boot_1/a", "whenever", @lease_ms) end

    {:ok, claim} = claim(actor, "boot_1/a", "provision", @lease_ms)

    assert_raise ArgumentError, fn ->
      Claims.settle(actor, claim.owner, claim.fence, "finished", nil, slot())
    end
  end
end
