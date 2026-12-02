# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.RequestRateWindowsTest do
  @moduledoc """
  Pre-authentication limits: a fixed window per bucket and hashed key,
  counted on the database's clock and shared by every caller, admitting at
  most the cap; a claim at or past the cap answers from a read and writes
  nothing; only the platform's own actor claims, under a bucket spelled in
  code; and cleanup of spent windows is bounded.
  """

  use ExUnit.Case, async: true

  import Ecto.Query, only: [from: 2]

  alias Arca.RequestRateWindows
  alias Arca.Schemas.RequestRateWindow

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  defp server, do: Arca.Test.Actor.platform()
  defp key, do: "203.0.113.#{System.unique_integer([:positive])}"

  # Every statement this process runs from here on, as SQL text.
  defp watch_statements! do
    handler = "rrw-#{System.unique_integer([:positive])}"
    parent = self()

    :telemetry.attach(
      handler,
      [:arca, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == parent, do: send(parent, {:statement, meta[:query]})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp statements(acc \\ []) do
    receive do
      {:statement, sql} -> statements([sql | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "admits up to the cap in a window, then refuses with the time left" do
    source = key()

    for _ <- 1..3,
        do: assert(:ok = RequestRateWindows.claim(server(), :pairing_source, source, 3, 60_000))

    assert {:error, {:rate_limited, retry_after}} =
             RequestRateWindows.claim(server(), :pairing_source, source, 3, 60_000)

    assert retry_after > 0 and retry_after <= 60_000

    # Another key, and another bucket, count on their own.
    assert :ok = RequestRateWindows.claim(server(), :pairing_source, key(), 3, 60_000)
    assert :ok = RequestRateWindows.claim(server(), :directory_source, source, 3, 60_000)
  end

  test "a flood past the cap answers from a read and writes nothing" do
    source = key()
    :ok = RequestRateWindows.claim(server(), :flood, source, 1, 60_000)
    watch_statements!()

    for _ <- 1..50 do
      assert {:error, {:rate_limited, _}} =
               RequestRateWindows.claim(server(), :flood, source, 1, 60_000)
    end

    written =
      Enum.filter(statements(), &(&1 =~ ~r/^\s*(INSERT|UPDATE|DELETE)/i))

    assert written == []
    assert [%{count: 1}] = Arca.Repo.all(from(w in RequestRateWindow, where: w.bucket == "flood"))
  end

  test "a window that ran out starts over, and a new width opens its own window" do
    source = key()
    :ok = RequestRateWindows.claim(server(), :rolling, source, 1, 60_000)
    assert {:error, _} = RequestRateWindows.claim(server(), :rolling, source, 1, 60_000)

    {1, _} =
      Arca.Repo.update_all(from(w in RequestRateWindow, where: w.bucket == "rolling"),
        set: [window_start: DateTime.add(DateTime.utc_now(), -61, :second)]
      )

    assert :ok = RequestRateWindows.claim(server(), :rolling, source, 1, 60_000)
    assert :ok = RequestRateWindows.claim(server(), :rolling, source, 1, 30_000)
  end

  test "the key is stored as its hash, never as given" do
    source = key()
    :ok = RequestRateWindows.claim(server(), :hashed, source, 2, 60_000)
    [row] = Arca.Repo.all(from(w in RequestRateWindow, where: w.bucket == "hashed"))
    assert row.key_hash == Prima.Digest.sha256(source)
    refute row.key_hash =~ source
  end

  test "cleanup of spent windows is bounded per claim" do
    long_ago = DateTime.add(DateTime.utc_now(), -3_600, :second)

    rows =
      for n <- 1..20 do
        %{
          id: "rrw_old_#{n}_#{System.unique_integer([:positive])}",
          bucket: "sweep",
          key_hash: Prima.Digest.sha256("old-#{n}-#{System.unique_integer()}"),
          window_start: long_ago,
          window_ms: 60_000,
          count: 1,
          inserted_at: long_ago,
          updated_at: long_ago
        }
      end

    {20, _} = Arca.Repo.insert_all(RequestRateWindow, rows)
    :ok = RequestRateWindows.claim(server(), :sweep, key(), 5, 60_000)

    # The claim's own window, and the 4 spent ones beyond the batch of 16.
    assert Arca.Repo.aggregate(from(w in RequestRateWindow, where: w.bucket == "sweep"), :count) ==
             5
  end

  describe "check/5" do
    test "a key never claimed has room, and checking opens no window" do
      source = key()
      watch_statements!()

      for _ <- 1..10,
          do: assert(RequestRateWindows.check(server(), :checked, source, 3, 60_000) == :ok)

      assert Enum.filter(statements(), &(&1 =~ ~r/^\s*(INSERT|UPDATE|DELETE)/i)) == []
      assert Arca.Repo.all(from(w in RequestRateWindow, where: w.bucket == "checked")) == []
    end

    test "under the cap it has room, and the count does not move" do
      source = key()
      :ok = RequestRateWindows.claim(server(), :checked, source, 3, 60_000)
      :ok = RequestRateWindows.claim(server(), :checked, source, 3, 60_000)
      watch_statements!()

      for _ <- 1..10,
          do: assert(RequestRateWindows.check(server(), :checked, source, 3, 60_000) == :ok)

      assert Enum.filter(statements(), &(&1 =~ ~r/^\s*(INSERT|UPDATE|DELETE)/i)) == []

      assert [%{count: 2}] =
               Arca.Repo.all(from(w in RequestRateWindow, where: w.bucket == "checked"))

      # The one request left is still there for the caller that claims.
      assert :ok = RequestRateWindows.claim(server(), :checked, source, 3, 60_000)
      assert {:error, _} = RequestRateWindows.claim(server(), :checked, source, 3, 60_000)
    end

    test "at the cap it refuses with the time left, as a claim would, writing nothing" do
      source = key()
      for _ <- 1..3, do: :ok = RequestRateWindows.claim(server(), :checked, source, 3, 60_000)
      watch_statements!()

      assert {:error, {:rate_limited, retry_after}} =
               RequestRateWindows.check(server(), :checked, source, 3, 60_000)

      assert retry_after > 0 and retry_after <= 60_000

      assert {:error, {:rate_limited, _}} =
               RequestRateWindows.claim(server(), :checked, source, 3, 60_000)

      assert Enum.filter(statements(), &(&1 =~ ~r/^\s*(INSERT|UPDATE|DELETE)/i)) == []

      assert [%{count: 3}] =
               Arca.Repo.all(from(w in RequestRateWindow, where: w.bucket == "checked"))

      # Another key and another bucket have their own room.
      assert :ok = RequestRateWindows.check(server(), :checked, key(), 3, 60_000)
      assert :ok = RequestRateWindows.check(server(), :other, source, 3, 60_000)
    end

    test "a window that ran out has room again, and is left as it was" do
      source = key()
      :ok = RequestRateWindows.claim(server(), :checked, source, 1, 60_000)

      {1, _} =
        Arca.Repo.update_all(from(w in RequestRateWindow, where: w.bucket == "checked"),
          set: [window_start: DateTime.add(DateTime.utc_now(), -61, :second)]
        )

      [before] = Arca.Repo.all(from(w in RequestRateWindow, where: w.bucket == "checked"))
      assert :ok = RequestRateWindows.check(server(), :checked, source, 1, 60_000)
      assert [^before] = Arca.Repo.all(from(w in RequestRateWindow, where: w.bucket == "checked"))
    end

    test "only the platform's own actor checks, under a bucket spelled in code" do
      assert {:error, :cross_tenant} =
               RequestRateWindows.check(
                 Arca.Test.Actor.in_athanor("ath_test"),
                 :b,
                 key(),
                 1,
                 1_000
               )

      assert_raise FunctionClauseError, fn ->
        apply(RequestRateWindows, :check, [server(), "from-a-request", key(), 1, 1_000])
      end

      assert_raise FunctionClauseError, fn ->
        apply(RequestRateWindows, :check, [server(), :b, key(), 0, 1_000])
      end
    end
  end

  test "only the platform's own actor claims, under a bucket spelled in code" do
    assert {:error, :cross_tenant} =
             RequestRateWindows.claim(Arca.Test.Actor.in_athanor("ath_test"), :b, key(), 1, 1_000)

    assert_raise FunctionClauseError, fn ->
      apply(RequestRateWindows, :claim, [server(), "from-a-request", key(), 1, 1_000])
    end

    assert_raise FunctionClauseError, fn ->
      apply(RequestRateWindows, :claim, [server(), :b, key(), 0, 1_000])
    end
  end
end

defmodule Arca.RequestRateWindowsRaceTest do
  @moduledoc """
  Two claims racing for the last place under a window's cap, on real
  connections outside the sandbox. Both pass the read a claim starts
  with; the count is taken by one conditional write, so the claim that
  waits for the other's write reads the window full and is refused, and
  the cap holds across members. Both queue behind a transaction holding
  the write lock and run one after the other.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Arca.RequestRateWindows
  alias Arca.Schemas.RequestRateWindow
  alias Ecto.Adapters.SQL.Sandbox

  @cap 2

  defp inst, do: Arca.Test.SuiteBoot.instance()

  # Outside the sandbox's owner: the run is on the suite's pool, bound to
  # the suite's CYFR in whichever process runs it.
  defp unboxed(fun) do
    {:ok, pool} = Arca.Instance.pool(inst())
    Sandbox.unboxed_run(pool, fn -> Arca.Instance.bind(inst(), fun) end)
  end

  defp server, do: Arca.Test.Actor.platform()

  setup do
    source = "198.51.100.#{System.unique_integer([:positive])}"
    key_hash = Prima.Digest.sha256(source)

    on_exit(fn ->
      unboxed(fn -> Arca.Repo.delete_all(where(RequestRateWindow, key_hash: ^key_hash)) end)
    end)

    # One place left under the cap.
    :ok = unboxed(fn -> claim(source) end)
    {:ok, source: source, key_hash: key_hash}
  end

  # A transaction holding the one write lock until released, so
  # the writers started behind it queue at their transactions' entry.
  defp hold_write_lock! do
    test = self()

    holder =
      Task.async(fn ->
        unboxed(fn ->
          Arca.Repo.locking_transaction(fn ->
            send(test, :write_lock_held)

            receive do
              :release -> :ok
            end
          end)
        end)
      end)

    assert_receive :write_lock_held, 5_000
    holder
  end

  defp release_write_lock!(holder) do
    send(holder.pid, :release)
    Task.await(holder)
  end

  defp claim(source), do: RequestRateWindows.claim(server(), :race, source, @cap, 60_000)

  defp claimant(source) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          send(test, :claimant)
          claim(source)
        end)
      end)

    assert_receive :claimant, 5_000
    task
  end

  test "two claims for the last place: the one that waits reads the window full", %{
    source: source,
    key_hash: key_hash
  } do
    holder = hold_write_lock!()
    first = claimant(source)
    second = claimant(source)
    refute Task.yield(first, 300)
    refute Task.yield(second, 300)

    release_write_lock!(holder)
    results = [Task.await(first, 25_000), Task.await(second, 25_000)]

    assert Enum.count(results, &(&1 == :ok)) == 1
    assert Enum.count(results, &match?({:error, {:rate_limited, _}}, &1)) == 1

    assert [%{count: @cap}] =
             unboxed(fn -> Arca.Repo.all(where(RequestRateWindow, key_hash: ^key_hash)) end)
  end
end
