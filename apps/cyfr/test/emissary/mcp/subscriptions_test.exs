# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.MCP.SubscriptionsTest do
  @moduledoc """
  `subscriptions/listen` acknowledges only what it can deliver.

  The temptation with this RPC is to accept every notification type a client
  asks for and quietly never send some of them. That is worse than refusing:
  a client waiting on `resourcesListChanged` cannot tell "nothing changed" from
  "nobody is watching", so it waits forever and reports nothing wrong.
  """
  use ExUnit.Case, async: false

  alias Emissary.MCP.Subscriptions
  alias Sanctum.Context

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  describe "listen/2 acknowledges the honourable subset" do
    test "tools/list changes are real, so they are acknowledged", %{ctx: ctx} do
      assert {:ok, %{"toolsListChanged" => true}, [_, _]} =
               Subscriptions.listen(ctx, %{"toolsListChanged" => true})
    end

    test "types with no change feed are dropped, not accepted", %{ctx: ctx} do
      assert {:ok, acknowledged, _grants} =
               Subscriptions.listen(ctx, %{
                 "promptsListChanged" => true,
                 "resourcesListChanged" => true,
                 "resourceSubscriptions" => ["arca://files/x"]
               })

      assert acknowledged == %{}
    end

    test "a partial request is honoured in part", %{ctx: ctx} do
      assert {:ok, acknowledged, _grants} =
               Subscriptions.listen(ctx, %{
                 "toolsListChanged" => true,
                 "resourcesListChanged" => true
               })

      assert acknowledged == %{"toolsListChanged" => true}
    end

    test "an empty or absent filter subscribes to nothing", %{ctx: ctx} do
      assert {:ok, %{}, []} = Subscriptions.listen(ctx, %{})
      assert {:ok, %{}, []} = Subscriptions.listen(ctx, nil)
    end

    # Only a JSON `true` is an opt-in. Treating a truthy-looking value as consent
    # would have the server pushing to a client that never asked.
    test "only true opts in", %{ctx: ctx} do
      for value <- [false, nil, "true", 1] do
        assert {:ok, %{}, []} = Subscriptions.listen(ctx, %{"toolsListChanged" => value})
      end
    end
  end

  describe "the stream carries only what was subscribed" do
    test "a connection's write and a program's write each become tools/list_changed", %{
      ctx: ctx
    } do
      {:ok, _, _} = Subscriptions.listen(ctx, %{"toolsListChanged" => true})

      actor = Context.actor(ctx)

      # What a connection's write publishes (`Emissary.External.Provider`).
      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.connections(actor),
          Cyfr.Bus.Connections.new(actor, :changed)
        )

      assert_receive %Cyfr.Bus.Connections{kind: :changed} = connection, 500

      assert {:ok, "notifications/tools/list_changed", %{}} =
               Subscriptions.notification_for(connection)

      # What a program's write publishes (`Opus.Programs.Operations`).
      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.program_rows(actor),
          Cyfr.Bus.ProgramRows.new(actor, :changed)
        )

      assert_receive %Cyfr.Bus.ProgramRows{kind: :changed} = program, 500

      assert {:ok, "notifications/tools/list_changed", %{}} =
               Subscriptions.notification_for(program)
    end

    # Filtering at translation rather than at subscribe time: a topic that grows
    # a second message type cannot start leaking it to a subscriber who asked
    # for something else.
    test "an unrecognised message is ignored rather than forwarded" do
      assert Subscriptions.notification_for(:something_else) == :ignore
      assert Subscriptions.notification_for({:progress, %{}}) == :ignore

      progress =
        Cyfr.Bus.Progress.new(
          Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), "ath_1"),
          {:pull, "p1"},
          phase: :pulling
        )

      assert Subscriptions.notification_for(progress) == :ignore
    end
  end

  describe "admission" do
    import Ecto.Query, only: [from: 2]

    defp decisions(request_id),
      do: Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.request_id == ^request_id))

    # What a connection's write and a program's write publish. A local
    # publish reaches every subscriber, this process among them, before it
    # returns.
    defp changed(actor) do
      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.connections(actor),
          Cyfr.Bus.Connections.new(actor, :changed)
        )

      :ok =
        Cyfr.Bus.broadcast(
          actor,
          Cyfr.Bus.program_rows(actor),
          Cyfr.Bus.ProgramRows.new(actor, :changed)
        )
    end

    test "each acknowledged type is one gate decision on each of its declared streams", %{
      ctx: ctx
    } do
      ctx = %{ctx | request_id: Prima.UUID7.request_id()}
      actor = Context.actor(ctx)

      assert {:ok, %{"toolsListChanged" => true}, grants} =
               Subscriptions.listen(ctx, %{"toolsListChanged" => true})

      assert [
               %Prima.StreamGrant{topic: :connections, subject: nil, projection: ["kind"]} =
                 connections,
               %Prima.StreamGrant{topic: :program_rows, subject: nil, projection: ["kind"]} =
                 programs
             ] = Enum.sort_by(grants, & &1.topic)

      assert Cyfr.Bus.granted_topic(actor, connections) == Cyfr.Bus.connections(actor)
      assert Cyfr.Bus.granted_topic(actor, programs) == Cyfr.Bus.program_rows(actor)

      assert [
               %{tool: "stream:connections.changes", admission: "admitted"},
               %{tool: "stream:programs.changes", admission: "admitted"}
             ] = Enum.sort_by(decisions(ctx.request_id), & &1.tool)
    end

    test "nothing requested is nothing admitted", %{ctx: ctx} do
      ctx = %{ctx | request_id: Prima.UUID7.request_id()}
      assert {:ok, %{}, []} = Subscriptions.listen(ctx, %{"promptsListChanged" => true})
      assert decisions(ctx.request_id) == []
    end

    test "a refused open refuses the listen and subscribes to nothing", %{ctx: ctx} do
      ctx = %{ctx | request_id: Prima.UUID7.request_id(), authenticated: false}

      assert {:error, %Prima.Refusal{stage: :admission, class: :unauthenticated}} =
               Subscriptions.listen(ctx, %{"toolsListChanged" => true})

      assert [%{admission: "refused"}] = decisions(ctx.request_id)

      changed(Context.actor(ctx))
      refute_received %Cyfr.Bus.Connections{}
      refute_received %Cyfr.Bus.ProgramRows{}
    end

    test "a guest-planed context is refused", %{ctx: ctx} do
      assert {:error, %Prima.Refusal{class: :forbidden}} =
               Subscriptions.listen(Context.enter_guest(ctx), %{"toolsListChanged" => true})
    end

    test "a credential already ended is refused", %{ctx: ctx} do
      ctx = %{ctx | credential_deadline: DateTime.add(DateTime.utc_now(), -1, :second)}

      assert {:error, %Prima.Refusal{class: :unauthenticated}} =
               Subscriptions.listen(ctx, %{"toolsListChanged" => true})
    end

    test "close ends delivery on the granted topic", %{ctx: ctx} do
      {:ok, _, grants} = Subscriptions.listen(ctx, %{"toolsListChanged" => true})
      :ok = Subscriptions.close(ctx, grants)

      changed(Context.actor(ctx))
      refute_received %Cyfr.Bus.Connections{}
      refute_received %Cyfr.Bus.ProgramRows{}
    end

    test "a reconnect is a new admission with a new grant", %{ctx: ctx} do
      ctx = %{ctx | request_id: Prima.UUID7.request_id()}
      {:ok, _, first} = Subscriptions.listen(ctx, %{"toolsListChanged" => true})
      :ok = Subscriptions.close(ctx, first)
      {:ok, _, second} = Subscriptions.listen(ctx, %{"toolsListChanged" => true})

      assert MapSet.disjoint?(
               MapSet.new(first, & &1.grant_id),
               MapSet.new(second, & &1.grant_id)
             )

      assert length(decisions(ctx.request_id)) == 4
    end
  end

  describe "the grant is enforced" do
    test "the stream lives until the earliest grant's deadline", %{ctx: ctx} do
      now = DateTime.utc_now()
      credential = DateTime.add(now, 5, :second)

      {:ok, _, [_, _] = grants} =
        Subscriptions.listen(%{ctx | credential_deadline: credential}, %{
          "toolsListChanged" => true
        })

      assert Enum.all?(grants, &(&1.deadline == credential))
      assert Subscriptions.remaining_ms(grants, now) == 5_000
      assert Subscriptions.remaining_ms(grants, DateTime.add(now, 10, :second)) == 0
      assert Subscriptions.remaining_ms([], now) == :infinity
    end

    test "a listener that falls too far behind is refused with a typed overflow" do
      assert Subscriptions.backlog() == :ok

      listener =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      for _ <- 1..1_001, do: send(listener, :pending)

      assert {:error,
              %Prima.Refusal{class: :rate_limited, reason: :stream_overflow, message: message}} =
               Subscriptions.backlog(listener)

      assert message =~ "listen again"
      send(listener, :stop)
    end
  end

  describe "tenancy" do
    test "a listener does not receive another tenant's events", %{ctx: ctx} do
      {:ok, _, _} = Subscriptions.listen(ctx, %{"toolsListChanged" => true})

      other = Context.actor(%{ctx | athanor_id: "ath_other"})

      :ok =
        Cyfr.Bus.broadcast(
          other,
          Cyfr.Bus.connections(other),
          Cyfr.Bus.Connections.new(other, :changed)
        )

      :ok =
        Cyfr.Bus.broadcast(
          other,
          Cyfr.Bus.program_rows(other),
          Cyfr.Bus.ProgramRows.new(other, :changed)
        )

      refute_receive %Cyfr.Bus.Connections{}, 200
      refute_received %Cyfr.Bus.ProgramRows{}
    end

    test "a listener cannot subscribe to another tenant's topic", %{ctx: ctx} do
      other = Context.actor(%{ctx | athanor_id: "ath_other"})
      mine = Context.actor(ctx)

      assert {:error, :cross_tenant} = Cyfr.Bus.subscribe(mine, Cyfr.Bus.connections(other))
      assert {:error, :cross_tenant} = Cyfr.Bus.subscribe(mine, Cyfr.Bus.program_rows(other))
    end
  end
end

defmodule Emissary.MCP.SubscriptionsStreamTest do
  @moduledoc """
  The frames a `subscriptions/listen` stream carries, written by the
  transport: each fact the stream's topics carry is one notification on
  it, and none is a decision. The listen's admissions, one per stream,
  are.
  """
  use Emissary.Web.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Emissary.MCP.Subscriptions

  setup do
    # The stream's own window, short: the case's stream ends with it.
    Cyfr.Test.Settings.put("mcp_subscription_max_ms", 3_000)

    # A person signed in, working in their own athanor.
    {person, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    own = Sanctum.Test.People.athanor!(user)
    ctx = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})

    {:ok, session} =
      Sanctum.Session.create(ctx,
        address: Sanctum.private_address(Arca.Test.SuiteBoot.instance())
      )

    {:ok, ctx: ctx, session: session}
  end

  test "three writes, of connections and a program, are three frames, and the listen is two decisions",
       %{
         conn: conn,
         ctx: ctx,
         session: session
       } do
    listen =
      Task.async(fn ->
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer " <> session.token)
        |> mcp_post(%{
          "jsonrpc" => "2.0",
          "id" => 21,
          "method" => "subscriptions/listen",
          "params" => %{"notifications" => %{"toolsListChanged" => true}}
        })
      end)

    # Open: acknowledged and waiting in its loop with nothing left to take,
    # so every fact sent from here reaches the loop.
    wait_until(
      fn ->
        match?(
          [
            current_function: {Emissary.Web.MCPController, :listen_loop, 4},
            message_queue_len: 0
          ],
          Process.info(listen.pid, [:current_function, :message_queue_len])
        )
      end,
      2_000,
      "the listen to wait in its loop"
    )

    actor = Sanctum.Context.actor(ctx)

    # A connection's write, a program's write and a connection's write, as
    # each publishes it: `Emissary.External.Provider` for a connection,
    # `Opus.Programs.Operations` for a program.
    for {topic, fact} <- [
          {Cyfr.Bus.connections(actor), Cyfr.Bus.Connections.new(actor, :changed)},
          {Cyfr.Bus.program_rows(actor), Cyfr.Bus.ProgramRows.new(actor, :changed)},
          {Cyfr.Bus.connections(actor), Cyfr.Bus.Connections.new(actor, :changed)}
        ] do
      :ok = Cyfr.Bus.broadcast(actor, topic, fact)
    end

    conn = Task.await(listen, 10_000)

    changed =
      for "data: " <> data <- String.split(conn.resp_body, "\n\n", trim: true),
          %{"method" => "notifications/tools/list_changed"} = frame <- [Jason.decode!(data)],
          do: frame["params"]["_meta"][Subscriptions.subscription_id_key()]

    assert changed == [21, 21, 21]

    assert [request_id] = get_resp_header(conn, "x-request-id")

    assert [
             %{tool: "stream:connections.changes", admission: "admitted"},
             %{tool: "stream:programs.changes", admission: "admitted"}
           ] =
             Arca.Repo.all(
               from(d in Arca.Schemas.DecisionLog,
                 where: d.request_id == ^request_id,
                 order_by: d.tool
               )
             )
  end
end
