# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Glossary do
  @moduledoc """
  The plain sentence for each of CYFR's own words, once. Every surface
  that first shows a person one of these words shows its sentence beside
  it, from here.
  """

  @sentences %{
    reagent:
      "A reagent is a small program CYFR runs for you in a sealed sandbox; " <>
        "it reaches only what its manifest declares, and CYFR asks you at each guarded call.",
    tincture:
      "A tincture is a finished page you use and share; it runs in its own sealed frame " <>
        "on your screen, reaches only the reagents its manifest names, and CYFR asks you " <>
        "at each guarded call.",
    canvas: "A canvas is the page a thread shows.",
    scroll: "A scroll is a set of written instructions Aqua follows.",
    entry: "An entry is anything in the Compendium: a reagent or a tincture.",
    compendium: "The Compendium is the catalogue of everything you can run or open here.",
    reference: "An entry's name begins with its kind: r: for a reagent, t: for a tincture."
  }

  @type word :: :reagent | :tincture | :canvas | :scroll | :entry | :compendium | :reference

  @doc "The plain sentence for `word`."
  @spec sentence(word()) :: String.t()
  def sentence(word), do: Map.fetch!(@sentences, word)
end
