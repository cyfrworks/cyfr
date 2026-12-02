# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism do
  @moduledoc """
  The console's shell-plane services — what `PrismWeb`'s LiveViews lean on
  that is not itself a page.

  - `Prism.TinctureRegistry` — the member-facing tincture cache, populated
    lazily per athanor.
  - `Prism.Frames` — the shell's tincture frames, their credentials and the
    canvas the glass shows.
  - `Prism.Arrangement` — the person's gestures on their screen, made on
    their layout.
  - `Prism.CanvasValidation` — a candidate canvas version trialled on the
    glass before it opens live.
  - `Prism.Mode` — a person's UI mode.
  - `Prism.Fallback` — the shipped canvas shown in the place of one that
    did not start or stopped, and the ways back the system layer offers.
  - `Prism.ConsentChoices` — the consent sheet's choices, pure over the
    plan's typed rows.
  - `Prism.Appearance` — how the screen looks to a desktop, and the chrome
    a desktop restyles it with.

  `Aqua` owns agent orchestration; Prism renders its state.
  """

  use Boundary,
    deps: [Sanctum, Arca, Cyfr, Compendium, Aqua, Opus, CyfrWeb],
    exports: [
      Appearance,
      Arrangement,
      CanvasValidation,
      ConsentChoices,
      Fallback,
      Frames,
      Mode,
      TinctureRegistry
    ],
    check: [aliases: true]

  @doc """
  Prism's modules that hold something of an opening of a CYFR between
  requests (`Prima.InstanceParticipant`), for the owner of the openings:
  the tincture registry's rows of that CYFR's athanors.
  """
  @spec participants() :: [module()]
  def participants, do: [Prism.TinctureRegistry]
end
