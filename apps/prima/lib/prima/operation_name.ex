# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.OperationName do
  @moduledoc """
  An operation's one built-in name, `tool.action`, and its only
  definition: the grammar of a part (`part?/1`), the one reader
  (`parse/1`), the one writer (`name/2`) and the dotted door's conversion
  to the gate's form (`call/2`).

  A tool and an action are each a lowercase identifier whose underscores
  join non-empty words, at most 63 characters, so a name holds exactly
  one dot and splits one way. `Prima.Operation.validate!/1` holds every
  declared operation to it. An outside server's tool (`server:tool`)
  holds a colon, which no part admits, and keeps its own reader.

  `name/2` writes only parts already admitted: a declared operation's,
  or what `parse/1` or `call/2` read. It raises on anything else, so it
  never writes what a caller sent; a label of such input keeps its own
  interpolation.
  """

  @typedoc "An operation's name, `tool.action`."
  @type t :: String.t()

  @max_part 63
  @part ~r/\A[a-z][a-z0-9]*(?:_[a-z0-9]+)*\z/

  @second_action "An operation's arguments name no action: its name does."

  @doc "Whether `part` is a tool or an action: a lowercase identifier of at most 63 characters."
  @spec part?(term()) :: boolean()
  def part?(part),
    do: is_binary(part) and byte_size(part) <= @max_part and Regex.match?(@part, part)

  @doc """
  The tool and action `name` names: `{:ok, {tool, action}}` for a name
  of one dot between two parts, `:error` otherwise.
  """
  @spec parse(term()) :: {:ok, {String.t(), String.t()}} | :error
  def parse(name) when is_binary(name) do
    with [tool, action] <- String.split(name, "."),
         true <- part?(tool) and part?(action) do
      {:ok, {tool, action}}
    else
      _ -> :error
    end
  end

  def parse(_name), do: :error

  @doc "The name of `tool`'s `action`. Raises on a part outside the grammar."
  @spec name(String.t(), String.t()) :: t()
  def name(tool, action) do
    unless part?(tool) and part?(action),
      do: raise(ArgumentError, "not an operation's tool and action: #{inspect({tool, action})}")

    tool <> "." <> action
  end

  @doc """
  The gate's form of a call a dotted door received: `{:ok, {tool, args}}`
  with the action among `args`, for `name` (or the pair `{tool, action}`)
  and `args`. Refused `{:invalid_argument, sentence}` when `args` already
  hold the key `"action"`, whatever its value, or when `name` is not an
  operation's name. A door calls it once, before any check of its own.
  """
  @spec call(t() | {String.t(), String.t()}, map()) ::
          {:ok, {String.t(), map()}} | {:error, {:invalid_argument, String.t()}}
  def call(name, args) when is_map(args) and not is_struct(args) do
    case pair(name) do
      :error ->
        {:error, {:invalid_argument, "#{shown(name)} is not an operation's name, tool.action."}}

      {:ok, _pair} when is_map_key(args, "action") ->
        {:error, {:invalid_argument, @second_action}}

      {:ok, {tool, action}} ->
        {:ok, {tool, Map.put(args, "action", action)}}
    end
  end

  defp pair({tool, action}) do
    if part?(tool) and part?(action), do: {:ok, {tool, action}}, else: :error
  end

  defp pair(name), do: parse(name)

  defp shown(name) when is_binary(name), do: name
  defp shown({tool, action}) when is_binary(tool) and is_binary(action), do: tool <> "." <> action
  defp shown(other), do: inspect(other)
end
