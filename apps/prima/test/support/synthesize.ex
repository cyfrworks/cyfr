# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Test.Synthesize do
  @moduledoc """
  The one Elixir reader of the builds vector's grammar for a large text
  (`tests/fixtures/locus_builds.json`, its comment), for every test that
  reads the vector: a `template` with each `@@`, in order, replaced by its
  fill's `item` written `times` times joined by `joiner`, `{n}` in the item
  its count from 1, an item itself text or a template with fills. A text
  made is held to the entry's `sha256` before it is used.
  """

  import ExUnit.Assertions, only: [assert: 2]

  @doc "The text a synthesize entry makes, held to its sha256."
  @spec text(map()) :: binary()
  def text(%{"sha256" => sha256} = entry) do
    made = made(entry)

    assert Base.encode16(:crypto.hash(:sha256, made), case: :lower) == sha256,
           "a synthesize entry makes other bytes than its sha256 names"

    made
  end

  @doc """
  A case's text: as written, `{"base64": b}` for bytes that are no UTF-8,
  or `{"synthesize": s}` for a large one.
  """
  @spec input(binary() | map()) :: binary()
  def input(%{"base64" => b64}), do: Base.decode64!(b64)
  def input(%{"synthesize" => entry}), do: text(entry)
  def input(text) when is_binary(text), do: text

  defp made(%{"template" => template, "fills" => fills}) do
    parts = String.split(template, "@@")
    assert length(parts) == length(fills) + 1, "a template's @@ are not its fills"

    parts
    |> Enum.zip(fills ++ [nil])
    |> Enum.map(fn
      {part, nil} -> part
      {part, fill} -> [part, fill(fill)]
    end)
    |> IO.iodata_to_binary()
  end

  defp fill(%{"item" => item, "times" => times, "joiner" => joiner}) do
    item = if is_map(item), do: made(item), else: item

    1..times//1
    |> Enum.map(&String.replace(item, "{n}", Integer.to_string(&1)))
    |> Enum.intersperse(joiner)
  end
end
