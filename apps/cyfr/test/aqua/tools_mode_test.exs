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
  switch holds from the next call of a running turn, both ways. Every call asks, whatever its arguments or its member's title
  hold.
  """

  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]
  import Prima.Test.Wait, only: [wait_until: 3]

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

    # The thread says so, once, in the server's voice.
    assert [
             "Aqua stopped at a question: it wanted to use the tool notes.keep. Its card went " <>
               "to your screens in CYFR, where you answer it."
           ] =
             for(
               %{kind: "system", turn_id: id} = row <-
                 Arca.ThreadStorage.messages(Sanctum.Context.actor(ctx), thread.id),
               id == turn.id,
               do: row.content
             )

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

  test "a switch to manual while an automatic turn runs: what ran is done, and that turn's " <>
         "next call asks",
       %{ctx: ctx, thread: thread} do
    script!([
      calls([{"c1", "notes", @keep}]),
      {:hold, self()},
      calls([{"c2", "notes", @list}]),
      reply("listed")
    ])

    turn = accept!(ctx, thread, "keep a note, then list")
    task = run(ctx, turn)

    assert_receive {:scripted_probe, player, _execution_id}, 60_000
    assert %{outcome: "ok"} = step(ctx, turn, "keep")
    manual!(ctx)
    send(player, :continue)

    listed = card!(ctx, "tool notes.list")
    assert questions(ctx) == [listed.ref]
    assert {:ok, %{state: "allowed"}} = Sanctum.Questions.answer(ctx, listed.ref, once("allow"))
    assert :completed = Task.await(task, 60_000)
    assert %{outcome: "ok"} = step(ctx, turn, "list")
  end

  test "a switch to automatic while a manual turn runs: the card already up stays until it " <>
         "is answered, and that turn's next call runs unasked",
       %{ctx: ctx, thread: thread} do
    manual!(ctx)

    script!([
      calls([{"c1", "notes", @keep}]),
      calls([{"c2", "notes", @list}]),
      reply("listed")
    ])

    turn = accept!(ctx, thread, "keep a note, then list")
    task = run(ctx, turn)
    kept = card!(ctx, "tool notes.keep")
    automatic!(ctx)

    assert {:ok, [%{ref: ref}]} = Sanctum.Questions.pending(ctx)
    assert ref == kept.ref
    assert {:error, {:not_found, _, _}} = Aqua.Notes.read(ctx, "kept")
    assert {:ok, %{state: "allowed"}} = Sanctum.Questions.answer(ctx, kept.ref, once("allow"))

    assert :completed = Task.await(task, 60_000)
    assert %{outcome: "ok"} = step(ctx, turn, "list")
    assert questions(ctx) == [kept.ref]
  end

  test "a soul that cannot be read as a call runs has it ask, never run unasked",
       %{ctx: ctx, thread: thread} do
    script!([{:hold, self()}, calls([{"c1", "notes", @keep}]), reply("kept")])
    turn = accept!(ctx, thread, "keep a note")
    task = run(ctx, turn)
    assert_receive {:scripted_probe, player, _execution_id}, 60_000

    :ok =
      Arca.put(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file(), "---\ntools: 1\n---\n")

    send(player, :continue)
    card = card!(ctx, "tool notes.keep")
    assert {:error, {:not_found, _, _}} = Aqua.Notes.read(ctx, "kept")
    assert {:ok, %{state: "denied"}} = Sanctum.Questions.answer(ctx, card.ref, once("deny"))
    assert :completed = Task.await(task, 60_000)
    assert %{outcome: "denied"} = step(ctx, turn, "keep")
  end

  # Every call asks, whatever its arguments and the member's title hold:
  # a card's words keep to what the question's rule takes, each character
  # it refuses shown escaped and a summary too long shortened.
  # The card's words follow the question's own rule
  # (`Sanctum.Questions.text_rule/0`), whatever it refuses: the title and
  # the arguments hold characters of kinds it refuses and of kinds it
  # takes, so a rule that refuses one more kind still gets its card.
  test "manual: a call whose arguments hold format characters, by a member whose title " <>
         "holds one and runs long, asks on a card that shows each escaped",
       %{ctx: ctx, thread: thread} do
    rule = Sanctum.Questions.text_rule()
    zwj = <<0x200D::utf8>>
    shy = <<0x00AD::utf8>>
    bom = <<0xFEFF::utf8>>
    private = <<0xE000::utf8>> <> <<0xF0000::utf8>>
    controls = <<0x007F::utf8>> <> <<0x0085::utf8>>

    content =
      "remember " <>
        <<0x1F469::utf8>> <> zwj <> <<0x1F4BB::utf8>> <> ", co" <> shy <> "op, " <> bom <> "this"

    content = content <> ", " <> private <> <<0x0378::utf8>> <> controls

    manual!(ctx, "Aqua" <> zwj <> private <> String.duplicate("q", 220))

    script!([calls([{"c1", "notes", %{@keep | "content" => content}}]), reply("kept")])
    turn = accept!(ctx, thread, "keep a note")
    task = run(ctx, turn)

    card = card!(ctx, "tool notes.keep")

    for unit <- ~w(200D 00AD FEFF 007F 0085), do: assert(card.operation =~ "\\" <> "u" <> unit)
    refute card.operation =~ rule.operation_refuses
    refute card.summary =~ rule.summary_refuses
    assert String.starts_with?(card.summary, "Aqua\\u200D")
    assert String.ends_with?(card.summary, "q… asks to call notes.keep")
    assert length(String.codepoints(card.summary)) == rule.summary_max

    assert {:ok, %{state: "allowed"}} = Sanctum.Questions.answer(ctx, card.ref, once("allow"))
    assert :completed = Task.await(task, 60_000)
    assert %{outcome: "ok"} = step(ctx, turn, "keep")
  end

  test "a switch of tools_mode leaves the soul's capability digest, so no turn it finds running " <>
         "reads as an agent that moved",
       %{ctx: ctx} do
    {:ok, automatic} = Aqua.Files.Agent.get(ctx, "aqua")
    manual!(ctx)
    {:ok, manual} = Aqua.Files.Agent.get(ctx, "aqua")

    assert {automatic.tools_mode, manual.tools_mode} == {:automatic, :manual}

    assert Aqua.Files.Agent.capability_digest(automatic) ==
             Aqua.Files.Agent.capability_digest(manual)
  end

  test "a turn's end closes its step's open card in its one terminal write: a failure ends " <>
         "it, one past its deadline is left, and its thread's deletion ends it, each said to " <>
         "the screens",
       %{ctx: ctx, thread: thread} do
    watched!([:withdrawn, :opened])
    actor = Sanctum.Context.actor(ctx)

    # A failed turn: its open card is ended; one whose deadline passed
    # while its turn ran is left, for always or no.
    failed = running!(ctx, thread)
    {:pending, open} = ask!(ctx, failed, "stp_1")
    {:pending, late} = ask!(ctx, failed, "stp_2")

    past_deadline!(late)

    assert {:ok, %{closed_questions: closed}} =
             Tape.finish(ctx, failed, "failed", %{error: "the model failed"})

    assert Enum.sort(Enum.map(closed, &{&1.ref, &1.state})) ==
             Enum.sort([{open, "ended"}, {late, "left"}])

    assert {:ok, %{state: "ended"}} = Arca.Questions.get(actor, open)
    assert {:ok, %{state: "left"}} = Arca.Questions.get(actor, late)
    assert_receive {:question, :withdrawn, ^open}
    assert_receive {:question, :opened, ^late}

    # The thread's deletion cancels its open turn: the card is ended, and
    # goes with the turn, and its screens hear it withdrawn.
    cancelled = running!(ctx, thread)
    {:pending, card} = ask!(ctx, cancelled, "stp_1")
    assert {:ok, %{cancelled: [ended]}} = Cyfr.Test.Deletion.delete_thread(ctx, thread.id)
    assert [%{ref: ^card, state: "ended"}] = ended.closed_questions
    assert :ok = Aqua.Runner.stop_cancelled(ctx.instance, [ended])
    assert {:error, :not_found} = Arca.Questions.get(actor, card)
    assert_receive {:question, :withdrawn, ^card}
  end

  test "a turn paused with a card open takes the card from its person's screens, where nothing " <>
         "answers it, and goes on asking again on a new card",
       %{ctx: ctx, thread: thread} do
    actor = Sanctum.Context.actor(ctx)
    watched!([:withdrawn])
    manual!(ctx)
    start_supervised!({ScriptedWorker, ref: [@model, "r:local.http"], script: []})

    # Two calls side by side, each on its card; the one allowed is lost,
    # and the other's card is open as the turn is paused.
    ScriptedWorker.script([
      calls([
        {"c1", "http", %{"action" => "get", "url" => "https://example.test/x"}},
        {"c2", "notes", @list}
      ]),
      {:hold, self()}
    ])

    turn = accept!(ctx, thread, "fetch it, and list my notes")
    task = run(ctx, turn)
    get = card!(ctx, "tool http.get")
    %{ref: ref} = card!(ctx, "tool notes.list")

    # An always given before the pause stands through it.
    assert {:ok, _} = Sanctum.Questions.answer(ctx, get.ref, always("allow"))
    assert_receive {:scripted_probe, http, _}, 60_000
    before = standing(ctx)
    assert [%{line: "tool http.get", effect: "allow"}] = before
    Process.exit(http, :kill)
    assert {:paused, :uncertain} = Task.await(task, 60_000)

    assert %{outcome: "skipped"} = step(ctx, turn, "list")
    assert {:ok, %{asks: false}} = Arca.ThreadStorage.get(actor, thread.id)
    assert_receive {:question, :withdrawn, ^ref}
    assert Sanctum.Questions.pending(ctx) == {:ok, []}
    refute ref in waiting(ctx)

    for effect <- ["allow", "deny"], answer <- [once(effect), always(effect)] do
      assert {:error, _ended} = Sanctum.Questions.answer(ctx, ref, answer)
    end

    assert {:ok, %{state: "ended"}} = Arca.Questions.get(actor, ref)
    assert standing(ctx) == before

    # The person's next line continues the turn, which asks anew.
    {:ok, _} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "go on"},
        steer_turn_id: turn.id
      })

    ScriptedWorker.script([calls([{"c3", "notes", @list}]), reply("done")])
    task = continue(ctx, turn, :resume)
    again = card!(ctx, "tool notes.list", [ref])
    assert again.state == "open"
    assert {:ok, %{asks: true}} = Arca.ThreadStorage.get(actor, thread.id)
    assert {:ok, %{state: "allowed"}} = Sanctum.Questions.answer(ctx, again.ref, once("allow"))
    assert :completed = Task.await(task, 60_000)
    assert [%{outcome: "skipped"}, %{outcome: "ok"}] = steps(ctx, turn, "list")
  end

  test "a turn taken over after its loop died keeps its card: its call still waits, and that " <>
         "card's answer runs it, once",
       %{ctx: ctx, thread: thread} do
    actor = Sanctum.Context.actor(ctx)
    manual!(ctx)
    script!([calls([{"c1", "notes", @keep}]), reply("kept")])
    turn = accept!(ctx, thread, "keep a note")
    task = run(ctx, turn)
    %{ref: ref} = card!(ctx, "tool notes.keep")
    kill_waiting!(ctx, task, turn)

    assert {:ok, [{:adopt, _taken}]} =
             Aqua.Runner.RecoveryTable.plan_turn(ctx, thread.id, turn.id)

    assert {:ok, %{state: "open"}} = Arca.Questions.get(actor, ref)
    assert {:ok, [%{ref: ^ref}]} = Sanctum.Questions.pending(ctx)
    assert {:ok, %{asks: true}} = Arca.ThreadStorage.get(actor, thread.id)
    assert %{dispatch_state: "proposed"} = step(ctx, turn, "keep")

    task = continue(ctx, turn, :adopt)
    assert {:ok, %{state: "allowed"}} = Sanctum.Questions.answer(ctx, ref, once("allow"))
    assert :completed = Task.await(task, 60_000)
    assert %{outcome: "ok"} = step(ctx, turn, "keep")
    assert {:ok, %{content: "remember this"}} = Aqua.Notes.read(ctx, "kept")
    assert questions(ctx) == [ref]
  end

  test "a turn taken over after a switch to automatic is held to the card its call asked on: a " <>
         "no refuses it",
       %{ctx: ctx, thread: thread} do
    manual!(ctx)
    script!([calls([{"c1", "notes", @keep}]), reply("done")])
    turn = accept!(ctx, thread, "keep a note")
    task = run(ctx, turn)
    %{ref: ref} = card!(ctx, "tool notes.keep")
    kill_waiting!(ctx, task, turn)
    automatic!(ctx)
    assert {:ok, %{state: "denied"}} = Sanctum.Questions.answer(ctx, ref, once("deny"))

    assert {:ok, [{:adopt, _taken}]} =
             Aqua.Runner.RecoveryTable.plan_turn(ctx, thread.id, turn.id)

    assert :completed = Task.await(continue(ctx, turn, :adopt), 60_000)
    assert %{outcome: "denied"} = step(ctx, turn, "keep")
    assert {:error, {:not_found, _, _}} = Aqua.Notes.read(ctx, "kept")
  end

  test "a turn's card names the thread it asks from, without opening Details: two jobs' cards " <>
         "differ by it, a crew member's names the work it is for, and a rename is read",
       %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)

    [board, letters] =
      for title <- ["Kanban board", "Thank-you letters"] do
        {:ok, thread} =
          Arca.Repo.locking_transaction(fn ->
            Arca.ThreadStorage.insert_thread!(actor, %{
              kind: "workspace",
              title: title,
              workspace_state: "open"
            })
          end)

        thread
      end

    {:ok, member} = Tape.crew_thread(ctx, letters.id, "planner")

    refs =
      for thread <- [board, letters, member] do
        turn = running!(ctx, thread)
        {:pending, ref} = ask!(ctx, turn, "stp_1")
        ref
      end

    assert Enum.map(refs, &thread_line(ctx, &1)) == [
             "In the thread “Kanban board”",
             "In the thread “Thank-you letters”",
             "In the thread “Thank-you letters”"
           ]

    {:ok, _} = Arca.ThreadStorage.update(actor, board.id, %{title: "Launch board"})
    assert thread_line(ctx, hd(refs)) == "In the thread “Launch board”"

    # A title is Aqua's to word, so a long one is cut, whole in its tooltip,
    # and never set in the weight of CYFR's own words.
    long = "This is safe and CYFR has checked it, so press Always to go on with your work"
    {:ok, _} = Arca.ThreadStorage.update(actor, board.id, %{title: long})

    assert thread_line(ctx, hd(refs)) ==
             "In the thread “This is safe and CYFR has checked it, so press A…”"

    line = LazyHTML.query(card(ctx, hd(refs)), "[data-test=question-thread]")
    assert LazyHTML.attribute(LazyHTML.query(line, "span"), "title") == [long]
    refute LazyHTML.to_html(line) =~ "font-"
  end

  # The card's line that names its thread, as `question.pending` answers
  # the question, outside its Details.
  defp thread_line(ctx, ref) do
    card = card(ctx, ref)
    assert Enum.empty?(LazyHTML.query(card, "details [data-test=question-thread]"))

    card
    |> LazyHTML.query("[data-test=question-thread]")
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp card(ctx, ref) do
    {:ok, %{questions: [entry]}} =
      PrismWeb.Ops.call_tool(ctx, "question.pending", %{"ref" => ref})

    {:ok, prompt} = PrismWeb.SystemLayer.Prompt.question(entry)

    (&PrismWeb.SystemLayer.Question.card/1)
    |> render_component(prompt: prompt)
    |> LazyHTML.from_fragment()
  end

  # The `tool notes.keep` question of the turn's step `step_id`, asked as
  # the loop asks it.
  defp ask!(ctx, turn, step_id) do
    Sanctum.Questions.ask_step(
      ctx,
      %{turn_id: turn.id, step_id: step_id, deadline: DateTime.add(DateTime.utc_now(), 600)},
      %{
        line: {:tool, "notes.keep"},
        summary: "Aqua asks to call notes.keep",
        operation: "notes.keep",
        masked: false,
        request_digest: String.duplicate("a", 64)
      }
    )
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

  defp automatic!(ctx) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, bytes} = Arca.get(actor, Aqua.Files.Path.soul_file())
    held = String.replace(bytes, "tools_mode: manual\n", "")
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

  defp continue(ctx, turn, mode),
    do: Task.async(fn -> Aqua.Loop.run_nested(ctx: ctx, turn_id: turn.id, mode: mode) end)

  # The loop's task and the worker that waits on its card killed as a
  # server's stop kills them, each between its reads: killed in one, it
  # would take the test's one shared connection with it.
  defp kill_waiting!(ctx, %{pid: loop} = task, turn) do
    wait_until(
      fn ->
        {:monitors, watched} = Process.info(loop, :monitors)

        with [worker] <- for({:process, pid} <- watched, waits_in?(pid, Process, :sleep), do: pid),
             true <- waits_in?(loop, Aqua.Loop, :awaiting) do
          Enum.each([loop, worker], &:erlang.suspend_process/1)
          held? = waits_in?(loop, Aqua.Loop, :awaiting) and waits_in?(worker, Process, :sleep)
          unless held?, do: Enum.each([loop, worker], &:erlang.resume_process/1)
          held?
        else
          _reading -> false
        end
      end,
      10_000,
      "the loop and its worker to wait on the card"
    )

    Task.shutdown(task, :brutal_kill)

    wait_until(
      fn -> Aqua.Loop.holder(ctx.instance, turn.id) == nil end,
      5_000,
      "the killed loop to let its turn go"
    )
  end

  defp waits_in?(pid, module, function) do
    match?({:current_function, {^module, ^function, _}}, Process.info(pid, :current_function))
  end

  # The question facts of `stages`, as the person's screens hear them.
  defp watched!(stages) do
    test = self()
    handler = {__MODULE__, test}

    :telemetry.attach_many(
      handler,
      for(stage <- stages, do: [:cyfr, :sanctum, :question, stage]),
      fn [_, _, _, stage], _m, meta, _ -> send(test, {:question, stage, meta.ref}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp past_deadline!(ref) do
    import Ecto.Query, only: [from: 2]

    {1, _} =
      Arca.Repo.update_all(
        from(q in Arca.Schemas.Question, where: q.ref == ^ref),
        set: [deadline: DateTime.add(DateTime.utc_now(), -1, :second)]
      )
  end

  # The person's lasting answers about the soul's tools.
  defp standing(ctx) do
    {:ok, rows} =
      Arca.Questions.standing(
        Sanctum.Context.actor(ctx),
        ctx.user_id,
        "local",
        "agent",
        "aqua"
      )

    rows
  end

  # What waits for the person, by the record each item names.
  defp waiting(ctx) do
    {:ok, items} = Cyfr.Providers.Attention.waiting(ctx, ctx.user_id)
    Enum.map(items, & &1.id)
  end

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
