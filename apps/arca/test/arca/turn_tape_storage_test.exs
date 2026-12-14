# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.TurnTapeStorageTest do
  @moduledoc """
  The durable turn: acceptance is atomic with the work it opens; a step
  is proposed before its effect and closed with its result; a turn is no
  execution, carries its effect only under the athanor's standing it was
  admitted at, and ends the runs it started; the projection reads behind
  a consumption boundary that a queued turn never crosses.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ThreadStorage, as: Threads
  alias Arca.Schemas.Message
  alias Arca.TurnStorage

  import Ecto.Query, only: [from: 2]

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Arca.Test.Actor.athanor!()
    actor = Arca.Test.Actor.local()
    {:ok, thread} = Arca.Test.Days.thread(actor)
    {:ok, actor: actor, thread: thread}
  end

  # The turn's standing on its own stamp, under a check that admits: the
  # identity domain's decision is not this suite's.
  @standing %{grant: :stored, verify: &Arca.Test.Actor.admits/1}

  defp accept_turn!(actor, thread, text, opts \\ []) do
    {:ok, %{message: message, turn: turn}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{
          author: Keyword.get(opts, :author, actor.user_id),
          sent_by: "person",
          content: text,
          client_id: Keyword.get(opts, :client_id)
        },
        turn: %{
          agent: "aqua",
          requested_by: Keyword.get(opts, :author, actor.user_id),
          model: Keyword.get(opts, :model),
          options: %{"room" => nil},
          origin: :interactive
        }
      })

    %{message: message, turn: turn}
  end

  defp start!(actor, turn) do
    {:ok, started} =
      TurnStorage.start(actor, turn.id, %{
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1,
        agent_revision_digest: "sha256:rev",
        agent_capability_digest: "sha256:cap",
        recovery_limit: 3,
        fence: turn.fence
      })

    started
  end

  # `start!/2` for a turn queued behind `holder`, once `holder` is
  # cancelled and the thread free.
  defp start_after!(actor, turn, holder) do
    {:ok, _} =
      TurnStorage.finish(actor, holder.id, "cancelled", Map.put(@standing, :fence, holder.fence))

    start!(actor, turn)
  end

  # `start!/2` with the claim's own arguments in the caller's hands: the
  # consumed sequence it names, and nothing else changed.
  defp start_with(actor, turn, opts) do
    TurnStorage.start(
      actor,
      turn.id,
      Enum.into(opts, %{
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1,
        recovery_limit: 3,
        fence: turn.fence
      })
    )
  end

  defp reread(actor, thread) do
    {:ok, row} = Threads.get(actor, thread.id)
    row
  end

  # Another live opening holding the row, not this one: the row is the
  # case's own, so the case measures its own delta rather than whatever
  # the suite left in a shared table. The row is
  # the sandbox's and goes with it: a delete on another connection would
  # wait behind the owner's write lock until the owner stops.
  defp peer_member!(lease_ms \\ 60_000) do
    node = "h1-peer-#{System.unique_integer([:positive])}@test"
    owner = "#{node}#boot_#{System.unique_integer([:positive])}"

    {1, _} =
      Arca.Repo.insert_all(Arca.Schemas.Lease, [
        %{
          id: 1,
          node: node,
          owner: owner,
          generation: 1,
          fence: 1,
          lease_until: DateTime.add(DateTime.utc_now(), lease_ms, :millisecond),
          taken_at: DateTime.utc_now(),
          release: "0.0.0-test",
          inserted_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        }
      ])

    %{node: node, owner: owner}
  end

  # The row held, live, by the opening `owner`.
  defp holder!(owner) do
    now = DateTime.utc_now()

    {1, _} =
      Arca.Repo.insert_all(
        Arca.Schemas.Lease,
        [
          %{
            id: 1,
            node: "node-holder-#{System.unique_integer([:positive])}",
            owner: owner,
            generation: 1,
            fence: 1,
            lease_until: DateTime.add(now, 60, :second),
            taken_at: now,
            release: "0.0.0-test",
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict: :replace_all,
        conflict_target: :id
      )

    :ok
  end

  defp execution(id), do: Arca.Repo.get!(Arca.Schemas.Execution, id)

  # A run the turn starts for its step: a root admitted with the turn's id
  # and the step, as a hand's is (`Opus.run_root/5`), with its reservation.
  defp turn_run!(actor, turn, step) do
    {:ok, %{execution: run}} =
      Arca.Execution.admit(
        Arca.Test.Actor.instance(),
        %{
          id: step.child_execution_id,
          reference: "r:local.hand:1.0.0",
          function: "api#run",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          turn_id: turn.id,
          read_threads: [turn.thread_id],
          origin: :interactive
        },
        step: %{id: step.id, generation: step.generation},
        reservation: %{budget_id: "bgt_#{System.unique_integer([:positive])}", cap: 4},
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1
      )

    run
  end

  # A child of `parent`, under the stamp its attempt carries.
  defp child_run!(actor, parent) do
    {:ok, %{execution: child}} =
      Arca.Execution.admit(
        Arca.Test.Actor.instance(),
        %{
          id: Prima.UUID7.execution_id(),
          reference: "r:local.child:1.0.0",
          function: "api#run",
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          parent_execution_id: parent.id,
          root_execution_id: parent.root_execution_id
        },
        parent_attempt: parent.current_attempt,
        grant: Arca.ExecutionStanding.stored(actor, parent.current_attempt),
        verify: &Arca.Test.Actor.admits/1
      )

    child
  end

  defp respond!(actor, turn, calls) do
    {:ok, step} =
      TurnStorage.put_step(actor, turn.id, %{
        kind: "model",
        idempotency_key: "model:1",
        fence: turn.fence
      })

    asks =
      Enum.map(calls, fn {id, tool, action} ->
        {:ask,
         %{
           kind: "tool",
           tool: tool,
           action: action,
           recovery: "replay_safe",
           child_execution_id: "exec_child_" <> id,
           idempotency_key: "call:#{turn.id}:1:#{id}",
           call: %{
             kind: "tool_call",
             content: "#{tool}.#{action}",
             payload: %{
               "tool_call_id" => id,
               "name" => "#{tool}.#{action}",
               "tool" => tool,
               "action" => action,
               "arguments" => %{"path" => "a.txt"},
               "provider_data" => %{"thought_signature" => "sig-" <> id},
               "kind" => "read",
               "step_id" => step.id
             }
           }
         }}
      end)

    {:ok, recorded} =
      TurnStorage.commit_events(actor, scope(turn), %{
        events:
          [{:text, %{text: "On it."}}] ++
            asks ++
            [{:usage, usage(%{"input_tokens" => 10, "output_tokens" => 3})}, {:stop, "tool_call"}],
        position: {:step, step.id}
      })

    {step, recorded}
  end

  defp scope(turn),
    do: %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}}

  # What a model ran and its counts, as a usage event tells them.
  defp usage(counts),
    do: %{"models" => [%{"model" => "m", "counts" => counts}], "accounting" => "complete"}

  # The turn paused on a call whose outcome is unknown, waiting on its
  # person.
  defp uncertain_paused!(actor, turn) do
    {_model, %{asks: [%{step: call}]}} = respond!(actor, turn, [{"u1", "files", "write"}])
    {:ok, _} = TurnStorage.dispatch_step(actor, call.id, Map.put(@standing, :fence, turn.fence))

    {:ok, %{turn: paused}} =
      TurnStorage.pause_uncertain(
        actor,
        turn.id,
        Map.merge(@standing, %{fence: turn.fence, step_id: call.id, generation: 0})
      )

    paused
  end

  describe "acceptance" do
    test "room content is a row alone; an addressed message opens its turn atomically", %{
      actor: actor,
      thread: thread
    } do
      assert {:ok, %{message: post, turn: nil}} =
               TurnStorage.accept_message(actor, thread.id, %{
                 message: %{author: actor.user_id, sent_by: "person", content: "just saying"}
               })

      assert post.seq == 1 and is_nil(post.turn_id)

      %{message: message, turn: turn} =
        accept_turn!(actor, thread, "@aqua do it", client_id: "c-1")

      assert turn.status == "accepted"
      assert turn.message_id == message.id
      assert turn.fence != ""
      assert turn.runner_id == Arca.Test.SuiteBoot.activation()

      assert {:ok, %{turn_seq: 1, agent: "aqua"}} = Threads.get(actor, thread.id)

      # The same client id is one acceptance: the retry finds it.
      assert {:error, :duplicate_client_id} =
               TurnStorage.accept_message(actor, thread.id, %{
                 message: %{
                   author: actor.user_id,
                   sent_by: "person",
                   content: "@aqua do it",
                   client_id: "c-1"
                 },
                 turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
               })

      assert {:ok, %{message: %{id: mid}, turn: %{id: tid}}} =
               TurnStorage.accepted(actor, thread.id, "c-1")

      assert mid == message.id and tid == turn.id
      assert {:ok, [%{id: ^tid}]} = TurnStorage.open_turns(actor, thread.id)
    end

    test "a steer attaches to the live turn without opening another", %{
      actor: actor,
      thread: thread
    } do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)

      assert {:ok, %{message: steer, turn: %{id: tid}}} =
               TurnStorage.accept_message(actor, thread.id, %{
                 message: %{author: actor.user_id, sent_by: "person", content: "also this"},
                 steer_turn_id: turn.id
               })

      assert tid == turn.id and steer.turn_id == turn.id
      assert {:ok, [_]} = TurnStorage.open_turns(actor, thread.id)
      assert TurnStorage.steer_pending?(actor, turn.id)
    end

    test "a steer to a turn that has ended is refused and writes no row", %{
      actor: actor,
      thread: thread
    } do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)

      {:ok, _} =
        TurnStorage.finish(actor, turn.id, "completed", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence
        })

      before = length(Threads.messages(actor, thread.id))

      assert {:error, :turn_over} =
               TurnStorage.accept_message(actor, thread.id, %{
                 message: %{author: actor.user_id, sent_by: "person", content: "too late"},
                 steer_turn_id: turn.id
               })

      assert length(Threads.messages(actor, thread.id)) == before
    end
  end

  describe "start" do
    test "an accepted turn starts once, with its pins and the boundary at its own message", %{
      actor: actor,
      thread: thread
    } do
      {:ok, _} =
        Threads.append(actor, thread.id, %{
          author: actor.user_id,
          sent_by: "person",
          content: "earlier"
        })

      %{message: message, turn: turn} = accept_turn!(actor, thread, "@aqua go")
      started = start!(actor, turn)

      assert started.status == "running"
      assert started.athanor_generation == Arca.Test.Actor.grant(actor.athanor_id).generation
      assert started.agent_revision_digest == "sha256:rev"
      assert started.window_upto_seq == message.seq

      assert {:error, :not_accepted} = start_with(actor, turn, [])

      # A superseded fence writes nothing.
      assert {:error, :superseded} =
               TurnStorage.supersede(actor, turn.id, Map.put(@standing, :fence, turn.fence - 1))

      # A write that names no fence writes nothing either.
      assert {:error, :fence_required} = TurnStorage.supersede(actor, turn.id, @standing)
    end
  end

  describe "the thread claim" do
    test "starting takes the thread for the turn, and the sequence the caller read decides", %{
      actor: actor,
      thread: thread
    } do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      assert %{active_turn_id: nil, turn_seq: seq} = reread(actor, thread)

      # The consumed sequence the claimant read, and only that one.
      assert {:error, :stale} = start_with(actor, turn, turn_seq: seq + 1)
      assert %{active_turn_id: nil} = reread(actor, thread)

      started = start!(actor, turn)
      assert %{active_turn_id: held} = reread(actor, thread)
      assert held == turn.id

      # Another member's turn on the same thread claims nothing while this
      # one holds it: the claim is not something a peer takes over.
      %{turn: second} = accept_turn!(actor, thread, "@aqua again")
      assert {:error, {:held_elsewhere, ^held}} = start_with(actor, second, [])
      assert %{active_turn_id: ^held} = reread(actor, thread)

      # The turn that is over holds nothing.
      {:ok, _} =
        TurnStorage.finish(actor, turn.id, "completed", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: started.fence
        })

      assert %{active_turn_id: nil} = reread(actor, thread)

      # And the one behind it may now take the thread.
      _ = start!(actor, second)
      assert %{active_turn_id: taken} = reread(actor, thread)
      assert taken == second.id
    end

    test "a pause on an uncertain step keeps the claim", %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      started = start!(actor, turn)
      assert %{active_turn_id: held} = reread(actor, thread)
      assert held == turn.id

      # The pause an unknown outcome raises: still this member's work, still
      # its thread.
      paused = uncertain_paused!(actor, started)
      assert paused.status == "paused"
      assert %{active_turn_id: ^held} = reread(actor, thread)

      {:ok, _resumed} =
        TurnStorage.resume(actor, turn.id, %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: paused.fence
        })

      assert %{active_turn_id: ^held} = reread(actor, thread)
    end

    test "a turn a live peer holds is not taken over, and no recovery is spent", %{
      actor: actor,
      thread: thread
    } do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      started = start!(actor, turn)

      # The turn moves to another opening, which holds the row unlapsed;
      # the row is the case's own, and the delta is this turn's alone.
      peer = peer_member!()

      {1, _} =
        Arca.Repo.update_all(
          from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
          set: [runner_id: peer.owner]
        )

      before_count = Arca.Repo.get!(Arca.Schemas.Turn, turn.id).recovery_attempts

      assert {:ok, %{turn_id: holder, runner_id: runner, live_peer?: true}} =
               Threads.claim_holder(actor, thread.id)

      assert holder == turn.id
      assert runner == peer.owner

      assert {:error, :held_elsewhere} =
               TurnStorage.takeover(actor, turn.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: started.fence
               })

      after_count = Arca.Repo.get!(Arca.Schemas.Turn, turn.id).recovery_attempts
      assert after_count == before_count

      # Once the other opening's lease has lapsed the same turn is taken
      # over, which is what makes the refusal above the liveness of the row
      # and not the name in the turn.
      {1, _} =
        Arca.Repo.update_all(
          from(l in Arca.Schemas.Lease, where: l.node == ^peer.node),
          set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
        )

      assert {:ok, %{live_peer?: false}} = Threads.claim_holder(actor, thread.id)

      assert {:ok, taken} =
               TurnStorage.takeover(actor, turn.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: started.fence
               })

      assert taken.recovery_attempts == before_count + 1
    end

    test "a turn this opening holds is its own to recover, and one an ended opening held is " <>
           "taken while the next opening holds the row",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      started = start!(actor, turn)

      # The turn names this opening's activation, which holds the row.
      assert Arca.Repo.get!(Arca.Schemas.Turn, turn.id).runner_id ==
               Arca.Test.SuiteBoot.activation()

      holder!(Arca.Test.SuiteBoot.activation())

      assert {:ok, %{live_peer?: false}} = Threads.claim_holder(actor, thread.id)

      assert {:ok, taken} =
               TurnStorage.takeover(actor, turn.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: started.fence
               })

      # The turn moves to an ended opening of the same CYFR: never live
      # again, while this one holds the row.
      {1, _} =
        Arca.Repo.update_all(
          from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
          set: [runner_id: Prima.Instance.new_activation()]
        )

      assert {:ok, %{live_peer?: false}} = Threads.claim_holder(actor, thread.id)

      assert {:ok, _again} =
               TurnStorage.takeover(actor, turn.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: taken.fence
               })
    end
  end

  describe "steps" do
    test "a response is committed before any call runs, each call dispatches once and closes with its result",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua read a.txt")
      turn = start!(actor, turn)

      {model_step, %{said: [text], asks: [%{message: call_row, step: call_step}]}} =
        respond!(actor, turn, [{"call_1", "files", "read"}])

      assert text.kind == "text" and text.turn_id == turn.id
      assert call_row.kind == "tool_call"

      assert %{"provider_data" => %{"thought_signature" => "sig-call_1"}} =
               Threads.payload(call_row)

      assert call_step.dispatch_state == "proposed"
      assert call_step.child_execution_id == "exec_child_call_1"
      assert call_step.recovery == "replay_safe"

      assert {:ok, %{dispatch_state: "closed", outcome: "ok", usage: usage}} =
               TurnStorage.step(actor, model_step.id)

      # A model step's usage is counted as a program's start step's is: one
      # result, by the model it ran.
      assert Jason.decode!(usage) == %{
               "models" => %{"m" => %{"input_tokens" => 10, "output_tokens" => 3}},
               "results" => 1,
               "partial" => 0,
               "unknown" => 0
             }

      assert {:ok, %{dispatch_state: "dispatched", started_at: %DateTime{}}} =
               TurnStorage.dispatch_step(actor, call_step.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence
               })

      assert {:error, :not_proposed} =
               TurnStorage.dispatch_step(actor, call_step.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence
               })

      assert {:ok, %{step: closed, result: result}} =
               TurnStorage.close_step(actor, call_step.id, "ok", %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 result: %{content: "line 1", payload: %{"tool_call_id" => "call_1"}},
                 execution_id: "exec_child_call_1",
                 fence: turn.fence
               })

      assert closed.outcome == "ok" and closed.result_message_id == result.id
      assert result.kind == "tool_result" and result.author == Message.system_author()

      assert {:error, :not_open} =
               TurnStorage.close_step(actor, call_step.id, "ok", %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence
               })

      # A turn is no execution: it writes no execution events.
      assert [] = Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.turn_id == ^turn.id))
    end

    test "a call serves what the request that proposed it served; an unknown purpose is refused",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua keep it")
      turn = start!(actor, turn)

      {:ok, flush} =
        TurnStorage.put_step(actor, turn.id, %{
          kind: "model",
          purpose: "flush",
          fence: turn.fence
        })

      assert {:ok, %{asks: [%{step: call}]}} =
               TurnStorage.commit_events(actor, scope(turn), %{
                 events: [
                   {:ask,
                    %{
                      kind: "tool",
                      tool: "notes",
                      action: "keep",
                      idempotency_key: "call:#{turn.id}:#{flush.id}:n1",
                      call: %{
                        kind: "tool_call",
                        content: "notes",
                        payload: %{
                          "tool_call_id" => "n1",
                          "name" => "notes",
                          "tool" => "notes",
                          "action" => "keep",
                          "step_id" => flush.id
                        }
                      }
                    }}
                 ],
                 position: {:step, flush.id}
               })

      assert call.purpose == "flush"

      assert {:ok, %{purpose: "chat"}} =
               TurnStorage.put_step(actor, turn.id, %{
                 kind: "model",
                 fence: turn.fence
               })

      assert {:error, {:invalid_step_purpose, "summary"}} =
               TurnStorage.put_step(actor, turn.id, %{
                 kind: "model",
                 purpose: "summary",
                 fence: turn.fence
               })
    end

    test "the step barrier binds only a dispatched, current, uncancelled generation", %{
      actor: actor,
      thread: thread
    } do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)
      {_model, %{asks: [%{step: step}]}} = respond!(actor, turn, [{"c", "files", "read"}])

      bind = fn gen, exec ->
        {:ok, n} =
          Arca.Repo.transaction(fn ->
            TurnStorage.bind_child!(actor, step.id, gen, exec)
          end)

        n
      end

      # Proposed, not dispatched: refused.
      assert bind.(0, "exec_child_c") == 0

      {:ok, _} =
        TurnStorage.dispatch_step(actor, step.id, %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence
        })

      # The wrong child id and the wrong generation: refused.
      assert bind.(0, "exec_other") == 0
      assert bind.(1, "exec_child_c") == 0
      assert bind.(0, "exec_child_c") == 1

      # A cancel mark refuses a later admission.
      {:ok, superseded} =
        TurnStorage.supersede(actor, turn.id, %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence
        })

      assert bind.(0, "exec_child_c") == 0

      # The next generation is a fresh child id, proposed again.
      assert {:ok, next} =
               TurnStorage.next_generation(actor, step.id, %{
                 child_execution_id: "exec_child_c2",
                 fence: superseded.fence
               })

      assert next.generation == 1 and next.dispatch_state == "proposed"
      assert is_nil(next.cancel_requested_at)
    end

    test "skipping closes the unstarted steps with a synthetic result",
         %{
           actor: actor,
           thread: thread
         } do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)

      {_model, %{asks: [%{step: s1}, %{step: s2}]}} =
        respond!(actor, turn, [{"a", "files", "read"}, {"b", "files", "write"}])

      {:ok, _} =
        TurnStorage.dispatch_step(actor, s1.id, %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence
        })

      assert {:ok, [skipped]} =
               TurnStorage.skip_steps(
                 actor,
                 turn.id,
                 "Skipped due to a new message",
                 %{
                   fence: turn.fence
                 }
               )

      assert skipped.id == s2.id and skipped.outcome == "skipped"

      # Its result answers its call by the call's wire id and name, which a
      # brain pairs it with.
      result = Arca.Repo.get!(Message, skipped.result_message_id)

      assert %{"tool_call_id" => "b", "name" => "files.write", "skipped" => true} =
               Arca.ThreadStorage.payload(result)

      # The dispatched step is untouched.
      assert {:ok, %{dispatch_state: "dispatched"}} = TurnStorage.step(actor, s1.id)
    end
  end

  describe "pause, resume, finish, takeover" do
    for {kind, purpose} <- [{"tool", "chat"}, {"launch", "chat"}, {"tool", "flush"}] do
      @tag step: {kind, purpose}
      test "a turn does not complete while a #{kind} step a #{purpose} round asked is still " <>
             "proposed, whatever a harness said of its work",
           %{actor: actor, thread: thread, step: {kind, purpose}} do
        %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
        started = start!(actor, turn)

        {:ok, asked} =
          TurnStorage.put_step(actor, started.id, %{
            kind: kind,
            purpose: purpose,
            idempotency_key: "call:1",
            fence: started.fence
          })

        completion = %{grant: :stored, verify: &Arca.Test.Actor.admits/1, fence: started.fence}

        assert {:error, :call_pending} =
                 TurnStorage.finish(actor, started.id, "completed", completion)

        {:ok, _} =
          TurnStorage.close_step(actor, asked.id, "skipped", %{
            grant: :stored,
            verify: &Arca.Test.Actor.admits/1,
            fence: started.fence
          })

        assert {:ok, %{status: "completed"}} =
                 TurnStorage.finish(actor, started.id, "completed", completion)
      end
    end

    test "a turn does not complete while a model's call of it runs: its loop waits on its " <>
           "harness's work",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      started = start!(actor, turn)

      {:ok, model} =
        TurnStorage.put_step(actor, started.id, %{
          kind: "model",
          idempotency_key: "model:1",
          child_execution_id: Prima.UUID7.execution_id(),
          dispatch_state: "dispatched",
          fence: started.fence
        })

      completion = %{grant: :stored, verify: &Arca.Test.Actor.admits/1, fence: started.fence}

      assert {:error, :call_pending} =
               TurnStorage.finish(actor, started.id, "completed", completion)

      {:ok, _} =
        TurnStorage.close_step(actor, model.id, "ok", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: started.fence
        })

      assert {:ok, %{status: "completed"}} =
               TurnStorage.finish(actor, started.id, "completed", completion)
    end

    test "no model step opens while the turn is paused on an uncertain step",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      started = start!(actor, turn)
      paused = uncertain_paused!(actor, started)

      assert {:error, :illegal_transition} =
               TurnStorage.put_step(actor, paused.id, %{
                 kind: "model",
                 idempotency_key: "model:1",
                 child_execution_id: Prima.UUID7.execution_id(),
                 dispatch_state: "dispatched",
                 fence: paused.fence
               })
    end

    test "a turn paused on an uncertain step resumes on its person's word, and only from paused",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)

      assert {:error, :not_paused} =
               TurnStorage.resume(actor, turn.id, Map.put(@standing, :fence, turn.fence))

      paused = uncertain_paused!(actor, turn)
      assert %{status: "paused", paused_at: %DateTime{}} = paused

      assert {:ok, resumed} =
               TurnStorage.resume(actor, turn.id, Map.put(@standing, :fence, paused.fence))

      assert %{status: "running", paused_at: nil} = resumed
    end

    test "finish is the one terminal write, once, and leaves no execution of the turn's",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)

      assert {:ok, done} =
               TurnStorage.finish(actor, turn.id, "completed", %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence
               })

      assert done.status == "completed"
      assert %DateTime{} = done.ended_at

      # A turn is no execution: none was written for it, and none of kind
      # `turn` can be.
      assert [] = Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.turn_id == ^turn.id))

      refute Arca.Schemas.Execution.start_changeset(%{
               id: "exec_turn_kind",
               reference: "agent:local.aqua",
               user_id: actor.user_id,
               athanor_id: actor.athanor_id,
               started_at: DateTime.utc_now(),
               status: "running",
               root_execution_id: "exec_turn_kind",
               kind: "turn",
               turn_id: turn.id
             }).valid?

      assert {:error, :already_finished} =
               TurnStorage.finish(actor, turn.id, "failed", %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence
               })

      # A turn that never started closes on its own.
      %{turn: queued} = accept_turn!(actor, thread, "@aqua later")

      assert {:ok, %{status: "cancelled"}} =
               TurnStorage.finish(actor, queued.id, "cancelled", %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: queued.fence
               })

      # An uncertain end retires the turn on its stamp.
      %{turn: t3} = accept_turn!(actor, thread, "@aqua again")
      t3 = start!(actor, t3)

      assert {:ok, %{status: "uncertain"}} =
               TurnStorage.finish(actor, t3.id, "uncertain", %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 error: "restart",
                 fence: t3.fence
               })
    end

    test "a takeover renews the fence and counts the recovery, up to the cap",
         %{
           actor: actor,
           thread: thread
         } do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)

      assert {:ok, taken} =
               TurnStorage.takeover(actor, turn.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence
               })

      assert taken.fence != turn.fence
      assert taken.recovery_attempts == 1
      assert taken.status == "running"

      # The old fence is refused everywhere.
      assert {:error, :superseded} =
               TurnStorage.supersede(actor, turn.id, Map.put(@standing, :fence, turn.fence))

      # A takeover from a fence that already moved takes nothing.
      assert {:error, :superseded} =
               TurnStorage.takeover(actor, turn.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence
               })

      {:ok, second} =
        TurnStorage.takeover(actor, turn.id, %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: taken.fence
        })

      {:ok, third} =
        TurnStorage.takeover(actor, turn.id, %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: second.fence
        })

      assert third.recovery_attempts == 3

      assert {:error, :recovery_exhausted} =
               TurnStorage.takeover(actor, turn.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: third.fence
               })
    end

    test "superseding renews the fence and cancel-marks every dispatched step", %{
      actor: actor,
      thread: thread
    } do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)

      {_m, %{asks: [%{step: s1}, %{step: s2}]}} =
        respond!(actor, turn, [{"a", "files", "read"}, {"b", "files", "read"}])

      {:ok, _} =
        TurnStorage.dispatch_step(actor, s1.id, %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence
        })

      assert {:ok, %{fence: fence}} =
               TurnStorage.supersede(actor, turn.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence
               })

      assert fence != turn.fence

      assert {:ok, %{cancel_requested_at: %DateTime{}}} = TurnStorage.step(actor, s1.id)

      assert {:ok, %{cancel_requested_at: nil}} = TurnStorage.step(actor, s2.id)

      assert {:error, :superseded} =
               TurnStorage.close_step(actor, s1.id, "ok", %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence
               })
    end
  end

  describe "a turn's runs and its standing" do
    test "a hand's run admitted with the turn's id and step is a root naming its turn, bound " <>
           "to its step, and its child names the turn too",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)
      {_model, %{asks: [%{step: step}]}} = respond!(actor, turn, [{"h1", "files", "read"}])

      {:ok, step} =
        TurnStorage.dispatch_step(actor, step.id, Map.put(@standing, :fence, turn.fence))

      run = turn_run!(actor, turn, step)
      assert %{parent_execution_id: nil, turn_id: turn_id} = run
      assert run.root_execution_id == run.id
      assert turn_id == turn.id
      assert {:ok, %{execution_id: bound}} = TurnStorage.step(actor, step.id)
      assert bound == run.id

      # The child names its parent's turn, whatever its own attrs name.
      child = child_run!(actor, run)
      assert execution(child.id).turn_id == turn.id
      assert execution(child.id).read_threads == execution(run.id).read_threads
    end

    test "a turn's end ends its runs still open, and their own reservations",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)
      {_model, %{asks: [%{step: step}]}} = respond!(actor, turn, [{"h1", "files", "read"}])

      {:ok, step} =
        TurnStorage.dispatch_step(actor, step.id, Map.put(@standing, :fence, turn.fence))

      run = turn_run!(actor, turn, step)
      child = child_run!(actor, run)

      # Another turn's run is none of this end's.
      %{turn: other} = accept_turn!(actor, elem(Arca.Test.Days.thread(actor), 1), "x")

      {:ok, stranger} =
        Arca.Execution.admit(
          Arca.Test.Actor.instance(),
          %{
            id: Prima.UUID7.execution_id(),
            reference: "r:local.hand:1.0.0",
            function: "api#run",
            user_id: actor.user_id,
            athanor_id: actor.athanor_id,
            turn_id: other.id,
            origin: :interactive
          },
          Arca.Test.Actor.standing()
        )

      assert {:ok, ended} =
               TurnStorage.finish(
                 actor,
                 turn.id,
                 "cancelled",
                 Map.put(@standing, :fence, turn.fence)
               )

      assert Enum.map(ended.settled, & &1.id) == [run.id, child.id]

      for id <- [run.id, child.id] do
        assert %{status: "failed", error_class: "cancelled", error_message: "Turn ended"} =
                 execution(id)
      end

      [reservation] =
        Arca.Repo.all(
          from(r in Arca.Schemas.BudgetReservation, where: r.root_execution_id == ^run.id)
        )

      assert %DateTime{} = reservation.released_at
      assert execution(stranger.execution.id).status == "running"
    end

    test "a turn started before an archive and a reopen records no step's result, while one " <>
           "started after does, and the older turn's cancel still writes on its stored stamp",
         %{actor: actor, thread: thread} do
      live = %{grant: :stored, verify: &Arca.Test.Actor.verify/1}

      %{turn: older} = accept_turn!(actor, thread, "@aqua go")
      older = start!(actor, older)
      {_model, %{asks: [%{step: call}]}} = respond!(actor, older, [{"o1", "files", "read"}])
      {:ok, _} = TurnStorage.dispatch_step(actor, call.id, Map.put(live, :fence, older.fence))

      Arca.Test.Actor.archive!(actor.athanor_id)
      Arca.Test.Actor.reopen!(actor.athanor_id)

      # The athanor reads active again, at a generation the turn was not
      # admitted at: its effect is refused, and nothing of it is written.
      assert {:error, :not_standing} =
               TurnStorage.close_step(actor, call.id, "ok", Map.put(live, :fence, older.fence))

      assert {:ok, %{dispatch_state: "dispatched"}} = TurnStorage.step(actor, call.id)

      # Its retirement passes on the stamp it stores alone.
      assert {:ok, %{status: "cancelled"}} =
               TurnStorage.finish(
                 actor,
                 older.id,
                 "cancelled",
                 Map.put(@standing, :fence, older.fence)
               )

      %{turn: newer} = accept_turn!(actor, thread, "@aqua again")

      {:ok, newer} =
        TurnStorage.start(actor, newer.id, %{
          grant: Arca.Test.Actor.grant(actor.athanor_id),
          verify: &Arca.Test.Actor.verify/1,
          recovery_limit: 3,
          fence: newer.fence
        })

      assert newer.athanor_generation != older.athanor_generation
      {_model, %{asks: [%{step: next}]}} = respond!(actor, newer, [{"n1", "files", "read"}])
      {:ok, _} = TurnStorage.dispatch_step(actor, next.id, Map.put(live, :fence, newer.fence))

      assert {:ok, %{step: %{outcome: "ok"}}} =
               TurnStorage.close_step(actor, next.id, "ok", Map.put(live, :fence, newer.fence))
    end

    test "standing?/4 holds for a running turn at its fence, and not for a moved fence, a " <>
           "moved generation or an ended turn",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)
      stored = [grant: :stored, verify: &Arca.Test.Actor.verify/1]

      assert TurnStorage.standing?(actor, turn.id, turn.fence, stored)
      refute TurnStorage.standing?(actor, turn.id, turn.fence + 1, stored)

      assert {:error, :missing_grant} =
               TurnStorage.standing?(actor, turn.id, turn.fence, grant: :stored)

      Arca.Test.Actor.archive!(actor.athanor_id)
      Arca.Test.Actor.reopen!(actor.athanor_id)

      # The live generation stands; the turn does not carry it.
      fresh = [grant: Arca.Test.Actor.grant(actor.athanor_id), verify: &Arca.Test.Actor.verify/1]
      refute TurnStorage.standing?(actor, turn.id, turn.fence, fresh)
      assert {:error, :not_standing} = TurnStorage.standing?(actor, turn.id, turn.fence, stored)

      %{turn: ended} = accept_turn!(actor, thread, "@aqua again")
      ended = start_after!(actor, ended, turn)

      assert TurnStorage.standing?(actor, ended.id, ended.fence, stored)

      {:ok, over} =
        TurnStorage.finish(actor, ended.id, "cancelled", Map.put(@standing, :fence, ended.fence))

      refute TurnStorage.standing?(actor, ended.id, over.fence, stored)
    end
  end

  describe "a scheduled turn's occurrence" do
    # An occurrence of a schedule of this athanor's, claimed by this
    # opening's slot owner, as the scheduler claims one.
    defp claimed_occurrence!(actor) do
      {:ok, schedule} =
        Arca.CronSchedule.create(actor, %{
          user_id: actor.user_id,
          athanor_id: actor.athanor_id,
          name: "turn-line-#{System.unique_integer([:positive])}",
          cron_expression: "0 * * * *",
          reference: "r:local.test:1.0.0",
          resolved_reference: "r:local.test:1.0.0",
          cap: 1_000
        })

      past = DateTime.add(DateTime.utc_now(), -60, :second)

      {1, _} =
        Arca.Repo.update_all(
          from(s in Arca.Schemas.CronSchedule, where: s.id == ^schedule.id),
          set: [next_run_at: past]
        )

      next = DateTime.add(DateTime.utc_now(), 300, :second)

      {:ok, occurrence} =
        Arca.ScheduleOccurrences.claim(
          Arca.Test.Actor.instance(),
          %{schedule | next_run_at: past},
          Arca.Test.SuiteBoot.activation(),
          %{next_after: fn _instant -> {:ok, next} end, missed_bound_ms: :timer.hours(1)}
        )

      occurrence
    end

    defp occurrence(id), do: Arca.Repo.get!(Arca.Schemas.ScheduleOccurrence, id)

    test "a start naming the occurrence its claimant holds starts both; the turn's end finishes it",
         %{actor: actor, thread: thread} do
      occ = claimed_occurrence!(actor)
      %{turn: turn} = accept_turn!(actor, thread, "@aqua the line")

      assert {:ok, started} = start_with(actor, turn, occurrence_id: occ.id)
      assert started.status == "running"
      assert %{state: "started", turn_id: turn_id, execution_id: nil} = occurrence(occ.id)
      assert turn_id == turn.id

      {:ok, _} =
        TurnStorage.finish(actor, turn.id, "completed", Map.put(@standing, :fence, started.fence))

      # Another run's end finishes nothing of it; its turn's does.
      assert {:error, :stale} =
               Arca.ScheduleOccurrences.finish(
                 actor,
                 occ.id,
                 Arca.Test.SuiteBoot.activation(),
                 {:turn, "trn_other"},
                 "completed"
               )

      assert {:ok, 1} =
               Arca.ScheduleOccurrences.finish(
                 actor,
                 occ.id,
                 Arca.Test.SuiteBoot.activation(),
                 {:turn, turn.id},
                 "completed"
               )

      assert %{state: "completed", ended_at: %DateTime{}} = occurrence(occ.id)
    end

    test "a start naming an occurrence its claimant does not hold, or one already started, " <>
           "writes nothing",
         %{actor: actor, thread: thread} do
      # Held by another opening since a recoverer took it over.
      taken = claimed_occurrence!(actor)

      :ok =
        Arca.ScheduleOccurrences.recover(
          actor,
          taken.id,
          Arca.Test.SuiteBoot.activation(),
          Arca.Test.SuiteBoot.activation()
        )

      {1, _} =
        Arca.Repo.update_all(
          from(o in Arca.Schemas.ScheduleOccurrence, where: o.id == ^taken.id),
          set: [claimed_by: Prima.Instance.new_activation()]
        )

      %{turn: turn} = accept_turn!(actor, thread, "@aqua the line")

      assert {:error, :occurrence_not_claimed} =
               start_with(actor, turn, occurrence_id: taken.id)

      # Started already, by another turn's start.
      started = claimed_occurrence!(actor)
      %{turn: first} = accept_turn!(actor, elem(Arca.Test.Days.thread(actor), 1), "@aqua x")

      {:ok, _} =
        TurnStorage.start(
          actor,
          first.id,
          %{
            grant: Arca.Test.Actor.grant(actor.athanor_id),
            verify: &Arca.Test.Actor.admits/1,
            recovery_limit: 3,
            fence: first.fence,
            occurrence_id: started.id
          }
        )

      {:ok, _} =
        TurnStorage.finish(actor, first.id, "cancelled", Map.put(@standing, :fence, first.fence))

      assert {:error, :occurrence_not_claimed} =
               start_with(actor, turn, occurrence_id: started.id)

      # Neither the turn nor a step of it was written, nor the thread taken.
      assert %{status: "accepted", athanor_generation: nil, recovery_limit: nil} =
               Arca.Repo.get!(Arca.Schemas.Turn, turn.id)

      assert {:ok, []} = TurnStorage.steps(actor, turn.id)
      assert %{active_turn_id: nil} = reread(actor, thread)
      assert %{state: "claimed", turn_id: nil} = occurrence(taken.id)
      assert %{state: "started", turn_id: first_id} = occurrence(started.id)
      assert first_id == first.id
    end
  end

  describe "the projection" do
    test "a turn reads its own rows uncapped, holds an undrained steer, and never a queued member's message",
         %{actor: actor, thread: thread} do
      {:ok, earlier} =
        Threads.append(actor, thread.id, %{
          author: actor.user_id,
          sent_by: "person",
          content: "earlier"
        })

      %{message: message, turn: turn} = accept_turn!(actor, thread, "@aqua read")
      turn = start!(actor, turn)

      {_m, %{said: [text], asks: [%{message: call, step: step}]}} =
        respond!(actor, turn, [{"c", "files", "read"}])

      {:ok, _} =
        TurnStorage.dispatch_step(actor, step.id, %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence
        })

      {:ok, %{result: result}} =
        TurnStorage.close_step(actor, step.id, "ok", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          result: %{content: "ok"},
          fence: turn.fence
        })

      # Another member queues a turn; a steer arrives from the actor.
      %{message: queued} = accept_turn!(actor, thread, "@aqua me too", author: "usr_bob")

      {:ok, %{message: steer}} =
        TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "and also"},
          steer_turn_id: turn.id
        })

      assert {:ok, rows} = TurnStorage.projection(actor, turn.id)
      ids = Enum.map(rows, & &1.id)
      assert ids == [earlier.id, message.id, text.id, call.id, result.id]
      refute queued.id in ids
      refute steer.id in ids

      assert TurnStorage.steer_pending?(actor, turn.id)

      assert {:ok, [drained]} = TurnStorage.drain_steer(actor, turn.id, %{fence: turn.fence})

      assert drained.id == steer.id

      # Taken in, it waits until a model step carries it: the next round
      # takes it in again.
      assert TurnStorage.steer_pending?(actor, turn.id)
      assert {:ok, [again]} = TurnStorage.drain_steer(actor, turn.id, %{fence: turn.fence})
      assert again.id == steer.id

      assert {:ok, rows} = TurnStorage.projection(actor, turn.id)

      assert Enum.map(rows, & &1.id) == [
               earlier.id,
               message.id,
               text.id,
               call.id,
               result.id,
               steer.id
             ]
    end

    test "a queued turn started after its predecessor finished sees the predecessor's final rows",
         %{
           actor: actor,
           thread: thread
         } do
      %{turn: a} = accept_turn!(actor, thread, "@aqua first")
      a = start!(actor, a)

      %{message: b_message, turn: b} =
        accept_turn!(actor, thread, "@aqua second", author: "usr_bob")

      %{message: c_message} = accept_turn!(actor, thread, "@aqua third", author: "usr_carol")

      {_m, %{said: [a_text], asks: [%{step: step}]}} =
        respond!(actor, a, [{"c", "files", "read"}])

      {:ok, _} =
        TurnStorage.dispatch_step(actor, step.id, %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: a.fence
        })

      {:ok, %{result: a_result}} =
        TurnStorage.close_step(actor, step.id, "ok", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          result: %{content: "ok"},
          fence: a.fence
        })

      {:ok, _} =
        TurnStorage.finish(actor, a.id, "completed", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: a.fence
        })

      b = start!(actor, b)
      assert b.window_upto_seq == max(b_message.seq, a_result.seq)
      assert {:ok, rows} = TurnStorage.projection(actor, b.id)
      ids = Enum.map(rows, & &1.id)
      assert a_text.id in ids and a_result.id in ids and b_message.id in ids
      refute c_message.id in ids
    end

    test "draining a post accepted while queued keeps the predecessor's final rows",
         %{actor: actor, thread: thread} do
      %{turn: first} = accept_turn!(actor, thread, "first")
      first = start!(actor, first)
      %{turn: queued} = accept_turn!(actor, thread, "second")

      {:ok, %{message: post}} =
        TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "and also"},
          steer_turn_id: queued.id
        })

      {_model, %{said: [answer], asks: [%{step: call}]}} =
        respond!(actor, first, [{"c", "files", "read"}])

      {:ok, _} =
        TurnStorage.dispatch_step(actor, call.id, %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: first.fence
        })

      {:ok, %{result: result}} =
        TurnStorage.close_step(actor, call.id, "ok", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          result: %{content: "ok"},
          fence: first.fence
        })

      {:ok, _} =
        TurnStorage.finish(actor, first.id, "completed", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: first.fence
        })

      queued = start!(actor, queued)
      assert post.seq < answer.seq and answer.seq < result.seq
      assert {:ok, before} = TurnStorage.projection(actor, queued.id)
      assert answer.id in Enum.map(before, & &1.id)
      assert result.id in Enum.map(before, & &1.id)

      assert {:ok, [%{id: drained}]} =
               TurnStorage.drain_steer(actor, queued.id, %{fence: queued.fence})

      assert drained == post.id
      assert {:ok, after_drain} = TurnStorage.projection(actor, queued.id)
      assert Enum.map(after_drain, & &1.id) == Enum.map(before, & &1.id)
    end

    test "the first message of an empty thread is inside the window", %{
      actor: actor,
      thread: thread
    } do
      %{message: message, turn: turn} = accept_turn!(actor, thread, "@aqua hello")
      turn = start!(actor, turn)
      assert turn.window_upto_seq == message.seq
      assert {:ok, [%{id: id}]} = TurnStorage.projection(actor, turn.id)
      assert id == message.id
      refute TurnStorage.steer_pending?(actor, turn.id)
    end
  end

  describe "a post's place" do
    # One chat round of an API brain: the round takes in what was posted,
    # its model step opens dispatched, and it answers `text` with a read
    # call for each id, each dispatched.
    defp round!(actor, turn, text, calls \\ []) do
      {:ok, _drained} = TurnStorage.drain_steer(actor, turn.id, %{fence: turn.fence})
      model!(actor, turn, text, calls)
    end

    defp model!(actor, turn, text, calls) do
      {:ok, step} =
        TurnStorage.put_step(actor, turn.id, %{
          kind: "model",
          idempotency_key: "model:#{System.unique_integer([:positive])}",
          dispatch_state: "dispatched",
          fence: turn.fence
        })

      asks =
        for id <- calls do
          {:ask,
           %{
             kind: "tool",
             tool: "files",
             action: "read",
             recovery: "replay_safe",
             child_execution_id: "exec_child_#{turn.id}_#{id}",
             idempotency_key: "call:#{turn.id}:#{id}",
             call: %{
               kind: "tool_call",
               content: "files.read",
               payload: %{
                 "tool_call_id" => id,
                 "name" => "files.read",
                 "tool" => "files",
                 "action" => "read",
                 "arguments" => %{"path" => "a.txt"},
                 "kind" => "read",
                 "step_id" => step.id
               }
             }
           }}
        end

      {:ok, recorded} =
        TurnStorage.commit_events(actor, scope(turn), %{
          events:
            [{:text, %{text: text}}] ++
              asks ++
              [
                {:usage, usage(%{"input_tokens" => 10, "output_tokens" => 3})},
                {:stop, if(calls == [], do: "end_turn", else: "tool_call")}
              ],
          position: {:step, step.id}
        })

      for %{step: call} <- recorded.asks,
          do:
            {:ok, _} =
              TurnStorage.dispatch_step(actor, call.id, %{
                grant: :stored,
                verify: &Arca.Test.Actor.admits/1,
                fence: turn.fence
              })

      {step, recorded}
    end

    defp result!(actor, turn, %{step: call}) do
      {:ok, %{result: result}} =
        TurnStorage.close_step(actor, call.id, "ok", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          result: %{content: "ok"},
          fence: turn.fence
        })

      result
    end

    defp post!(actor, thread, turn, text) do
      {:ok, %{message: post}} =
        TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: text},
          steer_turn_id: turn.id
        })

      post
    end

    defp read_ids(actor, turn) do
      {:ok, rows} = TurnStorage.projection(actor, turn.id)
      Enum.map(rows, & &1.id)
    end

    defp carried_by(row), do: Arca.Repo.get!(Message, row.id).carried_by

    test "a post written while a call runs reads after the call's result and before the answer " <>
           "of the step that carried it, in every round and turn after; one written while an " <>
           "answer is written reads after that answer",
         %{actor: actor, thread: thread} do
      %{message: ask, turn: turn} = accept_turn!(actor, thread, "@aqua read it")
      turn = start!(actor, turn)
      {first, %{said: [reply], asks: [read]}} = round!(actor, turn, "Reading.", ["c1"])
      assert carried_by(ask) == first.id

      moon = post!(actor, thread, turn, "and the moon too")
      result = result!(actor, turn, read)

      # The next round takes the post in. Should it die before its step is
      # written, the post is taken in and carried by nothing: still a steer,
      # read last, which the round after carries.
      assert {:ok, [%{id: drained}]} =
               TurnStorage.drain_steer(actor, turn.id, %{fence: turn.fence})

      assert drained == moon.id
      assert TurnStorage.steer_pending?(actor, turn.id)
      assert carried_by(moon) == nil

      assert {:error, :steer_pending} =
               TurnStorage.finish(actor, turn.id, "completed", %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence
               })

      assert read_ids(actor, turn) == [ask.id, reply.id, read.message.id, result.id, moon.id]

      # A compaction's model step carries nothing; a post written after the
      # round read the thread waits for the step after.
      {:ok, compaction} =
        TurnStorage.put_step(actor, turn.id, %{
          kind: "model",
          purpose: "compaction",
          idempotency_key: "compaction:1",
          dispatch_state: "dispatched",
          fence: turn.fence
        })

      # A compaction's call ends before the round's own (`Aqua.Harness.Api`).
      {:ok, _} =
        TurnStorage.close_step(actor, compaction.id, "ok", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence
        })

      assert carried_by(moon) == nil
      stars = post!(actor, thread, turn, "and the stars")
      {second, %{said: [both]}} = model!(actor, turn, "Both.", [])
      assert carried_by(moon) == second.id
      assert carried_by(stars) == nil

      held = [ask.id, reply.id, read.message.id, result.id, moon.id, both.id]
      assert read_ids(actor, turn) == held

      # The stars were written while that answer was: they read after it.
      assert stars.seq < both.seq
      {third, %{said: [last]}} = round!(actor, turn, "Stars too.")
      assert carried_by(stars) == third.id
      assert read_ids(actor, turn) == held ++ [stars.id, last.id]

      {:ok, _} =
        TurnStorage.finish(actor, turn.id, "completed", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence
        })

      %{message: again, turn: next} = accept_turn!(actor, thread, "@aqua and now?")
      next = start!(actor, next)
      assert read_ids(actor, next) == held ++ [stars.id, last.id, again.id]
    end

    test "a report Aqua writes into its running turn is a steer as a person's post is: held " <>
           "until a round takes it in, kept from completing the turn, carried by that round " <>
           "alone and read where it carried it",
         %{actor: actor, thread: thread} do
      %{message: ask, turn: turn} = accept_turn!(actor, thread, "@aqua build it")
      turn = start!(actor, turn)
      {_first, %{said: [reply], asks: [read]}} = round!(actor, turn, "Opening it.", ["c1"])

      {:ok, %{workspace: workspace}} =
        TurnStorage.open_workspace(actor, %{
          daily_id: thread.id,
          id: Prima.UUID7.generate_id("thread"),
          title: "Moon report",
          opened_from: ask.id,
          opening: %{
            id: Prima.UUID7.generate_id("msg"),
            author: actor.user_id,
            sent_by: "person",
            content: "write the moon report",
            payload: %{"ask" => "write the moon report"}
          },
          pointer: %{author: "aqua", sent_by: "aqua", content: "Moon report", payload: %{}},
          files: fn _thread, _message -> {:ok, []} end,
          person_id: actor.user_id,
          origin: :interactive
        })

      {:ok, %{message: report}} =
        TurnStorage.accept_message(actor, thread.id, %{
          message: %{
            author: "aqua",
            sent_by: "aqua",
            kind: "report",
            workspace_id: workspace.id,
            content: "Done: the moon report."
          },
          steer_turn_id: turn.id
        })

      assert report.turn_id == turn.id
      result = result!(actor, turn, read)
      refute report.id in read_ids(actor, turn)
      assert TurnStorage.steer_pending?(actor, turn.id)

      assert {:error, :steer_pending} =
               TurnStorage.finish(actor, turn.id, "completed", %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence
               })

      {second, %{said: [noted]}} = round!(actor, turn, "The report is in.")
      assert carried_by(report) == second.id
      refute TurnStorage.steer_pending?(actor, turn.id)
      assert {:ok, []} = TurnStorage.drain_steer(actor, turn.id, %{fence: turn.fence})
      {_third, %{said: [last]}} = round!(actor, turn, "Nothing more.")
      assert carried_by(report) == second.id

      assert read_ids(actor, turn) -- [workspace_pointer(actor, thread)] ==
               [ask.id, reply.id, read.message.id, result.id, report.id, noted.id, last.id]

      assert {:ok, %{status: "completed"}} =
               TurnStorage.finish(actor, turn.id, "completed", %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence
               })
    end

    # The daily thread's pointer at the workspace thread it opened.
    defp workspace_pointer(actor, thread) do
      Arca.Repo.one!(
        from(m in Message,
          where: m.athanor_id == ^actor.athanor_id and m.thread_id == ^thread.id,
          where: m.kind == "pointer",
          select: m.id
        )
      )
    end

    test "a post no round held reads after the rest of its turn, in the turns after",
         %{actor: actor, thread: thread} do
      %{message: ask, turn: turn} = accept_turn!(actor, thread, "@aqua read it")
      turn = start!(actor, turn)
      {_first, %{said: [reply], asks: [read]}} = round!(actor, turn, "Reading.", ["c1"])
      never = post!(actor, thread, turn, "never mind")
      result = result!(actor, turn, read)

      {:ok, _} =
        TurnStorage.finish(actor, turn.id, "failed", %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence
        })

      %{message: again, turn: next} = accept_turn!(actor, thread, "@aqua try again")
      next = start!(actor, next)
      assert never.seq < result.seq

      assert read_ids(actor, next) ==
               [ask.id, reply.id, read.message.id, result.id, never.id, again.id]
    end
  end

  describe "the uncertain stop" do
    # `n` of the steps proposed for `ids`, in order, flipped to dispatched.
    defp dispatched!(actor, turn, ids, n) do
      {_model, %{asks: calls}} = respond!(actor, turn, Enum.map(ids, &{&1, "http", "get"}))

      calls
      |> Enum.with_index()
      |> Enum.map(fn {%{step: step}, i} ->
        if i < n do
          {:ok, step} =
            TurnStorage.dispatch_step(actor, step.id, %{
              grant: :stored,
              verify: &Arca.Test.Actor.admits/1,
              fence: turn.fence
            })

          step
        else
          step
        end
      end)
    end

    test "a post written while the call ran is no steer while the turn is stopped on it, " <>
           "though no step carried it: the sender's line after the stop is",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)
      [c1] = dispatched!(actor, turn, ["c1"], 1)

      {:ok, %{message: early}} =
        TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "and also"},
          steer_turn_id: turn.id
        })

      assert TurnStorage.steer_pending?(actor, turn.id)

      {:ok, _} =
        TurnStorage.pause_uncertain(actor, turn.id, %{
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1,
          fence: turn.fence,
          step_id: c1.id,
          generation: 0,
          reason: "the worker died"
        })

      refute TurnStorage.steer_pending?(actor, turn.id)
      assert Arca.Repo.get!(Message, early.id).carried_by == nil

      {:ok, _} =
        TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "go on"},
          steer_turn_id: turn.id
        })

      assert TurnStorage.steer_pending?(actor, turn.id)

      {:ok, resumed} =
        TurnStorage.resume(actor, turn.id, %{
          fence: turn.fence,
          grant: :stored,
          verify: &Arca.Test.Actor.admits/1
        })

      assert {:ok, posts} = TurnStorage.drain_steer(actor, turn.id, %{fence: resumed.fence})
      assert Enum.map(posts, & &1.content) == ["and also", "go on"]

      {:ok, carrier} =
        TurnStorage.put_step(actor, turn.id, %{
          kind: "model",
          purpose: "chat",
          dispatch_state: "dispatched",
          idempotency_key: "review:after-ack",
          fence: resumed.fence
        })

      assert Arca.Repo.get!(Message, early.id).carried_by == carrier.id
      refute TurnStorage.steer_pending?(actor, turn.id)
    end

    test "a mark takes the turn's fence and the step's generation", %{
      actor: actor,
      thread: thread
    } do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)
      [step] = dispatched!(actor, turn, ["c1"], 1)

      assert {:error, :fence_required} =
               TurnStorage.mark_step_uncertain(actor, step.id, "x", %{
                 generation: 0
               })

      assert {:error, :superseded} =
               TurnStorage.mark_step_uncertain(actor, step.id, "x", %{
                 fence: turn.fence - 1,
                 generation: 0
               })

      assert {:error, :not_dispatched} =
               TurnStorage.mark_step_uncertain(actor, step.id, "x", %{
                 fence: turn.fence,
                 generation: 7
               })

      assert {:ok, %{dispatch_state: "uncertain", outcome: "uncertain", error: "x"}} =
               TurnStorage.mark_step_uncertain(actor, step.id, "x", %{
                 fence: turn.fence,
                 generation: 0
               })

      assert TurnStorage.restricted?(actor, turn.id)
    end

    test "the stop is one transaction: the mark, the cancel-marks, the skips, the covering row, the boundary",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)
      [c1, c2, c3] = dispatched!(actor, turn, ["c1", "c2", "c3"], 2)
      assert c1.dispatch_state == "dispatched" and c2.dispatch_state == "dispatched"
      assert c3.dispatch_state == "proposed"

      assert {:error, :fence_required} =
               TurnStorage.pause_uncertain(actor, turn.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 step_id: c1.id,
                 generation: 0
               })

      assert {:ok, %{turn: paused, aborted: row}} =
               TurnStorage.pause_uncertain(actor, turn.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: turn.fence,
                 step_id: c1.id,
                 generation: 0,
                 reason: "the worker died"
               })

      assert paused.status == "paused"
      assert paused.window_upto_seq == row.seq
      assert row.kind == "turn_aborted"

      assert %{"covers" => covers} = Threads.payload(row)
      assert Enum.sort(Enum.map(covers, & &1["step_id"])) == Enum.sort([c1.id, c2.id])
      assert Enum.all?(covers, &(&1["generation"] == 0))

      {:ok, steps} = TurnStorage.steps(actor, turn.id)

      assert %{dispatch_state: "uncertain", error: "the worker died"} =
               Enum.find(steps, &(&1.id == c1.id))

      assert %{dispatch_state: "dispatched", cancel_requested_at: %DateTime{}} =
               Enum.find(steps, &(&1.id == c2.id))

      assert %{dispatch_state: "closed", outcome: "skipped"} = Enum.find(steps, &(&1.id == c3.id))

      assert TurnStorage.unacknowledged_episode?(actor, turn.id)
      assert TurnStorage.restricted?(actor, turn.id)

      # A sibling settled after the boundary is covered already: a mark, no second row.
      assert {:ok, _} =
               TurnStorage.mark_step_uncertain(actor, c2.id, "cancelled", %{
                 fence: paused.fence,
                 generation: 0
               })

      rows = Threads.messages(actor, thread.id)
      assert [_] = Enum.filter(rows, &(&1.kind == "turn_aborted"))

      # The sender's next line past the boundary acknowledges it.
      {:ok, _} =
        TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: actor.user_id, sent_by: "person", content: "go on"},
          steer_turn_id: turn.id
        })

      refute TurnStorage.unacknowledged_episode?(actor, turn.id)
      assert TurnStorage.restricted?(actor, turn.id)
      assert TurnStorage.steer_pending?(actor, turn.id)
    end

    test "a running turn a dead runner left with an uncovered uncertainty is set down paused, under this server",
         %{actor: actor, thread: thread} do
      %{turn: turn} = accept_turn!(actor, thread, "@aqua go")
      turn = start!(actor, turn)
      [c1, c2] = dispatched!(actor, turn, ["c1", "c2"], 2)

      # A mark alone, as a sibling's, with no covering row.
      {:ok, _} =
        TurnStorage.mark_step_uncertain(actor, c1.id, "lost", %{
          fence: turn.fence,
          generation: 0
        })

      assert TurnStorage.unacknowledged_episode?(actor, turn.id)

      assert {:ok, paused} =
               TurnStorage.pause_recovered(actor, turn.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 content: "restarted",
                 fence: turn.fence
               })

      assert paused.status == "paused" and paused.fence != turn.fence
      assert paused.recovery_attempts == turn.recovery_attempts
      assert paused.runner_id == Arca.Test.SuiteBoot.activation()

      {:ok, steps} = TurnStorage.steps(actor, turn.id)
      # A dispatched replay-safe read has nothing to judge: it closes, uncovered.
      assert %{dispatch_state: "closed", outcome: "error"} = Enum.find(steps, &(&1.id == c2.id))

      [row] =
        Enum.filter(
          Threads.messages(actor, thread.id),
          &(&1.kind == "turn_aborted")
        )

      assert paused.window_upto_seq == row.seq

      covered =
        row |> Threads.payload() |> Map.fetch!("covers") |> Enum.map(& &1["step_id"])

      assert covered == [c1.id]

      # Resumable on its person's word.
      assert {:ok, %{status: "running"}} =
               TurnStorage.resume(actor, turn.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1,
                 fence: paused.fence
               })
    end
  end
end
