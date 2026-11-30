# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Model do
  @moduledoc """
  CYFR's own chat grammar: what Aqua's harness and Opus's program-brain
  wire speak of a conversation with a model. It names no reagent's
  interface, and the runner, the registry and publish checks do not read
  it. Aqua's brains, the shipped model reagents, export their own
  interface, `model:chat/chat@1.0.0` (its WIT is in the model crate,
  `seed/entries/local/r/openai/2.0.0/src/wit/chat.wit`), which Aqua calls
  as any JSON caller would; the JSON-form documents it sends and expects
  are `tests/fixtures/model_chat.json`.

    * a chat request: `model`, `system?`, `messages` (`user`/`assistant`/
      `tool` roles; content a string or typed blocks: `text`, `image`,
      `document`, `tool_call {id, name, arguments, provider_data?}`,
      `tool_result {tool_call_id, name, content, is_error?}`), `tools?`
      (`name`, `description`, `parameters`), `provider_tools?`,
      `max_tokens?`, `temperature?`, `options?` (an object of the options
      a brain declares, by name, each value of its option's kind).
    * a chat response: `model`, `content` (`text` and `tool_call`
      blocks), `stop_reason` (`end_turn | tool_call | max_tokens |
      content_filter | other`), `usage` (`input_tokens`, `output_tokens`,
      `cache_read_tokens`, `cache_write_tokens`).
    * what a brain can do: `provider`, `tools`, `provider_tools`,
      `media_types`, `streaming`, `defaults`, `options?` (`t:option/0`;
      absent is none), and for one model its `context_window`,
      `max_output_tokens` and `max_input_tokens` where the provider
      bounds the input on its own.

  While a chat runs, the brain streams its answer on its run's events:
  `text.delta {text}`, `tool_call.start {index, id, name}`,
  `tool_call.delta {index, arguments}`, `tool_call.end {index}`, `usage
  {usage}`, `stop {stop_reason}` and `declined {declined}`, the last
  carrying the JSON form of the result's `declined` value: the model's
  refusal is the brain's result, never CYFR's error.

  This module checks the options a caller sets per brain (`options/1`,
  `check_chat_request/2`); running a brain is the assistant's
  (`Aqua.Models`). A brain that declares no options ignores a request's
  `options`, and the host sends none it did not declare
  (`Aqua.Loop.Request.build/1` refuses an option it does not know).
  """

  @option_kinds ~w(enum string integer boolean)
  @option_members ~w(name kind values default)

  @typedoc """
  One option `describe` declares, as the wire carries it: `"name"` (a
  non-empty string, unique in the list), `"kind"` (one of
  `option_kinds/0`), `"values"` (an enum's non-empty list of distinct
  non-empty strings, and only an enum's) and `"default"` (optional, a
  value of the kind: one of an enum's values, a string, an integer or a
  boolean). No other member.
  """
  @type option :: %{String.t() => String.t() | [String.t()] | integer() | boolean()}

  @typedoc "A refusal naming the member it is about, e.g. `options[1].default`."
  @type invalid :: {:invalid, String.t()}

  @typedoc """
  What a planner needs to size a request: the model's context window,
  its output ceiling and its input ceiling where the provider bounds the
  input on its own, the provider tools and media types the brain
  offers, whether it streams, and its default `max_tokens`.

  Every limit is a positive integer or `nil`; a limit `describe` leaves
  out or answers as zero, negative or not an integer reads as `nil`,
  never as zero, so a malformed ceiling loosens nothing and tightens
  nothing. Only `context_window` is required: an input ceiling never
  stands in for the window. `options` are the options `describe`
  declares (`options/1`).
  """
  @type capabilities :: %{
          context_window: pos_integer(),
          max_output_tokens: pos_integer() | nil,
          max_input_tokens: pos_integer() | nil,
          provider_tools: [String.t()],
          media_types: [String.t()],
          streaming: boolean(),
          default_max_tokens: pos_integer() | nil,
          options: [option()]
        }

  @doc "The kinds an option may be, as the wire spells them."
  @spec option_kinds() :: [String.t()]
  def option_kinds, do: @option_kinds

  @doc """
  The options a `describe` answer declares, as they are, or the member
  that breaks `t:option/0`. An answer with no `options` declares none.
  """
  @spec options(map()) :: {:ok, [option()]} | {:error, invalid()}
  def options(described) when is_map(described) do
    case Map.fetch(described, "options") do
      :error -> {:ok, []}
      {:ok, options} when is_list(options) -> declared(options)
      {:ok, _other} -> invalid("options")
    end
  end

  defp declared(options) do
    options
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, MapSet.new()}, fn {option, index}, {:ok, names} ->
      at = "options[#{index}]"

      with :ok <- option(option, at) do
        if MapSet.member?(names, option["name"]),
          do: {:halt, invalid(at <> ".name")},
          else: {:cont, {:ok, MapSet.put(names, option["name"])}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, _names} -> {:ok, options}
      error -> error
    end
  end

  defp option(%{} = option, at) do
    cond do
      (unknown = Map.keys(option) -- @option_members) != [] ->
        invalid("#{at}.#{hd(Enum.sort(unknown))}")

      not (is_binary(option["name"]) and option["name"] != "") ->
        invalid(at <> ".name")

      option["kind"] not in @option_kinds ->
        invalid(at <> ".kind")

      not values?(option) ->
        invalid(at <> ".values")

      Map.has_key?(option, "default") and not of_kind?(option, option["default"]) ->
        invalid(at <> ".default")

      true ->
        :ok
    end
  end

  defp option(_other, at), do: invalid(at)

  defp values?(%{"kind" => "enum", "values" => [_ | _] = values}),
    do: Enum.all?(values, &(is_binary(&1) and &1 != "")) and Enum.uniq(values) == values

  defp values?(%{"kind" => "enum"}), do: false
  defp values?(option), do: not Map.has_key?(option, "values")

  defp of_kind?(%{"kind" => "enum", "values" => values}, value), do: value in values
  defp of_kind?(%{"kind" => "string"}, value), do: is_binary(value)
  defp of_kind?(%{"kind" => "integer"}, value), do: is_integer(value)
  defp of_kind?(%{"kind" => "boolean"}, value), do: is_boolean(value)

  @doc """
  Whether a `chat` request's `options` hold to the grammar under
  `declared` (`options/1`): every option the request sets is one
  `declared` names, with a value of its kind. The other members are the
  brain's to read.
  """
  @spec check_chat_request(map(), [option()]) :: :ok | {:error, invalid()}
  def check_chat_request(request, declared) when is_map(request) and is_list(declared),
    do: set_options(request, Map.new(declared, &{&1["name"], &1}))

  defp set_options(%{"options" => set}, declared) when is_map(set) do
    set
    |> Enum.sort()
    |> Enum.find_value(:ok, fn {name, value} ->
      case declared do
        %{^name => option} ->
          if of_kind?(option, value), do: nil, else: invalid("options.#{name}")

        _undeclared ->
          invalid("options.#{name}")
      end
    end)
  end

  defp set_options(%{"options" => _other}, _declared), do: invalid("options")
  defp set_options(%{}, _declared), do: :ok

  defp invalid(member), do: {:error, {:invalid, member}}
end
