# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.SeatTest do
  @moduledoc """
  Aqua as a seat, through the real loop and a scripted model: Aqua runs on
  the crew member its file names, with that member's brain, model and
  options and its own prompt and tools, its prompt in two parts (its file's,
  then CYFR's) with the job apart from both; a turn pins Aqua's file, so a
  member chosen while a turn is open does not retarget it, recovery
  included, and the next turn runs on the new one once its consent is
  given, which choosing does not give; a member that does not stand
  refuses Aqua's turn with the sentence Aqua's card says; a file that
  names a brain of its own is refused; and the member Aqua runs on is
  still a worker under its own name, briefed as one, which asks nobody.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  import Ecto.Query, only: [from: 2]

  alias Aqua.Tape
  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Bus.ThreadEvent
  alias Cyfr.Test.ScriptedWorker

  @soul "agent:local.aqua"
  @model "r:local.openai"
  @openrouter "r:local.openrouter"
  @chat Aqua.ModelChat.functions().chat
  @context "\n\n---\n\n## Runtime Context\n\n"
  # A rebuilt turn whose pins moved since its root was claimed.
  @moved_on "The turn moved on — read the thread again and retry"
  # A turn whose pinned grant, Aqua's or its brain's, was given again or
  # taken back while it worked, said as its member's.
  @regranted " stopped because a grant it was working under, Aqua's or its model's key, " <>
               "changed while it worked. Send a message to go on."
  @aqua_regranted "Aqua" <> @regranted
  # A member's job Aqua handed it is asked for again.
  @member_regranted "claude stopped because a grant it was working under, Aqua's or its " <>
                      "model's key, changed while it worked. Ask claude for it again."

  setup do
    # Deliberate crashes in other tests must not spend this test's restart budget.
    restart_runner_supervisor!()
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    {ctx, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    athanor = Sanctum.Test.People.athanor!(user)
    ctx = %{ctx | athanor_id: athanor.id, origin: :interactive}
    segments = Arca.Storage.physical_segments(Sanctum.Context.actor(ctx), [])
    tree = Path.join([Arca.Test.SuiteBoot.storage_root() | segments])
    on_exit(fn -> File.rm_rf!(tree) end)

    # The seed's Aqua runs on its own crew member on the openai brain
    # (`Cyfr.Test.SeedBundle.seat!/2`), beside two more members of the
    # seed's own to choose: one on openrouter and one on a program.
    seed = Cyfr.Test.SeedBundle.lay!(~w(openai openrouter files http))

    :ok =
      Cyfr.Test.SeedBundle.member!(seed, "explorer",
        brain_ref: @openrouter,
        model: "gemini-pro-latest"
      )

    :ok =
      Cyfr.Test.SeedBundle.member!(seed, "claude-code",
        title: "Claude Code",
        program: "claude",
        model: "opus"
      )

    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, %{provisioned_at: %DateTime{}}} =
      Sanctum.Provisioning.provision(ctx.instance, athanor, ctx)

    Sanctum.Test.ConsentFixtures.bind_key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-test"})

    ScriptedWorker.fresh_limits!(ctx, [@model, @openrouter, "r:local.files", "r:local.http"])

    {:ok, room} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    :ok = Aqua.Runner.subscribe(Instances.a(), room.id, ctx.athanor_id)
    {:ok, ctx: ctx, room: room, holder: Cyfr.Test.SeedBundle.seat_member()}
  end

  defp actor(ctx), do: Sanctum.Context.actor(ctx)

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @model, script: items})

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  defp tool_calls(blocks),
    do: %{
      "content" =>
        Enum.map(blocks, fn {id, name, args} ->
          %{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}
        end),
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

  defp accept!(ctx, thread, text, agent \\ "aqua") do
    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: text},
        turn: %{agent: agent, requested_by: ctx.user_id}
      })

    turn
  end

  defp run(ctx, turn), do: Aqua.Loop.run(ctx: ctx, turn_id: turn.id)

  # The model calls of `name`'s turns: every call names the crew's one
  # grant, Aqua's, so the worker is the turn the call's root holds.
  defp chats(ctx, name) do
    Enum.filter(
      ScriptedWorker.calls(),
      &(&1.input["function"] == @chat and worker_of(ctx, &1) == name)
    )
  end

  # The chat request a brain's call carried, in the interface's JSON form
  # (`Aqua.ModelChat.chat/1`).
  defp request_of(%{input: %{"function" => @chat, "args" => %{"request" => request}}}),
    do: request

  defp worker_of(ctx, %{execution_id: id}) do
    case Arca.Execution.get_tenant(actor(ctx), id) do
      %{root_execution_id: root} ->
        Arca.Repo.one(
          from(t in Arca.Schemas.Turn,
            where: t.athanor_id == ^ctx.athanor_id and t.root_execution_id == ^(root || id),
            select: t.agent
          )
        )

      _another_athanors ->
        nil
    end
  end

  defp aqua!(ctx, args) do
    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, Map.merge(args, %{"action" => "update", "name" => "aqua"}))

    {:ok, _} = Compendium.AgentIndex.sync(ctx)
    :ok
  end

  # Aqua's consent given again as a person gives it, its brain's key the
  # one the brain's own profile binds.
  defp consent!(ctx, ref, selections) do
    decisions = %{ref: ref, selections: selections}
    {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: ref})
    {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

    {:ok, _} =
      Sanctum.Consent.Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })

    :ok
  end

  # The head of the crew's one grant, Aqua's.
  defp grant_head(ctx) do
    {:ok, [profile]} = Arca.ConsentStorage.profiles(actor(ctx), @soul)
    {:ok, head, _refs} = Arca.ConsentStorage.get_head(actor(ctx), profile.id)
    {:ok, head}
  end

  defp seat_prompt do
    {:ok, %{prompt: prompt}} = Compendium.AquaTemplate.shipped_agent(Instances.a(), "aqua")
    String.trim_trailing(prompt)
  end

  defp system_lines(ctx, thread) do
    for row <- Threads.messages(actor(ctx), thread.id), row.kind == "system", do: row.content
  end

  # What the agent said in the thread in turn `turn_id`.
  defp answers(ctx, thread, turn_id),
    do: for(row <- said(ctx, thread, turn_id), do: row.content)

  # What `agent` said in the thread in turn `turn_id`, beside the job Aqua
  # handed it there.
  defp answered_by(ctx, thread, turn_id, agent),
    do: for(%{sent_by: ^agent} = row <- said(ctx, thread, turn_id), do: row.content)

  defp said(ctx, thread, turn_id) do
    agent = Arca.Schemas.Message.agent_author()

    for %{author: ^agent, turn_id: ^turn_id} = row <- Threads.messages(actor(ctx), thread.id),
        do: row
  end

  # The next read of an agent's pinned bytes, which a turn makes only once
  # it has started (`Aqua.Loop.Turn.build/3`), held in the process that
  # makes it until it is killed, the test told as a scripted probe tells
  # it (`running!/1`).
  defp hold_at_pinned_agent_read! do
    test = self()
    armed = :atomics.new(1, [])
    :ok = :atomics.put(armed, 1, 1)
    handler = "seat-pinned-read-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if meta[:source] == "agent_revisions" and
               String.starts_with?(meta[:query] || "", "SELECT") and
               :atomics.compare_exchange(armed, 1, 1, 0) == :ok do
            send(test, {:scripted_probe, self(), :pinned_agent_read})

            receive do
              :continue -> :ok
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp restart_runner_supervisor! do
    :ok = Supervisor.terminate_child(Aqua.RunnerTree, Aqua.RunnerSupervisor)
    {:ok, _supervisor} = Supervisor.restart_child(Aqua.RunnerTree, Aqua.RunnerSupervisor)
    :ok
  end

  # The thread's runner and loop, once the turn's model call is held open.
  # A job Aqua hands `member` as `crew.ask` writes it, delivered into its
  # thread `child`: the member's turn there.
  defp handed!(ctx, room, child, member, task) do
    {:ok, %{message: request}} =
      Tape.accept(ctx, room.id, %{
        message: %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          addressee: member,
          status: "pending",
          content: task
        },
        request: %{
          member: member,
          task: task,
          options: %{},
          person_id: ctx.user_id,
          origin: :interactive
        }
      })

    assert {:ok, %{"applied" => 1}} = Aqua.Crew.drain(Instances.a(), ctx.athanor_id)

    [%{turn_id: job}] =
      Enum.filter(
        Arca.ThreadStorage.messages(Sanctum.Context.actor(ctx), child.id),
        &(Tape.payload(&1)["request_id"] == request.id)
      )

    job
  end

  defp running!(thread) do
    assert_receive {:scripted_probe, call, _}, 60_000
    runner = Aqua.Runner.whereis(Instances.a(), thread.id)
    %{live: %{turn_id: turn, task: %Aqua.Loop.Worker.Handle{pid: loop}}} = :sys.get_state(runner)
    %{runner: runner, loop: loop, call: call, turn: turn}
  end

  # Aqua's turn on `text`, its model call held open until released.
  defp open_turn!(ctx, room, text) do
    {:ok, %{turn_id: turn_id}} = Aqua.Runner.send_message(ctx, room.id, "@aqua " <> text)
    {turn_id, running!(room)}
  end

  # The held call released, and the loop runs the turn to its end.
  defp finish!(pids) do
    send(pids.call, :continue)
    assert_receive %ThreadEvent{kind: :turn_finished}, 60_000
  end

  # The runner killed mid-call, and its restart takes the turn over. The
  # dead call is answered, for the test to release once nothing else is
  # scripted after it, and the restart budget is fresh again once the loop
  # that took the turn over has let it go. That loop announces the turn's
  # end before its last read (`Aqua.Tape.finish/4` reads the thread after
  # it), and the runner stopped under it has the workers' server kill it
  # wherever it stands: inside that read, on the test's shared connection,
  # it takes the owner's checkout with it.
  defp take_over!(pids) do
    :ok = kill_and_await!(pids)
    assert_receive %ThreadEvent{kind: :turn_finished}, 60_000

    Prima.Test.Wait.wait_until(
      fn -> Aqua.Loop.holder(Instances.a(), pids.turn) == nil end,
      5_000,
      "the loop that took the turn over to let it go"
    )

    restart_runner_supervisor!()
    pids.call
  end

  # The member `name` edited as its card on the Aqua page edits it.
  defp member!(ctx, name, edit) do
    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, Map.merge(edit, %{"action" => "update", "name" => name}))

    {:ok, _} = Compendium.AgentIndex.sync(ctx)
    :ok
  end

  # The runner killed, its loop and the held call going with it; its
  # supervisor restarts it, and the restart takes the turn over.
  defp kill_and_await!(%{runner: runner} = pids) do
    refs = for {_name, pid} <- pids, is_pid(pid), into: %{}, do: {Process.monitor(pid), pid}
    # The workers' server kills the loop's tree once the runner has gone,
    # after the connection is back: the loop sits in its held model call then.
    Cyfr.Test.Sandbox.kill_between_queries(runner)
    for {ref, _pid} <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 5_000)
    _ = :sys.get_state(Aqua.RunnerSupervisor)
    :ok
  end

  # Aqua's request: its brain and model are its member's, its prompt its
  # file's then CYFR's part for that brain, and the job is the message,
  # never the prompt.
  test "Aqua runs on its member's brain and model, its own prompt then CYFR's part, the job apart",
       %{ctx: ctx, room: room, holder: holder} do
    script!([reply("Hello.")])
    turn = accept!(ctx, room, "say hello to the fern")
    assert :completed = run(ctx, turn)

    assert [chat] = chats(ctx, "aqua")
    params = request_of(chat)
    assert chats(ctx, holder) == []
    assert params["model"] == "claude-sonnet-5-5"

    [opening, context] = String.split(params["system"], @context, parts: 2)

    # As the model is handed it: the rule's stand-in made the room's mark.
    assert opening ==
             seat_prompt() <>
               "\n\n---\n\n" <>
               Aqua.Reader.deliver(
                 Instances.a(),
                 Aqua.Prompt.briefing(Instances.a(), false, false, false, true),
                 Aqua.Reader.mark(Instances.a(), room.id)
               ) <>
               "\n\n---\n\n## Choices as buttons\n\nWhen you ask the person to decide, you " <>
               "may offer the choices as buttons: end that reply with a block and nothing after " <>
               "it: a line of three backticks, `choices`, a space and this turn's id; the " <>
               "question on one line, at most 200 characters; each choice on a line of its own " <>
               "after `- `, one to eight, each different and at most 100 characters; optionally " <>
               "a line `file: ` and the path of a file in Files the person should open first; " <>
               "and a line of three backticks. Neither the question nor a choice holds « or »."

    refute opening =~ "## Crew member"
    refute params["system"] =~ "folder"
    refute params["system"] =~ "say hello to the fern"
    assert context =~ "\n\n---\n\n## Scrolls\n\n"

    assert [%{"role" => "user", "content" => content}] = params["messages"]
    assert Jason.encode!(content) =~ "say hello to the fern"

    {:ok, pinned} = Tape.turn(ctx, turn.id)
    assert %{agent: "aqua"} = pinned
    assert String.starts_with?(pinned.brain_ref, @model <> ":")
  end

  # The athanor's rules file rides a model brain's system prompt: the
  # shipped default on the first turn, the person's edit on the next.
  test "a model brain receives the athanor's rules, and an edit reaches the next turn",
       %{ctx: ctx, room: room} do
    shipped =
      Path.expand("../../../../seed/aqua/rules.md", __DIR__) |> File.read!() |> String.trim()

    script!([reply("One."), reply("Two.")])
    first = accept!(ctx, room, "first")
    assert :completed = run(ctx, first)

    {:ok, _} = Arca.Files.write(actor(ctx), "aqua/rules.md", "Answer in French.\n")
    second = accept!(ctx, room, "second")
    assert :completed = run(ctx, second)

    assert [one, two] = Enum.map(chats(ctx, "aqua"), &request_of/1)
    assert one["system"] =~ "\n\n---\n\n## Rules\n\n"
    assert one["system"] =~ shipped
    assert two["system"] =~ "`aqua/rules.md`:\n\nAnswer in French.\n\n---\n\n"
    refute two["system"] =~ shipped
  end

  # The member Aqua runs on is a worker too, under its own name, in its
  # own thread: a crew member's opening and CYFR's part, never Aqua's
  # prompt, and its own turn asks nobody.
  test "the member Aqua runs on works a job as itself, briefed as a member, and asks nobody",
       %{ctx: ctx, room: room, holder: holder} do
    script!([
      reply("Done."),
      %{
        "content" => [
          %{
            "type" => "tool_call",
            "id" => "c1",
            "name" => "crew",
            "arguments" => %{"action" => "ask", "member" => "explorer", "task" => "help"}
          }
        ],
        "stop_reason" => "tool_call",
        "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
      },
      reply("Nobody else.")
    ])

    {:ok, child} = Threads.crew_thread(actor(ctx), room.id, holder)

    turn = accept!(ctx, child, "tidy the notes", holder)
    assert :completed = run(ctx, turn)

    assert [chat] = chats(ctx, holder)
    %{"system" => system} = request_of(chat)
    assert chats(ctx, "aqua") == []
    [opening, _context] = String.split(system, @context, parts: 2)

    assert opening ==
             Aqua.Reader.deliver(
               Instances.a(),
               Aqua.Prompt.crew_briefing(Instances.a(), false, false, false, true),
               Aqua.Reader.mark(Instances.a(), child.id)
             )

    refute system =~ seat_prompt()

    # Its own turn's crew.ask of a member that is ready reaches the
    # admission rule, which only Aqua's turn in a daily or workspace thread
    # passes: refused, nothing written.
    Sanctum.Test.ConsentFixtures.bind_key!(ctx, @openrouter, %{"OPENROUTER_API_KEY" => "g-test"})
    assert :ok = Aqua.Crew.ready(ctx, "explorer")
    asking = accept!(ctx, child, "get explorer to help", holder)
    assert :completed = run(ctx, asking)
    {:ok, steps} = Tape.steps(ctx, elem(Tape.turn(ctx, asking.id), 1))

    assert [%{outcome: outcome, error: error}] =
             Enum.filter(steps, &(&1.tool == "crew" and &1.action == "ask"))

    refute outcome == "ok"
    assert is_binary(error)
    assert List.last(answers(ctx, child, asking.id)) == "Nobody else."

    for thread <- [room, child],
        do: assert(Threads.pending_requests(actor(ctx), thread_id: thread.id) == [])
  end

  # A brain picked for the member Aqua runs on asks nothing: Aqua's grant
  # names no brain, so Aqua's turn and a job of the member's own run on the
  # new brain at once, each model call under that brain's own grant and
  # key.
  test "the member Aqua runs on, its brain moved, runs Aqua's turn and a job of its own on the " <>
         "new brain at once, with that brain's key",
       %{ctx: ctx, room: room, holder: holder} do
    start_supervised!(
      {ScriptedWorker, ref: [@model, @openrouter], script: [reply("Aqua."), reply("The member.")]}
    )

    {:ok, %{revision: revision}} = grant_head(ctx)

    key =
      Sanctum.Test.ConsentFixtures.bind_key!(ctx, @openrouter, %{"OPENROUTER_API_KEY" => "g-test"})

    :ok = member!(ctx, holder, %{"brain_ref" => @openrouter, "model" => "gemini-pro-latest"})

    aqua = accept!(ctx, room, "hello")
    assert :completed = run(ctx, aqua)
    {:ok, child} = Threads.crew_thread(actor(ctx), room.id, holder)
    done = accept!(ctx, child, "tidy the notes", holder)
    assert :completed = run(ctx, done)

    for name <- ["aqua", holder] do
      assert [%{authority: authority} = chat] = chats(ctx, name)
      assert %{"model" => "gemini-pro-latest"} = request_of(chat)
      assert authority.chain == [@openrouter, @openrouter]
      assert authority.resources.vault.entry_id == key.id
    end

    # Nothing was granted along the way: the grant is the one the fill made.
    assert {:ok, %{revision: ^revision}} = grant_head(ctx)
  end

  # A turn pins Aqua's file, which names its member: rebuilt as recovery
  # rebuilds it, it runs on the member it started on. Choosing another asks
  # nothing and changes no grant: the next turn runs on the new member's
  # brain under the same grant.
  # The crew's grant is Aqua's whatever brain its member runs on: Aqua on a
  # member whose brain is a program that stands reads the grant's stale
  # state, as Aqua on a reagent brain does, and its refused turn says so and
  # asks for the grant.
  test "Aqua on a program brain reads the crew's stale grant, and its refused turn asks for it",
       %{ctx: ctx, room: room} do
    {:ok, _row} =
      Arca.McpServerStorage.insert(actor(ctx), %{
        cap: 0,
        name: "claude",
        transport: "program",
        mark: "driven",
        url: nil,
        home: "kept",
        config_json: Jason.encode!(%{"command" => "cyfr-claude-code claude", "env" => %{}})
      })

    :ok = aqua!(ctx, %{"member" => "claude-code"})
    agents = [%{"name" => "aqua", "program" => "claude"}]
    assert %{"aqua" => {:ready, "claude"}} = Aqua.Models.model_status(ctx, agents)

    # A tool Aqua gains moves the grant's shape: stale until granted again.
    :ok = aqua!(ctx, %{"tools_add" => [ungranted_action(ctx)]})
    assert %{"aqua" => {:consent_stale, "claude"}} = Aqua.Models.model_status(ctx, agents)

    turn = accept!(ctx, room, "hello?")
    assert {:failed, {:agent_changed, "Aqua", :message}} = run(ctx, turn)
    assert {:ok, %{status: "failed", root_execution_id: nil}} = Tape.turn(ctx, turn.id)
    room_id = room.id

    assert_receive %ThreadEvent{
                     thread_id: ^room_id,
                     kind: :consent_required,
                     data: %{ref: @soul}
                   },
                   5_000
  end

  # A grant there is none of (here, the person revoked it) is Aqua's own
  # state whatever brain its member runs on, the brain's own grant
  # standing: never the brain's to connect and never ready. A member on
  # that brain reads its brain alone.
  test "Aqua without its grant reads that state on a program brain and on a reagent brain",
       %{ctx: ctx, holder: holder} do
    {:ok, _row} =
      Arca.McpServerStorage.insert(actor(ctx), %{
        cap: 0,
        name: "claude",
        transport: "program",
        mark: "driven",
        url: nil,
        home: "kept",
        config_json: Jason.encode!(%{"command" => "cyfr-claude-code claude", "env" => %{}})
      })

    on_program = [%{"name" => "aqua", "program" => "claude"}]
    on_reagent = [%{"name" => "aqua", "brain_ref" => @model}]
    member = [%{"name" => holder, "brain_ref" => @model}]
    assert %{"aqua" => {:ready, "claude"}} = Aqua.Models.model_status(ctx, on_program)
    assert %{"aqua" => {:ready, _}} = Aqua.Models.model_status(ctx, on_reagent)

    {:ok, %{revoked: [_ | _]}} = Sanctum.Consent.revoke_source(ctx, @soul)

    assert %{"aqua" => {:consent_absent, "claude"}} = Aqua.Models.model_status(ctx, on_program)
    assert %{"aqua" => {:consent_absent, resolved}} = Aqua.Models.model_status(ctx, on_reagent)
    assert String.starts_with?(resolved, @model <> ":")
    assert %{^holder => {:ready, _}} = Aqua.Models.model_status(ctx, member)
  end

  # A catalog action Aqua's list does not reach, of a tool no bundled
  # reagent serves, so granting it adds no dependency.
  defp ungranted_action(ctx) do
    {:ok, soul} = Compendium.AquaAgent.get(ctx, "aqua")
    held = Sanctum.Consent.ShapeDerivation.expand_tools(soul.tools)

    Enum.find(Sanctum.Catalog.tool_actions(), fn key ->
      [tool, _action] = String.split(key, ".", parts: 2)

      key not in held and key not in Prima.Manifest.Caps.agent_only_tools() and
        Sanctum.VirtualTools.reagent_for(tool) == nil
    end)
  end

  test "a member chosen during a turn does not retarget it; the next turn runs on the new one, asking nothing",
       %{ctx: ctx, room: room, holder: holder} do
    start_supervised!(
      {ScriptedWorker, ref: [@model, @openrouter], script: [reply("First."), reply("Third.")]}
    )

    first = accept!(ctx, room, "first")
    assert :completed = run(ctx, first)
    {:ok, pinned} = Tape.turn(ctx, first.id)
    {:ok, authority} = Opus.authority_for(ctx, :default, @soul)

    :ok = aqua!(ctx, %{"member" => "explorer"})

    {:ok, spec} = Aqua.Loop.Turn.build(ctx, pinned, authority: authority, excerpt?: false)
    assert %{state: :held, name: ^holder} = spec.agent["holder"]
    assert String.starts_with?(spec.brain_ref, @model <> ":")
    assert spec.model == "claude-sonnet-5-5"

    # The next turn is the new member's: its brain and model.
    {:ok, next} = Compendium.agent_snapshot(ctx, "aqua")

    assert %{
             member: "explorer",
             brain_ref: @openrouter,
             model: "gemini-pro-latest",
             holder: %{name: "explorer", state: :held}
           } = next.agent

    # Choosing changed no grant: the next turn, its brain connected, runs
    # on the new member's brain and model under the same grant.
    assert {:ok, again} = Opus.authority_for(ctx, :default, @soul)
    assert again.consent_id == authority.consent_id
    Sanctum.Test.ConsentFixtures.bind_key!(ctx, @openrouter, %{"OPENROUTER_API_KEY" => "g-test"})
    third = accept!(ctx, room, "third")
    assert :completed = run(ctx, third)

    assert ["claude-sonnet-5-5", "gemini-pro-latest"] =
             Enum.map(chats(ctx, "aqua"), &request_of(&1)["model"])

    assert {:ok, %{agent: "aqua", brain_ref: @openrouter <> ":" <> _}} = Tape.turn(ctx, third.id)
    assert answers(ctx, room, third.id) == ["Third."]
  end

  # A turn pins Aqua's file, which names its member; the member's file is
  # read as it stands, under the capability digest the turn pinned and the
  # consent its root was claimed under (`Compendium.AquaAgent.resolve/3`).
  # A loop holds what it built for its whole run; a rebuilt one, as a
  # takeover after its runner dies rebuilds it (`Aqua.Loop.run_nested/1`),
  # runs on the member the pin names or is refused, never on another
  # brain. Each turn's model call is held open while what Aqua runs on
  # changes.
  describe "a change while Aqua's turn is open" do
    test "a member chosen while the turn is open never retargets it: the loop finishes on the " <>
           "member it started on; taken over, it runs on that member or is refused",
         %{ctx: ctx, room: room, holder: holder} do
      script!([
        {:probe, self()},
        reply("On claude."),
        {:probe, self()},
        reply("Taken over."),
        {:probe, self()},
        reply("Taken over again.")
      ])

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "twin",
          "title" => "Twin",
          "brain_ref" => @model,
          "model" => "claude-opus-5-5"
        })

      # The loop holds what it built: another member chosen mid-call, it
      # finishes on its own.
      {live, pids} = open_turn!(ctx, room, "first")
      :ok = aqua!(ctx, %{"member" => "explorer"})
      finish!(pids)
      assert {:ok, %{status: "completed"}} = Tape.turn(ctx, live)
      assert answers(ctx, room, live) == ["On claude."]
      :ok = aqua!(ctx, %{"member" => holder})

      # A member on the same brain with another model, chosen mid-call:
      # taken over, the turn runs on the member its pin names, its model.
      {same, pids} = open_turn!(ctx, room, "second")
      :ok = aqua!(ctx, %{"member" => "twin"})
      dead = take_over!(pids)

      assert {:ok, %{status: "completed", recovery_attempts: 1}} = Tape.turn(ctx, same)

      assert answers(ctx, room, same) == ["Taken over."]
      :ok = aqua!(ctx, %{"member" => holder})

      # A member on another brain, chosen mid-call: the crew's grant does
      # not follow it, so taken over, the turn runs on the member its pin
      # names, and nothing reaches the other brain.
      {:ok, %{consent_id: grant}} = Opus.authority_for(ctx, :default, @soul)
      {other, pids} = open_turn!(ctx, room, "third")
      :ok = aqua!(ctx, %{"member" => "explorer"})
      gone = take_over!(pids)

      assert {:ok, %{status: "completed", recovery_attempts: 1}} = Tape.turn(ctx, other)
      assert answers(ctx, room, other) == ["Taken over again."]

      for call <- [dead, gone], do: send(call, :continue)

      # The first turn's call, the second's and the third's held and
      # taken-over ones: each on the member the pin names.
      assert List.duplicate("claude-sonnet-5-5", 5) ==
               Enum.map(chats(ctx, "aqua"), &request_of(&1)["model"])

      # The file names the new member, and the grant is the one it was.
      assert {:ok, %{agent: %{holder: %{name: "explorer", state: :held}}}} =
               Compendium.agent_snapshot(ctx, "aqua")

      assert {:ok, %{consent_id: ^grant}} = Opus.authority_for(ctx, :default, @soul)
    end

    test "a member whose brain or access moves while the turn is open never runs it on the " <>
           "new one: the loop finishes on what it started with; taken over, it is refused",
         %{ctx: ctx, room: room, holder: holder} do
      script!([{:probe, self()}, reply("On sonnet."), {:probe, self()}, {:probe, self()}])
      edit = &member!(ctx, holder, &1)

      # The loop holds what it built.
      {live, pids} = open_turn!(ctx, room, "first")
      edit.(%{"model" => "claude-opus-5-5"})
      finish!(pids)
      assert {:ok, %{status: "completed"}} = Tape.turn(ctx, live)
      assert answers(ctx, room, live) == ["On sonnet."]
      edit.(%{"model" => "claude-sonnet-5-5"})

      # Taken over after its model moved, which the grant does not hold
      # and the turn's capability digest does: refused as a turn that moved
      # on, and never run on the new model.
      {model, pids} = open_turn!(ctx, room, "second")
      edit.(%{"model" => "claude-opus-5-5"})
      dead = take_over!(pids)

      assert {:ok, %{status: "failed", error: @moved_on}} =
               Tape.turn(ctx, model)

      edit.(%{"model" => "claude-sonnet-5-5"})

      # Taken over after its access moved, an option the turn's capability
      # digest holds as it holds the model: refused as a turn that moved
      # on, and never run with the new access.
      {access, pids} = open_turn!(ctx, room, "third")
      edit.(%{"options_patch" => %{"access" => "another"}})
      gone = take_over!(pids)

      assert {:ok, %{status: "failed", error: @moved_on}} =
               Tape.turn(ctx, access)

      for call <- [dead, gone], do: send(call, :continue)
      assert answers(ctx, room, model) ++ answers(ctx, room, access) == []

      assert List.duplicate("claude-sonnet-5-5", 3) ==
               Enum.map(chats(ctx, "aqua"), &request_of(&1)["model"])
    end

    # A member's turn keeps the revision of the crew's grant it was claimed
    # under: the person granting Aqua's sheet again while it is open, a
    # rebuilt loop finds the grant moved and is refused, and nothing runs
    # under the newer grant.
    test "a member's job open while the crew's grant is granted again is refused once taken " <>
           "over, never run under the newer grant",
         %{ctx: ctx, room: room, holder: holder} do
      script!([{:probe, self()}])
      {:ok, child} = Threads.crew_thread(actor(ctx), room.id, holder)
      :ok = Aqua.Runner.subscribe(Instances.a(), child.id, ctx.athanor_id)
      job = handed!(ctx, room, child, holder, "tidy the notes")
      pids = running!(child)

      assert {:ok, %{agent: ^holder, consent_id: claimed, brain_consent_id: brain}} =
               Tape.turn(ctx, job)

      consent!(ctx, @soul, [])
      assert {:ok, %{consent_id: newer}} = Opus.authority_for(ctx, :default, @soul)
      refute newer == claimed

      dead = take_over!(pids)
      send(dead, :continue)
      assert {:ok, %{status: "failed", error: @member_regranted}} = Tape.turn(ctx, job)
      assert answered_by(ctx, child, job, holder) == []
      assert [%{authority: %{consent_id: ^brain}}] = chats(ctx, holder)
    end

    # A member's turn keeps the brain's own grant it pinned at its start,
    # beside Aqua's: the brain's key bound again while the job is open, a
    # rebuilt loop finds that grant moved and is refused, and nothing runs
    # under the newer one.
    test "a member's job open while its brain's own grant is given again is refused once " <>
           "taken over, never run under the newer grant",
         %{ctx: ctx, room: room, holder: holder} do
      script!([{:probe, self()}])
      {:ok, child} = Threads.crew_thread(actor(ctx), room.id, holder)
      :ok = Aqua.Runner.subscribe(Instances.a(), child.id, ctx.athanor_id)
      job = handed!(ctx, room, child, holder, "tidy the notes")
      pids = running!(child)

      assert {:ok, %{agent: ^holder, brain_profile_id: brain, brain_consent_id: pinned}} =
               Tape.turn(ctx, job)

      Sanctum.Test.ConsentFixtures.bind_key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-newer"})

      assert {:ok, %{profile_id: ^brain, consent_id: newer}} =
               Opus.authority_for(ctx, :default, @model)

      refute newer == pinned

      dead = take_over!(pids)
      send(dead, :continue)
      assert {:ok, %{status: "failed", error: @member_regranted}} = Tape.turn(ctx, job)
      assert answered_by(ctx, child, job, holder) == []
      assert [%{authority: %{profile_id: ^brain, consent_id: ^pinned}}] = chats(ctx, holder)
    end

    # The brain's own grant is on the turn's row before anything runs under
    # it, its description included: the runner dying while the brain is
    # described, after its key was bound again, the recovered turn finds
    # the grant it pinned moved and is refused, and is never answered under
    # the newer one.
    test "a turn whose runner dies while its brain is described, its key bound again " <>
           "meanwhile, is refused once taken over, never answered under the newer grant",
         %{ctx: ctx, room: room} do
      start_supervised!(
        {ScriptedWorker,
         ref: @model, describe: {:hold, self()}, script: [reply("Under the newer grant.")]}
      )

      {:ok, %{profile_id: brain, consent_id: before}} = Opus.authority_for(ctx, :default, @model)
      {turn, pids} = open_turn!(ctx, room, "first")
      Sanctum.Test.ConsentFixtures.bind_key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-newer"})

      assert {:ok, %{profile_id: ^brain, consent_id: newer}} =
               Opus.authority_for(ctx, :default, @model)

      refute newer == before

      held = take_over!(pids)
      send(held, :continue)
      assert {:ok, %{status: "failed", error: @aqua_regranted}} = Tape.turn(ctx, turn)
      assert system_lines(ctx, room) == [@aqua_regranted]
      assert answers(ctx, room, turn) == []
      assert chats(ctx, "aqua") == []

      assert {:ok, %{brain_profile_id: ^brain, brain_consent_id: ^before}} =
               Tape.turn(ctx, turn)
    end

    # The same, the brain's grant taken back instead of its key bound
    # again: the pinned grant no longer loads, and the recovered turn ends
    # saying its grant changed, never as a key to enter.
    test "a turn whose runner dies while its brain is described, its grant taken back " <>
           "meanwhile, ends saying its grant changed once taken over",
         %{ctx: ctx, room: room} do
      start_supervised!(
        {ScriptedWorker,
         ref: @model, describe: {:hold, self()}, script: [reply("Under no grant.")]}
      )

      {:ok, %{profile_id: brain}} = Opus.authority_for(ctx, :default, @model)
      {turn, pids} = open_turn!(ctx, room, "first")

      assert {:ok, %{status: "revoked"}} =
               Sanctum.Providers.Profile.handle(ctx, %{
                 "action" => "revoke",
                 "profile_id" => brain
               })

      held = take_over!(pids)
      send(held, :continue)
      assert {:ok, %{status: "failed", error: @aqua_regranted}} = Tape.turn(ctx, turn)
      assert system_lines(ctx, room) == [@aqua_regranted]
      assert answers(ctx, room, turn) == []
      assert chats(ctx, "aqua") == []
    end

    # The span from the turn's start to its first model call, with the
    # brain's description already cached so nothing is described: the
    # runner dying there, after the brain's key was bound again, the
    # recovered turn finds the grant its start pinned moved and is
    # refused, never answered under the newer one.
    test "a turn whose runner dies after its start, its brain's description cached and its " <>
           "key bound again meanwhile, is refused once taken over",
         %{ctx: ctx, room: room} do
      script!([reply("Warm."), reply("Under the newer grant.")])

      {:ok, %{turn_id: warm}} = Aqua.Runner.send_message(ctx, room.id, "@aqua warm up")
      assert_receive %ThreadEvent{kind: :turn_finished}, 60_000
      assert {:ok, %{status: "completed"}} = Tape.turn(ctx, warm)
      asked = chats(ctx, "aqua")

      {:ok, %{profile_id: brain, consent_id: before}} = Opus.authority_for(ctx, :default, @model)
      hold_at_pinned_agent_read!()
      {turn, pids} = open_turn!(ctx, room, "first")
      assert {:ok, %{status: "running"}} = Tape.turn(ctx, turn)
      Sanctum.Test.ConsentFixtures.bind_key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-newer"})
      refute match?({:ok, %{consent_id: ^before}}, Opus.authority_for(ctx, :default, @model))

      _ = take_over!(pids)
      assert {:ok, %{status: "failed", error: @aqua_regranted}} = Tape.turn(ctx, turn)
      assert answers(ctx, room, turn) == []
      assert chats(ctx, "aqua") == asked

      assert {:ok, %{brain_profile_id: ^brain, brain_consent_id: ^before}} =
               Tape.turn(ctx, turn)
    end

    # A model call refused because the brain's grant the turn pinned moved
    # since, its key bound again or the grant taken back while the turn
    # waited on its model, ends the turn saying its grant changed, in the
    # thread and as its error: never as a key to enter.
    test "a turn whose brain's key is bound again, or whose brain's grant is taken back, while " <>
           "it waits on its model ends saying its grant changed at its next model call",
         %{ctx: ctx, room: room} do
      script!([])

      {:ok, %{profile_id: brain}} = Opus.authority_for(ctx, :default, @model)

      moves = [
        fn ->
          Sanctum.Test.ConsentFixtures.bind_key!(ctx, @model, %{
            "OPENAI_API_KEY" => "sk-newer"
          })
        end,
        fn ->
          assert {:ok, %{status: "revoked"}} =
                   Sanctum.Providers.Profile.handle(ctx, %{
                     "action" => "revoke",
                     "profile_id" => brain
                   })
        end
      ]

      for {move, n} <- Enum.with_index(moves, 1) do
        :ok =
          ScriptedWorker.script([
            {:hold, self()},
            tool_calls([{"e#{n}", "thread", %{"action" => "events", "thread" => room.id}}]),
            reply("Under a grant that moved.")
          ])

        {turn, pids} = open_turn!(ctx, room, "turn #{n}")
        assert {:ok, %{brain_profile_id: ^brain, brain_consent_id: pinned}} = Tape.turn(ctx, turn)
        move.()
        refute match?({:ok, %{consent_id: ^pinned}}, Opus.authority_for(ctx, :default, @model))

        finish!(pids)
        assert {:ok, %{status: "failed", error: @aqua_regranted}} = Tape.turn(ctx, turn)
        assert system_lines(ctx, room) == List.duplicate(@aqua_regranted, n)
        refute "Under a grant that moved." in answers(ctx, room, turn)
      end

      assert [_first, _second] = chats(ctx, "aqua")
    end
  end

  # A post that names its own model, the member Aqua runs on naming none:
  # the turn's start decides the brain from the model the build will use,
  # pins that brain's grant in its starting write, and the turn answers,
  # its attachment sent.
  test "a post naming its own model, the member naming none, starts with its brain's grant " <>
         "pinned and answers with its attachment",
       %{ctx: ctx, room: room, holder: holder} do
    script!([reply("A square.")])
    :ok = member!(ctx, holder, %{"model" => nil})
    {:ok, %{profile_id: brain, consent_id: granted}} = Opus.authority_for(ctx, :default, @model)
    message_id = Prima.UUID7.generate_id("msg")
    png = %{"filename" => "square.png", "media_type" => "image/png", "bytes" => "PNGBYTES"}
    {:ok, refs} = Aqua.Attachments.store(ctx, room.id, message_id, [png])

    {:ok, %{turn_id: turn}} =
      Aqua.Runner.send_message(ctx, room.id, "@aqua what is this?",
        id: message_id,
        attachments: refs,
        model: "claude-sonnet-5-5"
      )

    assert_receive %ThreadEvent{kind: :turn_finished}, 60_000

    assert {:ok, %{status: "completed", brain_profile_id: ^brain, brain_consent_id: ^granted}} =
             Tape.turn(ctx, turn)

    assert answers(ctx, room, turn) == ["A square."]

    assert [chat] = chats(ctx, "aqua")
    assert %{"model" => "claude-sonnet-5-5"} = params = request_of(chat)
    assert params |> inspect() |> String.contains?("image/png")
  end

  # The start decides the brain once: the brain's entry unread
  # at the start and read again by the time the turn would build, the post
  # is refused at its start with the brain's sentence, as its line and its
  # error, and never completes with nothing said. The listing is unread
  # while its unit's edit is pending: query hooks in the turn's process
  # begin the edit at its first read of a message after it records the
  # agent's revision, its root claimed and its release checked, just
  # before its brain is resolved, and end it at the starting write, before
  # any later read of the listing.
  test "a post whose brain's catalogue entry cannot be read at its start is refused there " <>
         "with a line, never completed empty when a later read finds it",
       %{ctx: ctx, room: room} do
    script!([reply("Answered without a pin.")])
    {:ok, release} = Aqua.Models.release(ctx, @model)

    {:ok, %{namespace: namespace, name: name, version: version}} =
      Prima.EntryRef.parse(release)

    unit = "#{namespace}/r/#{name}/#{version}"
    actor = actor(ctx)
    test = self()
    hide = "seat-test-hide-#{System.unique_integer([:positive])}"
    show = "seat-test-show-#{System.unique_integer([:positive])}"
    on_exit(fn -> Enum.each([hide, show], &:telemetry.detach/1) end)

    finish = fn pending ->
      {:ok, _generation} =
        Arca.StorageProjectionChanges.finish_edit(actor, "entries", unit, pending)
    end

    :ok =
      :telemetry.attach(
        hide,
        [:arca, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          cond do
            query =~ ~s(INSERT INTO "agent_revisions") ->
              Process.put(hide, :armed)

            Process.get(hide) == :armed and query =~ ~s(FROM "messages") ->
              :telemetry.detach(hide)
              {:ok, pending} = Arca.StorageProjectionChanges.begin_edit(actor, "entries", unit)
              Process.put(hide, pending)
              send(test, {:hidden, pending})

            true ->
              :ok
          end
        end,
        nil
      )

    :ok =
      :telemetry.attach(
        show,
        [:arca, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if is_integer(Process.get(hide)) and query =~ ~s(UPDATE "turns") and
               query =~ ~s("window_upto_seq") do
            :telemetry.detach(show)
            send(test, {:shown, finish.(Process.delete(hide))})
          end
        end,
        nil
      )

    {:ok, %{turn_id: turn}} = Aqua.Runner.send_message(ctx, room.id, "@aqua anyone there?")
    assert_receive %ThreadEvent{kind: :turn_finished}, 60_000
    assert_received {:hidden, pending}

    receive do
      {:shown, _finished} -> :ok
    after
      0 -> finish.(pending)
    end

    assert [line] = system_lines(ctx, room)
    assert line =~ "brain cannot be read right now — retry shortly"
    assert {:ok, %{status: "failed", error: ^line, brain_profile_id: nil}} = Tape.turn(ctx, turn)
    assert answers(ctx, room, turn) == []
    assert chats(ctx, "aqua") == []
  end

  # A brain's own grant is its profile labelled "default", the one its
  # setup's key entry writes: a second profile the person keeps on the
  # brain, under another label, leaves Aqua answering under that one.
  test "Aqua answers under its brain's profile labelled default while the person keeps " <>
         "another profile on the brain",
       %{ctx: ctx, room: room} do
    script!([reply("Under default.")])
    {:ok, %{profile_id: default, consent_id: granted}} = Opus.authority_for(ctx, :default, @model)

    Sanctum.Test.ConsentFixtures.bind_key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-work"},
      label: "work"
    )

    {:ok, profiles} = Arca.ConsentStorage.profiles(actor(ctx), @model)
    assert profiles |> Enum.map(& &1.label) |> Enum.sort() == ["default", "work"]

    {:ok, %{turn_id: turn}} = Aqua.Runner.send_message(ctx, room.id, "@aqua hello")
    assert_receive %ThreadEvent{kind: :turn_finished}, 60_000
    assert {:ok, %{status: "completed", brain_profile_id: ^default}} = Tape.turn(ctx, turn)
    assert answers(ctx, room, turn) == ["Under default."]

    assert [%{authority: %{profile_id: ^default, consent_id: ^granted}}] =
             chats(ctx, "aqua")
  end

  # Each way the member can fail to stand, said as the turn refuses it
  # and as Aqua's card says it (`aqua.get`'s `member_refusal`), one
  # sentence (`Prima.Refusal`).
  test "a member that is unnamed, misnamed, gone, disabled or refused refuses Aqua's turn with its card's sentence",
       %{ctx: ctx, room: room, holder: holder} do
    script!([])
    file = Compendium.AquaPath.crew_file(holder)
    {:ok, bytes} = Arca.get(actor(ctx), file)

    cases = [
      {fn -> aqua!(ctx, %{"member" => nil}) end, {:aqua_runs_on, :none, nil}},
      {fn -> aqua!(ctx, %{"member" => "ghost"}) end, {:aqua_runs_on, :missing, "ghost"}},
      {fn ->
         aqua!(ctx, %{"member" => holder})

         {:ok, _} =
           Cyfr.Test.AquaTool.call(ctx, %{
             "action" => "update",
             "name" => holder,
             "disabled" => true
           })

         {:ok, _} = Compendium.AgentIndex.sync(ctx)
       end, {:aqua_runs_on, :disabled, holder}},
      {fn ->
         :ok = Arca.put(actor(ctx), file, bytes <> "\nYou are Claude.\n")
         {:ok, _} = Compendium.AgentIndex.sync(ctx)
       end, {:aqua_runs_on, :refused, holder}},
      # Written by hand in Files, a name no crew member can have: the
      # tool refuses to write one, so only the file can name it.
      {fn ->
         soul_file = Compendium.AquaPath.soul_file()
         {:ok, soul} = Arca.get(actor(ctx), soul_file)
         named = String.replace(soul, "\nmember: #{holder}\n", "\nmember: Claude Code\n")
         refute named == soul
         :ok = Arca.put(actor(ctx), soul_file, named)
         {:ok, _} = Compendium.AgentIndex.sync(ctx)
       end, {:aqua_runs_on, :invalid, "Claude Code"}}
    ]

    for {make, reason} <- cases do
      make.()
      sentence = Prima.Refusal.message(reason)

      assert {:ok, %{"member_refusal" => ^sentence}} =
               Cyfr.Test.AquaTool.call(ctx, %{"action" => "get", "name" => "aqua"})

      {:ok, thread} = Arca.Test.Days.thread(actor(ctx))
      turn = accept!(ctx, thread, "are you there?")
      assert {:failed, _} = run(ctx, turn)
      assert {:ok, %{status: "failed", error: ^sentence}} = Tape.turn(ctx, turn.id)
      assert system_lines(ctx, thread) == [sentence]
    end

    assert chats(ctx, "aqua") == []
    _ = room
  end

  # A turn whose consent already stands on Aqua with no member runs as
  # far as its pinned file, which refuses it with the same sentence.
  test "Aqua consented with no member refuses its turn with the sentence, never a missing model",
       %{ctx: ctx, room: room} do
    script!([])
    :ok = aqua!(ctx, %{"member" => nil})
    consent!(ctx, @soul, [])

    turn = accept!(ctx, room, "hello?")
    assert {:failed, {:aqua_runs_on, :none, nil}} = run(ctx, turn)
    sentence = Prima.Refusal.message({:aqua_runs_on, :none, nil})

    assert sentence ==
             "Aqua isn't set up yet — on your Aqua page, connect a brain, make a crew member " <>
               "and choose the one Aqua runs on"

    assert {:ok, %{status: "failed", error: ^sentence}} = Tape.turn(ctx, turn.id)
    assert system_lines(ctx, room) == [sentence]
  end

  # A member whose brain is a program not installed here refuses Aqua's
  # turn in the sentence Aqua's card says, naming the member, whose own
  # card installs it.
  test "Aqua on a member whose program is not installed refuses with that member's sentence",
       %{ctx: ctx, room: room} do
    script!([])
    :ok = aqua!(ctx, %{"member" => "claude-code"})
    consent!(ctx, @soul, [])

    turn = accept!(ctx, room, "hello?")
    reason = {:crew_unready, "Claude Code", :program_missing}
    assert {:failed, ^reason} = run(ctx, turn)
    sentence = Prima.Refusal.message(reason)
    assert {:ok, %{status: "failed", error: ^sentence}} = Tape.turn(ctx, turn.id)
    assert system_lines(ctx, room) == [sentence]
    assert chats(ctx, "aqua") == []
  end

  # No old key is read: Aqua's file naming a brain of its own refuses
  # Aqua, on the page and as the thread's line.
  test "Aqua's file with a brain of its own is refused with the sentence that says what to delete",
       %{ctx: ctx, room: room} do
    script!([])
    file = Compendium.AquaPath.soul_file()
    {:ok, bytes} = Arca.get(actor(ctx), file)
    "---\n" <> rest = bytes

    :ok =
      Arca.put(
        actor(ctx),
        file,
        "---\nbrain_ref: #{@model}\nmodel: claude-sonnet-5-5\n" <> rest
      )

    {:ok, _} = Compendium.AgentIndex.sync(ctx)

    sentence = Prima.AgentRef.seat_has_brain()

    assert {:error, {:conflict, ^sentence}} =
             Compendium.Providers.Aqua.handle(ctx, %{"action" => "list", "detail" => true})

    turn = accept!(ctx, room, "hello?")
    assert {:failed, :seat_has_brain} = run(ctx, turn)
    assert system_lines(ctx, room) == [sentence]
    assert chats(ctx, "aqua") == []
  end

  # The door names the member Aqua runs on and gives it no brain of its own.
  test "the aqua tool sets Aqua's member and refuses it a brain; a crew member names no member",
       %{ctx: ctx, holder: holder} do
    for {key, value} <- [
          {"brain_ref", @model},
          {"program", "claude"},
          {"model", "opus"},
          {"options", %{"effort" => "high"}},
          {"options_patch", %{"effort" => "high"}}
        ] do
      assert {:error, {:invalid_argument, said}} =
               Compendium.Providers.Aqua.handle(ctx, %{
                 "action" => "update",
                 "name" => "aqua",
                 key => value
               })

      assert said =~ "Aqua has no brain of its own", key
    end

    assert {:error, {:invalid_argument, _}} =
             Compendium.Providers.Aqua.handle(ctx, %{
               "action" => "update",
               "name" => holder,
               "member" => "explorer"
             })

    assert {:error, {:invalid_argument, _}} =
             Compendium.Providers.Aqua.handle(ctx, %{
               "action" => "update",
               "name" => "aqua",
               "member" => "aqua"
             })

    :ok = aqua!(ctx, %{"member" => "explorer"})

    assert {:ok, %{"member" => "explorer", "brain_ref" => @openrouter} = got} =
             Cyfr.Test.AquaTool.call(ctx, %{"action" => "get", "name" => "aqua"})

    refute Map.has_key?(got, "member_refusal")

    {:ok, aqua} = Arca.get(actor(ctx), Compendium.AquaPath.soul_file())
    assert aqua =~ "\nmember: explorer\n"
    refute aqua =~ "brain_ref"
  end
end
