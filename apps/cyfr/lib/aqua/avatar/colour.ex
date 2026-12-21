# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Avatar.Colour do
  @moduledoc """
  The one colour an avatar knows: `#` and six hex digits, lower case. What
  a person types, what a drawing or a set's record says and what a picture
  is written with all pass `parse/1`, so nothing but a colour is stored or
  written out.
  """

  @type t :: String.t()

  @doc """
  A colour from what was written.

  ## Examples

      iex> Aqua.Avatar.Colour.parse("#CCA466")
      {:ok, "#cca466"}

      iex> Aqua.Avatar.Colour.parse("#fff")
      {:ok, "#ffffff"}

      iex> Aqua.Avatar.Colour.parse("red;x")
      :error

  """
  @spec parse(term()) :: {:ok, t()} | :error
  def parse(<<?#, hex::binary-size(6)>>), do: hex(hex)
  def parse(<<?#, r, g, b>>), do: hex(<<r, r, g, g, b, b>>)
  def parse(_other), do: :error

  defp hex(digits) do
    if digits =~ ~r/\A[0-9A-Fa-f]{6}\z/, do: {:ok, "#" <> String.downcase(digits)}, else: :error
  end

  @doc "The colour of three channels, each held to 0 to 255."
  @spec rgb(number(), number(), number()) :: t()
  def rgb(r, g, b) do
    "#" <>
      for channel <- [r, g, b], into: "" do
        channel
        |> round()
        |> max(0)
        |> min(255)
        |> Integer.to_string(16)
        |> String.pad_leading(2, "0")
        |> String.downcase()
      end
  end

  @doc "`colour` mixed with white, `share` of it the colour's."
  @spec lighter(t(), float()) :: t()
  def lighter(colour, share) do
    [r, g, b] = for c <- channels(colour), do: c * share + 255 * (1 - share)
    rgb(r, g, b)
  end

  @doc """
  The tone that stands to `chosen` as `tone` stands to `base`: the light
  and dark tones of a drawing keep their place around its main colour when
  another is chosen for it. With no base, `chosen` itself.
  """
  @spec tone(t(), t() | nil, t()) :: t()
  def tone(_tone, nil, chosen), do: chosen
  def tone(base, base, chosen), do: chosen

  def tone(tone, base, chosen) do
    {from, _, _} = lab(tone)
    {at, _, _} = lab(base)
    {to, a, b} = lab(chosen)

    # The lightness keeps its share of the way to black or to white, and
    # the hue fades with it.
    {lightness, keep} =
      cond do
        from <= at and at > 0 -> {to * from / at, from / at}
        at < 1 -> {1 - (1 - to) * (1 - from) / (1 - at), (1 - from) / (1 - at)}
        true -> {to, 1.0}
      end

    unlab(lightness, a * keep, b * keep)
  end

  defp channels(<<?#, r::binary-size(2), g::binary-size(2), b::binary-size(2)>>),
    do: for(c <- [r, g, b], do: String.to_integer(c, 16))

  # Oklab, where equal steps look equal.
  defp lab(colour) do
    [r, g, b] = for c <- channels(colour), do: linear(c / 255)
    l = cube_root(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
    m = cube_root(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
    s = cube_root(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)

    {0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
     1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
     0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s}
  end

  defp unlab(lightness, a, b) do
    l = cube(lightness + 0.3963377774 * a + 0.2158037573 * b)
    m = cube(lightness - 0.1055613458 * a - 0.0638541728 * b)
    s = cube(lightness - 0.0894841775 * a - 1.2914855480 * b)

    rgb(
      gamma(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
      gamma(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
      gamma(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
    )
  end

  defp linear(c) when c <= 0.04045, do: c / 12.92
  defp linear(c), do: :math.pow((c + 0.055) / 1.055, 2.4)

  defp gamma(c) when c <= 0.0031308, do: 255 * 12.92 * max(c, 0.0)
  defp gamma(c), do: 255 * (1.055 * :math.pow(c, 1 / 2.4) - 0.055)

  defp cube_root(value), do: :math.pow(max(value, 0.0), 1 / 3)
  defp cube(value), do: value * value * value
end
