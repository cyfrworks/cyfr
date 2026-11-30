# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ModelChat do
  @moduledoc """
  Aqua's brains as a caller meets them: the model reagents' own
  interface, `model:chat/chat@1.0.0`, which `chat.wit` in the model crate
  (`seed/entries/local/r/openai/2.0.0/src/wit/chat.wit`) defines and
  nothing in CYFR's runtime, registry or publish checks reads. Aqua calls
  it by its qualified names, as any JSON caller would, through the same
  boundary (`Prima.Call`, `Prima.JsonForm`).

  Two spellings meet here, and only here:

    * Aqua's own, CYFR's chat grammar (`Prima.Model`): snake_case
      members, typed blocks with a `"type"`, a message's content a string
      or blocks, a tool call's arguments and provider data as objects,
      options as an object by name;
    * the interface's JSON form: kebab-case members, a block as
      `{"case": value}`, a message's content as blocks only (text is one
      `text` block), a JSON value as its text, options as a list of
      settings each `{"name", "value": {"string" | "integer" | "boolean": v}}`.

  `chat/1`, `describe/1` and `models/0` build the call documents Aqua
  sends; `response/1`, `description/1` and `listing/1` read what a brain
  answers. A brain's answer is its result: `{:declined, declined}` is the
  model's or its provider's refusal, the result's `err` case kept in its
  JSON form (`%{"kind", "message", "provider"}`, `kind` as WIT spells it,
  `rate-limited`), never CYFR's error. An answer that is neither case of
  the function's result is `{:error, :misfit}`: the runner checks a
  result against the function's own types, so only a reagent whose
  function of the same name answers another shape gives one.

  `tests/fixtures/model_chat.json` holds the calls and results Aqua's
  tests and the model crate's library tests read.
  """

  @chat "model:chat/chat@1.0.0#chat"
  @describe "model:chat/chat@1.0.0#describe"
  @models "model:chat/chat@1.0.0#models"

  # Prima.Model's stop reasons and usage members as the interface spells
  # them.
  @stop_reasons %{
    "end-turn" => "end_turn",
    "tool-call" => "tool_call",
    "max-tokens" => "max_tokens",
    "content-filter" => "content_filter",
    "other" => "other"
  }
  @usage %{
    "input-tokens" => "input_tokens",
    "output-tokens" => "output_tokens",
    "cache-read-tokens" => "cache_read_tokens",
    "cache-write-tokens" => "cache_write_tokens"
  }

  @typedoc "A brain's refusal: the result's `declined`, in its JSON form."
  @type declined :: %{String.t() => String.t() | nil}

  @doc "The interface's three functions by their canonical names."
  @spec functions() :: %{chat: String.t(), describe: String.t(), models: String.t()}
  def functions, do: %{chat: @chat, describe: @describe, models: @models}

  # ---------------------------------------------------------------------------
  # Calls
  # ---------------------------------------------------------------------------

  @doc """
  The call of `chat` for `request`, a chat request in Prima.Model's
  grammar (`Aqua.Loop.Request.build/1`): every member the interface
  names, in its JSON form; a member the grammar leaves out or sets to
  nil is left out, and anything the interface does not name is not sent.
  """
  @spec chat(map()) :: Prima.Call.t()
  def chat(request) when is_map(request) do
    form =
      %{
        "model" => request["model"],
        "messages" => Enum.map(List.wrap(request["messages"]), &message/1)
      }
      |> put("system", request["system"])
      |> put("tools", tools(request["tools"]))
      |> put("provider-tools", request["provider_tools"])
      |> put("max-tokens", request["max_tokens"])
      |> put("temperature", request["temperature"])
      |> put("options", settings(request["options"]))

    call(@chat, %{"request" => form})
  end

  @doc "The call of `describe`: the brain itself for nil, else one model."
  @spec describe(String.t() | nil) :: Prima.Call.t()
  def describe(nil), do: call(@describe, %{})
  def describe(model) when is_binary(model), do: call(@describe, %{"model" => model})

  @doc "The call of `models`: the models the brain's key reaches."
  @spec models() :: Prima.Call.t()
  def models, do: call(@models, %{})

  defp call(function, args) do
    {:ok, call} = Prima.Call.new(function, args)
    call
  end

  @doc """
  One message of Prima.Model's grammar in the interface's JSON form: its
  content as blocks only, text content one `text` block, each block's
  members as WIT spells them, and a JSON value the grammar holds as an
  object (a tool call's arguments, its provider data) as that value's
  text. A block the interface has no case for is not sent.
  """
  @spec message(map()) :: map()
  def message(%{"role" => role, "content" => content}) do
    %{"role" => role, "content" => blocks(content)}
  end

  defp blocks(text) when is_binary(text), do: [%{"text" => text}]
  defp blocks(blocks) when is_list(blocks), do: Enum.flat_map(blocks, &block/1)
  defp blocks(_none), do: []

  defp block(%{"type" => "text", "text" => text}), do: [%{"text" => text}]

  defp block(%{"type" => "image"} = block),
    do: [%{"image" => %{"media-type" => block["media_type"], "data" => block["data"]}}]

  defp block(%{"type" => "document"} = block) do
    [
      %{
        "document" =>
          put(
            %{"media-type" => block["media_type"], "data" => block["data"]},
            "filename",
            block["filename"]
          )
      }
    ]
  end

  defp block(%{"type" => "tool_call"} = block) do
    [
      %{
        "tool-call" =>
          %{
            "id" => block["id"],
            "name" => block["name"],
            "arguments" => text(block["arguments"] || %{})
          }
          |> put("provider-data", block["provider_data"] && text(block["provider_data"]))
      }
    ]
  end

  defp block(%{"type" => "tool_result"} = block) do
    [
      %{
        "tool-result" =>
          %{
            "tool-call-id" => block["tool_call_id"],
            "name" => block["name"],
            "content" => block["content"]
          }
          |> put("is-error", block["is_error"])
      }
    ]
  end

  defp block(_other), do: []

  defp tools(tools) when is_list(tools) do
    for tool <- tools do
      %{
        "name" => tool["name"],
        "description" => tool["description"] || "",
        "parameters" => text(tool["parameters"] || %{"type" => "object"})
      }
    end
  end

  defp tools(_none), do: nil

  # An option's value as the interface's `option-value`: an enum's value
  # and a string's are text, an integer an s64, a boolean a bool. Settings
  # go in name order.
  defp settings(options) when is_map(options) and map_size(options) > 0 do
    options
    |> Enum.sort()
    |> Enum.map(fn {name, value} -> %{"name" => name, "value" => option_value(value)} end)
  end

  defp settings(_none), do: nil

  defp option_value(value) when is_boolean(value), do: %{"boolean" => value}
  defp option_value(value) when is_integer(value), do: %{"integer" => value}
  defp option_value(value) when is_binary(value), do: %{"string" => value}

  defp text(value) when is_binary(value), do: value
  defp text(value), do: Jason.encode!(value)

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  # ---------------------------------------------------------------------------
  # Results
  # ---------------------------------------------------------------------------

  @doc """
  A `chat` result read as Prima.Model's chat response: `model`,
  `content` (`text` and `tool_call` blocks, a call's arguments and
  provider data read from their text, an argument text that is not JSON
  kept as text), `stop_reason` and `usage` in the grammar's spelling.
  """
  @spec response(term()) :: {:ok, map()} | {:declined, declined()} | {:error, :misfit}
  def response(%{"ok" => %{"content" => content, "stop-reason" => stop} = ok})
      when is_list(content) and is_map_key(@stop_reasons, stop) do
    {:ok,
     %{
       "model" => ok["model"],
       "content" => Enum.flat_map(content, &answer_block/1),
       "stop_reason" => @stop_reasons[stop],
       "usage" => usage(ok["usage"])
     }}
  end

  def response(result), do: declined(result)

  defp answer_block(%{"text" => text}) when is_binary(text),
    do: [%{"type" => "text", "text" => text}]

  defp answer_block(%{"tool-call" => %{} = call}) do
    [
      %{
        "type" => "tool_call",
        "id" => call["id"],
        "name" => call["name"],
        "arguments" => value(call["arguments"]),
        "provider_data" => call["provider-data"] && value(call["provider-data"])
      }
    ]
  end

  defp answer_block(_other), do: []

  defp usage(%{} = usage),
    do: for({member, n} <- usage, is_map_key(@usage, member), into: %{}, do: {@usage[member], n})

  defp usage(_none), do: %{}

  defp value(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, decoded} -> decoded
      {:error, _not_json} -> text
    end
  end

  defp value(other), do: other

  @doc """
  A `describe` result read as Prima.Model's description, the shape
  `Prima.Model.options/1` and `Aqua.Models.capabilities/5` read:
  `provider`, `tools`, `provider_tools`, `media_types`, `streaming`,
  `defaults` (`max_tokens` when the brain names one), `options` (each
  `name`, `kind`, an enum's `values`, and `default` when one is given),
  and the model asked about's `context_window`, `max_output_tokens` and
  `max_input_tokens`. An option of a kind the interface does not name is
  passed on as the grammar's refusal reads it, by its member.
  """
  @spec description(term()) :: {:ok, map()} | {:declined, declined()} | {:error, :misfit}
  def description(%{"ok" => %{} = ok}) do
    model = if is_map(ok["model"]), do: ok["model"], else: %{}

    described =
      %{
        "provider" => ok["provider"],
        "tools" => ok["tools"],
        "provider_tools" => ok["provider-tools"],
        "media_types" => ok["media-types"],
        "streaming" => ok["streaming"],
        "defaults" => put(%{}, "max_tokens", ok["default-max-tokens"])
      }
      |> put("options", declarations(ok["options"]))
      |> put("context_window", model["context-window"])
      |> put("max_output_tokens", model["max-output-tokens"])
      |> put("max_input_tokens", model["max-input-tokens"])

    {:ok, described}
  end

  def description(result), do: declined(result)

  defp declarations(options) when is_list(options), do: Enum.map(options, &declaration/1)
  defp declarations(_none), do: nil

  defp declaration(%{"name" => name, "kind" => kind} = option) do
    %{"name" => name}
    |> Map.merge(kind(kind))
    |> put("default", default(option["default"]))
  end

  defp declaration(other), do: other

  defp kind(%{"enum" => values}), do: %{"kind" => "enum", "values" => values}
  defp kind(kind) when is_binary(kind), do: %{"kind" => kind}
  defp kind(other), do: %{"kind" => other}

  defp default(%{"string" => value}), do: value
  defp default(%{"integer" => value}), do: value
  defp default(%{"boolean" => value}), do: value
  defp default(other), do: other

  @doc """
  A `models` result read as the ids it lists, in order, each a non-empty
  string.
  """
  @spec listing(term()) :: {:ok, [String.t()]} | {:declined, declined()} | {:error, :misfit}
  def listing(%{"ok" => models}) when is_list(models) do
    {:ok,
     models
     |> Enum.map(&(is_map(&1) && &1["id"]))
     |> Enum.filter(&(is_binary(&1) and &1 != ""))}
  end

  def listing(result), do: declined(result)

  defp declined(%{"err" => %{"kind" => kind, "message" => message} = declined})
       when is_binary(kind) and is_binary(message),
       do: {:declined, declined}

  defp declined(_misfit), do: {:error, :misfit}
end
