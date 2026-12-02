# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.TelemetryTest do
  use ExUnit.Case, async: false

  alias Opus.Telemetry
  alias Opus.Record

  @function "api#run"

  @runner_control Path.expand("../../../../tests/fixtures/runner_control.json", __DIR__)
  @external_resource @runner_control
  @runner_events (@runner_control |> File.read!() |> Jason.decode!())["events"]["valid"]
  @runner_event_names ~w(invoke.run invoke.tool http.request storage.call)

  setup tags do
    # The bridge publishes each exception event from the emitting process,
    # this test's, and reads the store to do so.
    Cyfr.Test.Sandbox.setup!(tags)
    test_pid = self()

    # Attach telemetry handler for testing
    handler_id = "test-handler-#{:rand.uniform(100_000)}"

    :telemetry.attach_many(
      handler_id,
      [
        [:cyfr, :opus, :execute, :start],
        [:cyfr, :opus, :execute, :stop],
        [:cyfr, :opus, :execute, :exception]
      ],
      fn event, measurements, metadata, _config ->
        send(test_pid, {:telemetry_event, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler_id)
    end)

    ctx = Sanctum.TestContext.local()
    {:ok, ctx: ctx}
  end

  # ============================================================================
  # execute_start/1
  # ============================================================================

  describe "execute_start/1" do
    test "emits [:cyfr, :opus, :execute, :start] event", %{ctx: ctx} do
      record = reagent_run(ctx, "r:local.test-123:0.1.0")

      Telemetry.execute_start(record)

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :start], measurements, metadata}

      assert is_integer(measurements.system_time)
      assert metadata.execution_id == record.id
      assert metadata.reference == "r:local.test-123:0.1.0"
      assert metadata.function == @function
      assert metadata.user_id == ctx.user_id
      refute Map.has_key?(metadata, :component)
      refute Map.has_key?(metadata, :component_type)
    end

    test "formats registry reference correctly", %{ctx: ctx} do
      record = reagent_run(ctx, "r:cyfr.calculator:1.0.0")

      Telemetry.execute_start(record)

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :start], _measurements, metadata}
      assert metadata.reference == "r:cyfr.calculator:1.0.0"
    end

    test "formats local reference correctly", %{ctx: ctx} do
      record = reagent_run(ctx, "r:local.my-reagent:0.1.0")

      Telemetry.execute_start(record)

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :start], _measurements, metadata}
      assert metadata.reference == "r:local.my-reagent:0.1.0"
    end

    test "a turn's root carries its agent's reference and no function", %{ctx: ctx} do
      record = Record.new(ctx, "agent:local.aqua", %{}, kind: "turn")

      Telemetry.execute_start(record)

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :start], _measurements, metadata}
      assert {metadata.reference, metadata.function} == {"agent:local.aqua", nil}
    end

    test "carries the function the run calls", %{ctx: ctx} do
      record = reagent_run(ctx, "r:local.openai:2.0.0", "model:chat/chat@1.0.0#chat")

      Telemetry.execute_start(record)

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :start], _measurements, metadata}
      assert metadata.function == "model:chat/chat@1.0.0#chat"
    end
  end

  # ============================================================================
  # execute_stop/2
  # ============================================================================

  describe "execute_stop/2" do
    test "emits [:cyfr, :opus, :execute, :stop] event", %{ctx: ctx} do
      record = reagent_run(ctx)
      completed = Record.complete(record, %{"result" => 42})

      Telemetry.execute_stop(completed)

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :stop], measurements, metadata}

      assert is_integer(measurements.duration)
      assert measurements.duration >= 0
      assert metadata.outcome == :success
    end

    test "includes duration from record", %{ctx: ctx} do
      record = reagent_run(ctx)
      # sleep-ok: 10 ms of run, so the stop event's duration is at least 10 ms
      :timer.sleep(10)
      completed = Record.complete(record, %{})

      Telemetry.execute_stop(completed)

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :stop], measurements, _metadata}

      # Duration should be in nanoseconds (ms * 1_000_000)
      assert measurements.duration >= 10 * 1_000_000
    end

    test "includes all required metadata", %{ctx: ctx} do
      record = reagent_run(ctx, "r:local.test-456:0.1.0")

      completed = Record.complete(record, %{})

      Telemetry.execute_stop(completed)

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :stop], _measurements, metadata}

      assert metadata.execution_id == record.id
      assert metadata.reference == "r:local.test-456:0.1.0"
      assert metadata.function == @function
      refute Map.has_key?(metadata, :component)
      refute Map.has_key?(metadata, :component_type)
      assert metadata.user_id == ctx.user_id
      assert metadata.outcome == :success
    end
  end

  # ============================================================================
  # execute_exception/2
  # ============================================================================

  describe "execute_exception/2" do
    test "emits [:cyfr, :opus, :execute, :exception] event", %{ctx: ctx} do
      record = reagent_run(ctx)
      failed = Record.fail(record, "Something went wrong")

      Telemetry.execute_exception(failed, "Something went wrong")

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :exception], measurements,
                      metadata}

      assert is_integer(measurements.duration)
      assert metadata.outcome == :failure
      assert metadata.error == "Something went wrong"
    end

    test "includes duration from record", %{ctx: ctx} do
      record = reagent_run(ctx)
      # sleep-ok: 10 ms of run, so the exception event's duration is at least 10 ms
      :timer.sleep(10)
      failed = Record.fail(record, "timeout")

      Telemetry.execute_exception(failed, "timeout")

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :exception], measurements,
                      _metadata}

      assert measurements.duration >= 10 * 1_000_000
    end

    test "renders a non-string error through the table", %{ctx: ctx} do
      record = reagent_run(ctx)
      failed = Record.fail(record, "error")

      Telemetry.execute_exception(failed, {:badmatch, :unexpected})

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :exception], _measurements,
                      metadata}

      # Rendered through the table: an unknown term reads as the fixed
      # sentence, never its spelling.
      assert metadata.error == Prima.Refusal.unconfirmed()
    end

    test "includes all required metadata", %{ctx: ctx} do
      record = reagent_run(ctx, "r:cyfr.myapp:2.0.0")

      failed = Record.fail(record, "Network timeout")

      Telemetry.execute_exception(failed, "Network timeout")

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :exception], _measurements,
                      metadata}

      assert metadata.execution_id == record.id
      assert metadata.reference == "r:cyfr.myapp:2.0.0"
      assert metadata.function == @function
      refute Map.has_key?(metadata, :component)
      refute Map.has_key?(metadata, :component_type)
      assert metadata.user_id == ctx.user_id
      assert metadata.outcome == :failure
      assert metadata.error == "Network timeout"
    end
  end

  # ============================================================================
  # row_failed/3
  # ============================================================================

  describe "row_failed/3" do
    @started ~U[2026-11-09 10:00:00.000001Z]
    @ended ~U[2026-11-09 10:00:00.012001Z]

    defp row(function) do
      %{
        id: "exec_row_failed",
        request_id: "req_row_failed",
        reference: "r:local.parent:1.0.0",
        function: function,
        user_id: "user_row_failed",
        athanor_id: "ath_row_failed",
        parent_execution_id: nil,
        started_at: @started
      }
    end

    defp failure(error, duration_ms),
      do: %{error: error, error_class: :cancelled, ended_at: @ended, duration_ms: duration_ms}

    test "reports a row failed from outside with its stored reference and function" do
      Telemetry.row_failed(
        Arca.Test.SuiteBoot.instance(),
        row(@function),
        failure("Parent execution (exec_p) terminated", 12)
      )

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :exception], measurements,
                      metadata}

      assert measurements.duration == 12 * 1_000_000
      assert is_integer(measurements.system_time)

      assert metadata == %{
               execution_id: "exec_row_failed",
               instance: Arca.Test.SuiteBoot.instance(),
               request_id: "req_row_failed",
               reference: "r:local.parent:1.0.0",
               function: @function,
               user_id: "user_row_failed",
               athanor_id: "ath_row_failed",
               parent_execution_id: nil,
               outcome: :failure,
               error: "Parent execution (exec_p) terminated",
               error_class: :cancelled,
               started_at: @started,
               ended_at: @ended,
               duration_ms: 12,
               origin: nil,
               retryable: false
             }
    end

    test "reports a root row's stored origin, and none for a child's, which stores its parent's" do
      root = Map.merge(row(@function), %{origin: "schedule", parent_execution_id: nil})
      child = Map.merge(row(@function), %{origin: "schedule", parent_execution_id: "exec_p"})

      Telemetry.row_failed(
        Arca.Test.SuiteBoot.instance(),
        root,
        failure("Execution terminated", 0)
      )

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :exception], _,
                      %{origin: root_origin}}

      Telemetry.row_failed(
        Arca.Test.SuiteBoot.instance(),
        child,
        failure("Parent execution (exec_p) terminated", 0)
      )

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :exception], _,
                      %{origin: child_origin}}

      assert {root_origin, child_origin} == {:schedule, nil}
    end

    test "reports no function for a row that names none, or a scan that read none" do
      for row <- [row(nil), Map.delete(row(@function), :function)] do
        Telemetry.row_failed(
          Arca.Test.SuiteBoot.instance(),
          row,
          failure("Execution terminated", 0)
        )

        assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :exception], _,
                        %{function: nil}}
      end
    end
  end

  # A root's end fails its open children from outside their runners
  # (`Opus.Dispatch.settled/2`): the tray counts only the root
  # (`Cyfr.TelemetryBridge`).
  describe "a lapsed root and the child its end settled" do
    setup do
      ctx = %{Sanctum.TestContext.local(:api) | athanor_id: Prima.UUID7.generate_id("ath")}
      Arca.Test.Actor.athanor!(ctx.athanor_id)
      root = Cyfr.Test.AttemptFixtures.attached!(ctx: ctx)

      on_exit(fn ->
        Prima.Test.Slots.clear_unreaped(
          Opus.Slots,
          Opus.Attempt.slot_key(ctx.instance, root.athanor_id)
        )
      end)

      Cyfr.Test.Sandbox.stop_work_on_exit()

      child =
        Record.new(ctx, "r:local.settled-child:1.0.0", %{"function" => @function, "args" => %{}},
          function: @function,
          parent_execution_id: root.execution_id,
          root_execution_id: root.execution_id
        )

      {:ok, grant} = Record.inherited_grant(ctx.instance, ctx.athanor_id, root.execution_id)
      :ok = Record.write_started(ctx, child, parent_attempt: root.attempt, grant: grant)

      {:ok, root: root, child: child}
    end

    test "the root's failure reaches the tray and the child's does not", %{
      root: root,
      child: child
    } do
      instance = Arca.Test.SuiteBoot.instance()
      actor = Prima.Actor.in_athanor(instance, root.athanor_id)
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.notify(actor))
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.executions(actor))
      root_id = root.execution_id
      child_id = child.id

      assert {:ok, [_]} = Opus.Lapse.boot(instance, root.service, root.boot, [root.attempt])

      assert_receive %Cyfr.Bus.Notify{kind: :execution_failed, payload: %{execution_id: ^root_id}}

      # The bridge delivers each event's messages in order from the emitting
      # process: the child's notification, were there one, follows its
      # failed message.
      assert_receive %Cyfr.Bus.Execution{kind: :failed, execution_id: ^child_id}

      refute_received %Cyfr.Bus.Notify{payload: %{execution_id: ^child_id}}
    end
  end

  # ============================================================================
  # Event Ordering
  # ============================================================================

  describe "event ordering" do
    test "start event precedes stop event in typical flow", %{ctx: ctx} do
      record = reagent_run(ctx)

      Telemetry.execute_start(record)
      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :start], _start_measurements, _}

      # sleep-ok: the clock ticks between start and stop, so the stop's duration is above zero
      :timer.sleep(5)
      completed = Record.complete(record, %{})
      Telemetry.execute_stop(completed)
      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :stop], stop_measurements, _}

      # Stop duration should be greater than time between events
      assert stop_measurements.duration > 0
    end

    test "start event precedes exception event in error flow", %{ctx: ctx} do
      record = reagent_run(ctx)

      Telemetry.execute_start(record)
      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :start], _, _}

      # sleep-ok: the clock ticks between start and failure, so the exception's duration is above
      # zero
      :timer.sleep(5)
      failed = Record.fail(record, "error")
      Telemetry.execute_exception(failed, "error")

      assert_receive {:telemetry_event, [:cyfr, :opus, :execute, :exception],
                      exception_measurements, _}

      assert exception_measurements.duration > 0
    end
  end

  # ============================================================================
  # A runner's events
  # ============================================================================

  describe "a runner's events" do
    setup do
      test = self()
      handler = "test-runner-events-#{System.unique_integer([:positive])}"

      events = Enum.map(@runner_event_names, &Opus.Host.RunnerEvents.event/1)
      :ok = :telemetry.attach_many(handler, events, &__MODULE__.forward_runner_event/4, test)
      on_exit(fn -> :telemetry.detach(handler) end)
      :ok
    end

    test "a child run and a tool call are emitted as invoke.run and invoke.tool, each with " <>
           "its duration under the execution that made it" do
      for {name, event} <- [
            {"invoke.run", [:cyfr, :locus, :runtime, :invoke, :run]},
            {"invoke.tool", [:cyfr, :locus, :runtime, :invoke, :tool]}
          ] do
        %{"message" => message} = emitted!(name)

        assert_receive {:runner_event, ^event, measurements, metadata}
        assert measurements == %{duration_ms: message["measurements"]["duration_ms"]}
        assert metadata == %{parent_execution_id: message["metadata"]["parent_execution_id"]}
      end
    end

    test "an HTTP request and a storage call name the entry that made them as entry_ref" do
      for {name, keys} <- [
            {"http.request", ~w(entry_ref hostname method status)a},
            {"storage.call", ~w(action entry_ref status)a}
          ] do
        %{"message" => message} = emitted!(name)
        event = Opus.Host.RunnerEvents.event(name)

        assert_receive {:runner_event, ^event, _measurements, metadata}

        assert metadata == Map.new(message["metadata"], &emitted_member/1)

        assert "r:" <> _ = metadata.entry_ref
        assert Enum.sort(Map.keys(metadata)) == keys
      end
    end
  end

  @doc false
  def forward_runner_event(event, measurements, metadata, test),
    do: send(test, {:runner_event, event, measurements, metadata})

  # The first valid vector of the runner's event `name`
  # (`tests/fixtures/runner_control.json`), its line read as a worker
  # service reads it and emitted.
  defp emitted!(name) do
    vector = Enum.find(@runner_events, &(&1["message"]["name"] == name))
    assert {:ok, event} = Prima.RunnerControl.decode(vector["line"])
    assert :ok = Opus.Host.RunnerEvents.emit([event])
    vector
  end

  # A status word is emitted as its atom; every other member is the
  # record's own value.
  defp emitted_member({"status", word}) when is_binary(word),
    do: {:status, String.to_existing_atom(word)}

  defp emitted_member({member, value}), do: {String.to_existing_atom(member), value}

  # A reagent's run of `reference`, its input the call document of
  # `function`.
  defp reagent_run(ctx, reference \\ "r:local.test:0.1.0", function \\ @function) do
    Record.new(ctx, reference, %{"function" => function, "args" => %{}}, function: function)
  end
end
