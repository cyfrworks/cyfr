# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ShareOfferTest do
  @moduledoc """
  A turn's offer to share one of the person's tinctures with a shared
  thread, or with everyone on this CYFR when it names none,
  `aqua.share_offer`: a turn's own call alone offers, it shares, confirms
  and writes nothing, and the loop keeps the tincture and the thread, if
  any, on its result row, `proposed`, for the person's own sheet to share
  on their confirm. The tincture is one installed in the person's athanor
  and a thread one the person sits in; any other is not found, so an Aqua
  never offers another athanor's tincture nor names a chat its person is
  not in.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Aqua.Tape
  alias Cyfr.Test.{AthanorFixture, ScriptedWorker, ShareFixtures}
  alias Sanctum.SharedThreads

  @model "r:local.openai"

  setup_all do
    fixture =
      AthanorFixture.prepare!(
        reagents: ~w(openai files http),
        mode: :ready,
        person: :loop,
        mark_provisioned: true
      )

    {:ok, athanor_fixture: fixture}
  end

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(Map.take(tags, [:ownership_timeout, :timeout]))
    ctx = AthanorFixture.checkout!(tags.athanor_fixture)
    ScriptedWorker.fresh_limits!(ctx, [@model])
    {:ok, own} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))

    # Otto, a person of their own athanor: a chat seating both, and a chat
    # of Otto's alone.
    otto = ShareFixtures.person!("Otto")
    {:ok, plans} = SharedThreads.create(ctx.instance, ctx.user_id, "Plans")

    {:ok, :added} =
      SharedThreads.add(ctx.instance, ctx.user_id, plans.id, user_id: otto.user.id)

    {:ok, theirs} = SharedThreads.create(ctx.instance, otto.user.id, "Theirs")

    # The person's tincture ledger, and Otto's board, which the person's
    # athanor has not installed.
    Cyfr.Test.SeedBundle.isolate_from!(Application.fetch_env!(:arca, :seed_path))
    install!(ctx, "ledger")
    install!(otto.ctx, "board")

    {:ok, ctx: ctx, own: own, plans: plans, theirs: theirs}
  end

  test "a turn's offer completes with its row proposed, naming the tincture and the thread, " <>
         "and makes no share and writes nothing in the chat",
       %{ctx: ctx, own: own, plans: plans} do
    {:ok, lines} = SharedThreads.messages(ctx.instance, ctx.user_id, plans.id)
    turn = accept!(ctx, own, "share my ledger with Plans")

    start_supervised!(
      {ScriptedWorker,
       ref: @model,
       script: [
         calls([
           {"offer-1", "aqua",
            %{"action" => "share_offer", "tincture" => "t:local.ledger", "thread" => plans.id}}
         ]),
         reply("It waits in this thread for you.")
       ]}
    )

    assert :completed =
             Task.async(fn -> Aqua.Loop.run(ctx: ctx, turn_id: turn.id) end)
             |> Task.await(60_000)

    [row] =
      from(m in Arca.Schemas.Message,
        where: m.athanor_id == ^ctx.athanor_id and m.thread_id == ^own.id,
        where: m.turn_id == ^turn.id and m.kind == "tool_result"
      )
      |> Arca.Repo.all()

    assert row.status == "proposed"

    assert Jason.decode!(row.payload)["proposal"] == %{
             "share" => %{"tincture" => "t:local.ledger", "thread" => plans.id}
           }

    {:ok, steps} = Tape.steps(ctx, turn)

    assert for(
             %{kind: kind} = step <- steps,
             kind != "model",
             do: {step.tool, step.action, step.outcome}
           ) ==
             [{"aqua", "share_offer", "ok"}]

    # No share of any kind was made, and the chat holds no new line.
    # arca:unscoped-ok a test counts every share its own offer could have made
    assert Arca.Repo.aggregate(from(s in "shares", select: s.id), :count) == 0
    assert {:ok, ^lines} = SharedThreads.messages(ctx.instance, ctx.user_id, plans.id)
  end

  test "a turn's offer that names no thread completes with its row proposed for everyone, " <>
         "naming the tincture alone, and makes no share",
       %{ctx: ctx, own: own} do
    turn = accept!(ctx, own, "share my ledger with everyone")

    start_supervised!(
      {ScriptedWorker,
       ref: @model,
       script: [
         calls([
           {"offer-1", "aqua", %{"action" => "share_offer", "tincture" => "t:local.ledger"}}
         ]),
         reply("It waits in this thread for you.")
       ]}
    )

    assert :completed =
             Task.async(fn -> Aqua.Loop.run(ctx: ctx, turn_id: turn.id) end)
             |> Task.await(60_000)

    [row] =
      from(m in Arca.Schemas.Message,
        where: m.athanor_id == ^ctx.athanor_id and m.thread_id == ^own.id,
        where: m.turn_id == ^turn.id and m.kind == "tool_result"
      )
      |> Arca.Repo.all()

    assert row.status == "proposed"

    assert Jason.decode!(row.payload)["proposal"] == %{
             "share" => %{"tincture" => "t:local.ledger"}
           }

    # arca:unscoped-ok a test counts every share its own offer could have made
    assert Arca.Repo.aggregate(from(s in "shares", select: s.id), :count) == 0
  end

  test "a version of the reference is dropped: the offer names the tincture", %{
    ctx: ctx,
    plans: plans
  } do
    assert {:ok, %{offered: "t:local.ledger", thread: thread}} =
             offer(ctx, "t:local.ledger:1.0.0", plans.id, turn!(ctx))

    assert thread == plans.id
  end

  # Each offer is held to the entry its arguments pick
  # (`Prima.Operation`'s `answers`), required fields and all.
  test "an offer to a thread and one to everyone are each their declared entry", %{
    ctx: ctx,
    plans: plans
  } do
    held = &Prima.Test.Answers.assert_answer(Aqua.Providers.Aqua, "aqua", "share_offer", &1, &2)
    lineage = turn!(ctx)

    held.("thread", offer(ctx, "t:local.ledger", plans.id, lineage))
    held.("everyone", offer(ctx, "t:local.ledger", nil, lineage))
  end

  # The loop's proposal from an offer reads only what the offer's entry
  # requires: handed the least answer of either entry, the turn's row is
  # proposed with the tincture and, for a thread, the thread.
  for entry <- ["thread", "everyone"] do
    test "a turn's offer answered the least #{entry} answer still proposes the share", %{
      ctx: ctx,
      own: own,
      plans: plans
    } do
      entry = unquote(entry)
      args = %{"action" => "share_offer", "tincture" => "t:local.ledger"}
      args = if entry == "thread", do: Map.put(args, "thread", plans.id), else: args
      turn = accept!(ctx, own, "share the ledger")

      start_supervised!(
        {ScriptedWorker,
         ref: @model, script: [calls([{"offer-1", "aqua", args}]), reply("It waits here.")]}
      )

      Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Aqua, %{"aqua.share_offer" => entry}, fn ->
        assert :completed =
                 Task.async(fn -> Aqua.Loop.run(ctx: ctx, turn_id: turn.id) end)
                 |> Task.await(60_000)
      end)

      [row] =
        from(m in Arca.Schemas.Message,
          where: m.athanor_id == ^ctx.athanor_id and m.thread_id == ^own.id,
          where: m.turn_id == ^turn.id and m.kind == "tool_result"
        )
        |> Arca.Repo.all()

      assert row.status == "proposed"
      op = Enum.find(Aqua.Providers.Aqua.definition().operations, &(&1.action == "share_offer"))
      answered = Prima.Operation.example_answer(op, entry, :least)

      expected =
        Prima.MapUtil.put_present(%{"tincture" => answered.offered}, "thread", answered[:thread])

      assert Jason.decode!(row.payload)["proposal"] == %{"share" => expected}
    end
  end

  test "a tincture the person's athanor has not installed is not found, and so is another " <>
         "kind's reference",
       %{ctx: ctx, plans: plans} do
    lineage = turn!(ctx)

    for reference <- ["t:local.board", "t:local.nothing", "r:local.ledger", "ledger"],
        thread <- [plans.id, nil] do
      assert offer(ctx, reference, thread, lineage) ==
               {:error, {:not_found, "Tincture", reference}},
             "#{reference} #{inspect(thread)}"
    end
  end

  test "a chat the person holds no seat in is not found, and so is the turn's own thread", %{
    ctx: ctx,
    own: own,
    theirs: theirs
  } do
    lineage = turn!(ctx)

    for id <- [theirs.id, own.id, lineage.thread_id] do
      assert offer(ctx, "t:local.ledger", id, lineage) == {:error, {:not_found, "Thread", id}}
    end
  end

  test "an external call is unknown_action, a page's step through the turn is " <>
         "propose_not_a_turn, and a turn not running offers nothing",
       %{ctx: ctx, plans: plans} do
    args = %{"action" => "share_offer", "tincture" => "t:local.ledger", "thread" => plans.id}

    assert {:error,
            %Prima.Refusal{stage: :admission, reason: {:unknown_action, "aqua.share_offer"}}} =
             Sanctum.Gate.call_external("aqua", ctx, args)

    lineage = turn!(ctx)

    assert {:error, :propose_not_a_turn} =
             offer(ctx, "t:local.ledger", plans.id, Map.put(lineage, :called_by_page, true))

    assert {:error, %Prima.Refusal{reason: :calling_turn_not_running}} =
             offer(ctx, "t:local.ledger", plans.id, turn!(ctx, "paused"))

    assert {:ok, %{offered: "t:local.ledger"}} = offer(ctx, "t:local.ledger", plans.id, lineage)

    assert {:error, :propose_not_a_turn} =
             offer(ctx, "t:local.ledger", nil, Map.put(lineage, :called_by_page, true))

    assert {:ok, %{offered: "t:local.ledger"} = everyone} =
             offer(ctx, "t:local.ledger", nil, lineage)

    refute Map.has_key?(everyone, :thread)
  end

  # ---------------------------------------------------------------------------

  # A tincture `name` 1.0.0 of the test's own seed, installed in `ctx`'s
  # athanor as the Compendium page pulls a shipped version.
  defp install!(ctx, name) do
    Arca.Test.UnitFixtures.seed_entry!("t", "local", name, "1.0.0",
      manifest: %{
        "name" => name,
        "version" => "1.0.0",
        "publisher" => "local",
        "tincture" => %{"entry" => "index.html"}
      },
      files: [{"index.html", "<!doctype html><title>#{name}</title>"}]
    )

    {:ok, _pulled} =
      PrismWeb.Ops.call_tool(ctx, "entry/pull", %{"reference" => "t:local.#{name}:1.0.0"})

    :ok
  end

  defp accept!(ctx, thread, text) do
    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: text},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    turn
  end

  defp calls(blocks),
    do: %{
      "content" =>
        Enum.map(blocks, fn {id, name, args} ->
          %{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}
        end),
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 20, "output_tokens" => 8}
    }

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }

  # A turn's call of the offer, with no thread when `thread` is nil.
  defp offer(ctx, tincture, thread, lineage) do
    Sanctum.Gate.call_in_turn(
      "aqua",
      Sanctum.Context.enter_guest(ctx),
      Prima.MapUtil.put_present(
        %{"action" => "share_offer", "tincture" => tincture},
        "thread",
        thread
      ),
      lineage: lineage
    )
  end

  # The lineage of a call a turn of the person's makes itself: the turn, at
  # its fence, the step that made the call and the turn's thread, as the
  # loop stamps it (`Aqua.Loop.Binding`).
  defp turn!(ctx, status \\ "running") do
    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "offer it"},
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

    {1, _} =
      Arca.Repo.update_all(
        from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [status: status, athanor_generation: grant.generation]
      )

    %{turn_id: turn.id, fence: turn.fence, step_id: "step_host", thread_id: thread.id}
  end
end
