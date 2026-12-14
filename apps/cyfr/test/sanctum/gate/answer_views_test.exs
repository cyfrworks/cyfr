# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.AnswerViewsTest do
  @moduledoc """
  What a view of the catalog shows of an operation's answers: no string
  of a view's output schema names an operation the view does not show,
  and every declared entry's examples, as the vector carries them, pass
  the entry's own check.
  """

  use ExUnit.Case, async: false

  alias Mix.Tasks.Ops.Gen.Cli
  alias Opus.Schedules.Provider
  alias Prima.Test.AuthorityFixtures

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Arca.Cache.init()
    :ok
  end

  # The tool a running chain granted `tools.list` and `granted` is shown.
  defp chain_view(granted) do
    ctx = Sanctum.Context.enter_guest(%{Sanctum.TestContext.local() | origin: :programmatic})
    ingress = %{"tools" => ["tools.list", granted]}

    graph =
      put_in(
        AuthorityFixtures.graph_map(),
        ["nodes", AuthorityFixtures.caller_ref(), "edges", "@ingress"],
        ingress
      )

    {:ok, blob} = Prima.Authority.Blob.parse(graph)

    {:ok, auth} =
      Prima.Authority.root(AuthorityFixtures.spec(), blob, ceiling: AuthorityFixtures.ceiling())

    {:ok, %{tools: tools}} =
      Sanctum.Gate.call_in_chain("tools", ctx, %{"action" => "list"}, auth,
        lineage: Cyfr.Test.AttemptFixtures.lineage!(ctx, %{authority: auth})
      )

    Enum.find(tools, &(&1["name"] != "tools"))
  end

  # Every string a schema holds: its descriptions, enums and names.
  defp strings(value) when is_map(value),
    do: Enum.flat_map(value, fn {k, v} -> [k | strings(v)] end)

  defp strings(value) when is_list(value), do: Enum.flat_map(value, &strings/1)
  defp strings(value) when is_binary(value), do: [value]
  defp strings(_value), do: []

  defp names_another?(schema, shown) do
    [tool] = Provider.tools()
    others = Enum.map(tool.operations, & &1.action) -- shown
    words = schema |> strings() |> Enum.flat_map(&String.split(&1, ~r/[^a-z_]+/))
    Enum.any?(others, &(&1 in words))
  end

  test "a chain granted schedule.get is shown get's answer and nothing naming another action" do
    tool = chain_view("schedule.get")
    assert tool["inputSchema"]["properties"]["action"]["enum"] == ["get"]
    assert tool["outputSchema"]["properties"]["schedule_id"]
    refute names_another?(tool["outputSchema"], ["get"])
  end

  test "the plane view's schema names no external-only action" do
    [view] = Sanctum.Catalog.in_chain_view(Provider.tools())
    shown = view.input_schema["properties"]["action"]["enum"]
    refute "re_resolve" in shown
    refute names_another?(view.output_schema, shown)
  end

  test "every declared entry's full, least and whole examples, as the vector carries them, pass its check" do
    vector =
      Path.expand("../../../../../tests/fixtures/operation_contract.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()

    examples =
      for %{"tool" => tool, "action" => action, "answers" => answers} <- vector["operations"],
          {entry, sizes} <- answers,
          {size, example} <- sizes,
          do: {"#{tool}.#{action}", entry, size, example}

    declared = Map.new(Cli.all_operations(), &{"#{&1.tool}.#{&1.action}", &1})
    assert Enum.any?(examples, &match?({_, _, "whole", _}, &1))

    for {name, entry, size, example} <- examples do
      assert Prima.Operation.answer_error(Map.fetch!(declared, name), entry, example) == nil,
             "#{name} #{entry} #{size}"
    end
  end
end
