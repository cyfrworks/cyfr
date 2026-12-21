# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism.AppearanceTest do
  @moduledoc """
  How the screen looks to a desktop: the appearance its handshake carries,
  held to the wire whatever the browser reported, light or dark by the
  person's choice or their system's, the console's own accent in each,
  the person by their display name alone, and a desktop's chrome tokens as
  the canvas hook applies them.
  """

  use ExUnit.Case, async: false

  alias Prism.Appearance

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  @app_css Path.expand("../../assets/css/app.css", __DIR__)

  test "the accent a canvas is told is the look's teal, and white is read on it in each mode" do
    [_, teal] =
      Regex.run(~r/--color-border-focus:\s*light-dark\((#[0-9a-f]{6}),/, File.read!(@app_css))

    assert %{"accent" => ^teal, "mode" => "light"} = Appearance.block(%{}, "light")
    assert %{"accent" => dark, "mode" => "dark"} = Appearance.block(%{}, "dark")

    for accent <- [teal, dark], do: assert(1.05 / (luminance(accent) + 0.05) >= 4.5, accent)
  end

  defp luminance("#" <> hex) do
    [r, g, b] =
      for <<pair::binary-size(2) <- hex>> do
        c = String.to_integer(pair, 16) / 255
        if c <= 0.03928, do: c / 12.92, else: :math.pow((c + 0.055) / 1.055, 2.4)
      end

    0.2126 * r + 0.7152 * g + 0.0722 * b
  end

  test "the mode is the person's choice, else what their browser says the system shows, else dark" do
    assert Appearance.choice(%{"appearance" => "light"}) == "light"
    assert Appearance.choice(%{"appearance" => "dark"}) == "dark"
    # Left to the system, or holding what is no choice: none.
    assert Appearance.choice(%{}) == nil
    assert Appearance.choice(%{"appearance" => "system"}) == nil
    assert Appearance.choice(%{"appearance" => "sepia"}) == nil

    assert Appearance.mode("light", "dark") == "light"
    assert Appearance.mode("dark", "light") == "dark"
    assert Appearance.mode(nil, "light") == "light"
    assert Appearance.mode(nil, "dark") == "dark"
    assert Appearance.mode(nil, nil) == "dark"
    assert Appearance.mode(nil, "sepia") == "dark"
    assert Appearance.choices() == ~w(system light dark)
  end

  test "what the browser reports is taken where the wire takes it, and its default otherwise" do
    assert Appearance.block(
             %{
               "locale" => "pt-PT",
               "time_zone" => "Europe/Lisbon",
               "safe_areas" => %{"top" => 47, "right" => 0, "bottom" => 33.6, "left" => 9000}
             },
             "dark"
           ) == %{
             "mode" => "dark",
             "accent" => "#187d75",
             "locale" => "pt-PT",
             "time_zone" => "Europe/Lisbon",
             "safe_areas" => %{"top" => 47, "right" => 0, "bottom" => 34, "left" => 512}
           }

    for report <- [
          %{},
          %{"locale" => "en_GB", "time_zone" => "../../etc", "safe_areas" => "all"},
          # A zone by its shape that no one knows: a canvas's formatter throws on it.
          %{"time_zone" => "Not/A_Zone"},
          %{"locale" => 7, "time_zone" => nil, "safe_areas" => %{"top" => -1, "left" => "3"}}
        ] do
      assert %{
               "locale" => "en",
               "time_zone" => "UTC",
               "safe_areas" => %{"top" => 0, "right" => 0, "bottom" => 0, "left" => 0}
             } = Appearance.block(report, "dark")
    end

    # Whatever was reported, the block is one the wire's handshake takes.
    for mode <- ~w(light dark) do
      block = Appearance.block(%{"locale" => String.duplicate("a", 300)}, mode)

      assert Prima.TinctureWire.canvas_handshake("frm_8f3c2a1b9d", "c", "live", [], %{
               "prefs" => %{"document" => %{}, "revision" => 0},
               "appearance" => block,
               "person" => %{"name" => nil}
             })
    end
  end

  test "a desktop's tokens are applied for the screen's mode, each where the declaration holds it" do
    url = &("/_s/ast.v1.x/local/styled/1.0.0/" <> &1)

    light = %{
      "ground" => "#f4f1ea",
      "surface" => "#ffffff",
      "ink" => "#1d1b16",
      "accent" => "#8a3b12"
    }

    dark = %{
      "ground" => "#101010",
      "surface" => "#1a1a1a",
      "ink" => "#f0f0f0",
      "accent" => "#e0a060"
    }

    tokens = %{
      "light" => light,
      "dark" => dark,
      "radius" => 4,
      "title-height" => 40,
      "controls" => "left",
      "font" => "Inter",
      "fonts" => [%{"family" => "Inter", "src" => "fonts/inter.woff2"}],
      "texture-shelf" => "felt.svg"
    }

    assert %{"colours" => ^light} = Appearance.chrome(tokens, url, "light")

    assert Appearance.chrome(tokens, url, "dark") == %{
             "colours" => dark,
             "lengths" => %{"radius" => 4, "title-height" => 40},
             "keywords" => %{"controls" => "left"},
             "font" => %{"family" => "Inter", "src" => url.("fonts/inter.woff2")},
             "textures" => %{"shelf" => url.("felt.svg")}
           }

    # Only one set: the desktop's one look in either mode, so one made dark
    # stays dark on a light screen. The system font names none.
    for mode <- ~w(light dark) do
      assert %{"colours" => ^light} =
               Appearance.chrome(
                 %{"light" => light, "font" => "system", "fonts" => []},
                 url,
                 mode
               )

      assert %{"colours" => ^dark} = Appearance.chrome(%{"dark" => dark}, url, mode)
    end

    refute Map.has_key?(
             Appearance.chrome(
               %{"light" => light, "font" => "system", "fonts" => []},
               url,
               "dark"
             ),
             "font"
           )

    # Tokens that declare nothing apply nothing.
    assert Appearance.chrome(%{"fonts" => []}, url, "dark") == nil
    assert Appearance.chrome(nil, url, "dark") == nil
  end

  test "a person with no display name, or none the wire takes, is told as none" do
    assert Appearance.person_name(Arca.Test.SuiteBoot.instance(), nil) == nil
    assert Appearance.person_name(Arca.Test.SuiteBoot.instance(), "usr_not_anyone") == nil
  end
end
