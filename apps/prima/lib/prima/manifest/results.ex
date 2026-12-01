# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Manifest.Results do
  @moduledoc """
  A reagent manifest's `results` block: the shape (`Prima.Canvas.Shape`)
  of what each of its functions answers, by the function's canonical name
  (`Prima.TinctureWire.function_name?/1`).

      "results": {"api#quote": {"type": "object", "fields": {"price": {"type": "number"}}}}

  The block is presentational to the release digest: it decides nothing a
  consent covers, and a feed binding copies the shape of its function
  when it is bound.
  """

  alias Prima.Canvas.Shape

  @max_operations 64

  @typedoc "Function name to normalized shape."
  @type t :: %{String.t() => Shape.t()}

  @doc "The most functions a block may name."
  @spec max_operations() :: pos_integer()
  def max_operations, do: @max_operations

  @doc """
  Whether `name` is a function name a block may key: a canonical name
  (`Prima.TinctureWire.function_name?/1`).
  """
  @spec function?(term()) :: boolean()
  def function?(name), do: Prima.TinctureWire.function_name?(name)

  @doc """
  A decoded `results` block: an object of 0 to #{@max_operations}
  function names, each mapped to a shape. Answers each shape normalized,
  or the first refusal in the form `Prima.Manifest`'s other block checks
  answer, `{:invalid_results, sentence}`; operations are read in sorted
  order.
  """
  @spec validate(term()) :: {:ok, t()} | {:error, {:invalid_results, String.t()}}
  def validate(block) when is_map(block) and not is_struct(block) do
    if map_size(block) > @max_operations do
      refuse("results names at most #{@max_operations} functions")
    else
      block
      |> Enum.sort()
      |> Enum.reduce_while({:ok, %{}}, fn {name, shape}, {:ok, acc} ->
        case operation(name, shape) do
          {:ok, normalized} -> {:cont, {:ok, Map.put(acc, name, normalized)}}
          refusal -> {:halt, refusal}
        end
      end)
    end
  end

  def validate(_block), do: refuse("results must be an object of function names to shapes")

  defp operation(name, shape) do
    if function?(name) do
      case Shape.validate(shape) do
        {:ok, normalized} ->
          {:ok, normalized}

        {:error, %{path: path, reason: reason}} ->
          refuse(
            "results.#{name}: the shape at #{where(path)} is refused for " <>
              Map.fetch!(Shape.reasons(), reason)
          )
      end
    else
      refuse("results keys are functions' canonical names, as api#quote")
    end
  end

  defp where(""), do: "its root"
  defp where(path), do: path

  defp refuse(sentence), do: {:error, {:invalid_results, sentence}}
end
