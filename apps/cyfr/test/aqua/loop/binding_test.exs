# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.BindingTest do
  @moduledoc """
  One table from a model-visible call to what runs it: hands on their
  reagents with the canonical operation, catalog actions in-chain,
  external servers under their wire name, the `ui` event, and an
  `execution.run` that is a hand, a refused agent, or a launch. A call
  with a null argument is refused.
  """

  use ExUnit.Case, async: true

  alias Aqua.Loop.Binding
  alias Aqua.Loop.Binding.Call

  test "a hand resolves to its reagent with the canonical operation" do
    assert {:ok,
            %Call{kind: :hand, tool: "files", action: "read", target: "r:local.files"} = call} =
             Binding.resolve("files.read", %{"path" => "notes/a.md"}, tool_call_id: "c1")

    assert call.tool_call_id == "c1" and call.model_name == "files.read"

    assert {:ok,
            %{
              reagent: "r:local.files",
              call: %{"function" => "api#read-lines", "args" => %{"path" => "notes/a.md"}}
            }} =
             Binding.child_input(call)

    # A files call under data/playground/ is made in the turn's thread's
    # folder there, which the dispatch names.
    {:ok, page} = Binding.resolve("files.write", %{"path" => "data/playground/index.html"})

    assert {:ok, %{call: %{"args" => %{"path" => "data/playground/daily/index.html"}}}} =
             Binding.child_input(page, "daily")

    assert {:error, _no_thread} = Binding.child_input(page)

    # Inside the storage boundary a files call is the storage operation.
    assert {:ok, %Call{kind: :hand, tool: "storage", action: "read"}} =
             Binding.resolve("files.read", %{"path" => "data/storage/k.json"})

    assert {:error, message} = Binding.resolve("files.edit", %{"path" => "data/storage/k.json"})
    assert message =~ "no storage equivalent"

    assert {:ok, %Call{kind: :hand, tool: "http", action: "get", target: "r:local.http"}} =
             Binding.resolve("http.get", %{"url" => "https://example.com"})
  end

  test "an execution.run is a hand, a refused agent, or a launch" do
    assert {:ok, %Call{kind: :hand, tool: "files", action: "read"}} =
             Binding.resolve("execution.run", %{
               "reference" => "r:local.files:1.0.0",
               "function" => "api#read-lines",
               "args" => %{"path" => "a.txt"}
             })

    # A function of a hand's reagent no hand calls is refused, never run.
    assert {:error, message} =
             Binding.resolve("execution.run", %{
               "reference" => "r:local.files",
               "function" => "api#append",
               "args" => %{"path" => "a.txt", "content" => "eA=="}
             })

    assert message =~ "is not a call Aqua's hands make"

    assert {:error, message} =
             Binding.resolve("execution.run", %{"reference" => "agent:local.builder"})

    assert message =~ "crew.ask"

    assert {:ok,
            %Call{
              kind: :launch,
              tool: "execution",
              action: "run",
              target: "r:local.demo:1.0.0"
            }} =
             Binding.resolve("execution.run", %{
               "reference" => "r:local.demo:1.0.0",
               "function" => "api#run",
               "args" => %{}
             })
  end

  test "a tool named without a dot carries its action in the arguments" do
    assert {:ok, %Call{kind: :hand, tool: "files", action: "read", args: %{"path" => "a"}}} =
             Binding.resolve("files", %{"action" => "read", "path" => "a"})

    assert {:ok, %Call{kind: :catalog, tool: "notes", action: "read"}} =
             Binding.resolve("notes", %{"action" => "read"})

    assert {:error, "unknown tool: notes"} = Binding.resolve("notes", %{})
  end

  @second_action "An operation's arguments name no action: its name does."

  test "a dotted name whose arguments name an action is refused with the one sentence, " <>
         "whatever the action: the same, another, or null" do
    for action <- ["read", "keep", nil] do
      assert Binding.resolve("notes.read", %{"action" => action, "name" => "x"}) ==
               {:error, {:invalid_argument, @second_action}}
    end

    # Refused, the call is recorded as of no kind.
    refused = Binding.resolve("notes.read", %{"action" => "keep"})
    assert %{kind: "unknown"} = Aqua.Loop.recorded("notes.read", refused)
  end

  test "a dotted name of no operation is refused with the fixed sentence, naming nothing sent" do
    for name <- ["notes.read.x", "Notes.read", "my-notes.read", "notes.", ".read"] do
      assert Binding.resolve(name, %{}) ==
               {:error,
                {:invalid_argument, "What was sent is not an operation's name, tool.action."}}
    end
  end

  test "the handed form keeps its one action, and an outside tool's own action argument " <>
         "reaches its call untouched" do
    assert {:ok, %Call{kind: :catalog, tool: "notes", action: "read", args: args}} =
             Binding.resolve("notes", %{"action" => "read", "name" => "x"})

    assert args == %{"name" => "x"}

    assert {:ok, %Call{kind: :external, tool: "github:search", args: outside}} =
             Binding.resolve("github__search", %{"action" => "open", "q" => "x"})

    assert outside == %{"action" => "open", "q" => "x"}
  end

  test "no call passes the policy as one operation and runs as another: the action a call " <>
         "is offered under is the one its dispatch sends, in either form" do
    for {name, args} <- [
          {"notes.read", %{"id" => "n"}},
          {"notes", %{"action" => "read", "id" => "n"}},
          {"files.read", %{"path" => "a"}},
          {"files", %{"action" => "read", "path" => "a"}}
        ] do
      assert {:ok, %Call{action: action, args: resolved} = call} = Binding.resolve(name, args)
      # What dispatch puts back (`Map.put(args, "action", call.action)`)
      # overwrites nothing the caller sent.
      refute Map.has_key?(resolved, "action")
      assert Aqua.Loop.Policy.label(call) == call.tool <> "." <> action
    end
  end

  test "the ui event, external servers and catalog actions resolve to their kinds" do
    assert {:ok, %Call{kind: :ui, tool: "ui", action: "navigate"}} =
             Binding.resolve("ui", %{"action" => "navigate"})

    assert {:ok, %Call{kind: :external, tool: "github:search", target: "github:search"}} =
             Binding.resolve("github__search", %{"q" => "x"})

    assert Binding.outside_name("github:search") == {:ok, "github__search"}
    assert Binding.host_name("github__search") == {:ok, "github:search"}

    assert {:ok, %Call{kind: :catalog, tool: "notes", action: "read"}} =
             Binding.resolve("notes.read", %{"id" => "n"})

    assert {:error, "unknown tool: nope.thing"} = Binding.resolve("nope.thing", %{})
    assert {:error, "unknown tool: bare"} = Binding.resolve("bare", %{})
  end

  test "an outside tool's name spells one key, which it reads back as, and no other name " <>
         "holding __ is an outside tool's" do
    # A server's resources and prompts are spelled `<server>__resources` and
    # `<server>__prompts`, which no tool's name can take.
    for key <- [
          "github:search",
          "a-b:c_d",
          "_x:y_",
          "A1:-b",
          "MCP:x",
          "gh:" <> String.duplicate("t", 60),
          "a:@resources",
          "a:@prompts"
        ] do
      assert {:ok, name} = Binding.outside_name(key), key
      assert Binding.host_name(name) == {:ok, key}, key
      assert {:ok, %Call{kind: :external, tool: ^key, target: ^key}} = Binding.resolve(name, %{})
    end

    # A server or a tool holding `__`, a server ending in `_` or a tool
    # beginning with one, the server `mcp`, a tool named as a server's
    # resources or prompts, a character outside the grammar, a whole name
    # past 64 characters.
    for key <- [
          "a__b:c",
          "a:b__c",
          "a_:b",
          "a:_b",
          "mcp:x",
          "a:resources",
          "a:prompts",
          "a:@other",
          "a:@",
          "a b:c",
          "a:b.c",
          "a:b/c",
          ":b",
          "a:",
          "gh:" <> String.duplicate("t", 61)
        ] do
      assert Binding.outside_name(key) == :error, key
    end

    for name <- [
          "a___b",
          "a__b__c",
          "mcp__x",
          "a__@resources",
          "__x",
          "x__",
          "gh__" <> String.duplicate("t", 61)
        ] do
      assert Binding.host_name(name) == :error, name
      assert {:error, "unknown tool: " <> ^name} = Binding.resolve(name, %{}), name
    end
  end

  test "an argument the canonical form has no form for, at any depth, is refused " <>
         "invalid_argument before the call resolves: a null, a decimal, a number past 2^53 - 1" do
    assert {:error,
            {:invalid_argument,
             "github__search: the argument q is null; leave it out to keep it as it stands, or give it a value. An argument that can be cleared names the value that clears it in its description"}} =
             Binding.resolve("github__search", %{"q" => nil})

    assert {:error, {:invalid_argument, "files.read: the argument opts.lines.1 is null; " <> _}} =
             Binding.resolve("files.read", %{"path" => "a", "opts" => %{"lines" => [1, nil]}})

    assert {:error,
            {:invalid_argument,
             "github__search: the argument page.size is a decimal number; give a whole " <>
               "number, or the number as text"}} =
             Binding.resolve("github__search", %{"q" => "x", "page" => %{"size" => 2.0}})

    too_large = Prima.JCS.max_safe_integer() + 1

    assert {:error,
            {:invalid_argument,
             "notes.read: the argument ids.0 is too large a number; give it as text"}} =
             Binding.resolve("notes.read", %{"ids" => [too_large]})

    assert {:ok, %Call{args: %{"ids" => [9_007_199_254_740_991]}}} =
             Binding.resolve("notes.read", %{"ids" => [Prima.JCS.max_safe_integer()]})

    # Refused, the call is recorded as of no kind.
    for value <- [1.5, too_large] do
      args = %{"action" => "read", "path" => "data/a", "options" => %{"value" => value}}
      refused = Binding.resolve("files", args)
      assert {:error, {:invalid_argument, "files: the argument options.value is " <> _}} = refused
      assert %{kind: "unknown"} = Aqua.Loop.recorded("files", refused)
    end
  end

  test "a result renders as the text the model reads, bounded" do
    {:ok, hand} = Binding.resolve("files.read", %{"path" => "a"})

    lines = %{"content" => "1\tline 1", "start" => 1, "end" => 1, "total-lines" => 1}

    assert %{text: text, is_error: false} =
             Binding.render(hand, {:ok, %{output: %{"ok" => lines}}})

    assert Jason.decode!(text) == lines

    # The reagent's own failure is its result, which the model reads as an
    # error; CYFR's error names its source.
    failure = %{"refused" => %{"reason" => "not_found", "message" => "no a"}}

    assert %{text: "Error: " <> said, is_error: true} =
             Binding.render(hand, {:ok, %{output: %{"err" => failure}}})

    assert Jason.decode!(said) == failure
    assert %{text: "Error: " <> _, is_error: true} = Binding.render(hand, {:error, "boom"})

    # An http method's body reads as its text.
    {:ok, get} = Binding.resolve("http.get", %{"url" => "https://example.com"})

    response = %{
      "status" => 200,
      "content-type" => "text/plain",
      "headers" => [],
      "body" => "aGk=",
      "truncated" => false
    }

    assert %{text: text} = Binding.render(get, {:ok, %{output: %{"ok" => response}}})
    assert Jason.decode!(text)["body"] == "hi"

    # A launched reagent's result is read for nothing: the model reads it whole.
    {:ok, launch} =
      Binding.resolve("execution.run", %{
        "reference" => "r:local.demo",
        "function" => "api#run",
        "args" => %{}
      })

    assert %{text: text, is_error: false} =
             Binding.render(launch, {:ok, %{output: %{"err" => "the reagent's own"}}})

    assert Jason.decode!(text) == %{"err" => "the reagent's own"}

    {:ok, ext} = Binding.resolve("github__search", %{})

    assert %{text: "Error from external server 'github:search': " <> _, is_error: true} =
             Binding.render(ext, {:error, :timeout})

    {:ok, cat} = Binding.resolve("notes.read", %{})
    long = String.duplicate("x", Binding.max_result_bytes() + 10)
    assert %{text: text} = Binding.render(cat, {:ok, long})
    assert byte_size(text) < byte_size(long) + 100
    assert text =~ "truncated: 10 more bytes"
  end

  test "a launch and the ui event are not dispatched by the table" do
    {:ok, launch} = Binding.resolve("execution.run", %{"reference" => "r:local.demo:1.0.0"})
    assert {:error, {:not_dispatchable, :launch}} = Binding.dispatch(launch, %{})
    {:ok, ui} = Binding.resolve("ui", %{"action" => "navigate"})
    assert {:error, {:not_dispatchable, :ui}} = Binding.dispatch(ui, %{})
  end
end
