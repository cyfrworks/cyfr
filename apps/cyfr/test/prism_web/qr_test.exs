# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.QRTest do
  @moduledoc """
  An invitation's QR code is drawn as `tests/fixtures/invitation_qr.json`
  holds it, the longest link this CYFR makes among its codes, which the
  console's script test reads back with a reader that is not the
  encoder's at the size drawn (`apps/cyfr/assets/test/invitation_qr`); and
  it is drawn at a whole number of pixels a module, at least two.
  """

  use ExUnit.Case, async: true

  @vectors Path.expand("../../../../tests/fixtures/invitation_qr.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  test "each link of the vector file is drawn as it holds" do
    assert [_today, _longest, _browser] = @vectors["codes"]

    for %{"why" => why, "link" => link, "svg" => svg} <- @vectors["codes"],
        do: assert(PrismWeb.QR.svg(link) == svg, why)
  end

  test "a code is drawn at a whole number of pixels a module, at least two, near 224" do
    for text <- ["cyfr", String.duplicate("x", 300), String.duplicate("y", 700)] do
      svg = PrismWeb.QR.svg(text)
      [drawn, modules] = for key <- ["width", "viewBox"], do: number(svg, key)
      assert rem(drawn, modules) == 0 and div(drawn, modules) >= 2, text
      assert drawn <= 224 or div(drawn, modules) == 2, text
    end
  end

  defp number(svg, "viewBox") do
    [_, side] = Regex.run(~r/viewBox="0 0 (\d+) \d+"/, svg)
    String.to_integer(side)
  end

  defp number(svg, key) do
    [_, value] = Regex.run(~r/ #{key}="(\d+)"/, svg)
    String.to_integer(value)
  end
end
