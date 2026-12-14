# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.AnswersTest do
  use ExUnit.Case, async: true

  alias Prima.{Arg, Operation}
  alias Prima.Test.Answers

  # A refresh of one program answers {refreshed}; of all, {refreshed, failed}.
  defmodule Refreshing do
    @moduledoc false
    def tools do
      record = &Arg.new(&1, {:record, &2})
      refreshed = Arg.new("refreshed", {:array, Arg.new(nil, :string)}, required: true)
      failed = Arg.new("failed", {:array, Arg.new(nil, :string)}, required: true)

      [
        Operation.tool([
          Operation.new("programs", "refresh", "Refresh", [],
            kind: :write,
            planes: [:external],
            answers: [record.("one", [refreshed]), record.("all", [refreshed, failed])]
          )
        ])
      ]
    end
  end

  test "an answer is held to the entry the test names, and each required field to the entry" do
    assert Answers.assert_answer(
             Refreshing,
             "programs",
             "refresh",
             "one",
             {:ok, %{refreshed: []}}
           ) ==
             %{refreshed: []}

    assert Answers.assert_answer(
             Refreshing,
             "programs",
             "refresh",
             "all",
             {:ok, %{refreshed: [], failed: []}}
           )

    # A refresh of all without its failures does not pass as one.
    assert_raise ExUnit.AssertionError, ~r/not its all answer.*failed/s, fn ->
      Answers.assert_answer(Refreshing, "programs", "refresh", "all", {:ok, %{refreshed: []}})
    end

    assert_raise ExUnit.AssertionError, ~r/did not succeed/, fn ->
      Answers.assert_answer(Refreshing, "programs", "refresh", "one", {:error, :refused})
    end
  end
end
