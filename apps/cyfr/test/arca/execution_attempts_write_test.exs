# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ExecutionAttemptsWriteTest do
  @moduledoc """
  A guest's mutable storage write is three steps
  (`Arca.ExecutionAttempts.while_held/5`): its intent commits with the
  check that its attempt holds its row, the store call runs with no
  transaction open, and the intent is settled against the same hold. A
  cancel, lapse or takeover that commits before the intent refuses the
  write untouched; one that commits between the intent and its settlement
  settles the intent `uncertain` itself and the write is answered
  `uncertain`, never confirmed and never refused. A store that cannot say
  what it did is `uncertain`, one that refused is `failed` with nothing
  written, and every intent is kept.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ExecutionAttempts
  alias Arca.Schemas.{ExecutionAttempt, StorageWriteIntent}

  @runner "runner_a"
  @path ["data", "intent.txt"]

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Arca.Cache.init()
    Arca.Cache.delete_match(Arca.Cache.Keys.match_every(:scope_usage))

    test_dir =
      Path.join(System.tmp_dir!(), "attempt_write_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(test_dir)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_dir})

    on_exit(fn ->
      File.rm_rf!(test_dir)
    end)

    ctx = Sanctum.TestContext.local(:api)
    actor = Sanctum.Context.actor(ctx)

    {:ok, %{execution: execution, attempt: attempt}} =
      Arca.Execution.admit(
        Arca.Test.SuiteBoot.instance(),
        %{
          id: "exec_write_#{System.unique_integer([:positive])}",
          reference: "r:local.write:0.1.0",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          function: "api#run",
          input: "{}",
          origin: :programmatic
        },
        Arca.Test.Actor.standing(actor.athanor_id)
      )

    :ok = ExecutionAttempts.claim(actor, attempt.attempt, 1, @runner, Arca.Test.Actor.stored())
    {:ok, ctx: ctx, actor: actor, execution: execution, attempt: attempt.attempt}
  end

  # One write of the attempt at fence 1; `io` is the store call. A guest
  # object is written by generation, so the store call is handed the mark
  # its intent recorded, which the stores below name (`mark/0`).
  defp write(%{actor: actor, attempt: attempt}, io, opts \\ []) do
    ExecutionAttempts.while_held(
      actor,
      attempt,
      Keyword.get(opts, :fence, 1),
      @runner,
      %{
        op: Keyword.get(opts, :op, :put),
        path: Keyword.get(opts, :path, @path),
        bytes: Keyword.get(opts, :bytes, 5),
        io: marked(io)
      },
      Arca.Test.Actor.stored()
    )
  end

  defp marked(io) when is_function(io, 0) do
    fn mark ->
      Process.put({__MODULE__, :mark}, mark)
      io.()
    end
  end

  # The mark of the store call running in this process.
  defp mark, do: Process.get({__MODULE__, :mark})

  defp put(%{actor: actor}, bytes \\ "bytes"),
    do: fn -> Arca.put(actor, @path, bytes, mark: mark()) end

  defp intents(%{actor: actor, attempt: attempt}),
    do: ExecutionAttempts.write_intents(actor, attempt)

  defp states(test), do: for(i <- intents(test), do: {i.state, i.reason})

  defp cancel!(%{actor: actor, execution: execution, attempt: attempt}) do
    {:ok, _} =
      Arca.Execution.record_end(
        actor,
        execution.id,
        "cancelled",
        %{completed_at: DateTime.utc_now(), duration_ms: 1},
        attempt,
        Arca.Test.Actor.stored()
      )

    :ok
  end

  defp takeover!(%{actor: actor, execution: execution}) do
    {:ok, %{attempt: successor}} =
      ExecutionAttempts.takeover(actor, execution.id,
        boot_id: Arca.Test.SuiteBoot.activation(),
        lease_until: ExecutionAttempts.lease_until(Arca.Test.SuiteBoot.instance()),
        grant: :stored,
        verify: &Arca.Test.Actor.admits/1
      )

    successor
  end

  defp attempt_row(%{attempt: attempt}), do: Arca.Repo.get!(ExecutionAttempt, attempt)

  describe "a write its attempt holds throughout" do
    test "records its intent before the store is touched and confirms it after", test do
      io = fn ->
        assert [%{id: _} = intent] = intents(test)
        assert intent.state == "pending"
        assert intent.attempt == test.attempt
        assert intent.execution_id == test.execution.id
        assert {intent.fence, intent.runner} == {1, @runner}
        assert {intent.op, intent.path, intent.bytes} == {"put", "data/intent.txt", 5}
        assert intent.settled_at == nil
        refute Arca.exists?(test.actor, @path)
        put(test).()
      end

      assert {:ok, {:confirmed, :ok}} = write(test, io)
      assert {:ok, "bytes"} = Arca.get(test.actor, @path)

      assert [%{state: "confirmed", reason: nil, settled_at: %DateTime{}}] = intents(test)
      assert attempt_row(test).fence == 1
    end

    test "holds no transaction and asks the database nothing while the store is touched", test do
      handler = "write-probe-#{System.unique_integer([:positive])}"
      probe = self()

      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measures, meta, _config ->
          if Process.get(:in_store_call), do: send(probe, {:queried, meta.query})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      io = fn ->
        refute Arca.Repo.in_transaction?()
        Process.put(:in_store_call, true)
        result = Arca.ObjectRevisions.store(test.actor, mark(), "bytes")
        Process.delete(:in_store_call)
        result
      end

      assert {:ok, {:confirmed, :ok}} = write(test, io)
      refute_received {:queried, _query}

      # The probe does see a query made while it is armed.
      Process.put(:in_store_call, true)
      assert [_intent] = intents(test)
      assert_received {:queried, _query}
    end

    test "a delete and an append are intents of their own operation", test do
      :ok = Arca.put(test.actor, @path, "a")

      assert {:ok, {:confirmed, :ok}} =
               write(test, fn -> Arca.append(test.actor, @path, "b", mark: mark()) end,
                 op: :append,
                 bytes: 1
               )

      # A guest object's delete stores nothing: its settlement tombstones
      # the path.
      assert {:ok, {:confirmed, :ok}} =
               write(test, fn -> :ok end,
                 op: :delete,
                 bytes: nil
               )

      assert [%{op: "append", bytes: 1}, %{op: "delete", bytes: nil}] = intents(test)
      refute Arca.exists?(test.actor, @path)
    end

    test "two concurrent writes to one path are two confirmed intents, and both appends land",
         test do
      :ok = Arca.put(test.actor, @path, "")
      gate = self()

      writers =
        for line <- ["one\n", "two\n"] do
          Task.async(fn ->
            # Held at its first store; one that re-derives after the other
            # settled over its base stores again at once.
            io = fn ->
              if Process.get(:released) do
                Arca.append(test.actor, @path, line, mark: mark())
              else
                send(gate, {:in_store_call, self()})

                receive do
                  :go ->
                    Process.put(:released, true)
                    Arca.append(test.actor, @path, line, mark: mark())
                end
              end
            end

            write(test, io, op: :append, bytes: byte_size(line))
          end)
        end

      # Both intents are pending together before either store call runs.
      pids =
        for _ <- writers do
          assert_receive {:in_store_call, pid}, 5_000
          pid
        end

      assert [{"pending", nil}, {"pending", nil}] = states(test)
      for pid <- pids, do: send(pid, :go)

      assert [{:ok, {:confirmed, :ok}}, {:ok, {:confirmed, :ok}}] = Task.await_many(writers)
      assert [{"confirmed", nil}, {"confirmed", nil}] = states(test)

      assert {:ok, content} = Arca.get(test.actor, @path)
      assert Enum.sort(String.split(content, "\n", trim: true)) == ["one", "two"]
    end
  end

  describe "a cancel at the write's boundaries" do
    test "before the intent: the write is lost, nothing is recorded and the store is untouched",
         test do
      cancel!(test)

      assert {:error, :lost} = write(test, fn -> flunk("the store was touched") end)
      assert [] = intents(test)
      refute Arca.exists?(test.actor, @path)
    end

    test "between the intent and the store call: uncertain, settled by the cancel", test do
      io = fn ->
        cancel!(test)
        # The cancel committed the evidence before any byte moved.
        assert [{"uncertain", "cancelled"}] = states(test)
        put(test).()
      end

      assert {:ok, {:uncertain, :hold_lost}} = write(test, io)
      assert [{"uncertain", "cancelled"}] = states(test)
      assert %{state: "cancelled", outcome: "cancelled"} = attempt_row(test)
    end

    test "between the store call and the settlement: uncertain, never confirmed", test do
      io = fn ->
        :ok = put(test).()
        cancel!(test)
        :ok
      end

      assert {:ok, {:uncertain, :hold_lost}} = write(test, io)
      assert [{"uncertain", "cancelled"}] = states(test)
      # Its generation was stored and never settled, so nothing reads it.
      assert {:error, :not_found} = Arca.get(test.actor, @path)
    end

    test "after the settlement: the write stays confirmed", test do
      assert {:ok, {:confirmed, :ok}} = write(test, put(test))
      cancel!(test)

      assert [{"confirmed", nil}] = states(test)
      assert {:error, :lost} = write(test, fn -> flunk("the store was touched") end)
      assert [{"confirmed", nil}] = states(test)
    end

    test "a store that refused after a cancel is still a refusal: nothing was written", test do
      :ok = Arca.put(test.actor, @path, "kept")

      io = fn ->
        cancel!(test)
        {:error, :not_found}
      end

      assert {:ok, {:failed, {:error, :not_found}}} = write(test, io, op: :delete)
      # The cancel's settlement stands; the stale attempt overwrites nothing.
      assert [{"uncertain", "cancelled"}] = states(test)
    end
  end

  describe "losing the row another way" do
    test "a takeover between the intent and the settlement is uncertain, and the successor writes",
         test do
      {:ok, successor} = Agent.start_link(fn -> nil end)

      io = fn ->
        Agent.update(successor, fn _ -> takeover!(test) end)
        put(test, "stale").()
      end

      assert {:ok, {:uncertain, :hold_lost}} = write(test, io)
      assert [{"uncertain", "taken_over"}] = states(test)
      assert %{state: "lapsed", outcome: "uncertain"} = attempt_row(test)

      %{attempt: next, fence: 2} = Agent.get(successor, & &1)
      :ok = ExecutionAttempts.claim(test.actor, next, 2, @runner, Arca.Test.Actor.stored())

      assert {:ok, {:confirmed, :ok}} = write(%{test | attempt: next}, put(test, "new"), fence: 2)
      assert {:ok, "new"} = Arca.get(test.actor, @path)

      # The stale fence is refused outright from here on.
      assert {:error, :lost} = write(test, fn -> flunk("the store was touched") end)
    end

    test "a lapse between the intent and the settlement is uncertain", test do
      io = fn ->
        lease = attempt_row(test).lease_until

        assert {:ok, 1} =
                 ExecutionAttempts.lapse(
                   Arca.Test.SuiteBoot.instance(),
                   test.attempt,
                   lease,
                   Arca.Test.Actor.stored()
                 )

        put(test).()
      end

      assert {:ok, {:uncertain, :hold_lost}} = write(test, io)
      assert [{"uncertain", "lapsed"}] = states(test)
    end

    test "a lease that ran out holds nothing, swept or not", test do
      past = DateTime.add(DateTime.utc_now(), -1, :second)

      from(a in ExecutionAttempt, where: a.attempt == ^test.attempt)
      |> Arca.Repo.update_all(set: [lease_until: past])

      assert {:error, :lost} = write(test, fn -> flunk("the store was touched") end)
      assert [] = intents(test)
    end

    test "a writer killed in its store call leaves its intent to whatever ends the attempt",
         test do
      gate = self()

      writer =
        spawn(fn ->
          write(test, fn ->
            send(gate, :in_store_call)
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :in_store_call, 5_000
      Process.exit(writer, :kill)
      assert [{"pending", nil}] = states(test)

      cancel!(test)
      assert [{"uncertain", "cancelled"}] = states(test)
    end
  end

  describe "what the store answered" do
    test "unknown is uncertain, and the attempt still holds its row", test do
      assert {:ok, {:uncertain, :unknown_outcome}} = write(test, fn -> {:error, :unknown} end)
      assert [{"uncertain", "unknown_outcome"}] = states(test)

      assert ExecutionAttempts.held?(test.actor, test.attempt, 1, @runner)
      assert {:ok, {:confirmed, :ok}} = write(test, put(test))
    end

    test "an append that kept losing is a failed intent: a conflict, nothing appended", test do
      assert {:ok, {:failed, {:error, :precondition_failed}}} =
               write(test, fn -> {:error, :precondition_failed} end, op: :append)

      assert [%{op: "append", state: "failed", reason: "precondition_failed"}] = intents(test)
    end

    test "a refusal settles the intent failed under the reason's name alone", test do
      for {error, reason} <- [
            {{:error, :eacces}, "eacces"},
            {{:error, {:limit_reached, :athanor_storage_bytes, 10}}, "limit_reached"},
            {{:error, {:s3_error, 403}}, "s3_error"},
            {{:error, "AccessDenied for key AKIA-not-kept"}, "error"}
          ] do
        assert {:ok, {:failed, ^error}} = write(test, fn -> error end)
        assert %{state: "failed", reason: ^reason} = List.last(intents(test))
      end

      refute Arca.exists?(test.actor, @path)
    end

    @tag :capture_log
    test "a store call that raised, exited, threw or answered no result is uncertain", test do
      for io <- [
            fn -> raise "the adapter broke" end,
            fn -> exit(:gone) end,
            fn -> throw(:out) end,
            fn -> :written end
          ] do
        assert {:ok, {:uncertain, :io_crashed}} = write(test, io)
      end

      assert List.duplicate({"uncertain", "io_crashed"}, 4) == states(test)
    end
  end

  describe "a database that cannot answer" do
    @tag :capture_log
    test "before the intent: an error, and the store is untouched", test do
      Arca.Repo.query!("DROP TABLE storage_write_intents")

      assert {:error, :database_error} = write(test, fn -> flunk("the store was touched") end)
    end

    @tag :capture_log
    test "after the store applied the write: uncertain, never confirmed", test do
      io = fn ->
        :ok = put(test).()
        Arca.Repo.query!("DROP TABLE storage_write_intents")
        :ok
      end

      assert {:ok, {:uncertain, :unconfirmed}} = write(test, io)
    end
  end

  describe "the retention kind's delete" do
    test "takes settled intents past the cutoff and keeps every pending one", test do
      %{actor: actor} = test

      # One settled write, and one whose store call never answered, so
      # its intent is still pending.
      assert {:ok, {:confirmed, :ok}} = write(test, put(test))
      parked = Task.async(fn -> write(test, fn -> Process.sleep(:infinity) end) end)
      wait_for(fn -> length(intents(test)) == 2 end)

      assert Enum.sort(states(test)) == [{"confirmed", nil}, {"pending", nil}]

      # Both are older than the cutoff; only the settled one may go.
      Arca.Repo.update_all(StorageWriteIntent, set: [inserted_at: days_ago(40)])
      cutoff = Arca.Retention.Kind.days_cutoff(30)
      opts = [athanor_id: actor.athanor_id]

      assert {:ok, 1} =
               ExecutionAttempts.count_intents_before(
                 Arca.Test.SuiteBoot.instance(),
                 cutoff,
                 opts
               )

      assert {:ok, 1} =
               ExecutionAttempts.delete_intents_before(
                 Arca.Test.SuiteBoot.instance(),
                 cutoff,
                 opts
               )

      assert states(test) == [{"pending", nil}]

      # And nothing of another athanor's is counted or taken.
      assert {:ok, 0} =
               ExecutionAttempts.count_intents_before(Arca.Test.SuiteBoot.instance(), cutoff,
                 athanor_id: "ath_gamma"
               )

      # Stopped before the sandbox connection is given back. An assertion
      # that failed earlier stops it too: `Task.async/1` links it to this
      # process, so it dies with the case.
      Task.shutdown(parked, :brutal_kill)
    end

    test "leaves an intent the cutoff does not reach", test do
      %{actor: actor} = test
      assert {:ok, {:confirmed, :ok}} = write(test, put(test))

      cutoff = Arca.Retention.Kind.days_cutoff(30)
      opts = [athanor_id: actor.athanor_id]

      assert {:ok, 0} =
               ExecutionAttempts.count_intents_before(
                 Arca.Test.SuiteBoot.instance(),
                 cutoff,
                 opts
               )

      assert {:ok, 0} =
               ExecutionAttempts.delete_intents_before(
                 Arca.Test.SuiteBoot.instance(),
                 cutoff,
                 opts
               )

      assert [{"confirmed", nil}] = states(test)
    end

    test "the kind prunes inside its own athanor, and counts on a dry run", test do
      %{ctx: ctx} = test
      assert {:ok, {:confirmed, :ok}} = write(test, put(test))
      Arca.Repo.update_all(StorageWriteIntent, set: [inserted_at: days_ago(40)])

      assert Arca.Retention.WriteIntents.key() == "write_intent_days"
      assert Arca.Retention.WriteIntents.unit() == :days
      assert Arca.Retention.WriteIntents in Arca.Retention.kinds()

      actor = Sanctum.Context.actor(ctx)
      assert {:ok, 1} = Arca.Retention.cleanup(actor, "write_intent_days", dry_run: true)
      assert [{"confirmed", nil}] = states(test)

      assert {:ok, 1} = Arca.Retention.cleanup(actor, "write_intent_days")
      assert states(test) == []
    end

    defp days_ago(days), do: DateTime.add(DateTime.utc_now(), -days * 86_400, :second)

    defp wait_for(condition, attempts \\ 200) do
      cond do
        condition.() -> :ok
        attempts == 0 -> flunk("the condition did not hold in time")
        # sleep-ok: poll interval of wait_for's bounded wait (200 tries)
        true -> Process.sleep(10) && wait_for(condition, attempts - 1)
      end
    end
  end

  test "an intent is another athanor's to neither read nor settle", test do
    assert {:ok, {:confirmed, :ok}} = write(test, put(test))

    assert [] =
             ExecutionAttempts.write_intents(
               Arca.Test.Actor.in_athanor("ath_gamma"),
               test.attempt
             )

    assert {:error, :lost} =
             ExecutionAttempts.while_held(
               Arca.Test.Actor.in_athanor("ath_gamma"),
               test.attempt,
               1,
               @runner,
               %{op: :put, path: @path, io: fn _mark -> flunk("the store was touched") end},
               Arca.Test.Actor.stored()
             )
  end
end
