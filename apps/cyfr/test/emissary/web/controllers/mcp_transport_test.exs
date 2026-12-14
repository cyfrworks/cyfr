# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.MCPTransportTest do
  @moduledoc """
  The transport shape of 2026-07-28: POST only, and a response that is either one
  JSON object or a stream the client asked for.
  """
  use Emissary.Web.ConnCase, async: false

  import Prima.Test.Wait

  alias Emissary.MCP.Progress
  alias Emissary.MCP.Subscriptions

  describe "verbs the previous transport defined" do
    # A 404 would read as "wrong URL" and send an older client looking for the
    # endpoint somewhere else. 405 says the endpoint is right and the verb is not.
    test "GET /mcp answers 405 with an Allow header", %{conn: conn} do
      conn = get(conn, "/mcp")

      assert conn.status == 405
      assert get_resp_header(conn, "allow") == ["POST, OPTIONS"]
      assert Jason.decode!(conn.resp_body)["error"]["message"] =~ "POST only"
    end

    test "DELETE /mcp answers 405", %{conn: conn} do
      assert delete(conn, "/mcp").status == 405
    end

    test "the answer still declares the protocol version", %{conn: conn} do
      assert get_resp_header(get(conn, "/mcp"), "mcp-protocol-version") ==
               [Prima.MCP.Protocol.version()]
    end
  end

  describe "response mode" do
    test "without a progressToken the answer is one JSON object", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> mcp_post(%{"jsonrpc" => "2.0", "id" => 1, "method" => "server/discover"})

      assert get_resp_header(conn, "content-type") |> List.first() =~ "application/json"
      assert json_response(conn, 200)["result"]["resultType"] == "complete"
    end

    # A `progressToken` is an opt-in to *receiving* progress, not a demand for a
    # stream. Opening one commits `200`, and the choice of body shape is the
    # server's — so a call that reports nothing is answered the cheap way.
    @tag auth: :key
    test "a progressToken alone does not open a stream", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> mcp_post_with_meta(
          %{"jsonrpc" => "2.0", "id" => 1, "method" => "server/discover"},
          %{"progressToken" => "tok-1"}
        )

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") |> List.first() =~ "application/json"
      assert json_response(conn, 200)["result"]["resultType"] == "complete"
    end

    # This is the reason the stream is opened on first progress rather than up
    # front. Committing `200` before dispatch would make every status-bearing
    # rejection unreachable, and this revision leans on those: an unimplemented
    # method MUST answer 404, and a dual-era client reads the status to tell a
    # modern server from a legacy one.
    @tag auth: :key
    test "an unimplemented method still answers 404 when progress was requested",
         %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> mcp_post_with_meta(
          %{"jsonrpc" => "2.0", "id" => 3, "method" => "no/such/method"},
          %{"progressToken" => "tok-404"}
        )

      assert conn.status == 404
      assert json_response(conn, 404)["error"]["code"] == -32_601
    end

    # Progress must reach the client while work runs. Phoenix.ConnTest uses
    # this process as the connection. The task supervisor is held while a
    # stand-in for the work publishes two steps on the request's topic the
    # connection subscribed to, so both are waiting when the pump starts —
    # progress that arrives before the task's result.
    @tag auth: :key
    test "progress reported during the call is written before the response", %{conn: conn} do
      conn_pid = self()
      :ok = :sys.suspend(Emissary.TaskSupervisor)
      on_exit(fn -> :sys.resume(Emissary.TaskSupervisor) end)
      spawn_link(fn -> publish_when_listening(conn_pid, [:one, :two]) end)

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> mcp_post_with_meta(
          %{"jsonrpc" => "2.0", "id" => 9, "method" => "server/discover"},
          %{"progressToken" => "tok-3"}
        )

      assert get_resp_header(conn, "content-type") |> List.first() =~ "text/event-stream"

      # Reverse proxies buffer by default, which would collapse a progress stream
      # into a single delivery at the end — the one thing the client asked to avoid.
      assert get_resp_header(conn, "x-accel-buffering") == ["no"]

      events =
        conn.resp_body
        |> String.split("\n\n", trim: true)
        |> Enum.map(&(&1 |> String.replace_prefix("data: ", "") |> Jason.decode!()))

      assert [first, second, response] = events
      assert first["method"] == "notifications/progress"
      assert first["params"]["phase"] == "one"
      assert first["params"]["progressToken"] == "tok-3"
      assert second["params"]["phase"] == "two"

      # Order is preserved and the response is the stream's last frame.
      assert response["id"] == 9
      assert response["result"]["resultType"] == "complete"
    end
  end

  describe "subscriptions/listen" do
    @describetag auth: :key

    # The acknowledgment must come first and must carry the subscription id: on
    # stdio one channel multiplexes every subscription, so without it a client
    # cannot tell which stream a later notification belongs to.
    test "acknowledges first, with the subscription id", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> mcp_post(%{
          "jsonrpc" => "2.0",
          "id" => 42,
          "method" => "subscriptions/listen",
          "params" => %{"notifications" => %{"toolsListChanged" => true}}
        })

      assert get_resp_header(conn, "content-type") |> List.first() =~ "text/event-stream"

      first =
        conn.resp_body
        |> String.split("\n\n", trim: true)
        |> List.first()
        |> String.replace_prefix("data: ", "")
        |> Jason.decode!()

      assert first["method"] == "notifications/subscriptions/acknowledged"
      assert first["params"]["_meta"][Subscriptions.subscription_id_key()] == 42
      assert first["params"]["notifications"] == %{"toolsListChanged" => true}
    end

    test "the acknowledgment reports only what will actually be sent", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> mcp_post(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "subscriptions/listen",
          "params" => %{"notifications" => %{"resourcesListChanged" => true}}
        })

      first =
        conn.resp_body
        |> String.split("\n\n", trim: true)
        |> List.first()
        |> String.replace_prefix("data: ", "")
        |> Jason.decode!()

      # Requested, not honourable, so not acknowledged — the client learns
      # immediately rather than waiting on an event that cannot arrive.
      assert first["params"]["notifications"] == %{}
    end

    # A stream that simply stops is indistinguishable from a dropped connection.
    # Answering the original request says "this ended cleanly", which is what
    # tells a client to reconnect rather than to report a fault.
    test "ends by answering the original request, not by going silent",
         %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> mcp_post(%{
          "jsonrpc" => "2.0",
          "id" => 7,
          "method" => "subscriptions/listen",
          "params" => %{"notifications" => %{"toolsListChanged" => true}}
        })

      last =
        conn.resp_body
        |> String.split("\n\n", trim: true)
        |> Enum.reject(&(&1 == ":"))
        |> List.last()
        |> String.replace_prefix("data: ", "")
        |> Jason.decode!()

      assert last["id"] == 7
      assert last["result"]["resultType"] == "complete"
      assert last["result"]["_meta"][Subscriptions.subscription_id_key()] == 7
    end
  end

  describe "subscriptions/listen holds its credential to its standing" do
    # The stream's own window, short: a case that leaves one open ends.
    setup do
      Cyfr.Test.Settings.put("mcp_subscription_max_ms", 5_000)

      # The person's key works in their own athanor.
      {person, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:mcp))
      own = Sanctum.Test.People.athanor!(user)
      ctx = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})
      {:ok, %{api_key: key}} = Sanctum.TestContext.create_key(ctx, %{name: "listen"})

      {:ok, ctx: ctx, key: key}
    end

    defp open_listen(conn, token, id) do
      Task.async(fn ->
        started = System.monotonic_time(:millisecond)

        conn =
          conn
          |> put_req_header("content-type", "application/json")
          |> put_req_header("authorization", "Bearer " <> token)
          |> mcp_post(%{
            "jsonrpc" => "2.0",
            "id" => id,
            "method" => "subscriptions/listen",
            "params" => %{"notifications" => %{"toolsListChanged" => true}}
          })

        {conn, System.monotonic_time(:millisecond) - started}
      end)
    end

    # A listen in `task` is open once it waits in its loop with nothing left
    # to take: acknowledged, watching its caller's standing, and every
    # message sent to it before this call handled. What a case revokes or
    # sends after this reaches the loop.
    defp await_open(task) do
      wait_until(
        fn ->
          match?(
            [
              current_function: {Emissary.Web.MCPController, :listen_loop, 4},
              message_queue_len: 0
            ],
            Process.info(task.pid, [:current_function, :message_queue_len])
          )
        end,
        2_000,
        "the listen to wait in its loop"
      )
    end

    defp last_frame(conn) do
      conn.resp_body
      |> String.split("\n\n", trim: true)
      |> Enum.reject(&(&1 == ":"))
      |> List.last()
      |> String.replace_prefix("data: ", "")
      |> Jason.decode!()
    end

    test "the key's athanor archived, announced, ends the stream with its refusal", %{
      conn: conn,
      ctx: ctx,
      key: key
    } do
      task = open_listen(conn, key, 11)
      await_open(task)

      Sanctum.TestContext.archive!(ctx.athanor_id)

      {conn, elapsed} = Task.await(task, 10_000)
      assert elapsed < 4_000

      assert %{
               "id" => 11,
               "error" => %{
                 "code" => -33001,
                 "data" => %{"cyfr/refusalClass" => "unauthenticated"}
               }
             } = last_frame(conn)
    end

    test "a key revoked ends the stream at its periodic recheck", %{
      conn: conn,
      ctx: ctx,
      key: key
    } do
      task = open_listen(conn, key, 14)
      await_open(task)

      :ok = Sanctum.TestContext.revoke_key(ctx, "listen")

      # The recheck the stream arms for itself every thirty seconds, now.
      send(task.pid, CyfrWeb.ContextGuard.recheck_message())

      {conn, elapsed} = Task.await(task, 10_000)
      assert elapsed < 4_000

      assert %{
               "id" => 14,
               "error" => %{
                 "code" => -33001,
                 "data" => %{"cyfr/refusalClass" => "unauthenticated"}
               }
             } = last_frame(conn)
    end

    test "a standing caller's recheck keeps the stream open to its end", %{
      conn: conn,
      key: key
    } do
      task = open_listen(conn, key, 13)
      await_open(task)
      send(task.pid, CyfrWeb.ContextGuard.recheck_message())

      {conn, elapsed} = Task.await(task, 10_000)
      assert elapsed >= 4_000
      assert %{"id" => 13, "result" => %{"resultType" => "complete"}} = last_frame(conn)
    end
  end

  describe "the progress channel is request-scoped" do
    test "a listener is addressed by request id, not by session", %{conn: _conn} do
      :ok = Progress.listen("req_scoped", "tok")
      on_exit(fn -> Progress.forget("req_scoped") end)
      actor = Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), "ath_scoped")

      mine = Cyfr.Bus.Progress.new(actor, {:pull, "p"}, request_id: "req_scoped", phase: :x)
      theirs = Cyfr.Bus.Progress.new(actor, {:pull, "p"}, request_id: "req_other", phase: :x)

      assert {:ok, %{"method" => "notifications/progress"}} = Progress.notification(mine)
      assert Progress.notification(theirs) == :ignore
    end

    @tag auth: :key
    test "a streamed request leaves no subscription and no token behind", %{conn: conn} do
      conn_pid = self()
      :ok = :sys.suspend(Emissary.TaskSupervisor)
      on_exit(fn -> :sys.resume(Emissary.TaskSupervisor) end)
      spawn_link(fn -> publish_when_listening(conn_pid, [:only]) end)

      conn
      |> put_req_header("content-type", "application/json")
      |> mcp_post_with_meta(
        %{"jsonrpc" => "2.0", "id" => 10, "method" => "server/discover"},
        %{"progressToken" => "tok-done"}
      )

      refute Enum.any?(Registry.keys(Cyfr.PubSub, self()), &(&1 =~ ":progress:request:"))
      refute Enum.any?(Process.get_keys(), &match?({Emissary.MCP.Progress, _}, &1))

      # A step for the finished request, published now, reaches nobody here.
      refute_received %Cyfr.Bus.Progress{}
    end
  end

  # The work behind a streamed request, standing in for a tool: once the
  # connection `conn_pid` subscribed to its request's progress topic, the
  # steps named are published there, then the held task supervisor lets
  # the request's task start.
  defp publish_when_listening(conn_pid, phases, deadline \\ 200) do
    topic =
      conn_pid
      |> then(&Registry.keys(Cyfr.PubSub, &1))
      |> Enum.find(&(&1 =~ ":progress:request:"))

    cond do
      is_binary(topic) ->
        ["i", _instance, "tenant", athanor_id, "progress", "request", request_id] =
          String.split(topic, ":")

        actor = Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), athanor_id)

        for phase <- phases do
          step =
            Cyfr.Bus.Progress.new(actor, {:pull, "p"},
              request_id: request_id,
              phase: phase,
              message: "step"
            )

          :ok = Cyfr.Bus.broadcast_progress(actor, step)
        end

        :sys.resume(Emissary.TaskSupervisor)

      deadline > 0 ->
        # sleep-ok: poll interval of publish_when_listening's bounded wait (200 tries) for the
        # connection to subscribe
        Process.sleep(10)
        publish_when_listening(conn_pid, phases, deadline - 1)

      # Only an authenticated caller subscribes a progress topic, so a test
      # that lost its credential fails here instead of passing vacuously.
      true ->
        :sys.resume(Emissary.TaskSupervisor)
        raise "the connection subscribed no progress topic"
    end
  end

  # `mcp_post/2` builds a conforming `_meta`; this adds the client's optional
  # fields on top of it without duplicating the conformance rules.
  defp mcp_post_with_meta(conn, body, extra_meta) do
    params = Map.get(body, "params") || %{}

    meta =
      %{
        Prima.MCP.Protocol.meta_protocol_version_key() => Prima.MCP.Protocol.version(),
        Prima.MCP.Protocol.meta_client_capabilities_key() => %{}
      }
      |> Map.merge(extra_meta)

    conn
    |> Plug.Conn.put_req_header("mcp-protocol-version", Prima.MCP.Protocol.version())
    |> Plug.Conn.put_req_header("mcp-method", body["method"])
    |> Phoenix.ConnTest.dispatch(
      CyfrWeb.Endpoint,
      :post,
      "/mcp",
      Map.put(body, "params", Map.put(params, "_meta", meta))
    )
  end
end
