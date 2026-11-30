# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Integration.Runtime.UncertainPostsTest do
  @moduledoc """
  What a runner cannot know the effect of is named in its close and
  recorded with the close's terminal row, with the worker service's event
  reports all lost on the suite's wire, so nothing reaches CYFR through
  its telemetry.

  The first emit of the step stub (`Cyfr.Test.TwoServices.stub/0`), a
  call never asked again, reaches CYFR, which pushes its event, and its
  answer is held on the wire past the runner's wait for it: the runner
  gives it up as uncertain, the stub goes on and the runner posts its
  complete, which the wire holds before CYFR sees it. The emit's answer
  goes on only then, after the runner stopped waiting, and the complete
  closes the row naming the emit by the nonce its header carried.

  The hostile `stream_once` (`tests/wasm/hostile/`) opens a pinned stream
  to a loopback upstream that answers its head and a chunk and never ends,
  reads it once, closes it and completes: the row names the fetch by its
  pin.
  """

  use ExUnit.Case, async: false

  import Cyfr.Test.TwoServices,
    only: [
      arm!: 2,
      calls: 2,
      hold!: 3,
      lay_seed!: 1,
      plan!: 2,
      release!: 1,
      seen: 1,
      settled!: 0,
      watch!: 0
    ]

  alias Cyfr.Test.TwoServices
  alias Sanctum.Consent.{Bootstrap, Commit, Plan}

  @moduletag timeout: 180_000
  @moduletag :capture_log

  @stub TwoServices.stub()
  @stub_emits [
    %{"type" => "text.delta", "text" => "The stub "},
    %{"type" => "text.delta", "text" => "answers "},
    %{"type" => "text.delta", "text" => "at "},
    %{"type" => "text.delta", "text" => "once."},
    %{"type" => "usage", "usage" => %{"input_tokens" => 1, "output_tokens" => 4}},
    %{"type" => "stop", "stop_reason" => "end_turn"}
  ]

  @stream_once Path.expand("../../../../../tests/wasm/hostile/stream_once.wasm", __DIR__)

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

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    run_dir =
      Path.join(System.tmp_dir!(), "uncertain_posts_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(run_dir) end)

    Prima.Test.Env.put_app_env(:arca, :base_path, Path.join(run_dir, "data"))
    ctx = Sanctum.TestContext.local(:prism)
    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)

    Prima.Test.Env.put_app_env(:arca, :seed_path, lay_seed!(Path.join(run_dir, "seed")))
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Compendium.AgentIndex.sync(ctx)
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert @stub in minted

    # The worker service's reports of its runners' events are lost on the
    # wire, each of them.
    plan!(:report_events, List.duplicate(:drop, 10_000))

    {:ok, ctx: ctx}
  end

  test "an emit answered after its runner stopped waiting is named in the close and recorded " <>
         "with its row",
       %{ctx: ctx} do
    _secrets = arm!(ctx, key: "k-#{System.unique_integer([:positive])}", token: "t-unused")
    id = Prima.UUID7.execution_id()
    hold_first_answer!(:push_deltas, id)
    hold!(:complete, id, once: true)
    run = start!(ctx, @stub, %{"operation" => "chat", "params" => %{}}, id)

    assert_receive {:answer_held, emit}, 30_000
    # The runner gives the emit up at its wait (`Prima.HostAPI.request_timeout_ms/1`),
    # the stub goes on, and its complete arrives with the emit's answer
    # still held.
    assert_receive {:held, ^id, close}, 90_000
    send(emit, :answer)
    settled!()
    release!(close)

    assert {:ok, %{output: %{"data" => %{"content" => [%{"text" => _}]}}}} =
             Task.await(run, 60_000)

    settled!()

    [late] =
      for %{args: %{"deltas" => [%{"event" => event}]}} = call <- calls(:push_deltas, id),
          Jason.decode!(event) == hd(@stub_emits),
          do: call

    # CYFR acted on the emit and answered it, late: its event is on the
    # stream in its place.
    assert %{"ok" => [reply]} = late.answer
    assert %{"ok" => true} = Jason.decode!(reply)

    assert %{
             posts: posts(id),
             replayed: emits(Opus.Events.since(id, {0, 0}, ctx.athanor_id)),
             reports: reports_lost()
           } == %{
             posts: [%{"key" => late.fields.nonce, "op" => "push_deltas"}],
             replayed: @stub_emits,
             reports: [:drop]
           }
  end

  test "a stream its guest closed before its end is named in the close by its pin and " <>
         "recorded with its row" do
    upstream =
      start_supervised!(
        {Bandit, plug: Stalling, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(upstream)
    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    Sanctum.TestContext.ready!(ctx.athanor_id)
    ref = publish_stream_once!(ctx)
    id = Prima.UUID7.execution_id()

    run =
      start!(
        ctx,
        ref <> ":1.0.0",
        %{"method" => "GET", "url" => "http://127.0.0.1:#{port}/s"},
        id
      )

    assert {:ok, %{output: %{"done" => false, "status" => 200}}} = Task.await(run, 60_000)
    settled!()

    # The runner's pin, which its fetch names, then the one the worker
    # service asks for itself before it connects.
    assert [pin, _service_pin] =
             for(%{answer: %{"ok" => %{"id" => pin}}} <- calls(:egress_pin, id), do: pin)

    assert %{posts: posts(id), reports: reports_lost()} ==
             %{posts: [%{"key" => pin, "op" => "fetch"}], reports: [:drop]}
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

  # The posts the row of `id` records its runner could not know the effect of.
  defp posts(id),
    do: Jason.decode!(Arca.Repo.get!(Arca.Schemas.Execution, id).uncertain_posts)

  defp emits(events), do: for(%{type: "emit", data: data} <- events, do: data)

  # `stream_once`, published as a catalyst of the person's own whose egress
  # is the loopback upstream, under the person's consent.
  defp publish_stream_once!(ctx) do
    name = "stream-once-#{System.unique_integer([:positive])}"

    egress = %{
      "domains" => ["127.0.0.1"],
      "methods" => ["GET"],
      "schemes" => ["http"],
      "private_ips" => ["127.0.0.1"]
    }

    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "type" => "catalyst",
      "caps" => %{"egress" => egress}
    }

    {:ok, _component} =
      Compendium.Registry.publish_bytes(ctx, File.read!(@stream_once), %{
        name: name,
        version: "1.0.0",
        type: "catalyst",
        manifest: Jason.encode!(manifest)
      })

    ref = "catalyst:local." <> name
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
end
