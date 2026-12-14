# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ScrollRevisionTurnTest do
  # A turn changes a scroll as the person's editor does, over the revision
  # it read: what `aqua.skill_get` hands the model carries the revision
  # (`content_digest`) that `aqua.skill_update` names. The model was
  # handed the scroll's body and files alone, so no turn could change a
  # scroll (the walk's S29, the review of pull request 1161).
  use ExUnit.Case, async: false

  import Prima.Test.Wait
  alias Aqua.{Runner, Tape}
  alias Cyfr.Test.ScriptedWorker

  @model "r:local.openai"
  @helper "helper-two"

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()
    {ctx, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    athanor = Sanctum.Test.People.athanor!(user)
    ctx = %{ctx | athanor_id: athanor.id, origin: :interactive}
    actor = Sanctum.Context.actor(ctx)
    Cyfr.Test.SeedBundle.lay!(~w(openai files http))
    Cyfr.Test.Sandbox.stop_work_on_exit()
    {:ok, _} = Sanctum.Provisioning.provision(ctx.instance, athanor, ctx)
    :ok = Aqua.Files.Seed.ensure(ctx)
    Sanctum.TestContext.key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-test"})
    ScriptedWorker.fresh_limits!(ctx, [@model, "r:local.files", "r:local.http"])

    :ok =
      Arca.put(
        actor,
        Aqua.Files.Path.crew_file(@helper),
        "---\ntitle: helper-two\ndescription: Writes.\navoid: Building.\n" <>
          "brain_ref: #{@model}\nmodel: claude-sonnet-5-5\n---\n"
      )

    {:ok, _} = Aqua.Files.Index.sync(ctx)
    {:ok, daily} = Arca.Test.Days.thread(actor)
    start_supervised!({ScriptedWorker, ref: @model})
    {:ok, ctx: ctx, actor: actor, daily: daily}
  end

  defp send_daily(ctx, daily, text) do
    {:ok, %{turn_id: turn}} = Runner.send_message(ctx, daily.id, text, :no_chat, [])
    turn
  end

  defp completed(turn, ctx) do
    wait_until(fn -> match?({:ok, %{status: "completed"}}, Tape.turn(ctx, turn)) end, 15_000)
  end

  defp call(id, name, args) do
    %{
      "content" => [%{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}],
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }
  end

  defp reply do
    %{
      "content" => [%{"type" => "text", "text" => "Understood."}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }
  end

  test "a turn reads a scroll's revision and changes the scroll over it", %{
    ctx: ctx,
    daily: daily
  } do
    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "skill_create",
        "name" => "mine:ivy",
        "description" => "Climb",
        "content" => "Climb walls."
      })

    {:ok, %{"content_digest" => read}} =
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "skill_get", "name" => "mine:ivy"})

    get = call("r1", "aqua", %{"action" => "skill_get", "name" => "mine:ivy"})

    change =
      call("u1", "aqua", %{
        "action" => "skill_update",
        "name" => "mine:ivy",
        "content" => "Climb higher.",
        "expected_digest" => read
      })

    :ok = ScriptedWorker.script([get, change, reply()])
    send_daily(ctx, daily, "Change ivy.") |> completed(ctx)

    [_first, after_read | _] =
      for %{input: %{"args" => %{"request" => %{"messages" => messages}}}} <-
            ScriptedWorker.calls(),
          do: Jason.encode!(messages)

    assert after_read =~ "Climb walls."
    assert after_read =~ read
    assert {:ok, %{body: "Climb higher."}} = Aqua.Files.Packs.skill(ctx, "mine:ivy")
  end

  # What the loop frames of a scroll read (`Aqua.Loop`'s scroll frame: its
  # name, body, files and content_digest) is what `aqua.skill_get`'s
  # "scroll" entry requires: handed the least answer that entry allows,
  # the model is still handed the body and the revision to change it over.
  test "a scroll read answered its least answer hands the model its body and its revision", %{
    ctx: ctx,
    daily: daily
  } do
    [tool] = Aqua.Providers.Aqua.tools()
    op = Enum.find(tool.operations, &(&1.action == "skill_get"))

    %{content: body, content_digest: revision} =
      least = Prima.Operation.example_answer(op, "scroll", :least)

    assert Enum.sort(Map.keys(least)) ==
             Enum.sort(
               [:name, :title, :description, :format, :content, :resources, :kept] ++
                 [:content_digest]
             )

    :ok =
      ScriptedWorker.script([
        call("r1", "aqua", %{"action" => "skill_get", "name" => "mine:ivy"}),
        reply()
      ])

    Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Aqua, %{"aqua.skill_get" => "scroll"}, fn ->
      send_daily(ctx, daily, "Read ivy.") |> completed(ctx)
    end)

    [_first, after_read | _] =
      for %{input: %{"args" => %{"request" => %{"messages" => messages}}}} <-
            ScriptedWorker.calls(),
          do: Jason.encode!(messages)

    # The scroll's frame the model reads: its name, then its body, and the
    # revision a change names.
    [text] =
      for text <- strings(Jason.decode!(after_read)), String.contains?(text, revision), do: text

    assert text =~ ~s(scroll "#{least.name}"⟧\n#{body}\n\n)
    assert text =~ ~s(expected_digest "#{revision}")
    refute text =~ "The scroll's files:"
  end

  defp strings(map) when is_map(map), do: strings(Map.values(map))
  defp strings(list) when is_list(list), do: Enum.flat_map(list, &strings/1)
  defp strings(text) when is_binary(text), do: [text]
  defp strings(_other), do: []
end
