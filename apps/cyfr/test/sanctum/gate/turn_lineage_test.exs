# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.TurnLineageTest do
  @moduledoc """
  A turn's call at the gate: admitted only while the turn the host's
  lineage names runs at its fence under the athanor generation it was
  admitted at, its keys stamped by the host and never by the guest, and
  none of them carried to an outside server.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Cyfr.Test.HTTPStub
  alias Prima.Refusal
  alias Sanctum.{Catalog, Gate.Probe}

  @turn_keys ~w(turn_id fence step_id)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    ctx = Sanctum.TestContext.local(:api)
    authority = Prima.Authority.turn("agent:local.aqua", ["typed_probe.empty"], [], :automatic)
    {:ok, ctx: ctx, authority: authority, lineage: running_turn!(ctx)}
  end

  # A turn of the context's person running at its fence under the
  # athanor's current generation, and the lineage the host stamps on its
  # calls.
  defp running_turn!(ctx) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "hello"},
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

    {1, _} =
      Arca.Repo.update_all(
        from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [status: "running", athanor_generation: grant.generation]
      )

    %{turn_id: turn.id, fence: turn.fence, step_id: "step_host", thread_id: thread.id}
  end

  defp chain(ctx, args, authority, lineage) do
    Catalog.with_providers([Probe.Typed], fn ->
      Sanctum.Gate.call_in_chain(
        "typed_probe",
        Sanctum.Context.enter_guest(ctx),
        args,
        authority,
        lineage: lineage
      )
    end)
  end

  defp turn!(lineage, sets) do
    {1, _} =
      Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^lineage.turn_id), sets)
  end

  test "a turn's call is admitted while the turn runs at its fence under its stamp, and the " <>
         "provider receives the host's keys, never the guest's",
       %{ctx: ctx, authority: authority, lineage: lineage} do
    forged = %{
      "action" => "empty",
      "turn_id" => "turn_forged",
      "fence" => lineage.fence + 7,
      "step_id" => "step_forged"
    }

    assert {:ok, received} = chain(ctx, forged, authority, lineage)
    assert received["turn_id"] == lineage.turn_id
    assert received["fence"] == lineage.fence
    assert received["step_id"] == lineage.step_id
    assert received["thread_id"] == lineage.thread_id
    # A turn's call names no run, and so no attempt to charge.
    refute Map.has_key?(received, "parent_execution_id")
    refute Map.has_key?(received, "attempt")
  end

  test "a lineage a guest put in the arguments admits nothing and never reaches the provider",
       %{ctx: ctx, authority: authority, lineage: lineage} do
    guest = %{
      "action" => "empty",
      "turn_id" => lineage.turn_id,
      "fence" => lineage.fence,
      "step_id" => lineage.step_id,
      "thread_id" => lineage.thread_id
    }

    # With no host lineage it is refused at admission: no handler ran.
    assert {:error, %Refusal{stage: :admission, reason: {:invalid_argument, _}}} =
             chain(ctx, guest, authority, nil)

    # A reagent run's call carrying it is admitted as the run's, and the
    # provider is handed none of the turn's keys.
    run_authority = run_authority()

    run =
      ctx
      |> Cyfr.Test.AttemptFixtures.lineage!(%{authority: run_authority})
      |> Map.take([:parent_execution_id, :attempt])

    assert {:ok, received} = chain(ctx, guest, run_authority, run)
    assert received["parent_execution_id"] == run.parent_execution_id
    for key <- @turn_keys, do: refute(Map.has_key?(received, key), key)
  end

  # A reagent's root authority granting the probe, as a run's chain holds.
  defp run_authority do
    source = Prima.Test.AuthorityFixtures.caller_ref()

    graph =
      put_in(
        Prima.Test.AuthorityFixtures.graph_map(),
        ["nodes", source, "edges", "@ingress", "tools"],
        ["typed_probe.empty"]
      )

    {:ok, blob} = Prima.Authority.Blob.parse(graph)

    {:ok, authority} =
      Prima.Authority.root(Prima.Test.AuthorityFixtures.spec(), blob,
        ceiling: Prima.Test.AuthorityFixtures.ceiling()
      )

    authority
  end

  test "a turn that ended admits nothing", %{ctx: ctx, authority: authority, lineage: lineage} do
    turn!(lineage, set: [status: "completed"])

    assert {:error, %Refusal{stage: :admission, reason: :archived}} =
             chain(ctx, %{"action" => "empty"}, authority, lineage)
  end

  test "a turn whose fence moved admits nothing at the old fence", %{
    ctx: ctx,
    authority: authority,
    lineage: lineage
  } do
    turn!(lineage, inc: [fence: 1])

    assert {:error, %Refusal{stage: :admission, reason: :archived}} =
             chain(ctx, %{"action" => "empty"}, authority, lineage)

    assert {:ok, %{"fence" => moved}} =
             chain(ctx, %{"action" => "empty"}, authority, %{lineage | fence: lineage.fence + 1})

    assert moved == lineage.fence + 1
  end

  test "a turn admitted before an archive and a reopen admits nothing, though its athanor " <>
         "reads active",
       %{ctx: ctx, authority: authority, lineage: lineage} do
    Arca.Test.Actor.archive!(ctx.athanor_id)
    assert %{status: "active"} = Arca.Test.Actor.reopen!(ctx.athanor_id)

    assert {:error, %Refusal{stage: :admission, reason: :archived}} =
             chain(ctx, %{"action" => "empty"}, authority, lineage)
  end

  describe "an outside server" do
    setup do
      stub = HTTPStub.open()
      {:ok, stub: stub, url: "http://127.0.0.1:#{stub.port}/mcp"}
    end

    test "receives none of the turn's keys", %{ctx: ctx, stub: stub, url: url, lineage: lineage} do
      assert @turn_keys -- Sanctum.Proxy.host_stamped() == []

      {:ok, _} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "upstream",
          url: url
        })

      test = self()

      HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)

        result =
          case body["method"] do
            "server/discover" ->
              %{"capabilities" => %{"tools" => %{}}}

            "tools/list" ->
              %{"tools" => [%{"name" => "probe", "inputSchema" => %{"type" => "object"}}]}

            "tools/call" ->
              send(test, {:tools_call, body})
              %{"content" => [%{"type" => "text", "text" => "ok"}]}
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})
        )
      end)

      # The arguments as the gate hands them to the proxy: a run's lineage,
      # which admits the call's row, and a turn's keys beside it.
      run = Cyfr.Test.AttemptFixtures.lineage!(ctx)

      args = %{
        "q" => 1,
        "parent_execution_id" => run.parent_execution_id,
        "root_execution_id" => run.root_execution_id,
        "attempt" => run.attempt,
        "turn_id" => lineage.turn_id,
        "fence" => lineage.fence,
        "step_id" => lineage.step_id
      }

      assert {:ok, target} = Emissary.External.Proxy.resolve("upstream:probe", ctx, :in_chain)

      assert {:ok, %{"content" => [_]}} =
               Emissary.External.Proxy.dispatch(target, ctx, args, :in_chain, [])

      assert_received {:tools_call, %{"params" => %{"name" => "probe", "arguments" => sent}}}
      assert sent == %{"q" => 1}

      Emissary.External.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "upstream",
        ctx.athanor_id
      )
    end
  end
end
