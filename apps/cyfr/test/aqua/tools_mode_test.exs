# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ToolsModeTest do
  @moduledoc """
  The soul's `tools_mode` (Q1). Automatic, a listed tool runs as the
  model calls it. Manual, every offered call asks its person first: the
  step's `tool <key>` question (`Sanctum.Questions.ask_step/3`), asked by
  the soul with the person's Aqua as its caller. A watched turn waits on
  the card; "this time" lets that step's call run and the next asks
  again; "always" stands for the next turn; "no" refuses the call. An
  unwatched turn stops at the card, which stays `left`, and "always" lets
  the next fire through. The `ui` event and a program brain's own start
  ask nothing, and a tool switched off is offered in neither mode. A
  switch holds from the next turn: a turn runs under the mode it began
  with. Every call asks, whatever its arguments or its member's title
  hold. At the gate, a turn's call of a listed tool under manual is
  refused without its person's answer, whatever the loop decided.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait, only: [wait_until: 3]

  alias Aqua.Loop.Binding
  alias Aqua.Loop.Binding.Call
  alias Aqua.Loop.Policy
  alias Aqua.Tape
  alias Cyfr.Test.{AthanorFixture, ScriptedWorker}
  alias Prima.Question.Answer

  @model "r:local.openai"
  @keep %{"action" => "keep", "name" => "kept", "content" => "remember this"}
  @list %{"action" => "list"}
  @card_ms 30_000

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

  test "automatic: a listed notes.keep runs as the model calls it, and nothing is asked",
       %{ctx: ctx, thread: thread} do
    script!([calls([{"c1", "notes", @keep}]), reply("kept")])
    turn = accept!(ctx, thread, "keep a note")

    assert :completed = Task.await(run(ctx, turn), 60_000)
    assert %{outcome: "ok"} = step(ctx, turn, "keep")
    assert {:ok, %{content: "remember this"}} = Aqua.Notes.read(ctx, "kept")
    assert questions(ctx) == []
  end

  test "manual: a watched turn's call waits on its card; this time runs that call alone, " <>
         "always stands for the next turn, no refuses",
       %{ctx: ctx, thread: thread} do
    manual!(ctx)

    script!([
      calls([{"c1", "notes", @keep}]),
      calls([{"c2", "notes", @keep}]),
      reply("kept twice"),
      calls([{"c3", "notes", @keep}]),
      calls([{"c4", "notes", @list}]),
      reply("done")
    ])

    turn = accept!(ctx, thread, "keep a note")
    task = run(ctx, turn)

    # The step waits on its card: the soul asks, the person's Aqua calls.
    first = card!(ctx, "tool notes.keep")

    assert %{
             reagent_ref: "agent:local.aqua",
             caller: "agent:aqua",
             turn_id: turn_id,
             state: "open"
           } = first

    assert turn_id == turn.id
    assert {:error, {:not_found, _, _}} = Aqua.Notes.read(ctx, "kept")

    # This time only: that call runs; the turn's next keep asks again.
    assert {:ok, %{state: "allowed"}} = Sanctum.Questions.answer(ctx, first.ref, once("allow"))
    second = card!(ctx, "tool notes.keep", [first.ref])
    assert {:ok, %{content: "remember this"}} = Aqua.Notes.read(ctx, "kept")

    # Always: the call runs, and the next turn's keep asks nothing.
    assert {:ok, %{state: "allowed"}} = Sanctum.Questions.answer(ctx, second.ref, always("allow"))
    assert :completed = Task.await(task, 60_000)
    assert [%{outcome: "ok"}, %{outcome: "ok"}] = steps(ctx, turn, "keep")

    next = accept!(ctx, thread, "keep it again, then list")
    task = run(ctx, next)

    # The keep runs unasked; the list asks, and no refuses it.
    listed = card!(ctx, "tool notes.list", [first.ref, second.ref])
    assert [%{outcome: "ok"}] = steps(ctx, next, "keep")
    assert {:ok, %{state: "denied"}} = Sanctum.Questions.answer(ctx, listed.ref, once("deny"))
    assert :completed = Task.await(task, 60_000)

    assert %{outcome: "denied", error: "Its person said no to notes.list, so it did not run."} =
             step(ctx, next, "list")
  end

  test "manual: a scheduled turn stops at its card, which stays left; always lets the next " <>
         "fire through",
       %{ctx: ctx, thread: thread} do
    manual!(ctx)
    script!([calls([{"c1", "notes", @keep}]), calls([{"c2", "notes", @keep}]), reply("kept")])
    scheduled = %{ctx | origin: :schedule}

    turn = accept!(scheduled, thread, "keep a note")
    assert {:failed, {:tool_unanswered, "notes.keep"}} = Task.await(run(scheduled, turn), 60_000)

    left = card!(ctx, "tool notes.keep")
    assert left.state == "left"
    assert {:error, {:not_found, _, _}} = Aqua.Notes.read(ctx, "kept")
    words = Aqua.Loop.turn_words({:tool_unanswered, "notes.keep"})
    assert %{outcome: "denied", error: ^words} = step(ctx, turn, "keep")

    assert {:ok, %{state: "allowed"}} = Sanctum.Questions.answer(ctx, left.ref, always("allow"))

    # The next fire's keep is answered by the standing always, nothing left.
    fired = accept!(scheduled, thread, "keep a note")
    assert :completed = Task.await(run(scheduled, fired), 60_000)
    assert {:ok, %{content: "remember this"}} = Aqua.Notes.read(ctx, "kept")
    covered = card!(ctx, "tool notes.keep", [left.ref])
    assert %{state: "allowed", turn_id: fired_id} = covered
    assert fired_id == fired.id
  end

  test "the ui event and a program brain's own start ask nothing; a tool switched off is " <>
         "offered in neither mode" do
    offered = %{"notes.keep" => "offered", "browser.open" => "off"}
    ui = %Call{kind: :ui, tool: "ui", action: "ui.navigate", args: %{}}
    keep = %Call{kind: :catalog, tool: "notes", action: "keep", args: @keep}
    off = %Call{kind: :catalog, tool: "browser", action: "open", args: %{}}

    assert Policy.decide(ui, offered, tools_mode: :manual) == :run
    assert Policy.decide(keep, offered, tools_mode: :manual, host_start: true) == :run
    assert Policy.decide(keep, offered, tools_mode: :manual) == {:ask, "notes.keep", :run}
    assert Policy.decide(keep, offered, tools_mode: :automatic) == :run

    for mode <- [:automatic, :manual],
        do: assert({:deny, _turned_off} = Policy.decide(off, offered, tools_mode: mode))
  end

  # A switch, like an edit of the tool list, holds from the next turn: a
  # turn runs under the mode it began with.
  test "a switch to manual while an automatic turn runs: that turn's listed call runs " <>
         "unasked, and the next turn's asks",
       %{ctx: ctx, thread: thread} do
    me = self()

    script!([
      {:hold, me},
      calls([{"c1", "notes", @keep}]),
      reply("kept"),
      calls([{"c2", "notes", @list}]),
      reply("listed")
    ])

    turn = accept!(ctx, thread, "keep a note")
    task = run(ctx, turn)

    assert_receive {:scripted_probe, player, _execution_id}, 60_000
    manual!(ctx)
    assert {:ok, %{tools_mode: :manual}} = Aqua.Files.Agent.get(ctx, "aqua")
    send(player, :continue)

    assert :completed = Task.await(task, 60_000)
    assert %{outcome: "ok"} = step(ctx, turn, "keep")
    assert {:ok, %{content: "remember this"}} = Aqua.Notes.read(ctx, "kept")
    assert questions(ctx) == []

    next = accept!(ctx, thread, "list my notes")
    task = run(ctx, next)
    listed = card!(ctx, "tool notes.list")
    assert {:ok, %{state: "allowed"}} = Sanctum.Questions.answer(ctx, listed.ref, once("allow"))
    assert :completed = Task.await(task, 60_000)
  end

  # Every call asks, whatever its arguments and the member's title hold:
  # a card's words keep to what the question's rule takes, each character
  # it refuses shown escaped and a summary too long shortened.
  test "manual: a call whose arguments hold format characters, by a member whose title " <>
         "holds one and runs long, asks on a card that shows each escaped",
       %{ctx: ctx, thread: thread} do
    zwj = <<0x200D::utf8>>
    shy = <<0x00AD::utf8>>
    bom = <<0xFEFF::utf8>>

    content =
      "remember " <>
        <<0x1F469::utf8>> <> zwj <> <<0x1F4BB::utf8>> <> ", co" <> shy <> "op, " <> bom <> "this"

    manual!(ctx, "Aqua" <> zwj <> String.duplicate("q", 220))

    script!([calls([{"c1", "notes", %{@keep | "content" => content}}]), reply("kept")])
    turn = accept!(ctx, thread, "keep a note")
    task = run(ctx, turn)

    card = card!(ctx, "tool notes.keep")

    for unit <- ~w(200D 00AD FEFF), do: assert(card.operation =~ "\\" <> "u" <> unit)
    refute card.operation =~ ~r/\p{Cf}/u
    assert card.summary =~ ~r/\AAqua\\u200Dq+… asks to call notes\.keep\z/u
    assert length(String.codepoints(card.summary)) == 200

    assert {:ok, %{state: "allowed"}} = Sanctum.Questions.answer(ctx, card.ref, once("allow"))
    assert :completed = Task.await(task, 60_000)
    assert %{outcome: "ok"} = step(ctx, turn, "keep")
  end

  test "a switch of tools_mode moves the soul's capability digest, as an edit of its tools does",
       %{ctx: ctx} do
    {:ok, automatic} = Aqua.Files.Agent.get(ctx, "aqua")
    manual!(ctx)
    {:ok, manual} = Aqua.Files.Agent.get(ctx, "aqua")

    assert {automatic.tools_mode, manual.tools_mode} == {:automatic, :manual}

    refute Aqua.Files.Agent.capability_digest(automatic) ==
             Aqua.Files.Agent.capability_digest(manual)

    assert Aqua.Loop.Turn.authority(manual.tools, [], manual.tools_mode).ask
    refute Aqua.Loop.Turn.authority(automatic.tools, [], automatic.tools_mode).ask
  end

  # The gate decides a turn's call under manual on its own, whatever the
  # loop decided: dispatched with no answer for its step, a listed tool is
  # refused.
  test "at the gate, a turn's call of a listed tool under manual with no answer for its step " <>
         "is refused",
       %{ctx: ctx, thread: thread} do
    manual!(ctx)
    {:ok, soul} = Aqua.Files.Agent.get(ctx, "aqua")
    turn = running!(ctx, thread)

    {:ok, step} =
      Arca.TurnStorage.put_step(Sanctum.Context.actor(ctx), turn.id, %{
        kind: "model",
        fence: turn.fence
      })

    dispatch = %{
      ctx: Sanctum.Context.enter_guest(ctx),
      authority: Aqua.Loop.Turn.authority(soul.tools, [], soul.tools_mode),
      turn: turn,
      step: %{id: step.id, generation: step.generation}
    }

    {:ok, keep} = Binding.resolve("notes.keep", @keep)

    assert {:error, %Prima.Refusal{reason: {:tool_unanswered, "notes.keep"}}} =
             Binding.dispatch(keep, dispatch)

    assert {:error, {:not_found, _, _}} = Aqua.Notes.read(ctx, "kept")
  end

  # ---------------------------------------------------------------------------

  # The soul's file with `tools_mode: manual` beside its tools, under
  # `title`.
  defp manual!(ctx, title \\ "Aqua") do
    actor = Sanctum.Context.actor(ctx)
    {:ok, bytes} = Arca.get(actor, Aqua.Files.Path.soul_file())
    held = String.replace(bytes, "title: Aqua\n", "title: #{title}\ntools_mode: manual\n")
    refute held == bytes
    :ok = Arca.put(actor, Aqua.Files.Path.soul_file(), held)
  end

  defp accept!(ctx, thread, text) do
    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: text},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    turn
  end

  # A turn of the context's person running at its fence under the
  # athanor's current generation, as the loop starts one, its row read
  # back.
  defp running!(ctx, thread) do
    import Ecto.Query, only: [from: 2]

    turn = accept!(ctx, thread, "keep a note")
    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

    {1, _} =
      Arca.Repo.update_all(
        from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [status: "running", athanor_generation: grant.generation]
      )

    {:ok, running} = Tape.turn(ctx, turn.id)
    running
  end

  defp run(ctx, turn), do: Task.async(fn -> Aqua.Loop.run(ctx: ctx, turn_id: turn.id) end)

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @model, script: items})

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

  defp steps(ctx, turn, action) do
    {:ok, steps} = Tape.steps(ctx, turn)
    for %{action: ^action} = step <- steps, do: step
  end

  defp step(ctx, turn, action) do
    [step] = steps(ctx, turn, action)
    step
  end

  # The person's questions about the soul's tools, by their rows.
  defp questions(ctx) do
    import Ecto.Query

    from(q in "questions",
      where: q.athanor_id == ^ctx.athanor_id and q.user_id == ^ctx.user_id,
      select: q.ref
    )
    |> Arca.Repo.all()
  end

  # The card of `line` other than `seen`, once it is there.
  defp card!(ctx, line, seen \\ []) do
    wait_until(fn -> card(ctx, line, seen) != nil end, @card_ms, "the #{line} card")
    card(ctx, line, seen)
  end

  defp card(ctx, line, seen) do
    Enum.find_value(questions(ctx), fn ref ->
      with false <- ref in seen,
           {:ok, %{line: ^line} = row} <- Arca.Questions.get(Sanctum.Context.actor(ctx), ref),
           do: row,
           else: (_ -> nil)
    end)
  end

  defp once(effect), do: elem(Answer.decode(%{"effect" => effect, "lasts" => "once"}), 1)
  defp always(effect), do: elem(Answer.decode(%{"effect" => effect, "lasts" => "always"}), 1)
end
