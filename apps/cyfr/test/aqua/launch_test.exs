# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.LaunchTest do
  @moduledoc """
  A launch is an `execution.run` of a reagent that a member offered it
  runs at once. Decided on the call its step's row records, it runs once
  as the turn's person, under the origin the turn's row stores — a
  programmatic turn's launch stays programmatic, and no turn is written
  without an origin — on its reagent's own manifest, seeded with the
  turn's read threads as its row holds them when the launch is
  dispatched. A launch naming one of the person's entries
  (`connection`) attaches that entry where the person's answer allows
  it. Nothing is checked of where the turn's material came from: egress
  refuses no send for what the run read, and a thread the turn read
  since the decision is one more read thread the root is seeded with.

  A launch runs while its turn runs on, nothing of the turn paused around
  it, and its root is no run of the turn's: the turn's end leaves it to
  its own end.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  import Ecto.Query, only: [from: 2]

  alias Aqua.{Launch, Tape}

  @soul "agent:local.aqua"
  # The function a test reagent of the person's own is launched with: the
  # suite's guest's (`Cyfr.Test.Guests`).
  @function "api#run"
  # The runner's test reagent's function that makes the calls its `ops`
  # name one after another (`tests/wasm/probe/wit/probe.wit`).
  @probe_function "test:probe/api@0.1.0#in-turn"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "launch_#{System.unique_integer([:positive])}")
    keys = [:test_storage]
    prev = Map.new(keys, &{&1, Application.get_env(:arca, &1)})
    Application.put_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)

      for {key, value} <- prev do
        if value,
          do: Application.put_env(:arca, key, value),
          else: Application.delete_env(:arca, key)
      end
    end)

    Cyfr.Test.SeedBundle.lay!(~w(openai files http))

    ctx = person!()
    Sanctum.TestContext.ready!(ctx.athanor_id)
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)

    {:ok, %{revision_digest: revision, capability_digest: capability}} =
      Aqua.Files.Index.snapshot(ctx, "aqua")

    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    pins = %{agent_revision_digest: revision, agent_capability_digest: capability}

    {:ok, ctx: ctx, thread: thread, pins: pins}
  end

  # The person of their own athanor, signed in through Prism: who sends the
  # turn and whom its launches run as.
  defp person! do
    n = System.unique_integer([:positive])

    {:ok, person} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|launcher#{n}",
        provider: "github",
        email: "launcher#{n}@example.com",
        verified: true,
        name: "Launcher"
      })

    %{
      Sanctum.TestContext.local(:prism)
      | user_id: person.id,
        athanor_id: Sanctum.Test.People.athanor!(person).id
    }
  end

  # A turn accepted from `sender`, whose context carries the origin its
  # admission path set, and started under its athanor's standing.
  defp started!(sender, thread, pins) do
    {:ok, %{turn: turn}} =
      Tape.accept(sender, thread.id, %{
        message: %{author: sender.user_id, sent_by: "person", content: "@aqua launch it"},
        turn: %{agent: "aqua", requested_by: sender.user_id}
      })

    {:ok, turn} =
      Tape.start_turn(
        sender,
        turn,
        Map.merge(pins, %{
          grant: Cyfr.Test.AttemptFixtures.grant(sender.athanor_id),
          recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
        })
      )

    turn
  end

  # A launch step for `args` as the loop records it: the one call of a
  # response, its row the one the dispatcher recalls the call from.
  defp launch_step!(ctx, turn, args, root_id \\ nil),
    do: recorded_step!(ctx, turn, "execution.run", args, root_id)

  # A launch step whose row records the call by `name`.
  defp recorded_step!(ctx, turn, name, args, root_id \\ nil) do
    {:ok, model_step} = Tape.record_model_intent(ctx, turn, %{})

    {:ok, %{asks: [%{step: step}]}} =
      Tape.commit_events(
        ctx,
        %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}},
        %{
          events: [
            {:ask,
             %{
               kind: "launch",
               tool: "execution",
               action: "run",
               child_execution_id: root_id,
               idempotency_key: "call:#{turn.id}:#{model_step.id}:c1",
               call: %{
                 kind: "tool_call",
                 content: name,
                 payload: %{
                   "tool_call_id" => "c1",
                   "name" => name,
                   "tool" => "execution",
                   "action" => "run",
                   "arguments" => args,
                   "kind" => "execute",
                   "step_id" => model_step.id
                 }
               }
             }}
          ],
          position: {:step, model_step.id}
        }
      )

    step
  end

  @offered %{"execution.run" => "offered"}

  # The loop's decision for a launch of `args` in a turn, among `offered`:
  # made on the call alone, reading nothing of the turn.
  defp decide(ctx, _turn, args, offered \\ @offered) do
    {:ok, call} = Aqua.Loop.Binding.resolve("execution.run", args)
    Aqua.Loop.Policy.decide(call, offered, ctx: ctx, title: "Aqua")
  end

  # The decision a launch of `args` runs on: its call, and nothing of what
  # the turn read.
  defp run_on(args), do: {:run, %{call: %{action: "run", args: args}}}

  # What the loop hands the dispatcher for a launch of `args` in `turn`.
  defp decided!(ctx, turn, args) do
    assert {:run, decided} = decide(ctx, turn, args)
    decided
  end

  defp read!(ctx, turn, threads),
    do: {:ok, _} = Tape.record_model_intent(ctx, turn, %{threads: threads})

  defp launched(ctx, app) do
    Arca.Repo.all(
      from(e in Arca.Schemas.Execution,
        where: e.athanor_id == ^ctx.athanor_id and like(e.reference, ^"#{app}%"),
        select: %{user_id: e.user_id, origin: e.origin, parent: e.parent_execution_id}
      )
    )
  end

  test "an interactive turn's launch keeps the turn's origin", %{
    ctx: ctx,
    thread: thread,
    pins: pins
  } do
    # A reagent of the person's own that roots on its own manifest:
    # whatever it answers, its root's row is written as the launch admitted
    # it.
    %{app: app, args: args} = quiet_app!(ctx)
    turn = started!(%{ctx | origin: :interactive}, thread, pins)
    step = launch_step!(ctx, turn, args)
    dispatched = Launch.run(ctx, step, decided!(ctx, turn, args))

    assert [%{user_id: user_id, origin: "interactive", parent: nil}] = launched(ctx, app),
           "launch answered #{inspect(dispatched)}"

    assert user_id == turn.requested_by
  end

  # A launch reads its run's answer by what `execution.run`'s entry
  # requires: handed the least answer the declaration allows, the launch
  # is the run done, its id and its result as answered.
  test "a launch answered its run's least answer is the run, by its id", %{
    ctx: ctx,
    thread: thread,
    pins: pins
  } do
    %{args: args} = quiet_app!(ctx)
    turn = started!(%{ctx | origin: :interactive}, thread, pins)
    step = launch_step!(ctx, turn, args)
    decided = decided!(ctx, turn, args)

    [tool] = Opus.Provider.tools()
    run = Enum.find(tool.operations, &(&1.action == "run"))
    least = Prima.Operation.example_answer(run, "run", :least)

    assert Cyfr.Test.LeastAnswers.serve(Opus.Provider, fn -> Launch.run(ctx, step, decided) end) ==
             {:ok, %{execution_id: least.execution_id, result: least}}
  end

  test "a context without an origin writes no turn", %{ctx: ctx, thread: thread} do
    assert {:error, :no_origin} =
             Tape.accept(%{ctx | origin: nil}, thread.id, %{
               message: %{author: ctx.user_id, sent_by: "person", content: "@aqua launch it"},
               turn: %{agent: "aqua", requested_by: ctx.user_id}
             })
  end

  # A turn's end ends the runs that name it (`executions.turn_id`); the
  # app's root is the person's own and names none.
  test "a launch runs while its turn runs on, and the turn's end leaves the app's run to its " <>
         "own end",
       %{ctx: ctx, thread: thread, pins: pins} do
    Cyfr.Test.Sandbox.stop_work_on_exit()
    workers = Application.get_env(:cyfr, :locus_runtime_workers)

    on_exit(fn ->
      if workers,
        do: Application.put_env(:cyfr, :locus_runtime_workers, workers),
        else: Application.delete_env(:cyfr, :locus_runtime_workers)

      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    %{app: app, args: args} = quiet_app!(ctx)

    start_supervised!(
      {Cyfr.Test.ScriptedWorker,
       ref: app, script: [{:hold, self()}, {:output, %{"answered" => true}}]}
    )

    turn = started!(%{ctx | origin: :interactive}, thread, pins)
    root_id = Prima.UUID7.execution_id()
    step = launch_step!(ctx, turn, args, root_id)
    decided = decided!(ctx, turn, args)
    {:ok, step} = Tape.mark_dispatched(ctx, turn, step)
    launching = Task.async(fn -> Launch.run(ctx, step, decided) end)

    # The app runs, and the turn runs on beside it.
    assert_receive {:scripted_probe, runner, ^root_id}, 30_000
    assert {:ok, %{status: "running"} = running} = Tape.turn(ctx, turn.id)
    assert %{status: "running"} = Arca.Repo.get(Arca.Schemas.Execution, root_id)

    # The turn ends while the app runs, as the person's stop ends it.
    assert {:ok, %{status: "cancelled"}} =
             Tape.finish(ctx, running, "cancelled", %{ended_by: :person})

    assert %{status: "running"} = Arca.Repo.get(Arca.Schemas.Execution, root_id)
    send(runner, :continue)

    assert {:ok, %{execution_id: ^root_id}} = Task.await(launching, 30_000)
    assert %{status: "completed"} = Arca.Repo.get(Arca.Schemas.Execution, root_id)
    assert Cyfr.Test.ScriptedWorker.kills() == []
  end

  # ---------------------------------------------------------------------------
  # A launch naming an entry
  # ---------------------------------------------------------------------------

  @probe Path.expand("../../../../tests/wasm/probe", __DIR__)
  @default_secret "sk-launch-default-0c1d"
  @named_secret "sk-launch-supabase2-7e9a"
  @rule %{"in" => "header", "name" => "x-api-key", "template" => "{value}"}

  defmodule Upstream do
    @moduledoc "The loopback upstream: every request is told to the test."
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, %{parent: parent}) do
      {:ok, body, conn} = read_body(conn)

      send(parent, {
        :upstream,
        %{method: conn.method, path: conn.request_path, headers: conn.req_headers, body: body}
      })

      send_resp(conn, 200, "hello from upstream")
    end
  end

  # The loopback upstream, started for this test: its port.
  defp upstream_port!(ctx) do
    Cyfr.Test.Sandbox.stop_work_on_exit()

    upstream =
      start_supervised!(
        {Bandit,
         plug: {Upstream, %{parent: self()}},
         scheme: :http,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(upstream)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    port
  end

  # The runner's test reagent (`tests/wasm/probe`), published from its
  # component and its WIT folder as a reagent of the person's own whose
  # need `api_key` is attached by the rule: a fetch op naming the need as
  # its connection is sent with the credential CYFR attaches.
  defp publish_probe!(ctx) do
    name = "launch-probe-#{System.unique_integer([:positive])}"

    egress = %{
      "domains" => ["127.0.0.1"],
      "methods" => ["GET"],
      "schemes" => ["http"],
      "private_ips" => ["127.0.0.1"]
    }

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "needs" => %{
        "api_key" => %{
          "type" => "api_key:upstream.test",
          "reason" => "to call the upstream with your key",
          "fields" => ["KEY"],
          "attach" => @rule,
          "hosts" => ["127.0.0.1"]
        }
      },
      "caps" => %{"egress" => egress}
    }

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        File.read!(Path.join(@probe, "probe.wasm")),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: probe_unit_files()
      )

    "r:local." <> name
  end

  # The probe's WIT folder as the unit files a registration takes.
  defp probe_unit_files do
    root = Path.join(@probe, "wit")

    for path <- Enum.sort(Path.wildcard(Path.join(root, "**/*.wit"))),
        do: {["wit" | Path.split(Path.relative_to(path, root))], File.read!(path)}
  end

  # A launch of `probe` whose one op is a GET of the upstream's `/hello`
  # on the connection `api_key`, attached with the entry its line uses.
  defp probe_args(probe, port) do
    fetch = %{
      "method" => "get",
      "url" => "http://127.0.0.1:#{port}/hello",
      "headers" => [["accept", "text/plain"]],
      "body" => "",
      "fill" => 0,
      "connection" => "api_key",
      "end" => true
    }

    %{
      "reference" => probe <> ":1.0.0",
      "function" => @probe_function,
      "args" => %{"ops" => [%{"fetch" => fetch}]}
    }
  end

  # An entry of the person's own named `name`, holding `secret`, for the
  # loopback upstream at `port`.
  defp attached_entry!(ctx, port, name, secret) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: name,
        kind: "api_key",
        provider_hint: "upstream.test",
        fields: %{"KEY" => secret},
        destination: %{
          "hosts" => ["127.0.0.1"],
          "scheme" => "http",
          "port" => port,
          "methods" => ["GET"]
        }
      })

    entry
  end

  # The person's standing allow of `entry` for `probe`'s credential line to
  # the loopback upstream, its caller Aqua, which every launch records.
  defp allow_upstream!(ctx, probe, entry) do
    {:ok, %{namespace: publisher, name: name}} = Prima.EntryRef.parse(probe)
    line = "credential api_key 127.0.0.1"

    {:ok, _standing} =
      Sanctum.Questions.set(
        ctx,
        publisher,
        name,
        line,
        Sanctum.Questions.line_digest(line),
        %Prima.Question.Standing{effect: :allow, caller: {:agent, Prima.AgentRef.soul_name()}},
        %{vault_entry_id: entry.id}
      )

    :ok
  end

  # A reagent of the person's own declaring a need it reads itself, its one
  # exit `api.example.com`.
  defp publish_app!(ctx) do
    name = "launch-app-#{System.unique_integer([:positive])}"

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

    "r:local." <> name
  end

  defp launched_of(ctx, ref) do
    Arca.Repo.all(
      from(e in Arca.Schemas.Execution,
        where: e.athanor_id == ^ctx.athanor_id and like(e.reference, ^"#{ref}%"),
        select: e.id
      )
    )
  end

  defp upstream! do
    receive do
      {:upstream, request} -> request
    after
      10_000 -> flunk("the upstream received nothing")
    end
  end

  defp attempts_of(ctx) do
    Arca.Repo.aggregate(
      from(a in Arca.Schemas.ExecutionAttempt, where: a.athanor_id == ^ctx.athanor_id),
      :count
    )
  end

  defp gate_runs(ctx) do
    Arca.Repo.aggregate(
      from(d in Arca.Schemas.DecisionLog,
        where: d.athanor_id == ^ctx.athanor_id and d.tool == "execution" and d.action == "run"
      ),
      :count
    )
  end

  test "a launch naming an entry attaches that entry's value at the upstream, never another's " <>
         "the person allowed",
       %{ctx: ctx, thread: thread, pins: pins} do
    port = upstream_port!(ctx)
    probe = publish_probe!(ctx)

    for {name, secret} <- [{"Default", @default_secret}, {"Supabase 2", @named_secret}],
        do: allow_upstream!(ctx, probe, attached_entry!(ctx, port, name, secret))

    turn = started!(%{ctx | origin: :interactive}, thread, pins)
    args = Map.put(probe_args(probe, port), "connection", "Supabase 2")
    step = launch_step!(ctx, turn, args)
    decided = decided!(ctx, turn, args)
    assert {:run, decided} == run_on(args)

    assert {:ok, %{execution_id: execution_id}} = Launch.run(ctx, step, decided)
    assert is_binary(execution_id)

    # CYFR attached the named entry's value to the request the reagent made,
    # never the other's.
    sent = upstream!()
    assert sent.path == "/hello"
    assert for({"x-api-key", value} <- sent.headers, do: value) == [@named_secret]
  end

  # ---------------------------------------------------------------------------
  # What the launch carries: the turn's read threads
  # ---------------------------------------------------------------------------

  # A reagent of the person's own with no exit at all: no egress, no tool
  # server and no need.
  defp quiet_app!(ctx) do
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

    app = "r:local." <> name
    %{app: app, args: %{"reference" => app <> ":1.0.0", "function" => @function, "args" => %{}}}
  end

  test "a decided launch runs once as the turn's person, under its stored origin, with its " <>
         "recorded call's arguments, under the step's id, seeded with the turn's read threads",
       %{ctx: ctx, thread: thread, pins: pins} do
    Cyfr.Test.Sandbox.stop_work_on_exit()

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    %{app: app, args: args} = quiet_app!(ctx)
    turn = started!(%{ctx | origin: :programmatic}, thread, pins)
    read!(ctx, turn, ["thr_read", "thr_other"])
    root_id = Prima.UUID7.execution_id()

    # The recorded call names a lineage of its own: it is dropped.
    forged = Map.merge(args, %{"parent_execution_id" => "exec_forged", "thread_id" => "thr_x"})
    step = launch_step!(ctx, turn, forged, root_id)
    dispatched = Launch.run(ctx, step, decided!(ctx, turn, forged))

    assert {:ok, %{execution_id: ^root_id}} = dispatched

    assert [%{user_id: user_id, origin: "programmatic", parent: nil}] =
             Arca.Repo.all(
               from(e in Arca.Schemas.Execution,
                 where: e.athanor_id == ^ctx.athanor_id and like(e.reference, ^"#{app}%"),
                 select: %{user_id: e.user_id, origin: e.origin, parent: e.parent_execution_id}
               )
             )

    assert user_id == turn.requested_by
    actor = Sanctum.Context.actor(ctx)
    assert Arca.Execution.read_threads(actor, root_id) == {:ok, ["thr_other", "thr_read"]}

    # Its start names its attempt alone, and nothing of what it read.
    assert {:ok, [%{type: "execution.started"} = started | _]} =
             Arca.ExecutionEvents.since(actor, root_id, 0)

    assert Map.keys(Arca.ExecutionEvents.data(started)) == ["attempt"]

    # Its caller is Aqua, the crew's one caller whichever member's turn
    # launched it, which the stamp alone carries, not the person it runs as.
    assert %{caller: "agent:aqua"} = Arca.Execution.get_tenant(actor, root_id)
  end

  test "a decided launch whose turn read a thread since its decision runs, seeded with every " <>
         "read thread the turn holds when it is dispatched",
       %{ctx: ctx, thread: thread, pins: pins} do
    Cyfr.Test.Sandbox.stop_work_on_exit()

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    %{app: app, args: args} = quiet_app!(ctx)
    turn = started!(%{ctx | origin: :interactive}, thread, pins)
    read!(ctx, turn, ["thr_read"])
    root_id = Prima.UUID7.execution_id()
    step = launch_step!(ctx, turn, args, root_id)
    decided = decided!(ctx, turn, args)
    assert {:run, decided} == run_on(args)

    # Another thread's posts, read since the decision: the launch runs
    # all the same, its root seeded with that thread beside what the turn
    # read before it.
    read!(ctx, turn, ["thr_other"])
    assert {:ok, %{execution_id: ^root_id}} = Launch.run(ctx, step, decided)
    assert launched_of(ctx, app) == [root_id]

    assert Arca.Execution.read_threads(Sanctum.Context.actor(ctx), root_id) ==
             {:ok, ["thr_other", "thr_read"]}
  end

  test "a decided launch whose turn's person was denied since its decision runs nothing and " <>
         "asks the gate nothing",
       %{ctx: ctx, thread: thread, pins: pins} do
    %{app: app, args: args} = quiet_app!(ctx)
    turn = started!(%{ctx | origin: :interactive}, thread, pins)
    step = launch_step!(ctx, turn, args)
    decided = decided!(ctx, turn, args)
    {:ok, person} = Sanctum.Tenancy.Users.get(Instances.a(), turn.requested_by)
    {:ok, _} = Sanctum.Tenancy.Users.deny(Instances.a(), person)
    attempts = attempts_of(ctx)
    decisions = gate_runs(ctx)

    assert Launch.run(ctx, step, decided) == {:refused, {:approver_unavailable, :denied}}
    assert launched_of(ctx, app) == []
    assert attempts_of(ctx) == attempts
    assert gate_runs(ctx) == decisions
  end

  # ---------------------------------------------------------------------------
  # The decision, and what a launch's sends reach
  # ---------------------------------------------------------------------------

  test "a launch is decided to run on its call whatever the turn read and whatever its " <>
         "reagent needs, and one not offered is denied",
       %{ctx: ctx, thread: thread, pins: pins} do
    needing = publish_app!(ctx)

    apps = [
      quiet_app!(ctx).args,
      %{"reference" => needing <> ":1.0.0", "function" => @function, "args" => %{}}
    ]

    turn = started!(%{ctx | origin: :interactive}, thread, pins)

    # Nothing read, then another thread's posts read: each launch is
    # decided the same, on its call and nothing of what the turn read.
    for read <- [[], ["thr_other"]] do
      if read != [], do: read!(ctx, turn, read)
      for args <- apps, do: assert(decide(ctx, turn, args) == run_on(args))
    end

    for args <- apps do
      assert decide(ctx, turn, args, %{}) ==
               {:deny, "execution.run is not among the tools Aqua is offered"}
    end
  end

  # A turn whose prompt is composed now, as the loop's first model step
  # opens with it: one of a thread of its own, since one turn holds a
  # thread at a time. The step opens with what the turn's rows carry,
  # here none. Answers the turn and the prompt's text.
  defp prompted!(ctx, pins) do
    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    turn = started!(%{ctx | origin: :interactive}, thread, pins)
    %{text: text} = Aqua.Prompt.compose(ctx, agent: %{"prompt" => ""})
    read!(ctx, turn, [])
    {turn, text}
  end

  test "an about-you page in a later turn's prompt seeds its launch with no thread, the " <>
         "person's own or one Aqua wrote in a thread",
       %{ctx: ctx, thread: thread, pins: pins} do
    Cyfr.Test.Sandbox.stop_work_on_exit()

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    %{args: args} = quiet_app!(ctx)
    actor = Sanctum.Context.actor(ctx)

    # A launch dispatched in a later turn whose prompt shows `page`: the
    # read threads its root is seeded with.
    launches = fn page ->
      {turn, text} = prompted!(ctx, pins)
      assert text =~ page
      root_id = Prima.UUID7.execution_id()
      step = launch_step!(ctx, turn, args, root_id)
      assert {:ok, %{execution_id: ^root_id}} = Launch.run(ctx, step, decided!(ctx, turn, args))
      Arca.Execution.read_threads(actor, root_id)
    end

    # The person's own page.
    {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Flies to Lisbon on the 3rd.")
    assert launches.("Flies to Lisbon on the 3rd.") == {:ok, []}

    # Aqua's page, written in a thread: what a note holds outlives that
    # thread, so a turn that reads the page never read the thread.
    {:ok, _} =
      Aqua.Notes.pin(ctx, "about-you", "Fares rise Monday.",
        kept_by: Prima.Author.agent(),
        thread: thread.id
      )

    assert launches.("Fares rise Monday.") == {:ok, []}
  end

  test "a decided launch's sends reach the host its manifest allows whatever the turn read: " <>
         "another thread's posts",
       %{ctx: ctx, thread: thread, pins: pins} do
    port = upstream_port!(ctx)
    probe = publish_probe!(ctx)
    allow_upstream!(ctx, probe, attached_entry!(ctx, port, "Default", @default_secret))
    turn = started!(%{ctx | origin: :interactive}, thread, pins)

    launch = fn ->
      args = probe_args(probe, port)
      step = launch_step!(ctx, turn, args)
      Launch.run(ctx, step, decided!(ctx, turn, args))
    end

    # The turn read another thread's posts: the send goes out.
    read!(ctx, turn, ["thr_other"])
    assert {:ok, _} = launch.()
    assert %{path: "/hello"} = upstream!()
  end

  # What the loop hands the dispatcher for a launch of `args`: `decided`,
  # made on that call.
  defp handed(decided, args), do: %{decided | call: %{action: "run", args: args}}

  test "a decided launch refuses Aqua itself or a hand its step's row names, and a step whose " <>
         "row records no launch",
       %{ctx: ctx, thread: thread, pins: pins} do
    %{args: args} = quiet_app!(ctx)
    turn = started!(%{ctx | origin: :interactive}, thread, pins)
    decided = decided!(ctx, turn, args)

    soul = %{"reference" => @soul, "function" => @function, "args" => %{}}
    agent = launch_step!(ctx, turn, soul)

    assert Launch.run(ctx, agent, handed(decided, soul)) ==
             {:refused, {:invalid_argument, "an agent is not a tool to run"}}

    files = %{"reference" => "r:local.files", "function" => "api#read-text", "args" => %{}}
    hand = launch_step!(ctx, turn, files)

    assert Launch.run(ctx, hand, handed(decided, files)) ==
             {:refused, {:invalid_argument, "r:local.files is a hand, not a launch"}}

    # A step recorded for anything but a launch, or naming no call, records
    # none: nothing runs.
    step = launch_step!(ctx, turn, args)

    for unlaunched <- [
          %{step | kind: "tool"},
          %{step | action: "logs"},
          %{step | message_id: nil}
        ] do
      assert Launch.run(ctx, unlaunched, decided) ==
               {:refused, {:invalid_argument, "the step records no launch"}}
    end

    # With no decision a step runs nothing.
    assert Launch.run(ctx, step) == {:refused, :not_approved}
  end

  test "a decided launch runs what its step's row records: a decision made on another call runs " <>
         "nothing and asks the gate nothing",
       %{ctx: ctx, thread: thread, pins: pins} do
    Cyfr.Test.Sandbox.stop_work_on_exit()

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    %{app: app, args: args} = quiet_app!(ctx)
    turn = started!(%{ctx | origin: :interactive}, thread, pins)
    decided = decided!(ctx, turn, args)
    step = launch_step!(ctx, turn, args)

    sentence =
      "the call this run was decided on is not the one its step recorded, so nothing ran"

    for other <- [
          handed(decided, Map.put(args, "args", %{"n" => 1})),
          %{decided | call: %{action: "run_stream", args: args}},
          handed(decided, Map.put(args, "connection", "Work"))
        ] do
      attempts = attempts_of(ctx)
      decisions = gate_runs(ctx)
      assert Launch.run(ctx, step, other) == {:refused, {:invalid_argument, sentence}}
      assert launched_of(ctx, app) == []
      assert attempts_of(ctx) == attempts
      assert gate_runs(ctx) == decisions
    end

    # The model's own form, the tool with its action among its arguments,
    # is the same call.
    handed = recorded_step!(ctx, turn, "execution", Map.put(args, "action", "run"))
    assert {:ok, %{execution_id: _}} = Launch.run(ctx, handed, decided)
    assert [_once] = launched_of(ctx, app)
  end

  test "a launch's recorded call is held to the one name: a second action, another " <>
         "operation's name or an action not the step's launches nothing and asks the gate nothing",
       %{ctx: ctx, thread: thread, pins: pins} do
    Cyfr.Test.Sandbox.stop_work_on_exit()

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    %{app: app, args: args} = quiet_app!(ctx)
    turn = started!(%{ctx | origin: :interactive}, thread, pins)
    decided = decided!(ctx, turn, args)
    second = "An operation's arguments name no action: its name does."
    no_launch = "the step records no launch"

    for {name, recorded, refusal} <- [
          {"execution.run", Map.put(args, "action", "run"), second},
          {"execution.run", Map.put(args, "action", "run_stream"), second},
          {"execution.run", Map.put(args, "action", nil), second},
          {"notes.keep", args, no_launch},
          {"execution.run_stream", args, no_launch},
          {"execution", Map.put(args, "action", "run_stream"), no_launch},
          {"execution", args, no_launch},
          {"execution.run.x", args, no_launch}
        ] do
      step = recorded_step!(ctx, turn, name, recorded)
      attempts = attempts_of(ctx)
      decisions = gate_runs(ctx)

      assert Launch.run(ctx, step, decided) == {:refused, {:invalid_argument, refusal}},
             inspect({name, recorded["action"]})

      assert launched_of(ctx, app) == []
      assert attempts_of(ctx) == attempts
      assert gate_runs(ctx) == decisions
    end

    # The one name with its arguments as decided launches.
    step = recorded_step!(ctx, turn, "execution.run", args)
    assert {:ok, %{execution_id: _}} = Launch.run(ctx, step, decided)
    assert [_once] = launched_of(ctx, app)
  end

  test "a decision that names an action the step's row does not runs nothing and asks the " <>
         "gate nothing",
       %{ctx: ctx, thread: thread, pins: pins} do
    Cyfr.Test.Sandbox.stop_work_on_exit()
    %{app: app, args: args} = quiet_app!(ctx)
    turn = started!(%{ctx | origin: :interactive}, thread, pins)
    decided = decided!(ctx, turn, args)
    step = recorded_step!(ctx, turn, "execution.run", args)
    attempts = attempts_of(ctx)
    decisions = gate_runs(ctx)

    for action <- ["run", "run_stream", nil] do
      assert Launch.run(ctx, step, handed(decided, Map.put(args, "action", action))) ==
               {:refused,
                {:invalid_argument,
                 "the call this run was decided on is not the one its step recorded, so nothing ran"}}

      assert launched_of(ctx, app) == []
      assert attempts_of(ctx) == attempts
      assert gate_runs(ctx) == decisions
    end
  end

  # What was decided is compared exactly: a decimal is not the whole number
  # it equals, so a row that records one runs nothing the person decided
  # on the other.
  test "a step's row that records a decimal where the decision holds the whole number it " <>
         "equals runs nothing and asks the gate nothing",
       %{ctx: ctx, thread: thread, pins: pins} do
    Cyfr.Test.Sandbox.stop_work_on_exit()
    %{app: app, args: args} = quiet_app!(ctx)
    turn = started!(%{ctx | origin: :interactive}, thread, pins)
    decided = decided!(ctx, turn, put_in(args, ["args", "n"], 1))
    step = recorded_step!(ctx, turn, "execution.run", put_in(args, ["args", "n"], 1.0))
    {:ok, row} = Tape.message(ctx, step.message_id)
    assert get_in(Arca.ThreadStorage.payload(row), ["arguments", "args", "n"]) === 1.0
    attempts = attempts_of(ctx)
    decisions = gate_runs(ctx)

    assert Launch.run(ctx, step, decided) ==
             {:refused,
              {:invalid_argument,
               "the call this run was decided on is not the one its step recorded, so nothing ran"}}

    assert launched_of(ctx, app) == []
    assert attempts_of(ctx) == attempts
    assert gate_runs(ctx) == decisions
  end

  test "an origin the sender's request names is not the turn's", %{
    ctx: ctx,
    thread: thread
  } do
    sender = %{ctx | origin: :programmatic}

    {:ok, %{turn: turn}} =
      Tape.accept(sender, thread.id, %{
        message: %{author: sender.user_id, sent_by: "person", content: "@aqua go"},
        turn: %{agent: "aqua", requested_by: sender.user_id, origin: :interactive}
      })

    assert turn.origin == "programmatic"
  end
end
