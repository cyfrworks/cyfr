# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.GenServerCatchallTest do
  @moduledoc """
  Every named GenServer with a catch-all `handle_info/2` survives an
  unexpected message and logs its shape, bounded and without its values.

  Discovers named GenServers using `Prima.LoggerContext.unexpected/3` and
  requires each to have a behavioral probe or an explicit exemption.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @unexpected_msg :unexpected_test_message

  # Probed live: named, started by the app under test, or registered
  # under the suite's opening of its CYFR (`Arca.Instance.via/2`).
  @genservers [
    {Aqua.Loop.Worker, "Loop.Worker"},
    {Aqua.PageCalls, "PageCalls"},
    {Arca.Cache.Sweeper, "Sweeper"},
    {Cyfr.TelemetryBridge, "TelemetryBridge"},
    {Cyfr.StorageReserve.Readings, "StorageReserve.Readings"},
    {Cyfr.StandingWatch, "StandingWatch"},
    {Cyfr.Instances.Opener, "Instances.Opener"},
    {Arca.AuditHandler, "AuditHandler"},
    {Prism.TinctureRegistry, "TinctureRegistry"},
    {Arca.RecordSink, "RecordSink"},
    {Arca.WriteTurn, "WriteTurn"},
    {Prima.RateLimiter, "RateLimiter"},
    {Opus.Slots, "Slots"},
    {Opus.Events.Sequence, "Events.Sequence"},
    {Compendium.ProjectionReconciler, "ProjectionReconciler"},
    {Cyfr.ReleaseChannel, "ReleaseChannel"},
    {Sanctum.Outstanding, "Outstanding"},
    {Sanctum.Authority.BudgetCounter, "BudgetCounter"}
  ]

  # Named adopters not probed live, each with the reason it cannot be:
  # gated off (returns :ignore) or not started in the test environment.
  @not_probed %{
    Cyfr.RetentionScheduler => "gated by :retention_scheduler_enabled",
    Opus.Schedules.Scheduler => "gated by :cron_scheduler_enabled",
    Aqua.ScheduleNotes => "gated by :schedule_notes_enabled; probed on an instance below",
    Aqua.Crew => "gated by :crew_delivery_enabled; probed on an instance below",
    Aqua.Nudge => "gated by :nudge_enabled; probed on an instance below",
    Aqua.ScheduleTurns => "gated by :schedule_turns_enabled; probed on an instance below",
    Opus.Brain.Cleanup => "gated by :brain_cleanup_enabled; probed on an instance below",
    Aqua.RunnerRecovery => "gated by :thread_recovery",
    Aqua.Status => "gated by :status_watch_enabled; probed on an instance in its own test",
    Cyfr.Instances.Lease => "gated by :control_plane_claim_enabled; probed in instances_test.exs",
    Cyfr.StorageReserve =>
      "started by an opening, which the sandboxed test boot leaves out; probed on an instance in its own test",
    Opus.Sweeper => "gated by :execution_sweeper_enabled",
    Opus.ArchiveWatch => "gated by :execution_archive_watch_enabled",
    Opus.WorkerWatch => "gated by :worker_watch_enabled",
    Opus.ToolServers.Reconciler => "gated by :tool_server_reconciler_enabled",
    Sanctum.RunningTasks => "probing would race real request tracking",
    Sanctum.Authority.BudgetGuard => "guards live invoke budgets"
  }

  # The libs the control plane's release holds. Locus's adopters, the
  # runtime's among them, run in their own VMs and are rostered by their own suites.
  @release_libs ~w(apps/cyfr/lib apps/arca/lib apps/sanctum/lib)

  describe "catch-all handle_info/2" do
    for {mod, label} <- @genservers do
      test "#{label} (#{mod}) survives unexpected message and logs warning" do
        mod = unquote(mod)
        pid = Process.whereis(mod) || Arca.Instance.whereis(Arca.Test.SuiteBoot.instance(), mod)

        if is_nil(pid) do
          flunk("#{inspect(mod)} is not running — cannot test catch-all handle_info/2")
        end

        assert Process.alive?(pid), "#{inspect(mod)} should be alive before sending message"

        log =
          capture_log(fn ->
            send(pid, @unexpected_msg)
            :sys.get_state(pid)
          end)

        assert Process.alive?(pid),
               "#{inspect(mod)} should still be alive after receiving unexpected message"

        assert log =~ "unexpected message",
               "Expected #{inspect(mod)} to log 'unexpected message', got: #{inspect(log)}"

        assert log =~ inspect(@unexpected_msg),
               "Expected log to contain #{inspect(@unexpected_msg)}, got: #{inspect(log)}"
      end
    end
  end

  describe "an execution's event buffer" do
    # One unnamed buffer per execution, so it is probed on an instance of
    # its own. It reads the execution's row for its durable prefix when it
    # starts, so it needs the sandbox connection.
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      :ok
    end

    for message <- [@unexpected_msg, {:random, "payload"}] do
      test "survives #{inspect(message)} and logs it" do
        id = "exec_catchall_#{System.unique_integer([:positive])}"

        {:ok, pid} =
          GenServer.start_link(
            Opus.Events,
            {Arca.Test.SuiteBoot.instance(), id, "ath_catchall"},
            []
          )

        assert capture_log(fn ->
                 send(pid, unquote(Macro.escape(message)))
                 :sys.get_state(pid)
               end) =~ "unexpected message"

        assert Process.alive?(pid)
        GenServer.stop(pid)
      end
    end
  end

  describe "the schedule-notes keeper" do
    # Off under the suite (`:schedule_notes_enabled`), so it is probed on
    # a keeper of its own, which drains at its start and so needs the
    # sandbox connection.
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      previous = Application.fetch_env(:cyfr, :schedule_notes_enabled)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:cyfr, :schedule_notes_enabled, value)
          :error -> Application.delete_env(:cyfr, :schedule_notes_enabled)
        end
      end)

      Application.put_env(:cyfr, :schedule_notes_enabled, true)
      :ok
    end

    for message <- [@unexpected_msg, {:random, "payload"}] do
      test "survives #{inspect(message)} and logs it" do
        pid = start_supervised!({Aqua.ScheduleNotes, tick_ms: :timer.hours(1)})

        assert capture_log(fn ->
                 send(pid, unquote(Macro.escape(message)))
                 :sys.get_state(pid)
               end) =~ "unexpected message"

        assert Process.alive?(pid)
      end
    end
  end

  describe "the schedules' turn consumer" do
    # Off under the suite (`:schedule_turns_enabled`), so it is probed on a
    # consumer of its own, which drains at its start and so needs the
    # sandbox connection.
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      Prima.Test.Env.put_app_env(:cyfr, :schedule_turns_enabled, true)
      :ok
    end

    for message <- [@unexpected_msg, {:random, "payload"}] do
      test "survives #{inspect(message)} and logs it" do
        pid = start_supervised!({Aqua.ScheduleTurns, tick_ms: :timer.hours(1)})

        assert capture_log(fn ->
                 send(pid, unquote(Macro.escape(message)))
                 :sys.get_state(pid)
               end) =~ "unexpected message"

        assert Process.alive?(pid)
      end
    end
  end

  describe "the consumer of the removals forgetting owes" do
    # Off under the suite (`:brain_cleanup_enabled`), so it is probed on a
    # consumer of its own, which drains at its start and so needs the
    # sandbox connection.
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      Prima.Test.Env.put_app_env(:cyfr, :brain_cleanup_enabled, true)
      :ok
    end

    for message <- [@unexpected_msg, {:random, "payload"}] do
      test "survives #{inspect(message)} and logs it" do
        pid = start_supervised!({Opus.Brain.Cleanup, tick_ms: :timer.hours(1)})

        assert capture_log(fn ->
                 send(pid, unquote(Macro.escape(message)))
                 :sys.get_state(pid)
               end) =~ "unexpected message"

        assert Process.alive?(pid)
      end
    end
  end

  describe "the crew's delivery consumer" do
    # Off under the suite (`:crew_delivery_enabled`), so it is probed on a
    # consumer of its own, which drains at its start and so needs the
    # sandbox connection.
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      Prima.Test.Env.put_app_env(:cyfr, :crew_delivery_enabled, true)
      :ok
    end

    for message <- [@unexpected_msg, {:random, "payload"}] do
      test "survives #{inspect(message)} and logs it" do
        pid = start_supervised!({Aqua.Crew, tick_ms: :timer.hours(1)})

        assert capture_log(fn ->
                 send(pid, unquote(Macro.escape(message)))
                 :sys.get_state(pid)
               end) =~ "unexpected message"

        assert Process.alive?(pid)
      end
    end
  end

  describe "the nudge of quiet workspace threads" do
    # Off under the suite (`:nudge_enabled`), so it is probed on a process
    # of its own, which ticks at its start and so needs the sandbox
    # connection.
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      Prima.Test.Env.put_app_env(:cyfr, :nudge_enabled, true)
      :ok
    end

    for message <- [@unexpected_msg, {:random, "payload"}] do
      test "survives #{inspect(message)} and logs it" do
        pid = start_supervised!({Aqua.Nudge, tick_ms: :timer.hours(1)})

        assert capture_log(fn ->
                 send(pid, unquote(Macro.escape(message)))
                 :sys.get_state(pid)
               end) =~ "unexpected message"

        assert Process.alive?(pid)
      end
    end
  end

  describe "an execution's attempt" do
    # Ended by its waiter, the attempt lapses what was dispatched to this
    # boot, which it reads on the sandbox connection.
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      :ok
    end

    # One unnamed attempt per open execution, registered under its id, so
    # it is probed on an instance of its own. It is opened as admission
    # opens one, under this boot (`Opus.Admission`), by a waiter of its
    # own, so the probe also sees the attempt end when its waiter does.
    for message <- [@unexpected_msg, {:random, "payload"}] do
      test "survives #{inspect(message)} and logs it" do
        ctx = Sanctum.TestContext.local()
        record = Opus.Record.new(ctx, "r:local.catchall:0.1.0", %{})
        test = self()

        waiter =
          Task.async(fn ->
            {:ok, pid} =
              Opus.Attempt.open(
                execution_id: record.id,
                attempt: record.attempt,
                ctx: ctx,
                authority: Prima.Authority.zero(),
                entry_ref: "r:local.catchall:0.1.0",
                close: %Opus.Close{ctx: ctx, record: record, admission: []},
                worker: Cyfr.Test.AttemptFixtures.unreachable_worker("wrk_catchall"),
                boot_id: Arca.Test.SuiteBoot.activation(),
                activation: Arca.Test.SuiteBoot.activation()
              )

            send(test, {:opened, pid})
            receive do: (:done -> :ok)
          end)

        assert_receive {:opened, pid}, 5_000

        log =
          capture_log(fn ->
            send(pid, unquote(Macro.escape(message)))
            :sys.get_state(pid)
            assert Process.alive?(pid)

            ref = Process.monitor(pid)
            send(waiter.pid, :done)
            Task.await(waiter)
            assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000
          end)

        assert log =~ "unexpected message"
        refute log =~ "FunctionClauseError"
      end
    end
  end

  describe "the roster derives from the adopters" do
    # Static analysis over every lib file, like its sibling seam tests.
    # They read the whole tree concurrently under a full-suite run and the
    # default 60s deadline is a file-IO race, not a property of the check.
    @tag timeout: :infinity
    test "every named adopter of the helper is probed or excused" do
      root = Path.expand("../../../..", __DIR__)

      rostered =
        MapSet.union(
          MapSet.new(@genservers, fn {mod, _} -> mod end),
          MapSet.new(Map.keys(@not_probed))
        )

      adopters =
        for dir <- @release_libs,
            path <- Prima.Test.SourceTree.files!(Path.join([root, dir, "**/*.ex"])),
            source = Prima.Test.SourceTree.read(path),
            String.contains?(source, "Prima.LoggerContext.unexpected(__MODULE__"),
            # Either spelling registers the app-wide name: `name: __MODULE__`,
            # or `:name, __MODULE__` as the default of a `:name` option.
            String.match?(source, ~r/name: __MODULE__|:name, __MODULE__/),
            [_, mod] <-
              Regex.scan(~r/defmodule ([\w.]+) do/, source, capture: :all) |> Enum.take(1),
            do: Module.safe_concat([mod])

      missing = Enum.reject(adopters, &MapSet.member?(rostered, &1))

      assert missing == [],
             "named GenServers adopted Prima.LoggerContext.unexpected/3 without joining this " <>
               "test's roster (probe them, or excuse them with a reason): #{inspect(missing)}"
    end
  end

  describe "the helper logs a message's shape" do
    # The line from the module prefix to its end: what the helper wrote,
    # without the formatter's timestamp and level.
    defp helper_line(log) do
      [line] = Regex.run(~r/\[Cyfr\.GenServerCatchallTest\] unexpected message: .*/, log)
      line
    end

    test "a huge term logs a bounded line" do
      huge = %{blob: String.duplicate("x", 1_000_000), list: Enum.to_list(1..100_000)}

      log = capture_log(fn -> Prima.LoggerContext.unexpected(__MODULE__, huge) end)

      assert log =~ "unexpected message"
      refute log =~ "xxxx"

      assert String.length(helper_line(log)) <= 200,
             "the unexpected-message line is unbounded (#{String.length(log)} chars) — " <>
               "the helper exists to keep a stray huge term out of the log"
    end

    test "a secret-bearing message logs its shape and never the secret" do
      secret = "sk-live-4f9a1c2e7b0d4e6f8a1b3c5d7e9f0a2b"

      messages = [
        {:thread_event, %{"content" => secret}},
        %{token: secret, athanor_id: "ath_1"},
        %URI{userinfo: secret, host: "example.com"},
        secret,
        [secret, {:credential, secret}],
        {secret, :tail}
      ]

      for message <- messages do
        log = capture_log(fn -> Prima.LoggerContext.unexpected(__MODULE__, message) end)

        assert log =~ "unexpected message"
        refute log =~ "sk-live", "the log carried the secret: #{log}"
      end
    end

    test "the shape names the tuple's tag and arity, the struct's module and keys" do
      log = capture_log(fn -> Prima.LoggerContext.unexpected(__MODULE__, {:ping, 1, 2}) end)
      assert helper_line(log) =~ "tuple :ping/3"

      log = capture_log(fn -> Prima.LoggerContext.unexpected(__MODULE__, %URI{host: "h"}) end)
      assert helper_line(log) =~ "%URI{:authority, :fragment, :host"
      refute log =~ ~s("h")

      keys = ~w(key_01 key_02 key_03 key_04 key_05 key_06 key_07 key_08 key_09 key_10
                key_11 key_12 key_13 key_14 key_15 key_16 key_17 key_18 key_19 key_20)a

      map = Map.new(Enum.zip(keys, 1..20))
      log = capture_log(fn -> Prima.LoggerContext.unexpected(__MODULE__, map) end)
      assert helper_line(log) =~ "map/20 [:key_01,"
      assert log =~ ":key_10]"
      refute log =~ ":key_11"
    end

    test "the level is the caller's" do
      # The suite logs at :warning; this synchronous test lowers it and
      # puts it back.
      previous = Logger.level()
      on_exit(fn -> Logger.configure(level: previous) end)
      Logger.configure(level: :debug)

      log =
        capture_log([level: :debug], fn ->
          Prima.LoggerContext.unexpected(__MODULE__, :sibling_broadcast, :debug)
        end)

      assert log =~ "[debug]"
      assert helper_line(log) =~ ":sibling_broadcast"
    end
  end
end
