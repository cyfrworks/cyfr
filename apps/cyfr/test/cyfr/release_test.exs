# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.ReleaseTest do
  # The release task sees the same migrations the boot path runs; on a
  # current schema there is nothing pending.
  use ExUnit.Case, async: false

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  test "the test database is current — nothing pending" do
    assert Cyfr.Release.pending() == []
  end

  test "migrate/0 on a current schema is a no-op that returns :ok" do
    assert :ok = Cyfr.Release.migrate()
  end

  # `cyfr update` reads the file's lease with the server stopped and goes
  # on only on an empty answer. The suite's own opening holds no lease, so
  # the row is the case's own, rolled back with it.
  describe "live_slots/0" do
    test "answers the lease while it stands on the database clock, and nothing once it lapsed" do
      node = "node-live-slots-#{System.unique_integer([:positive])}"
      now = Arca.ServerMetaStorage.now!()
      until = DateTime.add(now, 60_000, :millisecond)
      slot!(node, "1.2.3", until, now)

      slots = Cyfr.Release.live_slots()

      assert slots == [
               %{
                 node: node,
                 owner: node <> "#boot",
                 release: "1.2.3",
                 lease_until: DateTime.to_iso8601(until)
               }
             ]

      # What `cyfr update` reads it through.
      assert [%{"node" => ^node, "release" => "1.2.3"}] =
               slots |> JSON.encode!() |> JSON.decode!()

      {1, _} =
        Arca.Repo.update_all(Arca.Schemas.Lease,
          set: [lease_until: DateTime.add(now, -1_000, :millisecond)]
        )

      assert Cyfr.Release.live_slots() == []
    end

    test "a file whose opening stopped answers none" do
      now = Arca.ServerMetaStorage.now!()

      # A clean stop leaves the row with its lease run out
      # (`Arca.ControlPlane.release/0`).
      slot!("node-live-slots-#{System.unique_integer([:positive])}", "1.2.3", now, now)

      assert Cyfr.Release.live_slots() == []
    end
  end

  # `cyfr restore` declares a restore with the server stopped; the next
  # opening's step before its gate consumes it
  # (`Cyfr.Instances.Owner.declare_restore/0`).
  describe "mark_restore/0" do
    test "declares one restore, which a second run answers again" do
      restore_id = Cyfr.Release.mark_restore()
      assert is_binary(restore_id)
      assert Cyfr.Release.mark_restore() == restore_id
      assert {:ok, ^restore_id} = Arca.ServerMetaStorage.get("restore_pending")
    end

    test "the boot's step consumes it before the gate, once, and then finds none" do
      restore_id = Cyfr.Release.mark_restore()

      assert :ok = Cyfr.Instances.Owner.declare_restore()
      assert {:error, :not_found} = Arca.ServerMetaStorage.get("restore_pending")

      # The next opening runs the step again: no marker, nothing applied.
      assert :ok = Cyfr.Instances.Owner.declare_restore()

      assert {:error, :not_found} = Arca.ServerMetaStorage.get("restore_pending")

      assert is_binary(restore_id)
    end

    # The transition revokes every active share on the server, and the
    # step announces each once it committed, before the gate opens, so the
    # recipients' pages read what they are offered again. No person acts.
    test "the boot's step announces every share the restore revoked, once" do
      terry = Arca.Test.Shares.owner!()
      share = Arca.Test.Shares.share!(terry.actor, Arca.Test.Shares.entry!(terry.actor).id)
      _restore_id = Cyfr.Release.mark_restore()

      Sanctum.Test.ShareAnnouncements.listen()
      assert :ok = Cyfr.Instances.Owner.declare_restore()

      share_id = share.id

      assert_receive {:share_announced, :revoked,
                      %{share_id: ^share_id, kind: :revoked, user_id: nil}}

      refute_receive {:share_announced, _kind, %{share_id: ^share_id}}, 100
      assert Arca.Test.Shares.share_status(terry.actor, share.id) == "revoked"
    end

    test "a step whose transition fails refuses the boot and keeps the marker" do
      restore_id = Cyfr.Release.mark_restore()
      name = "release_restore_fail"

      Arca.Repo.query!(
        "CREATE TRIGGER #{name} BEFORE DELETE ON server_meta " <>
          "BEGIN SELECT RAISE(ABORT, 'injected failure'); END"
      )

      assert {:error, {:restore_refused, :database_error}} =
               Cyfr.Instances.Owner.declare_restore()

      assert {:ok, ^restore_id} = Arca.ServerMetaStorage.get("restore_pending")
    end
  end

  defp slot!(node, release, lease_until, now) do
    {1, _} =
      Arca.Repo.insert_all(Arca.Schemas.Lease, [
        %{
          id: 1,
          node: node,
          owner: node <> "#boot",
          generation: 1,
          fence: 1,
          lease_until: lease_until,
          taken_at: now,
          release: release,
          inserted_at: now,
          updated_at: now
        }
      ])
  end

  # A task runs in `bin/cyfr eval`, where no application start installs the
  # filter: the task installs it, ahead of Logger's translator.
  test "a release task installs the log filter" do
    _ = :logger.remove_primary_filter(:prima_log_filter)
    on_exit(fn -> :ok = Prima.LogFilter.install() end)

    assert Cyfr.Release.pending() == []

    filters = Enum.map(:logger.get_primary_config().filters, &elem(&1, 0))
    assert :prima_log_filter in filters

    assert Enum.find_index(filters, &(&1 == :prima_log_filter)) <
             Enum.find_index(filters, &(&1 == :logger_translator))
  end
end
