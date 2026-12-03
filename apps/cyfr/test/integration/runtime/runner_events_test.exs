# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)

defmodule Cyfr.RunnerEventsTest do
  @moduledoc """
  A runner's operator events reach the control plane, which emits them
  (`Opus.Host.RunnerEvents`): the runner writes each on its control
  channel, its worker service forwards them in a batch, and CYFR's
  listener reads the batch whole. A guest's tool call is an `invoke.tool`
  event under the execution that made it, whatever the tool and action it
  names, however long and whatever bytes they hold, so every event the
  runner writes is one its service reads, and no guest can have its
  runner retired, or its run fail, by what it names.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Cyfr.Test.{RuntimeService, TwoServices}
  alias Cyfr.Test.NestedExecution, as: Probe
  alias Sanctum.Consent.Bootstrap

  @moduletag timeout: 120_000

  @event [:cyfr, :locus, :runtime, :invoke, :tool]

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    test_path =
      Path.join(System.tmp_dir!(), "runner_events_#{System.unique_integer([:positive])}")

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    unique = System.unique_integer([:positive])

    {:ok, athanor} =
      Arca.Athanors.insert(Prima.Actor.system(Arca.Test.SuiteBoot.instance()), %{
        name: "Events #{unique}",
        slug: "events-#{unique}",
        owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
        created_by: "system"
      })

    ctx = %{Sanctum.TestContext.local(:api) | athanor_id: athanor.id}
    Sanctum.TestContext.ready!(ctx.athanor_id)

    test = self()
    id = "runner-events-test-#{unique}"
    :ok = :telemetry.attach(id, @event, &__MODULE__.forward/4, test)

    on_exit(fn ->
      :telemetry.detach(id)

      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )

      File.rm_rf!(test_path)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    :ok = Probe.publish_probe!(ctx)
    {:ok, _bootstrapped} = Bootstrap.run(ctx)
    {:ok, ctx: ctx}
  end

  @doc false
  def forward(_event, measurements, metadata, test),
    do: send(test, {:tool_event, measurements, metadata})

  test "a guest's tool calls are each an event under its execution, whatever they name, and " <>
         "every event reaches CYFR without its runner retired",
       %{ctx: ctx} do
    # Tools its consent does not grant, each named `tool` `action`: CYFR
    # refuses every call, and the runner reports each.
    names = [
      # 257 bytes.
      {String.duplicate("a", 200), String.duplicate("b", 56)},
      # A two-byte character across the 256th byte.
      {String.duplicate("c", 200), String.duplicate("d", 54) <> "é" <> "e"},
      # A four-byte character across it.
      {String.duplicate("f", 200), String.duplicate("g", 54) <> "𝄞"},
      # Quotes and backslashes a line escapes, two bytes each.
      {String.duplicate(~S("), 150), String.duplicate("\\", 150)},
      # Control bytes a line escapes, six bytes each.
      {String.duplicate(<<1>>, 150), String.duplicate(<<31>>, 150)}
    ]

    execution_id = Prima.UUID7.execution_id()
    calls = Enum.map(names, fn {tool, action} -> %{"call" => Probe.tool(tool, action)} end)

    {:ok, result} =
      Opus.run_root(ctx, :default, Probe.probe_ref(), Probe.steps(calls),
        execution_id: execution_id
      )

    # Every call was refused, as CYFR refuses a tool its consent lacks,
    # and the run completed all the same.
    assert result.status == :completed
    assert length(result.output) == length(names)
    assert Enum.all?(result.output, &match?(%{"err" => %{"refused" => _}}, &1))

    # Every operator event of this VM reaches the handler: this run's are
    # told apart by the execution that made the call, as the runner names
    # it: the events stay the host's.
    sent = Prima.Instance.Wire.encode(ctx.instance, execution_id)

    for _call <- names do
      assert_receive {:tool_event, %{duration_ms: ms}, %{parent_execution_id: ^sent} = metadata},
                     10_000

      assert is_integer(ms)
      assert metadata == %{parent_execution_id: sent}
    end

    # The runner was never retired for what its guest named: it completed
    # clean and is kept, and no runner's exit was reported.
    wait_until(fn -> RuntimeService.status().attempts == [] end, 10_000)
    assert %{runners: %{busy: 0, tainted: 0, idle: idle}} = RuntimeService.status()
    assert idle >= 1
  end
end
