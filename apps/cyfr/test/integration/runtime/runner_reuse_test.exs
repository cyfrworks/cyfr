# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)

defmodule Cyfr.RunnerReuseTest do
  @moduledoc """
  A runner the pool reuses carries nothing of the subtree it ran before.
  The pool keeps a runner that completed clean idle for its athanor and
  hands it to that athanor's next subtree, so a second run of an athanor
  runs in the runner of the first. The athanor here is one of the test's
  own, so the first run's runner is the only one idle for it.

  The first run begins a child in its runner and waits for it. While the
  second is held at a host call in that same runner, the service reports
  it holding the second's attempt alone; a kill of the first, an
  execution this boot already ended, reaches nothing, and a kill of an
  execution no runner held answers `not_found` however busy the runner
  is; the second entered with its own authority and completes clean in
  the runner. What happened is read at the wire, the status the service
  answers and the rows.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Opus.WorkerClient
  alias Cyfr.Test.{RuntimeService, TwoServices}
  alias Cyfr.Test.NestedExecution, as: Probe
  alias Sanctum.Consent.{Bootstrap}

  @moduletag timeout: 120_000

  @probe_node "r:local.nested-probe"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    test_path = Path.join(System.tmp_dir!(), "runner_reuse_#{System.unique_integer([:positive])}")
    keys = [:test_storage]
    previous = Map.new(keys, &{&1, Application.get_env(:arca, &1)})
    Application.put_env(:arca, :test_storage, {:local, test_path})

    unique = System.unique_integer([:positive])

    {:ok, athanor} =
      Arca.Athanors.insert(Prima.Actor.system(Arca.Test.SuiteBoot.instance()), %{
        name: "Reuse #{unique}",
        slug: "reuse-#{unique}",
        owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
        created_by: "system"
      })

    ctx = %{Sanctum.TestContext.local(:api) | athanor_id: athanor.id}
    Sanctum.TestContext.ready!(ctx.athanor_id)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )

      File.rm_rf!(test_path)

      for {key, value} <- previous do
        if value,
          do: Application.put_env(:arca, key, value),
          else: Application.delete_env(:arca, key)
      end
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    :ok = Probe.publish_probe!(ctx)
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert @probe_node in minted

    {:ok, ctx: ctx}
  end

  test "a pooled runner reused by a second run carries nothing of the first", %{ctx: ctx} do
    first_id = Prima.UUID7.execution_id()

    {:ok, first} =
      Opus.run_root(
        ctx,
        :default,
        Probe.probe_ref(),
        Probe.steps([%{"start" => Probe.run(Probe.echo(%{"first" => true}))}, %{"wait" => 0}]),
        execution_id: first_id
      )

    assert first.status == :completed
    # The start answers nothing; the wait, the child's result (its echo's
    # JSON text) as the JSON text CYFR answered the probe's call with.
    assert [%{"ok" => nil}, %{"ok" => answered}] = first.output
    assert answered |> Jason.decode!() |> Jason.decode!() == %{"first" => true}

    runner = runner_of(ctx, first_id)
    first_attempt = attempt_of(ctx, first_id)

    # The first run's runner is back in the pool, idle for this athanor,
    # once the service holds none of its attempts.
    wait_until(fn -> first_attempt not in RuntimeService.status().attempts end, 10_000)

    # The second run asks for a catalog tool and is held at that call, in
    # the middle of its work.
    second_id = Prima.UUID7.execution_id()
    TwoServices.hold!(:tool_call, second_id, once: true)
    test_pid = self()
    input = Probe.held_input()

    spawn(fn ->
      send(
        test_pid,
        {:second, Opus.run_root(ctx, :default, Probe.probe_ref(), input, execution_id: second_id)}
      )
    end)

    assert_receive {:held, ^second_id, call}, 30_000

    assert runner_of(ctx, second_id) == runner
    assert %{attempts: [second_attempt]} = RuntimeService.status()
    assert second_attempt == attempt_of(ctx, second_id)

    # A kill of the first run is one of an execution this boot already
    # ended: answered, and never reaching the runner now running the
    # second. A kill of an execution no runner held is not found, however
    # busy the runners are.
    assert :ok = WorkerClient.kill(ctx.instance, RuntimeService.endpoint(), first_id)

    assert {:error, :not_found} =
             WorkerClient.kill(
               ctx.instance,
               RuntimeService.endpoint(),
               Prima.UUID7.execution_id()
             )

    assert %{attempts: [^second_attempt], runners: %{busy: 1, tainted: 0}} =
             RuntimeService.status()

    authority = TwoServices.entered(second_id)
    assert authority.cursor == {:bound, @probe_node}
    assert authority.depth == 0
    refute authority.budget.id == TwoServices.entered(first_id).budget.id

    TwoServices.release!(call)
    assert_receive {:second, {:ok, second}}, 30_000
    assert second.status == :completed

    # The kill of the first reached nothing: the runner completed the second
    # clean, and went back to the pool.
    second_attempt = attempt_of(ctx, second_id)
    wait_until(fn -> second_attempt not in RuntimeService.status().attempts end, 10_000)
    assert %{runners: %{busy: 0, tainted: 0}} = RuntimeService.status()

    # The second's answer is its own call's alone.
    assert [%{"ok" => _called}] = second.output
  end

  defp runner_of(ctx, id),
    do: Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id).claimed_by

  # The attempt of `id`, as the runtime names it.
  defp attempt_of(ctx, id) do
    attempt = Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id).attempt
    Prima.Instance.Wire.encode(ctx.instance, attempt)
  end
end
