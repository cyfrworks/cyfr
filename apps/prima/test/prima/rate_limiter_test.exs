# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.RateLimiterTest do
  @moduledoc """
  The node's advisory windows: `check/3` counts a hit and refuses at the
  cap; `peek/3` answers what `check/3` would at the cap and never counts,
  opens or moves a window.
  """

  # The table is the node's, and `Prima.Test.RateLimiter.reset!/0` clears it
  # for everyone.
  use ExUnit.Case, async: false

  alias Prima.RateLimiter

  setup do
    # Sanctum owns the limiter where it runs, and the case clears its table
    # before and after. This application's own suite starts none, so the
    # case starts one, and its table goes with it: the case's supervisor
    # stops it before any `on_exit/1` callback runs.
    if Process.whereis(RateLimiter) do
      Prima.Test.RateLimiter.reset!()
      on_exit(&Prima.Test.RateLimiter.reset!/0)
    else
      start_supervised!(RateLimiter)
    end

    :ok
  end

  defp key, do: {:peek_test, System.unique_integer([:positive])}
  defp counted(key), do: :ets.lookup(RateLimiter.table_name(), key)
  defp start(key), do: :ets.lookup_element(RateLimiter.table_name(), key, 3)

  describe "check/4" do
    test "counts its cost whole: hits past the cap are denied and none is recorded" do
      key = key()

      assert RateLimiter.check(key, 3, 60_000, 2) == :ok
      assert {:deny, _seconds} = RateLimiter.check(key, 3, 60_000, 2)
      assert [{_key, 2, _start}] = counted(key)
      assert RateLimiter.check(key, 3, 60_000) == :ok
      assert {:deny, _seconds} = RateLimiter.check(key(), 3, 60_000, 4)
    end

    # Each window, many callers released at once on one key: as a fresh
    # window opens, and again with one request left. What is admitted never
    # passes the bound, and the count records exactly what was admitted.
    test "callers at one instant never admit past the bound, and the count is what was admitted" do
      for _window <- 1..2000 do
        fresh = key()
        admitted = at_once(32, fn -> RateLimiter.check(fresh, 1000, 60_000, 2) end)
        assert {admitted, counted(fresh)} == {32, [{fresh, 64, start(fresh)}]}

        last = key()
        :ok = RateLimiter.check(last, 32, 60_000, 31)
        admitted = at_once(32, fn -> RateLimiter.check(last, 32, 60_000) end)
        assert {admitted, counted(last)} == {1, [{last, 32, start(last)}]}
      end
    end
  end

  # `n` callers held at a barrier and released together; how many were
  # admitted.
  defp at_once(n, call) do
    parent = self()

    callers =
      for _ <- 1..n do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> call.()
          end
        end)
      end

    for %Task{pid: pid} <- callers do
      receive do
        {:ready, ^pid} -> :ok
      end
    end

    Enum.each(callers, &send(&1.pid, :go))
    callers |> Task.await_many() |> Enum.count(&(&1 == :ok))
  end

  describe "peek/3" do
    test "a key never counted has room, and peeking opens no window" do
      key = key()

      for _ <- 1..10, do: assert(RateLimiter.peek(key, 3, 60_000) == :ok)
      assert counted(key) == []

      # The first hit after the peeks is still the window's first.
      assert RateLimiter.check(key, 1, 60_000) == :ok
      assert [{^key, 1, _start}] = counted(key)
    end

    test "under the cap it has room, and the count does not move" do
      key = key()
      :ok = RateLimiter.check(key, 3, 60_000)
      :ok = RateLimiter.check(key, 3, 60_000)
      before = counted(key)

      for _ <- 1..10, do: assert(RateLimiter.peek(key, 3, 60_000) == :ok)
      assert counted(key) == before

      # The one hit left is still there for the caller that counts.
      assert RateLimiter.check(key, 3, 60_000) == :ok
      assert {:deny, _} = RateLimiter.check(key, 3, 60_000)
    end

    test "at the cap it refuses with the time left, as check/3 does, counting nothing" do
      key = key()
      for _ <- 1..3, do: :ok = RateLimiter.check(key, 3, 60_000)
      [{^key, 3, _start}] = before = counted(key)

      assert {:deny, retry_after_s} = RateLimiter.peek(key, 3, 60_000)
      assert retry_after_s in 1..60
      assert {:deny, _retry_after_s} = RateLimiter.check(key, 3, 60_000)

      for _ <- 1..10, do: RateLimiter.peek(key, 3, 60_000)
      assert counted(key) == before
    end

    test "a window that closed has room again, and stays as it was" do
      key = key()
      :ok = RateLimiter.check(key, 1, 1)
      before = counted(key)
      # sleep-ok: the 1 ms window under test closes
      Process.sleep(5)

      assert RateLimiter.peek(key, 1, 1) == :ok
      assert counted(key) == before
    end
  end
end
