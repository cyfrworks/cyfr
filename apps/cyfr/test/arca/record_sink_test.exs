# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.RecordSinkTest do
  # async: false — flips the sink out of inline mode for the duration.
  use ExUnit.Case, async: false

  alias Arca.RecordSink

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    Application.put_env(:arca, :record_sink_inline, false)
    on_exit(fn -> Application.put_env(:arca, :record_sink_inline, true) end)
    :ok
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp policy_attrs(overrides) do
    Map.merge(
      %{
        id: Prima.UUID7.generate_id("plog"),
        user_id: "u1",
        athanor_id: "ath_a",
        timestamp: DateTime.utc_now(),
        event_type: "allowed_probe",
        decision: "allowed",
        entry_ref: "r:local.x:1.0.0"
      },
      overrides
    )
  end

  test "queued rows land on flush, in one batch" do
    ids = for _ <- 1..5, do: Prima.UUID7.generate_id("plog")

    for id <- ids,
        do: :ok = RecordSink.enqueue(instance(), {:policy_log, policy_attrs(%{id: id})})

    # Nothing is written until the sink drains.
    :ok = RecordSink.flush(instance())

    {:ok, rows} = Arca.PolicyLog.list(Prima.Actor.in_athanor(instance(), "ath_a"), limit: 100)
    assert Enum.all?(ids, fn id -> Enum.any?(rows, &(&1.id == id)) end)
  end

  test "an invalid row is dropped without taking the batch with it" do
    good = Prima.UUID7.generate_id("plog")
    :ok = RecordSink.enqueue(instance(), {:policy_log, policy_attrs(%{id: good})})
    :ok = RecordSink.enqueue(instance(), {:policy_log, %{id: "plog_bad"}})
    :ok = RecordSink.flush(instance())

    {:ok, rows} = Arca.PolicyLog.list(Prima.Actor.in_athanor(instance(), "ath_a"), limit: 100)
    assert Enum.any?(rows, &(&1.id == good))
    refute Enum.any?(rows, &(&1.id == "plog_bad"))
  end

  test "vault touches are deduplicated into one update per entry" do
    {:ok, entry} =
      Arca.VaultStorage.put(Prima.Actor.in_athanor(instance(), "ath_a"), %{
        name: "sink-probe",
        kind: "api_key",
        status: "active",
        sealed_payload: <<4, 2, "k1", 0>>,
        destination: ~s({"hosts":["fixture.test"],"scheme":"https"})
      })

    actor = Prima.Actor.in_athanor(instance(), "ath_a")

    assert entry.last_used_at == nil
    for _ <- 1..3, do: :ok = Arca.VaultStorage.touch_last_used(actor, entry.id)
    :ok = RecordSink.flush(instance())

    {:ok, touched} = Arca.VaultStorage.get(actor, entry.id)
    assert %DateTime{} = touched.last_used_at
  end

  test "inline mode writes in the caller" do
    Application.put_env(:arca, :record_sink_inline, true)
    id = Prima.UUID7.generate_id("plog")
    :ok = RecordSink.enqueue(instance(), {:policy_log, policy_attrs(%{id: id})})

    assert {:ok, sink_rows} =
             Arca.PolicyLog.list(Prima.Actor.in_athanor(instance(), "ath_a"), limit: 100)

    assert Enum.any?(sink_rows, &(&1.id == id))
  end

  # The sink starts after the repo (`Cyfr.ApplicationTest` pins that), so
  # it stops before it and `terminate/2` writes what it still holds
  # through a pool that is still open. A row buffered at shutdown is not
  # lost; only casts left in the mailbox are, which is the write-behind's
  # stated cost.
  test "a row still buffered at shutdown is drained by terminate/2, not lost" do
    id = Prima.UUID7.generate_id("plog")
    pid = Arca.Instance.whereis(instance(), Arca.RecordSink)

    :ok = RecordSink.flush(instance())
    :ok = RecordSink.enqueue(instance(), {:policy_log, policy_attrs(%{id: id})})

    # `:sys.get_state/1` is answered after the cast ahead of it, so the
    # row is in this process's buffer and no drain has run: what follows
    # is about terminate/2 and not about the flush timer.
    assert %{count: count} = :sys.get_state(pid)
    assert count >= 1
    {:ok, before} = Arca.PolicyLog.list(Prima.Actor.in_athanor(instance(), "ath_a"), limit: 100)
    refute Enum.any?(before, &(&1.id == id))

    ref = Process.monitor(pid)
    :ok = GenServer.stop(pid, :normal)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

    {:ok, rows} = Arca.PolicyLog.list(Prima.Actor.in_athanor(instance(), "ath_a"), limit: 100)
    assert Enum.any?(rows, &(&1.id == id)), "the buffered row was lost at shutdown"

    assert Enum.any?(1..200, fn _ ->
             # sleep-ok: poll interval of a bounded wait (200 tries) for the supervisor to restart
             # the stopped sink
             Process.sleep(25)
             is_pid(Arca.Instance.whereis(instance(), Arca.RecordSink))
           end),
           "the record sink did not come back"
  end

  # The buffer is bounded by the batch size, but the mailbox is not: a drain
  # runs inside handle_cast, so a stalled database lets casts pile up behind
  # it with nothing pushing back. Bookkeeping must not be able to take the
  # node down, so past a ceiling the sink drops and says so.
  test "a backlogged sink sheds rather than growing without bound" do
    test_pid = self()

    :telemetry.attach(
      "record-sink-drop-test",
      [:cyfr, :record_sink, :dropped],
      fn _event, measurements, metadata, _ ->
        send(test_pid, {:dropped, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("record-sink-drop-test") end)

    # Block the sink so its mailbox is the only thing that grows, then fill
    # past the ceiling. `:sys.suspend/1` stops it processing without killing
    # it, which is what a slow transaction looks like from outside.
    pid = Arca.Instance.whereis(instance(), Arca.RecordSink)
    :sys.suspend(pid)

    for _ <- 1..10_050 do
      RecordSink.enqueue(instance(), {:policy_log, policy_attrs(%{})})
    end

    assert_receive {:dropped, %{count: 1}, %{kind: :policy_log}}, 5_000

    {:message_queue_len, len} = Process.info(pid, :message_queue_len)

    assert len <= 10_051,
           "the sink queued #{len} messages — shedding did not bound the mailbox"

    # Discard the backlog rather than resuming into ten thousand real writes:
    # this is the shared singleton, and draining them would land another
    # test's assertions in the middle of this one's flood. A kill skips
    # terminate/2 (and its flush), and the supervisor brings back an empty one.
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000

    assert Enum.any?(1..200, fn _ ->
             # sleep-ok: poll interval of a bounded wait (200 tries) for the supervisor to restart
             # the killed sink
             Process.sleep(25)
             is_pid(Arca.Instance.whereis(instance(), Arca.RecordSink))
           end),
           "the record sink did not come back"
  end
end

defmodule Arca.RecordSinkTwoCyfrsTest do
  @moduledoc """
  With two CYFRs open in one BEAM (`Cyfr.Test.Instances`), holding the
  same local ids, each opening's sink holds and writes its own CYFR's
  rows: a flush of A writes A's to A's file, and B's reach B's alone.
  """

  # async: false — flips the sink out of inline mode for the duration.
  use ExUnit.Case, async: false

  alias Arca.RecordSink
  alias Cyfr.Test.Instances

  setup_all do
    {:ok, b: Instances.open_b!()}
  end

  setup %{b: b} do
    _owners = Instances.checkout!()
    Prima.Test.Env.put_app_env(:arca, :record_sink_inline, false)
    {:ok, a: Instances.a(), b: b}
  end

  # The one row under `id` in `instance`'s file, as `{id, entry_ref}`.
  defp rows(instance, id) do
    {:ok, rows} = Arca.PolicyLog.list(Prima.Actor.in_athanor(instance, "ath_a"), limit: 500)
    for %{id: ^id} = row <- rows, do: {row.id, row.entry_ref}
  end

  test "a flush of A writes A's rows to A's file, and B's reach B's file alone",
       %{a: a, b: b} do
    # The same id, athanor and person in each: only the entry differs.
    id = Prima.UUID7.generate_id("plog")

    for {instance, ref} <- [{a, "r:local.a:1.0.0"}, {b, "r:local.b:1.0.0"}] do
      :ok =
        RecordSink.enqueue(
          instance,
          {:policy_log,
           %{
             id: id,
             user_id: "u1",
             athanor_id: "ath_a",
             timestamp: DateTime.utc_now(),
             event_type: "allowed_probe",
             decision: "allowed",
             entry_ref: ref
           }}
        )
    end

    # A's flush writes A's row to A's file; B's row is never A's.
    :ok = RecordSink.flush(a)
    assert rows(a, id) == [{id, "r:local.a:1.0.0"}]

    # B's flush (or its timer, whichever came first) writes B's to B's.
    :ok = RecordSink.flush(b)
    assert {rows(a, id), rows(b, id)} == {[{id, "r:local.a:1.0.0"}], [{id, "r:local.b:1.0.0"}]}
  end
end
