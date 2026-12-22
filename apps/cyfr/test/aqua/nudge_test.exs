# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.NudgeTest do
  @moduledoc """
  The tick that nudges a workspace thread whose work is in flight and
  silent (`Aqua.Nudge`), through the runner and a scripted model: what a
  nudge's turn reads, that its own work earns no second nudge, and that a
  thread with nothing in flight, its answer given or its person waited on,
  gets no line, no turn and no model call. The tick is off
  in the suite (`:nudge_enabled`), so each case ticks by hand, and a quiet
  period is made by moving the rows' stamps back, never by waiting.
  Storage's own rules and races are `Arca.NudgeStorageTest`'s.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Aqua.{Crew, Nudge, Tape}
  alias Aqua.Providers.Workspace
  alias Arca.Schemas.{Message, Thread, Turn, TurnStep}
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage
  alias Cyfr.Test.ScriptedWorker

  @model "r:local.openai"
  @chat Aqua.ModelChat.functions().chat

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    {ctx, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    athanor = Sanctum.Test.People.athanor!(user)
    ctx = %{ctx | athanor_id: athanor.id, origin: :interactive}
    segments = Arca.Storage.physical_segments(Sanctum.Context.actor(ctx), [])
    tree = Path.join([Arca.Test.SuiteBoot.storage_root() | segments])
    on_exit(fn -> File.rm_rf!(tree) end)

    Cyfr.Test.SeedBundle.lay!(~w(openai files http))
    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, %{provisioned_at: %DateTime{}}} =
      Sanctum.Provisioning.provision(ctx.instance, athanor, ctx)

    # Aqua seeds itself, as a turn's admission asks it (`Aqua.Files.Seed`).
    :ok = Aqua.Files.Seed.ensure(ctx)

    Sanctum.TestContext.key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-test"})
    ScriptedWorker.fresh_limits!(ctx, [@model, "r:local.files", "r:local.http"])

    {:ok, daily} = Arca.Test.Days.thread(actor(ctx))
    {:ok, ctx: ctx, daily: daily}
  end

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @model, script: items})

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  defp call(id, name, args),
    do: %{
      "content" => [%{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}],
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  defp actor(ctx), do: Sanctum.Context.actor(ctx)
  defp rows(ctx, thread_id), do: Threads.messages(actor(ctx), thread_id)
  defp nudges(ctx, thread_id), do: Enum.filter(rows(ctx, thread_id), &(&1.kind == "nudge"))
  defp state(ctx, id), do: elem(Threads.get(actor(ctx), id), 1).workspace_state

  defp await_status(ctx, turn_id, status) do
    wait_until(
      fn -> match?({:ok, %{status: ^status}}, Tape.turn(ctx, turn_id)) end,
      45_000,
      "turn #{turn_id} to be #{status}"
    )
  end

  # The person opens a workspace thread from a post of the daily thread,
  # and the opening's delivery starts Aqua's turn there.
  defp open!(ctx, daily) do
    {:ok, %{message: asked}} =
      TurnStorage.accept_message(actor(ctx), daily.id, %{
        message: %{
          author: ctx.user_id,
          sent_by: "person",
          content: "please write the moon report"
        }
      })

    {:ok, %{workspace: id}} =
      Workspace.handle("workspace", ctx, %{
        "action" => "open",
        "title" => "Moon report",
        "thread" => daily.id,
        "refs" => [asked.id],
        "ask" => "write the moon report"
      })

    assert {:ok, %{"applied" => 1}} = Crew.drain(Instances.a(), ctx.athanor_id)
    %{turn_id: turn_id} = Enum.find(rows(ctx, id), &(&1.kind == "opening"))
    {elem(Threads.get(actor(ctx), id), 1), turn_id}
  end

  # Aqua's request of a crew member that has not answered: the work in
  # flight a nudge is for, with no turn of Aqua's open.
  defp asked!(ctx, workspace) do
    {:ok, %{message: request}} =
      TurnStorage.accept_message(actor(ctx), workspace.id, %{
        message: %{
          author: "aqua",
          sent_by: "aqua",
          addressee: "reviewer",
          status: "pending",
          content: "check the dates"
        }
      })

    request
  end

  # Everything the athanor's rows say happened, moved back `seconds`, past
  # the quiet period unless named, in the order it happened.
  defp aged!(ctx, seconds \\ Nudge.quiet_seconds() + 60) do
    for {schema, fields} <- [
          {Message, [:inserted_at]},
          {Turn, [:accepted_at, :ended_at]},
          {TurnStep, [:started_at, :ended_at]}
        ],
        field <- fields,
        %{^field => %DateTime{} = at} = row <-
          Arca.Repo.all(from(r in schema, where: r.athanor_id == ^ctx.athanor_id)) do
      earlier = DateTime.add(at, -seconds, :second)
      from(r in schema, where: r.id == ^row.id) |> Arca.Repo.update_all(set: [{field, earlier}])
    end

    :ok
  end

  defp tick(ctx), do: Map.get(Nudge.tick(Instances.a()), ctx.athanor_id, %{})

  # A further opening of the workspace thread from the daily thread's
  # person's post, under the schedule's narrower origin.
  defp further!(ctx, daily, workspace) do
    asked = Enum.find(rows(ctx, daily.id), &(&1.sent_by == "person"))

    Workspace.handle("workspace", %{ctx | origin: :schedule}, %{
      "action" => "open",
      "title" => "Narrow next work",
      "thread" => daily.id,
      "refs" => [asked.id],
      "ask" => "only read the thread",
      "workspace" => workspace.id
    })
  end

  defp past, do: DateTime.add(DateTime.utc_now(), -(Nudge.quiet_seconds() + 60), :second)

  # What each chat call of the model was sent, oldest first.
  defp sent do
    for %{input: %{"function" => @chat} = input} <- ScriptedWorker.calls(),
        do: Jason.encode!(input["args"]["request"]["messages"])
  end

  test "a workspace thread whose crew member was asked and went silent is nudged after the quiet period, " <>
         "and the turn that answers it, tool calls and all, earns no other",
       %{ctx: ctx, daily: daily} do
    script!([
      reply("On it."),
      call("l1", "threads", %{"action" => "list"}),
      reply("All work is done and reported."),
      reply("On it again.")
    ])

    {workspace, opening} = open!(ctx, daily)
    await_status(ctx, opening, "completed")
    asked!(ctx, workspace)

    assert tick(ctx) == %{}
    assert nudges(ctx, workspace.id) == []

    :ok = aged!(ctx)
    assert %{"opened" => 1} = tick(ctx)
    assert [%{sent_by: "system", turn_id: turn_id, content: line}] = nudges(ctx, workspace.id)
    assert line == Nudge.nudge_line()

    # The line asks Aqua to check on what it waits for, and offers no
    # report of done: a small model took one for work still open.
    assert line =~ "Check on what you are waiting for"
    refute line =~ ~r/done/i
    await_status(ctx, turn_id, "completed")

    assert List.last(sent()) =~ "A line from the server, not the person"
    assert List.last(sent()) =~ Nudge.nudge_line()

    # The opening's turn and the nudge's are Aqua's, on the brain and model
    # of the crew member Aqua runs on (`Cyfr.Test.SeedBundle.seat!/2`):
    # Aqua's file names none of its own. Their model calls run on the
    # brain's own release.
    for id <- [opening, turn_id] do
      assert {:ok, %{agent: "aqua", brain_ref: @model <> ":" <> _}} = Tape.turn(ctx, id)
    end

    assert [{@model, "claude-sonnet-5-5"}] =
             Enum.uniq(
               for %{input: %{"function" => @chat} = input, authority: authority} <-
                     ScriptedWorker.calls(),
                   do: {hd(authority.chain), input["args"]["request"]["model"]}
             )

    # It ended with no report: the thread stays open, and however long it
    # stays quiet no other turn is spent on it.
    assert state(ctx, workspace.id) == "open"
    spent = length(sent())
    assert tick(ctx) == %{}

    for _period <- 1..3 do
      :ok = aged!(ctx)
      assert tick(ctx) == %{}
    end

    assert [%{turn_id: ^turn_id}] = nudges(ctx, workspace.id)
    assert length(sent()) == spent

    # The person's post is a new stretch.
    {:ok, %{turn_id: posted}} =
      Aqua.Runner.send_message(ctx, workspace.id, "One more thing.", :no_chat, [])

    await_status(ctx, posted, "completed")
    :ok = aged!(ctx)
    ScriptedWorker.script([reply("Done.")])
    assert %{"opened" => 1} = tick(ctx)
    assert [_, %{turn_id: again}] = nudges(ctx, workspace.id)
    await_status(ctx, again, "completed")
  end

  test "a nudge joins Aqua's turn at work there, read at that turn's next model round",
       %{ctx: ctx, daily: daily} do
    script!([{:probe, self()}, reply("Checked once."), reply("Still waiting on the build.")])
    {workspace, opening} = open!(ctx, daily)
    assert_receive {:scripted_probe, player, _execution}, 60_000

    :ok = aged!(ctx)
    assert %{"joined" => 1} = tick(ctx)
    assert [%{turn_id: ^opening}] = nudges(ctx, workspace.id)

    send(player, :continue)
    await_status(ctx, opening, "completed")

    [first, second] = sent()
    refute first =~ "A line from the server"
    assert second =~ Nudge.nudge_line()
    assert {:ok, []} = Tape.open_turns(ctx, workspace.id)
  end

  test "a nudge joins Aqua's turn at work there whatever is queued behind it",
       %{ctx: ctx, daily: daily} do
    script!([
      {:probe, self()},
      reply("Still waiting."),
      reply("Checked."),
      reply("Next work done.")
    ])

    {workspace, active} = open!(ctx, daily)
    assert_receive {:scripted_probe, player, _}, 60_000
    assert {:ok, _} = further!(ctx, daily, workspace)
    assert {:ok, %{"applied" => 1}} = Crew.drain(Instances.a(), ctx.athanor_id)
    :ok = aged!(ctx)

    got = tick(ctx)
    landed = nudges(ctx, workspace.id)
    send(player, :continue)
    await_status(ctx, active, "completed")
    wait_until(fn -> Tape.open_turns(ctx, workspace.id) == {:ok, []} end, 45_000, "no turn open")

    assert got == %{"joined" => 1}
    assert [%{turn_id: ^active}] = landed
  end

  test "a nudge bound to work read before a narrower opening landed opens no turn under the older work",
       %{ctx: ctx, daily: daily} do
    script!([reply("On it."), reply("The older work's authority was used.")])
    {workspace, first} = open!(ctx, daily)
    await_status(ctx, first, "completed")
    asked!(ctx, workspace)
    :ok = aged!(ctx)

    # The tick has read the work and waits at the thread's runner while
    # the opening lands, written by a member whose clock is behind.
    {:ok, holder} = Aqua.Runner.ensure(Instances.a(), workspace.id, ctx.athanor_id)
    :sys.suspend(holder)
    on_exit(fn -> if Process.alive?(holder), do: :sys.resume(holder) end)
    ticking = Task.async(fn -> tick(ctx) end)

    wait_until(
      fn ->
        {:messages, msgs} = Process.info(holder, :messages)
        Enum.any?(msgs, &match?({:"$gen_call", _, {:nudge, _, _}}, &1))
      end,
      5_000,
      "the nudge waiting at the runner"
    )

    assert {:ok, _} = further!(ctx, daily, workspace)

    from(m in Message,
      where: m.thread_id == ^workspace.id and m.kind == "opening" and is_nil(m.turn_id)
    )
    |> Arca.Repo.update_all(set: [inserted_at: past()])

    :sys.resume(holder)
    assert Task.await(ticking, 30_000) == %{"busy" => 1}
    assert nudges(ctx, workspace.id) == []
  end

  test "the running turn a nudge joined never reads an opening still waiting for its own turn",
       %{ctx: ctx, daily: daily} do
    script!([{:probe, self()}, reply("Still waiting."), reply("Checked.")])
    {workspace, active} = open!(ctx, daily)
    assert_receive {:scripted_probe, player, _}, 60_000
    on_exit(fn -> send(player, :continue) end)
    assert {:ok, _} = further!(ctx, daily, workspace)
    :ok = aged!(ctx)

    assert %{"joined" => 1} = tick(ctx)
    send(player, :continue)
    await_status(ctx, active, "completed")

    [first, second] = Enum.take(sent(), 2)
    assert second =~ Nudge.nudge_line()
    refute first =~ "only read the thread"
    refute second =~ "only read the thread"
  end

  test "a page of the thread that saves by itself, however often, is no post of the person's: " <>
         "the thread is nudged three times",
       %{ctx: ctx, daily: daily} do
    script!(for n <- 1..20, do: reply("Noted #{n}."))
    {workspace, opening} = open!(ctx, daily)
    await_status(ctx, opening, "completed")
    asked!(ctx, workspace)
    page = Arca.Test.Cards.frame!(actor(ctx), workspace.id, ctx.user_id)

    Enum.reduce(1..6, 0, fn n, base ->
      :ok = aged!(ctx)
      _ticked = tick(ctx)
      for %{turn_id: id} <- nudges(ctx, workspace.id), do: await_status(ctx, id, "completed")

      # The page saves, and its notice is Aqua's next turn there.
      {:ok, %{revision: saved}} =
        Arca.FrameState.put(actor(ctx), {:frame, page.id}, workspace.id, %{
          key: "clock",
          value: n,
          base: base,
          send: true
        })

      from(f in Arca.Schemas.FrameState, where: f.scope == ^workspace.id and f.key == "")
      |> Arca.Repo.update_all(set: [sent_at: past()])

      assert {:ok, %{"applied" => 1}} = Crew.drain(Instances.a(), ctx.athanor_id)
      notices = Enum.filter(rows(ctx, workspace.id), &is_map(Tape.payload(&1)["nudge"]))
      assert [%{author: "system", sent_by: "person", turn_id: told} | _] = Enum.reverse(notices)
      assert length(notices) == n
      await_status(ctx, told, "completed")
      saved
    end)

    assert length(nudges(ctx, workspace.id)) == Nudge.most_nudges()
  end

  test "a finished answer Aqua never reported done is not written again: no line, no turn, no model " <>
         "call, however long the thread is left open",
       %{ctx: ctx, daily: daily} do
    script!([reply("The recipe: one onion, two eggs."), reply("The recipe again.")])
    {workspace, opening} = open!(ctx, daily)
    await_status(ctx, opening, "completed")
    assert_left_alone(ctx, workspace)
  end

  test "a workspace thread left open after its answer to the person's post spends nothing more of " <>
         "their model, and never reads failed",
       %{ctx: ctx, daily: daily} do
    script!([reply("On it."), reply("The board is ready."), {:error, "the free limit is spent"}])
    {workspace, opening} = open!(ctx, daily)
    await_status(ctx, opening, "completed")

    {:ok, %{turn_id: posted}} =
      Aqua.Runner.send_message(ctx, workspace.id, "Make me a board.", :no_chat, [])

    await_status(ctx, posted, "completed")
    assert_left_alone(ctx, workspace)
  end

  test "a job reported done with a task card open reads open and is not nudged: nothing is in flight",
       %{ctx: ctx, daily: daily} do
    report = %{"action" => "report", "outcome" => "done", "summary" => "Set up."}
    task = %{"action" => "put", "cards" => [%{"title" => "Book the stay", "kind" => "task"}]}

    script!([
      call("c1", "card", task),
      call("r1", "workspace", report),
      reply("Reported."),
      reply("Still booking.")
    ])

    {workspace, opening} = open!(ctx, daily)
    await_status(ctx, opening, "completed")
    assert [%{payload: %{"outcome" => "done"}}] = reports(ctx, workspace.id)
    assert_left_alone(ctx, workspace)
  end

  # The thread reads `open` with nothing in flight: each quiet period lands
  # no line, opens no turn and calls no model.
  defp assert_left_alone(ctx, workspace) do
    assert state(ctx, workspace.id) == "open"
    spent = length(sent())
    before = rows(ctx, workspace.id) |> Enum.map(& &1.id)

    for _period <- 1..4 do
      :ok = aged!(ctx)
      assert tick(ctx) == %{}
    end

    assert Enum.map(rows(ctx, workspace.id), & &1.id) == before
    assert {:ok, []} = Tape.open_turns(ctx, workspace.id)
    assert length(sent()) == spent
    assert state(ctx, workspace.id) == "open"
  end

  # The report rows a workspace thread holds, its own closing words.
  defp reports(ctx, thread_id) do
    for %{kind: "report"} = row <- rows(ctx, thread_id),
        do: Map.put(row, :payload, Tape.payload(row))
  end

  test "an athanor whose claim another boot holds is busy for the tick, which writes nothing " <>
         "until it is released",
       %{ctx: ctx, daily: daily} do
    script!([reply("On it."), reply("Going on.")])
    {workspace, opening} = open!(ctx, daily)
    await_status(ctx, opening, "completed")
    asked!(ctx, workspace)
    :ok = aged!(ctx)

    {:ok, other} =
      Arca.JobClaims.claim(Instances.a(), "aqua_nudge", ctx.athanor_id, "boot_other", 60_000)

    assert tick(ctx) == :busy
    assert nudges(ctx, workspace.id) == []

    assert :ok = Arca.JobClaims.release(Instances.a(), other)
    assert %{"opened" => 1} = tick(ctx)
    assert [%{turn_id: turn_id}] = nudges(ctx, workspace.id)
    await_status(ctx, turn_id, "completed")
  end

  # ---- a wait on the person -------------------------------------------------

  test "a job that waits on its person for an hour lands nothing on any daily thread of the " <>
         "person's, moves no unread count and asks no model",
       %{ctx: ctx, daily: daily} do
    script!([
      call("c1", "card", %{
        "action" => "put",
        "cards" => [%{"title" => "Which account should the report go to?", "asks" => "words"}]
      }),
      call("r1", "workspace", %{
        "action" => "report",
        "outcome" => "done",
        "summary" => "Asked which account the report goes to."
      }),
      reply("Asked.")
    ])

    {workspace, opening} = open!(ctx, daily)
    await_status(ctx, opening, "completed")
    assert state(ctx, workspace.id) == "needs_you"
    assert {:ok, %{}} = Crew.drain(Instances.a(), ctx.athanor_id)

    # Yesterday's thread and today's, as the person's days stand.
    {:ok, today} = Aqua.Day.current(ctx)
    {:ok, yesterday} = Threads.daily(actor(ctx), Date.add(today.day, -1))
    days = [daily, today, yesterday] |> Enum.uniq_by(& &1.id)
    # Each day's rows by id and words (aging moves their stamps) and its
    # unread count.
    seen = fn id -> {Enum.map(rows(ctx, id), &{&1.id, &1.content}), unread(ctx, id)} end
    before = Map.new(days, &{&1.id, seen.(&1.id)})
    asked = length(sent())

    :ok = aged!(ctx, 60 * 60)
    assert tick(ctx) == %{}
    assert {:ok, %{}} = Crew.drain(Instances.a(), ctx.athanor_id)

    for %{id: id} <- days, do: assert(seen.(id) == before[id], id)

    assert daily_rows(ctx) ==
             days
             |> Enum.flat_map(&elem(before[&1.id], 0))
             |> Enum.map(&elem(&1, 0))
             |> Enum.sort()

    assert {:ok, []} = Tape.open_turns(ctx, workspace.id)
    assert length(sent()) == asked
    assert state(ctx, workspace.id) == "needs_you"
  end

  test "a permission card nobody answers: no line joins its turn as the card's wait runs out",
       %{ctx: ctx, daily: daily} do
    # Between two of the loop's reads of the card, a second apart, so the
    # turn is still open for a while past the deadline.
    Prima.Test.Env.put_app_env(:cyfr, :ask_wait_ms, 3_500)
    {:ok, soul} = Arca.get(actor(ctx), Aqua.Files.Path.soul_file())
    held = String.replace(soul, "title: Aqua\n", "title: Aqua\ntools_mode: manual\n")
    refute held == soul
    :ok = Arca.put(actor(ctx), Aqua.Files.Path.soul_file(), held)

    keep = %{"action" => "keep", "name" => "kept", "content" => "remember this"}
    script!([call("k1", "notes", keep), reply("Kept.")])
    {workspace, opening} = open!(ctx, daily)

    card = fn ->
      Arca.Repo.one(from(q in Arca.Schemas.Question, where: q.athanor_id == ^ctx.athanor_id))
    end

    wait_until(fn -> match?(%{state: "open"}, card.()) end, 20_000, "the card")
    :ok = aged!(ctx)

    wait_until(
      fn ->
        assert tick(ctx) == %{}
        match?({:ok, %{status: status}} when status != "running", Tape.turn(ctx, opening))
      end,
      20_000,
      "the turn to stop unanswered"
    )

    assert %{state: "left"} = card.()
    assert nudges(ctx, workspace.id) == []
    assert length(sent()) == 1
  end

  test "Aqua's own wait until a time it named is not cut short by a nudge, however long; one whose " <>
         "time is long past is",
       %{ctx: ctx, daily: daily} do
    until = DateTime.utc_now() |> DateTime.add(3_600, :second) |> DateTime.to_iso8601()

    script!([
      call("w1", "aqua", %{"action" => "wait", "until" => until}),
      reply("Checked.")
    ])

    {workspace, opening} = open!(ctx, daily)

    waiting = fn ->
      Arca.Repo.one(
        from(s in TurnStep,
          where: s.turn_id == ^opening and s.tool == "aqua" and s.action == "wait",
          where: s.dispatch_state == "dispatched"
        )
      )
    end

    wait_until(fn -> waiting.() != nil end, 20_000, "Aqua's wait")

    for _period <- 1..3 do
      :ok = aged!(ctx)
      assert tick(ctx) == %{}
    end

    assert nudges(ctx, workspace.id) == []
    assert %{message_id: call} = waiting.()
    assert length(sent()) == 1

    {:ok, row} = Tape.message(ctx, call)
    due = Jason.encode!(put_in(Tape.payload(row), ["arguments", "until"], past()))
    from(m in Message, where: m.id == ^call) |> Arca.Repo.update_all(set: [payload: due])

    assert %{"joined" => 1} = tick(ctx)
    await_status(ctx, opening, "completed")
    assert List.last(sent()) =~ Nudge.nudge_line()
  end

  defp unread(ctx, thread_id) do
    {:ok, thread} = Threads.get(actor(ctx), thread_id)
    {:ok, unread} = Threads.unread(actor(ctx), thread)
    unread
  end

  # Every row on the athanor's daily threads, by id.
  defp daily_rows(ctx) do
    from(m in Message,
      join: t in Thread,
      on: t.id == m.thread_id and t.athanor_id == m.athanor_id,
      where: m.athanor_id == ^ctx.athanor_id and t.kind == "daily",
      select: m.id
    )
    |> Arca.Repo.all()
    |> Enum.sort()
  end

  test "a quiet workspace's nudge is bound to the chat its opening was asked beside", %{
    ctx: ctx,
    daily: daily
  } do
    other = Cyfr.Test.ShareFixtures.person!("Bo")
    board = Cyfr.Test.ShareFixtures.thread!([other.user.id, ctx.user_id], "Bo studio")

    for person <- [ctx.user_id, other.user.id],
        do: Sanctum.Test.People.admit!(person, Instances.a())

    {:ok, dm} = Sanctum.SharedThreads.pair(Instances.a(), ctx.user_id, other.user.id)
    {:ok, _} = Sanctum.SharedThreads.post(Instances.a(), other.user.id, dm.id, "private-bird-312")
    beside = %{"shared_thread_id" => board.id, "title" => "Bo studio"}

    script!([
      call("o", "workspace", %{
        "action" => "open",
        "title" => "Studio report",
        "ask" => "What did Bo say?"
      }),
      reply("Working."),
      reply("On it."),
      call("l", "threads", %{"action" => "list"}),
      call("rd", "threads", %{"action" => "read", "thread" => dm.id}),
      reply("Noted.")
    ])

    {:ok, %{turn_id: id}} =
      Aqua.Runner.send_message(
        ctx,
        daily.id,
        "Have the workspace report on this chat.",
        {:beside, beside},
        []
      )

    await_status(ctx, id, "completed")
    [workspace] = Threads.list(actor(ctx), kind: "workspace")
    assert {:ok, %{"applied" => 1}} = Crew.drain(Instances.a(), ctx.athanor_id)
    opening = Enum.find(rows(ctx, workspace.id), &(&1.kind == "opening"))
    await_status(ctx, opening.turn_id, "completed")
    asked!(ctx, workspace)
    :ok = aged!(ctx)
    assert %{"opened" => 1} = tick(ctx)
    [%{turn_id: continuation}] = nudges(ctx, workspace.id)
    await_status(ctx, continuation, "completed")
    {:ok, afterwards} = Tape.turn(ctx, continuation)

    results =
      for r <- rows(ctx, afterwards.thread_id),
          r.kind == "tool_result",
          r.turn_id == continuation,
          do: r.content

    refute inspect(results) =~ "private-bird-312"
    assert Tape.asked_beside(afterwards) == beside
  end

  describe "a send about one piece of work reads that work's own chat" do
    # A shared thread of the person and Bo named `title`, as a send beside
    # it reaches it.
    defp beside!(ctx, title) do
      bo = Cyfr.Test.ShareFixtures.person!("Bo #{title}")
      board = Cyfr.Test.ShareFixtures.thread!([ctx.user_id, bo.user.id], title)
      {:beside, %{"shared_thread_id" => board.id, "title" => title}}
    end

    # The person asks beside Studio, Aqua opens a workspace thread for it,
    # and the opening's turn runs, held before its second model round:
    # the workspace thread, that turn and the scripted player holding it.
    defp held_studio!(ctx, daily, studio) do
      script!([
        call("w1", "workspace", %{
          "action" => "open",
          "title" => "Studio",
          "ask" => "What does Bo say?"
        }),
        reply("Working"),
        {:hold, self()},
        {:error, "could not start"}
      ])

      {:ok, %{turn_id: first}} =
        Aqua.Runner.send_message(ctx, daily.id, "Make the report", studio, [])

      await_status(ctx, first, "completed")
      [w] = Threads.list(actor(ctx), kind: "workspace")
      {:ok, %{"applied" => 1}} = Crew.drain(ctx.instance, ctx.athanor_id)
      assert_receive {:scripted_probe, player, _}, 20_000
      [opening | _] = rows(ctx, w.id)
      {w, first, opening.turn_id, player}
    end

    defp refused!(ctx, w, opening) do
      {:ok, _} =
        TurnStorage.refuse_opening(actor(ctx), w.id, opening.id, %{
          person_id: ctx.user_id,
          origin: "interactive",
          summary: "could not open"
        })
    end

    test "a steer after the person's own refused opening makes the steered turn the room's " <>
           "newest work again",
         %{ctx: ctx, daily: daily} do
      studio = beside!(ctx, "Studio")
      {w, first, id, player} = held_studio!(ctx, daily, studio)

      try do
        {:ok, asked} = Tape.turn(ctx, first)

        {:ok, _} =
          Workspace.handle("workspace", ctx, %{
            "action" => "open",
            "thread" => daily.id,
            "workspace" => w.id,
            "refs" => [asked.message_id],
            "ask" => "separate request"
          })

        [_, own] = Enum.filter(rows(ctx, w.id), &(&1.kind == "opening"))
        refused!(ctx, w, own)
        assert Tape.reach(ctx, {:workspace, w.id}) == {:ok, :no_chat}

        assert {:ok, %{turn_id: ^id, admitted: :steer}} =
                 Aqua.Runner.send_message(ctx, w.id, "Read Studio again", studio, [])

        assert Tape.reach(ctx, {:workspace, w.id}) == {:ok, studio}
        send(player, :continue)
        await_status(ctx, id, "failed")
        assert Tape.reach(ctx, {:turn, id}) == {:ok, studio}
        assert Tape.reach(ctx, {:workspace, w.id}) == {:ok, studio}
      after
        send(player, :continue)
        Aqua.Runner.stop_turn(ctx, w.id)
      end
    end

    test "a nudge that opens a turn beside a waiting request and a newer refused opening is " <>
           "beside the room's newest work",
         %{ctx: ctx, daily: daily} do
      studio = beside!(ctx, "Studio")
      script!([reply("On it.")])
      {w, id} = open!(ctx, daily)
      await_status(ctx, id, "completed")
      assert Tape.reach(ctx, {:workspace, w.id}) == {:ok, :no_chat}

      {:ok, _} =
        TurnStorage.accept_message(actor(ctx), w.id, %{
          message: %{
            author: "aqua",
            sent_by: "aqua",
            addressee: "planner",
            status: "pending",
            content: "plan it",
            payload: %{"from_turn" => id}
          },
          request: %{
            member: "planner",
            task: "plan it",
            tools: nil,
            options: %{},
            person_id: ctx.user_id,
            origin: :interactive
          }
        })

      ScriptedWorker.script([
        call("ask", "workspace", %{
          "action" => "open",
          "workspace" => w.id,
          "ask" => "What did Bo say?"
        }),
        reply("Working."),
        reply("Noted.")
      ])

      {:ok, %{turn_id: first}} =
        Aqua.Runner.send_message(ctx, daily.id, "Review Studio", studio, [])

      await_status(ctx, first, "completed")
      [_, newer] = Enum.filter(rows(ctx, w.id), &(&1.kind == "opening"))
      refused!(ctx, w, newer)
      assert state(ctx, w.id) == "open"
      assert Tape.reach(ctx, {:workspace, w.id}) == {:ok, studio}
      :ok = aged!(ctx)
      assert %{"opened" => 1} = tick(ctx)
      [%{turn_id: next}] = nudges(ctx, w.id)
      await_status(ctx, next, "completed")
      assert Tape.reach(ctx, {:turn, next}) == {:ok, studio}
      assert Tape.reach(ctx, {:workspace, w.id}) == {:ok, studio}
    end
  end
end
