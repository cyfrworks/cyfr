# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Integration.Runtime.UncertainPostsTest do
  @moduledoc """
  What a runner cannot know the effect of is named in its close and
  recorded with the close's terminal row, with the worker service's event
  reports all lost on the suite's wire, so nothing reaches CYFR through
  its telemetry.

  The runtime's test reagent (`tests/wasm/probe`), its
  `test:probe/api@0.1.0#in-turn`, emits one event, a call never asked
  again, which reaches CYFR; CYFR pushes it and its answer is held on the
  wire past the runner's wait for it, so the runner gives it up as
  uncertain. The guest goes on: it fetches from a loopback upstream that
  answers its head and a chunk and never ends, reads the chunk, drops the
  body without waiting for its end and completes, and the wire holds the
  complete before CYFR sees it. The emit's answer goes on only then, after the
  runner stopped waiting, and the complete closes the row naming the emit
  by the nonce its header carried and the stream by its pin.

  A catalog tool call whose handler stopped once it may have acted gets no
  answer from CYFR (`Opus.Host.Children`): the runner, which never asks a
  tool call again, ends the guest's call at once with `cyfr:host`'s own
  error case `uncertain`, and its close names the call by its nonce. So
  does a storage write the store cannot say it wrote.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  import Cyfr.Test.TwoServices,
    only: [
      calls: 2,
      hold!: 3,
      plan!: 2,
      release!: 1,
      seen: 1,
      settled!: 0,
      watch!: 0
    ]

  alias Cyfr.Test.TwoServices
  alias Sanctum.Consent.{Commit, Plan}

  @moduletag timeout: 180_000
  @moduletag :capture_log

  @probe Path.expand("../../../../../tests/wasm/probe/probe.wasm", __DIR__)
  @probe_wit Path.expand("../../../../../tests/wasm/probe/wit", __DIR__)
  @in_turn "test:probe/api@0.1.0#in-turn"
  @chunk "data: one\n"
  @loopback %{
    "domains" => ["127.0.0.1"],
    "methods" => ["GET"],
    "schemes" => ["http"],
    "private_ips" => ["127.0.0.1"]
  }

  defmodule Stalling do
    @moduledoc """
    The loopback upstream: it answers its head and one chunk, then holds
    the answer open until its test ends.
    """
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, _opts) do
      conn = send_chunked(conn, 200)
      {:ok, conn} = chunk(conn, "data: one\n")

      receive do
        :never -> conn
      after
        120_000 -> conn
      end
    end
  end

  defmodule ActThenRaise do
    @moduledoc """
    A catalog tool whose write tells the test it acted, then raises: a
    handler that stopped once it may have acted.
    """
    @behaviour Prima.Provider

    alias Prima.Operation

    @impl true
    def service, do: "probe"

    @impl true
    def tools do
      [
        Operation.tool([
          Operation.new("act_then_raise", "effect", "Act, then raise", [],
            kind: :write,
            planes: [:in_chain]
          )
        ])
      ]
    end

    @impl true
    def handle("act_then_raise", _ctx, %{"action" => "effect"}) do
      send(:uncertain_posts_act_then_raise, :acted)
      raise "failed after its effect"
    end
  end

  defmodule Unknowing do
    @moduledoc """
    A store that cannot say whether it wrote `unknown.txt`: the write may
    have landed.
    """
    use Arca.Storage.TestDouble

    def put(actor, path, content) do
      if List.last(path) == "unknown.txt",
        do: {:error, :unknown},
        else: Arca.Adapters.Local.put(actor, path, content)
    end
  end

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    run_dir =
      Path.join(System.tmp_dir!(), "uncertain_posts_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(run_dir) end)

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(run_dir, "data")})
    Cyfr.Test.Sandbox.stop_work_on_exit()

    # The worker service's reports of its runners' events are lost on the
    # wire, each of them.
    plan!(:report_events, List.duplicate(:drop, 10_000))
    :ok
  end

  test "an emit answered after its runner stopped waiting and a stream closed before its end " <>
         "are named in the close and recorded with its row" do
    upstream =
      start_supervised!(
        {Bandit, plug: Stalling, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(upstream)
    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    Sanctum.TestContext.ready!(ctx.athanor_id)
    ref = publish_probe!(ctx, %{"egress" => @loopback})
    always!(ctx, ref, "http 127.0.0.1")
    id = Prima.UUID7.execution_id()
    hold_first_answer!(:push_deltas, id)
    hold!(:complete, id, once: true)

    run =
      start!(
        ctx,
        ref <> ":1.0.0",
        emit_then_stream(port),
        id
      )

    assert_receive {:answer_held, emit}, 30_000
    # The runner gives the emit up at its wait (`Prima.HostAPI.request_timeout_ms/1`),
    # the guest goes on, and its complete arrives with the emit's answer
    # still held.
    assert_receive {:held, ^id, close}, 90_000
    send(emit, :answer)
    settled!()
    before_close = DateTime.utc_now()
    release!(close)

    assert {:ok, %{status: :completed, output: output}} = Task.await(run, 60_000)

    # The emit the runner gave up is uncertain to the guest; the stream's
    # chunk was read and its end never waited for.
    assert %{
             "results" => [
               %{"err" => %{"uncertain" => _operation}},
               %{"ok" => %{"fetched" => %{"status" => 200, "body" => body}}}
             ],
             "millis" => millis
           } = output

    assert Base.decode64!(body) == @chunk and is_integer(millis)
    after_close = DateTime.utc_now()
    settled!()

    # CYFR acted on the emit and answered it, late: its event is on the
    # stream in its place.
    [late] = calls(:push_deltas, id)
    assert %{"ok" => [reply]} = late.answer
    assert %{"ok" => true} = Jason.decode!(reply)

    # The runner's pin, which its fetch names, then the one the worker
    # service asks for itself before it connects.
    assert [pin, _service_pin] =
             for(%{answer: %{"ok" => %{"id" => pin}}} <- calls(:egress_pin, id), do: pin)

    posts = [
      %{"key" => late.fields.nonce, "op" => "push_deltas"},
      %{"key" => pin, "op" => "fetch"}
    ]

    [complete] = calls(:complete, id)
    row = Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), id)
    encoded = Prima.Json.safe_encode(output)

    assert %{
             close: complete.args,
             row:
               Map.take(row, [
                 :status,
                 :completed_at,
                 :duration_ms,
                 :error_message,
                 :error_class,
                 :output,
                 :uncertain_posts
               ]),
             replayed: emits(Opus.Events.since(ctx.instance, id, {0, 0}, ctx.athanor_id)),
             reports: reports_lost()
           } == %{
             close: %{
               "outcome" => %{
                 "attempt" => wire(row.current_attempt),
                 "execution_id" => wire(id),
                 "fence" => complete.fields.fence,
                 "output" => output,
                 "status" => "completed",
                 "uncertain" => posts
               }
             },
             row: %{
               status: "completed",
               completed_at: row.completed_at,
               duration_ms: DateTime.diff(row.completed_at, row.started_at, :millisecond),
               error_message: nil,
               error_class: nil,
               output:
                 Jason.encode!(%{
                   "envelope" => "v1",
                   "output_hash" => Prima.Digest.sha256(encoded),
                   "bytes" => byte_size(encoded)
                 }),
               uncertain_posts: Jason.encode!(posts)
             },
             replayed: [%{"type" => "stream.opening"}],
             reports: [:drop]
           }

    # The row was closed by the complete the test let go.
    assert DateTime.compare(row.completed_at, before_close) != :lt and
             DateTime.compare(row.completed_at, after_close) != :gt
  end

  test "a tool call whose handler stopped once it may have acted is answered nothing, ends the " <>
         "guest's call uncertain without waiting, and is named in the close" do
    Process.register(self(), :uncertain_posts_act_then_raise)

    Sanctum.Catalog.with_providers([ActThenRaise], fn ->
      {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
      Sanctum.TestContext.ready!(ctx.athanor_id)
      ref = publish_probe!(ctx, %{"tools" => ["act_then_raise.effect"]})
      id = Prima.UUID7.execution_id()
      tool = %{"tool" => ["act_then_raise", "effect", "{}"]}
      input = %{"function" => @in_turn, "args" => %{"ops" => [tool]}}

      assert {:ok, %{status: :completed, output: output}} =
               ctx |> start!(ref <> ":1.0.0", input, id) |> Task.await(60_000)

      assert_received :acted
      settled!()

      [call] = calls(:tool_call, id)
      [complete] = calls(:complete, id)
      row = Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), id)
      decision = tool_decision!(ctx)
      log = Arca.Repo.get!(Arca.Schemas.McpLog, decision.call_id)
      posts = [%{"key" => call.fields.nonce, "op" => "tool_call"}]
      encoded = Prima.Json.safe_encode(output)
      %{"millis" => millis} = output

      assert %{
               output: output,
               answer: Map.take(call, [:action, :answer]),
               guest_errors:
                 for(
                   %{answer: %{"error" => "guest_error"} = answer} <- TwoServices.calls(),
                   do: answer
                 ),
               close: complete.args,
               row:
                 Map.take(row, [:status, :error_message, :error_class, :output, :uncertain_posts]),
               decision:
                 Map.take(decision, [:plane, :tool, :action, :completion, :completion_class]),
               log: Map.take(log, [:tool, :action, :status, :error])
             } == %{
               # The guest meets the WIT's own uncertain case, naming the
               # operation, and goes on to complete.
               output: %{
                 "results" => [%{"err" => %{"uncertain" => "tool_call"}}],
                 "millis" => millis
               },
               # The listener sealed no answer: the call crossed back as an
               # unheld one does, and no guest error says uncertain anywhere.
               answer: %{action: :forward, answer: nil},
               guest_errors: [],
               close: %{
                 "outcome" => %{
                   "attempt" => wire(row.current_attempt),
                   "execution_id" => wire(id),
                   "fence" => complete.fields.fence,
                   "output" => output,
                   "status" => "completed",
                   "uncertain" => posts
                 }
               },
               row: %{
                 status: "completed",
                 error_message: nil,
                 error_class: nil,
                 output:
                   Jason.encode!(%{
                     "envelope" => "v1",
                     "output_hash" => Prima.Digest.sha256(encoded),
                     "bytes" => byte_size(encoded)
                   }),
                 uncertain_posts: Jason.encode!(posts)
               },
               # CYFR's own record of the call keeps the gate's sentence.
               decision: %{
                 plane: "in_chain",
                 tool: "act_then_raise",
                 action: "effect",
                 completion: "uncertain",
                 completion_class: "uncertain"
               },
               log: %{
                 tool: "act_then_raise",
                 action: "effect",
                 status: "error",
                 error: Sanctum.Dispatch.uncertain_message("act_then_raise", :crashed)
               }
             }

      # The call ended on the unanswered post, never at the runner's wait
      # for an answer.
      assert millis < Prima.HostAPI.request_timeout_ms(:tool_call)
    end)
  end

  test "a storage write the store cannot say it wrote is answered nothing, ends the guest's " <>
         "call uncertain without waiting, and is named in the close" do
    Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, Unknowing)
    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    Sanctum.TestContext.ready!(ctx.athanor_id)
    ref = publish_probe!(ctx, %{"storage" => %{"paths" => ["data/"], "actions" => ["write"]}})
    always!(ctx, ref, "storage write data/")
    id = Prima.UUID7.execution_id()
    write = %{"write" => ["data/unknown.txt", Base.encode64("x")]}
    input = %{"function" => @in_turn, "args" => %{"ops" => [write]}}

    assert {:ok, %{status: :completed, output: output}} =
             ctx |> start!(ref <> ":1.0.0", input, id) |> Task.await(60_000)

    settled!()

    [call] = calls(:storage, id)
    [complete] = calls(:complete, id)
    row = Arca.Execution.get_tenant(Sanctum.Context.actor(ctx), id)
    actor = Prima.Actor.in_athanor(ctx.instance, ctx.athanor_id)
    posts = [%{"key" => call.fields.nonce, "op" => "storage"}]
    encoded = Prima.Json.safe_encode(output)
    %{"millis" => millis} = output

    assert %{
             output: output,
             answer: Map.take(call, [:action, :answer]),
             guest_errors:
               for(
                 %{fields: %{execution_id: ^id}, answer: %{"error" => "guest_error"} = answer} <-
                   TwoServices.calls(),
                 do: answer
               ),
             close: complete.args,
             row:
               Map.take(row, [:status, :error_message, :error_class, :output, :uncertain_posts]),
             intents:
               for(
                 intent <- Arca.ExecutionAttempts.write_intents(actor, row.current_attempt),
                 do: Map.take(intent, [:op, :path, :state, :reason])
               )
           } == %{
             # The guest meets the WIT's own uncertain case, naming the
             # operation, and goes on to complete.
             output: %{
               "results" => [%{"err" => %{"uncertain" => "storage"}}],
               "millis" => millis
             },
             # The listener sealed no answer: the call crossed back as an
             # unheld one does, and no guest error of the run says
             # uncertain.
             answer: %{action: :forward, answer: nil},
             guest_errors: [],
             close: %{
               "outcome" => %{
                 "attempt" => wire(row.current_attempt),
                 "execution_id" => wire(id),
                 "fence" => complete.fields.fence,
                 "output" => output,
                 "status" => "completed",
                 "uncertain" => posts
               }
             },
             row: %{
               status: "completed",
               error_message: nil,
               error_class: nil,
               output:
                 Jason.encode!(%{
                   "envelope" => "v1",
                   "output_hash" => Prima.Digest.sha256(encoded),
                   "bytes" => byte_size(encoded)
                 }),
               uncertain_posts: Jason.encode!(posts)
             },
             # CYFR's own record of the write keeps why it is uncertain.
             intents: [
               %{
                 op: "put",
                 path: "data/unknown.txt",
                 state: "uncertain",
                 reason: "unknown_outcome"
               }
             ]
           }

    # The call ended on the unanswered post, never at the runner's wait
    # for an answer.
    assert millis < Prima.HostAPI.request_timeout_ms(:storage)
  end

  # A root of `ref` handed `input`, run by the runtime in a task under the
  # id `id`.
  defp start!(ctx, ref, input, id) do
    callers = [self() | Process.get(:"$callers", [])]

    Task.async(fn ->
      Process.put(:"$callers", callers)
      Opus.run_root(ctx, :default, ref, input, execution_id: id)
    end)
  end

  # What the suite's wire did with the worker service's event reports, once
  # it has taken one: each was lost.
  defp reports_lost do
    Prima.Test.Wait.wait_until(
      fn -> seen(:report_events) != [] end,
      10_000,
      "the worker service to report its runners' events"
    )

    Enum.uniq(seen(:report_events))
  end

  # Hold the answer to the first `callback` of `id` on the suite's wire once
  # CYFR has given it, until the test sends the holding process `:answer`:
  # the test hears `{:answer_held, pid}`.
  defp hold_first_answer!(callback, id) do
    test = self()
    first = :atomics.new(1, [])

    TwoServices.Wire.after_answer(watch!(), fn
      %{callback: ^callback, fields: %{execution_id: ^id}} ->
        if :atomics.compare_exchange(first, 1, 0, 1) == :ok do
          send(test, {:answer_held, self()})

          receive do
            :answer -> :ok
          after
            90_000 -> :ok
          end
        end

      _call ->
        :ok
    end)
  end

  defp emits(events), do: for(%{type: "emit", data: data} <- events, do: data)

  # The gate's decision on the probe's one catalog call, in this test's
  # athanor.
  defp tool_decision!(ctx) do
    Arca.Repo.one!(
      from(d in Arca.Schemas.DecisionLog,
        where: d.athanor_id == ^ctx.athanor_id and d.tool == "act_then_raise"
      )
    )
  end

  # The probe's call: one event emitted, then a fetch of the loopback
  # upstream that reads its first chunk and drops the body before its end.
  defp emit_then_stream(port) do
    fetch = %{
      "method" => "get",
      "url" => "http://127.0.0.1:#{port}/s",
      "headers" => [],
      "body" => "",
      "fill" => 0,
      "connection" => nil,
      "read" => byte_size(@chunk),
      "end" => false,
      "keep" => nil
    }

    ops = [%{"emit" => Jason.encode!(%{"type" => "stream.opening"})}, %{"fetch" => fetch}]
    %{"function" => @in_turn, "args" => %{"ops" => ops}}
  end

  # The probe, published as a reagent of the person's own that asks for
  # `caps`, under the person's consent.
  # The person's standing always for the probe's `line`, for the runs
  # they start: its fetch's pin runs unasked.
  defp always!(ctx, ref, line) do
    {:ok, %Prima.EntryRef{name: name}} = Prima.EntryRef.parse(ref)

    {:ok, _standing} =
      Sanctum.Questions.set(
        ctx,
        "local",
        name,
        line,
        Sanctum.Questions.line_digest(line),
        %Prima.Question.Standing{effect: :allow, caller: :person}
      )
  end

  defp publish_probe!(ctx, caps) do
    name = "uncertain-probe-#{System.unique_integer([:positive])}"
    manifest = %{"name" => name, "version" => "1.0.0", "caps" => caps}

    {:ok, _entry} =
      Compendium.Registry.publish_bytes(
        ctx,
        File.read!(@probe),
        %{name: name, version: "1.0.0", manifest: Jason.encode!(manifest)},
        unit_files: probe_wit()
      )

    ref = "r:local." <> name
    {:ok, plan} = Plan.plan(ctx, %{ref: ref})
    decisions = %{ref: ref, bindings: %{}}
    {:ok, preview} = Commit.preview(ctx, decisions)

    {:ok, _committed} =
      Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })

    ref
  end

  # The probe's WIT folder as registration reads it beside the component.
  defp probe_wit do
    for path <- Path.wildcard(Path.join(@probe_wit, "**/*.wit")),
        do: {["wit" | Path.split(Path.relative_to(path, @probe_wit))], File.read!(path)}
  end

  # An execution or attempt id of the suite's CYFR as the runner names it.
  defp wire(id), do: Prima.Instance.Wire.encode(Arca.Test.SuiteBoot.instance(), id)
end
