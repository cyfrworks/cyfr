# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.TurnAskTest do
  @moduledoc """
  A turn whose soul's tools ask first (`tools_mode: manual`, the
  authority's `ask`) calls a tool its list names only once its person
  said so, whatever the loop decided: the gate refuses the call before the
  transition charges anything, and admits it under a standing "always"
  for its `tool <key>` line, or under an allowed question of the call's
  own step, which admits that step's call alone. The turn's own start of
  its program brain,
  its admission step, asks nothing; a turn that does not ask is admitted
  as before.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Prima.Refusal
  alias Sanctum.{Catalog, Gate.Probe}

  @key "typed_probe.empty"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    ctx = Sanctum.TestContext.local(:api)
    {:ok, ctx: ctx, lineage: running_turn!(ctx)}
  end

  # A turn of the context's person running at its fence under the
  # athanor's current generation, with one step of its own, and the
  # lineage the host stamps on that step's calls.
  defp running_turn!(ctx) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "hello"},
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

    {1, _} =
      Arca.Repo.update_all(
        from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [status: "running", athanor_generation: grant.generation]
      )

    {:ok, step} = Arca.TurnStorage.put_step(actor, turn.id, %{kind: "model", fence: turn.fence})

    %{turn_id: turn.id, fence: turn.fence, step_id: step.id, thread_id: thread.id}
  end

  defp authority(mode), do: Prima.Authority.turn("agent:local.aqua", [@key], [], mode)

  defp chain(ctx, authority, lineage) do
    Catalog.with_providers([Probe.Typed], fn ->
      Sanctum.Gate.call_in_chain(
        "typed_probe",
        Sanctum.Context.enter_guest(ctx),
        %{"action" => "empty"},
        authority,
        lineage: lineage
      )
    end)
  end

  test "under ask, a listed tool's call with no answer is refused at admission, charging nothing",
       %{ctx: ctx, lineage: lineage} do
    authority = authority(:manual)

    assert {:error, %Refusal{stage: :admission, reason: {:tool_unanswered, @key}} = refusal} =
             chain(ctx, authority, lineage)

    assert refusal.class == :forbidden
    assert refusal.message =~ @key
    assert Sanctum.TestContext.invoke_budget(authority).in_flight == 0
  end

  test "a turn that does not ask runs the same call", %{ctx: ctx, lineage: lineage} do
    assert {:ok, _received} = chain(ctx, authority(:automatic), lineage)
  end

  test "the turn's admission step, its program brain's own start, asks nothing",
       %{ctx: ctx, lineage: lineage} do
    {:ok, admission} =
      Arca.TurnStorage.put_step(Sanctum.Context.actor(ctx), lineage.turn_id, %{
        kind: "model",
        fence: lineage.fence,
        idempotency_key: Arca.TurnStorage.admission_key(lineage.turn_id)
      })

    assert {:ok, _received} =
             chain(ctx, authority(:manual), %{lineage | step_id: admission.id})
  end

  test "a standing always for the tool's line, the soul asking with the person's Aqua as " <>
         "its caller, admits the call",
       %{ctx: ctx, lineage: lineage} do
    {:ok, soul} = Prima.EntryRef.parse(Prima.AgentRef.soul_ref())

    {:ok, _always} =
      Arca.Questions.put_standing(
        Sanctum.Context.actor(ctx),
        %{
          publisher: soul.namespace,
          kind: soul.kind,
          name: soul.name,
          line: Prima.Question.Line.encode({:tool, @key}),
          caller: Prima.Question.Caller.encode({:agent, Prima.AgentRef.soul_name()}),
          effect: "allow",
          until: nil,
          declaration_digest:
            Sanctum.Questions.line_digest(Prima.Question.Line.encode({:tool, @key}))
        },
        verify: fn -> :ok end
      )

    assert {:ok, _received} = chain(ctx, authority(:manual), lineage)
  end

  test "the step's own question answered this time only admits that step's call; " <>
         "the turn's next step asks again",
       %{ctx: ctx, lineage: lineage} do
    authority = authority(:manual)
    line = {:tool, @key}

    step = %{
      turn_id: lineage.turn_id,
      step_id: lineage.step_id,
      deadline: DateTime.add(DateTime.utc_now(), 600, :second)
    }

    request = %{
      line: line,
      summary: "Run #{@key}",
      operation: @key,
      masked: false,
      request_digest: String.duplicate("a", 64)
    }

    # Asked of the turn's person signed in and watching, so the question
    # waits on its card.
    {person, _user} = Sanctum.TestContext.person!(ctx)

    assert {:pending, ref} =
             Sanctum.Questions.ask_step(%{person | origin: :interactive}, step, request)

    assert {:error, %Refusal{reason: {:tool_unanswered, @key}}} =
             chain(ctx, authority, lineage)

    # Answered this time only: the question allowed, no standing answer.
    assert {:ok, %{state: "allowed"}} =
             Arca.Questions.answer(Sanctum.Context.actor(person), ref, "allowed", nil,
               verify: fn -> :ok end
             )

    assert {:ok, _received} = chain(ctx, authority, lineage)

    {:ok, next} =
      Arca.TurnStorage.put_step(Sanctum.Context.actor(ctx), lineage.turn_id, %{
        kind: "model",
        fence: lineage.fence
      })

    assert {:error, %Refusal{reason: {:tool_unanswered, @key}}} =
             chain(ctx, authority, %{lineage | step_id: next.id})
  end
end
