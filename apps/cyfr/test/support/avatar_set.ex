# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.AvatarSet do
  @moduledoc """
  A small set of avatar parts of the tests' own in place of the one CYFR
  ships, so a test names no drawing the release may change: a square of 100
  with a character `cub` in two coats, two pairs of eyes, two hats and a
  lamp beside it.
  """

  @record %{
    canvas: 100,
    slots: [
      %{slot: "head", title: "Character", always: true, box: [0, 0, 100, 100]},
      %{slot: "eyes", title: "Eyes", always: true, dressed: true, box: [20, 40, 60, 20]},
      %{slot: "mark", title: "Marking", box: [40, 60, 20, 20]},
      %{slot: "hat", title: "Hat", box: [30, 0, 40, 20]},
      %{slot: "side", title: "Beside", box: [0, 60, 20, 40]}
    ],
    palette: %{
      title: "Coat",
      main: "coat",
      choices: [
        %{name: "grey", title: "Grey", colours: %{coat: "#888888", line: "#222222"}},
        %{name: "red", title: "Red", colours: %{coat: "#cc4444", line: "#551111"}}
      ]
    },
    swatches: ["#225588", "#eeeeee"],
    arcane: %{
      title: "Light",
      swatches: ["#00cc99", "#ffee00"],
      by: %{:default => "#00cc99", "openrouter" => "#aa88ff", "claude-code" => "#ff8866"}
    }
  }

  @canvas ~s(<svg viewBox="0 0 100 100" data-place="canvas")

  @parts %{
    "head/cub" =>
      @canvas <>
        ~s|><circle cx="50" cy="50" r="40" fill="var(--coat, #888888)" stroke="var(--line, #222222)"/></svg>|,
    "eyes/open" =>
      @canvas <>
        ~s|><g data-from="33"><circle cx="35" cy="50" r="2"/></g><g data-below="33"><circle cx="35" cy="50" r="6"/></g></svg>|,
    "eyes/shut" => @canvas <> ~s|><path d="M30 50H40M60 50H70" stroke="#000000"/></svg>|,
    "hat/cap" =>
      @canvas <>
        ~s| data-main="#804020" data-accent="#d0a040"><path d="M30 20H70V5H30Z" fill="var(--main, #804020)" stroke="var(--main, #402010)"/>| <>
        ~s|<circle cx="50" cy="12" r="3" fill="var(--accent, #d0a040)"/>| <>
        ~s|<path data-from="48" d="M30 18H70" stroke="var(--glow, #ffffff)"/></svg>|,
    "hat/hood" =>
      @canvas <>
        ~s| data-main="#335577"><g data-layer="behind"><rect x="10" y="5" width="80" height="80" fill="var(--main, #112233)"/></g><path d="M20 30H80" stroke="var(--main, #335577)"/></svg>|,
    "mark/wires" => @canvas <> ~s|><path d="M40 70H60" stroke="var(--glow, #ffffff)"/></svg>|,
    "side/lamp" =>
      @canvas <>
        ~s|><rect x="2" y="70" width="10" height="20" fill="var(--glow, #ffffff)"/></svg>|
  }

  @doc "The seed the suite runs on with this set in it, until the test exits."
  @spec lay!() :: String.t()
  def lay! do
    seed = Cyfr.Test.SeedBundle.isolate_from!(Application.fetch_env!(:arca, :seed_path))
    folder = Path.join(seed, "aqua/scrolls/cyfr/skills/avatars")

    for kept <- File.ls!(folder), kept != "SKILL.md", do: File.rm_rf!(Path.join(folder, kept))
    File.write!(Path.join(folder, "set.json"), Jason.encode!(@record))

    for {part, svg} <- @parts do
      path = Path.join(folder, part <> ".svg")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, svg)
    end

    seed
  end

  @doc "The set's record, `changes` over it, as a pack's `set.json`."
  @spec record(map()) :: String.t()
  def record(changes \\ %{}), do: Jason.encode!(Map.merge(@record, changes))

  @doc "The reference a member's `part` of this set has."
  @spec ref(String.t()) :: String.t()
  def ref(name), do: "cyfr:" <> name
end
