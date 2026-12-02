# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.External.ServerSseTest do
  @moduledoc """
  Reading a JSON-RPC reply out of an `text/event-stream` response.

  MCP lets a server answer either as JSON or as an event stream, so the
  client has to read both. Two properties of SSE decide what "the answer"
  is, and a line-at-a-time reading gets both wrong:

    * a payload too long for one line is folded across consecutive `data:`
      lines WITHIN one event, joined with newlines — not sent as several
      messages, so keeping only the last line keeps only the last fragment
      of the JSON and throws the rest away;

    * events are separated by a blank line, and a conformant server may
      send progress events before the result — so the answer is the last
      EVENT, not the last `data:` line.
  """
  use ExUnit.Case, async: false

  import Prima.Test.Wait, only: [wait_until: 2]

  alias Cyfr.Test.HTTPStub
  alias Emissary.External.Server

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    stub = HTTPStub.open()
    {:ok, stub: stub, url: "http://127.0.0.1:#{stub.port}/mcp"}
  end

  defp connect(url, name) do
    pid =
      start_supervised!(
        {Server,
         [name: name, url: url, instance: Arca.Test.SuiteBoot.instance(), athanor_id: "ath_test"]},
        id: name
      )

    {pid, GenServer.call(pid, :get_tools, 5_000)}
  end

  defp sse(conn, events) do
    conn
    |> Plug.Conn.put_resp_content_type("text/event-stream")
    |> Plug.Conn.resp(200, Enum.join(events, "\r\n\r\n") <> "\r\n\r\n")
  end

  # A stream opens with whatever field its server writes first; this one
  # names its events, as the common servers do. Its result answers both its
  # discovery, declaring tools, and its listing of them.
  defp result_event(id, tools) do
    payload = Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => listing(tools)})
    "id: #{id}\r\nevent: message\r\ndata: " <> payload
  end

  defp listing(tools), do: %{"capabilities" => %{"tools" => %{}}, "tools" => tools}

  @tool %{"name" => "probe", "description" => "d", "inputSchema" => %{"type" => "object"}}

  test "the result is taken from the last event, not the last line", %{stub: stub, url: url} do
    HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      id = Jason.decode!(body)["id"]

      sse(conn, [
        "event: progress\r\ndata: {\"note\":\"working\"}",
        result_event(id, [@tool])
      ])
    end)

    assert {_pid, {:ok, tools}} = connect(url, "sse-progress-peer")
    assert Enum.map(tools, & &1["name"]) == ["probe"]
  end

  test "a payload folded across data: lines is rejoined", %{stub: stub, url: url} do
    HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      id = Jason.decode!(body)["id"]

      # Pretty-printed JSON: one event whose payload spans many data: lines.
      folded =
        %{"jsonrpc" => "2.0", "id" => id, "result" => listing([@tool])}
        |> Jason.encode!(pretty: true)
        |> String.split("\n")
        |> Enum.map_join("\r\n", &("data: " <> &1))

      sse(conn, ["event: message\r\n" <> folded])
    end)

    assert {_pid, {:ok, tools}} = connect(url, "sse-folded-peer")
    assert Enum.map(tools, & &1["name"]) == ["probe"]
  end

  for {opening, kind} <- [
        {"id: 0", "an id"},
        {"retry: 3000", "a retry"},
        {": stream open", "a comment"}
      ] do
    test "a stream opening with #{kind} line is read like any other", %{stub: stub, url: url} do
      HTTPStub.expect(stub, "POST", "/mcp", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        id = Jason.decode!(body)["id"]
        sse(conn, [unquote(opening) <> "\r\n" <> result_event(id, [@tool])])
      end)

      assert {_pid, {:ok, tools}} = connect(url, "sse-#{unquote(kind)}-peer")
      assert Enum.map(tools, & &1["name"]) == ["probe"]
    end
  end

  test "a caller gone mid-call takes its upstream round-trip with it", %{stub: stub, url: url} do
    test = self()

    # The upstream holds the tool call until the test lets it go, so the
    # round-trip is still in flight when its caller dies, however slowly
    # the machine runs.
    HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      if request["method"] == "tools/call" do
        send(test, {:upstream_held, self()})

        receive do
          :release -> :ok
        after
          30_000 -> :ok
        end
      end

      sse(conn, [result_event(request["id"], [@tool])])
    end)

    assert {pid, {:ok, _tools}} = connect(url, "sse-abandoned-peer")

    caller = spawn(fn -> Server.call_tool(pid, "probe", %{}) end)

    assert_receive {:upstream_held, upstream}, 10_000
    # A failed assertion below still lets the held upstream go.
    on_exit(fn -> send(upstream, :release) end)
    assert [task_pid] = Map.keys(:sys.get_state(pid).in_flight)
    task_ref = Process.monitor(task_pid)
    # `Process.monitor/1` returns before the task has taken the monitor
    # signal, and the kill reaches the task from the server, another process,
    # so the monitor can land after the task is dead and answer `:noproc`.
    # The task's answer to `Process.info/2` is queued behind that signal, so a
    # monitor it lists has landed before the caller is killed.
    assert {:monitored_by, monitors} = Process.info(task_pid, :monitored_by)
    assert self() in monitors

    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^task_ref, :process, ^task_pid, :killed}, 10_000
    wait_until(fn -> :sys.get_state(pid).in_flight == %{} end, 10_000)
    send(upstream, :release)
    HTTPStub.pass(stub)
  end
end
