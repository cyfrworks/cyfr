# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ModelChatTest do
  @moduledoc """
  Aqua's brains as a caller meets them (`Aqua.ModelChat`), held to the
  shared vector of what Aqua sends and expects
  (`tests/fixtures/model_chat.json`): every call Aqua builds is one of
  its `calls`, every one of its `results` reads as Aqua's grammar holds
  it, a `declined` result is the model's refusal, and every message is
  written as its `normalizations` say. The model crate's library tests
  read the same vector from the reagent's side.
  """

  use ExUnit.Case, async: true

  alias Aqua.ModelChat

  @vector Path.expand("../../../../tests/fixtures/model_chat.json", __DIR__)
  @external_resource @vector
  @vectors @vector |> File.read!() |> Jason.decode!()

  # The grammar request whose call is the vector's first: every block, a
  # tool, a provider tool, every option kind and the bounds set.
  @full_request %{
    "model" => "gpt-5.2",
    "system" => "You are Aqua.",
    "messages" => [
      %{
        "role" => "user",
        "content" => [
          %{"type" => "text", "text" => "What is in this picture and this file?"},
          %{"type" => "image", "media_type" => "image/png", "data" => "iVBORw0KGgo="},
          %{
            "type" => "document",
            "media_type" => "application/pdf",
            "data" => "JVBERi0xLjc=",
            "filename" => "notes.pdf"
          }
        ]
      },
      %{
        "role" => "assistant",
        "content" => [
          %{"type" => "text", "text" => "I will read it."},
          %{
            "type" => "tool_call",
            "id" => "call_1",
            "name" => "files.read",
            "arguments" => %{"path" => "data/notes.md"},
            "provider_data" => %{"item" => "fc_1"}
          }
        ]
      },
      %{
        "role" => "tool",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_call_id" => "call_1",
            "name" => "files.read",
            "content" => "# Notes",
            "is_error" => false
          }
        ]
      }
    ],
    "tools" => [
      %{
        "name" => "files.read",
        "description" => "Read a file",
        "parameters" => %{
          "type" => "object",
          "properties" => %{"path" => %{"type" => "string"}},
          "required" => ["path"]
        }
      }
    ],
    "provider_tools" => ["web_search"],
    "max_tokens" => 4096,
    "temperature" => 0.2,
    "options" => %{"effort" => "high", "budget" => 2048, "verbose" => false}
  }

  # The grammar request whose call is the vector's second, every optional
  # member left out.
  @least_request %{"model" => "gpt-5.2", "messages" => [%{"role" => "user", "content" => "hi"}]}

  describe "the calls Aqua sends" do
    test "a chat with every member is the vector's, each JSON text its value's" do
      assert comparable(ModelChat.chat(@full_request)) == comparable(call("a chat with every"))
    end

    test "the least chat is the vector's, every optional member left out" do
      assert ModelChat.chat(@least_request) == call("the least chat")
    end

    test "a chat request's nil members are left out, never sent as null" do
      request = Map.merge(@least_request, %{"system" => nil, "tools" => nil, "options" => %{}})
      assert ModelChat.chat(request) == call("the least chat")
    end

    test "describe and models are the vector's" do
      assert ModelChat.describe(nil) == call("describe without a model, the argument left out")
      assert ModelChat.describe("gpt-5.2") == call("describe one model")
      assert ModelChat.models() == call("the models the key reaches")
    end

    test "every call is a call document a model reagent's function accepts" do
      for call <- [ModelChat.chat(@full_request), ModelChat.describe(nil), ModelChat.models()] do
        assert {:ok, bytes} = Prima.Call.encode(call)
        assert Prima.Call.decode(bytes) == {:ok, call}
      end
    end

    test "every message is written as the vector's normalizations say" do
      for %{"why" => why, "grammar" => grammar, "json_form" => json_form} <-
            @vectors["normalizations"] do
        assert comparable_message(ModelChat.message(grammar)) ==
                 comparable_message(json_form),
               why
      end
    end
  end

  describe "the results Aqua reads" do
    test "a chat answered is the grammar's response, its calls' JSON read back" do
      assert ModelChat.response(result("a chat answered with text and a tool call")) ==
               {:ok,
                %{
                  "model" => "gpt-5.2-2026-10-01",
                  "content" => [
                    %{"type" => "text", "text" => "Reading the file."},
                    %{
                      "type" => "tool_call",
                      "id" => "call_2",
                      "name" => "files.read",
                      "arguments" => %{"path" => "data/a.md"},
                      "provider_data" => nil
                    }
                  ],
                  "stop_reason" => "tool_call",
                  "usage" => %{
                    "input_tokens" => 1200,
                    "output_tokens" => 40,
                    "cache_read_tokens" => 1024,
                    "cache_write_tokens" => 0
                  }
                }}

      assert {:ok, %{"stop_reason" => "end_turn", "content" => [%{"text" => "Done."}]}} =
               ModelChat.response(result("a chat answered with text, ended at its turn"))
    end

    test "a declined chat is the model's refusal, kept in its JSON form" do
      for why <- ["the provider refused the key", "the stream ended before"] do
        %{"err" => declined} = result(why)
        assert ModelChat.response(result(why)) == {:declined, declined}
      end
    end

    test "a description reads as Prima.Model's, its options as the grammar declares them" do
      assert {:ok, described} =
               ModelChat.description(result("what the reagent can do, with options"))

      assert described["provider"] == "openai"
      assert described["provider_tools"] == ["web_search"]
      assert described["defaults"] == %{"max_tokens" => 8192}
      refute Map.has_key?(described, "context_window")

      assert Prima.Model.options(described) ==
               {:ok,
                [
                  %{
                    "name" => "effort",
                    "kind" => "enum",
                    "values" => ["low", "medium", "high"],
                    "default" => "medium"
                  },
                  %{"name" => "prefix", "kind" => "string"},
                  %{"name" => "budget", "kind" => "integer", "default" => 0},
                  %{"name" => "verbose", "kind" => "boolean", "default" => false}
                ]}

      assert {:ok, one} = ModelChat.description(result("one model's limits"))
      assert one["context_window"] == 1_000_000
      assert one["max_output_tokens"] == 128_000
      refute Map.has_key?(one, "max_input_tokens")
      assert Prima.Model.options(one) == {:ok, []}
    end

    test "an unknown model is declined, as the brain's result" do
      assert {:declined, %{"kind" => "unknown-model"}} =
               ModelChat.description(result("a model the reagent does not know"))
    end

    test "a models listing reads as its ids, in order" do
      assert ModelChat.listing(result("the models the key reaches")) ==
               {:ok, ["gpt-5.2", "gpt-5.2-mini"]}
    end

    test "an answer that is neither case of the result is a misfit, never a refusal" do
      for misfit <- [%{"status" => 200, "data" => %{}}, %{"ok" => "text"}, nil, %{"err" => "x"}] do
        assert ModelChat.response(misfit) == {:error, :misfit}
        assert ModelChat.listing(misfit) == {:error, :misfit}
      end

      assert ModelChat.description(%{"err" => %{"kind" => 1}}) == {:error, :misfit}
    end
  end

  defp call(why_prefix) do
    %{"function" => function, "args" => args} =
      Enum.find(@vectors["calls"], &String.starts_with?(&1["why"], why_prefix)) ||
        flunk("no call #{inspect(why_prefix)} in the vector")

    %{"function" => function, "args" => args}
  end

  defp result(why_prefix) do
    %{"result" => result} =
      Enum.find(@vectors["results"], &String.starts_with?(&1["why"], why_prefix)) ||
        flunk("no result #{inspect(why_prefix)} in the vector")

    result
  end

  # A call compared on what it means: each JSON text read as its value,
  # and the options as a set by name, since the grammar holds them as an
  # object.
  defp comparable(%{"function" => function, "args" => %{"request" => request}}) do
    request =
      request
      |> Map.update("messages", [], &Enum.map(&1, fn m -> comparable_message(m) end))
      |> Map.update("tools", nil, fn tools ->
        Enum.map(tools, &Map.update!(&1, "parameters", fn text -> Jason.decode!(text) end))
      end)
      |> Map.update("options", nil, fn options -> Enum.sort_by(options, & &1["name"]) end)

    %{"function" => function, "args" => %{"request" => request}}
  end

  defp comparable_message(%{"content" => blocks} = message) do
    %{message | "content" => Enum.map(blocks, &comparable_block/1)}
  end

  defp comparable_block(%{"tool-call" => call}) do
    %{
      "tool-call" =>
        call
        |> Map.update!("arguments", &Jason.decode!/1)
        |> Map.update("provider-data", nil, &(&1 && Jason.decode!(&1)))
    }
  end

  defp comparable_block(block), do: block
end
