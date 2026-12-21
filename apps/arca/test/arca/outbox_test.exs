# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.OutboxTest do
  @moduledoc """
  The outbox and its receipts: a record is one row per source, revision
  and kind, a receipt one row per consumer, source and revision, a
  receipt lands only under its consumer's live claim, and a record is
  pruned only once every consumer of its kind receipted it, the
  athanor's value after the newest of those receipts, with them.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.{ConsumerReceipts, JobClaims, Outbox}
  alias Arca.Schemas.{ConsumerReceipt, JobClaim, OutboxRecord}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    n = System.unique_integer([:positive])
    {:ok, athanor: "ath_outbox_#{n}", neighbour: "ath_outbox_n_#{n}"}
  end

  defp actor(athanor), do: Arca.Test.Actor.in_athanor(athanor)

  defp record(athanor, attrs \\ %{}) do
    occurrence =
      Map.merge(
        %{
          id: "occ_#{System.unique_integer([:positive])}",
          athanor_id: athanor,
          scheduled_for: ~U[2026-10-16 12:00:00.000000Z],
          execution_id: "exec_1",
          note_revision_read: nil
        },
        attrs
      )

    Prima.OutboxRecord.schedule_outcome(%{
      occurrence: occurrence,
      schedule: %{
        id: "sched_1",
        updated_at: ~U[2026-10-16 12:00:01.000001Z]
      },
      keep: {true, "nightly"},
      output: %{"rows" => 42}
    })
  end

  defp receipt(record, outcome),
    do:
      record
      |> Prima.OutboxRecord.source()
      |> Map.merge(%{consumer: "schedule_notes", outcome: outcome})

  defp pending(athanor), do: Outbox.pending(actor(athanor), "schedule_notes", "schedule_outcome")

  defp claim!(athanor, owner \\ "owner_outbox") do
    {:ok, claim} =
      JobClaims.claim(Arca.Test.SuiteBoot.instance(), "schedule_notes", athanor, owner, 60_000)

    claim
  end

  describe "a record" do
    test "is written once per source, revision and kind, and read back as it was recorded", %{
      athanor: athanor
    } do
      record = record(athanor)
      assert :ok = Outbox.put!(actor(athanor), record)
      assert {:error, :exists} = Outbox.put!(actor(athanor), record)

      assert {:ok, [read]} = pending(athanor)

      assert read == %{
               record
               | snapshot: Map.reject(record.snapshot, fn {_k, v} -> is_nil(v) end)
             }

      assert read.snapshot["note_revision_read"] == "absent"
      assert read.snapshot["output"] == ~s({"rows":42})
      assert read.source_revision == "2026-10-16T12:00:01.000001Z"
      assert Prima.OutboxRecord.note_revision_read(read) == :absent
    end

    test "of another occurrence is another record, whatever the schedule's revision", %{
      athanor: athanor
    } do
      assert :ok = Outbox.put!(actor(athanor), record(athanor))
      assert :ok = Outbox.put!(actor(athanor), record(athanor, %{note_revision_read: 4}))
      assert {:ok, [_, second]} = pending(athanor)
      assert Prima.OutboxRecord.note_revision_read(second) == 4
    end

    test "is put only in its own athanor", %{athanor: athanor, neighbour: neighbour} do
      assert_raise ArgumentError, fn -> Outbox.put!(actor(neighbour), record(athanor)) end

      assert_raise ArgumentError, fn ->
        Outbox.put!(%{actor(athanor) | athanor_id: nil}, record(athanor))
      end

      assert {:ok, []} = pending(athanor)
      assert {:ok, []} = pending(neighbour)
    end

    test "is pending in its athanor alone, until its consumer receipts it", %{
      athanor: athanor,
      neighbour: neighbour
    } do
      record = record(athanor)
      :ok = Outbox.put!(actor(athanor), record)

      assert {:ok, [_]} = pending(athanor)
      assert {:ok, []} = pending(neighbour)

      assert {:ok, athanors} =
               Outbox.pending_athanors(
                 Arca.Test.SuiteBoot.instance(),
                 "schedule_notes",
                 "schedule_outcome"
               )

      assert athanor in athanors and neighbour not in athanors

      assert :ok =
               ConsumerReceipts.record(
                 actor(athanor),
                 claim!(athanor),
                 :none,
                 receipt(record, "applied")
               )

      assert {:ok, []} = pending(athanor)

      assert {:ok, athanors} =
               Outbox.pending_athanors(
                 Arca.Test.SuiteBoot.instance(),
                 "schedule_notes",
                 "schedule_outcome"
               )

      refute athanor in athanors
    end
  end

  describe "the CYFR's wake time" do
    test "is now while a record is pending for a consumer, and none once every one receipted it",
         %{athanor: athanor} do
      instance = Arca.Test.SuiteBoot.instance()
      assert Outbox.wake_at(instance) == nil

      record = record(athanor)
      :ok = Outbox.put!(actor(athanor), record)

      before = DateTime.utc_now()
      assert %DateTime{} = woken = Outbox.wake_at(instance)
      assert DateTime.compare(woken, before) != :lt
      assert DateTime.compare(woken, DateTime.utc_now()) != :gt

      :ok =
        ConsumerReceipts.record(
          actor(athanor),
          claim!(athanor),
          :none,
          receipt(record, "applied")
        )

      assert Outbox.wake_at(instance) == nil
    end
  end

  describe "the consumers" do
    test "are schedule_notes, crew_delivery and brain_cleanup" do
      assert Enum.sort(Outbox.all_consumers()) ==
               ["brain_cleanup", "crew_delivery", "schedule_notes"]
    end

    test "of a crew record find it pending until crew_delivery receipts it", %{athanor: athanor} do
      at = ~U[2026-11-05 12:00:00.000001Z]

      records = [
        Prima.OutboxRecord.crew_request(%{
          athanor_id: athanor,
          request_id: "msg_#{System.unique_integer([:positive])}",
          inserted_at: at,
          room_thread_id: "thr_room",
          member: "reviewer",
          task: "read the diff",
          tools: nil,
          options: %{},
          person_id: "usr_1",
          origin: :interactive
        }),
        Prima.OutboxRecord.crew_reply(%{
          athanor_id: athanor,
          turn_id: "turn_#{System.unique_integer([:positive])}",
          ended_at: at,
          asking_thread_id: "thr_room",
          request_ids: ["msg_1"],
          member: "reviewer",
          outcome: "done",
          text: "which branch?",
          person_id: "usr_1",
          origin: :interactive
        })
      ]

      for record <- records do
        assert :ok = Outbox.put!(actor(athanor), record)
        assert {:ok, [read]} = Outbox.pending(actor(athanor), "crew_delivery", record.kind)

        assert read == %{
                 record
                 | snapshot: Map.reject(record.snapshot, fn {_k, v} -> is_nil(v) end)
               }

        assert :ok =
                 ConsumerReceipts.put!(
                   actor(athanor),
                   record
                   |> Prima.OutboxRecord.source()
                   |> Map.merge(%{consumer: "crew_delivery", outcome: "applied"})
                 )

        assert {:ok, []} = Outbox.pending(actor(athanor), "crew_delivery", record.kind)
      end
    end
  end

  describe "a receipt" do
    setup %{athanor: athanor} do
      record = record(athanor)
      :ok = Outbox.put!(actor(athanor), record)
      {:ok, record: record}
    end

    test "is written once per consumer, source and revision", %{athanor: athanor, record: record} do
      claim = claim!(athanor)

      assert :ok =
               ConsumerReceipts.record(actor(athanor), claim, :none, receipt(record, "conflict"))

      assert {:error, :receipted} =
               ConsumerReceipts.record(actor(athanor), claim, :none, receipt(record, "applied"))

      assert {:ok, "conflict"} =
               ConsumerReceipts.outcome(
                 actor(athanor),
                 "schedule_notes",
                 Prima.OutboxRecord.source(record)
               )
    end

    test "holds only the four outcomes and the declared consumers", %{
      athanor: athanor,
      record: record
    } do
      assert ConsumerReceipts.outcomes() == ~w(applied superseded conflict refused)

      assert_raise ArgumentError, fn ->
        ConsumerReceipts.put!(actor(athanor), receipt(record, "bogus"))
      end

      assert_raise ArgumentError, fn ->
        ConsumerReceipts.put!(actor(athanor), %{receipt(record, "applied") | consumer: "memory"})
      end
    end

    test "by a member whose slot ran out writes nothing, its claim standing", %{
      athanor: athanor,
      record: record
    } do
      slot = slot!()

      assert :ok =
               ConsumerReceipts.record(
                 actor(athanor),
                 claim!(athanor),
                 slot,
                 receipt(record, "conflict")
               )

      other = record(athanor)
      :ok = Outbox.put!(actor(athanor), other)
      expire_slot!(slot)

      assert {:error, :not_owner} =
               ConsumerReceipts.record(
                 actor(athanor),
                 claim!(athanor),
                 slot,
                 receipt(other, "conflict")
               )

      assert :none =
               ConsumerReceipts.outcome(
                 actor(athanor),
                 "schedule_notes",
                 Prima.OutboxRecord.source(other)
               )
    end

    for loss <- [:lapsed, :taken] do
      test "under a claim #{loss} writes nothing", %{athanor: athanor, record: record} do
        claim = claim!(athanor)
        lose!(athanor, unquote(loss))

        assert unquote(loss) ==
                 ConsumerReceipts.record(actor(athanor), claim, :none, receipt(record, "applied"))

        assert :none =
                 ConsumerReceipts.outcome(
                   actor(athanor),
                   "schedule_notes",
                   Prima.OutboxRecord.source(record)
                 )
      end
    end
  end

  describe "a try's place" do
    test "is its athanor's own: another athanor's for the same consumer, source and revision is a row of its own, and a receipt clears its athanor's alone",
         %{athanor: athanor, neighbour: neighbour} do
      source = %{source_kind: "thread", source_id: "thread_placed", source_revision: "r1"}
      ours = %{thread_id: "thread_ours", message_id: "msg_rpt_1"}
      theirs = %{thread_id: "thread_theirs", message_id: "msg_rpt_1"}

      assert :ok = ConsumerReceipts.place(actor(athanor), "crew_delivery", source, ours)
      assert :ok = ConsumerReceipts.place(actor(neighbour), "crew_delivery", source, theirs)

      assert {:ok, ^ours} = ConsumerReceipts.placed(actor(athanor), "crew_delivery", source)
      assert {:ok, ^theirs} = ConsumerReceipts.placed(actor(neighbour), "crew_delivery", source)

      # A later try in one athanor replaces that athanor's place alone.
      again = %{thread_id: "thread_ours_today", message_id: "msg_rpt_1"}
      assert :ok = ConsumerReceipts.place(actor(athanor), "crew_delivery", source, again)
      assert {:ok, ^again} = ConsumerReceipts.placed(actor(athanor), "crew_delivery", source)
      assert {:ok, ^theirs} = ConsumerReceipts.placed(actor(neighbour), "crew_delivery", source)

      {:ok, :ok} =
        Arca.Repo.transaction(fn ->
          ConsumerReceipts.put!(
            actor(athanor),
            Map.merge(source, %{consumer: "crew_delivery", outcome: "applied"})
          )
        end)

      assert :none = ConsumerReceipts.placed(actor(athanor), "crew_delivery", source)
      assert {:ok, ^theirs} = ConsumerReceipts.placed(actor(neighbour), "crew_delivery", source)
    end
  end

  describe "retention" do
    test "a crew request is pruned once the consumer that delivers it has its receipt", %{
      athanor: athanor
    } do
      at = ~U[2026-11-05 12:00:00.000001Z]

      records = [
        Prima.OutboxRecord.crew_request(%{
          athanor_id: athanor,
          request_id: "msg_#{System.unique_integer([:positive])}",
          inserted_at: at,
          room_thread_id: "thr_room",
          member: "reviewer",
          task: "read the diff",
          tools: nil,
          options: %{},
          person_id: "usr_1",
          origin: :interactive
        }),
        Prima.OutboxRecord.crew_reply(%{
          athanor_id: athanor,
          turn_id: "turn_#{System.unique_integer([:positive])}",
          ended_at: at,
          asking_thread_id: "thr_room",
          request_ids: ["msg_1"],
          member: "reviewer",
          outcome: "done",
          text: "which branch?",
          person_id: "usr_1",
          origin: :interactive
        })
      ]

      {:ok, claim} =
        JobClaims.claim(
          Arca.Test.SuiteBoot.instance(),
          "crew_delivery",
          athanor,
          "crew-holder",
          30_000
        )

      long_ago = DateTime.add(DateTime.utc_now(), -40 * 86_400, :second)
      cutoff = DateTime.add(DateTime.utc_now(), -30 * 86_400, :second)

      for record <- records do
        assert :ok = Outbox.put!(actor(athanor), record)

        receipt =
          Prima.OutboxRecord.source(record)
          |> Map.merge(%{consumer: "crew_delivery", outcome: "applied"})

        assert :ok = ConsumerReceipts.record(actor(athanor), claim, :none, receipt)
        aged!(record, long_ago)
        assert {:ok, 1} = Outbox.prune(actor(athanor), cutoff, false)
        refute row?(record)
      end
    end

    test "prunes a record every consumer receipted, its value after the newest receipt, with its receipts",
         %{athanor: athanor, neighbour: neighbour} do
      done = record(athanor)
      recent = record(athanor)
      waiting = record(athanor)
      theirs = record(neighbour)

      for {who, r} <- [
            {athanor, done},
            {athanor, recent},
            {athanor, waiting},
            {neighbour, theirs}
          ],
          do: :ok = Outbox.put!(actor(who), r)

      :ok =
        ConsumerReceipts.record(actor(athanor), claim!(athanor), :none, receipt(done, "applied"))

      :ok =
        ConsumerReceipts.record(
          actor(athanor),
          claim!(athanor),
          :none,
          receipt(recent, "refused")
        )

      :ok =
        ConsumerReceipts.record(
          actor(neighbour),
          claim!(neighbour),
          :none,
          receipt(theirs, "applied")
        )

      long_ago = DateTime.add(DateTime.utc_now(), -40 * 86_400, :second)
      aged!(done, long_ago)
      aged!(theirs, long_ago)
      # Waiting since long ago, and receipted by nobody: it stays.
      {1, _} =
        Arca.Repo.update_all(
          from(r in OutboxRecord, where: r.source_id == ^waiting.source_id),
          set: [inserted_at: long_ago]
        )

      cutoff = DateTime.add(DateTime.utc_now(), -30 * 86_400, :second)
      assert {:ok, 1} = Outbox.prune(actor(athanor), cutoff, true)
      assert rows(athanor) == 3

      assert {:ok, 1} = Arca.Retention.cleanup(actor(athanor), "outbox_record_days")
      assert rows(athanor) == 2
      refute row?(done)
      assert row?(recent) and row?(waiting) and row?(theirs)
      assert receipts(done) == 0 and receipts(recent) == 1 and receipts(theirs) == 1
    end

    # What a program may still keep of a thread is read from here as the
    # thread is deleted, however long after its removal ended unconfirmed.
    test "keeps a removal that ended refused while its thread stands", %{athanor: athanor} do
      who = actor(athanor)
      {:ok, stands} = Arca.Test.Days.thread(who)
      gone = "thr_gone_#{System.unique_integer([:positive])}"
      long_ago = DateTime.add(DateTime.utc_now(), -40 * 86_400, :second)
      cutoff = DateTime.add(DateTime.utc_now(), -30 * 86_400, :second)

      [refused, applied, went] =
        for {thread, generation, outcome} <- [
              {stands.id, 0, "refused"},
              {stands.id, 1, "applied"},
              {gone, 0, "refused"}
            ] do
          record =
            Prima.OutboxRecord.brain_forget(%{
              athanor_id: athanor,
              thread_id: thread,
              row_id: "mcp_1",
              session: "sess_1",
              generation: generation
            })

          :ok = Outbox.put!(who, record)
          source = Prima.OutboxRecord.source(record)

          ConsumerReceipts.put!(
            who,
            Map.merge(source, %{consumer: "brain_cleanup", outcome: outcome})
          )

          record
        end

      revisions = fn ->
        from(r in OutboxRecord,
          where: r.athanor_id == ^athanor,
          select: {r.source_id, r.source_revision}
        )
        |> Arca.Repo.all()
        |> Enum.sort()
      end

      for table <- [OutboxRecord, Arca.Schemas.ConsumerReceipt],
          do:
            Arca.Repo.update_all(from(r in table, where: r.athanor_id == ^athanor),
              set: [inserted_at: long_ago]
            )

      assert {:ok, 2} = Outbox.prune(who, cutoff, false)
      assert revisions.() == [{stands.id, "0"}]

      assert {:ok, [%{source_revision: "0"}]} =
               Outbox.unsettled(who, "brain_cleanup", "brain_forget")

      assert {:ok, []} = Outbox.pending(who, "brain_cleanup", "brain_forget")

      # Its folder emptied: the removal is settled, and nothing is kept.
      _ = {refused, applied, went}
      :ok = ConsumerReceipts.supersede(who, "brain_cleanup", [Prima.OutboxRecord.source(refused)])
      assert {:ok, []} = Outbox.unsettled(who, "brain_cleanup", "brain_forget")
      assert {:ok, 1} = Outbox.prune(who, cutoff, false)
    end

    # A kind that left the code (a workspace thread's report did) has no
    # consumer to receipt it and nothing to deliver it: its records go by
    # their age, so nothing of a person's stays on file for good.
    test "prunes a record of a kind no consumer lists by its age, the newest of its writing " <>
           "and its receipts, with its receipts",
         %{athanor: athanor, neighbour: neighbour} do
      [delivered, undelivered, lately, young] = for _ <- 1..4, do: record(athanor)
      theirs = record(neighbour)

      for {who, r} <- [
            {athanor, delivered},
            {athanor, undelivered},
            {athanor, lately},
            {athanor, young},
            {neighbour, theirs}
          ],
          do: :ok = Outbox.put!(actor(who), r)

      for r <- [delivered, lately],
          do:
            :ok =
              ConsumerReceipts.record(
                actor(athanor),
                claim!(athanor),
                :none,
                receipt(r, "applied")
              )

      long_ago = DateTime.add(DateTime.utc_now(), -40 * 86_400, :second)
      aged!(delivered, long_ago)

      for r <- [delivered, undelivered, lately, theirs] do
        {1, _} =
          Arca.Repo.update_all(
            from(o in OutboxRecord, where: o.source_id == ^r.source_id),
            set: [inserted_at: long_ago]
          )
      end

      # Their kind is one the code does not know any more.
      {5, _} =
        Arca.Repo.update_all(
          from(o in OutboxRecord, where: o.athanor_id in ^[athanor, neighbour]),
          set: [kind: "a_kind_the_code_does_not_know"]
        )

      refute "a_kind_the_code_does_not_know" in Prima.OutboxRecord.kinds()
      cutoff = DateTime.add(DateTime.utc_now(), -30 * 86_400, :second)
      assert {:ok, 2} = Outbox.prune(actor(athanor), cutoff, true)
      assert rows(athanor) == 4

      assert {:ok, 2} = Arca.Retention.cleanup(actor(athanor), "outbox_record_days")
      refute row?(delivered) or row?(undelivered)
      assert receipts(delivered) == 0
      # Receipted inside the window, written inside it, or another athanor's: kept.
      assert row?(lately) and row?(young) and row?(theirs)
      assert receipts(lately) == 1
    end

    test "is the nineteenth kind, kept 30 days by default" do
      assert Arca.Retention.OutboxRecords in Arca.Retention.kinds()
      assert Arca.Retention.OutboxRecords.key() == "outbox_record_days"
      assert Arca.Retention.OutboxRecords.default() == 30
      assert Arca.Retention.OutboxRecords.unit() == :days
    end
  end

  # A member slot of this case's own, written straight to its row.
  defp slot! do
    node = "node-outbox-#{System.unique_integer([:positive])}"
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

    {1, _} = Arca.Repo.insert_all(Arca.Schemas.Lease, [row])
    %{node: node, owner: row.owner, generation: 1}
  end

  defp expire_slot!(%{node: node}) do
    past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

    {1, _} =
      Arca.Repo.update_all(from(l in Arca.Schemas.Lease, where: l.node == ^node),
        set: [lease_until: past]
      )
  end

  defp aged!(record, at) do
    {1, _} =
      Arca.Repo.update_all(
        from(c in ConsumerReceipt, where: c.source_id == ^record.source_id),
        set: [inserted_at: at]
      )
  end

  defp rows(athanor),
    do: Arca.Repo.aggregate(from(r in OutboxRecord, where: r.athanor_id == ^athanor), :count)

  defp row?(record),
    do: Arca.Repo.exists?(from(r in OutboxRecord, where: r.source_id == ^record.source_id))

  defp receipts(record),
    do:
      Arca.Repo.aggregate(
        from(c in ConsumerReceipt, where: c.source_id == ^record.source_id),
        :count
      )

  defp lose!(athanor, :lapsed) do
    past = DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)

    {1, _} =
      Arca.Repo.update_all(
        from(c in JobClaim, where: c.kind == "schedule_notes" and c.key == ^athanor),
        set: [lease_until: past]
      )
  end

  defp lose!(athanor, :taken) do
    {1, _} =
      Arca.Repo.update_all(
        from(c in JobClaim, where: c.kind == "schedule_notes" and c.key == ^athanor),
        set: [owner: "boot_peer"],
        inc: [fence: 1]
      )
  end
end
