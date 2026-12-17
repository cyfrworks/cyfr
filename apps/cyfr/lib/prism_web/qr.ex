# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.QR do
  @moduledoc """
  A QR code drawn by this server, for an invitation's link
  (`PrismWeb.SettingsLive.InvitationLinks`): Hex `eqrcode`'s encoding at
  error correction M, drawn as an SVG of the dark modules on white with
  the four-module border a reader looks for. No service is asked and no
  picture is stored: it is drawn anew each time the page shows it.

  The page draws it at a whole number of pixels a module, at least two and
  as many as keep its side near 224 pixels: a reader reads a code drawn
  so, where one scaled to a side its modules do not divide is read
  unevenly and, for a long link, not at all.
  `tests/fixtures/invitation_qr.json` holds the longest link this CYFR
  makes (a relay of the longest name, an IPv6 address and the code) and
  one of today's relays, as this module draws them, which a reader that is
  not this encoder's reads back at the size drawn
  (`apps/cyfr/assets/test/invitation_qr`).
  """

  # The side, in CSS pixels, a code is drawn near (the module doc).
  @near_px 224

  @doc """
  `text` as a QR code, an SVG element as wide and high as the page draws
  it (the module doc): `eqrcode`'s modules at error correction M, its own
  two-module border
  widened to the four a reader looks for, and each row's runs of dark
  modules one path. The library's own SVG draws a rectangle for every
  module, light ones too, some hundreds of kilobytes for a long link; this
  is a few.
  """
  @spec svg(String.t()) :: String.t()
  def svg(text) when is_binary(text) do
    %EQRCode.Matrix{matrix: rows} = EQRCode.encode(text, :m)
    side = tuple_size(rows) + 4
    drawn = side * max(2, div(@near_px, side))

    path =
      rows
      |> Tuple.to_list()
      |> Enum.with_index(2)
      |> Enum.map_join(fn {row, y} -> runs(Tuple.to_list(row), y) end)

    ~s(<svg xmlns="http://www.w3.org/2000/svg" width="#{drawn}" height="#{drawn}" ) <>
      ~s(viewBox="0 0 #{side} #{side}" ) <>
      ~s(shape-rendering="crispEdges"><rect width="#{side}" height="#{side}" fill="#fff"/>) <>
      ~s(<path fill="#000" d="#{path}"/></svg>)
  end

  # A row's runs of dark modules, each one square-cornered stroke of the
  # path, two modules in from the border.
  defp runs(row, y) do
    row
    |> Enum.with_index(2)
    |> Enum.chunk_by(fn {module, _x} -> module == 1 end)
    |> Enum.filter(fn [{module, _x} | _rest] -> module == 1 end)
    |> Enum.map_join(fn [{_module, x} | _rest] = run ->
      "M#{x} #{y}h#{length(run)}v1h-#{length(run)}z"
    end)
  end
end
