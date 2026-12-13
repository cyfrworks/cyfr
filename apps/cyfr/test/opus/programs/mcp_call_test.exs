# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.McpCallTest do
  # The MCP call code a program and a connection share
  # (`Opus.Programs.Mcp`): each function over the exchange its caller
  # supplies, here a function answering from a table.
  use ExUnit.Case, async: true

  alias Opus.Programs.Mcp
  alias Prima.MCP.Message

  defp response(id, result), do: {:ok, %Message{type: :response, id: id, result: result}}
  defp error(id, error), do: {:ok, %Message{type: :error, id: id, error: error}}

  defp run(exchange, asked, first_id \\ 1),
    do: Mcp.call_upstream(exchange, asked, %{name: "srv", first_id: first_id, timeout_ms: 1_000})

  test "a tool's call is one tools/call from the first id, its result answered" do
    exchange = fn request, wait ->
      assert %{"method" => "tools/call", "id" => 7, "params" => params} = request
      assert params == %{"name" => "search", "arguments" => %{}}
      assert wait == 1_000
      response(7, %{"content" => []})
    end

    assert {:ok, %{"content" => []}} = run(exchange, {:tool, "search", nil}, 7)
  end

  test "the server's error is its own words, and input_required is refused" do
    assert {:error, {:outside_error, "nope"}} =
             run(fn req, _ -> error(req["id"], %{"message" => "nope"}) end, {:tool, "t", %{}})

    assert {:error, {:outside_error, "the server answered an error with no message"}} =
             run(fn req, _ -> error(req["id"], %{}) end, {:tool, "t", %{}})

    input = Prima.MCP.Protocol.result_type(:input_required)

    assert {:error, "srv asked for additional input, which external servers may not do."} =
             run(
               fn req, _ -> response(req["id"], %{"resultType" => input}) end,
               {:tool, "t", %{}}
             )
  end

  test "a tool's result the server marked an error is its own words, as its error is" do
    marked = fn content ->
      run(
        fn req, _ -> response(req["id"], %{"isError" => true, "content" => content}) end,
        {:tool, "t", %{}}
      )
    end

    assert {:error, {:outside_error, "no such repo\n[image]"}} =
             marked.([
               %{"type" => "text", "text" => "no such repo"},
               %{"type" => "image", "data" => "AAAA", "mimeType" => "image/png"}
             ])

    for none <- [[], nil] do
      assert {:error, {:outside_error, "the server marked its answer an error"}} = marked.(none)
    end

    assert {:ok, %{"isError" => false}} =
             run(
               fn req, _ -> response(req["id"], %{"isError" => false, "content" => []}) end,
               {:tool, "t", %{}}
             )
  end

  test "a refusal of the backends service and an era signal pass as they are read" do
    assert {:backends_refused, :lapsed, "b1"} =
             run(fn _req, _ -> {:backends_refused, :lapsed, "b1"} end, {:tool, "t", %{}})

    assert {:error, "srv changed protocol era mid-connection"} =
             run(fn _req, _ -> {:legacy, :state} end, {:tool, "t", %{}})
  end

  test "a resources read follows every page, and templates the server does not know are none" do
    exchange = fn
      %{"method" => "resources/list", "id" => id, "params" => params}, _wait ->
        case params do
          %{"cursor" => "p2"} -> response(id, %{"resources" => [%{"uri" => "b"}]})
          _first -> response(id, %{"resources" => [%{"uri" => "a"}], "nextCursor" => "p2"})
        end

      %{"method" => "resources/templates/list", "id" => id}, _wait ->
        error(id, %{"code" => -32_601, "message" => "unknown"})
    end

    assert {:ok, %{"resources" => [%{"uri" => "a"}, %{"uri" => "b"}], "resourceTemplates" => []}} =
             run(exchange, {:resources, :list})

    assert Mcp.requests({:resources, :list}) == 40
    assert Mcp.requests({:prompts, :list}) == 20
    assert Mcp.requests({:tool, "t", %{}}) == 1
  end

  test "a listing past 20 pages fails rather than keep a listing cut short" do
    fetch = fn n, _params, _wait ->
      {:ok, %{"tools" => [%{"n" => n}], "nextCursor" => "more"}, n + 1}
    end

    assert {:error, "srv listed more than 20 pages of tools", 20} =
             Mcp.list_pages(0, {"srv", "tools/list", "tools"}, fetch, 1_000)
  end

  # Every reader of a server's tools, the connections and programs tools,
  # their pages, the proxy's listings and a turn's, is handed this one
  # list: a tool under a usable name, once, the first listed, with a
  # description and annotations only of their types; its schema as given.
  test "a tool listing is taken in once, across its pages, for every reader" do
    pages = %{
      %{} =>
        {[
           %{"name" => "search", "description" => "First", "inputSchema" => %{}},
           %{"inputSchema" => %{}},
           %{"name" => ""},
           %{"name" => 7},
           %{"name" => ["search"]},
           %{"name" => "worded", "description" => %{"bad" => true}, "annotations" => []}
         ], "more"},
      %{"cursor" => "more"} =>
        {[
           %{"name" => "search", "description" => "Second"},
           %{"name" => "shaped", "inputSchema" => 2, "annotations" => %{"readOnlyHint" => true}}
         ], nil}
    }

    fetch = fn s, params, _wait ->
      {tools, next} = Map.fetch!(pages, params)
      {:ok, Prima.MapUtil.put_present(%{"tools" => tools}, "nextCursor", next), s}
    end

    assert {:ok, tools, :s} = Mcp.list_tools(:s, "srv", fetch, 1_000)

    assert tools == [
             %{"name" => "search", "description" => "First", "inputSchema" => %{}},
             %{"name" => "worded"},
             %{"name" => "shaped", "inputSchema" => 2, "annotations" => %{"readOnlyHint" => true}}
           ]
  end

  # Each of the four listings leaves out an item that is not an object, and
  # only it, on any page, a page of nothing else among them; a page that is
  # no list is still no listing.
  for {method, key} <- [
        {"tools/list", "tools"},
        {"resources/list", "resources"},
        {"resources/templates/list", "resourceTemplates"},
        {"prompts/list", "prompts"}
      ] do
    test "#{method} leaves out an item that is not an object, and only it" do
      key = unquote(key)

      fetch = fn
        1, %{}, _wait ->
          {:ok, %{key => [nil, false, ["x"], 3.5], "nextCursor" => "second"}, 2}

        2, %{"cursor" => "second"}, _wait ->
          {:ok, %{key => [%{"name" => "one"}, 2, %{"name" => "two"}]}, 3}
      end

      assert {:ok, [%{"name" => "one"}, %{"name" => "two"}], 3} =
               Mcp.list_pages(1, {"srv", unquote(method), key}, fetch, 1_000)

      assert {:error, _sentence, 2} =
               Mcp.list_pages(
                 1,
                 {"srv", unquote(method), key},
                 fn 1, _, _ -> {:ok, %{key => true}, 2} end,
                 1_000
               )
    end
  end

  test "a page that is no list is no listing, and a failing page's answer passes back" do
    assert {:error, "srv answered tools/list without a list of tools", :s} =
             Mcp.list_pages(
               :s,
               {"srv", "tools/list", "tools"},
               fn s, _, _ ->
                 {:ok, %{"tools" => "x"}, s}
               end,
               1_000
             )

    assert {:error, :down} =
             Mcp.list_pages(
               :s,
               {"srv", "tools/list", "tools"},
               fn _, _, _ -> {:error, :down} end,
               1_000
             )
  end

  test "what a server declares is what it is asked for, sorted" do
    assert Mcp.declared(%{"capabilities" => %{"tools" => %{}, "prompts" => %{}}}) == [
             :prompts,
             :tools
           ]

    assert Mcp.declared(%{}) == []
  end

  # A serving process that runs each call with the shared call code, its
  # round trip held until the call's task is ended.
  defmodule Serving do
    use GenServer

    @impl true
    def init({test, tasks}),
      do: {:ok, %{test: test, tasks: tasks, request_id: 0, in_flight: %{}, calls: %{}}}

    @impl true
    def handle_call({:call, asked}, from, state) do
      test = state.test

      run = fn _ids ->
        send(test, {:running, self()})

        receive do
          :never -> {:ok, %{}}
        end
      end

      {:ok, _task, _ids, state} =
        Mcp.start_call(state, from, {asked, 0}, run, %{supervisor: state.tasks, log: &inspect/1})

      {:noreply, state}
    end
  end

  test "a serving process killed outright ends its call's task, and the caller hears uncertain" do
    tasks = __MODULE__.Tasks
    start_supervised!({Task.Supervisor, name: tasks})
    {:ok, server} = GenServer.start(Serving, {self(), tasks})
    caller = Task.async(fn -> Mcp.call_tool(server, "search", %{}) end)

    assert_receive {:running, task}
    watch = Process.monitor(task)
    Process.exit(server, :kill)

    assert_receive {:DOWN, ^watch, :process, ^task, :killed}
    assert {:error, {:uncertain, _}} = Task.await(caller)
  end

  describe "a call's admission" do
    defp state(extra),
      do:
        Map.merge(
          %{
            name: "srv",
            status: :ready,
            error: nil,
            failure: nil,
            offers: [:tools],
            in_flight: %{}
          },
          extra
        )

    test "a ready server that declared the offering runs it" do
      assert :ok = Mcp.admit(state(%{}), {:tool, "t", %{}})
    end

    test "an undeclared offering, a server in error and a full server are refused" do
      assert {:error, {:invalid_argument, "srv declares no prompts"}} =
               Mcp.admit(state(%{}), {:prompts, :list})

      assert {:error, "Server srv is not ready: gone"} =
               Mcp.admit(state(%{status: :error, error: "gone"}), {:tool, "t", %{}})

      assert {:error, {:outside_error, "Server srv is not ready: its words"}} =
               Mcp.admit(
                 state(%{status: :error, failure: {:outside_error, "its words"}}),
                 {:tool, "t", %{}}
               )

      busy = Map.new(1..8, &{&1, :call})

      assert {:error, "Server srv is busy" <> _} =
               Mcp.admit(state(%{in_flight: busy}), {:tool, "t", %{}})
    end
  end
end
