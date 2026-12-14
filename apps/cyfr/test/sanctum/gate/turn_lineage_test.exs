# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.TurnLineageTest do
  @moduledoc """
  A turn's call at the gate: admitted only while the turn the host's
  lineage names runs at its fence under the athanor generation it was
  admitted at, by its person's own rights, holding one of the turn's
  places; its keys stamped by the host and never by the guest, naming
  nothing of a run, and none of them carried to an outside server, which
  it reaches only at the revision it was offered under.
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
    {:ok, ctx: ctx, lineage: running_turn!(ctx)}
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

  defp turn(ctx, args, lineage) do
    Catalog.with_providers([Probe.Typed], fn ->
      Sanctum.Gate.call_in_turn("typed_probe", Sanctum.Context.enter_guest(ctx), args,
        lineage: lineage
      )
    end)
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
       %{ctx: ctx, lineage: lineage} do
    forged = %{
      "action" => "empty",
      "turn_id" => "turn_forged",
      "fence" => lineage.fence + 7,
      "step_id" => "step_forged"
    }

    assert {:ok, received} = turn(ctx, forged, lineage)
    assert received["turn_id"] == lineage.turn_id
    assert received["fence"] == lineage.fence
    assert received["step_id"] == lineage.step_id
    assert received["thread_id"] == lineage.thread_id
    # A turn's call names no run, and so no attempt to charge.
    refute Map.has_key?(received, "parent_execution_id")
    refute Map.has_key?(received, "attempt")
  end

  test "a lineage a guest put in the arguments admits nothing and never reaches the provider",
       %{ctx: ctx, lineage: lineage} do
    guest = %{
      "action" => "empty",
      "turn_id" => lineage.turn_id,
      "fence" => lineage.fence,
      "step_id" => lineage.step_id,
      "thread_id" => lineage.thread_id
    }

    # With no host lineage it is refused at admission: no handler ran.
    assert {:error, %Refusal{stage: :admission, reason: {:invalid_argument, _}}} =
             turn(ctx, guest, nil)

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

  test "a turn that ended admits nothing", %{ctx: ctx, lineage: lineage} do
    turn!(lineage, set: [status: "completed"])

    assert {:error, %Refusal{stage: :admission, reason: :archived}} =
             turn(ctx, %{"action" => "empty"}, lineage)
  end

  test "a turn whose fence moved admits nothing at the old fence", %{ctx: ctx, lineage: lineage} do
    turn!(lineage, inc: [fence: 1])

    assert {:error, %Refusal{stage: :admission, reason: :archived}} =
             turn(ctx, %{"action" => "empty"}, lineage)

    assert {:ok, %{"fence" => moved}} =
             turn(ctx, %{"action" => "empty"}, %{lineage | fence: lineage.fence + 1})

    assert moved == lineage.fence + 1
  end

  test "a turn admitted before an archive and a reopen admits nothing, though its athanor " <>
         "reads active",
       %{ctx: ctx, lineage: lineage} do
    Arca.Test.Actor.archive!(ctx.athanor_id)
    assert %{status: "active"} = Arca.Test.Actor.reopen!(ctx.athanor_id)

    assert {:error, %Refusal{stage: :admission, reason: :archived}} =
             turn(ctx, %{"action" => "empty"}, lineage)
  end

  test "a turn is its person's: another person of the same athanor naming it admits nothing",
       %{ctx: ctx, lineage: lineage} do
    other = %{ctx | user_id: "local|local|other", namespace: "other"}

    assert {:error, %Refusal{stage: :admission, reason: :archived}} =
             turn(other, %{"action" => "empty"}, lineage)

    assert {:ok, _received} = turn(ctx, %{"action" => "empty"}, lineage)
  end

  test "a call is its person's to make: one the person may not make is refused, whatever the " <>
         "turn runs, and the gate reads no list of what the member was offered",
       %{ctx: ctx, lineage: lineage} do
    args = %{"action" => "admin_echo", "secret" => "s"}
    assert {:ok, %{"secret" => "s"}} = turn(ctx, args, lineage)

    assert {:error, %Refusal{stage: :admission, reason: {:missing_permission, :admin}}} =
             turn(%{ctx | permissions: MapSet.new([:execute])}, args, lineage)
  end

  test "a turn's lineage names a turn and nothing of a run: a run it names is dropped, never " <>
         "its parent, its root or its attempt, and that run is neither read nor cancelled",
       %{ctx: ctx, lineage: lineage} do
    run = Cyfr.Test.AttemptFixtures.lineage!(ctx)

    mixed =
      Map.merge(lineage, %{
        parent_execution_id: run.parent_execution_id,
        root_execution_id: run.parent_execution_id,
        attempt: run.attempt
      })

    assert {:ok, received} = turn(ctx, %{"action" => "empty"}, mixed)
    assert received["turn_id"] == lineage.turn_id

    for key <- ~w(parent_execution_id root_execution_id attempt),
        do: refute(Map.has_key?(received, key), key)

    guest = Sanctum.Context.enter_guest(ctx)

    for action <- ~w(logs cancel) do
      assert {:error, _refused} =
               Sanctum.Gate.call_in_turn(
                 "execution",
                 guest,
                 %{"action" => action, "execution_id" => run.parent_execution_id},
                 lineage: mixed
               )
    end

    assert Arca.Repo.get!(Arca.Schemas.Execution, run.parent_execution_id).status == "running"
  end

  defmodule Held do
    @moduledoc false
    @behaviour Prima.Provider

    alias Prima.Operation

    def service, do: "probe"

    def tools do
      [
        Operation.tool(
          for action <- ~w(hold raise) do
            Operation.new("turn_place_probe", action, "Turn place probe", [],
              kind: :read,
              planes: [:in_chain]
            )
          end
        )
      ]
    end

    def handle(_tool, _ctx, %{"action" => "raise"}), do: raise("boom from provider")

    def handle(_tool, _ctx, %{"action" => "hold"}) do
      send(:turn_place_observer, {:held, self()})

      receive do
        :release -> {:ok, %{}}
      end
    end
  end

  # The probe's call, under the catalog the test installed around it.
  defp held(ctx, action, lineage) do
    Sanctum.Gate.call_in_turn(
      "turn_place_probe",
      Sanctum.Context.enter_guest(ctx),
      %{"action" => action},
      lineage: lineage
    )
  end

  # A call held in flight by a caller of its own, and the handler that
  # holds it.
  defp hold!(ctx, lineage) do
    caller = spawn(fn -> held(ctx, "hold", lineage) end)
    assert_receive {:held, handler}, 5_000
    {caller, handler}
  end

  describe "a turn's places" do
    setup do
      Process.register(self(), :turn_place_observer)
      :ok
    end

    test "count to the one limit under the turn and fence the gate verified: one more is " <>
           "refused, a takeover at a new fence counts afresh, and a caller's death gives its " <>
           "place back",
         %{ctx: ctx, lineage: lineage} do
      Catalog.with_providers([Probe.Typed, Held], fn -> places(ctx, lineage) end)
    end

    test "a run's budget takes no place of a turn, whatever its id spells",
         %{ctx: ctx, lineage: lineage} do
      spelled = "turn:" <> lineage.turn_id <> "@" <> Integer.to_string(lineage.fence)
      budget = %Prima.Authority.Budget{id: spelled, cap: Prima.TurnStep.in_flight() * 2}
      authority = %{run_authority() | budget: budget}
      keys = for n <- 1..Prima.TurnStep.in_flight(), do: "chg_spelled_#{n}"

      on_exit(fn ->
        for key <- keys, do: Sanctum.Authority.release_invoke(ctx.instance, spelled, key)
      end)

      for key <- keys,
          do: assert(:ok = Sanctum.Authority.guarded_acquire_invoke(ctx.instance, authority, key))

      assert {:ok, _} = turn(ctx, %{"action" => "empty"}, lineage)
    end

    test "every end of a call gives its place back: an answer, a refusal at admission and a " <>
           "handler that crashed",
         %{ctx: ctx, lineage: lineage} do
      Catalog.with_providers([Probe.Typed, Held], fn -> ends(ctx, lineage) end)
    end
  end

  defp places(ctx, lineage) do
    holders = for _ <- 1..Prima.TurnStep.in_flight(), do: hold!(ctx, lineage)

    on_exit(fn ->
      for {caller, handler} <- holders do
        send(handler, :release)
        Process.exit(caller, :kill)
      end
    end)

    assert {:error,
            %Refusal{stage: :admission, reason: {:invoke_denied, :invoke_budget_exhausted}}} =
             turn(ctx, %{"action" => "empty"}, lineage)

    # Another turn of the same person counts none of these.
    other = running_turn!(ctx)
    assert {:ok, _} = turn(ctx, %{"action" => "empty"}, other)

    # The turn taken over runs at a new fence, whose places are its own.
    turn!(lineage, inc: [fence: 1])
    moved = %{lineage | fence: lineage.fence + 1}
    assert {:ok, _} = turn(ctx, %{"action" => "empty"}, moved)
    turn!(lineage, inc: [fence: -1])

    # A caller that dies gives its place back.
    [{caller, _handler} | _] = holders
    ref = Process.monitor(caller)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}

    assert eventually(fn -> match?({:ok, _}, turn(ctx, %{"action" => "empty"}, lineage)) end)
  end

  defp ends(ctx, lineage) do
    for _ <- 1..(Prima.TurnStep.in_flight() + 1) do
      assert {:ok, _} = turn(ctx, %{"action" => "empty"}, lineage)

      assert {:error, %Refusal{reason: {:missing_permission, :admin}}} =
               turn(
                 %{ctx | permissions: MapSet.new([:execute])},
                 %{"action" => "admin_echo"},
                 lineage
               )

      assert {:error, {:uncertain, _}} = held(ctx, "raise", lineage)
    end

    {caller, handler} = hold!(ctx, lineage)
    send(handler, :release)
    ref = Process.monitor(caller)
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 5_000
  end

  # The guard gives a dead holder's place back off the caller's process:
  # asked again until it has, within a bound.
  defp eventually(check, tries \\ 50) do
    cond do
      check.() ->
        true

      tries == 0 ->
        false

      true ->
        # sleep-ok: polls the guard's give-back of a dead holder's place, bounded by tries
        Process.sleep(20)
        eventually(check, tries - 1)
    end
  end

  describe "an outside server" do
    setup do
      stub = HTTPStub.open()
      {:ok, stub: stub, url: "http://127.0.0.1:#{stub.port}/mcp"}
    end

    test "is reached at the revision the call was offered under, and at no other: a server " <>
           "changed since, or a call naming no revision, is refused by the server's owner",
         %{ctx: ctx, stub: stub, url: url, lineage: lineage} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, _} = Arca.ConnectionStorage.insert(actor, %{cap: 0, name: "upstream", url: url})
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
              send(test, :tools_call)
              %{"content" => [%{"type" => "text", "text" => "ok"}]}
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})
        )
      end)

      on_exit(fn ->
        Opus.ToolServers.ServerSupervisor.stop(
          Arca.Test.SuiteBoot.instance(),
          "upstream",
          ctx.athanor_id
        )
      end)

      {:ok, row} = Sanctum.Proxy.impl!().server_row(ctx, "upstream")
      {:ok, offered} = Sanctum.ToolServerDigest.from_server(row)
      guest = Sanctum.Context.enter_guest(ctx)

      call = fn opts ->
        Sanctum.Gate.call_in_turn(
          "upstream:probe",
          guest,
          %{"q" => 1},
          [lineage: lineage] ++ opts
        )
      end

      assert {:ok, %{"content" => [_]}} = call.(server_digest: offered)
      assert_received :tools_call

      assert {:error, %Refusal{stage: :admission, reason: {:server_moved, "upstream"}}} =
               call.([])

      refute_received :tools_call

      {:ok, _} = Arca.ConnectionStorage.update(actor, "upstream", %{url: url <> "?moved=1"})

      assert {:error,
              %Refusal{
                stage: :admission,
                class: :conflict,
                reason: {:server_moved, "upstream"},
                message: message
              }} = call.(server_digest: offered)

      assert message =~ "Server 'upstream' changed since its tools were read"
      refute_received :tools_call
    end

    test "a turn's listing names each CYFR tool by its in-chain actions alone, and the " <>
           "person's outside tools as their servers list them",
         %{ctx: ctx, stub: stub, url: url, lineage: lineage} do
      actor = Sanctum.Context.actor(ctx)
      # The athanor's listing of outside tools is cached: read again once
      # the server is written, as its provider has it read, and after.
      on_exit(fn -> Opus.ToolServers.Proxy.invalidate_external_tools_cache(ctx) end)
      {:ok, _} = Arca.ConnectionStorage.insert(actor, %{cap: 0, name: "upstream", url: url})
      :ok = Opus.ToolServers.Proxy.invalidate_external_tools_cache(ctx)

      HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)

        result =
          case body["method"] do
            "server/discover" ->
              %{"capabilities" => %{"tools" => %{}}}

            "tools/list" ->
              %{
                "tools" => [
                  %{
                    "name" => "probe",
                    "description" => "the server's own words",
                    "inputSchema" => %{"type" => "object"}
                  }
                ]
              }
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})
        )
      end)

      on_exit(fn ->
        Opus.ToolServers.ServerSupervisor.stop(
          Arca.Test.SuiteBoot.instance(),
          "upstream",
          ctx.athanor_id
        )
      end)

      assert {:ok, %{tools: listed}} =
               Sanctum.Gate.call_in_turn(
                 "tools",
                 Sanctum.Context.enter_guest(ctx),
                 %{"action" => "list"},
                 lineage: lineage
               )

      {internal, outside} = Enum.split_with(listed, &(not String.contains?(&1["name"], ":")))

      in_chain =
        for tool <- Catalog.list_tools(),
            %{action: action, planes: planes} <- tool.operations,
            :in_chain in planes,
            into: MapSet.new(),
            do: tool.name <> "." <> action

      listed_actions =
        for tool <- internal,
            action <- Map.keys(tool["annotations"].actions),
            do: tool["name"] <> "." <> action

      assert listed_actions != []
      assert Enum.all?(listed_actions, &MapSet.member?(in_chain, &1))

      # What the person's own listing names of the external plane alone,
      # the turn's does not.
      {:ok, %{tools: theirs}} = Sanctum.Gate.call_external("tools", ctx, %{"action" => "list"})

      external_only =
        for %{"name" => name} = tool <- theirs,
            not String.contains?(name, ":"),
            action <- Map.keys(tool["annotations"].actions),
            not MapSet.member?(in_chain, name <> "." <> action),
            do: name <> "." <> action

      assert "system.notify" in external_only
      assert listed_actions -- external_only == listed_actions

      assert [%{"name" => "upstream:probe", "description" => description}] = outside
      assert description =~ "the server's own words"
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

      # The arguments as the gate hands them to the proxy: a run's lineage
      # and a turn's keys beside it.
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

      assert {:ok, target} = Opus.ToolServers.Proxy.resolve("upstream:probe", ctx, :in_chain)

      assert {:ok, %{"content" => [_]}} =
               Opus.ToolServers.Proxy.dispatch(target, ctx, args, :in_chain)

      assert_received {:tools_call, %{"params" => %{"name" => "probe", "arguments" => sent}}}
      assert sent == %{"q" => 1}

      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "upstream",
        ctx.athanor_id
      )
    end
  end
end
