# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Glossary do
  @moduledoc """
  The plain sentence for each of CYFR's own words, once. Every surface
  that first shows a person one of these words shows its sentence beside
  it, from here.
  """

  @sentences %{
    tincture:
      "A tincture is a page that runs in its own sealed frame on your screen, " <>
        "with only what you grant it.",
    canvas: "A canvas is the tincture beneath the others: your desktop page.",
    scroll: "A scroll is a set of written instructions Aqua follows."
  }

  @type word :: :tincture | :canvas | :scroll

  @doc "The plain sentence for `word`."
  @spec sentence(word()) :: String.t()
  def sentence(word), do: Map.fetch!(@sentences, word)
end
