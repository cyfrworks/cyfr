# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.Answer do
  @moduledoc """
  A reagent's answer as a person reads it first: when it is a `result`'s
  error case (`Prima.JsonForm.answer_case/1`), the words of that error,
  ahead of the run's technical outcome, which says only that the run
  completed.
  """

  @max_words 300

  @doc """
  The words of `answer`'s error case: its text, or the texts it holds
  joined, at most #{@max_words} characters; nil for an answer that is no
  error, and the error as JSON when it holds no text. An answer stored as
  its JSON text (a call's row keeps it so) is read as that JSON.
  """
  @spec err_words(term()) :: String.t() | nil
  def err_words(answer) when is_binary(answer) do
    case Jason.decode(answer) do
      {:ok, decoded} when is_map(decoded) -> err_words(decoded)
      _text -> nil
    end
  end

  def err_words(answer) do
    case {Prima.JsonForm.answer_case(answer), answer} do
      {:err, %{"err" => error}} -> error |> words() |> String.slice(0, @max_words)
      {:ok, _answer} -> nil
    end
  end

  defp words(text) when is_binary(text), do: text

  defp words(error) do
    case texts(error) do
      [] -> Jason.encode!(error)
      texts -> Enum.join(texts, "; ")
    end
  end

  defp texts(text) when is_binary(text), do: [text]

  defp texts(map) when is_map(map),
    do: map |> Enum.sort() |> Enum.flat_map(fn {_k, v} -> texts(v) end)

  defp texts(list) when is_list(list), do: Enum.flat_map(list, &texts/1)
  defp texts(_other), do: []
end
