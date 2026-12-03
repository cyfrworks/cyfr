# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.IndexTest do
  @moduledoc """
  The index (`Enterprise.Hosting.Index`): its rows and their addresses,
  the transitions a caller asks for and the ones the instances topic
  makes, open claims, the ETS mirror its reads go through, what it
  publishes, and the cold read of its file.
  """

  # The hosting tree and the instances topic are the BEAM's.
  use ExUnit.Case, async: false

  alias Cyfr.Bus.InstanceEvent
  alias Enterprise.Hosting.{Index, Layout, Row}
  alias Enterprise.Test.Hosting

  defmodule Operations do
    @moduledoc false
    # The operations' recovery a start runs on a row with an operation,
    # standing in: it leaves the row as it is.
    def recover(_row), do: :ok
  end

  setup do
    Prima.Test.Env.put_app_env(:enterprise, :operations, Operations)
    paths = Hosting.start!()
    :ok = Index.subscribe()
    {:ok, paths}
  end

  # ── fixtures ─────────────────────────────────────────────────────────

  defp manifest(kind),
    do: %{
      "kind" => kind,
      "places" => %{"folder" => "/f", "database" => "/f/cyfr.db"},
      "started_at" => "2026-12-03T00:00:00Z"
    }

  defp creating!(label \\ nil) do
    id = Prima.Instance.new_id()
    label = label || "c" <> String.downcase(id)
    {:ok, row} = Index.insert_creating(id, "https://#{label}.hosting.test", manifest("create"))
    assert_receive {Index, :changed, %Row{id: ^id, state: :creating}}
    # Its secrets, so a start's recovery builds its description.
    :ok = Layout.write_keyring(id, %{primary: "k", keys: %{"k" => :crypto.strong_rand_bytes(32)}})
    row
  end

  # The recovery of the start that has just run has recovered every row.
  defp recovered! do
    Prima.Test.Wait.wait_until(
      fn -> Enum.all?(Index.rows(), &Index.recovered?(&1.id)) end,
      5_000,
      "every row recovered"
    )
  end

  # A row brought to `state` along allowed edges, each change heard.
  defp row_in(:creating), do: creating!()

  defp row_in(:closed) do
    row = creating!()
    {:ok, row} = Index.transition(row.id, :closed)
    heard!(row, :closed)
  end

  defp row_in(:open) do
    row = row_in(:closed)
    hear!(:opened, row.id)
    heard!(row, :open)
  end

  defp row_in(:closing) do
    row = row_in(:open)
    {:ok, row} = Index.transition(row.id, :closing, wake_at: in_an_hour())
    heard!(row, :closing)
  end

  defp row_in(:failed) do
    row = row_in(:closed)
    {:ok, row} = Index.transition(row.id, :failed)
    heard!(row, :failed)
  end

  defp row_in(:removing) do
    row = row_in(:closed)
    {:ok, row} = Index.transition(row.id, :removing, operation: manifest("remove"))
    heard!(row, :removing)
  end

  # The index's publication of `row` in `state`, answered.
  defp heard!(%Row{id: id}, state) do
    assert_receive {Index, :changed, %Row{id: ^id, state: ^state} = row}
    row
  end

  defp hear!(kind, id) do
    instance = %Prima.Instance{id: id, activation: Prima.Instance.new_activation()}
    :ok = Cyfr.Bus.broadcast_host(Cyfr.Bus.instances(), InstanceEvent.new(kind, instance))
  end

  # The index has handled every message sent to it before this call.
  defp settled!, do: _ = :sys.get_state(Index)

  defp in_an_hour, do: DateTime.add(DateTime.utc_now(), 3600, :second)

  # ── rows and addresses ───────────────────────────────────────────────

  test "a creating row is written with its address and manifest, mirrored and published" do
    id = Prima.Instance.new_id()
    manifest = manifest("create")

    assert {:ok, %Row{id: ^id, state: :creating, operation: ^manifest, wake_at: nil} = row} =
             Index.insert_creating(id, "https://Alpha.Hosting.Test:8443", manifest)

    assert_receive {Index, :changed, ^row}
    assert Index.fetch(id) == {:ok, row}
    assert Index.by_host("alpha.hosting.test") == {:ok, row}
    assert Index.rows() == [row]
    # A row made at this start counts as recovered.
    assert Index.recovered?(id)
    assert Index.ready?()
  end

  test "each commit of the index is synced before it answers: synchronous is FULL" do
    # SQLite's `PRAGMA synchronous`: 0 OFF, 1 NORMAL, 2 FULL, 3 EXTRA.
    assert %{rows: [[2]]} = Enterprise.Hosting.Repo.query!("PRAGMA synchronous")
  end

  test "an id held is refused :exists" do
    row = creating!()

    assert Index.insert_creating(row.id, "https://other.hosting.test", manifest("create")) ==
             {:error, :exists}
  end

  test "two addresses whose hosts reduce to one routing key are refused, ports apart or not" do
    row = creating!("beta")

    for address <- [
          "https://beta.hosting.test",
          "https://beta.hosting.test:8443",
          "https://BETA.hosting.test.",
          "http://beta.hosting.test:80"
        ] do
      assert Index.insert_creating(Prima.Instance.new_id(), address, manifest("create")) ==
               {:error, {:address_taken, "beta.hosting.test"}}
    end

    assert Index.rows() == [row]
  end

  test "an address with no routing host is refused before the index is asked" do
    assert_raise ArgumentError, fn ->
      Index.insert_creating(Prima.Instance.new_id(), "not an origin", manifest("create"))
    end
  end

  # ── transitions a caller asks for ────────────────────────────────────

  @asked [
    {:creating, :closed},
    {:open, :closing},
    {:closed, :removing},
    {:open, :removing},
    {:closing, :removing},
    {:failed, :removing},
    {:removing, :removing},
    {:removing, :closed},
    {:removing, :open},
    {:open, :failed},
    {:closing, :failed},
    {:closed, :failed},
    {:failed, :failed},
    {:failed, :closed}
  ]

  test "every edge a caller may ask for moves the row, mirrored and published" do
    for {from, to} <- @asked do
      row = row_in(from)

      assert {:ok, %Row{state: ^to} = moved} = Index.transition(row.id, to),
             "#{from} -> #{to}"

      assert_receive {Index, :changed, ^moved}
      assert Index.fetch(row.id) == {:ok, moved}
    end
  end

  test "every other pair is refused, the row unchanged" do
    states = Row.states()

    for from <- states, to <- states, {from, to} not in @asked do
      row = row_in(from)

      assert Index.transition(row.id, to) == {:error, {:not_allowed, from, to}},
             "#{from} -> #{to}"

      assert Index.fetch(row.id) == {:ok, row}
    end
  end

  test "an unknown id is :not_found" do
    assert Index.transition(Prima.Instance.new_id(), :closed) == {:error, :not_found}
  end

  test "changes are kept where not given, and an edge forces its own" do
    # creating -> closed clears the operation.
    row = creating!()
    assert {:ok, %Row{operation: nil, wake_at: nil}} = Index.transition(row.id, :closed)

    # open -> closing stores the wake time the close computed.
    row = row_in(:open)
    wake = in_an_hour()

    assert {:ok, %Row{wake_at: ^wake, operation: nil}} =
             Index.transition(row.id, :closing, wake_at: wake)

    # The manifest is written with the state, in one write.
    row = row_in(:closed)
    remove = manifest("remove")
    {:ok, %Row{operation: ^remove}} = Index.transition(row.id, :removing, operation: remove)

    # removing -> removing stores the wake time alone.
    {:ok, %Row{state: :removing, wake_at: ^wake, operation: ^remove}} =
      Index.transition(row.id, :removing, wake_at: wake)

    # removing -> closed keeps the wake time and clears the operation,
    # whatever the caller says of it.
    assert {:ok, %Row{state: :closed, wake_at: ^wake, operation: nil}} =
             Index.transition(row.id, :closed, operation: remove)

    # removing -> open clears both.
    row = row_in(:removing)
    {:ok, _row} = Index.transition(row.id, :removing, wake_at: wake)

    assert {:ok, %Row{state: :open, wake_at: nil, operation: nil}} =
             Index.transition(row.id, :open)
  end

  # ── transitions heard on the instances topic ─────────────────────────

  test "an opening of a closed or closing row writes it open and clears its wake time" do
    closed = row_in(:closed)
    {:ok, _row} = Index.transition(closed.id, :failed)
    {:ok, closed} = Index.transition(closed.id, :closed)
    closing = row_in(:closing)
    assert closing.wake_at

    for row <- [closed, closing] do
      hear!(:opened, row.id)
      id = row.id
      assert_receive {Index, :changed, %Row{id: ^id, state: :open, wake_at: nil}}
    end
  end

  test "a close after its persist keeps the wake time persist stored" do
    row = row_in(:closing)
    wake = row.wake_at
    hear!(:closed, row.id)
    id = row.id
    assert_receive {Index, :changed, %Row{id: ^id, state: :closed, wake_at: ^wake}}
  end

  test "an opening that ended with no persist is written closed, due now" do
    row = row_in(:open)
    before = DateTime.utc_now()
    hear!(:closed, row.id)
    id = row.id
    assert_receive {Index, :changed, %Row{id: ^id, state: :closed, wake_at: wake}}
    assert DateTime.compare(wake, before) != :lt
    assert DateTime.compare(wake, DateTime.utc_now()) != :gt
  end

  test "an event never moves a row out of creating, removing or failed, nor makes one" do
    rows = for state <- [:creating, :removing, :failed], do: row_in(state)

    for row <- rows, kind <- [:opened, :closing, :closed], do: hear!(kind, row.id)
    hear!(:opened, Prima.Instance.new_id())
    settled!()

    refute_received {Index, :changed, _row}
    assert Index.rows() == Enum.sort_by(rows, & &1.id)
  end

  # ── delete ───────────────────────────────────────────────────────────

  test "a creating or removing row is deleted with its address; any other is refused" do
    for state <- [:creating, :removing] do
      row = row_in(state)
      host = URI.parse(row.address).host
      assert Index.delete(row.id) == :ok
      id = row.id
      assert_receive {Index, :deleted, ^id}
      assert Index.fetch(row.id) == :error
      assert Index.by_host(host) == :error

      # Its routing key is free again.
      assert {:ok, _row} =
               Index.insert_creating(Prima.Instance.new_id(), row.address, manifest("create"))
    end

    for state <- [:open, :closing, :closed, :failed] do
      row = row_in(state)
      assert Index.delete(row.id) == {:error, {:not_allowed, state}}
      assert Index.fetch(row.id) == {:ok, row}
    end

    assert Index.delete(Prima.Instance.new_id()) == {:error, :not_found}
  end

  # ── open claims ──────────────────────────────────────────────────────

  test "a claim answers the row, or why none can be opened" do
    assert Index.claim_open(Prima.Instance.new_id()) == {:error, :unknown}

    for state <- [:creating, :removing, :failed] do
      row = row_in(state)
      assert Index.claim_open(row.id) == {:error, :unavailable}
    end

    closed = row_in(:closed)
    assert Index.claim_open(closed.id) == {:ok, closed}
    assert Index.release_open(closed.id) == :ok
  end

  test "a row loaded at a start is claimable once that start's recovery has run, and its " <>
         "recovery is published" do
    row = row_in(:closed)
    :ok = Hosting.make_file!(row.id)
    :ok = Hosting.restart!()
    recovered!()

    assert Index.recovered?(row.id)
    # Heard as a change, so the Waker opens a row that was due while held.
    assert_receive {Index, :changed, ^row}, 5_000
    assert Index.claim_open(row.id) == {:ok, row}
  end

  test "a held claim refuses a removal :opening, and its release lets it through" do
    row = row_in(:closed)
    {:ok, _row} = Index.claim_open(row.id)

    assert Index.transition(row.id, :removing, operation: manifest("remove")) ==
             {:error, :opening}

    assert Index.fetch(row.id) == {:ok, row}

    :ok = Index.release_open(row.id)

    assert {:ok, %Row{state: :removing}} =
             Index.transition(row.id, :removing, operation: manifest("remove"))
  end

  test "await_openings answers once every claim held at its call is released" do
    row = row_in(:closed)
    assert Index.await_openings(row.id, 0) == :ok

    test = self()

    claimant =
      spawn_link(fn ->
        {:ok, _row} = Index.claim_open(row.id)
        send(test, :claimed)

        receive do
          :release -> :ok = Index.release_open(row.id)
        end

        send(test, :released)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :claimed
    waiter = Task.async(fn -> Index.await_openings(row.id, 60_000) end)
    # The waiter's call is in the index's state before the release.
    Prima.Test.Wait.wait_until(
      fn -> map_size(:sys.get_state(Index).waiters) == 1 end,
      5_000,
      "the waiter is waiting"
    )

    assert Task.yield(waiter, 0) == nil
    send(claimant, :release)
    assert_receive :released
    assert Task.await(waiter) == :ok
    send(claimant, :stop)
  end

  test "a claim held across a restart of the index still holds a removal off, and is " <>
         "waited for" do
    row = row_in(:closed)
    :ok = Hosting.make_file!(row.id)
    test = self()

    # An opening a request began, outside the hosting tree.
    claimant =
      spawn_link(fn ->
        {:ok, _row} = Index.claim_open(row.id)
        send(test, :claimed)
        receive do: (:release -> :ok = Index.release_open(row.id))
        send(test, :released)
        receive do: (:stop -> :ok)
      end)

    assert_receive :claimed
    :ok = Hosting.restart!()
    recovered!()

    assert Index.transition(row.id, :removing, operation: manifest("remove")) ==
             {:error, :opening}

    waiter = Task.async(fn -> Index.await_openings(row.id, 60_000) end)

    Prima.Test.Wait.wait_until(
      fn -> map_size(:sys.get_state(Index).waiters) == 1 end,
      5_000,
      "the waiter is waiting"
    )

    assert Task.yield(waiter, 0) == nil
    send(claimant, :release)
    assert_receive :released
    assert Task.await(waiter) == :ok

    assert {:ok, %Row{state: :removing}} =
             Index.transition(row.id, :removing, operation: manifest("remove"))

    send(claimant, :stop)
  end

  test "await_openings times out while a claim is held" do
    row = row_in(:closed)
    {:ok, _row} = Index.claim_open(row.id)
    assert Index.await_openings(row.id, 50) == {:error, :timeout}
  end

  test "a claimant's death releases its claim" do
    row = row_in(:closed)
    test = self()

    {claimant, monitor} =
      spawn_monitor(fn ->
        {:ok, _row} = Index.claim_open(row.id)
        send(test, :claimed)

        receive do
          :never -> :ok
        end
      end)

    assert_receive :claimed
    waiter = Task.async(fn -> Index.await_openings(row.id, 60_000) end)

    Prima.Test.Wait.wait_until(
      fn -> map_size(:sys.get_state(Index).waiters) == 1 end,
      5_000,
      "the waiter is waiting"
    )

    Process.exit(claimant, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^claimant, :killed}
    assert Task.await(waiter) == :ok

    assert {:ok, %Row{state: :removing}} =
             Index.transition(row.id, :removing, operation: manifest("remove"))
  end

  test "a dead claimant holds no removal off while the registry has yet to forget it" do
    row = row_in(:closed)
    test = self()

    claimant =
      spawn(fn ->
        {:ok, _row} = Index.claim_open(row.id)
        send(test, :claimed)
        receive do: (:never -> :ok)
      end)

    assert_receive :claimed

    # The registry's partition, which forgets a dead process's entries,
    # is held until the case ends.
    partition = Enterprise.Hosting.Index.Claims.PIDPartition0
    on_exit(fn -> :sys.resume(partition) end)
    :ok = :sys.suspend(partition)

    ref = Process.monitor(claimant)
    Process.exit(claimant, :kill)
    assert_receive {:DOWN, ^ref, :process, ^claimant, :killed}
    assert [{^claimant, _value}] = Registry.lookup(Enterprise.Hosting.Index.Claims, row.id)

    assert Index.await_openings(row.id, 1_000) == :ok

    assert {:ok, %Row{state: :removing}} =
             Index.transition(row.id, :removing, operation: manifest("remove"))
  end

  # ── the mirror and the file ──────────────────────────────────────────

  test "reads go through the mirror, never a call" do
    row = row_in(:closed)
    :ok = :sys.suspend(Index)

    try do
      assert Index.fetch(row.id) == {:ok, row}
      assert Index.by_host(URI.parse(row.address).host) == {:ok, row}
      assert Index.rows() == [row]
      assert Index.ready?()
    after
      :sys.resume(Index)
    end
  end

  test "without an index every read answers none, and a restart loads the rows from its file" do
    open = row_in(:open)
    :ok = Hosting.make_file!(open.id)
    removing = row_in(:removing)
    :ok = ExUnit.Callbacks.stop_supervised!(Enterprise.Hosting.Supervisor)

    refute Index.ready?()
    assert Index.fetch(open.id) == :error
    assert Index.rows() == []
    refute Index.recovered?(open.id)

    _tree =
      ExUnit.Callbacks.start_supervised!(
        {Enterprise.Hosting.Supervisor,
         data_root: Application.fetch_env!(:enterprise, :data_root),
         host_state: Application.fetch_env!(:cyfr, :host_state_path)}
      )

    assert Index.ready?()
    recovered!()
    # The open row's opening is not live: it ended unheard, and is due now.
    assert {:ok, %Row{state: :closed, wake_at: %DateTime{} = due} = closed} = Index.fetch(open.id)
    assert DateTime.compare(due, DateTime.utc_now()) != :gt
    assert Index.rows() == Enum.sort_by([closed, removing], & &1.id)
    assert Index.by_host(URI.parse(removing.address).host) == {:ok, removing}
  end

  test "a start brings the rows to the live openings: one whose CYFR opened unheard is open" do
    # The suite's own CYFR is live, so a row of its id is one whose
    # opening the index did not hear; its wake time goes as an opening's.
    id = Cyfr.Test.Instances.a().id
    {:ok, _row} = Index.insert_creating(id, "https://live.hosting.test", manifest("create"))
    {:ok, _row} = Index.transition(id, :closed)
    :ok = Hosting.restart!()
    recovered!()

    assert {:ok, %Row{state: :open, wake_at: nil}} = Index.fetch(id)
  end

  test "rows_from_file reads the rows cold, starting no index and writing nothing", ctx do
    rows = Enum.sort_by([row_in(:closing), row_in(:removing), row_in(:creating)], & &1.id)
    :ok = ExUnit.Callbacks.stop_supervised!(Enterprise.Hosting.Supervisor)
    file = Path.join(ctx.host_state, "index.db")
    wal = file <> "-wal"

    # The index's connection, closed with the tree, checkpoints its WAL
    # into the file and removes it once SQLite has closed it.
    Prima.Test.Wait.wait_until(fn -> not File.exists?(wal) end, 5_000, "the index's WAL closed")
    before = File.read!(file)

    assert Index.rows_from_file(file) == {:ok, rows}

    assert Process.whereis(Index) == nil
    assert File.read!(file) == before
    # A read-only connection leaves SQLite's WAL index behind it, and a
    # WAL holding no frame: nothing written.
    if File.exists?(wal), do: assert(File.read!(wal) == "")

    assert Index.rows_from_file(Path.join(ctx.host_state, "none.db")) == {:error, :missing}
  end
end
