# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.UndeclaredCallLogTest do
  @moduledoc """
  What no declaration names is in no row a call leaves: the whole input of
  a call whose tool the catalog does not hold or whose action its tool does
  not declare, and an argument its action does not declare, are each logged
  by length alone, whichever entry the call came in by. Each is refused,
  and its row still names the tool and the action that were asked for. A
  declared call, and one an outside server's tool answers, are logged as
  they were.

  The secret stands under a header's name the redaction vocabulary does not
  know, so nothing but the missing declaration keeps it out.
  """

  use ExUnit.Case, async: false

  @secret "sk-undeclared-canary-0123456789"
  @config %{"url" => "https://127.0.0.1:9/mcp", "headers" => %{"X-Key" => @secret}}

  defmodule Outside do
    @moduledoc false
    @behaviour Sanctum.Proxy

    @impl true
    def resolve("hub:off", _ctx, _plane, _opts),
      do: {:error, {:invalid_argument, "Server 'hub' is disabled"}}

    def resolve("hub:" <> tool, _ctx, _plane, _opts), do: {:ok, tool}
    def resolve(_name, _ctx, _plane, _opts), do: {:error, :not_external}

    @impl true
    def dispatch(_tool, _ctx, _args, _plane), do: {:ok, %{"done" => true}}

    @impl true
    def list_external_tools(_ctx, _opts \\ []), do: []

    @impl true
    def server_row(_ctx, _name), do: {:error, :not_found}
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    refute Prima.Sanitizer.sensitive_key?("X-Key")
    {:ok, ctx: Sanctum.TestContext.local(:prism)}
  end

  defp enter(:gate, ctx, tool, args),
    do: Sanctum.Gate.call_external(tool, ctx, args, call_id: ctx.call_id)

  defp enter(:mcp, ctx, tool, args) do
    Emissary.MCP.Router.dispatch(ctx, %Prima.MCP.Message{
      type: :request,
      id: 1,
      method: "tools/call",
      params: %{"name" => tool, "arguments" => args}
    })
  end

  # The call made through `entry`: its answer, its row, and the row's
  # every column as text.
  defp called(ctx, entry, tool, args) do
    ctx = %{ctx | call_id: Prima.UUID7.generate_id("call")}
    answer = enter(entry, ctx, tool, args)
    row = Arca.Repo.get(Arca.Schemas.CallLog, ctx.call_id)
    {answer, row, text(Map.from_struct(row))}
  end

  defp text(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  # A value that is no text is as long as its JSON.
  defp measured(value) when is_binary(value), do: %{"not_kept_bytes" => byte_size(value)}
  defp measured(value), do: value |> Jason.encode!() |> measured()

  # The tables whose rows hold `value`, among all the store's schemas.
  defp holding(value) do
    tables =
      for module <- Application.spec(:arca, :modules),
          Code.ensure_loaded?(module),
          function_exported?(module, :__schema__, 1),
          table = module.__schema__(:source),
          uniq: true,
          do: table

    assert "call_logs" in tables and "decision_logs" in tables

    Enum.filter(tables, fn table ->
      {:ok, %{rows: rows}} = Arca.Repo.query(~s(SELECT * FROM "#{table}"))
      text(rows) =~ value
    end)
  end

  for {entry, through} <- [gate: "the gate", mcp: "the MCP router"],
      {tool, action} <- [
        {"connections", "add"},
        {"connections", "Create"},
        {"connections", nil},
        {"programs", "install"},
        {"mcp_servers", "create"},
        {"mcp_servers", "update"},
        {"connection", "create"}
      ] do
    test "#{tool} with the action #{inspect(action)}, through #{through}: the length of " <>
           "the whole",
         %{ctx: ctx} do
      {tool, action} = {unquote(tool), unquote(action)}
      named = for action <- List.wrap(action), into: %{}, do: {"action", action}
      args = Map.merge(named, %{"name" => "hub", "config" => @config})

      {answer, row, text} = called(ctx, unquote(entry), tool, args)
      assert elem(answer, 0) == :error
      assert %{status: "error", tool: ^tool, action: ^action} = row
      assert Jason.decode!(row.input) == measured(args)
      refute text =~ @secret
      assert holding(@secret) == []
    end
  end

  for {entry, through} <- [gate: "the gate", mcp: "the MCP router"] do
    test "an argument a declared action does not declare, through #{through}: its length " <>
           "beside what the action declares",
         %{ctx: ctx} do
      args = %{"action" => "test", "name" => "hub", "config" => @config}
      {answer, row, text} = called(ctx, unquote(entry), "connections", args)
      assert elem(answer, 0) == :error

      assert Jason.decode!(row.input) ==
               %{"action" => "test", "name" => "hub", "config" => measured(@config)}

      refute text =~ @secret
      assert holding(@secret) == []
    end
  end

  # A digest of a short value is the value, to whoever tries them all.
  test "two short values of one length leave the same rows, wherever they were typed", %{ctx: ctx} do
    for {tool, call} <- [
          {"connections", &header("create", &1)},
          {"connections", &header("test", &1)},
          {"connections", &header("add", &1)},
          {"connection", &header("create", &1)},
          {"notes", &%{"action" => "keep", "name" => "../not-a-note", "content" => &1}}
        ] do
      [one, other] = for value <- ["4821", "7360"], do: left(ctx, tool, call.(value))
      assert one == other
      assert one =~ "not_kept_bytes"
      refute one =~ "sha256:"
    end
  end

  defp header(action, value),
    do: %{
      "action" => action,
      "name" => "hub",
      "config" => %{"url" => "https://127.0.0.1:9/mcp", "headers" => %{"X-Key" => value}}
    }

  # What a call left in its row and its decision, all but their own ids
  # and times.
  defp left(ctx, tool, args) do
    {{:error, _refused}, row, _text} = called(ctx, :gate, tool, args)
    decision = Arca.Repo.get_by!(Arca.Schemas.DecisionLog, call_id: row.id)

    [row, decision]
    |> Enum.map(fn %schema{} = kept ->
      Map.take(
        kept,
        schema.__schema__(:fields) --
          ~w(id call_id timestamp inserted_at completed_at duration_ms request_id)a
      )
    end)
    |> text()
  end

  test "an MCP call that names no tool", %{ctx: ctx} do
    for arguments <- [%{"config" => @config}, @secret, [@secret]] do
      {answer, row, text} = called(ctx, :mcp, nil, arguments)
      assert elem(answer, 0) == :error
      assert Map.keys(Jason.decode!(row.input)) == ["not_kept_bytes"]
      refute text =~ @secret
    end

    assert holding(@secret) == []
  end

  test "a call with nothing in it is logged as it is", %{ctx: ctx} do
    {_answer, row, _text} = called(ctx, :gate, "connection", %{})
    assert row.input == "{}"
  end

  describe "a name with a server before it" do
    setup do
      installed = Sanctum.Proxy.impl!()
      on_exit(fn -> Sanctum.Proxy.install!(installed) end)
      Sanctum.Proxy.install!(Outside)
      :ok
    end

    test "that no server answers for is logged by length alone", %{ctx: ctx} do
      args = %{"config" => @config}

      for tool <- ["none:create", "hub:off"], entry <- [:gate, :mcp] do
        {answer, row, text} = called(ctx, entry, tool, args)
        assert elem(answer, 0) == :error
        assert %{status: "error", tool: ^tool} = row
        assert Jason.decode!(row.input) == measured(args)
        refute text =~ @secret
      end

      assert holding(@secret) == []
    end

    test "that its server answers for is logged as it was sent", %{ctx: ctx} do
      args = %{"title" => "A page", "config" => %{"lines" => 2}}
      {answer, row, _text} = called(ctx, :gate, "hub:create", args)
      assert answer == {:ok, %{"done" => true}}
      assert row.status == "success"
      assert Jason.decode!(row.input) == args
    end
  end

  test "a declared call is logged as it was sent", %{ctx: ctx} do
    args = %{"action" => "get", "name" => "none-such"}
    {answer, row, _text} = called(ctx, :gate, "connections", args)
    assert {:error, _not_found} = answer
    assert Jason.decode!(row.input) == args
  end
end
