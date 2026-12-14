# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.ShareOrderTest do
  @moduledoc """
  Alike shares are told apart by the order they were made in, whatever
  order they are handed in, and never as a page count.
  """
  use ExUnit.Case, async: true

  defp at(seconds), do: DateTime.add(~U[2026-12-14 10:00:00Z], seconds, :second)

  test "each share's words are its place by made time, then id, among every alike share" do
    alike = [
      %{id: "c", made_at: at(2)},
      %{id: "a", made_at: at(0)},
      %{id: "b2", made_at: at(1)},
      %{id: "b1", made_at: at(1)}
    ]

    assert Enum.map(~w(a b1 b2 c), &Prima.ShareOrder.made(&1, alike)) ==
             ["made first", "made second", "made third", "made 4th"]
  end

  test "past the third, the ordinal's suffix is English's" do
    alike = for n <- 1..23, do: %{id: "s#{String.pad_leading("#{n}", 2, "0")}", made_at: at(n)}

    assert Enum.map(~w(s11 s12 s13 s21 s22 s23), &Prima.ShareOrder.made(&1, alike)) ==
             ["made 11th", "made 12th", "made 13th", "made 21st", "made 22nd", "made 23rd"]
  end
end
