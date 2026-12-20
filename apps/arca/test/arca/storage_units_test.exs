# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.StorageUnitsTest do
  @moduledoc """
  A unit is published by its row: one writer holds its draft, a commit
  moves the pointer and appends one journal row in the same transaction
  or does neither, of two writers with one expected revision exactly one
  commits, and every row is the actor's athanor's alone.
  """

  use ExUnit.Case, async: false

  alias Arca.Schemas.StorageUnit
  alias Arca.StorageUnits

  @root "entries"

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    key = "local/r/unit-#{System.unique_integer([:positive])}/1.0.0"
    {:ok, actor: actor("ath_a"), other: actor("ath_b"), key: key}
  end

  defp actor(athanor_id),
    do: %Prima.Actor{
      instance: Arca.Test.Actor.instance(),
      athanor_id: athanor_id,
      user_id: "usr_writer"
    }

  defp identity(revision, attrs \\ %{}) do
    Map.merge(
      %{
        new_revision: revision,
        content_identity: Prima.Digest.sha256(revision),
        commit_identity: "usr_writer"
      },
      attrs
    )
  end

  # Register, commit `revision` against what the draft answered, and
  # release the draft as a writer does after its commit.
  defp commit!(actor, key, revision, attrs \\ %{}) do
    {:ok, token} = StorageUnits.new_writer_token(actor, [])
    {:ok, draft} = StorageUnits.register_draft(actor, @root, key, token)

    assert :committed =
             commit_unit(
               actor,
               draft,
               draft.current_revision,
               token,
               identity(revision, attrs)
             )

    assert :ok = StorageUnits.release_served(actor, draft, token, revision)
    draft
  end

  defp row(id), do: Arca.Repo.get!(StorageUnit, id)

  # A connection outside the sandbox, from any process: the test's, a
  # Task's or the exit callback's, each bound to the suite's CYFR for it.
  defp unboxed(fun) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Ecto.Adapters.SQL.Sandbox.unboxed_run(pool, fun) end)
  end

  # An athanor no other case names, committed, whose rows go with it when
  # the case ends: a commit also moves the athanor's projection root, a
  # row every case of a well-known athanor would read.
  defp unboxed_actor! do
    athanor_id = "ath_units_race_#{System.unique_integer([:positive])}"
    actor = actor(athanor_id)

    on_exit(fn ->
      unboxed(fn ->
        import Ecto.Query, only: [from: 2]
        {:ok, _} = Arca.Test.TenantTables.delete_all_for(actor)
        Arca.Repo.delete_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor_id))
      end)
    end)

    unboxed(fn -> Arca.Test.Actor.ensure_athanor_row(athanor_id) end)
    actor
  end

  defp age_draft!(id) do
    import Ecto.Query, only: [from: 2]

    long_ago = DateTime.add(DateTime.utc_now(), -2 * StorageUnits.draft_ttl_ms(), :millisecond)

    {1, _} =
      Arca.Repo.update_all(from(u in StorageUnit, where: u.id == ^id),
        set: [updated_at: long_ago]
      )
  end

  describe "register_draft/4" do
    test "a unit never seen gets a draft row holding the writer's token", %{
      actor: actor,
      key: key
    } do
      assert {:ok, %StorageUnit{} = draft} =
               StorageUnits.register_draft(actor, @root, key, "wrt_1")

      assert %{
               athanor_id: "ath_a",
               root: @root,
               unit_key: ^key,
               state: "draft",
               current_revision: nil,
               draft_writer_token: "wrt_1"
             } = draft

      # A draft publishes nothing.
      assert {:error, :not_found} = StorageUnits.current(actor, @root, key)
      assert {:ok, []} = Arca.Test.StorageJournal.journal(actor, @root, key)
    end

    test "registering again with the same token holds; another writer's live draft refuses", %{
      actor: actor,
      key: key
    } do
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, "wrt_1")

      assert {:ok, %{id: id}} = StorageUnits.register_draft(actor, @root, key, "wrt_1")
      assert id == draft.id

      assert {:error, :unit_busy} = StorageUnits.register_draft(actor, @root, key, "wrt_2")
      assert row(draft.id).draft_writer_token == "wrt_1"
    end

    test "a draft whose token names the caller's own activation is taken at once", %{
      actor: actor,
      key: key
    } do
      # The caller holds the unit's in-server fence, which every writer of
      # its activation holds for its draft's whole life: the holder is dead.
      {:ok, dead} = StorageUnits.new_writer_token(actor, [])
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, dead)
      {:ok, next} = StorageUnits.new_writer_token(actor, [])

      assert {:ok, %{draft_writer_token: ^next}} =
               StorageUnits.register_draft(actor, @root, key, next)

      # The writer that lost the draft cannot commit what it staged.
      assert {:error, :stale_writer} = commit_unit(actor, draft, nil, dead, identity("rev_dead"))

      # A writer whose token names no writer cannot tell, and waits.
      assert {:error, :unit_busy} = StorageUnits.register_draft(actor, @root, key, "wrt_2")
    end

    test "a draft whose token names a live claim refuses another writer; once the claim is " <>
           "given up its draft is taken at once",
         %{key: key} do
      actor = claim_actor()
      slot = foreign_slot!()

      assert {:ok, %{owner: owner, fence: fence}} =
               Arca.ProvisioningClaims.claim(actor, "boot_far/a", "first_need", 60_000, slot)

      claim = %{owner: owner, fence: fence, slot: slot}
      {:ok, attempt} = StorageUnits.new_writer_token(actor, claim: claim)
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, attempt)

      # Exclusion holds: neither a writer of this server nor a token naming
      # no writer takes a live attempt's draft.
      {:ok, mine} = StorageUnits.new_writer_token(actor, [])
      assert {:error, :unit_busy} = StorageUnits.register_draft(actor, @root, key, mine)
      assert {:error, :unit_busy} = StorageUnits.register_draft(actor, @root, key, "wrt_2")
      assert {:error, :unit_busy} = StorageUnits.stamped_retire(actor, @root, key)
      assert row(draft.id).draft_writer_token == attempt

      # The attempt gave its claim up and holds nothing more.
      assert :ok = Arca.ProvisioningClaims.release(actor, owner, fence)

      assert {:ok, %{draft_writer_token: ^mine}} =
               StorageUnits.register_draft(actor, @root, key, mine)
    end

    test "a draft whose token names a server's slot is held while the slot is renewed, and " <>
           "taken at once when another generation holds it",
         %{actor: actor, key: key} do
      instance = actor.instance
      cached = Arca.ControlPlane.cached_state(instance)
      on_exit(fn -> Arca.ControlPlane.restore_cached_state(instance, cached) end)
      Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
      {:ok, slot} = Arca.ControlPlane.take(instance, "units-one", 60_000)

      {:ok, old} = StorageUnits.new_writer_token(actor, [])
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, old)

      # Renewed: the same activation, live, and its draft is its own.
      {:ok, renewed} = Arca.ControlPlane.renew_row(slot, 60_000)
      assert {:error, :unit_busy} = StorageUnits.register_draft(actor, @root, key, "wrt_next")

      # Another generation holds the slot: the old writer is gone.
      assert :ok = Arca.ControlPlane.release_row(renewed)
      {:ok, next} = Arca.ControlPlane.take_row(slot.node, "units-next", 60_000)
      assert next.generation > slot.generation

      assert {:ok, %{draft_writer_token: "wrt_next"}} =
               StorageUnits.register_draft(actor, @root, key, "wrt_next")

      assert {:error, :not_owner} = commit_unit(actor, draft, nil, old, identity("rev_old"))
      assert {:ok, []} = Arca.Test.StorageJournal.journal(actor, @root, key)
    end

    test "a draft whose token names a lost server's slot is taken at once", %{key: key} do
      actor = claim_actor()
      slot = foreign_slot!()

      {:ok, %{owner: owner, fence: fence}} =
        Arca.ProvisioningClaims.claim(actor, "boot_far/a", "first_need", 60_000, slot)

      {:ok, attempt} =
        StorageUnits.new_writer_token(actor, claim: %{owner: owner, fence: fence, slot: slot})

      {:ok, _draft} = StorageUnits.register_draft(actor, @root, key, attempt)

      # The far server's lease ran out: its slot is lost, and the attempt
      # with it.
      import Ecto.Query, only: [from: 2]
      past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

      {1, _} =
        Arca.Repo.update_all(from(l in Arca.Schemas.Lease, where: l.node == ^slot.node),
          set: [lease_until: past]
        )

      assert {:ok, %{draft_writer_token: "wrt_2"}} =
               StorageUnits.register_draft(actor, @root, key, "wrt_2")
    end

    test "a draft that outlived its lifetime is another writer's to take", %{
      actor: actor,
      key: key
    } do
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, "wrt_dead")
      age_draft!(draft.id)

      assert {:ok, %{draft_writer_token: "wrt_2"}} =
               StorageUnits.register_draft(actor, @root, key, "wrt_2")

      # The writer that lost the draft cannot commit what it staged.
      assert {:error, :stale_writer} =
               commit_unit(actor, draft, nil, "wrt_dead", identity("rev_dead"))

      assert {:error, :not_found} = StorageUnits.current(actor, @root, key)
    end

    test "a committed unit's next draft keeps its state and its pointer", %{
      actor: actor,
      key: key
    } do
      commit!(actor, key, "rev_1")

      assert {:ok, %{state: "committed", current_revision: "rev_1", draft_writer_token: "wrt_2"}} =
               StorageUnits.register_draft(actor, @root, key, "wrt_2")

      # Readers keep the committed revision while the next is staged.
      assert {:ok, %{current_revision: "rev_1"}} = StorageUnits.current(actor, @root, key)
    end

    test "a retired unit becomes a draft again, the row reused and the journal kept", %{
      actor: actor,
      key: key
    } do
      first = commit!(actor, key, "rev_1")
      assert :ok = retire_unit(actor, @root, key)

      assert {:ok, %{id: id, state: "draft", current_revision: nil}} =
               StorageUnits.register_draft(actor, @root, key, "wrt_2")

      assert id == first.id

      assert {:ok, [%{new_revision: "rev_1"}]} =
               Arca.Test.StorageJournal.journal(actor, @root, key)
    end
  end

  describe "stamped_commit/6" do
    test "moves the pointer, keeps the token and appends exactly one journal row; the release " <>
           "clears the token",
         %{
           actor: actor,
           key: key
         } do
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, "wrt_1")

      assert :committed = commit_unit(actor, draft, nil, "wrt_1", identity("rev_1"))

      # The writer still holds the unit: nobody else registers or commits
      # until the writer releases the committed revision.
      assert {:ok, %{state: "committed", current_revision: "rev_1", draft_writer_token: "wrt_1"}} =
               StorageUnits.current(actor, @root, key)

      assert {:error, :unit_busy} = StorageUnits.register_draft(actor, @root, key, "wrt_2")

      assert {:ok, %StorageUnit{id: held_id, draft_writer_token: "wrt_1"}} =
               StorageUnits.held(actor, @root, key, "wrt_1")

      assert held_id == draft.id
      assert {:error, :stale_writer} = StorageUnits.held(actor, @root, key, "wrt_2")

      # Released only at the revision it serves and under its own token.
      assert {:error, :stale_revision} =
               StorageUnits.release_served(actor, draft, "wrt_1", "rev_other")

      assert {:error, :stale_writer} = StorageUnits.release_served(actor, draft, "wrt_2", "rev_1")
      assert %{draft_writer_token: "wrt_1"} = row(draft.id)

      assert :ok = StorageUnits.release_served(actor, draft, "wrt_1", "rev_1")

      assert %{state: "committed", current_revision: "rev_1", draft_writer_token: nil} =
               row(draft.id)

      assert {:error, :stale_writer} = StorageUnits.release_served(actor, draft, "wrt_1", "rev_1")
      assert {:ok, _next} = StorageUnits.register_draft(actor, @root, key, "wrt_2")

      assert {:ok, [%{id: _} = commit]} = Arca.Test.StorageJournal.journal(actor, @root, key)

      assert %{
               athanor_id: "ath_a",
               storage_unit_id: unit_id,
               prior_revision: nil,
               new_revision: "rev_1",
               commit_identity: "usr_writer"
             } = commit

      assert unit_id == draft.id
      assert commit.content_identity == Prima.Digest.sha256("rev_1")
    end

    test "a second commit appends a second journal row naming the first as its prior", %{
      actor: actor,
      key: key
    } do
      commit!(actor, key, "rev_1")
      commit!(actor, key, "rev_2")

      assert {:ok, %{current_revision: "rev_2"}} = StorageUnits.current(actor, @root, key)

      assert {:ok,
              [
                %{prior_revision: nil, new_revision: "rev_1"},
                %{prior_revision: "rev_1", new_revision: "rev_2"}
              ]} = Arca.Test.StorageJournal.journal(actor, @root, key)
    end

    test "of two writers with one expected revision, the second is a stale revision", %{
      actor: actor,
      key: key
    } do
      commit!(actor, key, "rev_1")

      # Both staged against rev_1: the first writer's draft, then — once it
      # has outlived its lifetime — the second's.
      {:ok, first} = StorageUnits.register_draft(actor, @root, key, "wrt_first")
      age_draft!(first.id)
      {:ok, second} = StorageUnits.register_draft(actor, @root, key, "wrt_second")
      assert first.current_revision == "rev_1" and second.current_revision == "rev_1"

      assert :committed =
               commit_unit(actor, second, "rev_1", "wrt_second", identity("rev_second"))

      assert {:error, :stale_revision} =
               commit_unit(actor, first, "rev_1", "wrt_first", identity("rev_first"))

      assert {:ok, %{current_revision: "rev_second"}} = StorageUnits.current(actor, @root, key)

      assert {:ok, [_rev_1, %{new_revision: "rev_second"}]} =
               Arca.Test.StorageJournal.journal(actor, @root, key)
    end

    # The commits race on connections of their own, outside the sandbox,
    # as writers on several members do: on the test's one shared
    # connection each commit's transaction holds the connection whole, so
    # they would commit one after another and the pointer compare would
    # meet no contender. The rows are committed in an athanor of the
    # case's own, erased when it ends.
    test "racing commits with one expected revision: exactly one commits", %{key: key} do
      actor = unboxed_actor!()

      draft =
        unboxed(fn ->
          commit!(actor, key, "rev_1")
          {:ok, draft} = StorageUnits.register_draft(actor, @root, key, "wrt_shared")
          draft
        end)

      # One token, so nothing but the pointer compare decides the race.
      results =
        1..6
        |> Enum.map(fn i ->
          Task.async(fn ->
            unboxed(fn ->
              commit_unit(actor, draft, "rev_1", "wrt_shared", identity("rev_race_#{i}"))
            end)
          end)
        end)
        |> Task.await_many(30_000)

      assert Enum.count(results, &(&1 == :committed)) == 1, inspect(results)
      assert Enum.count(results, &(&1 == {:error, :stale_revision})) == 5, inspect(results)

      assert {:ok, [_rev_1, _the_winner]} =
               unboxed(fn -> Arca.Test.StorageJournal.journal(actor, @root, key) end)
    end

    test "a stale draft token commits nothing", %{actor: actor, key: key} do
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, "wrt_1")

      assert {:error, :stale_writer} =
               commit_unit(actor, draft, nil, "wrt_forged", identity("rev_1"))

      assert {:error, :not_found} = StorageUnits.current(actor, @root, key)
      assert {:ok, []} = Arca.Test.StorageJournal.journal(actor, @root, key)
      assert row(draft.id).draft_writer_token == "wrt_1"
    end

    test "a retired unit, a retiring unit and a unit with no row are missing", %{
      actor: actor,
      key: key
    } do
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, "wrt_1")

      # The writer's draft outlived its lifetime: a removal takes the unit
      # over, and the writer's commit finds no unit of its own.
      age_draft!(draft.id)
      assert {:retiring, _generation, token} = StorageUnits.stamped_retire(actor, @root, key)

      assert {:error, :missing_unit} =
               commit_unit(actor, draft, nil, "wrt_1", identity("rev_1"))

      assert :ok = StorageUnits.finish_retire(actor, @root, key, token)

      assert {:error, :missing_unit} =
               commit_unit(actor, draft, nil, "wrt_1", identity("rev_1"))

      ghost = %StorageUnit{draft | id: "unit_ghost"}

      assert {:error, :missing_unit} =
               commit_unit(actor, ghost, nil, "wrt_1", identity("rev_1"))

      assert {:ok, []} = Arca.Test.StorageJournal.journal(actor, @root, key)
    end

    test "a journal row that cannot be written takes the pointer move back with it", %{
      actor: actor,
      key: key
    } do
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, "wrt_1")

      # A content identity the journal's insert refuses, inside the
      # transaction, after the pointer has moved.
      assert_raise Ecto.InvalidChangesetError, fn ->
        commit_unit(
          actor,
          draft,
          nil,
          "wrt_1",
          identity("rev_1", %{content_identity: ""})
        )
      end

      assert %{state: "draft", current_revision: nil, draft_writer_token: "wrt_1"} = row(draft.id)
      assert {:ok, []} = Arca.Test.StorageJournal.journal(actor, @root, key)
    end
  end

  describe "stamped_commit/6's verify:" do
    test "is asked under the commit's lock: a refusal moves nothing and is the answer, and " <>
           ":ok commits",
         %{actor: actor, key: key} do
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, "wrt_1")
      test = self()

      refused = fn ->
        send(test, {:asked, Arca.Repo.in_transaction?()})
        {:error, :changed}
      end

      assert {:error, :changed} =
               StorageUnits.stamped_commit(actor, draft, nil, "wrt_1", identity("rev_1"),
                 verify: refused
               )

      assert_received {:asked, true}
      assert %{state: "draft", current_revision: nil} = row(draft.id)
      assert {:ok, []} = Arca.Test.StorageJournal.journal(actor, @root, key)

      assert {:committed, _generation} =
               StorageUnits.stamped_commit(actor, draft, nil, "wrt_1", identity("rev_1"),
                 verify: fn -> :ok end
               )

      assert %{state: "committed", current_revision: "rev_1"} = row(draft.id)
    end
  end

  describe "the projection generation" do
    defp change(actor, key) do
      {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, @root, units: [key])
      Enum.find(token.units, &(&1.unit_key == key))
    end

    test "a commit stamps its unit at a new generation, not ready, naming its revision", %{
      actor: actor,
      key: key
    } do
      {:ok, token} = StorageUnits.new_writer_token(actor, [])
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, token)
      assert %{generation: 0} = change(actor, key)

      assert {:committed, generation} =
               StorageUnits.stamped_commit(actor, draft, nil, token, identity("rev_1"))

      assert %{generation: ^generation, ready: false, source_revision: "rev_1", pending: true} =
               change(actor, key)

      assert {:ok, %{epoch: ^generation}} = Arca.StorageProjectionRoots.epoch(actor, @root)
    end

    test "a refused commit stamps nothing", %{actor: actor, key: key} do
      commit!(actor, key, "rev_1")
      stamped = change(actor, key)
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, "wrt_2")

      assert {:error, :stale_revision} =
               StorageUnits.stamped_commit(actor, draft, "rev_0", "wrt_2", identity("rev_2"))

      assert change(actor, key) == stamped
    end

    test "a retirement stamps a tombstone, whether or not a row named the unit", %{
      actor: actor,
      other: other,
      key: key
    } do
      commit!(actor, key, "rev_1")

      assert {:retiring, retired, token} = StorageUnits.stamped_retire(actor, @root, key)

      assert %{generation: ^retired, tombstone: true, ready: false, source_revision: nil} =
               change(actor, key)

      # The tombstone is the removal's to mark, and stands once the row is
      # retired.
      assert :ok = StorageUnits.finish_retire(actor, @root, key, token)
      assert %{generation: ^retired, tombstone: true, ready: false} = change(actor, key)

      # A unit the other athanor never had gets a row of its own there,
      # taken for the removal and retired by it; the tombstone is written.
      assert {:retiring, absent, their_token} = StorageUnits.stamped_retire(other, @root, key)
      assert %{generation: ^absent, tombstone: true} = change(other, key)
      assert {:error, :not_found} = StorageUnits.current(other, @root, key)
      assert :ok = StorageUnits.finish_retire(other, @root, key, their_token)
      assert {:ok, []} = Arca.Test.StorageJournal.journal(other, @root, key)
    end
  end

  describe "abandon_draft/3, retire/3, current_under/2" do
    test "an abandoned first draft is retired; an abandoned next draft leaves the unit committed",
         %{actor: actor, key: key} do
      {:ok, draft} = StorageUnits.register_draft(actor, @root, key, "wrt_1")
      assert :ok = StorageUnits.abandon_draft(actor, draft, "wrt_1")
      assert %{state: "retired", draft_writer_token: nil} = row(draft.id)

      # Given back, so the next writer does not wait out the draft's lifetime.
      commit!(actor, key, "rev_1")
      {:ok, next} = StorageUnits.register_draft(actor, @root, key, "wrt_2")
      assert :ok = StorageUnits.abandon_draft(actor, next, "wrt_2")

      assert %{state: "committed", current_revision: "rev_1", draft_writer_token: nil} =
               row(draft.id)

      # Another writer's draft is left alone.
      {:ok, held} = StorageUnits.register_draft(actor, @root, key, "wrt_3")
      assert :ok = StorageUnits.abandon_draft(actor, held, "wrt_not_mine")
      assert row(draft.id).draft_writer_token == "wrt_3"
    end

    test "retire/3 hides the unit and keeps its last revision; a live draft refuses it, and " <>
           "one that outlived its lifetime does not",
         %{
           actor: actor,
           key: key
         } do
      draft = commit!(actor, key, "rev_1")
      {:ok, next} = StorageUnits.register_draft(actor, @root, key, "wrt_2")

      # The unit is another writer's while its draft lives.
      assert {:error, :unit_busy} = retire_unit(actor, @root, key)
      assert {:ok, %{current_revision: "rev_1"}} = StorageUnits.current(actor, @root, key)
      assert %{draft_writer_token: "wrt_2"} = row(draft.id)

      assert :ok = StorageUnits.abandon_draft(actor, next, "wrt_2")
      assert :ok = retire_unit(actor, @root, key)
      assert {:error, :not_found} = StorageUnits.current(actor, @root, key)

      assert %{state: "retired", current_revision: "rev_1", draft_writer_token: nil} =
               row(draft.id)

      # A retired unit is taken again — what an earlier removal left is
      # cleared under the lease — and a unit with no row gets a retired one.
      assert :ok = retire_unit(actor, @root, key)
      assert %{state: "retired", current_revision: "rev_1"} = row(draft.id)

      assert {:error, :not_found} =
               Arca.Test.StorageJournal.journal(actor, @root, "local/r/none/9.9.9")

      assert :ok = retire_unit(actor, @root, "local/r/none/9.9.9")

      assert {:ok, []} =
               Arca.Test.StorageJournal.journal(actor, @root, "local/r/none/9.9.9")

      assert {:error, :not_found} =
               StorageUnits.current(actor, @root, "local/r/none/9.9.9")

      # A draft that outlived its lifetime is a dead writer's, and no bar.
      {:ok, revived} = StorageUnits.register_draft(actor, @root, key, "wrt_3")
      age_draft!(revived.id)
      assert :ok = retire_unit(actor, @root, key)
      assert %{state: "retired", draft_writer_token: nil} = row(draft.id)
    end

    test "a removal holds the unit as `retiring` under its token until finish_retire/4", %{
      actor: actor,
      key: key
    } do
      draft = commit!(actor, key, "rev_1")

      assert {:retiring, generation, token} = StorageUnits.stamped_retire(actor, @root, key)
      assert is_integer(generation) and is_binary(token)

      assert %{state: "retiring", current_revision: "rev_1", draft_writer_token: ^token} =
               row(draft.id)

      # Readers see no unit; no writer that cannot tell the deleter is gone
      # lands, nor a commit.
      assert {:error, :not_found} = StorageUnits.current(actor, @root, key)
      assert {:error, :unit_busy} = StorageUnits.register_draft(actor, @root, key, "wrt_2")

      assert {:error, :missing_unit} =
               commit_unit(actor, draft, "rev_1", token, identity("rev_2"))

      assert {:ok, %{state: "retiring"}} = StorageUnits.held(actor, @root, key, token)

      assert {:error, :stale_writer} = StorageUnits.finish_retire(actor, @root, key, "wrt_other")
      assert :ok = StorageUnits.finish_retire(actor, @root, key, token)

      assert %{state: "retired", current_revision: "rev_1", draft_writer_token: nil} =
               row(draft.id)

      assert {:error, :stale_writer} = StorageUnits.finish_retire(actor, @root, key, token)

      # Retired, the unit is the next writer's: the row is reused.
      assert {:ok, %{id: id, state: "draft", current_revision: nil}} =
               StorageUnits.register_draft(actor, @root, key, "wrt_2")

      assert id == draft.id
    end

    test "a removal that is abandoned, or whose deleter died, gives the unit back", %{
      actor: actor,
      key: key
    } do
      draft = commit!(actor, key, "rev_1")
      {:retiring, _generation, token} = StorageUnits.stamped_retire(actor, @root, key)

      # Abandoned: retired, with the pointer kept for the journal.
      assert :ok = StorageUnits.abandon_draft(actor, draft, token)

      assert %{state: "retired", current_revision: "rev_1", draft_writer_token: nil} =
               row(draft.id)

      # Dead: once the deleter's token has outlived the lifetime, a writer
      # takes the unit as a draft with no pointer, and a removal takes it
      # over.
      commit!(actor, key, "rev_2")
      {:retiring, _generation, dead} = StorageUnits.stamped_retire(actor, @root, key)
      age_draft!(draft.id)

      assert {:ok, %{state: "draft", current_revision: nil}} =
               StorageUnits.register_draft(actor, @root, key, "wrt_4")

      assert {:error, :stale_writer} = StorageUnits.finish_retire(actor, @root, key, dead)
      age_draft!(draft.id)
      assert {:retiring, _generation, _token} = StorageUnits.stamped_retire(actor, @root, key)
    end

    test "current_under/2 answers the committed pointers of one root, by key", %{
      actor: actor,
      key: key
    } do
      commit!(actor, key, "rev_1")
      {:ok, _draft} = StorageUnits.register_draft(actor, @root, key <> "-draft", "wrt_d")
      commit!(actor, key <> "-gone", "rev_g")
      :ok = retire_unit(actor, @root, key <> "-gone")

      {:ok, _} = StorageUnits.register_draft(actor, "aqua", "crew/scribe.md", "wrt_a")

      assert {:ok, pointers} = StorageUnits.current_under(actor, @root)
      assert %{^key => %{current_revision: "rev_1"}} = pointers
      refute Map.has_key?(pointers, key <> "-draft")
      refute Map.has_key?(pointers, key <> "-gone")
      refute Map.has_key?(pointers, "crew/scribe.md")
    end
  end

  describe "tenancy" do
    test "another athanor sees no row, takes no draft and commits nothing", %{
      actor: actor,
      other: other,
      key: key
    } do
      draft = commit!(actor, key, "rev_1")

      assert {:error, :not_found} = StorageUnits.current(other, @root, key)
      assert {:ok, pointers} = StorageUnits.current_under(other, @root)
      refute Map.has_key?(pointers, key)

      # The other athanor's removal makes and retires a row of its own, and
      # leaves this athanor's unit as it stands.
      assert :ok = retire_unit(other, @root, key)
      assert %{state: "committed", current_revision: "rev_1"} = row(draft.id)
      assert {:ok, %{current_revision: "rev_1"}} = StorageUnits.current(actor, @root, key)

      # A row handed across is still the other athanor's.
      {:ok, held} = StorageUnits.register_draft(actor, @root, key, "wrt_2")

      assert {:error, :missing_unit} =
               commit_unit(other, held, "rev_1", "wrt_2", identity("rev_theirs"))

      assert :ok = StorageUnits.abandon_draft(other, held, "wrt_2")
      assert row(draft.id).draft_writer_token == "wrt_2"

      # The same key is its own unit in the other athanor.
      assert {:ok, %{id: theirs}} = StorageUnits.register_draft(other, @root, key, "wrt_b")
      refute theirs == draft.id
      assert {:ok, %{current_revision: "rev_1"}} = StorageUnits.current(actor, @root, key)
    end

    test "an actor with no athanor is refused, and registers nothing", %{key: key} do
      nobody = %Prima.Actor{
        instance: Arca.Test.Actor.instance(),
        athanor_id: nil,
        user_id: "usr_x"
      }

      unit = %StorageUnit{id: "unit_x", athanor_id: "ath_a", root: @root, unit_key: key}

      assert {:error, :no_athanor} = StorageUnits.register_draft(nobody, @root, key, "wrt_1")
      assert {:error, :no_athanor} = StorageUnits.abandon_draft(nobody, unit, "wrt_1")
      assert {:error, :no_athanor} = StorageUnits.current(nobody, @root, key)
      assert {:error, :no_athanor} = StorageUnits.current_under(nobody, @root)
      assert {:error, :no_athanor} = retire_unit(nobody, @root, key)

      assert {:error, :no_athanor} =
               commit_unit(nobody, unit, nil, "wrt_1", identity("rev_1"))

      # And an empty athanor is no athanor.
      blank = %Prima.Actor{instance: Arca.Test.Actor.instance(), athanor_id: ""}
      assert {:error, :no_athanor} = StorageUnits.register_draft(blank, @root, key, "wrt_1")

      assert {:error, :not_found} = StorageUnits.current(actor("ath_a"), @root, key)
    end
  end

  # The pointer move as a writer makes it, answering what moved and not
  # the projection generation.
  defp commit_unit(actor, unit, expected, token, identity) do
    case StorageUnits.stamped_commit(actor, unit, expected, token, identity) do
      {:committed, _generation} -> :committed
      refusal -> refusal
    end
  end

  # An athanor of its own for a case that takes a provisioning claim.
  defp claim_actor,
    do: actor("ath_claim_#{System.unique_integer([:positive])}")

  # The live slot of another server, written straight to the lease row,
  # as `Arca.ProvisioningClaimsTest` writes its member's.
  defp foreign_slot! do
    node = "node-far-#{System.unique_integer([:positive])}"
    now = Arca.ServerMetaStorage.now!()

    row = %{
      id: 1,
      node: node,
      owner: "boot_far",
      generation: 1,
      fence: 1,
      lease_until: DateTime.add(now, 60_000, :millisecond),
      taken_at: now,
      release: "0.0.0-test",
      inserted_at: now,
      updated_at: now
    }

    {1, _} = Arca.Repo.insert_all(Arca.Schemas.Lease, [row])
    %{node: node, owner: row.owner, generation: 1, fence: 1}
  end

  # A unit's drop with nothing between its two steps, as the overlay's
  # delete takes them.
  defp retire_unit(actor, root, key) do
    case StorageUnits.stamped_retire(actor, root, key) do
      {:retiring, _generation, token} -> StorageUnits.finish_retire(actor, root, key, token)
      refusal -> refusal
    end
  end
end
