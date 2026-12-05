# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.RunnerTicketsTest do
  @moduledoc """
  A thread's runner (`Aqua.Runner`) is work of its CYFR's opening: it holds
  a ticket of that opening's gate (`Cyfr.Instances.Gate`) for its whole
  life, idle included, and gives it back however it ends; a closing
  opening starts none, writing nothing; a close stops the opening's
  runners, stragglers within one deadline, and touches no other CYFR's;
  and the opening's wake time is now while its file holds a turn to
  recover. With A and B open in one BEAM holding identical local ids
  (`Cyfr.Test.Instances`), B is the one closed: it is this module's own.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Aqua.Runner
  alias Cyfr.Instances.Gate
  alias Cyfr.Test.Instances
  alias Cyfr.Test.RegistryHold
  alias Sanctum.Context

  @athanor "ath_test"
  @thread "thr_runner_tickets"

  setup_all do
    Instances.open_b!()
    :ok
  end

  setup tags do
    Instances.checkout!(tags)
    Arca.Cache.init()

    for instance <- [Instances.a(), Instances.b()], do: thread!(instance, @thread)

    on_exit(fn ->
      for instance <- [Instances.a(), Instances.b()], do: :ok = Runner.quiesce(instance)
    end)

    :ok
  end

  # B's gate turned closing for this test, and opened again after it.
  defp closing_b! do
    b = Instances.b()
    on_exit(fn -> Gate.reopen(b) end)
    assert {:ok, _out} = Gate.begin_close(b)
    b
  end

  # Whether `pid` holds a ticket of `instance`'s gate: the gate monitors
  # each holder.
  defp holds_ticket?(instance, pid) do
    {:ok, gate, _state} = Cyfr.Instances.Registry.lookup({:gate, instance.id})
    {:monitored_by, by} = Process.info(pid, :monitored_by)
    gate in by
  end

  describe "a runner" do
    test "holds a ticket of its opening for its life, given back when it ends idle, is killed or is stopped" do
      b = Instances.b()
      base = Gate.tickets(b)

      # Answered once the runner holds its ticket: no wait.
      {:ok, runner} = Runner.ensure(b, @thread, @athanor)
      assert holds_ticket?(b, runner)
      assert Gate.tickets(b) == base + 1

      # Idle: it ends itself.
      ref = Process.monitor(runner)
      send(runner, :idle)
      assert_receive {:DOWN, ^ref, :process, ^runner, :normal}, 5_000
      wait_until(fn -> Gate.tickets(b) == base end, 5_000, "the idle runner's ticket")
      # The registry lets a name go on the process's exit signal, after it.
      wait_until(fn -> Runner.whereis(b, @thread) == nil end, 5_000, "the runner's name")

      # Killed by its supervisor, which starts no other in its place.
      {:ok, runner} = Runner.ensure(b, @thread, @athanor)
      assert Gate.tickets(b) == base + 1
      :ok = DynamicSupervisor.terminate_child(Aqua.RunnerSupervisor, runner)
      wait_until(fn -> Gate.tickets(b) == base end, 5_000, "the killed runner's ticket")
      # The registry lets a name go on the process's exit signal, after it.
      wait_until(fn -> Runner.whereis(b, @thread) == nil end, 5_000, "the runner's name")

      # Stopped at a close.
      {:ok, _runner} = Runner.ensure(b, @thread, @athanor)
      assert Gate.tickets(b) == base + 1
      assert :ok = Runner.quiesce(b)
      wait_until(fn -> Gate.tickets(b) == base end, 5_000, "the stopped runner's ticket")
    end

    # The registry drops a stopped runner's name on its own process, after
    # the runner's monitors saw it go: held, that moment lasts. A turn
    # storage cancelled there has no runner to stop, as a crew thread's
    # retirement finds one whose turn waits on its sender.
    test "that has just stopped is no runner to stop a cancelled turn in" do
      a = Instances.a()
      {:ok, runner} = Runner.ensure(a, @thread, @athanor)
      ref = Process.monitor(runner)
      held = RegistryHold.hold!(Aqua.RunnerRegistry)
      send(runner, :idle)
      assert_receive {:DOWN, ^ref, :process, ^runner, :normal}, 5_000
      assert [{^runner, _}] = Registry.lookup(Aqua.RunnerRegistry, {a.id, @thread})

      assert Runner.stop_cancelled(a, [%{turn_id: "trn_cancelled", thread_id: @thread, steps: []}]) ==
               :ok

      :ok = RegistryHold.release(held)
    end

    test "of a closing opening starts none and writes nothing, and answers :closing, while A's starts" do
      before = thread_row(Instances.b())
      b = closing_b!()
      out = Gate.tickets(b)

      assert Runner.ensure(b, @thread, @athanor) == {:error, :closing}
      assert Runner.whereis(b, @thread) == nil
      assert Gate.tickets(b) == out
      assert thread_row(b) == before

      assert {:ok, a} = Runner.ensure(Instances.a(), @thread, @athanor)
      assert holds_ticket?(Instances.a(), a)
    end
  end

  describe "a close" do
    test "stops two stuck runners within one straggler deadline, not one each" do
      b = Instances.b()
      thread!(b, "thr_runner_tickets_2")
      test = self()

      stuck =
        for thread <- [@thread, "thr_runner_tickets_2"] do
          {:ok, runner} = Runner.ensure(b, thread, @athanor)

          # Held inside a callback of its own, as a runner waiting on a
          # call that never answers is: it reads no message, its stop ask
          # included.
          spawn(fn ->
            try do
              :sys.replace_state(
                runner,
                fn state ->
                  send(test, {:stuck, runner})
                  receive do: (:never -> state)
                end,
                :infinity
              )
            catch
              :exit, _killed -> :ok
            end
          end)

          assert_receive {:stuck, ^runner}, 5_000
          {runner, Process.monitor(runner)}
        end

      started = System.monotonic_time(:millisecond)
      assert :ok = Runner.quiesce(b, 1_000)
      took = System.monotonic_time(:millisecond) - started

      for {runner, ref} <- stuck, do: assert_received({:DOWN, ^ref, :process, ^runner, _})
      # One deadline and a margin, under the five seconds one graceful
      # stop of a stuck runner alone would take.
      assert took < 4_000, "the close took #{took} ms"
    end

    test "of B ends B's idle runner and leaves A's of the same thread" do
      {:ok, a} = Runner.ensure(Instances.a(), @thread, @athanor)
      {:ok, b} = Runner.ensure(Instances.b(), @thread, @athanor)
      ref = Process.monitor(b)

      assert :ok = Runner.close(Instances.b())

      assert_received {:DOWN, ^ref, :process, ^b, _}
      assert Process.alive?(a)
      assert Runner.whereis(Instances.a(), @thread) == a
    end
  end

  describe "the wake time" do
    test "is now while the file holds a queued turn, and none without one" do
      b = Instances.b()
      assert Runner.wake_at(b) == nil

      ctx = %{
        Context.internal(b, user_id: Arca.Test.Actor.owner_id(), athanor_id: @athanor)
        | origin: :interactive
      }

      {:ok, %{turn: _turn}} =
        Aqua.Tape.accept(ctx, @thread, %{
          message: %{author: ctx.user_id, sent_by: "person", content: "@aqua carry on"},
          turn: %{agent: "aqua", requested_by: ctx.user_id}
        })

      before = DateTime.utc_now()
      assert %DateTime{} = woken = Runner.wake_at(b)
      assert DateTime.compare(woken, before) != :lt
    end
  end

  # A thread of the seeded athanor under the one id A's and B's share.
  defp thread!(instance, id) do
    actor = Prima.Actor.in_athanor(instance, @athanor)

    {:ok, _thread} =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.locking_transaction(fn ->
          Arca.ThreadStorage.insert_thread!(actor, %{
            id: id,
            kind: "daily",
            day: Arca.Test.Days.next(),
            title: "Runner tickets"
          })
        end)
      end)

    :ok
  end

  defp thread_row(instance) do
    {:ok, thread} = Aqua.Tape.thread(Context.internal(instance, athanor_id: @athanor), @thread)
    thread
  end
end
