# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.LoopTest.CountStore do
  @moduledoc false
  # The local adapter, telling the process `observer/0` names of every
  # listing of a post's folder (`threads/<thread>/<message>`).
  use Arca.Storage.TestDouble

  @observer {__MODULE__, :observer}

  def observer, do: @observer

  def list_typed(actor, ["threads", _thread, _message] = path) do
    send(:persistent_term.get(@observer), {:listed, path})
    Arca.Adapters.Local.list_typed(actor, path)
  end

  def list_typed(actor, path), do: Arca.Adapters.Local.list_typed(actor, path)
end

# Holds the first listing of one post's files until told to go on: the
# round has drained the post and not yet opened its model step. The test
# sets the term through `Prima.Test.Env`, which restores it; `once` lets
# the round's later listings of the same files through.
defmodule Aqua.LoopTest.DrainGapStore do
  use Arca.Storage.TestDouble

  def list_typed(actor, path) do
    case :persistent_term.get(__MODULE__, nil) do
      {^path, observer, once} ->
        if :atomics.add_get(once, 1, 1) == 1 do
          send(observer, {:drain_gap, self()})

          receive do
            :continue -> :ok
          end
        end

      _ ->
        :ok
    end

    Arca.Adapters.Local.list_typed(actor, path)
  end
end

defmodule Aqua.LoopTest do
  @moduledoc """
  The loop against the real root, the real hands and a scripted model:
  the response lands before any call runs; hands run as children in
  workers while the loop holds the root; every call is decided by the
  member's offered set and nothing is asked: what the member is offered
  runs; a worker that dies leaves an uncertain step, and the
  sender's next line continues the turn with reads only; a turn taken
  over with a post waiting skips what its response still proposed; typed
  model errors are retried or end the turn; the step cap ends a turn that
  never stops calling.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait, only: [wait_until: 3]

  alias Aqua.Tape
  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Bus.ThreadEvent
  alias Cyfr.Test.{AthanorFixture, ScriptedWorker, StoreRefusal}

  @soul "agent:local.aqua"
  @model "r:local.openai"
  @chat Aqua.ModelChat.functions().chat
  @describe Aqua.ModelChat.functions().describe
  # A launched reagent's call: the test guest's one function, which the
  # scripted worker answers in its place.
  @app_call %{"function" => "api#run", "args" => %{}}
  # What the files reagent's `write-text` answers.
  @written %{"bytes" => 1, "lines" => 1}
  @step_cap "Aqua stopped: it reached the most steps one turn may take. Send a message to go on."

  # Give ended!/2 its full wait after earlier waits, before ExUnit kills
  # the test or the sandbox drops the connection the snapshot reads.
  @turn_end_test_timeout 240_000

  setup_all do
    fixture =
      AthanorFixture.prepare!(
        reagents: ~w(openai files http),
        mode: :ready,
        person: :loop,
        mark_provisioned: false
      )

    {:ok, athanor_fixture: fixture}
  end

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(Map.take(tags, [:ownership_timeout, :timeout]))

    keys = [cyfr: :locus_runtime_workers]
    prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)

    on_exit(fn ->
      for {{app, key}, value} <- prev do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end
    end)

    ctx = AthanorFixture.checkout!(tags.athanor_fixture)
    ScriptedWorker.fresh_limits!(ctx, [@model, "r:local.files", "r:local.http"])

    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    :ok = Aqua.Runner.subscribe(Instances.a(), thread.id, ctx.athanor_id)
    {:ok, ctx: ctx, thread: thread}
  end

  test "a loop that lost its turn writes no failure sentence: the row presents the fence the " <>
         "loop acquired",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua hello")
    script!([{:probe, self()}, {:error, "the model fell over"}])
    task = run(ctx, turn)
    assert_receive {:scripted_probe, worker, _child}, 10_000

    {:ok, held} = Tape.turn(ctx, turn.id)
    {:ok, _taken} = Tape.supersede(ctx, held)
    send(worker, :continue)
    ended = Task.await(task, 30_000)

    lines =
      for %{kind: "system"} = line <- Threads.messages(Sanctum.Context.actor(ctx), thread.id),
          do: line.content

    assert lines == []
    assert ended == :cancelled
  end

  test "a turn refused its root for ownership reads the retry sentence and can be sent again",
       %{ctx: ctx, thread: thread} do
    # The message is accepted, and then this server loses its slot: the
    # root's admission is refused. A server that lost it accepts nothing.
    turn = accept!(ctx, thread, "hello")
    Cyfr.Test.Lease.keep!()
    Arca.ControlPlane.record(Instances.a(), :lost)

    assert {:failed, :not_owner} = Aqua.Loop.run(ctx: ctx, turn_id: turn.id)
    {:ok, ended} = Tape.turn(ctx, turn.id)
    assert %{status: "failed", error: error} = ended
    assert error == Prima.Refusal.message(:not_owner)
    assert error =~ "retry shortly"

    # The slot is back: the same message, sent again, runs.
    Arca.ControlPlane.record(Instances.a(), :unclaimed)
    script!([reply("hi")])
    again = accept!(ctx, thread, "hello")
    assert :completed = Task.await(run(ctx, again), 30_000)
  end

  test "the brain's consented cap answers to a name, not to the ref the spec carries", %{
    ctx: ctx
  } do
    # The brain's own grant consents its cap: Aqua's names no brain.
    {:ok, authority} = Opus.authority_for(ctx, :default, @model)

    # What `Aqua.Models.release/2` resolves, and so what the spec holds.
    versioned = @model <> ":2.0.0"
    {:ok, name_ref} = Prima.EntryRef.to_name_ref(versioned)

    # The graph is keyed the way `Opus.Admission` steps: by name. Asking with
    # the version answers nothing, and a cap of nil is a size check that
    # never fires.
    assert {:error, :unknown_node} = Prima.Authority.node_limits(authority, versioned)

    assert {:ok, %Prima.Limits{max_request_size: cap}} =
             Prima.Authority.node_limits(authority, name_ref)

    assert is_integer(cap) and cap > 0
  end

  test "the spec a turn runs on carries the cap its brain is consented at", %{
    ctx: ctx,
    thread: thread
  } do
    turn = accept!(ctx, thread, "hello")
    script!([reply("hi")])
    assert :completed = Task.await(run(ctx, turn), 30_000)

    {:ok, pinned} = Tape.turn(ctx, turn.id)
    {:ok, authority} = Opus.authority_for(ctx, :default, @soul)
    {:ok, spec} = Aqua.Loop.Turn.build(ctx, pinned, authority: authority, excerpt?: false)

    # The spec holds a versioned ref, and the graph is keyed by name. Read
    # with what the spec holds, the cap is nil and the size trigger never
    # fires, which from outside looks like a request that fits.
    assert String.starts_with?(spec.brain_ref, @model <> ":")
    assert is_integer(spec.request_cap) and spec.request_cap > 0
  end

  test "the spec a turn runs on names its root run's admission as the parent call of its calls",
       %{ctx: ctx, thread: thread} do
    # The gate names the admission a run starts under in its context; the
    # turn's root row takes it from there.
    ctx = %{ctx | call_id: "call_turn_root_admission"}
    turn = accept!(ctx, thread, "hello")
    script!([reply("hi")])
    assert :completed = Task.await(run(ctx, turn), 30_000)

    {:ok, pinned} = Tape.turn(ctx, turn.id)
    {:ok, authority} = Opus.authority_for(ctx, :default, @soul)
    {:ok, spec} = Aqua.Loop.Turn.build(ctx, pinned, authority: authority, excerpt?: false)

    root =
      Arca.Repo.one!(
        from(e in "executions", where: e.id == ^pinned.root_execution_id, select: e.call_id)
      )

    assert {root, spec.call_id} == {"call_turn_root_admission", "call_turn_root_admission"}
  end

  test "a turn has no deadline of its own: it completes, each answer of its brain held to the " <>
         "brain's consented timeout",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "take your time")
    script!([reply("hi")])
    assert :completed = Task.await(run(ctx, turn), 30_000)

    # What still bounds it is each answer of its brain, held to the brain's
    # own consented timeout.
    {:ok, pinned} = Tape.turn(ctx, turn.id)
    {:ok, authority} = Opus.authority_for(ctx, :default, @soul)
    {:ok, spec} = Aqua.Loop.Turn.build(ctx, pinned, authority: authority, excerpt?: false)
    {:ok, name_ref} = Prima.EntryRef.to_name_ref(spec.brain_ref)
    {:ok, brain} = Prima.Authority.node_limits(spec.brain_authority, name_ref)
    assert Prima.Limits.timeout_ms(brain) == {:ok, 3 * 60_000}
  end

  test "a turn that pins no agent revision is refused, never run on the roster's entry", %{
    ctx: ctx,
    thread: thread
  } do
    turn = accept!(ctx, thread, "hello")
    {:ok, authority} = Opus.authority_for(ctx, :default, @soul)

    assert {:error, :no_pin} =
             Aqua.Loop.Turn.build(ctx, turn, authority: authority, excerpt?: false)
  end

  # The shipped soul is offered `card.put`: its turn is told how to write
  # cards, and its facts how many of the room's cards are open and wait,
  # read as the turn is built.
  test "the soul's turn is told to write cards, and its facts count the room's open and waiting cards",
       %{ctx: ctx, thread: daily} do
    {:ok, authority} = Opus.authority_for(ctx, :default, @soul)
    script!([reply("one"), reply("two")])

    spec = fn turn ->
      {:ok, pinned} = Tape.turn(ctx, turn.id)
      {:ok, spec} = Aqua.Loop.Turn.build(ctx, pinned, authority: authority, excerpt?: false)
      spec
    end

    first = accept!(ctx, daily, "hello")
    assert :completed = Task.await(run(ctx, first), 30_000)
    before = spec.(first)

    assert before.system =~ "\n\n---\n\n## Cards\n\nWrite the work as cards"
    refute before.system =~ "## Plans"
    refute before.facts =~ "## Open cards"

    second = accept!(ctx, daily, "plan the trip")

    {:ok, _} =
      Arca.Cards.put(Sanctum.Context.actor(ctx), second.id, %{
        fence: second.fence,
        cards: [
          %{"title" => "Find the fares", "kind" => "task"},
          %{"title" => "Which day?", "kind" => "question", "asks" => "words"},
          %{"title" => "Pack", "kind" => "task", "mark" => "dropped"}
        ]
      })

    assert :completed = Task.await(run(ctx, second), 30_000)
    after_cards = spec.(second)

    assert after_cards.system == before.system

    assert after_cards.facts =~
             "## Open cards\n\nThis thread has 2 open, 1 of them waiting on the person; " <>
               "`card.read` lists them."
  end

  test "a daily and a workspace thread's prompt lists the requests still waiting in it, and no other's",
       %{ctx: ctx, thread: daily} do
    workspace =
      %Arca.Schemas.Thread{}
      |> Arca.Schemas.Thread.changeset(%{
        id: Prima.UUID7.generate_id("thread"),
        athanor_id: ctx.athanor_id,
        kind: "workspace",
        workspace_state: "open",
        title: "Book the trip",
        created_by: ctx.user_id
      })
      |> Arca.Repo.insert!()

    {:ok, authority} = Opus.authority_for(ctx, :default, @soul)
    script!([reply("one"), reply("two")])

    asked =
      for {room, task} <- [{daily, "Weigh the daily risks"}, {workspace, "Price the flights"}] do
        turn = accept!(ctx, room, "hello")
        assert :completed = Task.await(run(ctx, turn), 30_000)

        # The soul's request to a crew member, still waiting on its reply.
        {:ok, %{message: request}} =
          Tape.accept(ctx, room.id, %{
            message: %{
              author: Prima.Author.agent(),
              sent_by: "aqua",
              addressee: "planner",
              status: "pending",
              content: task
            }
          })

        {turn, request, task}
      end

    # Each room's prompt, read once both requests wait, lists its own.
    for {turn, request, task} <- asked do
      {:ok, pinned} = Tape.turn(ctx, turn.id)
      {:ok, spec} = Aqua.Loop.Turn.build(ctx, pinned, authority: authority, excerpt?: false)
      # What moves by itself is handed apart, and the model reads it with
      # the instructions in one system prompt (`Aqua.Harness.Api`).
      prompt = Aqua.Prompt.system(spec.system, spec.facts)

      assert prompt =~ "## Open requests"
      assert prompt =~ "- #{request.id} to planner, asked by aqua"
      assert prompt =~ task

      for {_turn, other, other_task} <- asked, other.id != request.id do
        refute prompt =~ other.id
        refute prompt =~ other_task
      end
    end
  end

  defp accept!(ctx, thread, text) do
    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: text},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    turn
  end

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @model, script: items})

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }

  defp calls(blocks, text \\ nil) do
    content =
      if(text, do: [%{"type" => "text", "text" => text}], else: []) ++
        Enum.map(blocks, fn {id, name, args} ->
          %{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}
        end)

    %{
      "content" => content,
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 20, "output_tokens" => 8}
    }
  end

  @schedule_ask %{
    "action" => "create",
    "name" => "supplier-check",
    "cron_expression" => "* * * * *",
    "reference" => "r:local.http",
    "profile_id" => "prof_x",
    "input" => %{"function" => "api#head", "args" => %{"url" => "https://x.invalid/"}},
    "missed_runs" => "catch_up",
    "catch_up_limit" => 3
  }

  defp run(ctx, turn), do: Task.async(fn -> Aqua.Loop.run(ctx: ctx, turn_id: turn.id) end)

  defp keep(events) do
    Enum.reduce(events, Aqua.Loop.Stream.new(), fn
      {:turn_fence, %{turn_id: _, fence: fence}}, kept -> Aqua.Loop.Stream.advance(kept, fence)
      {:delta, delta}, kept -> Aqua.Loop.Stream.add(kept, delta)
      {:delta_abandoned, marker}, kept -> Aqua.Loop.Stream.abandoned(kept, marker)
      {:message, row}, kept -> Aqua.Loop.Stream.landed(kept, row)
      _event, kept -> kept
    end)
  end

  # What a viewer of the thread heard, as `{kind, data}` pairs.
  defp thread_events(messages),
    do: for(%ThreadEvent{kind: kind, data: data} <- messages, do: {kind, data})

  defp drain do
    receive do
      message -> [message | drain()]
    after
      0 -> []
    end
  end

  defp roots, do: Prima.Slots.status(Opus.Slots).root_active

  test "request_setup.open opens the setup form for its entry and the turn goes on",
       %{ctx: ctx, thread: thread} do
    ref = "r:local.openai:2.0.0"

    script!([
      calls([{"c1", "request_setup", %{"action" => "open", "entry_ref" => ref}}]),
      reply("ok")
    ])

    turn = accept!(ctx, thread, "set up the model")
    assert :completed = Task.await(run(ctx, turn), 30_000)
    user = ctx.user_id

    assert_receive %ThreadEvent{kind: :consent_required, data: %{ref: ^ref, user_id: ^user}},
                   5_000

    {:ok, steps} = Tape.steps(ctx, turn)
    assert %{outcome: "ok"} = Enum.find(steps, &(&1.kind == "ui"))
  end

  # The person's consent binds a profile to a timer; a turn cannot give
  # it, so its ask reaches the person as the form they press Create on.
  test "a turn's schedule of a reagent offers its sender the filled Schedules form, and makes none",
       %{ctx: ctx, thread: thread} do
    script!([calls([{"c1", "schedule", @schedule_ask}]), reply("ok")])

    turn = accept!(ctx, thread, "check the supplier every minute")
    assert :completed = Task.await(run(ctx, turn), 30_000)
    user = ctx.user_id

    assert_receive %ThreadEvent{
                     kind: :intents,
                     data: %{intents: [%{kind: "navigate", to: to, open: true}], user_id: ^user}
                   },
                   5_000

    assert ["/schedules", query] = String.split(to, "?")

    assert URI.decode_query(query) == %{
             "new" => "",
             "name" => "supplier-check",
             "cron_expression" => "* * * * *",
             "reference" => "r:local.http",
             "profile_id" => "prof_x",
             "function" => "api#head",
             "args" => ~s({"url":"https://x.invalid/"}),
             "missed_runs" => "catch_up",
             "catch_up_limit" => "3"
           }

    {:ok, steps} = Tape.steps(ctx, turn)
    assert [%{outcome: "ok"}] = Enum.filter(steps, &(&1.tool == "schedule"))
    assert {:ok, []} = Arca.CronSchedule.list(Sanctum.Context.actor(ctx), kind: "schedule")
  end

  # Only a turn that may move the screen (`ui.thread.show`'s rule) opens
  # the form; any other offers its link alone, and its answer is the same.
  @tag timeout: @turn_end_test_timeout
  test "a schedule's turn and a crew member's turn offer the filled form as a link that " <>
         "opens nothing",
       %{ctx: ctx, thread: daily} do
    # A schedule's turn runs in a filled athanor, as a member's turn does
    # (asked!/4): an unfilled one would start its fill under the turn,
    # which publishes under aqua/ while the member below is indexed.
    Sanctum.TestContext.ready!(ctx.athanor_id)
    user = ctx.user_id

    {:ok, %{turn: scheduled}} =
      Tape.accept(%{ctx | origin: :schedule}, daily.id, %{
        message: %{author: Prima.Author.system(), sent_by: "person", content: "check stock"},
        turn: %{agent: "aqua", requested_by: user}
      })

    script!([calls([{"c1", "schedule", @schedule_ask}]), reply("ok")])
    assert :completed = Task.await(run(ctx, scheduled), 30_000)
    stop_supervised!(ScriptedWorker)

    room = room!(ctx, daily, "reader", "Reader")
    :ok = Aqua.Runner.subscribe(Instances.a(), room.id, ctx.athanor_id)
    start_supervised!({ScriptedWorker, ref: @model, script: []})
    ScriptedWorker.script([calls([{"c1", "schedule", @schedule_ask}]), reply("ok")])
    {crew, _author, _sent_by} = asked!(ctx, daily, "reader", "check stock")
    assert %{status: "completed", agent: "reader"} = crew

    for {thread_id, turn} <- [{daily.id, scheduled}, {room.id, crew}] do
      assert_receive %ThreadEvent{
                       kind: :intents,
                       thread_id: ^thread_id,
                       data: %{intents: [%{kind: "navigate", to: "/schedules?" <> _} = link]}
                     },
                     5_000

      refute Map.has_key?(link, :open)

      assert [said] =
               for(
                 %{kind: "tool_result", turn_id: id} = row <- lines(ctx, thread_id),
                 id == turn.id,
                 do: row.content
               )

      assert said =~ "is linked under the chat"
    end

    assert {:ok, []} = Arca.CronSchedule.list(Sanctum.Context.actor(ctx), kind: "schedule")
  end

  # Nothing of an ask is dropped or defaulted, and no address is offered
  # that a listener would refuse to read.
  test "an ask the form cannot hold exactly is refused, saying what the form holds",
       %{ctx: ctx, thread: thread} do
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get(ctx.instance, ctx.athanor_id)
    bound = Application.fetch_env!(:cyfr, :max_request_line_length)
    long = &put_in(@schedule_ask, ["input", "args"], %{"url" => String.duplicate("a", &1)})
    fits = bound - request_line_bytes(athanor, long.(0))
    assert request_line_bytes(athanor, long.(fits)) == bound

    holds = "The person's Schedules form holds name, cron_expression"
    too_long = "too long for the person's Schedules form"

    asks = [
      {put_in(@schedule_ask, ["input", "args"], ["https://x.invalid/"]),
       [holds, "input's args are a JSON object"]},
      {%{@schedule_ask | "missed_runs" => "sometimes"},
       [holds, "missed_runs is skip or catch_up"]},
      {%{@schedule_ask | "name" => "supplier\ncheck"},
       [holds, "name is one line, with no line break or other control character"]},
      {Map.put(@schedule_ask, "at", "2027-01-01T09:00:00Z"),
       ["recurs by cron_expression", "a run at one time (at) is not on the form"]},
      {long.(10_000), [too_long, "on the Schedules page"]},
      {long.(fits + 1), [too_long]},
      {long.(fits), []}
    ]

    script!([
      calls(
        for({ask, _said} <- asks, do: {"c#{System.unique_integer([:positive])}", "schedule", ask})
      ),
      reply("ok")
    ])

    turn = accept!(ctx, thread, "check the supplier every minute")
    assert :completed = Task.await(run(ctx, turn), 30_000)

    {:ok, steps} = Tape.steps(ctx, turn)
    asked = steps |> Enum.filter(&(&1.tool == "schedule")) |> Enum.sort_by(& &1.seq)
    assert length(asked) == length(asks)

    for {step, {_ask, said}} <- Enum.zip(asked, asks) do
      if said == [] do
        assert step.outcome == "ok"
      else
        assert %{outcome: "error", error: error} = step
        for words <- said, do: assert(error =~ words)
      end
    end

    assert_receive %ThreadEvent{kind: :intents, data: %{intents: [%{to: to}]}}, 5_000
    assert to =~ String.duplicate("a", fits)
    refute_received %ThreadEvent{kind: :intents}
  end

  # The request line a browser sends for the offer of `ask`, under the
  # athanor's route, as `Aqua.Loop` measures it.
  defp request_line_bytes(athanor, ask) do
    input = ask["input"]

    query =
      ask
      |> Map.drop(["action", "input"])
      |> Map.merge(%{
        "new" => "",
        "function" => input["function"],
        "args" => Jason.encode!(input["args"])
      })
      |> Map.update("catch_up_limit", nil, &Integer.to_string/1)

    byte_size(
      "GET /a/" <>
        Sanctum.Tenancy.Athanors.route_slug(athanor) <>
        "/schedules?" <> URI.encode_query(query, :www_form) <> " HTTP/1.1\r\n"
    )
  end

  test "a later turn reads that a file of an earlier post was deleted from Files, and runs",
       %{ctx: ctx, thread: thread} do
    id = Prima.UUID7.generate_id("msg")

    {:ok, refs} =
      Aqua.Attachments.store(ctx, thread.id, id, [
        %{"filename" => "moon.png", "media_type" => "image/png", "bytes" => "PNG"},
        %{"filename" => "notes.txt", "media_type" => "text/plain", "bytes" => "notes"}
      ])

    {:ok, _} =
      Tape.accept(ctx, thread.id, %{
        message: %{
          id: id,
          author: ctx.user_id,
          sent_by: "person",
          content: "the moon tonight",
          payload: %{"attachments" => refs}
        }
      })

    [moon, _notes] = refs

    {:ok, _} =
      Arca.Files.delete(
        Sanctum.Context.actor(ctx),
        "threads/#{thread.id}/#{id}/#{moon["stored_name"]}"
      )

    script!([reply("noted")])
    turn = accept!(ctx, thread, "what did I send?")
    assert :completed = Task.await(run(ctx, turn), 30_000)

    %{input: %{"args" => %{"request" => %{"messages" => messages}}}} =
      Enum.find(ScriptedWorker.calls(), &(&1.input["function"] == @chat))

    texts = for m <- messages, b <- List.wrap(m["content"]), is_binary(b["text"]), do: b["text"]

    assert Enum.filter(texts, &(&1 =~ "can no longer be read")) == [
             "[The person deleted these files of posts in this thread; they can no longer " <>
               "be read: moon.png]"
           ]

    refute Enum.any?(texts, &(&1 =~ "notes.txt"))
  end

  # Astra's cost probe (#4046): what a round reads of storage for the files
  # of the posts its request carries, and none for those it does not.
  describe "the listings a model round makes" do
    setup %{ctx: ctx, thread: thread} do
      actor = Sanctum.Context.actor(ctx)

      for n <- 1..50 do
        id = Prima.UUID7.generate_id("msg")
        file = %{"filename" => "old.txt", "media_type" => "text/plain", "bytes" => "old"}
        {:ok, refs} = Aqua.Attachments.store(ctx, thread.id, id, [file])

        {:ok, _} =
          Threads.append(actor, thread.id, %{
            id: id,
            author: ctx.user_id,
            sent_by: "person",
            content: "old-post-#{n}",
            payload: %{"attachments" => refs}
          })
      end

      :ok
    end

    test "fifty posts the request carries are each listed once", %{ctx: ctx, thread: thread} do
      count_listings!()
      script!([reply("done")])
      turn = accept!(ctx, thread, "continue")
      assert :completed = Task.await(run(ctx, turn), 30_000)
      assert [_one] = Enum.filter(ScriptedWorker.calls(), &(&1.input["function"] == @chat))
      assert listings() == 50
    end

    test "fifty posts behind a compaction are not listed", %{ctx: ctx, thread: thread} do
      {:ok, _} =
        Threads.append(Sanctum.Context.actor(ctx), thread.id, %{
          author: Prima.Author.system(),
          sent_by: "aqua",
          kind: "compaction",
          content: "Earlier posts summarized",
          payload: %{"first_kept_seq" => 52, "summarized_through_seq" => 50}
        })

      count_listings!()
      script!([reply("done")])
      turn = accept!(ctx, thread, "continue")
      assert :completed = Task.await(run(ctx, turn), 30_000)

      %{input: %{"args" => %{"request" => %{"messages" => messages}}}} =
        Enum.find(ScriptedWorker.calls(), &(&1.input["function"] == @chat))

      refute Jason.encode!(messages) =~ "old-post-"
      assert listings() == 0
    end
  end

  defp count_listings! do
    Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, Aqua.LoopTest.CountStore)
    Prima.Test.Env.put_persistent_term(Aqua.LoopTest.CountStore.observer(), self())
  end

  defp listings(n \\ 0) do
    receive do
      {:listed, _path} -> listings(n + 1)
    after
      0 -> n
    end
  end

  test "a reply lands as rows before the turn ends, and the root is let go", %{
    ctx: ctx,
    thread: thread
  } do
    turn = accept!(ctx, thread, "@aqua hello")
    script!([{:probe, self()}, reply("hi there")])
    before = roots()

    task = run(ctx, turn)

    # While the model answers, the loop holds the root on its own process.
    assert_receive {:scripted_probe, worker, _child}, 10_000

    assert roots() == before + 1
    holders = Prima.Slots.status(Opus.Slots).holders
    assert Enum.any?(holders, &(&1.pid == inspect(task.pid) and &1.class == :root))
    refute Enum.any?(holders, &(&1.pid == inspect(task.pid) and &1.class == :child))
    assert {:ok, %{status: "running", root_execution_id: root}} = Tape.turn(ctx, turn.id)
    assert is_binary(root)
    send(worker, :continue)

    assert :completed = Task.await(task, 30_000)

    assert {:ok, %{status: "completed", agent_capability_digest: digest}} =
             Tape.turn(ctx, turn.id)

    assert is_binary(digest)
    assert roots() == before
    assert_receive %ThreadEvent{kind: :message, data: %{kind: "text", content: "hi there"}}, 5_000
    assert_receive %ThreadEvent{kind: :usage, data: %{input: 10, output: 5}}, 5_000
    assert_receive %ThreadEvent{kind: :turn_finished}, 5_000

    assert {:ok, [%{kind: "model", dispatch_state: "closed", outcome: "ok"}]} =
             Tape.steps(ctx, turn)

    assert %{status: "completed"} = Arca.Repo.get(Arca.Schemas.Execution, root)

    assert [%{execution_id: child}] =
             Enum.filter(ScriptedWorker.calls(), &(&1.input["function"] == @chat))

    assert %{status: "completed", parent_execution_id: ^root} =
             Arca.Repo.get(Arca.Schemas.Execution, child)
  end

  test "the keeper renews nothing from the turn's terminal write until the release stops it", %{
    ctx: ctx,
    thread: thread
  } do
    script!([])
    Cyfr.Test.KeeperProbe.watch()

    keeper_suspended_at_end!(fn ->
      turn = accept!(ctx, thread, "@aqua hello")
      ScriptedWorker.script([reply("hi there")])
      assert :completed = Task.await(run(ctx, turn), 30_000)
    end)
  end

  test "a turn that never ran ends with its keeper suspended too", %{ctx: ctx, thread: thread} do
    start_supervised!(
      {ScriptedWorker,
       ref: @model,
       script: [],
       describe: {:declined, %{"kind" => "unknown-model", "message" => "not a model"}}}
    )

    Cyfr.Test.KeeperProbe.watch()

    keeper_suspended_at_end!(fn ->
      turn = accept!(ctx, thread, "@aqua hello")
      assert {:failed, {:unknown_model, _}} = Task.await(run(ctx, turn), 30_000)
    end)
  end

  @keeper_runs 5

  # Runs `scenario`, a fresh turn each time, until the probe reads the one
  # attempt-ending write's keeper as suspended. The probe answers `:unknown`
  # when its look ran out before the keeper settled, which says neither, so
  # the scenario runs again, at most `@keeper_runs` times; `:renewing`, or
  # any other count of writes, fails at once.
  defp keeper_suspended_at_end!(scenario, seen \\ []) do
    scenario.()

    case attempt_endings() do
      [:suspended] ->
        :ok

      [:unknown] = observed when length(seen) + 1 < @keeper_runs ->
        keeper_suspended_at_end!(scenario, [observed | seen])

      [:unknown] = observed ->
        flunk(
          "the keeper's state at the attempt's end stayed inconclusive over " <>
            "#{@keeper_runs} runs: #{inspect(Enum.reverse([observed | seen]))}"
        )

      observed ->
        flunk(
          "expected one attempt-ending write with its keeper suspended, read #{inspect(observed)}"
        )
    end
  end

  defp attempt_endings do
    receive do
      {:attempt_ended, state} -> [state | attempt_endings()]
    after
      0 -> []
    end
  end

  # The files hand is not scripted: it runs on the runtime's worker service.
  test "hands run as children in workers, reads beside each other, and the response is persisted before they run",
       %{
         ctx: ctx,
         thread: thread
       } do
    turn = accept!(ctx, thread, "@aqua look around")

    script!([
      calls(
        [
          {"c1", "files", %{"action" => "list", "path" => "data"}},
          {"c2", "files", %{"action" => "tree", "path" => "data"}}
        ],
        "looking"
      ),
      reply("done looking")
    ])

    assert :completed = Task.await(run(ctx, turn), 60_000)

    {:ok, steps} = Tape.steps(ctx, turn)

    assert [
             %{kind: "model"},
             %{kind: "tool", tool: "files", action: "list"} = list,
             %{kind: "tool", action: "tree"} = tree,
             %{kind: "model"}
           ] = steps

    for step <- [list, tree] do
      assert step.dispatch_state == "closed"
      assert step.outcome == "ok"
      assert is_binary(step.result_message_id)
      assert is_binary(step.child_execution_id)

      assert %{status: "completed", parent_execution_id: root} =
               Arca.Repo.get(Arca.Schemas.Execution, step.child_execution_id)

      assert root == turn_root(ctx, turn)
    end

    # The response's rows: the text, one tool_call per call, then results.
    rows = Threads.messages(Sanctum.Context.actor(ctx), thread.id)
    kinds = Enum.map(rows, & &1.kind)

    assert kinds == [
             "text",
             "text",
             "tool_call",
             "tool_call",
             "tool_result",
             "tool_result",
             "text"
           ]

    # Nothing stays charged against the turn's reservation.
    {:ok, %{budget_id: budget_id}} = Tape.turn(ctx, turn.id)
    assert {:ok, []} = Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), budget_id)
    assert_receive %ThreadEvent{kind: :tool_activity, data: %{entries: [_ | _]}}, 5_000
  end

  # ---------------------------------------------------------------------------
  # A member's calls
  # ---------------------------------------------------------------------------

  # The same calls for the soul and for a crew member of the athanor's own
  # on the soul's brain, which is offered the soul's tools: a read, a write
  # the catalog makes and a write a hand makes.
  @list %{"action" => "list", "path" => "data"}
  @keep %{"action" => "keep", "name" => "status", "content" => "all well"}
  @write %{"action" => "write", "path" => "data/x.md", "content" => "y"}

  for {name, title} <- [{"aqua", "Aqua"}, {"reader", "Reader"}] do
    @tag timeout: @turn_end_test_timeout
    test "#{title} runs a read, a catalog write and a hand's write it is offered",
         %{ctx: ctx, thread: daily} do
      name = unquote(name)
      room = room!(ctx, daily, name, unquote(title))
      start_supervised!({ScriptedWorker, ref: [@model, "r:local.files"], script: []})

      ScriptedWorker.script([
        calls([{"c1", "files", @list}, {"c2", "notes", @keep}]),
        {:ok, []},
        calls([{"c3", "files", @write}]),
        {:ok, @written},
        reply("tidied")
      ])

      {turn, author, sent_by} = asked!(ctx, daily, name, "tidy up")
      assert %{status: "completed", agent: ^name} = turn

      assert step_rows(ctx, turn) == [
               model_row("ok"),
               call_row("files", "list", "ok", nil),
               call_row("notes", "keep", "ok", nil),
               model_row("ok"),
               call_row("files", "write", "ok", nil),
               model_row("ok")
             ]

      # Every call ran, each result a line in the thread.
      turn_id = turn.id
      agent = Prima.Author.agent()
      system = Prima.Author.system()
      list_result = Jason.encode!([], pretty: true)
      write_result = Jason.encode!(@written, pretty: true)

      keep_result =
        Jason.encode!(%{"athanor_id" => ctx.athanor_id, "kept" => "status", "replaced" => false},
          pretty: true
        )

      assert lines(ctx, room.id) == [
               line("text", author, sent_by, "tidy up", turn_id),
               line("tool_call", agent, name, "files", turn_id),
               line("tool_call", agent, name, "notes", turn_id),
               line("tool_result", system, name, list_result, turn_id),
               line("tool_result", system, name, keep_result, turn_id),
               line("tool_call", agent, name, "files", turn_id),
               line("tool_result", system, name, write_result, turn_id),
               line("text", agent, name, "tidied", turn_id)
             ]

      # The note was kept in the turn's chain, on the guest plane: its
      # provenance comes from the host's lineage, never from the call's
      # own arguments, and it names Aqua as its keeper.
      room_id = room.id
      root = turn.root_execution_id

      assert {:ok, %{content: "all well", thread: ^room_id, execution: ^root, kept_by: ^agent}} =
               Aqua.Notes.read(ctx, "status")

      # The hand's child ran the write.
      {:ok, steps} = Tape.steps(ctx, turn)
      write = Enum.find(steps, &(&1.action == "write"))

      assert [_ran] =
               Enum.filter(ScriptedWorker.calls(), &(&1.execution_id == write.child_execution_id))
    end
  end

  # A soul whose file still lists its tools under `tool_policy:` is refused
  # whole: posted to in the thread it last answered, its turn never runs and
  # says why where the person reads it.
  @tag timeout: @turn_end_test_timeout
  test "a soul whose file holds tool_policy, posted to where it last answered, ends its turn " <>
         "unrun with the line that says what to change, and dispatches nothing",
       %{ctx: ctx, thread: thread} do
    script!([reply("hi")])
    answered = post!(ctx, thread, "hello")
    assert %{status: "completed", agent: "aqua"} = answered

    # The file as it stood before `tools:`, still holding `tool_policy:`.
    actor = Sanctum.Context.actor(ctx)
    {:ok, bytes} = Arca.get(actor, Compendium.AquaPath.soul_file())

    held =
      String.replace(bytes, "title: Aqua\n", "title: Aqua\ntool_policy:\n  notes.keep: auto\n")

    refute held == bytes
    :ok = Arca.put(actor, Compendium.AquaPath.soul_file(), held)
    assert {:error, :tool_policy_retired} = Compendium.AgentIndex.snapshot(ctx, "aqua")

    unrun = post!(ctx, thread, "and now?")
    line = Prima.AgentRef.tool_policy_retired()
    assert %{status: "failed", agent: "aqua", error: ^line, root_execution_id: nil} = unrun
    turn_id = unrun.id

    assert for(%{turn_id: ^turn_id} = line <- lines(ctx, thread.id), do: line) == [
             line("text", ctx.user_id, "person", "and now?", turn_id),
             line(
               "system",
               Prima.Author.system(),
               "aqua",
               Prima.AgentRef.tool_policy_retired(),
               turn_id
             )
           ]

    assert step_rows(ctx, unrun) == []
    assert [_answered] = chat_messages()
  end

  # The soul's list names one action an entry: a file that names a tool's
  # actions as a wildcard is refused whole, and the line names the entry.
  @tag timeout: @turn_end_test_timeout
  test "a soul whose tools list holds a wildcard, posted to where it last answered, ends its " <>
         "turn unrun with the line that names the entry, and dispatches nothing",
       %{ctx: ctx, thread: thread} do
    script!([reply("hi")])
    answered = post!(ctx, thread, "hello")
    assert %{status: "completed", agent: "aqua"} = answered

    actor = Sanctum.Context.actor(ctx)
    {:ok, bytes} = Arca.get(actor, Compendium.AquaPath.soul_file())
    held = String.replace(bytes, "tools:\n", "tools:\n  - storage.*\n", global: false)
    refute held == bytes
    :ok = Arca.put(actor, Compendium.AquaPath.soul_file(), held)

    assert {:error, {:tools_invalid_entry, "storage.*"}} =
             Compendium.AgentIndex.snapshot(ctx, "aqua")

    unrun = post!(ctx, thread, "and now?")
    line = Prima.AgentRef.tools_entry_invalid("storage.*")
    assert %{status: "failed", agent: "aqua", error: ^line, root_execution_id: nil} = unrun
    turn_id = unrun.id

    assert for(%{turn_id: ^turn_id} = line <- lines(ctx, thread.id), do: line) == [
             line("text", ctx.user_id, "person", "and now?", turn_id),
             line("system", Prima.Author.system(), "aqua", line, turn_id)
           ]

    assert step_rows(ctx, unrun) == []
    assert [_answered] = chat_messages()
  end

  test "a soul whose file names no tools offers nothing: its request carries only the ui event " <>
         "and request_setup",
       %{ctx: ctx, thread: thread} do
    script!([reply("hi"), reply("hi again")])

    # The shipped soul is offered its list.
    turn = accept!(ctx, thread, "@aqua hello")
    assert :completed = Task.await(run(ctx, turn), 30_000)

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "tools" => nil})

    consent!(ctx, "aqua")
    {:ok, bytes} = Arca.get(Sanctum.Context.actor(ctx), Compendium.AquaPath.soul_file())
    refute bytes =~ "tools:"

    bare = accept!(ctx, thread, "@aqua hello again")
    assert :completed = Task.await(run(ctx, bare), 30_000)

    [shipped, offered_nothing] =
      for %{input: %{"function" => @chat, "args" => %{"request" => params}}} <-
            ScriptedWorker.calls(),
          do: Map.take(params, ["tools", "provider-tools"])

    assert "files" in Enum.map(shipped["tools"], & &1["name"])

    # The tools the request carries are the definitions as the brain's
    # interface writes them (`Aqua.ModelChat`).
    %{"args" => %{"request" => none}} =
      Aqua.ModelChat.chat(%{
        "model" => "m",
        "messages" => [],
        "tools" => Aqua.Loop.Request.tool_definitions(%{}),
        "provider_tools" => []
      })

    assert offered_nothing == Map.take(none, ["tools", "provider-tools"])

    assert Enum.map(offered_nothing["tools"], & &1["name"]) == ["ui", "request_setup"]
  end

  test "the person's browser setting turned off while the model answers refuses a browser " <>
         "call the turn was offered as it began, in the browser's own words",
       %{ctx: ctx, thread: thread} do
    assert {:ok, true} = Aqua.BrowserSetting.allowed?(ctx)

    script!([
      {:hold, self()},
      calls([{"c1", "browser", %{"action" => "read"}}]),
      reply("the browser is off")
    ])

    turn = accept!(ctx, thread, "@aqua read the page")
    task = run(ctx, turn)
    assert_receive {:scripted_probe, worker, _}, 30_000
    assert {:ok, false} = Aqua.BrowserSetting.put(ctx, false)
    send(worker, :continue)
    assert :completed = Task.await(task, 60_000)

    # It was offered: the request the call answered named the browser.
    [%{"tools" => tools} | _] =
      for %{input: %{"function" => @chat, "args" => %{"request" => params}}} <-
            ScriptedWorker.calls(),
          do: params

    assert "browser" in Enum.map(tools, & &1["name"])

    assert step_rows(ctx, turn) == [
             model_row("ok"),
             call_row(
               "browser",
               "read",
               "denied",
               Aqua.Providers.Browser.turned_off(),
               "replay_safe"
             ),
             model_row("ok")
           ]

    agent = Prima.Author.agent()
    off = Aqua.Providers.Browser.turned_off()

    assert lines(ctx, thread.id) == [
             line("text", ctx.user_id, "person", "@aqua read the page", turn.id),
             line("tool_call", agent, "aqua", "browser", turn.id),
             line("tool_result", Prima.Author.system(), "aqua", off, turn.id),
             line("text", agent, "aqua", "the browser is off", turn.id)
           ]

    # Refused before it was dispatched: the gate never saw it.
    assert {:ok, []} = Arca.DecisionLog.list(Sanctum.Context.actor(ctx), tool: "browser")
  end

  # The member's thread: for the soul, the daily thread; for a crew member
  # of the athanor's own, its thread under the daily one.
  defp room!(_ctx, daily, "aqua", _title), do: daily

  defp room!(ctx, daily, name, title) do
    member!(ctx, name, title)
    {:ok, child} = Threads.crew_thread(Sanctum.Context.actor(ctx), daily.id, name)
    child
  end

  # The crew's one grant, Aqua's, walked again as a person walks it; it
  # names no brain, whose own grant holds its key. A crew member holds no
  # grant of its own, so there is none to walk for it.
  defp consent!(ctx, name) do
    if Prima.AgentRef.soul?(name),
      do: walk!(ctx, %{ref: @soul}),
      else: :ok
  end

  # A crew member of the athanor's own, on the soul's brain.
  defp member!(ctx, name, title) do
    :ok =
      Arca.put(
        Sanctum.Context.actor(ctx),
        Compendium.AquaPath.crew_file(name),
        "---\ntitle: #{title}\ndescription: Reads and tidies.\nbrain_ref: #{@model}\n" <>
          "model: claude-sonnet-5-5\n---\n"
      )

    {:ok, _} = Compendium.AgentIndex.sync(ctx)
    consent!(ctx, name)
  end

  # A person's post into `room` through its runner, as the console sends
  # it, in a filled athanor (`Sanctum.Provisioning.ready/1`): the turn it
  # opened, once that turn has ended.
  defp post!(ctx, room, text), do: ended!(ctx, send!(ctx, room, text))

  # The job `text` for `name`: the soul's is the person's post in the
  # daily thread, a member's Aqua's request of it there, delivered into
  # its own thread. The turn it opened, once ended, and the author and
  # sender of its opening line.
  defp asked!(ctx, daily, "aqua", text), do: {post!(ctx, daily, text), ctx.user_id, "person"}

  defp asked!(ctx, daily, name, text) do
    Sanctum.TestContext.ready!(ctx.athanor_id)

    {:ok, %{message: request}} =
      Tape.accept(ctx, daily.id, %{
        message: %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          addressee: name,
          status: "pending",
          content: text
        },
        request: %{
          member: name,
          task: text,
          options: %{},
          person_id: ctx.user_id,
          origin: :interactive
        }
      })

    assert {:ok, %{"applied" => 1}} = Aqua.Crew.drain(Instances.a(), ctx.athanor_id)
    [child] = Threads.children(Sanctum.Context.actor(ctx), daily.id)

    [%{turn_id: turn_id}] =
      Enum.filter(
        Threads.messages(Sanctum.Context.actor(ctx), child.id),
        &(Tape.payload(&1)["request_id"] == request.id)
      )

    {ended!(ctx, turn_id), Prima.Author.agent(), "aqua"}
  end

  defp send!(ctx, room, text) do
    Sanctum.TestContext.ready!(ctx.athanor_id)
    {:ok, %{turn_id: turn_id}} = Aqua.Runner.send_message(ctx, room.id, text)
    turn_id
  end

  # The loop's own waits, which read nothing (`Aqua.Loop`).
  @quiet [:harness_wait, :awaiting, :collect]

  # Waits until the loop sits in one of its own waits with nothing to read:
  # a process waiting on the store's answer waits too, so its status alone
  # says nothing.
  defp idle!(pid) do
    wait_until(
      fn ->
        case Process.info(pid, [:current_function, :message_queue_len]) do
          nil -> true
          [current_function: {Aqua.Loop, wait, _}, message_queue_len: 0] -> wait in @quiet
          _reading -> false
        end
      end,
      10_000,
      "the loop to wait with nothing to read"
    )
  end

  # Waits until a server waits for its next message with none queued.
  defp serving!(pid) do
    wait_until(
      fn ->
        Process.info(pid, [:current_function, :message_queue_len]) ==
          [current_function: {:gen_server, :loop, 5}, message_queue_len: 0]
      end,
      10_000,
      "the server to wait with nothing queued"
    )
  end

  defp ended!(ctx, turn_id) do
    # ExUnit can kill the test before the wait expires. Read before the
    # sandbox's on_exit callbacks stop the runner and release ownership.
    diagnostic = {:turn_end, turn_id}
    on_exit(diagnostic, fn -> report_unended(ctx, turn_id) end)

    wait_until(
      fn -> ended?(ctx, turn_id) end,
      60_000,
      "turn #{turn_id} to end"
    )

    {:ok, turn} = Tape.turn(ctx, turn_id)
    on_exit(diagnostic, fn -> :ok end)
    turn
  end

  defp report_unended(ctx, turn_id) do
    holder = live_pid(Aqua.Loop.holder(Instances.a(), turn_id))

    snapshot =
      case Tape.turn(ctx, turn_id) do
        {:ok, turn} ->
          steps =
            with {:ok, steps} <- Tape.steps(ctx, turn) do
              Enum.map(steps, &{&1.kind, &1.dispatch_state})
            end

          %{
            status: turn.status,
            paused_reason: turn.paused_reason,
            recovery_attempts: turn.recovery_attempts,
            recovery_limit: turn.recovery_limit,
            launch_step_id: turn.launch_step_id,
            steps: steps,
            loop: holder,
            runner: live_pid(Aqua.Runner.whereis(Instances.a(), turn.thread_id)),
            steer_pending: Tape.steer_pending?(ctx, turn)
          }

        {:error, reason} ->
          %{turn: {:unreadable, reason}, loop: holder}
      end

    IO.puts(:stderr, "Turn #{turn_id} end wait failed. #{inspect(snapshot, limit: :infinity)}")
  end

  defp live_pid(pid), do: if(is_pid(pid) and Process.alive?(pid), do: pid)

  defp ended?(ctx, turn_id) do
    case Tape.turn(ctx, turn_id) do
      {:ok, turn} -> Tape.terminal?(turn)
      _unread -> false
    end
  end

  # A turn's steps whole, but for what a run mints for each: its ids, its
  # times, the digest of its request, and its usage. A
  # model step names the brain release the turn pinned.
  defp step_rows(ctx, turn) do
    {:ok, %{brain_ref: pinned}} = Tape.turn(ctx, turn.id)
    {:ok, steps} = Tape.steps(ctx, turn)

    for step <- steps do
      step =
        if step.kind == "model" and step.tool == pinned, do: %{step | tool: :pinned}, else: step

      Map.take(step, [
        :kind,
        :purpose,
        :tool,
        :action,
        :dispatch_state,
        :outcome,
        :error,
        :recovery,
        :generation,
        :cancel_requested_at
      ])
    end
  end

  defp model_row(outcome, error \\ nil),
    do: %{
      kind: "model",
      purpose: "chat",
      tool: :pinned,
      action: "chat",
      dispatch_state: "closed",
      outcome: outcome,
      error: error,
      recovery: nil,
      generation: 0,
      cancel_requested_at: nil
    }

  # A call's step: a read reviewed replay-safe says so.
  defp call_row(tool, action, outcome, error, recovery \\ :by_kind) do
    recovery =
      if recovery == :by_kind,
        do: if(Aqua.Kinds.kind_for(tool, action) == :read, do: "replay_safe"),
        else: recovery

    %{
      kind: "tool",
      purpose: "chat",
      tool: tool,
      action: action,
      dispatch_state: "closed",
      outcome: outcome,
      error: error,
      recovery: recovery,
      generation: 0,
      cancel_requested_at: nil
    }
  end

  # The thread's lines whole, as a person reads them: their kind, who wrote
  # each and for whom, its words, the id its sender gave it and its turn.
  defp lines(ctx, thread_id) do
    for row <- Threads.messages(Sanctum.Context.actor(ctx), thread_id),
        do: Map.take(row, [:kind, :author, :sent_by, :content, :client_id, :turn_id])
  end

  defp line(kind, author, sent_by, content, turn_id),
    do: %{
      kind: kind,
      author: author,
      sent_by: sent_by,
      content: content,
      client_id: nil,
      turn_id: turn_id
    }

  # The messages of each chat request the model was sent, in order, in the
  # brain's interface's JSON form.
  defp chat_messages do
    for %{input: %{"function" => @chat, "args" => %{"request" => %{"messages" => messages}}}} <-
          ScriptedWorker.calls(),
        do: messages
  end

  # Messages of Prima.Model's grammar as the brain's interface writes them
  # (`Aqua.ModelChat.message/1`), which is how the brain is sent them.
  defp json_form(messages), do: Enum.map(messages, &Aqua.ModelChat.message/1)

  defp tool_result(id, name, content, error?),
    do: %{
      "type" => "tool_result",
      "tool_call_id" => id,
      "name" => name,
      "content" => content,
      "is_error" => error?
    }

  test "an outside server's tool the soul is not offered is refused as its result, by its " <>
         "name before it resolves: one with a null or a decimal argument too",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua search for it")

    script!([
      calls([
        {"c1", "github__search", %{"q" => "x"}},
        {"c2", "github__search", %{"q" => nil}},
        {"c3", "github__search", %{"q" => "x", "limit" => 1.5}}
      ]),
      reply("not searched")
    ])

    assert :completed = Task.await(run(ctx, turn), 60_000)
    {:ok, steps} = Tape.steps(ctx, turn)
    [search, null, decimal] = Enum.filter(steps, &(&1.kind == "tool"))

    assert {search.tool, search.action, search.dispatch_state, search.outcome, search.error} ==
             {"github:search", nil, "closed", "denied",
              "github:search is not one of the tools this work has"}

    for unhanded <- [null, decimal] do
      assert {unhanded.dispatch_state, unhanded.outcome, unhanded.error} ==
               {"closed", "denied", "github:search is not one of the tools this work has"}
    end
  end

  test "each call a response records runs as its own row says, though two calls share an id: " <>
         "the second of the same id is not recorded and runs nothing",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua search twice")

    script!([
      calls([
        {"a", "github__search", %{"q" => "x"}},
        {"a", "github__search", %{"q" => nil}},
        {"b", "github__search", %{"q" => "x", "limit" => 1.5}}
      ]),
      reply("not searched")
    ])

    assert :completed = Task.await(run(ctx, turn), 60_000)
    {:ok, steps} = Tape.steps(ctx, turn)

    assert Enum.map(Enum.filter(steps, &(&1.kind == "tool")), &{&1.outcome, &1.error}) == [
             {"denied", "github:search is not one of the tools this work has"},
             {"denied", "github:search is not one of the tools this work has"}
           ]
  end

  test "an ask by a name its harness was not handed is refused, though the name resolves to a " <>
         "tool it was handed",
       %{ctx: ctx, thread: thread} do
    # Aqua is handed storage and no files: a files read inside the storage
    # boundary resolves to storage.read (`Aqua.Loop.Binding`).
    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "update",
        "name" => "aqua",
        "tools_remove" =>
          ~w(files.delete files.edit files.grep files.list files.read files.search files.tree
             files.write)
      })

    consent!(ctx, "aqua")
    turn = accept!(ctx, thread, "@aqua read it")
    script!([calls([{"c1", "files.read", %{"path" => "data/storage/k.json"}}]), reply("done")])
    assert :completed = Task.await(run(ctx, turn), 60_000)

    {:ok, steps} = Tape.steps(ctx, turn)
    [asked] = Enum.filter(steps, &(&1.kind == "tool"))

    assert {asked.tool, asked.outcome, asked.error} ==
             {"storage", "denied", "files.read is not one of the tools this work has"}
  end

  test "two rounds that reuse one call id are each answered by their own row",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua close it twice")
    close = %{"kind" => "ui.overlay.close"}
    script!([calls([{"a", "ui", close}]), calls([{"a", "ui", close}]), reply("closed")])

    assert :completed = Task.await(run(ctx, turn), 60_000)
    {:ok, steps} = Tape.steps(ctx, turn)
    [first, second] = Enum.filter(steps, &(&1.kind == "ui"))

    # Two steps, each its round's, each closed with a result row of its own
    # that names its own call.
    assert first.idempotency_key != second.idempotency_key
    assert {first.outcome, second.outcome} == {"ok", "ok"}
    assert first.result_message_id != second.result_message_id

    assert length(Enum.filter(steps, &(&1.kind == "model"))) == 3

    # The last round's request answers each call with its own result,
    # though both carry the provider's one id.
    [_first, _second, last] =
      for %{input: %{"function" => @chat, "args" => %{"request" => params}}} <-
            ScriptedWorker.calls(),
          do: params

    answered =
      for %{"content" => blocks} when is_list(blocks) <- last["messages"],
          %{"tool-result" => %{"tool-call-id" => "a"}} <- blocks,
          do: :answered

    assert answered == [:answered, :answered]
  end

  test "a turn's usage names the model the brain says answered, and a count it did not " <>
         "tell leaves the accounting partial, never a zero",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua count")

    script!([
      %{
        "model" => "resolved-model",
        "content" => [%{"type" => "text", "text" => "counted"}],
        "stop_reason" => "end_turn",
        "usage" => %{"input_tokens" => 10}
      }
    ])

    assert :completed = Task.await(run(ctx, turn), 60_000)

    assert Tape.usage(ctx, thread.id) ==
             %{input: 10, output: 0, models: ["resolved-model"], accounting: :partial}
  end

  # A call that runs is still the chain's to admit (§5.4): it goes through
  # the gate, in the chain, under the authority as it stands when the call
  # is made, whatever the turn's offered set let run.
  test "a call whose authority was withdrawn while the model answered is refused at the gate",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua keep a note")

    script!([
      {:hold, self()},
      calls([{"c1", "notes", %{"action" => "keep", "name" => "n", "content" => "remember"}}]),
      reply("not kept")
    ])

    task = run(ctx, turn)
    assert_receive {:scripted_probe, worker, _}, 30_000
    {:ok, running} = Tape.turn(ctx, turn.id)
    actor = Sanctum.Context.actor(ctx)
    {:ok, refused_before} = Arca.DecisionLog.list(actor, tool: "notes", admission: :refused)

    # The invoke budget the call needs is withdrawn: the turn's
    # reservation admits no further charge.
    {1, _} =
      Arca.Repo.update_all(
        from(r in Arca.Schemas.BudgetReservation, where: r.id == ^running.budget_id),
        set: [cap: 0]
      )

    send(worker, :continue)
    _ = Task.await(task, 60_000)

    {:ok, steps} = Tape.steps(ctx, turn)

    assert %{dispatch_state: "closed", outcome: "denied"} =
             Enum.find(steps, &(&1.action == "keep"))

    assert {:error, _} = Aqua.Notes.read(ctx, "n")

    # The refusal is the chain's: the one authority refusal of a notes call
    # the turn made, decided in the chain. The turn's root records no
    # admission call here, so the decision's parent is nil and names
    # nothing; the call's request-log row carries the host-stamped lineage
    # the gate judged it under, which names this turn's root and thread.
    {:ok, refused} = Arca.DecisionLog.list(actor, tool: "notes", admission: :refused)
    user_id = ctx.user_id

    assert [
             %Prima.Decision{
               call_id: call_id,
               plane: :in_chain,
               action: "keep",
               user_id: ^user_id,
               refusal_class: :forbidden
             }
           ] = refused -- refused_before

    root = running.root_execution_id
    thread_id = thread.id
    assert is_binary(root) and is_binary(thread_id)
    %Arca.Schemas.McpLog{input: input} = Arca.Repo.get(Arca.Schemas.McpLog, call_id)

    assert %{"root_execution_id" => ^root, "thread_id" => ^thread_id} = Jason.decode!(input)
  end

  test "a turn pins the brain release it runs on; its continuation runs only that release, and only one of Aqua's brains",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua fetch it")
    start_supervised!({ScriptedWorker, ref: [@model, "r:local.http"], script: []})

    ScriptedWorker.script([
      calls([{"c1", "http", %{"action" => "get", "url" => "https://example.test/x"}}]),
      {:crash, :before_response}
    ])

    assert {:paused, :uncertain} = Task.await(run(ctx, turn), 60_000)

    assert {:ok, %{brain_ref: "r:local.openai:" <> _ = pinned} = paused} =
             Tape.turn(ctx, turn.id)

    # A spec is built on the pinned release alone, and only on one of
    # Aqua's brains: a release of the list not installed here, and an
    # installed reagent the list does not name, whatever it exports, are
    # refused.
    {:ok, authority} = Opus.authority_for(ctx, :default, @soul)

    for {ref, refusal} <- [
          {"r:local.openai:0.0.1", :brain_not_installed},
          {"r:local.files:1.0.0", :not_a_brain}
        ] do
      assert {:error, {^refusal, ^ref}} =
               Aqua.Loop.Turn.build(ctx, %{paused | brain_ref: ref},
                 authority: authority,
                 excerpt?: false
               )
    end

    # The sender's next line continues it.
    {:ok, _} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "go on"},
        steer_turn_id: turn.id
      })

    ScriptedWorker.script([reply("done")])

    assert :completed =
             Task.await(
               Task.async(fn ->
                 Aqua.Loop.run_nested(ctx: ctx, turn_id: turn.id, mode: :resume)
               end),
               60_000
             )

    assert {:ok, %{brain_ref: ^pinned}} = Tape.turn(ctx, turn.id)
  end

  # A post lands while a call runs; the calls after it are skipped, and the
  # model is asked again. Each call is answered by its own result, the
  # skipped one's naming it, right after the calls, and the post reads
  # after them, where the round that carried it placed it: no made-up
  # unknown outcome, no result that names no call, and nothing between a
  # call and its result, which providers refuse.
  test "a post that lands while a call runs skips the calls after it, each answered by its own " <>
         "result right after the calls, and the post after them, in the next request",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua keep a note")
    write = %{"action" => "write", "path" => "data/x.md", "content" => "y"}
    keep = %{"action" => "keep", "name" => "n", "content" => "x"}
    start_supervised!({ScriptedWorker, ref: [@model, "r:local.files"], script: []})

    ScriptedWorker.script([
      calls([{"c1", "files", write}, {"c2", "notes", keep}]),
      {:hold, self()},
      {:ok, @written},
      reply("ok, dropped")
    ])

    task = run(ctx, turn)

    # The write runs: the person posts.
    assert_receive {:scripted_probe, worker, _}, 30_000

    {:ok, _} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "actually, never mind"},
        steer_turn_id: turn.id
      })

    send(worker, :continue)
    assert :completed = Task.await(task, 60_000)

    assert [_first, messages] = chat_messages()

    assert messages ==
             json_form([
               %{
                 "role" => "user",
                 "content" => [%{"type" => "text", "text" => "@aqua keep a note"}]
               },
               %{
                 "role" => "assistant",
                 "content" => [
                   %{
                     "type" => "tool_call",
                     "id" => "c1",
                     "name" => "files",
                     "arguments" => write
                   },
                   %{"type" => "tool_call", "id" => "c2", "name" => "notes", "arguments" => keep}
                 ]
               },
               %{
                 "role" => "tool",
                 "content" => [
                   tool_result(
                     "c1",
                     "files",
                     Aqua.Reader.outside(
                       Aqua.Reader.mark(Instances.a(), thread.id),
                       "files",
                       Jason.encode!(@written, pretty: true)
                     ),
                     false
                   ),
                   tool_result("c2", "notes", "a newer message arrived", false)
                 ]
               },
               %{
                 "role" => "user",
                 "content" => [%{"type" => "text", "text" => "actually, never mind"}]
               }
             ])

    {:ok, steps} = Tape.steps(ctx, turn)
    assert %{action: "keep", outcome: "skipped"} = Enum.find(steps, &(&1.action == "keep"))
    assert {:error, _} = Aqua.Notes.read(ctx, "n")
  end

  # A turn continued from its rows with a post waiting skips what its
  # response still proposed, undecided, and asks the model again
  # (`Aqua.Loop`'s settle). The runner dies while the turn's read runs,
  # the click after it still proposed, and the person has posted; the
  # runner started after it takes the turn over. The browser is turned off
  # too: a click decided again would be refused in the browser's words,
  # where a skipped one is never decided.
  @tag timeout: @turn_end_test_timeout
  test "a turn taken over with a post waiting skips the calls its response still proposed, " <>
         "and its model answers the post",
       %{ctx: ctx, thread: thread} do
    list = %{"action" => "list", "path" => "data"}
    click = %{"action" => "click", "ref" => "e1"}
    start_supervised!({ScriptedWorker, ref: [@model, "r:local.files"], script: []})

    ScriptedWorker.script([
      calls([{"c1", "files", list}, {"c2", "browser", click}]),
      {:hold, self()},
      reply("left it")
    ])

    turn_id = send!(ctx, thread, "tidy up")
    assert_receive {:scripted_probe, _held_read, _child}, 30_000

    {:ok, _} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "actually, leave it"},
        steer_turn_id: turn_id
      })

    assert {:ok, false} = Aqua.BrowserSetting.put(ctx, false)
    Process.exit(Aqua.Runner.whereis(Instances.a(), thread.id), :kill)
    turn = ended!(ctx, turn_id)

    assert %{status: "completed", error: nil, recovery_attempts: 1} = turn

    # The read, opened again for its replay, and the click are skipped,
    # neither run nor decided again.
    assert step_rows(ctx, turn) == [
             model_row("ok"),
             %{call_row("files", "list", "skipped", nil) | generation: 1},
             call_row("browser", "click", "skipped", nil),
             model_row("ok")
           ]

    # The model is asked again with each skipped call answered by its own
    # skipped result right after the calls, then the post and the restart
    # the takeover wrote, in the order they were written.
    skipped = "a newer message arrived"

    restarted =
      "[The assistant's work here was interrupted before it finished; tools may have " <>
        "partially executed. the server restarted while the assistant was working]"

    assert [_first, second] = chat_messages()

    assert second ==
             json_form([
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "tidy up"}]},
               %{
                 "role" => "assistant",
                 "content" => [
                   %{"type" => "tool_call", "id" => "c1", "name" => "files", "arguments" => list},
                   %{
                     "type" => "tool_call",
                     "id" => "c2",
                     "name" => "browser",
                     "arguments" => click
                   }
                 ]
               },
               %{
                 "role" => "tool",
                 "content" => [
                   tool_result("c1", "files", skipped, false),
                   tool_result("c2", "browser", skipped, false)
                 ]
               },
               %{
                 "role" => "user",
                 "content" => [
                   %{"type" => "text", "text" => "actually, leave it"},
                   %{"type" => "text", "text" => restarted}
                 ]
               }
             ])

    assert %{kind: "text", content: "left it"} = List.last(lines(ctx, thread.id))
  end

  # A workspace thread's report, which Aqua writes on its daily thread, is
  # a post of the turn it joins whoever answers: one that lands while the
  # model writes its last answer keeps the turn from completing, and the
  # next round reads it once, its files with it.
  test "a report that joins Aqua's turn as the model answers is read in a round of its own, " <>
         "with its files, and only then does the turn complete",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua build me a tip calculator")
    script!([{:hold, self()}, reply("Building it."), reply("The report is in.")])
    task = run(ctx, turn)
    assert_receive {:scripted_probe, worker, _}, 30_000

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(Sanctum.Context.actor(ctx), %{
        daily_id: thread.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Tip calculator app",
        opened_from: turn.message_id,
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: ctx.user_id,
          content: "build a tip calculator",
          payload: %{"ask" => "build a tip calculator"}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: "Tip calculator app", payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: ctx.user_id,
        origin: :interactive
      })

    shot = %{"filename" => "shot.png", "media_type" => "image/png", "bytes" => "SHOT"}
    {id, refs} = stored!(ctx, thread, [shot])

    {:ok, _} =
      Tape.accept(ctx, thread.id, %{
        message: %{
          id: id,
          author: Prima.Author.agent(),
          sent_by: "aqua",
          kind: "report",
          workspace_id: workspace.id,
          content: "Built it.",
          payload: %{"title" => "Tip calculator app", "outcome" => "done", "attachments" => refs}
        },
        steer_turn_id: turn.id
      })

    send(worker, :continue)
    assert :completed = Task.await(task, 60_000)
    assert [_first, second] = chat_messages()

    assert List.last(second) ==
             Aqua.ModelChat.message(%{
               "role" => "user",
               "content" => [
                 %{
                   "type" => "text",
                   "text" =>
                     "[Report from the workspace thread \"Tip calculator app\" " <>
                       "(#{workspace.id}): done]\nBuilt it."
                 },
                 %{
                   "type" => "image",
                   "media_type" => "image/png",
                   "data" => Base.encode64("SHOT"),
                   "filename" => "shot.png"
                 }
               ]
             })

    {:ok, steps} = Tape.steps(ctx, turn)
    [_first_step, carrier] = Enum.filter(steps, &(&1.kind == "model"))
    {:ok, report} = Tape.message(ctx, id)
    assert report.carried_by == carrier.id
  end

  # The user's #7342: a file in a post sent while Aqua works reaches the
  # model as the first post's does, made by the same encoder under the same
  # media types, on its own post where that post stands, and with every
  # round after; a post that is only a file is handed its files. A copied
  # file's read threads join the turn before the request that carries it is
  # sent.
  test "a later post's files reach the model as the first post's do, in every round after",
       %{ctx: ctx, thread: thread} do
    moon = %{"filename" => "moon.png", "media_type" => "image/png", "bytes" => "MOON"}
    sun = %{"filename" => "sun.png", "media_type" => "image/png", "bytes" => "SUN"}
    notes = %{"filename" => "notes.txt", "media_type" => "text/plain", "bytes" => "two stars"}
    art = %{"filename" => "art.bmp", "media_type" => "image/bmp", "bytes" => <<66, 77, 0>>}

    {first_id, first_refs} = stored!(ctx, thread, [moon])

    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{
          id: first_id,
          author: ctx.user_id,
          sent_by: "person",
          content: "@aqua keep a note of this",
          payload: %{"attachments" => first_refs}
        },
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    args = %{"action" => "write", "path" => "data/note.md", "content" => "x"}
    list = %{"action" => "list", "path" => "data"}
    start_supervised!({ScriptedWorker, ref: [@model, "r:local.files"], script: []})

    ScriptedWorker.script([
      calls([{"c1", "files", args}]),
      {:hold, self()},
      {:ok, @written},
      {:hold, self()},
      calls([{"c2", "files", list}]),
      {:ok, []},
      reply("ok")
    ])

    task = run(ctx, turn)
    assert_receive {:scripted_probe, worker, _}, 30_000

    # The person posts while the call runs: words with a picture, then
    # files alone, one of them a copy that carries where it came from.
    {later_id, later_refs} = stored!(ctx, thread, [sun])
    steer!(ctx, thread, turn, later_id, "make it look like this", later_refs)
    {only_id, [notes_ref, art_ref]} = stored!(ctx, thread, [notes, art])
    copied = Map.put(notes_ref, "read_threads", ["thr_moon"])
    steer!(ctx, thread, turn, only_id, "", [copied, art_ref])

    assert read_threads(ctx, turn) == []
    send(worker, :continue)

    # The next request is about to be answered: the copy's read threads are
    # the turn's.
    assert_receive {:scripted_probe, worker, _}, 30_000
    assert read_threads(ctx, turn) == ["thr_moon"]
    send(worker, :continue)
    assert :completed = Task.await(task, 60_000)

    [_first, second, third] =
      for %{input: %{"function" => @chat, "args" => %{"request" => %{"messages" => m}}}} <-
            ScriptedWorker.calls(),
          do: m

    image = fn name, bytes ->
      %{
        "type" => "image",
        "media_type" => "image/png",
        "data" => Base.encode64(bytes),
        "filename" => name
      }
    end

    text = &%{"type" => "text", "text" => &1}

    carried = [
      %{
        "role" => "user",
        "content" => [text.("@aqua keep a note of this"), image.("moon.png", "MOON")]
      },
      %{
        "role" => "assistant",
        "content" => [
          %{"type" => "tool_call", "id" => "c1", "name" => "files", "arguments" => args}
        ]
      },
      %{
        "role" => "tool",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_call_id" => "c1",
            "name" => "files",
            "content" =>
              Aqua.Reader.outside(
                Aqua.Reader.mark(Instances.a(), thread.id),
                "files",
                Jason.encode!(@written, pretty: true)
              ),
            "is_error" => false
          }
        ]
      },
      %{
        "role" => "user",
        "content" => [
          text.("make it look like this"),
          image.("sun.png", "SUN"),
          text.(""),
          text.("The attached file notes.txt:\n\ntwo stars"),
          text.("The file art.bmp (image/bmp) is attached, and this model cannot read it.")
        ]
      }
    ]

    assert second == json_form(carried)

    assert third ==
             json_form(
               carried ++
                 [
                   %{
                     "role" => "assistant",
                     "content" => [
                       %{
                         "type" => "tool_call",
                         "id" => "c2",
                         "name" => "files",
                         "arguments" => list
                       }
                     ]
                   },
                   %{
                     "role" => "tool",
                     "content" => [
                       %{
                         "type" => "tool_result",
                         "tool_call_id" => "c2",
                         "name" => "files",
                         "content" =>
                           Aqua.Reader.outside(
                             Aqua.Reader.mark(Instances.a(), thread.id),
                             "files",
                             Jason.encode!([], pretty: true)
                           ),
                         "is_error" => false
                       }
                     ]
                   }
                 ]
             )
  end

  defp stored!(ctx, thread, files) do
    id = Prima.UUID7.generate_id("msg")
    {:ok, refs} = Aqua.Attachments.store(ctx, thread.id, id, files)
    {id, refs}
  end

  defp steer!(ctx, thread, turn, id, text, refs) do
    {:ok, _} =
      Tape.accept(ctx, thread.id, %{
        message: %{
          id: id,
          author: ctx.user_id,
          sent_by: "person",
          content: text,
          payload: %{"attachments" => refs}
        },
        steer_turn_id: turn.id
      })
  end

  test "a steer that lands while the last answer is written is answered before the turn completes",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua hello")
    script!([{:probe, self()}, reply("hello"), reply("and hi again")])

    running = run(ctx, turn)
    assert_receive {:scripted_probe, worker, _}, 30_000

    {:ok, _} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "one more thing"},
        steer_turn_id: turn.id
      })

    send(worker, :continue)
    assert :completed = Task.await(running, 60_000)

    [_first, %{input: %{"args" => %{"request" => %{"messages" => messages}}}}] =
      Enum.filter(ScriptedWorker.calls(), &(&1.input["function"] == @chat))

    # The post was written while the answer was: it reads after the answer
    # that never read it, and the request ends on it.
    assert messages ==
             json_form([
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "@aqua hello"}]},
               %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "hello"}]},
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "one more thing"}]}
             ])

    assert Enum.any?(
             Threads.messages(Sanctum.Context.actor(ctx), thread.id),
             &(&1.content == "and hi again")
           )
  end

  # The runner dies while a round that drained a post reads its files:
  # before the round's model step opened, the recovered turn still owes the
  # post that round; once the step opened (the control), the step carries it.
  for checkpoint <- [:drained, :opened] do
    @tag checkpoint: checkpoint
    @tag timeout: @turn_end_test_timeout
    test "a takeover answers a later post after #{checkpoint}",
         %{ctx: ctx, thread: thread, checkpoint: checkpoint} do
      script!([{:probe, self()}, reply("hello"), reply("I read the later post")])
      turn_id = send!(ctx, thread, "hello")
      assert_receive {:scripted_probe, worker, _}, 30_000
      {:ok, turn} = Tape.turn(ctx, turn_id)
      file = %{"filename" => "later.txt", "media_type" => "text/plain", "bytes" => "later"}
      {id, refs} = stored!(ctx, thread, [file])
      steer!(ctx, thread, turn, id, "one more thing", refs)
      Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, Aqua.LoopTest.DrainGapStore)

      Prima.Test.Env.put_persistent_term(
        Aqua.LoopTest.DrainGapStore,
        {["threads", thread.id, id], self(), :atomics.new(1, [])}
      )

      send(worker, :continue)
      assert_receive {:drain_gap, blocked}, 30_000
      {:ok, kept} = Tape.turn(ctx, turn_id)
      {:ok, post} = Tape.message(ctx, id)
      assert kept.window_upto_seq >= post.seq
      assert post.carried_by == nil
      {:ok, [%{kind: "model", dispatch_state: "closed", outcome: "ok"}]} = Tape.steps(ctx, turn)

      if checkpoint == :opened do
        assert {:ok, _step} =
                 Tape.propose_call(ctx, kept, %{
                   kind: "model",
                   purpose: "chat",
                   dispatch_state: "dispatched",
                   idempotency_key: "review:never-reached-model"
                 })
      end

      # The runner and its loop are killed only once each waits with
      # nothing to read, and the runner's death takes the loop down before
      # the loop's harness, the process blocked in the gap, is killed: a
      # loop that saw its harness die first would write the harness's lost
      # end as the runner's stop killed it, and one killed in a read or a
      # write takes the test's one shared connection with it.
      runner = Aqua.Runner.whereis(Instances.a(), thread.id)
      loop = Aqua.Loop.holder(Instances.a(), turn_id)
      idle!(loop)
      serving!(runner)
      loop_ref = Process.monitor(loop)
      blocked_ref = Process.monitor(blocked)
      Process.exit(runner, :kill)
      assert_receive {:DOWN, ^loop_ref, :process, ^loop, _}, 10_000
      Process.exit(blocked, :kill)
      assert_receive {:DOWN, ^blocked_ref, :process, ^blocked, _}, 10_000
      ended = ended!(ctx, turn_id)
      assert ended.status == "completed"
      assert ended.recovery_attempts == 1
      assert length(chat_messages()) == 2
      {:ok, carried} = Tape.message(ctx, id)
      assert is_binary(carried.carried_by)
    end
  end

  test "a steer names an open turn of its own thread", %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua hello")
    {:ok, elsewhere} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))

    assert {:error, :turn_over} =
             Tape.accept(ctx, elsewhere.id, %{
               message: %{author: ctx.user_id, sent_by: "person", content: "wrong room"},
               steer_turn_id: turn.id
             })

    assert Threads.messages(Sanctum.Context.actor(ctx), elsewhere.id) == []
  end

  test "a policy refusal is the call's own result; a dead worker stops the turn, and the sender's next line continues it with reads only",
       %{ctx: ctx, thread: thread} do
    before = roots()
    turn = accept!(ctx, thread, "@aqua do things")

    start_supervised!(
      {ScriptedWorker, ref: [@model, "r:local.http", "r:local.files"], script: []}
    )

    ScriptedWorker.script([
      calls([
        {"c1", "entry", %{"action" => "delete", "name" => "x"}},
        {"c2", "http", %{"action" => "get", "url" => "https://example.test/x"}}
      ]),
      {:crash, :before_response}
    ])

    assert {:paused, :uncertain} = Task.await(run(ctx, turn), 60_000)

    assert {:ok, %{status: "paused", paused_reason: "uncertain"} = paused} =
             Tape.turn(ctx, turn.id)

    assert roots() == before

    {:ok, steps} = Tape.steps(ctx, turn)

    assert %{outcome: "denied", dispatch_state: "closed"} =
             Enum.find(steps, &(&1.tool == "entry"))

    assert %{dispatch_state: "uncertain", outcome: "uncertain"} =
             get = Enum.find(steps, &(&1.action == "get"))

    [row] =
      Enum.filter(
        Threads.messages(Sanctum.Context.actor(ctx), thread.id),
        &(&1.kind == "turn_aborted")
      )

    assert %{"covers" => [%{"step_id" => step_id}]} = Threads.payload(row)
    assert step_id == get.id
    assert paused.window_upto_seq == row.seq

    # The sender's line past the stop continues the turn: a read runs, a
    # write is refused until a new turn starts.
    {:ok, _} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "carry on, carefully"},
        steer_turn_id: turn.id
      })

    ScriptedWorker.script([
      calls([
        {"c3", "files", %{"action" => "list", "path" => "data"}},
        {"c4", "files", %{"action" => "write", "path" => "data/x", "content" => "y"}}
      ]),
      {:ok, []},
      reply("read only, then")
    ])

    assert :completed =
             Task.await(
               Task.async(fn ->
                 Aqua.Loop.run_nested(ctx: ctx, turn_id: turn.id, mode: :resume)
               end),
               60_000
             )

    {:ok, steps} = Tape.steps(ctx, turn)
    assert %{action: "list", outcome: "ok"} = Enum.find(steps, &(&1.action == "list"))

    assert %{action: "write", outcome: "denied"} =
             write = Enum.find(steps, &(&1.action == "write"))

    assert {:ok, %{content: content}} = Tape.message(ctx, write.result_message_id)
    assert content =~ "outcome is unknown"
    assert roots() == before
  end

  test "the shared thread's excerpt reaches the model and never the retained input", %{
    ctx: ctx,
    thread: thread
  } do
    # The shared thread is read under the person's own seat in it.
    {:ok, beside} = Sanctum.SharedThreads.create(Instances.a(), ctx.user_id, "Beside")
    {:ok, _} = Sanctum.SharedThreads.post(Instances.a(), ctx.user_id, beside.id, "ROOM-ONLY-LINE")

    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "@aqua what did they say?"},
        turn: %{
          agent: "aqua",
          requested_by: ctx.user_id,
          options: %{"room" => %{"shared_thread_id" => beside.id, "title" => "Beside"}}
        }
      })

    script!([reply("They said hello.")])
    assert :completed = Task.await(run(ctx, turn), 60_000)

    assert %{execution_id: id, input: sent} =
             Enum.find(ScriptedWorker.calls(), &(&1.input["function"] == @chat))

    assert Jason.encode!(sent) =~ "ROOM-ONLY-LINE"

    assert {:ok, %{retention_class: "chat_step"}, kept} =
             Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), id, "input")

    refute kept =~ "ROOM-ONLY-LINE"
    assert kept =~ "what did they say?"

    {:ok, [%{kind: "model"} = step | _]} = Tape.steps(ctx, turn)
    assert Jason.decode!(step.excluded) == ["room_excerpt"]
  end

  test "a shared thread the person holds no seat in reaches no model", %{
    ctx: ctx,
    thread: thread
  } do
    other = Arca.Test.Shares.person!()
    {:ok, foreign} = Sanctum.SharedThreads.create(Instances.a(), other.id, "Not theirs")
    {:ok, _} = Sanctum.SharedThreads.post(Instances.a(), other.id, foreign.id, "FOREIGN-LINE")

    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "@aqua what did they say?"},
        turn: %{
          agent: "aqua",
          requested_by: ctx.user_id,
          options: %{"room" => %{"shared_thread_id" => foreign.id, "title" => "Not theirs"}}
        }
      })

    script!([reply("I cannot read it.")])
    assert :completed = Task.await(run(ctx, turn), 60_000)

    assert %{input: sent} = Enum.find(ScriptedWorker.calls(), &(&1.input["function"] == @chat))
    refute Jason.encode!(sent) =~ "FOREIGN-LINE"
    refute Jason.encode!(sent) =~ "Read from a shared thread"
    assert Jason.encode!(sent) =~ "what did they say?"
  end

  test "a shared thread the person sits in and did not tick reaches no model", %{
    ctx: ctx,
    thread: thread
  } do
    {:ok, beside} = Sanctum.SharedThreads.create(Instances.a(), ctx.user_id, "Beside")
    {:ok, _} = Sanctum.SharedThreads.post(Instances.a(), ctx.user_id, beside.id, "ROOM-ONLY-LINE")

    turn = accept!(ctx, thread, "@aqua what did they say?")
    script!([reply("Which thread?")])
    assert :completed = Task.await(run(ctx, turn), 60_000)

    assert %{input: sent} = Enum.find(ScriptedWorker.calls(), &(&1.input["function"] == @chat))
    refute Jason.encode!(sent) =~ "ROOM-ONLY-LINE"
    refute Jason.encode!(sent) =~ "Read from a shared thread"
  end

  test "the step cap counts every model step of the turn, across a pause and a retry", %{
    ctx: ctx,
    thread: thread
  } do
    turn = accept!(ctx, thread, "@aqua keep going")

    start_supervised!(
      {ScriptedWorker, ref: [@model, "r:local.files", "r:local.http"], script: []}
    )

    # Two rounds, a retried third, then a call whose outcome is unknown.
    ScriptedWorker.script([
      calls([{"c1", "files", %{"action" => "list", "path" => "data"}}]),
      {:ok, []},
      calls([{"c2", "files", %{"action" => "list", "path" => "data"}}]),
      {:ok, []},
      {:declined, %{"kind" => "rate-limited", "message" => "slow down"}},
      calls([{"c3", "http", %{"action" => "get", "url" => "https://example.test/x"}}]),
      {:crash, :before_response}
    ])

    assert {:paused, :uncertain} = Task.await(run(ctx, turn), 60_000)
    {:ok, steps} = Tape.steps(ctx, turn)
    opened = Enum.count(steps, &(&1.kind == "model"))
    assert opened == 4

    # Continued by the sender's next line: reads until the cap, which
    # counts what came before.
    {:ok, _} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "keep going"},
        steer_turn_id: turn.id
      })

    ScriptedWorker.script(
      List.flatten(
        for _ <- 1..40 do
          [calls([{"cx", "files", %{"action" => "list", "path" => "data"}}]), {:ok, []}]
        end
      )
    )

    assert {:failed, @step_cap} =
             Task.await(
               Task.async(fn ->
                 Aqua.Loop.run_nested(ctx: ctx, turn_id: turn.id, mode: :resume)
               end),
               120_000
             )

    {:ok, steps} = Tape.steps(ctx, turn)
    assert Enum.count(steps, &(&1.kind == "model")) == 30
  end

  test "the first unknown outcome stops the group; what still runs is cancelled and covered", %{
    ctx: ctx,
    thread: thread
  } do
    turn = accept!(ctx, thread, "@aqua fetch both")
    start_supervised!({ScriptedWorker, ref: [@model, "r:local.http"], script: []})

    ScriptedWorker.script([
      calls([
        {"c1", "http", %{"action" => "get", "url" => "https://example.test/a"}},
        {"c2", "http", %{"action" => "get", "url" => "https://example.test/b"}}
      ]),
      :hang,
      {:crash, :before_response}
    ])

    assert {:paused, :uncertain} = Task.await(run(ctx, turn), 60_000)
    {:ok, steps} = Tape.steps(ctx, turn)
    gets = Enum.filter(steps, &(&1.action == "get"))
    assert length(gets) == 2
    assert Enum.all?(gets, &(&1.dispatch_state == "uncertain"))

    [row] =
      Enum.filter(
        Threads.messages(Sanctum.Context.actor(ctx), thread.id),
        &(&1.kind == "turn_aborted")
      )

    covered = row |> Threads.payload() |> Map.fetch!("covers") |> Enum.map(& &1["step_id"])
    assert Enum.sort(covered) == Enum.sort(Enum.map(gets, & &1.id))
  end

  test "a rate limit is retried; a refused key is a line in the provider's words and asks " <>
         "for no grant, while a key not bound is said as the brain's",
       %{
         ctx: ctx,
         thread: thread
       } do
    turn = accept!(ctx, thread, "@aqua hi")
    # A brain's decline is its result, never the engine's error.
    script!([
      {:declined, %{"kind" => "rate-limited", "message" => "slow down"}},
      reply("after the retry")
    ])

    assert :completed = Task.await(run(ctx, turn), 60_000)
    {:ok, steps} = Tape.steps(ctx, turn)

    assert [
             %{kind: "model", outcome: "error", error: "rate-limited"},
             %{kind: "model", outcome: "ok"}
           ] = steps

    _ = drain()
    refused = accept!(ctx, thread, "@aqua again")

    ScriptedWorker.script([
      {:declined, %{"kind" => "authentication", "message" => "invalid x-api-key"}}
    ])

    line = "The model refused its key: invalid x-api-key"
    assert {:failed, ^line} = Task.await(run(ctx, refused), 60_000)
    assert {:ok, %{status: "failed"}} = Tape.turn(ctx, refused.id)

    assert [%{kind: "system", content: ^line}] =
             for(
               %{turn_id: turn_id, kind: "system"} = row <-
                 Threads.messages(Sanctum.Context.actor(ctx), thread.id),
               turn_id == refused.id,
               do: row
             )

    # The turn's end is announced after anything it asked for.
    assert_receive %ThreadEvent{kind: :turn_finished}, 5_000
    refute Enum.any?(thread_events(drain()), &match?({:consent_required, _}, &1))

    # A key the brain declines for want of is the brain's own state: a
    # line pointing at the Aqua page, where its row takes the key.
    unbound = accept!(ctx, thread, "@aqua once more")
    ScriptedWorker.script([{:declined, %{"kind" => "secret-denied", "message" => "no key"}}])
    unready = {:crew_unready, Cyfr.Test.SeedBundle.seat_member(), :no_key}
    unready_line = Prima.Refusal.message(unready)
    assert {:failed, ^unready_line} = Task.await(run(ctx, unbound), 60_000)
    assert {:ok, %{status: "failed"}} = Tape.turn(ctx, unbound.id)
    sentence = Prima.Refusal.message(unready)

    assert [%{content: ^sentence}] =
             for(
               %{turn_id: turn_id, kind: "system"} = row <-
                 Threads.messages(Sanctum.Context.actor(ctx), thread.id),
               turn_id == unbound.id,
               do: row
             )
  end

  test "a chat step's text streams to the thread in order, once, under its turn's fence, before its row lands",
       %{
         ctx: ctx,
         thread: thread
       } do
    turn = accept!(ctx, thread, "@aqua hello")
    turn_id = turn.id

    script!([
      {:emit,
       [
         %{"type" => "text.delta", "text" => "hi "},
         %{"type" => "tool_call.delta", "index" => 0, "arguments" => "{}"},
         %{"type" => "text.delta", "text" => "there"},
         %{"type" => "stop", "stop_reason" => "end_turn"}
       ]},
      reply("hi there")
    ])

    assert :completed = Task.await(run(ctx, turn), 30_000)
    assert_receive %ThreadEvent{kind: :turn_finished}, 5_000

    {:ok, %{fence: fence}} = Tape.turn(ctx, turn.id)

    streamed =
      for event <- thread_events(drain()),
          match?({:turn_fence, %{turn_id: _, fence: _}}, event) or match?({:delta, _}, event) or
            match?({:delta_abandoned, _}, event) or
            match?({:message, %{kind: "text", author: "aqua"}}, event),
          do: event

    assert [
             {:turn_fence, %{turn_id: ^turn_id, fence: ^fence}},
             {:delta,
              %{
                turn_id: ^turn_id,
                fence: ^fence,
                source: ^turn_id,
                step_id: step_id,
                text: "hi ",
                role: nil,
                seq: first
              }},
             {:delta, %{step_id: step_id, text: "there", seq: second}},
             {:message, %{content: "hi there"} = row}
           ] = streamed

    assert second > first
    assert Tape.payload(row)["step_id"] == step_id
  end

  test "a refused chat step's text is withdrawn, and no earlier step's late text returns once the retry lands",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua hello")

    script!([
      {:emit, [%{"type" => "text.delta", "text" => "partial answer"}]},
      {:declined, %{"kind" => "rate-limited", "message" => "slow down"}},
      {:emit, [%{"type" => "text.delta", "text" => "the answer"}]},
      reply("the answer")
    ])

    assert :completed = Task.await(run(ctx, turn), 60_000)

    events = for event <- thread_events(drain()), do: event
    deltas = for {:delta, delta} <- events, do: delta

    assert [
             %{text: "partial answer", ordinal: refused} = first,
             %{text: "the answer", ordinal: retried}
           ] = deltas

    assert retried > refused
    assert [%{step_id: abandoned}] = for({:delta_abandoned, marker} <- events, do: marker)
    assert abandoned == first.step_id

    kept = keep(events)
    assert Aqua.Loop.Stream.texts(kept) == []

    late = %{first | seq: {99, 99}, text: " and more"}
    assert Aqua.Loop.Stream.texts(Aqua.Loop.Stream.add(kept, late)) == []
    assert Aqua.Loop.Stream.texts(Aqua.Loop.Stream.add(kept, %{late | step_id: "older"})) == []
  end

  test "a stream cut short is retried, and the thread and its answer hold the retry's text once",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua hello")

    script!([
      {:emit, [%{"type" => "text.delta", "text" => "the ans"}]},
      {:declined, %{"kind" => "incomplete-stream", "message" => "the stream ended early"}},
      {:emit,
       [
         %{"type" => "text.delta", "text" => "the "},
         %{"type" => "text.delta", "text" => "answer"}
       ]},
      reply("the answer")
    ])

    assert :completed = Task.await(run(ctx, turn), 60_000)

    assert {:ok,
            [
              %{kind: "model", outcome: "error", error: "incomplete-stream"} = cut,
              %{kind: "model", outcome: "ok"} = retried
            ]} = Tape.steps(ctx, turn)

    events = for event <- thread_events(drain()), do: event
    deltas = for {:delta, delta} <- events, do: delta

    # The attempt's masking holdback may re-chunk a step's text; each step's
    # deltas arrive together, the cut step's first.
    assert [{cut_step, cut_deltas}, {retry_step, retry_deltas}] =
             Enum.chunk_by(deltas, & &1.step_id) |> Enum.map(&{hd(&1).step_id, &1})

    assert Enum.map_join(cut_deltas, & &1.text) == "the ans"
    assert Enum.map_join(retry_deltas, & &1.text) == "the answer"
    assert cut_step == cut.id and retry_step == retried.id
    assert hd(retry_deltas).ordinal > hd(cut_deltas).ordinal
    assert [%{step_id: ^cut_step}] = for({:delta_abandoned, marker} <- events, do: marker)

    # A viewer following the thread keeps only the retry's answer while it
    # streams, and nothing once its row lands.
    {streaming, [landed | _]} =
      Enum.split_while(events, &(not match?({:message, %{kind: "text", author: "aqua"}}, &1)))

    assert [%{step_id: ^retry_step, text: "the answer"}] =
             Aqua.Loop.Stream.texts(keep(streaming))

    assert Aqua.Loop.Stream.texts(keep(streaming ++ [landed])) == []

    assert [%{content: "the answer"} = row] =
             Enum.filter(
               Threads.messages(Sanctum.Context.actor(ctx), thread.id),
               &(&1.kind == "text" and &1.author == "aqua")
             )

    assert Tape.payload(row)["step_id"] == retry_step
  end

  test "a model its brain does not know ends the turn before any request, and a missing key is said as the brain's",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua hello")

    start_supervised!(
      {ScriptedWorker,
       ref: @model,
       script: [],
       describe: {:declined, %{"kind" => "unknown-model", "message" => "not a model"}}}
    )

    assert {:failed, {:unknown_model, _}} = Task.await(run(ctx, turn), 30_000)
    assert {:ok, %{status: "failed"}} = Tape.turn(ctx, turn.id)
    refute Enum.any?(ScriptedWorker.calls(), &(&1.input["function"] == @chat))

    stop_supervised!(ScriptedWorker)

    start_supervised!(
      {ScriptedWorker,
       ref: @model,
       script: [],
       describe: {:declined, %{"kind" => "secret-denied", "message" => "no key"}}}
    )

    # A missing key is the brain's own state: a line pointing at the Aqua
    # page, where its row takes the key.
    other = accept!(ctx, thread, "@aqua again")
    unready = {:crew_unready, Cyfr.Test.SeedBundle.seat_member(), :no_key}
    assert {:failed, ^unready} = Task.await(run(ctx, other), 30_000)
    sentence = Prima.Refusal.message(unready)
    assert sentence =~ "on the Aqua page"

    assert [%{content: ^sentence}] =
             for(
               %{turn_id: turn_id, kind: "system"} = row <-
                 Threads.messages(Sanctum.Context.actor(ctx), thread.id),
               turn_id == other.id,
               do: row
             )

    stop_supervised!(ScriptedWorker)

    # A brain whose provider refused its key while describing the model
    # says so in the thread, and asks for no grant.
    start_supervised!(
      {ScriptedWorker,
       ref: @model,
       script: [],
       describe: {:declined, %{"kind" => "authentication", "message" => "invalid x-api-key"}}}
    )

    _ = drain()
    refused = accept!(ctx, thread, "@aqua and again")
    assert {:failed, {:model_refused, _, _}} = Task.await(run(ctx, refused), 30_000)

    assert [%{kind: "system", content: "The model refused its key: invalid x-api-key"}] =
             for(
               %{turn_id: turn_id, kind: "system"} = row <-
                 Threads.messages(Sanctum.Context.actor(ctx), thread.id),
               turn_id == refused.id,
               do: row
             )

    # The turn's end is announced after anything it asked for.
    assert_receive %ThreadEvent{kind: :turn_finished}, 5_000
    refute Enum.any?(thread_events(drain()), &match?({:consent_required, _}, &1))
  end

  test "a turn offers the provider's search only when its grant carries it, and its search " <>
         "reads no thread",
       %{ctx: ctx, thread: thread} do
    start_supervised!(
      {ScriptedWorker,
       ref: @model, script: [reply("searched"), reply("kept")], provider_tools: ["web_search"]}
    )

    # The shipped soul turns search on, and its first fill's grant carries it.
    searched = accept!(ctx, thread, "@aqua look it up")
    assert :completed = Task.await(run(ctx, searched), 30_000)
    assert chat_provider_tools() == [["web_search"]]
    assert read_threads(ctx, searched) == []

    # The person narrows the soul's grant to every tool but the search; the
    # soul's file and its tools are left as they were.
    {_, head, _} = consent_head!(ctx, @soul)
    {:ok, blob} = Prima.Authority.Blob.parse(head.resolved_policy)
    {:ok, ingress} = Prima.Authority.Blob.ingress(blob, @soul)
    assert "native_search" in ingress.tools
    commit_soul!(ctx, ingress.tools -- ["native_search"])

    # A thread of its own, so nothing the first turn read is carried in.
    {:ok, fresh} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    kept = accept!(ctx, fresh, "@aqua again")
    assert :completed = Task.await(run(ctx, kept), 30_000)
    assert chat_provider_tools() == [["web_search"], []]
    assert read_threads(ctx, kept) == []
  end

  defp chat_provider_tools do
    for %{input: %{"function" => @chat, "args" => %{"request" => params}}} <-
          ScriptedWorker.calls(),
        do: params["provider-tools"]
  end

  defp consent_head!(ctx, ref) do
    {:ok, [profile]} = Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), ref)
    {:ok, row, refs} = Arca.ConsentStorage.get_head(Sanctum.Context.actor(ctx), profile.id)
    {profile, row, refs}
  end

  # The soul's grant committed again, its ingress narrowed to `tools`.
  defp commit_soul!(ctx, tools) do
    decisions = %{ref: @soul, subset: %{@soul => %{"tools" => tools}}}

    {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: @soul})
    {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

    {:ok, _} =
      Sanctum.Consent.Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })
  end

  test "the step cap ends a turn that never stops calling", %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua loop forever")
    script!(List.duplicate(calls([{"u", "ui", %{"kind" => "ui.overlay.close"}}]), 40))
    assert {:failed, @step_cap} = Task.await(run(ctx, turn), 120_000)
    assert {:ok, %{status: "failed", error: @step_cap}} = Tape.turn(ctx, turn.id)

    # The person is told why the turn stopped, as for every other end.
    assert [%{kind: "system", content: @step_cap}] =
             for(
               %{turn_id: id, kind: "system"} = row <- lines(ctx, thread.id),
               id == turn.id,
               do: row
             )

    assert_receive %ThreadEvent{
                     kind: :intents,
                     data: %{intents: [%{kind: "overlay_close"}], user_id: _}
                   },
                   5_000
  end

  describe "ui.thread.show, the opener's rule" do
    @show %{"kind" => "ui.thread.show", "thread" => "previous"}
    @moves_refused "ui.thread.show moves the screen only in a turn the person's own message " <>
                     "opened, by its own call"

    # The turn's one ui step, and what its call's result row says.
    defp shown_step(ctx, thread, turn) do
      {:ok, steps} = Tape.steps(ctx, turn)
      [step] = Enum.filter(steps, &(&1.kind == "ui"))

      [result] =
        for %{kind: "tool_result", turn_id: id} = row <- lines(ctx, thread.id),
            id == turn.id,
            do: row.content

      {step.outcome, result}
    end

    defp refuted_move!(thread_id) do
      refute_received %ThreadEvent{kind: :intents, thread_id: ^thread_id}
    end

    test "a turn of Aqua's that the person's message opened announces the move on its thread, " <>
           "and so does one a canvas's message opened, sent as the person",
         %{ctx: ctx, thread: thread} do
      user = ctx.user_id

      for message <- [
            %{author: user, sent_by: "person", content: "switch back"},
            %{
              author: Prima.Author.system(),
              sent_by: "person",
              content: "The canvas sent: moved a card",
              payload: %{"card_send" => %{"acts" => []}}
            }
          ] do
        {:ok, %{turn: turn}} =
          Tape.accept(ctx, thread.id, %{
            message: message,
            turn: %{agent: "aqua", requested_by: user}
          })

        script!([calls([{"s", "ui", @show}]), reply("moved")])
        assert :completed = Task.await(run(ctx, turn), 30_000)
        thread_id = thread.id

        assert_receive %ThreadEvent{
                         kind: :intents,
                         thread_id: ^thread_id,
                         data: %{
                           intents: [%{kind: "thread_show", thread: "previous"}],
                           user_id: ^user
                         }
                       },
                       5_000

        assert {"ok", "done"} = shown_step(ctx, thread, turn)
        stop_supervised!(ScriptedWorker)
      end
    end

    test "a schedule's turn, a nudge's, and a schedule's turn the person's message joined are " <>
           "refused with the sentence and announce nothing",
         %{ctx: ctx, thread: thread} do
      user = ctx.user_id
      scheduled = %{ctx | origin: :schedule}

      opened = [
        fn ->
          Tape.accept(scheduled, thread.id, %{
            message: %{author: Prima.Author.system(), sent_by: "person", content: "brief me"},
            turn: %{agent: "aqua", requested_by: user}
          })
        end,
        fn ->
          Tape.accept(ctx, thread.id, %{
            message: %{
              author: Prima.Author.system(),
              sent_by: Prima.Author.system(),
              content: Aqua.Nudge.nudge_line()
            },
            turn: %{agent: "aqua", requested_by: user}
          })
        end,
        fn ->
          {:ok, %{turn: turn}} =
            accepted =
            Tape.accept(scheduled, thread.id, %{
              message: %{author: Prima.Author.system(), sent_by: "person", content: "brief me"},
              turn: %{agent: "aqua", requested_by: user}
            })

          {:ok, %{message: %{turn_id: joined}}} =
            Tape.accept(ctx, thread.id, %{
              message: %{author: user, sent_by: "person", content: "and switch back"},
              steer_turn_id: turn.id
            })

          assert joined == turn.id
          accepted
        end
      ]

      for open <- opened do
        {:ok, %{turn: turn}} = open.()
        script!([calls([{"s", "ui", @show}]), reply("stayed")])
        assert :completed = Task.await(run(ctx, turn), 30_000)

        assert {"error", result} = shown_step(ctx, thread, turn)
        assert result =~ @moves_refused
        refuted_move!(thread.id)
        stop_supervised!(ScriptedWorker)
      end
    end

    @tag timeout: @turn_end_test_timeout
    test "a crew member's turn is refused with the sentence and announces nothing",
         %{ctx: ctx, thread: daily} do
      room = room!(ctx, daily, "reader", "Reader")
      :ok = Aqua.Runner.subscribe(Instances.a(), room.id, ctx.athanor_id)
      start_supervised!({ScriptedWorker, ref: @model, script: []})
      ScriptedWorker.script([calls([{"s", "ui", @show}]), reply("stayed")])

      {turn, _author, _sent_by} = asked!(ctx, daily, "reader", "switch back")
      assert %{status: "completed", agent: "reader"} = turn

      assert {"error", result} = shown_step(ctx, room, turn)
      assert result =~ @moves_refused
      refuted_move!(room.id)
      refuted_move!(daily.id)
    end

    test "a page's call within the person's own turn is refused with the sentence and " <>
           "announces nothing",
         %{ctx: ctx, thread: thread} do
      turn = accept!(ctx, thread, "switch back")
      script!([{:probe, self()}, reply("stayed")])
      task = run(ctx, turn)
      assert_receive {:scripted_probe, model, _child}, 30_000
      page = page!(ctx, turn, "ui", @show, false)
      send(model, :continue)
      assert :completed = Task.await(task, 60_000)

      assert %{purpose: "page", outcome: "error"} = step!(ctx, turn, page.id)

      assert [%{kind: "page_result", content: body}] =
               Enum.filter(page_rows(ctx, thread), &(&1.kind == "page_result"))

      assert body =~ @moves_refused
      refuted_move!(thread.id)
    end
  end

  defp turn_root(ctx, turn) do
    {:ok, %{root_execution_id: root}} = Tape.turn(ctx, turn.id)
    root
  end

  # ---------------------------------------------------------------------------
  # Launches
  # ---------------------------------------------------------------------------

  # A reagent of the person's own whose own calls carry one credential
  # need, disclosed to it, granted with a default entry alone. A root runs
  # only in a filled athanor (`Sanctum.Provisioning.ready/1`), and a launch
  # decided to run starts at once.
  defp launchable_app!(ctx) do
    Sanctum.TestContext.ready!(ctx.athanor_id)
    name = "named-app-#{System.unique_integer([:positive])}"

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "needs" => %{
        "api_key" => %{
          "type" => "api_key:example.com",
          "reason" => "to call the example API",
          "fields" => ["KEY"],
          "hosts" => ["api.example.com"]
        }
      },
      "caps" => %{"egress" => %{"domains" => ["api.example.com"]}}
    }

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    ref = "r:local." <> name
    default = disclosed_entry!(ctx, "#{name} default")
    profile_id = walk!(ctx, %{ref: ref, bindings: [%{need: "api_key", entry_id: default.id}]})
    %{ref: ref, profile_id: profile_id, default: default}
  end

  defp disclosed_entry!(ctx, name) do
    {:ok, view} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: name,
        kind: "api_key",
        provider_hint: "example.com",
        fields: %{"KEY" => "k-#{name}"},
        destination: %{"hosts" => ["api.example.com"]},
        disclose: true
      })

    view
  end

  # A grant through the consent walk, as a person makes it: a walk whose
  # head moved between its plan and its commit is refused `:stale_plan`
  # and planned again, as the conflict asks, a bounded number of times.
  defp walk!(ctx, decisions, tries \\ 20) do
    {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, Map.take(decisions, [:ref, :label]))
    {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

    case Sanctum.Consent.Commit.commit(ctx, %{
           decisions: decisions,
           plan_token: plan.plan_token,
           proof: preview.proof,
           commit_digest: preview.commit_digest,
           expected_consent_revision: plan.expected_consent_revision
         }) do
      {:ok, %{profile_id: profile_id}} ->
        profile_id

      {:error, {:consent_conflict, %{cause: :stale_plan}}} when tries > 1 ->
        # sleep-ok: backoff of walk!'s bounded retry (tries) after a stale plan, before planning
        # again
        Process.sleep(50)
        walk!(ctx, decisions, tries - 1)
    end
  end

  defp pins(turn),
    do: Map.take(turn, [:profile_id, :consent_id, :agent_capability_digest, :root_execution_id])

  test "a named-account grant leaves the running turn pinned and only a new turn uses it", %{
    ctx: ctx,
    thread: thread
  } do
    %{ref: app, default: default} = launchable_app!(ctx)
    versioned = app <> ":1.0.0"
    {:ok, app_name} = Prima.EntryRef.to_name_ref(app)

    launch = fn id ->
      calls([
        {id, "execution",
         %{
           "action" => "run",
           "reference" => versioned,
           "function" => "api#run",
           "args" => %{},
           "connection" => "Supabase 2"
         }}
      ])
    end

    start_supervised!(
      {ScriptedWorker,
       ref: [@model, app],
       script: [launch.("c1"), launch.("c2"), {:output, %{"answered" => true}}, reply("launched")]}
    )

    # The app's profile binds no "Supabase 2": the launch ends its turn as
    # setup required, naming the app and the account, never an entry.
    first = accept!(ctx, thread, "@aqua run it as Supabase 2")

    assert {:failed, {:setup_required, {^versioned, nil, "Supabase 2"}}} =
             Task.await(run(ctx, first), 60_000)

    # It names the ended turn's own message, the one a retry sends again.
    first_message = first.message_id

    assert_receive %ThreadEvent{
                     kind: :consent_required,
                     data: %{
                       ref: ^versioned,
                       account: %{name: "Supabase 2", need: nil},
                       message_id: ^first_message
                     }
                   },
                   5_000

    assert is_binary(first_message)

    {:ok, ended} = Tape.turn(ctx, first.id)
    assert %{status: "failed", error: error} = ended
    assert error =~ "Supabase 2" and error =~ app

    {:ok, steps} = Tape.steps(ctx, ended)

    assert %{dispatch_state: "closed", outcome: "denied", error: said} =
             Enum.find(steps, &(&1.kind == "launch"))

    assert said =~ "Supabase 2"
    refute said =~ default.id
    refute Enum.any?(ScriptedWorker.calls(), &(&1.input == @app_call))

    pinned = pins(ended)
    {:ok, soul_before} = Opus.authority_for(ctx, {:id, ended.profile_id}, @soul)

    # The person grants "Supabase 2" on the app's own profile.
    supabase = disclosed_entry!(ctx, "#{app} supabase 2")

    walk!(ctx, %{
      ref: app,
      bindings: [
        %{need: "api_key", entry_id: default.id},
        %{need: "api_key", name: "Supabase 2", entry_id: supabase.id}
      ]
    })

    # The ended turn's pinned authority is what it was: the grant is the
    # app's, never the turn's.
    {:ok, after_grant} = Tape.turn(ctx, first.id)
    assert pins(after_grant) == pinned
    assert after_grant.status == "failed"
    {:ok, soul_after} = Opus.authority_for(ctx, {:id, ended.profile_id}, @soul)
    assert soul_before.consent_id == ended.consent_id
    assert soul_after.consent_id == ended.consent_id
    assert soul_after.resources == soul_before.resources

    # The retry is a new turn: its launch is decided on the entry
    # "Supabase 2" resolves to now, and runs at once.
    second = accept!(ctx, thread, "@aqua run it as Supabase 2 again")
    refute second.id == first.id
    assert :completed = Task.await(run(ctx, second), 60_000)

    # The new turn's launch rooted the app under the named binding, by its
    # own key.
    assert [%{authority: launched}] =
             Enum.filter(ScriptedWorker.calls(), &(&1.input == @app_call))

    assert launched.resources.vault.entry_id == supabase.id

    assert launched.resources.vault.binding_key ==
             Prima.Authority.Blob.binding_key(app_name, "@ingress", "Supabase 2")

    {:ok, steps} = Tape.steps(ctx, second)
    assert %{dispatch_state: "closed", outcome: "ok"} = Enum.find(steps, &(&1.kind == "launch"))
  end

  # The account a launch's decision bound is read again as the launch is
  # decided again at its dispatch. A head stored damaged since the decision
  # refuses the launch in the damaged head's sentence, never a stale
  # decision and never an outcome that could not be confirmed: the thread's
  # row the pane draws, and what an MCP client reads of the thread
  # (`thread.events`, since no tool dispatches a launch), carry it. Nothing
  # of the app starts.
  test "a launch whose app's own head is stored damaged after its decision says so in " <>
         "the thread, and starts nothing",
       %{ctx: ctx, thread: thread} do
    %{ref: app, profile_id: profile_id, default: default} = launchable_app!(ctx)
    work = disclosed_entry!(ctx, "#{app} work")

    walk!(ctx, %{
      ref: app,
      bindings: [
        %{need: "api_key", entry_id: default.id},
        %{need: "api_key", name: "Work", entry_id: work.id}
      ]
    })

    # The head is damaged while the read decided beside the launch is
    # admitted: after the launch's decision, before its dispatch.
    handler = {__MODULE__, make_ref()}
    {:ok, once} = Agent.start_link(fn -> false end)

    :ok =
      :telemetry.attach(
        handler,
        [:cyfr, :sanctum, :decision, :admitted],
        fn _event, _measurements, %{tool: tool, action: action}, _config ->
          if {tool, action} == {"crew", "list"} and not Agent.get_and_update(once, &{&1, true}) do
            # The decision is told in a process bound to no CYFR: the edit
            # binds to the test's.
            :ok =
              Arca.Instance.bind(ctx.instance, fn ->
                Sanctum.Test.ConsentFixtures.hand_edit_head!(ctx, profile_id,
                  blob_digest: "sha256:" <> String.duplicate("0", 64)
                )
              end)
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    start_supervised!(
      {ScriptedWorker,
       ref: [@model, app],
       script: [
         calls([
           {"c0", "crew", %{"action" => "list"}},
           {"c1", "execution",
            %{
              "action" => "run",
              "reference" => app <> ":1.0.0",
              "function" => "api#run",
              "args" => %{},
              "connection" => "Work"
            }}
         ]),
         reply("not launched")
       ]}
    )

    turn = accept!(ctx, thread, "@aqua look, then run it as Work")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :completed = Task.await(run(ctx, turn), 60_000)
      end)

    assert Agent.get(once, & &1)

    sentence =
      "the account \"Work\" of #{app}:1.0.0 could not be read: This consent is " <>
        "damaged and cannot be used — revoke profile #{profile_id} and grant it again."

    # Nothing of the app started: no run of it, and no row.
    refute Enum.any?(ScriptedWorker.calls(), &(&1.input == @app_call))

    assert Arca.Repo.all(
             from(e in Arca.Schemas.Execution,
               where: e.athanor_id == ^ctx.athanor_id and like(e.reference, ^"#{app}%"),
               select: e.id
             )
           ) == []

    {:ok, steps} = Tape.steps(ctx, turn)

    # Decided again as it dispatched, it was refused on the head as it
    # stood then.
    assert %{dispatch_state: "closed", outcome: "denied", result_message_id: result} =
             Enum.find(steps, &(&1.kind == "launch"))

    # The thread's row the pane draws, and what an MCP client reads of the
    # same row, say the damaged head in the same words.
    assert {:ok, %{kind: "tool_result", content: shown}} = Tape.message(ctx, result)

    assert %{"kind" => "tool_result", "content" => read} =
             mcp_thread_messages(ctx, thread) |> Enum.find(&(&1["id"] == result))

    assert {shown, read} == {sentence, sentence}

    # Nothing read the refusal as a reason the refusal table does not know.
    refute log =~ "Prima.Refusal"

    # Refused before its run was asked for, the launch brought nothing into
    # the turn.
    assert read_threads(ctx, turn) == []
  end

  # The thread the launching turn read before its launch.
  @turn_read "thr_turn_read"

  # A launch of `launchable_app!/1`'s app through the loop, by a turn that
  # read another thread (`@turn_read`): decided and run at once, its
  # run stopping at `{:probe, self()}` for `on_probe` to act on its root,
  # by id. Answers the app, the turn, the turn's read threads as the app
  # ran, the root's id and the loop's result.
  defp launch_through_loop!(ctx, thread, app_answer, on_probe) do
    %{ref: app} = launchable_app!(ctx)

    start_supervised!(
      {ScriptedWorker,
       ref: [@model, app],
       script: [
         calls([
           {"c1", "execution",
            %{
              "action" => "run",
              "reference" => app <> ":1.0.0",
              "function" => "api#run",
              "args" => %{}
            }}
         ]),
         {:probe, self()},
         app_answer,
         reply("after the launch")
       ]}
    )

    turn = accept!(ctx, thread, "@aqua launch it")
    :ok = Tape.join_threads(ctx, turn, [@turn_read])
    task = run(ctx, turn)
    assert_receive {:scripted_probe, runner, root_id}, 30_000
    at_launch = read_threads(ctx, turn)
    on_probe.(root_id)
    send(runner, :continue)

    %{
      app: app,
      turn: turn,
      at_launch: at_launch,
      root_id: root_id,
      result: Task.await(task, 60_000)
    }
  end

  # What the launched app reads: a thread no other step of the turn
  # holds, so the turn holding it is the app's doing.
  @app_read "thr_app_read"

  defp app_read!(ctx, execution_id),
    do: :ok = Arca.Execution.join_threads(Sanctum.Context.actor(ctx), execution_id, [@app_read])

  defp read_threads(ctx, turn) do
    {:ok, %{read_threads: read}} = Tape.turn(ctx, turn.id)
    Arca.ThreadStorage.threads_of(read)
  end

  test "a launch roots its app under its step's own id, seeded with the turn's " <>
         "read threads, and its tree's read threads join the turn by its completion result",
       %{ctx: ctx, thread: thread} do
    %{turn: turn, at_launch: shown, root_id: root_id, result: result} =
      launch_through_loop!(ctx, thread, {:output, %{"answered" => true}}, &app_read!(ctx, &1))

    assert result == :completed

    # The turn's read threads as they stood at the launch, and nothing the
    # app read.
    assert shown == [@turn_read]

    {:ok, steps} = Tape.steps(ctx, turn)

    assert %{child_execution_id: ^root_id, outcome: "ok"} =
             Enum.find(steps, &(&1.kind == "launch"))

    # The app rooted under the launch step's own id, seeded with them
    # beside what it read.
    actor = Sanctum.Context.actor(ctx)
    assert Arca.Execution.read_threads(actor, root_id) == {:ok, Enum.sort([@app_read | shown])}

    # What the app read reached the turn by its completion result.
    assert read_threads(ctx, turn) == Enum.sort([@app_read, @turn_read])
  end

  test "a launched app that fails brings its tree's read threads into the turn from its root's " <>
         "row",
       %{ctx: ctx, thread: thread} do
    %{turn: turn, root_id: root_id, result: result} =
      launch_through_loop!(ctx, thread, {:error, "the app failed"}, &app_read!(ctx, &1))

    assert result == :completed
    {:ok, steps} = Tape.steps(ctx, turn)

    assert %{child_execution_id: ^root_id, outcome: "error"} =
             Enum.find(steps, &(&1.kind == "launch"))

    assert read_threads(ctx, turn) == Enum.sort([@app_read, @turn_read])
  end

  # What an MCP client reads of `thread` (`thread.events`, through the
  # router as the transport dispatches it): its rows, decoded from the
  # tool result's one text block.
  defp mcp_thread_messages(ctx, thread) do
    message = %Prima.MCP.Message{
      type: :request,
      id: 1,
      method: "tools/call",
      params: %{
        "name" => "thread",
        "arguments" => %{"action" => "events", "thread" => thread.id}
      }
    }

    assert {:ok, %{"isError" => false, "content" => [%{"type" => "text", "text" => text}]}} =
             Emissary.MCP.Router.dispatch(ctx, message)

    Jason.decode!(text)["messages"]
  end

  # A reagent of the person's own with no exit at all, granted, which the
  # soul runs at once.
  defp quiet_app!(ctx) do
    # A root runs only in a filled athanor (`Sanctum.Provisioning.ready/1`),
    # and a launch decided to run starts at once.
    Sanctum.TestContext.ready!(ctx.athanor_id)
    name = "quiet-app-#{System.unique_integer([:positive])}"

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: name,
          version: "1.0.0",
          manifest: Jason.encode!(%{"name" => name, "version" => "1.0.0"})
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    ref = "r:local." <> name
    walk!(ctx, %{ref: ref, bindings: []})
    ref
  end

  defp workspace!(ctx) do
    %Arca.Schemas.Thread{}
    |> Arca.Schemas.Thread.changeset(%{
      id: Prima.UUID7.generate_id("thread"),
      athanor_id: ctx.athanor_id,
      kind: "workspace",
      workspace_state: "open",
      title: "Run the app",
      created_by: ctx.user_id
    })
    |> Arca.Repo.insert!()
  end

  defp runs_of(ctx, ref) do
    Arca.Repo.all(
      from(e in Arca.Schemas.Execution,
        where: e.athanor_id == ^ctx.athanor_id and like(e.reference, ^"#{ref}%"),
        select: %{id: e.id, user_id: e.user_id, origin: e.origin, parent: e.parent_execution_id}
      )
    )
  end

  test "a launch runs at once, on the daily thread and in a workspace thread: " <>
         "dispatched once, its step closed with the run's result, the root let go and taken " <>
         "back around it",
       %{ctx: ctx, thread: daily} do
    app = quiet_app!(ctx)
    {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "We are planning a trip.")
    start_supervised!({ScriptedWorker, ref: [@model, app], script: []})

    for room <- [daily, workspace!(ctx)] do
      ScriptedWorker.script([
        calls([
          {"c1", "execution",
           %{
             "action" => "run",
             "reference" => app <> ":1.0.0",
             "function" => "api#run",
             "args" => %{}
           }}
        ]),
        {:probe, self()},
        {:output, %{"answered" => true}},
        reply("after the launch")
      ])

      before = runs_of(ctx, app)
      turn = accept!(ctx, room, "@aqua run it")
      task = run(ctx, turn)

      # While the app runs, the turn's root is let go around it.
      assert_receive {:scripted_probe, runner, root_id}, 30_000
      assert {:ok, %{status: "paused", paused_reason: "launch"}} = Tape.turn(ctx, turn.id)
      send(runner, :continue)

      # Taken back, the turn asks its model again and ends.
      assert :completed = Task.await(task, 60_000)
      {:ok, steps} = Tape.steps(ctx, turn)
      assert Enum.count(steps, &(&1.kind == "model")) == 2

      assert %{
               dispatch_state: "closed",
               outcome: "ok",
               child_execution_id: ^root_id,
               result_message_id: result
             } = Enum.find(steps, &(&1.kind == "launch"))

      assert {:ok, %{content: content}} = Tape.message(ctx, result)
      assert content =~ "answered"

      # Dispatched once, as the turn's person under its own origin.
      assert runs_of(ctx, app) -- before == [
               %{id: root_id, user_id: ctx.user_id, origin: "interactive", parent: nil}
             ]
    end
  end

  test "a launch whose run's outcome is not known stops the turn on it, and is never run again",
       %{ctx: ctx, thread: thread} do
    app = quiet_app!(ctx)

    start_supervised!(
      {ScriptedWorker,
       ref: [@model, app],
       script: [
         calls([
           {"c1", "execution",
            %{
              "action" => "run",
              "reference" => app <> ":1.0.0",
              "function" => "api#run",
              "args" => %{}
            }}
         ]),
         {:probe, self()},
         reply("never sent")
       ]}
    )

    turn = accept!(ctx, thread, "@aqua run it")
    task = run(ctx, turn)
    assert_receive {:scripted_probe, runner, _root_id}, 30_000

    # The app's runner ends while it holds the run.
    Process.exit(runner, :kill)

    assert {:paused, :uncertain} = Task.await(task, 60_000)
    assert {:ok, %{status: "paused", paused_reason: "uncertain"}} = Tape.turn(ctx, turn.id)
    {:ok, steps} = Tape.steps(ctx, turn)

    assert %{dispatch_state: "uncertain"} =
             Enum.find(steps, &(&1.kind == "launch"))

    assert Enum.count(steps, &(&1.kind == "model")) == 1
    assert [_once] = runs_of(ctx, app)
  end

  test "a launch by a soul whose tools name no execution.run is refused as not offered",
       %{ctx: ctx, thread: thread} do
    # The soul's own definition stops naming execution.run, and its grant
    # is walked again for the shape that moved.
    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "update",
        "name" => "aqua",
        "tools_remove" => ["execution.run"]
      })

    consent!(ctx, "aqua")
    turn = accept!(ctx, thread, "@aqua launch the model")

    script!([
      calls([
        {"c1", "execution",
         %{"action" => "run", "reference" => @model, "function" => @chat, "args" => %{}}}
      ]),
      reply("not launched")
    ])

    assert :completed = Task.await(run(ctx, turn), 60_000)
    {:ok, steps} = Tape.steps(ctx, turn)

    assert %{dispatch_state: "closed", outcome: "denied"} =
             launch = Enum.find(steps, &(&1.kind == "launch"))

    assert {:ok, %{content: said}} = Tape.message(ctx, launch.result_message_id)
    assert said == "execution.run is not among the tools Aqua is offered"
    refute Enum.any?(ScriptedWorker.calls(), &(&1.input == @app_call))
  end

  # What a hand's child read before its runner was lost: a thread no other
  # step of the turn holds.
  @lost_read "thr_lost_read"

  test "a hand whose runner is lost answers its outcome unknown: the turn stops on it, and what the child read joins the turn",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua fetch it")
    start_supervised!({ScriptedWorker, ref: [@model, "r:local.http"], script: []})

    ScriptedWorker.script([
      calls([{"c1", "http", %{"action" => "get", "url" => "https://example.test/x"}}]),
      {:probe, self()},
      reply("fetched")
    ])

    task = run(ctx, turn)
    assert_receive {:scripted_probe, runner, child}, 30_000
    :ok = Arca.Execution.join_threads(Sanctum.Context.actor(ctx), child, [@lost_read])

    # The runner ends while it holds the run: its worker service reports
    # the exit, the attempt lapses, and the waiting worker is answered.
    Process.exit(runner, :kill)

    assert {:paused, :uncertain} = Task.await(task, 60_000)
    assert {:ok, %{status: "paused", paused_reason: "uncertain"}} = Tape.turn(ctx, turn.id)
    {:ok, steps} = Tape.steps(ctx, turn)

    assert %{dispatch_state: "uncertain", outcome: "uncertain"} =
             Enum.find(steps, &(&1.action == "get"))

    # No model round follows the lost call: the model never hears an
    # ordinary error it could answer by calling again.
    assert Enum.count(steps, &(&1.kind == "model")) == 1
    assert read_threads(ctx, turn) == [@lost_read]
  end

  test "a worker that dies with its call's in-process handler still running stops the handler before the step settles",
       %{ctx: ctx, thread: thread} do
    turn = accept!(ctx, thread, "@aqua fetch it")
    start_supervised!({ScriptedWorker, ref: [@model, "r:local.http"], script: []})

    ScriptedWorker.script([
      calls([{"c1", "http", %{"action" => "get", "url" => "https://example.test/x"}}]),
      {:probe, self()},
      reply("fetched")
    ])

    task = run(ctx, turn)
    assert_receive {:scripted_probe, _runner, child}, 30_000
    {:ok, steps} = Tape.steps(ctx, turn)
    get = Enum.find(steps, &(&1.action == "get"))

    # A handler the gate runs under the step's handle, registered under a
    # claimer that stays alive: only the loop's own settlement of the dead
    # worker's step stops it.
    handle = {turn.id, get.id, get.generation}
    test = self()

    claimer =
      spawn(fn ->
        send(test, {:claimed, Sanctum.RunningTasks.claim(Instances.a(), handle)})
        Process.sleep(:infinity)
      end)

    on_exit(fn -> Process.exit(claimer, :kill) end)
    assert_receive {:claimed, :ok}, 5_000
    handler = spawn(fn -> Process.sleep(:infinity) end)
    handler_ref = Process.monitor(handler)
    assert :ok = Sanctum.RunningTasks.register_handle(Instances.a(), handle, handler)

    # The loop's worker waits on the call's child: it dies.
    %{waiter: worker} = :sys.get_state(Opus.Attempt.whereis(Instances.a(), child))
    Process.exit(worker, :kill)

    assert_receive {:DOWN, ^handler_ref, :process, ^handler, :cancelled}, 10_000
    assert {:paused, :uncertain} = Task.await(task, 60_000)
    assert {:ok, %{dispatch_state: "uncertain"}} = Tape.step(ctx, get.id)

    Prima.Test.Wait.wait_until(
      fn -> :ets.lookup(Sanctum.RunningTasks.Handles, handle) == [] end,
      5_000,
      "the handle's row to go with its handler"
    )
  end

  test "a launch whose result could not be kept ends the loop unwritten, its root never taken " <>
         "back",
       %{ctx: ctx, thread: thread} do
    %{turn: turn, result: result} =
      launch_through_loop!(ctx, thread, {:output, %{"answered" => true}}, fn _root_id ->
        StoreRefusal.refuse_update!("turn_steps", [
          {"kind", "launch"},
          {"dispatch_state", "closed"}
        ])
      end)

    assert {:unwritten, _} = result
    assert {:ok, %{status: "paused", paused_reason: "launch"}} = Tape.turn(ctx, turn.id)
  end

  test "a launch whose root cannot be taken back stops the turn paused around it, and nothing after it runs",
       %{ctx: ctx, thread: thread} do
    # The athanor is archived while the launched app runs, and the app then
    # fails on its own: its failure is known, and the turn's root no longer
    # stands, so no try takes it back.
    %{turn: turn, result: result} =
      launch_through_loop!(ctx, thread, {:error, "the app failed"}, fn _root_id ->
        assert %{status: "archived"} = Sanctum.TestContext.archive!(ctx.athanor_id)
      end)

    assert result == {:paused, :launch}
    assert {:ok, %{status: "paused", paused_reason: "launch"}} = Tape.turn(ctx, turn.id)
    {:ok, steps} = Tape.steps(ctx, turn)

    assert %{dispatch_state: "closed", outcome: "error"} =
             Enum.find(steps, &(&1.kind == "launch"))

    assert Enum.count(steps, &(&1.kind == "model")) == 1

    assert [_proposed_the_launch] =
             Enum.filter(ScriptedWorker.calls(), &(&1.input["function"] == @chat))
  end

  describe "a page's call the host proposes" do
    # What the runner does for a page's call while a turn runs
    # (`Aqua.Runner`): the step proposed into the running turn, and, with
    # `notify`, the loop told of it.
    defp page!(ctx, turn, name, args, notify \\ true) do
      {:ok, running} = Tape.turn(ctx, turn.id)
      request = Prima.UUID7.generate_id("pgc")

      call = %{
        request: request,
        name: name,
        arguments: args,
        user_id: ctx.user_id,
        put_turn_id: turn.id
      }

      proposal = Aqua.PageCalls.proposal(running, Aqua.PageCalls.row(call))
      {:ok, step} = Tape.propose_call(ctx, running, proposal)
      if notify, do: send(Aqua.Loop.holder(Instances.a(), turn.id), {:moved, turn.id})
      step
    end

    defp step!(ctx, turn, id) do
      {:ok, steps} = Tape.steps(ctx, turn)
      Enum.find(steps, &(&1.id == id))
    end

    # A bounded wait on what the rows show.
    defp until!(fun, tries \\ 200) do
      cond do
        fun.() -> :ok
        tries == 0 -> flunk("the rows never showed it")
        # sleep-ok: poll interval of until!'s bounded wait (200 tries) on what the rows show
        true -> Process.sleep(50) && until!(fun, tries - 1)
      end
    end

    defp chats, do: Enum.filter(ScriptedWorker.calls(), &(&1.input["function"] == @chat))

    defp page_rows(ctx, thread),
      do:
        ctx
        |> Sanctum.Context.actor()
        |> Threads.messages(thread.id)
        |> Enum.filter(&(&1.kind in ["page_call", "page_result"]))

    test "a page's read proposed while the model answers, with no word to the loop, runs " <>
           "with the round's own read after the answer and before the next round asks, " <>
           "and no model's request carries the page's call",
         %{ctx: ctx, thread: thread} do
      turn = accept!(ctx, thread, "@aqua look around")

      script!([
        {:probe, self()},
        calls([{"c1", "entry", %{"action" => "list"}}]),
        reply("done")
      ])

      task = run(ctx, turn)
      assert_receive {:scripted_probe, model, _child}, 30_000
      page = page!(ctx, turn, "entry.list", %{}, false)
      send(model, :continue)
      assert :completed = Task.await(task, 60_000)

      {:ok, steps} = Tape.steps(ctx, turn)

      assert [
               %{kind: "model", outcome: "ok"} = first,
               %{id: page_id, purpose: "page", outcome: "ok"},
               %{tool: "entry", purpose: "chat", outcome: "ok"} = own,
               %{kind: "model", outcome: "ok"} = second
             ] = steps

      assert page_id == page.id
      closed = step!(ctx, turn, page.id)

      for read <- [closed, own] do
        assert DateTime.compare(first.ended_at, read.started_at) != :gt
        assert DateTime.compare(read.ended_at, second.started_at) != :gt
      end

      # Its call and its answer are rows of their own, and the wire's answer.
      assert [%{kind: "page_call"}, %{kind: "page_result", content: body}] =
               page_rows(ctx, thread)

      assert %{"ok" => true} = Jason.decode!(body)

      # The second round's request carries the entry call, not the page's.
      [_, %{input: %{"args" => %{"request" => %{"messages" => messages}}}}] = requests = chats()
      sent = Jason.encode!(messages)
      [%{payload: call} | _] = page_rows(ctx, thread)
      assert sent =~ "c1"

      for request <- requests do
        refute Jason.encode!(request.input) =~ Jason.decode!(call)["tool_call_id"]
      end
    end

    test "a page's waiting launch runs before the round's own write",
         %{ctx: ctx, thread: thread} do
      app = quiet_app!(ctx)
      start_supervised!({ScriptedWorker, ref: [@model, app], script: []})

      ScriptedWorker.script([
        {:probe, self()},
        calls([
          {"c1", "notes", %{"action" => "keep", "name" => "after-page", "content" => "kept"}}
        ]),
        {:probe, self()},
        {:output, %{"answered" => true}},
        reply("done")
      ])

      turn = accept!(ctx, thread, "@aqua show it and keep a note")
      task = run(ctx, turn)
      assert_receive {:scripted_probe, model, _child}, 30_000

      launch =
        page!(
          ctx,
          turn,
          "execution.run",
          %{
            "reference" => app <> ":1.0.0",
            "function" => "api#run",
            "args" => %{}
          },
          false
        )

      send(model, :continue)
      assert_receive {:scripted_probe, runner, _child}, 30_000
      assert {:error, {:not_found, "note", "after-page"}} = Aqua.Notes.read(ctx, "after-page")
      send(runner, :continue)

      assert :completed = Task.await(task, 60_000)
      assert %{outcome: "ok", kind: "launch"} = step!(ctx, turn, launch.id)
      assert {:ok, %{content: "kept"}} = Aqua.Notes.read(ctx, "after-page")
    end

    test "told while the model answers, it runs at once beside the model, once, and a " <>
           "continuation does not dispatch it again",
         %{ctx: ctx, thread: thread} do
      turn = accept!(ctx, thread, "@aqua fetch it")
      start_supervised!({ScriptedWorker, ref: [@model, "r:local.http"], script: []})

      ScriptedWorker.script([
        {:probe, self()},
        calls([{"c1", "http", %{"action" => "get", "url" => "https://example.test/x"}}]),
        {:crash, :before_response}
      ])

      task = run(ctx, turn)
      assert_receive {:scripted_probe, model, _child}, 30_000
      page = page!(ctx, turn, "entry.list", %{})

      # It closes while the model's step is still open, with no answer.
      until!(fn -> step!(ctx, turn, page.id).dispatch_state == "closed" end)
      {:ok, [%{kind: "model", dispatch_state: "dispatched"} | _]} = Tape.steps(ctx, turn)
      send(model, :continue)

      # The round's own call's outcome is unknown: the turn stops on it, and
      # the sender's next line continues it.
      assert {:paused, :uncertain} = Task.await(task, 60_000)

      {:ok, _} =
        Tape.accept(ctx, thread.id, %{
          message: %{author: ctx.user_id, sent_by: "person", content: "go on"},
          steer_turn_id: turn.id
        })

      ScriptedWorker.script([reply("went on")])

      assert :completed =
               Task.await(
                 Task.async(fn ->
                   Aqua.Loop.run_nested(ctx: ctx, turn_id: turn.id, mode: :resume)
                 end),
                 60_000
               )

      assert %{outcome: "ok", generation: 0} = step!(ctx, turn, page.id)
      assert [%{kind: "page_call"}, %{kind: "page_result"}] = page_rows(ctx, thread)
    end

    test "a page's launch told while the model answers waits for that answer, then runs " <>
           "before the round's own calls with the root let go and taken back around it",
         %{ctx: ctx, thread: thread} do
      app = quiet_app!(ctx)
      start_supervised!({ScriptedWorker, ref: [@model, app], script: []})
      ScriptedWorker.script([{:probe, self()}, reply("done"), {:output, %{"answered" => true}}])

      turn = accept!(ctx, thread, "@aqua show it")
      task = run(ctx, turn)
      assert_receive {:scripted_probe, model, _child}, 30_000

      launch =
        page!(ctx, turn, "execution.run", %{
          "reference" => app <> ":1.0.0",
          "function" => "api#run",
          "args" => %{}
        })

      read = page!(ctx, turn, "entry.list", %{})

      # The loop took the notice: the read ran, the launch did not, and
      # the root was never let go under the model's run.
      until!(fn -> step!(ctx, turn, read.id).dispatch_state == "closed" end)
      assert %{dispatch_state: "proposed"} = step!(ctx, turn, launch.id)
      assert {:ok, %{status: "running"}} = Tape.turn(ctx, turn.id)
      send(model, :continue)

      assert :completed = Task.await(task, 60_000)

      assert %{outcome: "ok", kind: "launch", result_message_id: result} =
               step!(ctx, turn, launch.id)

      assert {:ok, %{kind: "page_result", content: body}} = Tape.message(ctx, result)
      assert %{"ok" => true, "result" => %{"answered" => true}} = Jason.decode!(body)

      # The model's answer called nothing: it is not asked again.
      assert [_one] = chats()
    end

    test "a page's write told while the model answers runs at once beside it, once, " <>
           "and the model is not asked again",
         %{ctx: ctx, thread: thread} do
      turn = accept!(ctx, thread, "@aqua wait")
      script!([{:probe, self()}, reply("done")])
      task = run(ctx, turn)
      assert_receive {:scripted_probe, model, _child}, 30_000

      page = page!(ctx, turn, "notes.keep", %{"name" => "from-page", "content" => "x"})

      # It closes while the model's step is still open, with no answer.
      until!(fn -> step!(ctx, turn, page.id).dispatch_state == "closed" end)
      {:ok, [%{kind: "model", dispatch_state: "dispatched"} | _]} = Tape.steps(ctx, turn)
      send(model, :continue)
      assert :completed = Task.await(task, 60_000)

      assert %{outcome: "ok", generation: 0} = step!(ctx, turn, page.id)
      assert {:ok, %{content: "x"}} = Aqua.Notes.read(ctx, "from-page")
      assert [_one] = chats()
    end

    test "a page's call whose outcome is unknown while the model answers stops the turn at " <>
           "once: the model's worker is stopped, its step closed, and no round follows",
         %{ctx: ctx, thread: thread} do
      start_supervised!({ScriptedWorker, ref: [@model, "r:local.http"], script: []})
      # Items are taken as each run plays: the model's run holds at the
      # first probe, and the page's call's run takes the second.
      ScriptedWorker.script([{:probe, self()}, {:probe, self()}, reply("never read")])

      turn = accept!(ctx, thread, "@aqua fetch")
      task = run(ctx, turn)
      assert_receive {:scripted_probe, _model, model_child}, 30_000
      page = page!(ctx, turn, "http.get", %{"url" => "https://example.test/x"})
      assert_receive {:scripted_probe, runner, _child}, 30_000
      Process.exit(runner, :kill)

      assert {:paused, :uncertain} = Task.await(task, 60_000)
      assert {:ok, %{status: "paused", paused_reason: "uncertain"}} = Tape.turn(ctx, turn.id)
      {:ok, steps} = Tape.steps(ctx, turn)

      assert [%{kind: "model", dispatch_state: "closed", outcome: "error"} = model, _page] =
               steps

      assert model.child_execution_id == model_child
      assert %{dispatch_state: "uncertain"} = step!(ctx, turn, page.id)
      assert [_one] = chats()
    end

    test "with the model's last answer given, a page's call proposed between the steps runs " <>
           "before the turn ends, and the model is not asked again",
         %{ctx: ctx, thread: thread} do
      start_supervised!({ScriptedWorker, ref: [@model, "r:local.http"], script: []})

      ScriptedWorker.script([
        calls([{"c1", "http", %{"action" => "get", "url" => "https://example.test/x"}}]),
        {:probe, self()},
        %{"status" => 200, "body" => "x"},
        reply("done")
      ])

      turn = accept!(ctx, thread, "@aqua fetch")
      task = run(ctx, turn)

      # The loop waits on the round's own call, not on its model: the page's
      # call waits for the next round's start.
      assert_receive {:scripted_probe, runner, _child}, 30_000
      page = page!(ctx, turn, "entry.list", %{})
      assert %{dispatch_state: "proposed"} = step!(ctx, turn, page.id)
      send(runner, :continue)

      assert :completed = Task.await(task, 60_000)
      {:ok, steps} = Tape.steps(ctx, turn)
      [_, _, closed, second] = steps
      assert closed.id == page.id and closed.outcome == "ok"
      assert DateTime.compare(closed.ended_at, second.started_at) != :gt
    end

    test "a hand a page calls answers it with its reagent's result whole, as the endpoint would",
         %{ctx: ctx, thread: thread} do
      start_supervised!({ScriptedWorker, ref: [@model, "r:local.http"], script: []})

      fetched = %{
        "status" => 200,
        "content-type" => "text/plain",
        "headers" => [],
        "body" => Base.encode64("x"),
        "truncated" => false
      }

      ScriptedWorker.script([{:probe, self()}, {:ok, fetched}, reply("done")])

      turn = accept!(ctx, thread, "@aqua fetch")
      task = run(ctx, turn)
      assert_receive {:scripted_probe, model, _child}, 30_000
      page = page!(ctx, turn, "http.get", %{"url" => "https://example.test/x"})
      until!(fn -> step!(ctx, turn, page.id).dispatch_state == "closed" end)
      send(model, :continue)
      assert :completed = Task.await(task, 60_000)

      %{result_message_id: result} = step!(ctx, turn, page.id)
      assert {:ok, %{content: body}} = Tape.message(ctx, result)

      assert %{"v" => 1, "ok" => true, "result" => %{"ok" => fetched}} == Jason.decode!(body)
    end

    test "a page's call with a null or a decimal argument is answered invalid_argument and " <>
           "runs nothing",
         %{ctx: ctx, thread: thread} do
      start_supervised!({ScriptedWorker, ref: [@model, "r:local.http"], script: []})
      ScriptedWorker.script([{:probe, self()}, reply("done")])

      turn = accept!(ctx, thread, "@aqua fetch")
      task = run(ctx, turn)
      assert_receive {:scripted_probe, model, _child}, 30_000

      null =
        page!(
          ctx,
          turn,
          "http.get",
          %{"url" => "https://example.test/x", "headers" => nil},
          false
        )

      decimal = page!(ctx, turn, "http.get", %{"url" => "https://example.test/x", "wait" => 0.5})

      until!(fn ->
        Enum.all?([null, decimal], &(step!(ctx, turn, &1.id).dispatch_state == "closed"))
      end)

      send(model, :continue)
      assert :completed = Task.await(task, 60_000)

      answers =
        for page <- [null, decimal] do
          %{result_message_id: result, outcome: "denied"} =
            step!(ctx, turn, page.id)

          {:ok, %{content: body} = row} = Tape.message(ctx, result)
          {Tape.payload(row)["status"], Jason.decode!(body)}
        end

      assert answers == [
               {400,
                %{
                  "v" => 1,
                  "ok" => false,
                  "error" => %{
                    "class" => "invalid_argument",
                    "message" =>
                      "http.get: the argument headers is null; leave it out to keep it as it stands, or give it a value. An argument that can be cleared names the value that clears it in its description",
                    "stage" => "execution"
                  }
                }},
               {400,
                %{
                  "v" => 1,
                  "ok" => false,
                  "error" => %{
                    "class" => "invalid_argument",
                    "message" =>
                      "http.get: the argument wait is a decimal number; give a whole number, " <>
                        "or the number as text",
                    "stage" => "execution"
                  }
                }}
             ]

      assert Enum.all?(ScriptedWorker.calls(), &(&1.input["function"] in [@describe, @chat]))
    end

    test "a page's launch whose request ends while it waits for the model's answer is " <>
           "skipped and runs nothing",
         %{ctx: ctx, thread: thread} do
      app = quiet_app!(ctx)
      start_supervised!({ScriptedWorker, ref: [@model, app], script: []})
      ScriptedWorker.script([{:probe, self()}, reply("done"), {:output, %{"answered" => true}}])

      turn = accept!(ctx, thread, "@aqua show it")
      task = run(ctx, turn)
      assert_receive {:scripted_probe, model, _child}, 30_000

      launch =
        page!(ctx, turn, "execution.run", %{
          "reference" => app <> ":1.0.0",
          "function" => "api#run",
          "args" => %{}
        })

      {:ok, %{client_id: request}} = Tape.message(ctx, launch.message_id)
      assert {:ok, %{turn_id: turn_id}} = Tape.end_call(ctx, thread.id, request, "ended")
      assert turn_id == turn.id
      send(model, :continue)

      assert :completed = Task.await(task, 60_000)
      assert %{dispatch_state: "closed", outcome: "skipped"} = step!(ctx, turn, launch.id)
      refute Enum.any?(ScriptedWorker.calls(), &(&1.input == @app_call))
    end

    test "a turn opened on a page's call whose request ended before the turn ran records no " <>
           "step, runs nothing and completes",
         %{ctx: ctx, thread: thread} do
      app = quiet_app!(ctx)
      start_supervised!({ScriptedWorker, ref: [@model, app], script: []})
      ScriptedWorker.script([reply("put"), {:output, %{"ran" => true}}])
      put = accept!(ctx, thread, "@aqua put the page")
      assert :completed = Task.await(run(ctx, put), 60_000)

      # The turn the runner opens on a call with no turn running.
      request = Prima.UUID7.generate_id("pgc")

      call = %{
        request: request,
        name: "execution.run",
        arguments: %{"reference" => app <> ":1.0.0", "function" => "api#run", "args" => %{}},
        user_id: ctx.user_id,
        put_turn_id: put.id
      }

      {:ok, %{turn: turn}} =
        Tape.accept(ctx, thread.id, %{
          message: %{
            author: Prima.Author.agent(),
            sent_by: "aqua",
            kind: "page_call",
            content: call.name,
            payload: Aqua.PageCalls.row(call),
            client_id: request
          },
          turn: %{agent: "aqua", requested_by: ctx.user_id}
        })

      assert {:ok, %{turn_id: turn_id, skipped: []}} =
               Tape.end_call(ctx, thread.id, request, "ended")

      assert turn_id == turn.id
      assert :completed = Task.await(run(ctx, turn), 60_000)
      assert {:ok, %{status: "completed"} = ended} = Tape.turn(ctx, turn.id)
      assert {:ok, []} = Tape.steps(ctx, ended)
      refute Enum.any?(ScriptedWorker.calls(), &(&1.input == @app_call))
    end

    test "a turn completes only once no page's call is still proposed in it",
         %{ctx: ctx, thread: thread} do
      turn = accept!(ctx, thread, "@aqua hello")
      script!([{:probe, self()}, reply("hi")])
      task = run(ctx, turn)
      assert_receive {:scripted_probe, model, _child}, 30_000
      {:ok, running} = Tape.turn(ctx, turn.id)
      page = page!(ctx, turn, "entry.list", %{}, false)
      assert {:error, :call_pending} = Tape.finish(ctx, running, "completed")

      send(model, :continue)
      assert :completed = Task.await(task, 60_000)
      assert %{outcome: "ok"} = step!(ctx, turn, page.id)
    end
  end
end
