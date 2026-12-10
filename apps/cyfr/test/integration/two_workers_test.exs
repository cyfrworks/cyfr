# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("runtime/support/nested_execution_helper.exs", __DIR__)
Code.require_file("runtime/support/caller_host_helper.exs", __DIR__)

defmodule Cyfr.TwoWorkersTest do
  @moduledoc """
  Two worker services, reached over the wire and reaching back over it:
  the test boot's runtime (`wrk_local`) and the scripted service
  (`wrk_scripted`), each with the key CYFR derives for its id. Independent
  roots run on each, and a request signed with one service's key is
  refused by the other. What the wire may lose is answered by its class:
  a worker request's lost answer is retried once for `kill` and `status`
  and never for `start`, whose reconciliation keeps a run its runner
  attached to; a runner's host call whose answer was lost is retried for
  the outcome already recorded (`complete`) and never for an emit
  (`push_deltas`); a host call posted again is answered by what CYFR holds,
  a renewal renewed again and a child asked for again under the same key
  one child, and a denial posted once is recorded once — and a run whose stream and
  completion crossed a lossy wire keeps every delta CYFR received once, in
  order, before its terminal event. Cancelling a reagent's run ends its children with it and
  the runner they ran in, whose end the service reports naming every
  child, and that report stops the children's attempts; a restarted service holds none of its
  predecessor's attempts, which the worker watch lapses when it hears the
  new boot; an exit report signed with another service's key,
  naming a boot that no longer runs or a runner that holds nothing lapses
  nothing; and a run cancelled mid-flight releases nothing its masking set
  covers.
  """

  use ExUnit.Case, async: false

  import Cyfr.Test.TwoServices,
    only: [
      arm!: 2,
      hold!: 3,
      lay_seed!: 1,
      plan!: 2,
      release!: 2,
      scripted_run!: 1,
      seen: 1
    ]

  import Prima.Test.Wait
  import Ecto.Query, only: [from: 2]

  alias Opus.{Attempt, Keys, WorkerClient}
  alias Prima.Slots

  alias Cyfr.Test.{
    AttemptFixtures,
    CallerHost,
    HostCaller,
    RuntimeService,
    ScriptedWorker,
    TwoServices
  }

  alias Cyfr.Test.TwoServices.Wire
  alias Prima.{WorkerAuth, WorkerWire}
  alias Cyfr.Test.NestedExecution, as: Probe
  alias Prima.Test.AuthorityFixtures, as: Graph

  @moduletag timeout: 180_000
  @moduletag :capture_log

  @stub TwoServices.stub()
  @scripted TwoServices.scripted()
  @slots Opus.Slots
  @stub_text "The stub answers at once."
  @stub_deltas ["The stub ", "answers ", "at ", "once."]
  @lapsed "Execution terminated: runner stopped without cleanup"
  @local RuntimeService.service()
  @other ScriptedWorker.service()

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    run_dir = Path.join(System.tmp_dir!(), "two_workers_#{System.unique_integer([:positive])}")
    keys = [arca: :test_storage, arca: :seed_path, cyfr: :locus_runtime_workers]
    previous = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)
    Application.put_env(:arca, :test_storage, {:local, Path.join(run_dir, "data")})

    ctx = Sanctum.TestContext.local(:prism)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(@slots, Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id))

      for {{app, key}, value} <- previous do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end

      File.rm_rf!(run_dir)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)
    {:ok, ctx: ctx, run_dir: run_dir}
  end

  # ---------------------------------------------------------------------------
  # The step stub on the runtime, the scripted reagent on the scripted service
  # ---------------------------------------------------------------------------

  describe "with the step stub on the runtime and a scripted reagent" do
    setup %{ctx: ctx, run_dir: run_dir} do
      Application.put_env(:arca, :seed_path, lay_seed!(Path.join(run_dir, "seed")))
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Aqua.Files.Index.sync(ctx)

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: "two-workers", version: "1.0.0"},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      :ok
    end

    test "a dispatch after the worker service restarted starts on its new boot, while a watch runs",
         %{ctx: ctx} do
      arm!(ctx, key: "k-#{System.unique_integer([:positive])}", token: "t-unused")
      endpoint = RuntimeService.endpoint()
      old_boot = RuntimeService.boot()

      watch =
        start_supervised!({Opus.WorkerWatch, workers: [endpoint], poll_ms: 60_000, misses: 3})

      wait_until(fn -> match?(%{boot: ^old_boot}, watch_seen(watch, endpoint.id)) end)

      new_boot = RuntimeService.restart!()
      refute new_boot == old_boot
      execution_id = Prima.UUID7.execution_id()

      assert {:ok, _result} =
               Opus.run_root(ctx, @stub, chat(), execution_id: execution_id)

      assert %{state: "completed", boot_id: ^new_boot} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), execution_id)
    end

    test "independent roots run on each service, under keys of their own", %{ctx: ctx} do
      arm!(ctx, key: "k-#{System.unique_integer([:positive])}", token: "t-unused")
      answer = %{"answered" => "scripted"}
      start_supervised!({ScriptedWorker, ref: @scripted, script: [{:output, answer}]})
      runtime_id = Prima.UUID7.execution_id()

      on_runtime =
        Task.async(fn ->
          Opus.run_root(ctx, @stub, chat(), execution_id: runtime_id)
        end)

      on_scripted = Task.async(fn -> scripted_run!(ctx) end)

      assert {:ok, %{output: %{"ok" => %{"content" => [%{"text" => @stub_text}]}}}} =
               Task.await(on_runtime, 60_000)

      assert {{:ok, %{status: :completed, output: ^answer}}, scripted_id} =
               Task.await(on_scripted, 60_000)

      # Each row's attempt names the service and boot it ran on.
      assert %{state: "completed", service_id: @local, boot_id: runtime_boot} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), runtime_id)

      assert runtime_boot == RuntimeService.boot()

      assert %{state: "completed", service_id: @other, boot_id: scripted_boot} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), scripted_id)

      assert {:ok, %{boot: ^scripted_boot}} = ScriptedWorker.status()
      assert [%{execution_id: ^scripted_id}] = ScriptedWorker.calls()

      # The keys differ, and each listener refuses a request under the
      # other's before reading it.
      {:ok, local_key} = Keys.locus_runtime_key(@local)
      {:ok, other_key} = Keys.locus_runtime_key(@other)
      refute local_key == other_key

      assert {401, %{"error" => "bad_mac"}} =
               status_request(RuntimeService.url(), @local, other_key)

      assert {401, %{"error" => "bad_mac"}} =
               status_request(ScriptedWorker.url(), @other, local_key)

      assert {200, %{"ok" => %{"service" => @local}}} =
               status_request(RuntimeService.url(), @local, local_key)

      assert {200, %{"ok" => %{"service" => @other}}} =
               status_request(ScriptedWorker.url(), @other, other_key)

      # Each status read over the wire has the contract's shape, a count of
      # tainted runners among it: neither service holds one after its run.
      for endpoint <- [RuntimeService.endpoint(), ScriptedWorker.endpoint()] do
        assert {:ok, %{runners: %{tainted: 0}} = status} = WorkerClient.status(endpoint)
        assert Prima.WorkerAPI.valid_status?(status)
      end
    end

    test "a worker request's lost answer is retried once for kill and status, never for start" do
      start_supervised!({ScriptedWorker, ref: @scripted, script: []})
      wire = Wire.start!(ScriptedWorker.url())
      endpoint = %{id: @other, url: wire.url, reagents: nil}

      Wire.plan(wire, WorkerWire.worker_route(:status), [:forward_then_drop])
      assert {:ok, %{service: @other}} = WorkerClient.status(endpoint)
      assert Wire.seen(wire, WorkerWire.worker_route(:status)) == [:forward_then_drop, :forward]

      # A kill that acted is asked again, and the worker service saw both.
      Wire.plan(wire, WorkerWire.worker_route(:kill), [:forward_then_drop])

      assert {:error, :not_found} =
               WorkerClient.kill(Arca.Test.SuiteBoot.instance(), endpoint, "exec_absent")

      assert Wire.seen(wire, WorkerWire.worker_route(:kill)) == [:forward_then_drop, :forward]
      assert ScriptedWorker.kills() == ["exec_absent", "exec_absent"]

      # A start is never asked again, whether the worker service acted or not.
      Wire.plan(wire, WorkerWire.worker_route(:start), [:forward_then_drop, :drop])
      assert {:error, :lost} = WorkerClient.start(endpoint, "not-an-assignment", "{}", "sealed")
      assert {:error, :lost} = WorkerClient.start(endpoint, "not-an-assignment", "{}", "sealed")
      assert Wire.seen(wire, WorkerWire.worker_route(:start)) == [:forward_then_drop, :drop]
    end

    test "a start whose answer was lost after the runner attached keeps the run, dispatched once",
         %{ctx: ctx} do
      answer = %{"answered" => "kept"}

      start_supervised!(
        {ScriptedWorker, ref: @scripted, script: [{:output, answer}], lose_start_answer: true}
      )

      assert {{:ok, %{status: :completed, output: ^answer}}, id} = scripted_run!(ctx)

      assert [%{execution_id: ^id}] = ScriptedWorker.calls()

      assert %{state: "completed", service_id: @other} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id)
    end

    test "a host call's lost answer is answered by what CYFR holds, and a lossy stream keeps what CYFR received once, in order",
         %{ctx: ctx} do
      secrets = arm!(ctx, key: "k-#{System.unique_integer([:positive])}", token: "t-unused")
      # The runners reach the host listener through the suite's wire.
      wire = TwoServices.wire()
      plan!(:push_deltas, [:drop])
      plan!(:complete, [:forward_then_drop])

      id = Prima.UUID7.execution_id()
      :ok = Opus.subscribe_events(id, ctx)

      assert {:ok, result} =
               Opus.run_root(ctx, @stub, chat(), execution_id: id)

      assert %{"ok" => %{"content" => [%{"text" => @stub_text}]}} = result.output
      refute_unmasked(result, secrets)

      # The first emit, lost before CYFR read it, was not posted again, so
      # its delta is missing and every other is on the stream once; the
      # completion, which CYFR had recorded, was asked for again and
      # answered as recorded. The wire notes a call once its answer is
      # back, which the waiter's answer can precede.
      wait_until(fn -> seen(:push_deltas) == [:drop | List.duplicate(:forward, 5)] end)
      wait_until(fn -> seen(:complete) == [:forward_then_drop, :forward] end)

      live = live_events()
      assert delta_texts(live) == tl(@stub_deltas)

      assert Enum.map(live, & &1.type) |> Enum.filter(&(&1 == "execution.completed")) == [
               "execution.completed"
             ]

      assert List.last(live).type == "execution.completed"

      replayed = Opus.Events.since(ctx.instance, id, {0, 0}, ctx.athanor_id)
      assert delta_texts(replayed) == tl(@stub_deltas)
      assert List.last(replayed).type == "execution.completed"
      assert %{status: "completed"} = row(id)

      # What CYFR answers a host call posted again after its answer was lost:
      # a renewal is renewed again; a denial posted once is one record; a
      # child asked for again under the same key is one child.
      fixture = attached!(ctx)
      attempt = wire(fixture.attempt)
      renew = %{"attempts" => [attempt]}

      Wire.plan(wire, WorkerWire.host_route(:renew), [:forward_then_drop])
      assert {:refused, 502, ""} = HostCaller.call(fixture, wire.url, :renew, renew)

      assert {:ok, %{^attempt => %{"lease_until" => until}}} =
               HostCaller.call(fixture, wire.url, :renew, renew)

      assert is_integer(until)
      assert Wire.seen(wire, WorkerWire.host_route(:renew)) == [:forward_then_drop, :forward]

      Wire.plan(wire, WorkerWire.host_route(:record_denial), [:forward_then_drop])

      assert {:refused, 502, ""} =
               HostCaller.call(fixture, wire.url, :record_denial, %{
                 "type" => "domain_blocked",
                 "message" => "refused by the test"
               })

      assert Wire.seen(wire, WorkerWire.host_route(:record_denial)) == [:forward_then_drop]

      assert [%{event_type: "domain_blocked", decision_reason: "refused by the test"}] =
               denials(fixture)

      # The parent holds no readable credential: a run that does, as the
      # stub's own does, runs no children
      # (`Prima.Authority.credential_holder?/1`). Its child is the reagent
      # the setup published, which needs nothing, an edge of its manifest.
      parent =
        CallerHost.attached!(
          ctx: ctx,
          entry_ref: "r:local.two-workers-parent:0.1.0",
          authority: parent_authority("r:local.two-workers-parent", "r:local.two-workers")
        )

      Wire.plan(wire, WorkerWire.host_route(:admit_child), [:forward_then_drop])
      run = %{"function" => "api#run", "args" => %{}}
      admit = %{"child_key" => "two-workers-child"}
      reference = "r:local.two-workers:1.0.0"

      assert {:refused, 502, ""} = CallerHost.admit_child(parent, reference, run, admit)
      assert {:ok, admitted} = CallerHost.admit_child(parent, reference, run, admit)

      assert Wire.seen(wire, WorkerWire.host_route(:admit_child)) == [
               :forward_then_drop,
               :forward
             ]

      child_id = HostCaller.child(parent, admitted).execution_id
      assert [%{id: ^child_id}] = Arca.Repo.all(children_of(parent.execution_id))

      assert {:ok, true} =
               CallerHost.call(parent, :release_child, %{"child_key" => "two-workers-child"})

      assert %{status: "failed"} = row(child_id)
    end

    test "an exit report signed with another key, for a boot that no longer runs or a runner holding nothing lapses nothing",
         %{ctx: ctx} do
      fixture = attached!(ctx)
      {:ok, local_key} = Keys.locus_runtime_key(@local)
      {:ok, other_key} = Keys.locus_runtime_key(@other)
      running = fn -> match?(%{status: "running"}, row(fixture.execution_id)) end

      # Another service's key, naming this one.
      assert {401, %{"error" => "lost"}} =
               report(other_key, @local, fixture.boot, fixture.runner, [fixture.attempt])

      assert running.()

      # This service's key, a boot that no longer runs.
      assert {200, %{"ok" => true}} =
               report(local_key, @local, "boot_stale", fixture.runner, [fixture.attempt])

      assert running.()

      # The right boot, a runner that holds nothing.
      assert {200, %{"ok" => true}} =
               report(local_key, @local, fixture.boot, "runner_other", [fixture.attempt])

      assert running.()
      assert Process.alive?(fixture.pid)

      # The genuine report.
      assert {200, %{"ok" => true}} =
               report(local_key, @local, fixture.boot, fixture.runner, [fixture.attempt])

      wait_until(fn ->
        match?(%{status: "failed", error_message: @lapsed}, row(fixture.execution_id))
      end)

      wait_until(fn -> not Process.alive?(fixture.pid) end)

      assert %{state: "lapsed", outcome: "uncertain"} =
               Arca.ExecutionAttempts.get(Sanctum.Context.actor(ctx), fixture.attempt)
    end

    test "a run cancelled mid-flight releases nothing its masking set covers", %{ctx: ctx} do
      secrets = arm!(ctx, key: "stub answers", token: "at once")
      id = Prima.UUID7.execution_id()
      :ok = Opus.subscribe_events(id, ctx)
      hold!(:push_deltas, id, once: true)

      run =
        Task.async(fn ->
          Opus.run_root(ctx, @stub, chat(), execution_id: id)
        end)

      # Held at its first delta: the key is unsealed and the token dispensed
      # — both in the masking set — and its guest wrote both, but nothing of
      # it has reached the host yet.
      assert_receive {:held, ^id, guest}, 30_000
      assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, id)
      release!(guest, :forward)

      assert {:error, message} = Task.await(run, 60_000)
      refute_unmasked(message, secrets)

      assert %{status: "cancelled"} = row(id)
      refute_unmasked(row(id), secrets)
      refute_unmasked(live_events(), secrets)
      refute_unmasked(event_rows(ctx, id), secrets)

      assert {:error, :not_found} =
               Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), id, "result")

      wait_until(fn -> RuntimeService.status().attempts == [] end, 10_000)
    end
  end

  # ---------------------------------------------------------------------------
  # The nested probe on the runtime
  # ---------------------------------------------------------------------------

  describe "with the nested probe on the runtime" do
    setup %{ctx: ctx} do
      :ok = Probe.publish_probe!(ctx)
    end

    test "cancelling a reagent's run over the wire ends its children with it", %{ctx: ctx} do
      children_before = Slots.status(@slots).child_active
      root_id = Prima.UUID7.execution_id()

      # Each child asks for a catalog tool, and is held at that call.
      hold!(:tool_call, fn row, _call -> row && row.parent_execution_id == root_id end, [])

      # Three children begun side by side, and waited for.
      started = List.duplicate(%{"start" => Probe.run(Probe.held_input())}, 3)
      fan_out = Probe.steps(started ++ Enum.map(0..2, &%{"wait" => &1}))

      root =
        Task.async(fn ->
          Opus.run_root(ctx, Probe.probe_ref(), fan_out, execution_id: root_id)
        end)

      held =
        for _ <- 1..3 do
          assert_receive {:held, id, _conn}, 30_000
          id
        end

      runner = runner_of(ctx, root_id)
      assert Enum.all?(held, &(runner_of(ctx, &1) == runner))
      assert Slots.status(@slots).child_active == children_before + 3
      assert {:ok, %{cancelled: true}} = Opus.cancel(ctx, root_id)
      assert {:error, _cancelled} = Task.await(root, 30_000)
      assert %{status: "cancelled"} = row(root_id)

      for id <- held, do: wait_until(fn -> row(id).status == "failed" end, 10_000)

      # The kill ended the runner the parent and its children ran in: the
      # service reported it gone, naming every child, whether the runner's
      # own exit still listed it or had already fenced it by its cancel.
      # That report, answered before the wire records it, is what stops
      # the children's attempts, and it holds nothing after.
      wait_until(fn -> reported_exit?(runner) end, 10_000, "the runner's exit report")
      assert Enum.all?(held, &reported_exit?(runner, attempt_of(ctx, &1)))
      for id <- held, do: wait_until(fn -> Attempt.whereis(ctx.instance, id) == nil end)
      wait_until(fn -> RuntimeService.status().attempts == [] end, 10_000)
      wait_until(fn -> Slots.status(@slots).child_active == children_before end)
    end

    test "a restarted service holds none of its predecessor's attempts, which its watch lapses",
         %{ctx: ctx} do
      # The worker watch is off in the test boot; this case runs one of its
      # own over the runtime, polling fast.
      start_supervised!(
        {Opus.WorkerWatch,
         workers: [RuntimeService.endpoint()], poll_ms: 50, misses: 3, name: :two_workers_watch}
      )

      root_id = Prima.UUID7.execution_id()
      hold!(:complete, root_id, once: true)

      root =
        Task.async(fn ->
          Opus.run_root(ctx, Probe.probe_ref(), Probe.echo(), execution_id: root_id)
        end)

      # Its guest ran; its close is held on the wire.
      assert_receive {:held, ^root_id, close}, 30_000

      assert %{attempt: attempt, boot_id: old_boot, state: "running"} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), root_id)

      assert old_boot == RuntimeService.boot()

      wait_until(
        fn ->
          match?(
            %{boot: ^old_boot},
            watch_seen(:two_workers_watch, RuntimeService.endpoint().id)
          )
        end,
        10_000,
        "the watch to hear the old boot"
      )

      new_boot = RuntimeService.restart!()
      refute new_boot == old_boot
      assert %{boot: ^new_boot, attempts: []} = RuntimeService.status()

      # The old boot's runner went with it, and its close is lost. Nothing
      # reported the runner: the watch hears a new boot, and lapses the old
      # boot's attempts.
      release!(close, :drop)

      assert {:error, {:uncertain, @lapsed}} = Task.await(root, 30_000)
      assert %{status: "failed", error_message: @lapsed} = row(root_id)

      assert %{state: "lapsed", outcome: "uncertain", boot_id: ^old_boot} =
               Arca.ExecutionAttempts.get(Sanctum.Context.actor(ctx), attempt)

      wait_until(fn -> Attempt.whereis(ctx.instance, root_id) == nil end)
    end
  end

  # ---------------------------------------------------------------------------
  # The runtime
  # ---------------------------------------------------------------------------

  # An attempt attached on the runtime's boot, as a runner of its
  # would hold it.
  # The denials CYFR recorded for `fixture`'s attempt's reagent.
  defp denials(fixture) do
    {:ok, rows} =
      Arca.PolicyLog.list(Prima.Actor.in_athanor(fixture.ctx.instance, fixture.athanor_id),
        limit: 50
      )

    Enum.filter(rows, &(&1.entry_ref == fixture.entry_ref))
  end

  # A root authority bound at `parent`, whose manifest declares `child`, a
  # reagent that needs nothing, and nothing else.
  defp parent_authority(parent, child) do
    nodes = %{
      parent => %{"limits" => Graph.limits_map(), "edges" => %{"@ingress" => %{}, child => %{}}},
      child => %{"limits" => Graph.limits_map(), "edges" => %{}}
    }

    {:ok, blob} = Prima.Authority.Blob.parse(%{"canonical" => "jcs-1", "nodes" => nodes})

    {:ok, authority} =
      Prima.Authority.root(
        %{source_ref: parent, activation: %{parent => Prima.Digest.sha256(parent)}},
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    authority
  end

  defp attached!(ctx) do
    AttemptFixtures.attached!(
      ctx: ctx,
      service_id: @local,
      boot_id: RuntimeService.boot(),
      worker: RuntimeService.endpoint()
    )
  end

  # ---------------------------------------------------------------------------
  # The wire, by hand
  # ---------------------------------------------------------------------------

  # A status request to the listener at `url`, addressed to `service` and
  # signed with the dispatch key of `worker_key`, as this boot.
  defp status_request(url, service, worker_key) do
    body = Jason.encode!(WorkerWire.request_body(:status, %{}))

    request = %{
      service: service,
      boot: Prima.Boot.id(),
      ts: System.system_time(:millisecond),
      nonce: nonce()
    }

    {:ok, header} = WorkerAuth.request_header(WorkerAuth.dispatch_key(worker_key), request, body)
    post(url <> WorkerWire.worker_route(:status), header, body)
  end

  # A runner exit report to the host listener, signed with the dispatch key
  # of `worker_key` for `service` and `boot`, naming this CYFR's opening,
  # `runner` and `attempts`.
  defp report(worker_key, service, boot, runner, attempts) do
    body =
      Jason.encode!(%{
        "v" => 4,
        "op" => "runner_exited",
        "args" => %{
          "member" => Opus.Keys.member(Arca.Test.SuiteBoot.instance()),
          "runner" => runner,
          "attempts" => Enum.map(attempts, &wire/1)
        }
      })

    fields = %{service: service, boot: boot, ts: System.system_time(:millisecond), nonce: nonce()}
    {:ok, header} = WorkerAuth.report_header(WorkerAuth.dispatch_key(worker_key), fields, body)
    post(RuntimeService.host_url() <> WorkerWire.host_route(:runner_exited), header, body)
  end

  defp post(url, header, body) do
    {:ok, %Req.Response{status: status, body: answer}} =
      Req.post(url,
        headers: [{WorkerWire.auth_header(), header}, {"content-type", "application/json"}],
        body: body,
        retry: false,
        decode_body: false
      )

    {status, Jason.decode!(answer)}
  end

  defp nonce, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  # ---------------------------------------------------------------------------
  # Reading what happened
  # ---------------------------------------------------------------------------

  # A chat of the stub's: it reads none of the request but answers it
  # whole.
  defp chat do
    %{
      "function" => "model:chat/chat@1.0.0#chat",
      "args" => %{"request" => %{"model" => "step-stub", "messages" => []}}
    }
  end

  defp row(id), do: Arca.Repo.get!(Arca.Schemas.Execution, id)

  # The worker watch `watch`'s view of worker `id`.
  defp watch_seen(watch, id), do: get_in(:sys.get_state(watch), [:seen, id])

  # The runner that claimed the run's attempt, as its host calls present it.
  defp runner_of(ctx, id),
    do: Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id).claimed_by

  # The attempt of the run's current attempt row.
  defp attempt_of(ctx, id),
    do: Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id).attempt

  # Whether the runtime reported `runner`'s exit over the wire, naming
  # `attempt` when one is given.
  defp reported_exit?(runner, attempt \\ nil) do
    Enum.any?(TwoServices.calls(), fn
      %{callback: :runner_exited, args: %{"runner" => ^runner, "attempts" => attempts}} ->
        is_nil(attempt) or wire(attempt) in attempts

      _other ->
        false
    end)
  end

  defp children_of(parent_id),
    do: from(e in Arca.Schemas.Execution, where: e.parent_execution_id == ^parent_id)

  defp live_events do
    receive do
      %Cyfr.Bus.ExecutionEvent{} = event -> [Cyfr.Bus.ExecutionEvent.event(event) | live_events()]
    after
      200 -> []
    end
  end

  defp delta_texts(events) do
    for %{type: "emit", data: %{"type" => "text.delta", "text" => text}} <- events, do: text
  end

  defp event_rows(ctx, id) do
    {:ok, rows} = Arca.ExecutionEvents.since(Sanctum.Context.actor(ctx), id, 0)
    Enum.map(rows, &%{type: &1.type, data: Arca.ExecutionEvents.data(&1)})
  end

  defp refute_unmasked(term, secrets) do
    text =
      if is_binary(term),
        do: term,
        else: inspect(term, limit: :infinity, printable_limit: :infinity)

    for secret <- secrets do
      refute text =~ secret, "#{inspect(secret)} left the run unmasked in: #{text}"
    end
  end

  # An attempt of the suite's CYFR as the worker names it.
  defp wire(attempt), do: Prima.Instance.Wire.encode(Arca.Test.SuiteBoot.instance(), attempt)
end
