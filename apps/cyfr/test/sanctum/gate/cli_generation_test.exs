# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.CliGenerationTest do
  use ExUnit.Case, async: true

  alias Prima.{Arg, Operation}
  alias Mix.Tasks.Ops.Gen.Cli

  test "argument declarations determine Go field types, presence and nested records" do
    operation =
      Operation.new(
        "example",
        "write",
        "Write example",
        [
          Arg.new("count", :integer, required: true),
          Arg.new("enabled", :boolean),
          Arg.new("label", :string, nullable: true),
          Arg.new("reason", :string, required: true, nullable: true),
          Arg.new(
            "items",
            {:array, Arg.new(nil, {:record, [Arg.new("name", :string, required: true)]})}
          ),
          Arg.new("input", {:map, Arg.new(nil, :json)})
        ],
        kind: :write,
        planes: [:external],
        answers: [Arg.new("answer", :json)]
      )

    rendered = Cli.render([operation])
    assert rendered =~ "type ExampleWriteArgs struct"
    assert rendered =~ ~s(Count int `json:"count"`)
    assert rendered =~ ~s(Enabled Field[bool] `json:"enabled,omitzero"`)
    assert rendered =~ "Label Field[*string]"
    assert rendered =~ "Reason *string"
    assert rendered =~ "Items Field[[]ExampleWriteArgsItemsItem]"
    assert rendered =~ "Input Field[map[string]any]"
    assert rendered =~ "Action: ExampleWrite"
    assert rendered =~ "decodeRecord(data, &value)"

    changed = %{operation | args: [Arg.new("count", :number, required: true)]}
    refute Cli.current?({:ok, rendered}, Cli.render([changed]))
  end

  test "an operation's answers determine its Go answer type, and AnswerFor names it" do
    item = Arg.new(nil, {:record, [Arg.new("name", :string, required: true)]})

    operation =
      Operation.new("example", "refresh", "Refresh example", [],
        kind: :write,
        planes: [:external],
        answers: [
          Arg.new(
            "one",
            {:record,
             [
               Arg.new("refreshed", :string, required: true),
               Arg.new("state", :string, required: true, enum: ["on", "off"]),
               Arg.new("next", :integer, required: true, nullable: true),
               Arg.new("own", :json, required: true),
               Arg.new("items", {:array, item}, required: true)
             ]}
          ),
          Arg.new(
            "all",
            {:record,
             [
               Arg.new("refreshed", :string, required: true),
               Arg.new("failed", {:array, Arg.new(nil, :string)}, required: true)
             ]}
          )
        ]
      )

    own = %{operation | action: "own", answers: [Arg.new("own", :json)]}
    rendered = Cli.render([operation, own])

    assert rendered =~ "type ExampleRefreshAnswer struct"
    # Required only where every entry requires it.
    assert rendered =~ ~s(Refreshed string `json:"refreshed"`)
    assert rendered =~ ~s(State Field[ExampleRefreshAnswerState] `json:"state,omitzero"`)
    assert rendered =~ ~s(Failed Field[[]string] `json:"failed,omitzero"`)
    assert rendered =~ ~s(Next Field[*Int] `json:"next,omitzero"`)
    assert rendered =~ ~s(Own Field[json.RawMessage] `json:"own,omitzero"`)
    assert rendered =~ "Items Field[[]ExampleRefreshAnswerItemsItem]"
    assert rendered =~ ~s[decodeEnum(data, (*string)(value), "on", "off")]
    assert rendered =~ "decodeAnswer(data, &value)"
    assert rendered =~ "type ExampleOwnAnswer = json.RawMessage"
    assert rendered =~ ~s(case "example.refresh":\n\t\treturn &ExampleRefreshAnswer{})
  end

  test "the vector carries each declared entry's full and least example, as the wire carries it" do
    operation =
      Operation.new("example", "get", "Get example", [],
        kind: :read,
        planes: [:external],
        answers: [
          Arg.new(
            "item",
            {:record, [Arg.new("id", :string, required: true), Arg.new("own", :json)]}
          )
        ]
      )

    [vectored] = Jason.decode!(Cli.vector([operation]))["operations"]

    assert vectored["answers"] == %{
             "item" => %{
               "full" => %{"id" => "x", "own" => %{"n" => 9_007_199_254_740_993, "f" => 1.0}},
               "least" => %{"id" => "x"},
               "whole" => %{"id" => "x", "own" => %{"n" => 9_007_199_254_740_993, "f" => 1.0}}
             }
           }
  end

  # The whole example writes an integer as a float only where the float
  # holds it exactly; past 2^53 the integer is written as it is, so the
  # example still meets its own declaration.
  test "the whole example keeps an integer a float cannot hold" do
    big = 9_007_199_254_740_993

    operation =
      Operation.new("example", "count", "Count example", [],
        kind: :read,
        planes: [:external],
        answers: [
          Arg.new(
            "count",
            {:record,
             [
               Arg.new("total", :integer, required: true, min: big),
               Arg.new("small", :integer, required: true)
             ]}
          )
        ]
      )

    [vectored] = Jason.decode!(Cli.vector([operation]))["operations"]
    whole = vectored["answers"]["count"]["whole"]

    assert whole == %{"total" => big, "small" => 1.0}
    assert Operation.answer_error(operation, "count", whole) == nil
  end

  # A wait's woken string is one of its entries wherever an entry is read:
  # the vector carries its examples and its Go answer type is the raw value
  # a string-or-record answer reads as.
  test "a wait's woken entry is in its vector and its Go answer type" do
    done = Arg.new("done", {:record, [Arg.new("id", :string, required: true)]})

    wait =
      Operation.new("example", "wait", "Wait example", [],
        kind: :read,
        planes: [:external],
        recovery: :replay_safe,
        waits: true,
        answers: [done]
      )

    [vectored] = Jason.decode!(Cli.vector([wait]))["operations"]
    woken = Operation.woken_answer()

    assert vectored["answers"]["woken"] == %{"full" => woken, "least" => woken, "whole" => woken}
    assert Map.has_key?(vectored["answers"], "done")
    assert Cli.render([wait]) =~ "type ExampleWaitAnswer = json.RawMessage"
  end

  test "an operation that declares what it destroys is in Destroys with its argument and sentence" do
    destroying =
      Operation.new(
        "example",
        "delete",
        "Delete example",
        [Arg.new("name", :string, required: true)],
        kind: :destructive,
        planes: [:external],
        destroys: "name",
        words: %{
          title: "Delete the example",
          sentence: "The example and its \"files\" are gone.",
          labels: [{"name", "Example"}, {"count", "Files removed"}]
        },
        answers: [Arg.new("answer", :json)]
      )

    kept =
      Operation.new("example", "list", "List", [],
        kind: :read,
        planes: [:external],
        answers: [Arg.new("answer", :json)]
      )

    rendered = Cli.render([destroying, kept])

    assert rendered =~
             ~s("example.delete": {Arg: "name", Person: false, Title: "Delete the example", ) <>
               ~s(Sentence: "The example and its \\"files\\" are gone.", ) <>
               ~s(Labels: map[string]string{"count": "Files removed", "name": "Example"}},)

    refute rendered =~ ~s("example.list": {Arg:)
    assert Cli.render([kept]) =~ "var Destroys = map[string]Destroy{"
    refute Cli.render([kept]) =~ "{Arg:"
  end

  test "an act only a signed-in person makes is marked Person, from the consent the gate reads" do
    by_person =
      Operation.new(
        "example",
        "revoke",
        "Revoke example",
        [Arg.new("name", :string, required: true)],
        kind: :destructive,
        planes: [:external],
        consent: :interactive,
        destroys: "name",
        words: %{title: "Revoke the example", sentence: "The example stops working."},
        answers: [Arg.new("answer", :json)]
      )

    assert Operation.annotations(by_person)[:consent] == :interactive

    assert Cli.render([by_person]) =~
             ~s("example.revoke": {Arg: "name", Person: true, Title: "Revoke the example", Sentence: "The example stops working.", )

    # Words with no sentence carry an empty one, which the command prints
    # nothing for.
    assert Cli.render([%{by_person | words: %{title: "Revoke the example", sentence: nil}}]) =~
             ~s("example.revoke": {Arg: "name", Person: true, Title: "Revoke the example", Sentence: "", )
  end

  test "drift comparison preserves literals, tokens and comment boundaries" do
    assert Cli.current?(
             {:ok, "type Example struct {\n Count int\n}"},
             "type Example struct { Count int }"
           )

    refute Cli.current?(
             {:ok, "type Example struct { Countint }"},
             "type Example struct { Count int }"
           )

    refute Cli.current?({:ok, ~s(const Name = "two  spaces")}, ~s(const Name = "two spaces"))
    refute Cli.current?({:ok, "// description Count int"}, "// description\nCount int")
  end
end
