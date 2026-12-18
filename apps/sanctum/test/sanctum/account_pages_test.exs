# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.AccountPagesTest do
  @moduledoc """
  What the account pages say they read (`/account/reads.json`): the
  pages this checkout ships say they read what the vector's requests carry
  (`tests/fixtures/confirm_words.json`), and any other answer reads
  nothing, so a request carries only what every version reads.
  """

  use ExUnit.Case, async: true

  alias Sanctum.AccountPages

  @root Path.expand("../../../..", __DIR__)

  test "the shipped pages read the record and its title; any other answer reads nothing" do
    %{"reads" => reads} =
      Path.join(@root, "tests/fixtures/confirm_words.json") |> File.read!() |> Jason.decode!()

    shipped = File.read!(Path.join(@root, "apps/cyfr/priv/static/account/reads.json"))
    assert Jason.decode!(shipped) == reads
    assert AccountPages.confirm_answer({:ok, 200, [], shipped}) == ["record", "title"]

    for answer <- [
          {:ok, 404, [], "not found"},
          {:ok, 200, [], "{}"},
          {:ok, 200, [], ~s({"protocol":"cyfr-account-pages/v2","confirm":["record"]})},
          {:ok, 200, [], ~s({"protocol":"cyfr-account-pages/v1","confirm":["Record!"]})},
          {:ok, 200, [], ~s({"protocol":"cyfr-account-pages/v1","confirm":"record"})},
          {:error, :timeout}
        ] do
      assert AccountPages.confirm_answer(answer) == [], inspect(answer)
    end
  end
end
