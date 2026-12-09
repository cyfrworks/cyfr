# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.DispatchTest do
  @moduledoc """
  A run a turn of Aqua's starts is admitted with no parent execution: a
  root, classed `:root` and keyed by its athanor (`Opus.Dispatch`), so
  every run of a turn counts against its athanor's cap. Under its key's
  unreaped penalty it is refused `key_unreaped`; at its key's cap it is
  refused `key_cap` at once, as a launched app is; and while its key is
  under its cap and the slots are full, it waits for a slot, bounded by
  its timeout.

  Each run here is refused before it is started, so the worker service
  answers its status alone.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Cyfr.Test.ScriptedWorkerListener
  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.Slots

  @service "wrk_dispatch_test"
  @node "r:local.dispatch-turn"
  @ref "r:local.dispatch-turn:0.1.0"
  @slots Opus.Slots
  @call %{"function" => "api#run", "args" => %{}}

  # A worker service that answers its status and starts nothing.
  defmodule Idle do
    @moduledoc false
    @behaviour Prima.WorkerAPI

    @impl true
    def start(_token, _input, _sealed_keys), do: {:error, :malformed}

    @impl true
    def kill(_execution_id), do: :ok

    @impl true
    def status,
      do:
        {:ok,
         %{
           service: "wrk_dispatch_test",
           boot: "boot_dispatch_test",
           runners: %{fresh: 0, idle: 0, busy: 0, tainted: 0},
           attempts: [],
           memory_bytes: 402_653_184,
           refusal: nil
         }}
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    run_dir = Path.join(System.tmp_dir!(), "dispatch_turn_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, run_dir})
    ctx = Sanctum.TestContext.local(:prism)
    Sanctum.TestContext.ready!(ctx.athanor_id)
    key = Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)

    # The penalty box outlives the test's own processes: what a test fills
    # for its key, it empties.
    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(@slots, key)
      File.rm_rf!(run_dir)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()
    Prima.Test.Slots.clear_unreaped(@slots, key)

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "dispatch-turn", version: "0.1.0", description: "A turn's run"},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    listener = start_supervised!({ScriptedWorkerListener, worker: Idle, service: @service})

    Prima.Test.Env.put_app_env(:cyfr, :locus_runtime_workers, [
      ScriptedWorkerListener.endpoint(listener, @service)
    ])

    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(Sanctum.Context.actor(ctx), thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "@aqua go"},
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    {:ok, ctx: ctx, key: key, turn: turn}
  end

  test "under its athanor's unreaped penalty it is refused key_unreaped", %{
    ctx: ctx,
    key: key,
    turn: turn
  } do
    threshold = Slots.unreaped_threshold(Slots.status(@slots).key_max)
    for n <- 1..threshold, do: Slots.note_unreaped(@slots, key, "exec_unreaped_#{n}")

    {answer, id} = run(ctx, turn_id: turn.id)

    assert {:error, _refused} = answer
    assert_refused(id, turn, Slots.refusal(:key_unreaped))
  end

  test "at its athanor's cap it is refused key_cap at once, as a launched app is", %{
    ctx: ctx,
    key: key,
    turn: turn
  } do
    holders = for _ <- 1..Slots.status(@slots).key_max, do: hold!(key)

    started = System.monotonic_time(:millisecond)
    {answer, id} = run(ctx, turn_id: turn.id)
    waited = System.monotonic_time(:millisecond) - started

    assert {:error, _refused} = answer
    assert_refused(id, turn, Slots.refusal(:key_cap))
    # The run's slot wait is its timeout, two seconds: a refusal well
    # inside it did not queue.
    assert waited < 2_000

    # A root naming no turn, a launched app's shape, is refused the same.
    {launched, launched_id} = run(ctx, [])
    assert {:error, _refused} = launched

    assert %{status: "failed", error_message: said, turn_id: nil} =
             Arca.Repo.get!(Arca.Schemas.Execution, launched_id)

    assert said == Slots.refusal(:key_cap)

    Enum.each(holders, &send(&1, :release))
  end

  test "under its cap with every slot taken it waits for one, bounded by its timeout", %{
    ctx: ctx,
    turn: turn
  } do
    fill_slots!()
    waiter = Task.async(fn -> run(ctx, turn_id: turn.id) end)

    # It waits: queued as a root, not refused.
    wait_until(
      fn -> Slots.status(@slots).queued_by_class.root == 1 end,
      5_000,
      "the turn's run queued for a root slot"
    )

    # No slot frees within its timeout: it leaves the queue refused.
    {answer, id} = Task.await(waiter, 10_000)
    assert {:error, _refused} = answer
    assert_refused(id, turn, Slots.refusal(:timeout))
    assert Slots.status(@slots).queued_by_class.root == 0
    stop_supervised!(:filler)
  end

  # A run of `@ref` with no parent, as Aqua roots a turn's run: `opts`
  # names its turn, or none for a launched app's shape. Answers the run's
  # answer and its id.
  defp run(ctx, opts) do
    id = Prima.UUID7.execution_id()

    answer =
      Opus.Dispatch.run(ctx, @ref, @call, [authority: authority(), execution_id: id] ++ opts)

    {answer, id}
  end

  # The run's row: a root naming its turn, failed with the slot's refusal.
  defp assert_refused(id, turn, sentence) do
    assert %{status: "failed", error_message: said, turn_id: turn_id, parent_execution_id: nil} =
             Arca.Repo.get!(Arca.Schemas.Execution, id)

    assert {said, turn_id} == {sentence, turn.id}
  end

  # A root authority for the node, its run's timeout two seconds.
  defp authority do
    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @node => %{
            "limits" => %{
              "timeout" => "2s",
              "max_memory_bytes" => 67_108_864,
              "max_request_size" => 1_048_576,
              "max_response_size" => 5_242_880,
              "rate_limit" => %{"requests" => 100, "window" => "1m"},
              "max_concurrent_tasks" => 1
            },
            "edges" => %{"@ingress" => %{}}
          }
        }
      })

    {:ok, authority} =
      Authority.root(
        %{
          profile_id: "prof-dispatch-turn",
          consent_id: "consent-dispatch-turn",
          source_ref: @node,
          kind: :owner,
          invoke_mode: :open_inert,
          activation: %{@node => "sha256:act-dispatch-turn"}
        },
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    authority
  end

  # A process holding one `:root` slot for `key` until told to release,
  # linked so a failing test takes it down.
  defp hold!(key) do
    test = self()

    pid =
      spawn_link(fn ->
        {:ok, ref} = Slots.acquire(@slots, key, :root, wait_ms: 0)
        send(test, {:holding, self()})

        receive do
          :release -> Slots.release(@slots, ref)
        end
      end)

    assert_receive {:holding, ^pid}, 5_000
    pid
  end

  # Every free execution slot, held by one process the test's supervisor
  # stops before any on_exit callback runs.
  defp fill_slots! do
    free = Slots.status(@slots).available

    start_supervised!(
      Supervisor.child_spec(
        {Agent,
         fn ->
           for _ <- 1..free//1 do
             {:ok, ref} = Slots.acquire(@slots, nil, :child, wait_ms: 0)
             ref
           end
         end},
        id: :filler
      )
    )
  end
end
