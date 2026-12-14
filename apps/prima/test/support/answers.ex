# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Test.Answers do
  @moduledoc """
  The one assertion a provider test holds a success to its declaration
  with (`Prima.Operation`'s `answers`): the answer is the entry the test
  names, and each required field of a record entry is one the entry
  cannot do without. Naming the entry is what keeps an answer of one
  variant from passing as another's.
  """

  import ExUnit.Assertions, only: [assert: 2, flunk: 1]

  @doc """
  Asserts `result` is `{:ok, answer}` and `answer` is the entry named
  `entry` of `provider`'s `tool.action`, then that the answer without
  each required field of a record entry, taken from its top in turn, is
  not; returns the answer.
  """
  @spec assert_answer(module(), String.t(), String.t(), String.t(), term()) :: term()
  def assert_answer(provider, tool, action, entry, result) do
    operation = operation!(provider, tool, action)

    answer =
      case result do
        {:ok, answer} -> answer
        other -> flunk("#{tool}.#{action} did not succeed: #{inspect(other, limit: 20)}")
      end

    error = Prima.Operation.answer_error(operation, entry, answer)
    assert error == nil, "#{tool}.#{action} is not its #{entry} answer: #{error}"

    with %Prima.Arg{type: {:record, fields}} <-
           Enum.find(Prima.Operation.entries(operation), &(&1.name == entry)),
         true <- is_map(answer) do
      for %Prima.Arg{required: true, name: name} <- fields do
        without = Map.reject(answer, fn {key, _value} -> to_string(key) == name end)

        assert Prima.Operation.answer_error(operation, entry, without) != nil,
               "#{tool}.#{action}'s #{entry} answer without #{name} still holds"
      end
    end

    answer
  end

  defp operation!(provider, tool, action) do
    Enum.find_value(provider.tools(), fn
      %{name: ^tool, operations: operations} -> Enum.find(operations, &(&1.action == action))
      _other -> nil
    end) || flunk("#{inspect(provider)} declares no #{tool}.#{action}")
  end
end
