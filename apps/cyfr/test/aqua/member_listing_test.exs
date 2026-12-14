# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.MemberListingTest do
  @moduledoc """
  A member offered `tools.list` reads, when it calls it, the tools its
  turn was handed and nothing else: each catalogued tool by the actions
  offered of it, never the catalog's whole listing, and the gate is not
  asked. What a model is shown is Aqua's to control.
  """

  use ExUnit.Case, async: false

  alias Aqua.Tape
  alias Cyfr.Test.{AthanorFixture, ScriptedWorker}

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
    ScriptedWorker.fresh_limits!(ctx, [@model, "r:local.files", "r:local.http"])
    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    {:ok, ctx: %{ctx | origin: :interactive}, thread: thread}
  end

  test "a member's tools.list names only the tools it is offered, each by its offered actions",
       %{ctx: ctx, thread: thread} do
    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "update",
        "name" => "aqua",
        "tools_add" => ["tools.list"]
      })

    {:ok, soul} = Aqua.Files.Agent.get(ctx, "aqua")

    offered =
      for key <- soul.tools, [tool, action] <- [String.split(key, ".", parts: 2)], reduce: %{} do
        acc -> Map.update(acc, tool, [action], &[action | &1])
      end

    script!([
      calls([
        {"c1", "tools", %{"action" => "list"}},
        {"c2", "tools", %{"action" => "list", "entry_ref" => "r:x"}}
      ]),
      reply("listed")
    ])

    turn = accept!(ctx, thread, "what tools are there")
    assert :completed = Task.await(run(ctx, turn), 60_000)

    assert %{outcome: "ok", content: content} = step_result(ctx, turn, "c1")
    assert %{"tools" => [_ | _] = listed} = Jason.decode!(content)

    for %{"name" => name, "inputSchema" => schema} <- listed, name != "ui" do
      assert Map.has_key?(offered, name), "#{name} is listed and not offered"

      case get_in(schema, ["properties", "action", "enum"]) do
        nil -> :ok
        actions -> assert actions -- offered[name] == [], "#{name} lists #{inspect(actions)}"
      end
    end

    assert %{"inputSchema" => %{"properties" => %{"action" => %{"enum" => ["list"]}}}} =
             Enum.find(listed, &(&1["name"] == "tools"))

    # A preview of another reagent's view is not a member's to read.
    assert %{outcome: "error", content: refused} = step_result(ctx, turn, "c2")
    assert refused =~ "tools.list takes no arguments: it lists the tools this member is offered"
  end

  # ---------------------------------------------------------------------------

  defp accept!(ctx, thread, text) do
    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: text},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    turn
  end

  defp run(ctx, turn), do: Task.async(fn -> Aqua.Loop.run(ctx: ctx, turn_id: turn.id) end)

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @model, script: items})

  # The outcome a call's step closed with and the text its result row holds.
  defp step_result(ctx, turn, call_id) do
    {:ok, steps} = Tape.steps(ctx, turn)
    step = Enum.find(steps, &String.ends_with?(&1.idempotency_key || "", ":" <> call_id))
    {:ok, result} = Tape.message(ctx, step.result_message_id)
    %{outcome: step.outcome, content: result.content}
  end

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }

  defp calls(blocks) do
    %{
      "content" =>
        Enum.map(blocks, fn {id, name, args} ->
          %{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}
        end),
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 20, "output_tokens" => 8}
    }
  end
end
