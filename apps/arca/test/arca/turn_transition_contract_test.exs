# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.TurnTransitionContractTest do
  @moduledoc """
  Every turn transition here is decided by the stored rows, never by the
  map the caller holds: for each, the move the rows do not allow is refused
  and writes nothing, and the one they allow is admitted. The rows are
  read after the turn row is taken, so a caller's stale view decides
  nothing, and of two writers racing on one fence exactly one lands.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ExecutionAttempts
  alias Arca.Schemas.{Execution, ExecutionAttempt, Turn, TurnStep}
  alias Arca.TurnStorage

  @standing %{grant: :stored, verify: &Arca.Test.Actor.admits/1}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    # A case racing on connections of its own writes nothing in the
    # sandbox: a sandbox write holds the one write lock until the case
    # ends, and every racer would wait behind it.
    if tags[:own_connections] do
      :ok
    else
      Arca.Test.Actor.athanor!()
      actor = Arca.Test.Actor.local()
      {:ok, thread} = Arca.Test.Days.thread(actor)
      {:ok, actor: actor, thread: thread}
    end
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp accept!(actor, thread) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "@aqua go"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end

  defp root!(actor, turn_id, attrs \\ %{}) do
    budget_id = "bgt_#{System.unique_integer([:positive])}"

    {:ok, %{execution: execution, attempt: attempt}} =
      Arca.Execution.admit(
        Arca.Test.Actor.instance(),
        Map.merge(
          %{
            id: "exec_contract_#{System.unique_integer([:positive])}",
            reference: "agent:local.aqua",
            user_id: actor.user_id,
            athanor_id: actor.athanor_id,
            kind: "turn",
            turn_id: turn_id,
            profile_id: "prof_root",
            origin: :interactive
          },
          attrs
        ),
        reservation: %{budget_id: budget_id, cap: 4},
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1
      )

    %{execution: execution, attempt: attempt, budget_id: budget_id}
  end

  defp start_attrs(turn, root, extra \\ %{}) do
    Map.merge(
      %{
        root_execution_id: root.execution.id,
        attempt: root.attempt.attempt,
        budget_id: root.budget_id,
        profile_id: "prof_root",
        recovery_limit: 3,
        fence: turn.fence
      },
      extra
    )
  end

  defp started!(actor, thread) do
    turn = accept!(actor, thread)
    root = root!(actor, turn.id)
    {:ok, started} = TurnStorage.start(actor, turn.id, start_attrs(turn, root))
    {started, root}
  end

  defp model_step!(actor, turn) do
    {:ok, step} = TurnStorage.put_step(actor, turn.id, %{kind: "model", fence: turn.fence})
    step
  end

  defp call_step!(actor, turn, call \\ %{}) do
    model = model_step!(actor, turn)
    {id, call} = Map.pop(call, :tool_call_id, "c1")

    {:ok, %{asks: [%{step: step}]}} =
      respond(actor, turn, model.id, [Map.merge(ask(turn, model, id, "write"), call)])

    step
  end

  # A call to `files` as the step proposed for it, with its `tool_call` row.
  defp ask(turn, model, id, action) do
    %{
      kind: "tool",
      tool: "files",
      action: action,
      idempotency_key: "call:#{turn.id}:#{model.id}:#{id}",
      call: %{
        kind: "tool_call",
        content: "files.#{action}",
        payload: %{
          "tool_call_id" => id,
          "name" => "files.#{action}",
          "tool" => "files",
          "action" => action,
          "step_id" => model.id
        }
      }
    }
  end

  # A model's response of `asks`, which answers the step `step_id`.
  defp respond(actor, turn, step_id, asks),
    do:
      TurnStorage.commit_events(
        actor,
        %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}},
        %{events: Enum.map(asks, &{:ask, &1}), position: {:step, step_id}}
      )

  # The turn paused around a launch it handed to a person.
  defp launch_paused!(actor, turn) do
    launch = call_step!(actor, turn, %{tool_call_id: "l1", kind: "launch"})

    {:ok, paused} =
      TurnStorage.pause(actor, turn.id, %{
        fence: turn.fence,
        reason: "launch",
        launch_step_id: launch.id
      })

    paused
  end

  defp row(id), do: Arca.Repo.get!(Turn, id)
  defp execution(id), do: Arca.Repo.get!(Execution, id)
  defp step_row(id), do: Arca.Repo.get!(TurnStep, id)

  defp set_turn!(id, sets),
    do: {1, _} = Arca.Repo.update_all(from(t in Turn, where: t.id == ^id), set: sets)

  # ---------------------------------------------------------------------------
  # start
  # ---------------------------------------------------------------------------

  describe "start binds only the turn's own root, attempt and reservation" do
    test "another turn's root, a root that is not running and a foreign attempt are refused",
         %{actor: actor, thread: thread} do
      turn = accept!(actor, thread)
      other = root!(actor, "trn_someone_else")

      assert {:error, :illegal_transition} =
               TurnStorage.start(actor, turn.id, start_attrs(turn, other))

      root = root!(actor, turn.id)

      assert {:error, :illegal_transition} =
               TurnStorage.start(
                 actor,
                 turn.id,
                 start_attrs(turn, root, %{attempt: other.attempt.attempt})
               )

      assert {:error, :illegal_transition} =
               TurnStorage.start(actor, turn.id, start_attrs(turn, root, %{budget_id: "bgt_x"}))

      assert {:error, :illegal_transition} =
               TurnStorage.start(
                 actor,
                 turn.id,
                 start_attrs(turn, root, %{profile_id: "prof_other"})
               )

      {1, _} =
        Arca.Repo.update_all(from(e in Execution, where: e.id == ^root.execution.id),
          set: [status: "completed"]
        )

      assert {:error, :illegal_transition} =
               TurnStorage.start(actor, turn.id, start_attrs(turn, root))

      assert %{status: "accepted", root_execution_id: nil, recovery_limit: nil} = row(turn.id)
    end

    test "the root's rows fill what the caller left out, and the limit is required and positive",
         %{actor: actor, thread: thread} do
      turn = accept!(actor, thread)
      root = root!(actor, turn.id)

      for limit <- [nil, 0, -1, "3"] do
        assert {:error, :illegal_transition} =
                 TurnStorage.start(
                   actor,
                   turn.id,
                   start_attrs(turn, root, %{recovery_limit: limit})
                 )
      end

      assert {:ok, started} =
               TurnStorage.start(actor, turn.id, %{
                 root_execution_id: root.execution.id,
                 recovery_limit: 2,
                 fence: turn.fence
               })

      assert started.attempt == root.attempt.attempt
      assert started.budget_id == root.budget_id
      assert started.profile_id == "prof_root"
      assert started.recovery_limit == 2
    end

    test "a rootless turn names no attempt and no budget", %{actor: actor, thread: thread} do
      turn = accept!(actor, thread)

      assert {:error, :illegal_transition} =
               TurnStorage.start(actor, turn.id, %{
                 attempt: "att_x",
                 recovery_limit: 3,
                 fence: turn.fence
               })

      assert {:ok, %{status: "running", attempt: nil}} =
               TurnStorage.start(actor, turn.id, %{
                 recovery_limit: 3,
                 fence: turn.fence
               })
    end
  end

  # ---------------------------------------------------------------------------
  # The root's grant and the lease
  # ---------------------------------------------------------------------------

  describe "a turn's brain is pinned with its start, once" do
    # The release and the brain's own grant are written in the start's own
    # write, all three or none, and no later start writes another: the row
    # is the turn's one source of it.
    test "the start writes the brain's pin, and no second start replaces it",
         %{actor: actor, thread: thread} do
      turn = accept!(actor, thread)
      root = root!(actor, turn.id)

      assert {:error, :illegal_transition} =
               TurnStorage.start(
                 actor,
                 turn.id,
                 start_attrs(turn, root, %{
                   brain_ref: "r:local.openai:2.0.0",
                   brain_profile_id: "prof_brain"
                 })
               )

      pin = %{
        brain_ref: "r:local.openai:2.0.0",
        brain_profile_id: "prof_brain",
        brain_consent_id: "con_one"
      }

      {:ok, started} = TurnStorage.start(actor, turn.id, start_attrs(turn, root, pin))
      assert Map.take(started, Map.keys(pin)) == pin

      other = %{pin | brain_consent_id: "con_two"}

      assert {:error, :not_accepted} =
               TurnStorage.start(actor, turn.id, start_attrs(turn, root, other))

      assert {:ok, %{brain_consent_id: "con_one"}} = TurnStorage.get(actor, turn.id)
    end
  end

  describe "the root's grant is required where the write must stand" do
    test "a resume, a completion, a takeover and a set-down without a check are refused",
         %{actor: actor, thread: thread} do
      {turn, _root} = started!(actor, thread)
      paused = launch_paused!(actor, turn)

      assert {:error, :missing_grant} = TurnStorage.resume(actor, turn.id, %{fence: paused.fence})

      assert {:error, :missing_grant} =
               TurnStorage.resume(actor, turn.id, %{fence: paused.fence, grant: :stored})

      assert {:error, :missing_grant} =
               TurnStorage.finish(actor, turn.id, "completed", %{fence: paused.fence})

      assert {:error, :missing_grant} =
               TurnStorage.takeover(actor, turn.id, %{fence: paused.fence})

      {:ok, running} =
        TurnStorage.resume(actor, turn.id, Map.put(@standing, :fence, paused.fence))

      assert {:error, :missing_grant} =
               TurnStorage.pause_recovered(actor, turn.id, %{fence: running.fence, content: "x"})

      assert %{status: "running", recovery_attempts: 0} = row(turn.id)
    end

    test "a completion of a rootless turn still names its check; a cancel does not",
         %{actor: actor, thread: thread} do
      turn = accept!(actor, thread)

      assert {:error, :missing_grant} =
               TurnStorage.finish(actor, turn.id, "completed", %{fence: turn.fence})

      assert {:ok, %{status: "cancelled"}} =
               TurnStorage.finish(actor, turn.id, "cancelled", %{fence: turn.fence})
    end

    test "the check's refusal writes nothing, and it runs after the turn row is read again",
         %{actor: actor, thread: thread} do
      {turn, _root} = started!(actor, thread)
      paused = launch_paused!(actor, turn)
      test = self()

      refuse = fn grant ->
        send(test, {:asked, grant, Arca.Repo.get!(Turn, turn.id).fence})
        {:error, :not_standing}
      end

      assert {:error, :not_standing} =
               TurnStorage.resume(actor, turn.id, %{
                 fence: paused.fence,
                 grant: :stored,
                 verify: refuse
               })

      assert_received {:asked, %Prima.ExecutionGrant{}, fence}
      assert fence == paused.fence
      assert %{status: "paused"} = row(turn.id)
    end

    test "a lease the caller names is not the one written: the database's clock is",
         %{actor: actor, thread: thread} do
      {turn, root} = started!(actor, thread)
      paused = launch_paused!(actor, turn)
      stale = DateTime.add(DateTime.utc_now(), -3_600, :second)

      assert {:ok, _} =
               TurnStorage.resume(
                 actor,
                 turn.id,
                 Map.merge(@standing, %{fence: paused.fence, lease_until: stale})
               )

      lease = ExecutionAttempts.get(actor, root.attempt.attempt).lease_until
      assert DateTime.compare(lease, DateTime.utc_now()) == :gt
    end
  end

  # ---------------------------------------------------------------------------
  # takeover: the stored limit
  # ---------------------------------------------------------------------------

  describe "the recovery limit is the turn's stored one" do
    test "a caller's limit never widens a started turn's", %{actor: actor, thread: thread} do
      {turn, _root} = started!(actor, thread)
      set_turn!(turn.id, recovery_limit: 1)

      assert {:ok, taken} =
               TurnStorage.takeover(
                 actor,
                 turn.id,
                 Map.merge(@standing, %{fence: turn.fence, recovery_limit: 100})
               )

      assert taken.recovery_limit == 1
      assert taken.recovery_attempts == 1

      assert {:error, :recovery_exhausted} =
               TurnStorage.takeover(
                 actor,
                 turn.id,
                 Map.merge(@standing, %{fence: taken.fence, recovery_limit: 100})
               )

      assert %{recovery_attempts: 1, recovery_limit: 1} = row(turn.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Adoption: a failed root is taken up only after a lapse
  # ---------------------------------------------------------------------------

  describe "a failed root is revived only by a lapse" do
    test "a root its owner closed failed is not adopted", %{actor: actor, thread: thread} do
      {turn, root} = started!(actor, thread)

      {:ok, _} =
        Arca.Execution.record_end(
          actor,
          root.execution.id,
          "failed",
          %{completed_at: DateTime.utc_now(), duration_ms: 1},
          root.attempt.attempt,
          Arca.Test.Actor.stored()
        )

      assert {:error, {:execution_not_in, ["running", "paused", "failed"]}} =
               TurnStorage.takeover(actor, turn.id, Map.put(@standing, :fence, turn.fence))

      assert {:error, {:execution_not_in, _}} =
               TurnStorage.pause_recovered(
                 actor,
                 turn.id,
                 Map.merge(@standing, %{fence: turn.fence, content: "x"})
               )

      assert execution(root.execution.id).status == "failed"
      assert %{recovery_attempts: 0, status: "running"} = row(turn.id)
    end

    test "a root a lapse failed is adopted, running again under a successor",
         %{actor: actor, thread: thread} do
      {turn, root} = started!(actor, thread)
      lease = ExecutionAttempts.get(actor, root.attempt.attempt).lease_until

      assert {1, _, _, []} =
               Arca.Execution.mark_failed_if_running(
                 Arca.Test.Actor.instance(),
                 root.execution.id,
                 %{completed_at: DateTime.utc_now(), duration_ms: 1, error_message: "lapsed"},
                 Keyword.merge(Arca.Test.Actor.stored(),
                   attempt: root.attempt.attempt,
                   lease_until: lease
                 )
               )

      assert %{state: "lapsed"} = ExecutionAttempts.get(actor, root.attempt.attempt)

      assert {:ok, taken} =
               TurnStorage.takeover(actor, turn.id, Map.put(@standing, :fence, turn.fence))

      assert taken.attempt != root.attempt.attempt
      assert execution(root.execution.id).status == "running"
    end

    test "a successor is never opened on an ended execution", %{actor: actor, thread: thread} do
      {_turn, root} = started!(actor, thread)

      {1, _} =
        Arca.Repo.update_all(from(e in Execution, where: e.id == ^root.execution.id),
          set: [status: "completed"]
        )

      assert {:error, {:execution_not_in, ["running", "paused", "failed"]}} =
               Arca.Repo.transaction(fn ->
                 ExecutionAttempts.takeover!(actor, root.execution.id,
                   boot_id: Arca.Test.SuiteBoot.activation(),
                   lease_until: ExecutionAttempts.lease_until(Arca.Test.Actor.instance()),
                   grant: Arca.ExecutionStanding.stored(actor, root.attempt.attempt)
                 )
               end)

      assert Arca.Repo.all(
               from(a in ExecutionAttempt,
                 where: a.execution_id == ^root.execution.id,
                 select: a.attempt
               )
             ) == [root.attempt.attempt]
    end
  end

  # ---------------------------------------------------------------------------
  # pause
  # ---------------------------------------------------------------------------

  describe "a pause names a runner's reason and its own launch step" do
    test "an unknown reason, no reason, a launch without its step and a step that is not a launch are refused",
         %{actor: actor, thread: thread} do
      {turn, _root} = started!(actor, thread)
      tool = call_step!(actor, turn)

      assert {:error, :illegal_transition} =
               TurnStorage.pause(actor, turn.id, %{fence: turn.fence, reason: "suspended"})

      assert {:error, :illegal_transition} =
               TurnStorage.pause(actor, turn.id, %{fence: turn.fence, reason: "launch"})

      assert {:error, :illegal_transition} =
               TurnStorage.pause(actor, turn.id, %{
                 fence: turn.fence,
                 reason: "launch",
                 launch_step_id: tool.id
               })

      assert {:error, :illegal_transition} =
               TurnStorage.pause(actor, turn.id, %{fence: turn.fence})

      launch = call_step!(actor, turn, %{tool_call_id: "l1", kind: "launch"})

      assert {:ok, %{status: "paused", paused_reason: "launch", launch_step_id: launch_id}} =
               TurnStorage.pause(actor, turn.id, %{
                 fence: turn.fence,
                 reason: "launch",
                 launch_step_id: launch.id
               })

      assert launch_id == launch.id
    end

    test "a root attempt that is not the running owner refuses the pause",
         %{actor: actor, thread: thread} do
      {turn, root} = started!(actor, thread)
      launch = call_step!(actor, turn, %{tool_call_id: "l1", kind: "launch"})

      {1, _} =
        Arca.Repo.update_all(
          from(a in ExecutionAttempt, where: a.attempt == ^root.attempt.attempt),
          set: [state: "paused"]
        )

      assert {:error, :attempt_not_owner} =
               TurnStorage.pause(actor, turn.id, %{
                 fence: turn.fence,
                 reason: "launch",
                 launch_step_id: launch.id
               })

      assert %{status: "running"} = row(turn.id)
      assert execution(root.execution.id).status == "running"
    end
  end

  # ---------------------------------------------------------------------------
  # Steps
  # ---------------------------------------------------------------------------

  describe "steps are recorded, answered and replayed by the rows" do
    test "a step is recorded proposed or dispatched on a running turn only",
         %{actor: actor, thread: thread} do
      accepted = accept!(actor, thread)

      assert {:error, :illegal_transition} =
               TurnStorage.put_step(actor, accepted.id, %{kind: "model", fence: accepted.fence})

      {turn, _root} = started!(actor, thread)

      assert {:error, :illegal_transition} =
               TurnStorage.put_step(actor, turn.id, %{
                 kind: "model",
                 dispatch_state: "closed",
                 fence: turn.fence
               })

      assert {:ok, %{dispatch_state: "dispatched"}} =
               TurnStorage.put_step(actor, turn.id, %{
                 kind: "model",
                 dispatch_state: "dispatched",
                 fence: turn.fence
               })
    end

    test "a turn paused around a launch records no step until it runs again",
         %{actor: actor, thread: thread} do
      {turn, _root} = started!(actor, thread)
      launch = call_step!(actor, turn, %{tool_call_id: "l1", kind: "launch"})

      assert {:ok, %{status: "paused"}} =
               TurnStorage.pause(actor, turn.id, %{
                 fence: turn.fence,
                 reason: "launch",
                 launch_step_id: launch.id
               })

      steps = Arca.Repo.aggregate(from(s in TurnStep, where: s.turn_id == ^turn.id), :count)

      for state <- ["proposed", "dispatched"] do
        assert {:error, :illegal_transition} =
                 TurnStorage.put_step(actor, turn.id, %{
                   kind: "tool",
                   tool: "files",
                   action: "read",
                   tool_call_id: "page-#{state}",
                   dispatch_state: state,
                   fence: turn.fence
                 })
      end

      assert Arca.Repo.aggregate(from(s in TurnStep, where: s.turn_id == ^turn.id), :count) ==
               steps

      assert %{status: "paused", paused_reason: "launch"} = row(turn.id)
    end

    test "a response answers this turn's model step, with a recovery of the vocabulary",
         %{actor: actor, thread: thread} do
      {turn, _root} = started!(actor, thread)
      model = model_step!(actor, turn)
      tool = call_step!(actor, turn)

      call = ask(turn, model, "c9", "read")

      assert {:error, :step_not_found} = respond(actor, turn, tool.id, [call])

      assert {:error, :illegal_transition} =
               respond(actor, turn, model.id, [Map.put(call, :recovery, "always")])

      assert %{dispatch_state: "proposed"} = step_row(model.id)

      assert {:ok, %{asks: [%{step: %{recovery: "replay_safe"}}]}} =
               respond(actor, turn, model.id, [Map.put(call, :recovery, "replay_safe")])
    end

    test "a step is opened again only when it was dispatched and its row calls a replay",
         %{actor: actor, thread: thread} do
      {turn, _root} = started!(actor, thread)
      unsafe = call_step!(actor, turn)
      safe = call_step!(actor, turn, %{tool_call_id: "c2", recovery: "replay_safe"})
      next = %{fence: turn.fence, child_execution_id: Prima.UUID7.execution_id()}

      assert {:error, :not_dispatched} = TurnStorage.next_generation(actor, safe.id, next)

      {:ok, _} = TurnStorage.dispatch_step(actor, unsafe.id, %{fence: turn.fence})
      {:ok, _} = TurnStorage.dispatch_step(actor, safe.id, %{fence: turn.fence})

      assert {:error, :illegal_transition} = TurnStorage.next_generation(actor, unsafe.id, next)
      assert %{dispatch_state: "dispatched", generation: 0} = step_row(unsafe.id)

      assert {:ok, %{dispatch_state: "proposed", generation: 1}} =
               TurnStorage.next_generation(actor, safe.id, next)
    end
  end

  # ---------------------------------------------------------------------------
  # A turn that is over
  # ---------------------------------------------------------------------------

  describe "a turn that is over takes no row or bookkeeping" do
    test "each write is refused :not_open under the fence that still matches",
         %{actor: actor, thread: thread} do
      {turn, _root} = started!(actor, thread)
      step = call_step!(actor, turn)

      {:ok, over} =
        TurnStorage.finish(actor, turn.id, "cancelled", Map.put(@standing, :fence, turn.fence))

      held = %{fence: over.fence}

      assert {:error, :not_open} =
               TurnStorage.append_turn_row(
                 actor,
                 turn.id,
                 Map.merge(held, %{
                   author: "system",
                   sent_by: "aqua",
                   kind: "text",
                   content: "late"
                 })
               )

      assert {:error, :not_open} = TurnStorage.drain_steer(actor, turn.id, held)

      assert {:error, :not_open} =
               TurnStorage.update_step(actor, step.id, Map.put(held, :error, "late"))
    end
  end

  # ---------------------------------------------------------------------------
  # Executions
  # ---------------------------------------------------------------------------

  describe "a turn's root ends with its duration" do
    test "each end writes the time from the root's admission, as any run's end does",
         %{actor: actor, thread: thread} do
      for status <- ["completed", "failed", "cancelled"] do
        {turn, root} = started!(actor, thread)
        admitted = DateTime.add(DateTime.utc_now(), -19, :second)

        {1, _} =
          Arca.Repo.update_all(from(e in Execution, where: e.id == ^root.execution.id),
            set: [started_at: admitted]
          )

        {:ok, _} =
          TurnStorage.finish(
            actor,
            turn.id,
            status,
            Map.put(@standing, :fence, turn.fence)
          )

        ended = execution(root.execution.id)
        assert ended.status == status
        assert ended.duration_ms == DateTime.diff(ended.completed_at, admitted, :millisecond)
        assert ended.duration_ms >= 19_000
      end
    end
  end

  describe "an execution ends on the attempt that owns it, with an outcome its status allows" do
    test "a row with an attempt is not ended on none, and an outcome off its status is refused",
         %{actor: actor, thread: thread} do
      {_turn, root} = started!(actor, thread)
      now = DateTime.utc_now()
      ended = %{completed_at: now, duration_ms: 1}
      id = root.execution.id
      attempt = root.attempt.attempt

      assert {:error, :attempt_not_owner} =
               Arca.Execution.record_end(
                 actor,
                 id,
                 "failed",
                 ended,
                 nil,
                 Arca.Test.Actor.stored()
               )

      for {status, outcome} <- [
            {"failed", "ok"},
            {"completed", "uncertain"},
            {"cancelled", "error"}
          ] do
        assert {:error, :illegal_transition} =
                 Arca.Execution.record_end(
                   actor,
                   id,
                   status,
                   Map.put(ended, :outcome, outcome),
                   attempt,
                   Arca.Test.Actor.stored()
                 )
      end

      assert execution(id).status == "running"

      assert {:ok, %{status: "failed"}} =
               Arca.Execution.record_end(
                 actor,
                 id,
                 "failed",
                 Map.merge(ended, %{outcome: "uncertain", event: %{"status" => "completed"}}),
                 attempt,
                 Arca.Test.Actor.stored()
               )

      assert %{state: "failed", outcome: "uncertain"} = ExecutionAttempts.get(actor, attempt)
      [event] = events(id, "execution.failed")
      assert event.data =~ ~s("status":"failed")
    end

    test "a failure's event is named by how its attempt was retired, never by the caller",
         %{actor: actor, thread: thread} do
      {_turn, a} = started!(actor, thread)
      {:ok, other_thread} = Arca.Test.Days.thread(actor)
      {_turn, b} = started!(actor, other_thread)
      fail = %{completed_at: DateTime.utc_now(), duration_ms: 1, error_message: "gone"}
      lease = ExecutionAttempts.get(actor, a.attempt.attempt).lease_until

      assert {1, _, _, []} =
               Arca.Execution.mark_failed_if_running(
                 Arca.Test.Actor.instance(),
                 a.execution.id,
                 fail,
                 Arca.Test.Actor.stored() ++
                   [attempt: a.attempt.attempt, lease_until: lease, event: "execution.completed"]
               )

      assert {1, _, _, []} =
               Arca.Execution.mark_failed_if_running(
                 Arca.Test.Actor.instance(),
                 b.execution.id,
                 fail,
                 Arca.Test.Actor.stored() ++
                   [attempt: b.attempt.attempt, event: "execution.completed"]
               )

      assert [_] = events(a.execution.id, "execution.lapsed")
      assert [_] = events(b.execution.id, "execution.failed")
      assert [] = events(a.execution.id, "execution.completed")
      assert [] = events(b.execution.id, "execution.completed")
    end

    test "a row with no attempt ends only with an outcome its status allows", %{actor: actor} do
      {:ok, row} =
        Arca.Test.Writers.record_start(%{
          id: "exec_writer_#{System.unique_integer([:positive])}",
          reference: "r:local.test:1.0.0",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          function: "api#run",
          started_at: DateTime.utc_now(),
          status: "running"
        })

      done = %{completed_at: DateTime.utc_now(), duration_ms: 1}
      opts = [grant: Arca.Test.Actor.grant(actor.athanor_id), verify: &Arca.Test.Actor.admits/1]

      assert {:error, :illegal_transition} =
               Arca.Execution.record_end(
                 actor,
                 row.id,
                 "completed",
                 Map.put(done, :outcome, "error"),
                 nil,
                 opts
               )

      assert execution(row.id).status == "running"

      assert {:ok, %{status: "completed"}} =
               Arca.Execution.record_end(actor, row.id, "completed", done, nil, opts)
    end
  end

  describe "admission holds the barriers the row's own columns call for" do
    test "a child that declares no parent attempt is held against the parent's current one",
         %{actor: actor, thread: thread} do
      {_turn, root} = started!(actor, thread)

      child = fn ->
        Arca.Execution.admit(
          Arca.Test.Actor.instance(),
          %{
            id: "exec_child_#{System.unique_integer([:positive])}",
            reference: "r:local.test:1.0.0",
            user_id: actor.user_id,
            athanor_id: actor.athanor_id,
            function: "api#run",
            parent_execution_id: root.execution.id,
            root_execution_id: root.execution.id
          },
          grant: Arca.ExecutionStanding.stored(actor, root.attempt.attempt),
          verify: &Arca.Test.Actor.admits/1
        )
      end

      assert {:ok, _} = child.()

      {1, _} =
        Arca.Repo.update_all(
          from(a in ExecutionAttempt, where: a.attempt == ^root.attempt.attempt),
          set: [state: "paused"]
        )

      assert {:error, :parent_ended} = child.()
    end

    test "a scheduled root is admitted only against its occurrence", %{actor: actor} do
      assert {:error, :occurrence_not_claimed} =
               Arca.Execution.admit(
                 Arca.Test.Actor.instance(),
                 %{
                   id: "exec_sched_#{System.unique_integer([:positive])}",
                   reference: "r:local.test:1.0.0",
                   user_id: actor.user_id,
                   athanor_id: actor.athanor_id,
                   function: "api#run",
                   schedule_id: "sched_x",
                   origin: :schedule
                 },
                 Arca.Test.Actor.standing()
               )
    end
  end

  # ---------------------------------------------------------------------------
  # The rereads under the lock
  # ---------------------------------------------------------------------------

  describe "a transition reads its rows under the turn's lock" do
    # The two transitions race on connections of their own, outside the
    # sandbox: on the test's one shared connection each transaction holds
    # the connection whole, so the two would run one after the other and
    # the lock would decide nothing. The rows are committed, in an athanor
    # of this case's own, and erased when it ends.
    @tag :own_connections
    test "of two takeovers racing on one fence, one lands and one recovery is spent" do
      actor = unboxed_athanor!()
      {turn, _root} = unboxed(fn -> started!(actor, elem(Arca.Test.Days.thread(actor), 1)) end)
      attrs = Map.put(@standing, :fence, turn.fence)

      results =
        1..2
        |> Enum.map(fn _ ->
          Task.async(fn -> unboxed(fn -> TurnStorage.takeover(actor, turn.id, attrs) end) end)
        end)
        |> Enum.map(&Task.await(&1, 25_000))

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1, inspect(results)
      assert Enum.count(results, &match?({:error, _}, &1)) == 1, inspect(results)

      assert %{recovery_attempts: 1} = unboxed(fn -> row(turn.id) end)
    end
  end

  # The suite's pool, bound for `fun`'s length: the case's tasks are
  # entered into no CYFR.
  defp unboxed(fun) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Ecto.Adapters.SQL.Sandbox.unboxed_run(pool, fun) end)
  end

  # An athanor no other case names, committed, whose rows go with it when
  # the case ends.
  defp unboxed_athanor! do
    athanor_id = "ath_race_#{System.unique_integer([:positive])}"
    actor = Arca.Test.Actor.local(athanor_id: athanor_id)

    on_exit(fn ->
      unboxed(fn ->
        {:ok, _} = Arca.Test.TenantTables.delete_all_for(actor)
        Arca.Repo.delete_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor_id))
      end)
    end)

    unboxed(fn -> Arca.Test.Actor.ensure_athanor_row(athanor_id) end)
    actor
  end

  defp events(execution_id, type) do
    Arca.Repo.all(
      from(e in Arca.Schemas.ExecutionEvent,
        where: e.execution_id == ^execution_id and e.type == ^type
      )
    )
  end
end
