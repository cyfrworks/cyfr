# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Prima.TextMatch do
  @moduledoc """
  Where a query's words stand in a line of text: the one comparison a
  shared thread's search finds a line by (`Arca.SharedMessages.search/5`)
  and its excerpt cuts the line around (`Aqua.RoomExcerpt`), so a line
  found always shows what it was found for.

  The words are matched as written, case folded by `String.downcase/1`
  over the whole line and the whole query, no character a pattern.
  """

  @doc """
  The byte range of `text` whose case-folded form holds `query`'s,
  `{start, stop}` with `stop` exclusive, the first and shortest such
  range at whole characters; nil where `text` does not hold it. An empty
  query is held nowhere.
  """
  @spec match(String.t(), String.t()) :: {non_neg_integer(), non_neg_integer()} | nil
  def match(text, query) when is_binary(text) and is_binary(query) do
    needle = String.downcase(query)

    cond do
      needle == "" -> nil
      not String.contains?(String.downcase(text), needle) -> nil
      true -> range(text, needle)
    end
  end

  # The fold is not one character for one character (a capital dotted I
  # folds to two code points; a sigma's fold reads its neighbours), so
  # the range is found by the fold itself: the shortest prefix whose fold
  # holds the needle ends it, and the latest start whose fold of the rest
  # of that prefix still holds it begins it.
  defp range(text, needle) do
    cuts = boundaries(text)
    stop = first(cuts, fn cut -> holds?(binary_part(text, 0, cut), needle) end)

    start =
      cuts
      |> Enum.take_while(&(&1 < stop))
      |> Enum.reverse()
      |> Enum.find(0, fn cut -> holds?(binary_part(text, cut, stop - cut), needle) end)

    {start, stop}
  end

  defp holds?(piece, needle), do: String.contains?(String.downcase(piece), needle)

  # The byte offsets at which a character starts, and the text's end.
  defp boundaries(text) do
    {cuts, _at} =
      text
      |> String.codepoints()
      |> Enum.map_reduce(0, fn point, at -> {at + byte_size(point), at + byte_size(point)} end)

    cuts
  end

  # The first of the ascending `cuts` for which `held?` holds, by halving:
  # a prefix that holds the needle stays holding it as it grows.
  defp first(cuts, held?) do
    cuts = List.to_tuple(cuts)
    search(cuts, held?, 0, tuple_size(cuts) - 1)
  end

  defp search(cuts, _held?, low, high) when low >= high, do: elem(cuts, high)

  defp search(cuts, held?, low, high) do
    mid = div(low + high, 2)

    if held?.(elem(cuts, mid)),
      do: search(cuts, held?, low, mid),
      else: search(cuts, held?, mid + 1, high)
  end
end
