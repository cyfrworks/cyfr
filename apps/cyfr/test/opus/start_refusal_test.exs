# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.StartRefusalTest do
  @moduledoc """
  A worker service whose keeper starts no runner refuses a start `503`
  `unavailable` with the keeper's refusal, its reason and its sentence: it
  started nothing, so dispatch closes the run failed and reconciles
  nothing. The person reads CYFR's words for the reason, the same a run
  refused after its start says (`Prima.WorkerAPI.runner_refusal/1`): every
  runner at work (`capacity`) reads that the machine is full, with no
  count, and a keeper that cannot bound a runner reads so without the
  operator's remedy. A reason CYFR has no words for keeps the service's
  sentence. A start whose answer is lost may have started the run, so
  dispatch reconciles against the attempt: with no runner attached it
  closes the run failed as a start the worker did not answer. The row and
  the caller's result tell the two apart. A start refused for room, `503`
  `no_memory` with what holds the memory, closes the run failed with that
  one sentence alone (`Prima.LocusPool.refusal_sentence/1`). (A lost start
  whose runner did attach keeps the run: `Cyfr.Test.ScriptedWorkerTest`
  and `Cyfr.TwoWorkersTest`.)

  The worker service is a stub listener that answers `status` as a
  refusing runtime does and `start` as the case needs; each refused start
  is `tests/fixtures/worker_api.json`'s `503` for a keeper refusal, which
  the Go runtime's own tests show it answering a start with.
  """

  use ExUnit.Case, async: false

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Prima.WorkerWire

  @vectors_path Path.expand("../../../../tests/fixtures/worker_api.json", __DIR__)
  @external_resource @vectors_path

  # The keeper's refusals as the vector holds them, each with the `503` a
  # start refused for it is answered.
  @keeper_refusals Map.new(
                     Jason.decode!(File.read!(@vectors_path))["keeper_refusals"],
                     &{&1["code"], &1}
                   )

  # The runtime's refusal when its keeper cannot bound a runner, which the
  # stub's status carries.
  @refusal (case @keeper_refusals["memory_unavailable"] do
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
      Map.new([arca: :test_storage, cyfr: :locus_runtime_workers], fn {app, key} ->
        {{app, key}, Application.get_env(app, key)}
      end)

    Application.put_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)

      for {{app, key}, value} <- previous do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end
    end)

    ctx = Sanctum.TestContext.local(:api)

    {:ok, _entry} =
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

  # The 503 a start refused for the keeper's refusal of `code` is answered.
  defp refused(code), do: {503, Jason.decode!(@keeper_refusals[code]["answer"])}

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
    endpoint = %{id: @service, url: "http://127.0.0.1:#{port}", reagents: nil}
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
              "max_concurrent_tasks" => 1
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
  test "a start refused for want of a runner closes the run with CYFR's words, as a run " <>
         "refused after its start does, and reconciles nothing",
       %{ctx: ctx, refusal: refusal} do
    serve!(refused("capacity"), refusal)

    {result, row, id} = run(ctx)

    sentence =
      "Nothing ran: the machine that would run it is already running as many runs at once " <>
        "as it can. Try again shortly."

    assert sentence == Prima.WorkerAPI.runner_refusal("capacity")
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
  test "a start refused by a keeper that cannot bound a runner reads CYFR's words, not the " <>
         "operator's remedy",
       %{ctx: ctx, refusal: refusal} do
    assert refusal.message =~ "writable-cgroups=true"
    serve!(refused("memory_unavailable"), refusal)

    {result, row, _id} = run(ctx)

    sentence = "Nothing ran: its memory and CPU could not be bounded where it would run."
    assert result == {:error, sentence}
    assert row.error_message == sentence
    refute row.error_message =~ "writable-cgroups"
  end

  @tag :capture_log
  test "a start refused for a reason CYFR has no words for keeps the worker's sentence",
       %{ctx: ctx, refusal: refusal} do
    %{"reason" => "refused", "message" => message} = @keeper_refusals[""]
    serve!(refused(""), refusal)

    {result, row, _id} = run(ctx)

    sentence = "the execution worker refused the start: " <> message
    assert result == {:error, sentence}
    assert row.error_message == sentence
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
  test "a 503 with no refusal is a lost start, not a refusal", %{ctx: ctx, refusal: refusal} do
    serve!({503, WorkerWire.error(:unavailable)}, refusal)

    {result, row, _id} = run(ctx)

    assert result == {:error, "the execution worker did not answer the start"}
    assert row.error_message == "the execution worker did not answer the start"
  end
end
