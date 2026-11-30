# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.StartRefusalTest do
  @moduledoc """
  A worker service whose keeper starts no runner refuses a start `503`
  `unavailable` with its sentence, which names what the deployment lacks
  (`writable-cgroups=true`): it started nothing, so dispatch closes the run
  failed with that sentence and reconciles nothing. A start whose answer is
  lost may have started the run, so dispatch reconciles against the
  attempt: with no runner attached it closes the run failed as a start the
  worker did not answer. The row and the caller's result tell the two
  apart. A start refused for room, `503` `no_memory` with what holds the
  memory, closes the run failed with that one sentence alone
  (`Prima.LocusPool.refusal_sentence/1`). (A lost start whose runner did attach keeps the run:
  `Cyfr.Test.ScriptedWorkerTest` and `Cyfr.TwoWorkersTest`.)

  The worker service is a stub listener that answers `status` as a
  refusing runtime does and `start` as the case needs; the sentence is
  `tests/fixtures/worker_api.json`'s keeper refusal for
  `memory_unavailable`, which the Go runtime's own tests show it answering
  a start with.
  """

  use ExUnit.Case, async: false

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.WorkerWire

  @vectors_path Path.expand("../../../../tests/fixtures/worker_api.json", __DIR__)
  @external_resource @vectors_path

  # The runtime's refusal of a start when its keeper cannot bound a runner,
  # as the vector's `keeper_refusals` hold it.
  @refusal (case Enum.find(
                   Jason.decode!(File.read!(@vectors_path))["keeper_refusals"],
                   &(&1["code"] == "memory_unavailable")
                 ) do
              %{"reason" => reason, "message" => message} -> %{reason: reason, message: message}
            end)

  @service "wrk_refusing"
  @node "r:local.start-refusal"
  @ref "r:local.start-refusal:0.1.0"

  defmodule Stub do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: Map.new(opts)

    @impl true
    def call(conn, opts) do
      {:ok, _body, conn} = read_body(conn)
      send(opts.test, {:request, conn.request_path})

      case {conn.request_path, opts} do
        {"/worker/v1/status", _} -> json(conn, 200, WorkerWire.ok(opts.status))
        {"/worker/v1/start", %{start: :lost}} -> send_resp(conn, 200, "")
        {"/worker/v1/start", %{start: {status, answer}}} -> json(conn, status, answer)
        {"/worker/v1/kill", _} -> json(conn, 200, WorkerWire.error(:not_found))
      end
    end

    defp json(conn, status, answer) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(answer))
    end
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "start_refusal_#{System.unique_integer([:positive])}")

    previous =
      Map.new([arca: :base_path, cyfr: :locus_runtime_workers], fn {app, key} ->
        {{app, key}, Application.get_env(app, key)}
      end)

    Application.put_env(:arca, :base_path, test_path)

    on_exit(fn ->
      File.rm_rf!(test_path)

      for {{app, key}, value} <- previous do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end
    end)

    ctx = Sanctum.TestContext.local(:api)

    {:ok, _component} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: "start-refusal",
          version: "0.1.0",
          description: "A reagent no worker service starts"
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    {:ok, ctx: ctx, refusal: @refusal}
  end

  defp serve!(start, refusal) do
    status = %{
      service: @service,
      boot: "boot_refusing",
      runners: %{fresh: 0, idle: 0, busy: 0, tainted: 0},
      attempts: [],
      memory_bytes: 402_653_184,
      refusal: refusal
    }

    pid =
      start_supervised!(
        {Bandit,
         plug: {Stub, test: self(), start: start, status: status},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    endpoint = %{id: @service, url: "http://127.0.0.1:#{port}", components: nil}
    Application.put_env(:cyfr, :locus_runtime_workers, [endpoint])
    endpoint
  end

  defp authority do
    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @node => %{
            "limits" => %{
              "timeout" => "1m",
              "max_memory_bytes" => 67_108_864,
              "max_request_size" => 1_048_576,
              "max_response_size" => 5_242_880,
              "rate_limit" => %{"requests" => 100, "window" => "1m"},
              "max_concurrent_tasks" => 1,
              "batch_timeout" => "1m"
            },
            "edges" => %{"@ingress" => %{}}
          }
        }
      })

    profile = %{
      profile_id: "prof-start-refusal",
      consent_id: "consent-start-refusal",
      source_ref: @node,
      kind: :owner,
      invoke_mode: :open_inert,
      activation: %{@node => "sha256:act-start-refusal"}
    }

    {:ok, authority} =
      Authority.root(profile, blob, ceiling: Sanctum.Policy.Ceiling.platform_ceiling())

    authority
  end

  defp run(ctx) do
    id = Prima.UUID7.execution_id()

    result =
      Opus.Dispatch.run(ctx, @ref, %{"function" => "api#run", "args" => %{}},
        authority: authority(),
        execution_id: id
      )

    {result, Arca.Repo.get!(Arca.Schemas.Execution, id), id}
  end

  @tag :capture_log
  test "a start refused 503 closes the run failed with the worker's sentence, reconciling nothing",
       %{ctx: ctx, refusal: refusal} do
    assert refusal.message =~ "writable-cgroups=true"
    serve!({503, WorkerWire.error(:unavailable, %{"message" => refusal.message})}, refusal)

    {result, row, id} = run(ctx)

    sentence = "the execution worker refused the start: " <> refusal.message
    assert result == {:error, sentence}
    assert row.status == "failed"
    assert row.error_message == sentence

    # One start, and nothing claimed: no runner was given the run.
    assert_received {:request, "/worker/v1/start"}
    refute_received {:request, "/worker/v1/start"}

    assert %{claimed_by: nil, state: state} =
             Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id)

    refute state == "running"
  end

  @tag :capture_log
  test "a start refused for room closes the run failed with the one sentence of what holds it, and nothing else",
       %{ctx: ctx, refusal: refusal} do
    # A runner's place is no one's until its work is assigned, so what the
    # keeper says holds the memory names nobody's work as the person's own:
    # all of it is one sum, and the sentence says it is work under way.
    held = %{
      "need" => Prima.LocusPool.allowance_bytes(:runner),
      "free" => 8_388_608,
      "mine" => [],
      "others_bytes" => 2_147_483_648
    }

    serve!({503, WorkerWire.error(:no_memory, %{"held" => held})}, refusal)

    {result, row, id} = run(ctx)

    sentence =
      "This CYFR has not enough memory free. Work under way uses 2.0 GB. Wait, or try again later."

    assert result == {:error, sentence}
    assert row.status == "failed"
    assert row.error_message == sentence

    assert_received {:request, "/worker/v1/start"}
    refute_received {:request, "/worker/v1/start"}
    assert %{claimed_by: nil} = Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id)
  end

  @tag :capture_log
  test "a 503 for room whose held does not read is a lost start, not a refusal",
       %{ctx: ctx, refusal: refusal} do
    serve!({503, WorkerWire.error(:no_memory, %{"held" => %{"need" => 1}})}, refusal)

    {result, row, _id} = run(ctx)

    assert result == {:error, "the execution worker did not answer the start"}
    assert row.error_message == "the execution worker did not answer the start"
  end

  @tag :capture_log
  test "a start whose answer is lost is reconciled, and ends as a start the worker did not answer",
       %{ctx: ctx, refusal: refusal} do
    serve!(:lost, refusal)

    {result, row, id} = run(ctx)

    sentence = "the execution worker did not answer the start"
    assert result == {:error, sentence}
    assert row.status == "failed"
    assert row.error_message == sentence
    refute row.error_message =~ "refused"

    assert_received {:request, "/worker/v1/start"}
    refute_received {:request, "/worker/v1/start"}
    assert %{claimed_by: nil} = Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id)
  end

  @tag :capture_log
  test "a 503 with no sentence is a lost start, not a refusal", %{ctx: ctx, refusal: refusal} do
    serve!({503, WorkerWire.error(:unavailable)}, refusal)

    {result, row, _id} = run(ctx)

    assert result == {:error, "the execution worker did not answer the start"}
    assert row.error_message == "the execution worker did not answer the start"
  end
end
