# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.TenantTablesTest do
  @moduledoc """
  `Arca.Test.TenantTables.delete_all_for/1`, over `Arca.TenantTables`'
  roster, removes every row an athanor owns
  from the tables its writers fill, and no other athanor's. Each case
  writes its rows through the table's own writer, purges one athanor and
  reads both back; the outbox's rows, the guest objects' generation
  rows and a frame's state rows, whose writers come later, are written
  straight to their tables.

  The roster's drift against the live schema is
  `apps/cyfr/test/arca/schema_baseline_test.exs`'s; here, the boot check
  of that drift (`verify_roster!/1`) is driven to fail both ways.
  """

  # Takes a member slot by writing its lease row; the slot is the case's own.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.FencedPublication
  alias Arca.FencedPublication.Change

  alias Arca.Schemas.{
    Lease,
    ConsumerReceipt,
    FencedDocument,
    FrameState,
    FencedDocumentFloor,
    Message,
    ObjectGeneration,
    ObjectRevision,
    OutboxRecord,
    SharedThreadMember,
    StorageStaging,
    Thread
  }

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  describe "the roster is closed" do
    test "the check raises when a table carrying athanor_id is left off" do
      omitted = "vault_entries"
      assert omitted in Arca.TenantTables.athanor_scoped_tables()

      assert_raise RuntimeError, ~r/#{omitted}/, fn ->
        Arca.TenantTables.verify_roster!(Arca.TenantTables.roster() -- [omitted])
      end
    end

    test "the check raises when the roster names a table the schema dropped" do
      assert_raise RuntimeError, ~r/no_such_table/, fn ->
        Arca.TenantTables.verify_roster!(["no_such_table" | Arca.TenantTables.roster()])
      end
    end

    test "webhook_deliveries is reached through its parent, not by athanor_id" do
      # It has no `athanor_id` of its own, so the roster cannot cover it;
      # relying on ON DELETE CASCADE would be relying on
      # `PRAGMA foreign_keys` being on.
      assert {"webhook_deliveries", :webhook_id, "webhooks"} in Arca.TenantTables.by_parent()
      refute "webhook_deliveries" in Arca.TenantTables.athanor_scoped_tables()
    end
  end

  test "an athanor's fenced documents, their staging and its revision floor go with it" do
    slot = slot!()
    [purged, kept] = for _ <- 1..2, do: actor()

    for actor <- [purged, kept] do
      assert {:ok, 1} = publish(actor, "kept.md", 0, slot)
      assert {:ok, 1} = publish(actor, "gone.md", 0, slot)
      assert {:ok, 2} = publish(actor, "gone.md", 1, slot)
      assert :ok = FencedPublication.remove(actor.instance, removal(actor, "gone.md"), 2, slot)
      assert %{documents: 1, floor: [2]} = rows(actor)
    end

    assert {:ok, counts} = Arca.Test.TenantTables.delete_all_for(purged)
    assert counts["fenced_documents"] == 1
    assert counts["fenced_document_floors"] == 1
    assert counts["storage_staging"] == 3

    assert %{documents: 0, staging: 0, floor: []} = rows(purged)
    assert %{documents: 1, staging: 3, floor: [2]} = rows(kept)
  end

  test "an athanor's outbox records and its consumers' receipts go with it" do
    [purged, kept] = for _ <- 1..2, do: actor()
    now = DateTime.utc_now()

    for %Prima.Actor{athanor_id: athanor_id} <- [purged, kept] do
      source = %{
        source_kind: "schedule_occurrence",
        source_id: "occ_#{System.unique_integer([:positive])}",
        source_revision: "1"
      }

      {1, _} =
        Arca.Repo.insert_all(OutboxRecord, [
          Map.merge(source, %{
            kind: "schedule_outcome",
            athanor_id: athanor_id,
            snapshot: "{}",
            inserted_at: now
          })
        ])

      {1, _} =
        Arca.Repo.insert_all(ConsumerReceipt, [
          Map.merge(source, %{
            consumer: "schedule_notes",
            athanor_id: athanor_id,
            outcome: "applied",
            inserted_at: now
          })
        ])
    end

    assert {:ok, counts} = Arca.Test.TenantTables.delete_all_for(purged)
    assert counts["outbox_records"] == 1
    assert counts["consumer_receipts"] == 1

    assert outbox_rows(purged) == %{records: 0, receipts: 0}
    assert outbox_rows(kept) == %{records: 1, receipts: 1}
  end

  test "an athanor's guest object revisions and generations go with it" do
    [purged, kept] = for _ <- 1..2, do: actor()
    now = DateTime.utc_now()

    for %Prima.Actor{athanor_id: athanor_id} <- [purged, kept] do
      {2, _} =
        Arca.Repo.insert_all(ObjectRevision, [
          %{
            athanor_id: athanor_id,
            path: "data/a.txt",
            generation: 2,
            settled_generation: 2,
            read_threads: "[]",
            deleted: false,
            deleted_at_generation: nil,
            settled_at: now
          },
          %{
            athanor_id: athanor_id,
            path: "data/b.txt",
            generation: 1,
            settled_generation: nil,
            read_threads: "[]",
            deleted: false,
            deleted_at_generation: nil,
            settled_at: nil
          }
        ])

      {3, _} =
        Arca.Repo.insert_all(ObjectGeneration, [
          %{
            athanor_id: athanor_id,
            path: "data/a.txt",
            generation: 1,
            bytes: 3,
            read_threads: "[]",
            marked_at: now
          },
          %{
            athanor_id: athanor_id,
            path: "data/a.txt",
            generation: 2,
            bytes: 5,
            read_threads: "[]",
            marked_at: now
          },
          %{
            athanor_id: athanor_id,
            path: "data/b.txt",
            generation: 1,
            bytes: 7,
            read_threads: "[]",
            marked_at: now
          }
        ])
    end

    assert {:ok, counts} = Arca.Test.TenantTables.delete_all_for(purged)
    assert counts["object_revisions"] == 2
    assert counts["object_generations"] == 3

    assert object_rows(purged) == %{revisions: 0, generations: 0}
    assert object_rows(kept) == %{revisions: 2, generations: 3}
  end

  test "an athanor's own threads go with it, and the shared thread and the pair its person sits in stay whole" do
    [purged, kept] = for _ <- 1..2, do: person()
    server = Arca.Test.Actor.platform()

    for actor <- [purged, kept], _ <- 1..2 do
      {:ok, own} = Arca.Test.Days.thread(actor)

      {:ok, _} =
        Arca.ThreadStorage.append(actor, own.id, %{
          author: actor.user_id,
          sent_by: "person",
          content: "mine"
        })
    end

    {:ok, shared} =
      Arca.SharedThreads.create(server, %{title: "Plans", created_by: purged.user_id})

    {:ok, _} = Arca.SharedThreadMembers.seat(server, shared.id, kept.user_id, purged.user_id)
    for person <- [purged.user_id, kept.user_id], do: Arca.Test.People.admit!(person)
    {:ok, {:made, pair}} = Arca.SharedThreads.pair(server, purged.user_id, kept.user_id)

    for thread <- [shared, pair], %Prima.Actor{user_id: author} <- [purged, kept] do
      {:ok, _} = Arca.SharedMessages.append(server, thread.id, %{author: author, content: "ours"})
    end

    together = [shared.id, pair.id]
    assert shared_rows(together) == %{threads: 2, messages: 4, members: 4}

    assert {:ok, counts} = Arca.Test.TenantTables.delete_all_for(purged)
    assert counts["threads"] == 2
    assert counts["messages"] == 2

    assert own_rows(purged) == %{threads: 0, messages: 0}
    assert own_rows(kept) == %{threads: 2, messages: 2}
    assert shared_rows(together) == %{threads: 2, messages: 4, members: 4}
  end

  test "an athanor's state goes with it, and a shared thread's, which holds no athanor, stays" do
    [purged, kept] = for _ <- 1..2, do: person()
    shared = "sth_tt_#{System.unique_integer([:positive])}"

    rows =
      for %Prima.Actor{athanor_id: athanor_id} <- [purged, kept],
          scope <- ["daily:" <> athanor_id, "thr_tt_#{System.unique_integer([:positive])}"] do
        state_row(scope, athanor_id)
      end

    # A shared thread's scope: its rows name no athanor, and the table
    # takes them.
    shared_rows = for key <- ["", "board"], do: %{state_row(shared, nil) | key: key}

    assert {6, _} = Arca.Repo.insert_all(FrameState, rows ++ shared_rows)

    assert {:ok, counts} = Arca.Test.TenantTables.delete_all_for(purged)
    assert counts["frame_state"] == 2

    assert state_rows(purged.athanor_id) == 0
    assert state_rows(kept.athanor_id) == 2

    assert Arca.Repo.aggregate(from(s in FrameState, where: s.scope == ^shared), :count) == 2
  end

  # ---- helpers ---------------------------------------------------------------

  defp state_row(scope, athanor_id) do
    %{
      scope: scope,
      key: "note",
      athanor_id: athanor_id,
      value: ~s("hello"),
      revision: 1,
      by: "usr_tt",
      by_kind: "person",
      updated_at: DateTime.utc_now()
    }
  end

  defp state_rows(athanor_id),
    do: Arca.Repo.aggregate(from(s in FrameState, where: s.athanor_id == ^athanor_id), :count)

  defp actor,
    do: Arca.Test.Actor.local(athanor_id: "ath_tt_#{System.unique_integer([:positive])}")

  # A person's caller in an athanor of their own, as a shared thread seats.
  defp person do
    Arca.Test.Actor.local(
      athanor_id: "ath_tt_#{System.unique_integer([:positive])}",
      # A person admitted here: a pair is made only of two.
      user_id: Arca.Test.Shares.person!().id
    )
  end

  defp publish(actor, key, revision_read, slot) do
    {:ok, staged} = Arca.Storage.stage(actor, "attempt-#{System.unique_integer()}", key)

    FencedPublication.publish(
      actor.instance,
      %Change{resource: {:document, actor.athanor_id, key}, staged: staged},
      revision_read,
      slot
    )
  end

  defp removal(actor, key), do: %Change{resource: {:document, actor.athanor_id, key}}

  defp rows(%Prima.Actor{athanor_id: athanor_id}) do
    %{
      documents:
        Arca.Repo.aggregate(from(d in FencedDocument, where: d.athanor_id == ^athanor_id), :count),
      staging:
        Arca.Repo.aggregate(from(s in StorageStaging, where: s.athanor_id == ^athanor_id), :count),
      floor:
        Arca.Repo.all(
          from(f in FencedDocumentFloor, where: f.athanor_id == ^athanor_id, select: f.floor)
        )
    }
  end

  defp object_rows(%Prima.Actor{athanor_id: athanor_id}) do
    %{
      revisions:
        Arca.Repo.aggregate(from(r in ObjectRevision, where: r.athanor_id == ^athanor_id), :count),
      generations:
        Arca.Repo.aggregate(
          from(g in ObjectGeneration, where: g.athanor_id == ^athanor_id),
          :count
        )
    }
  end

  defp own_rows(%Prima.Actor{athanor_id: athanor_id}) do
    %{
      threads: Arca.Repo.aggregate(from(t in Thread, where: t.athanor_id == ^athanor_id), :count),
      messages:
        Arca.Repo.aggregate(from(m in Message, where: m.athanor_id == ^athanor_id), :count)
    }
  end

  # A shared thread's or a pair's rows: the threads, their lines and their
  # people, none of which an athanor holds.
  defp shared_rows(thread_ids) do
    %{
      threads: Arca.Repo.aggregate(from(t in Thread, where: t.id in ^thread_ids), :count),
      messages:
        Arca.Repo.aggregate(from(m in Message, where: m.thread_id in ^thread_ids), :count),
      members:
        Arca.Repo.aggregate(
          from(m in SharedThreadMember, where: m.thread_id in ^thread_ids),
          :count
        )
    }
  end

  defp outbox_rows(%Prima.Actor{athanor_id: athanor_id}) do
    %{
      records:
        Arca.Repo.aggregate(from(r in OutboxRecord, where: r.athanor_id == ^athanor_id), :count),
      receipts:
        Arca.Repo.aggregate(
          from(r in ConsumerReceipt, where: r.athanor_id == ^athanor_id),
          :count
        )
    }
  end

  # A member slot of this case's own, written straight to its row.
  defp slot! do
    node = "node-tt-#{System.unique_integer([:positive])}"
    now = Arca.ServerMetaStorage.now!()

    row = %{
      id: 1,
      node: node,
      owner: node <> "#boot_a",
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
end
