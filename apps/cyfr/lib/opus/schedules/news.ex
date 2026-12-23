# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Schedules.News do
  @moduledoc """
  How a reagent tells a schedule that it found something: its function's
  result is a record with a field `news: option<string>`, answered as it is
  or as the `ok` of a result. `news` says how things stand now, whole, or
  is null while there is nothing to say.

  A schedule waits for it only when it says so (`wake`), and only of a
  function that declares the field (`told_by?/2`), so no other result ever
  wakes anyone.
  """

  # The longest news told, in characters; the rest is left out.
  @max_length 4000
  # The most of a function's error a schedule's last error says.
  @max_error 500

  @doc """
  Whether the function `name` of a reagent's functions document
  (`Prima.JsonForm`) tells news.
  """
  @spec told_by?([map()] | nil, String.t()) :: boolean()
  def told_by?(functions, name) when is_list(functions) and is_binary(name),
    do: Enum.any?(functions, &(&1["name"] == name and tells?(&1["result"])))

  def told_by?(_no_functions, _name), do: false

  defp tells?(%{"result" => %{"ok" => answer}}), do: news_field?(answer)
  defp tells?(result), do: news_field?(result)

  defp news_field?(%{"record" => %{"fields" => fields}}),
    do: Enum.any?(fields, &(&1["name"] == "news" and &1["type"] == %{"option" => "string"}))

  defp news_field?(_type), do: false

  @doc """
  What the answer of a function that tells news says, in its JSON form:
  the news, nil for none (a blank text says nothing), or the function's
  own error in words.
  """
  @spec read(term()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def read(answer) do
    case Prima.JsonForm.answer_case(answer) do
      :err -> {:error, answer["err"] |> words() |> String.slice(0, @max_error)}
      :ok -> {:ok, answer |> found() |> kept()}
    end
  end

  defp found(%{"ok" => answer} = result) when map_size(result) == 1, do: found(answer)
  defp found(%{"news" => news}) when is_binary(news), do: news
  defp found(_nothing), do: nil

  defp kept(nil), do: nil

  defp kept(news) do
    if String.trim(news) == "", do: nil, else: String.slice(news, 0, @max_length)
  end

  # An error's own sentence where its type holds one: the text itself, a
  # record's `message`, or the one case of a variant.
  defp words(text) when is_binary(text) and text != "", do: text
  defp words(%{"message" => text}) when is_binary(text) and text != "", do: text

  defp words(%{} = error) when map_size(error) == 1,
    do: error |> Map.values() |> hd() |> words()

  defp words(nil), do: "the reagent answered an error"
  defp words(""), do: words(nil)
  defp words(error), do: Prima.Json.safe_encode(error)
end
