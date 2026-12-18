# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.LookTest do
  @moduledoc """
  The one look every page shares: the roles a page's colours are, each
  with a light and a dark value that can be read; the one scale of text;
  and the shared components, which draw with those alone and answer a
  press in one way (`PrismWeb.CoreComponents`).
  """

  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias PrismWeb.CoreComponents

  @css File.read!(Path.expand("../../assets/css/app.css", __DIR__))

  # What every page shares: the components, Settings' window and its pages'
  # frame, and the search.
  @shared ~w(
    components/core_components.ex
    components/layouts.ex
    components/layouts/app.html.heex
    components/layouts/root.html.heex
    components/layouts/desktop.html.heex
    live/settings_live.ex
    live/settings_live/page.ex
    live/settings_live/preferences_live.ex
    live/vault_live.ex
    live/api_keys_live.ex
    live/webhooks_live.ex
    live/programs_live.ex
    live/mcp_servers_live.ex
    live/settings_live/people_live.ex
    live/settings_live/platform_live.ex
    live/settings_live/setup_live.ex
    live/settings_live/memory_live.ex
    live/command_palette_live_component.ex
  )

  defp shared,
    do:
      for(
        file <- @shared,
        do: {file, File.read!(Path.expand("../../lib/prism_web/" <> file, __DIR__))}
      )

  # A block's `--name: light-dark(a, b);` declarations.
  defp pairs(css),
    do:
      Map.new(Regex.scan(~r/(--[a-z0-9-]+):\s*light-dark\(([^,]+),\s*([^;]+)\);/, css), fn [
                                                                                             _,
                                                                                             name,
                                                                                             light,
                                                                                             dark
                                                                                           ] ->
        {name, {String.trim(light), String.trim(dark)}}
      end)

  defp roles do
    [_, block] = Regex.run(~r/@theme\s*\{([^}]*)\}/, @css)
    pairs(block)
  end

  # WCAG 2.1 contrast of two `#rrggbb` colours.
  defp contrast(a, b) do
    [hi, lo] = Enum.sort([luminance(a), luminance(b)], :desc)
    (hi + 0.05) / (lo + 0.05)
  end

  defp luminance("#" <> hex) do
    [r, g, b] =
      for <<pair::binary-size(2) <- hex>> do
        c = String.to_integer(pair, 16) / 255
        if c <= 0.03928, do: c / 12.92, else: :math.pow((c + 0.055) / 1.055, 2.4)
      end

    0.2126 * r + 0.7152 * g + 0.0722 * b
  end

  describe "the roles" do
    test "each is a colour with a light and a dark value" do
      roles = roles()

      for name <- ~w(surface-base surface-raised surface-overlay accent-primary accent-hover
                     accent-muted on-accent text-primary text-secondary text-muted border-default
                     border-focus status-success status-error status-warning status-info) do
        assert {"#" <> _, "#" <> _} = roles["--color-" <> name], name
      end

      # No role is left with one value, which one of the two would not read.
      assert map_size(roles) ==
               length(
                 Regex.scan(~r/--color-[a-z-]+:/, hd(Regex.run(~r/@theme\s*\{[^}]*\}/, @css)))
               )
    end

    test "what is read reads on every surface, in light and in dark" do
      roles = roles()
      of = fn name, side -> elem(roles["--color-" <> name], side) end

      for side <- [0, 1],
          surface <- ~w(surface-base surface-raised surface-overlay),
          text <- ~w(text-primary text-secondary text-muted) do
        ratio = contrast(of.(text, side), of.(surface, side))

        assert ratio >= 4.5,
               "#{text} on #{surface}, #{elem({"light", "dark"}, side)}: #{Float.round(ratio, 2)}"
      end

      # The words on the one solid button, at rest and under the pointer.
      for side <- [0, 1], fill <- ~w(accent-primary accent-muted) do
        ratio = contrast(of.("on-accent", side), of.(fill, side))
        assert ratio >= 4.4, "on-accent on #{fill}: #{Float.round(ratio, 2)}"
      end

      # A status said in words, and a link, on the two grounds a page has.
      for side <- [0, 1],
          surface <- ~w(surface-base surface-raised),
          ink <- ~w(status-success status-error status-warning status-info accent-hover) do
        ratio = contrast(of.(ink, side), of.(surface, side))

        assert ratio >= 4.5,
               "#{ink} on #{surface}, #{elem({"light", "dark"}, side)}: #{Float.round(ratio, 2)}"
      end
    end

    test "the page follows the system, and the person's own choice where the desktop writes one" do
      assert @css =~ ~r/:root\s*\{\s*color-scheme:\s*light dark;/
      assert @css =~ ~r/:root:has\(#shell\[data-theme="light"\]\)\s*\{\s*color-scheme:\s*light;/
      assert @css =~ ~r/:root:has\(#shell\[data-theme="dark"\]\)\s*\{\s*color-scheme:\s*dark;/
    end

    # A page not yet moved to the roles draws with Tailwind's greys and hues:
    # each has a light value, the shade that does on a light ground what its
    # own does on a dark one, so no page is left dark, or unreadable, in light.
    test "every grey and hue a page still draws with has a light value" do
      ramps = pairs(@css)

      light_of = %{
        50 => 950,
        100 => 900,
        200 => 800,
        300 => 700,
        400 => 600,
        500 => 600,
        600 => 700,
        700 => 800,
        800 => 200,
        900 => 100,
        950 => 50
      }

      for hue <- ~w(blue red amber green emerald yellow indigo purple sky orange rose teal violet),
          {shade, other} <- light_of do
        {light, _dark} = ramps["--color-#{hue}-#{shade}"]
        {_light, dark} = ramps["--color-#{hue}-#{other}"]
        assert light == dark, "#{hue}-#{shade} in light is #{hue}-#{other}"
      end

      roles = roles()
      {ground, _} = roles["--color-surface-base"]
      {raised, _} = roles["--color-surface-raised"]
      assert {^ground, _} = ramps["--color-gray-950"]
      assert {^raised, _} = ramps["--color-gray-900"]

      for shade <- [100, 200, 300, 400, 500], surface <- [ground, raised] do
        {ink, _} = ramps["--color-gray-#{shade}"]
        assert contrast(ink, surface) >= 4.5, "gray-#{shade} on #{surface}"
      end

      # The values copied are those of the Tailwind the build pins.
      [_, pinned] =
        Regex.run(
          ~r/config :tailwind,\s*version: "([^"]+)"/,
          File.read!(Path.expand("../../../../config/config.exs", __DIR__))
        )

      assert @css =~ "The values are\n * Tailwind #{pinned}'s"
    end
  end

  describe "an avatar" do
    # The luminance of a colour Tailwind writes as `oklch(L% C H)`.
    defp oklch_luminance(value) do
      [_, l, c, h] = Regex.run(~r/oklch\(([0-9.]+)% ([0-9.]+) ([0-9.]+)\)/, value)
      [l, c, h] = Enum.map([l, c, h], &elem(Float.parse(&1), 0))
      {l, hue} = {l / 100, h * :math.pi() / 180}
      {a, b} = {c * :math.cos(hue), c * :math.sin(hue)}
      cube = &(&1 * &1 * &1)
      lc = cube.(l + 0.3963377774 * a + 0.2158037573 * b)
      mc = cube.(l - 0.1055613458 * a - 0.0638541728 * b)
      sc = cube.(l - 0.0894841775 * a - 1.2914855480 * b)
      clamp = &min(max(&1, 0.0), 1.0)
      r = clamp.(4.0767416621 * lc - 3.3077115913 * mc + 0.2309699292 * sc)
      g = clamp.(-1.2684380046 * lc + 2.6097574011 * mc - 0.3413193965 * sc)
      bl = clamp.(-0.0041960863 * lc - 0.7034186147 * mc + 1.7076147010 * sc)
      0.2126 * r + 0.7152 * g + 0.0722 * bl
    end

    test "draws a white initial that is read on every one of its colours, in light and in dark" do
      ramps = pairs(@css)
      tints = CoreComponents.avatar_tints()
      assert length(tints) >= 6

      for "bg-" <> colour <- tints,
          {mode, value} <- Enum.zip(~w(light dark), Tuple.to_list(ramps["--color-" <> colour])) do
        ratio = 1.05 / (oklch_luminance(value) + 0.05)
        assert ratio >= 4.5, "white on #{colour} in #{mode}: #{Float.round(ratio, 2)}"
      end

      html = render_component(&CoreComponents.avatar/1, name: "ada")

      class =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("span")
        |> LazyHTML.attribute("class")
        |> hd()

      assert class =~ "text-white"
      refute class =~ "text-text-primary"
      assert Enum.any?(tints, &(class =~ &1))
      assert html =~ ">\n  A\n" or String.contains?(html, "A")
    end
  end

  describe "what every page shares" do
    # The one exception is exact: an avatar's fills, a person's own colour
    # that is the same in light and in dark, and the white initial on them.
    test "names its colours by the roles, never by a grey or a hue of Tailwind's" do
      avatar = ["text-read font-semibold text-white" | CoreComponents.avatar_tints()]

      for {file, source} <- shared() do
        source = Enum.reduce(avatar, source, &String.replace(&2, &1, ""))

        found =
          Regex.scan(
            ~r/\b(?:bg|text|border|ring|divide|outline|placeholder|from|to|fill|stroke)-(?:gray|slate|zinc|blue|red|amber|green|emerald|yellow|indigo|purple|sky|orange|rose|teal|violet)-\d{2,3}\b|\b(?:text|bg|border)-white\b/,
            source
          )

        assert found == [], "#{file} draws with #{inspect(Enum.uniq(found))}"
      end
    end

    test "sets text in the scale's sizes alone: 14 for what is read, 13, 12 for a label, nothing smaller" do
      for {name, rem} <- [{"read", "0.875"}, {"note", "0.8125"}, {"label", "0.75"}] do
        assert @css =~ "--text-#{name}: #{rem}rem;", name
      end

      for {file, source} <- shared() do
        found =
          Regex.scan(
            ~r/\btext-(?:xs|sm|base|lg|xl|[2-9]xl|\[[0-9.]+(?:px|rem|em)\])(?![\w-])/,
            source
          )

        assert found == [], "#{file} sets text in #{inspect(Enum.uniq(found))}"
      end
    end
  end

  describe "a page explains itself" do
    test "in one sentence under its title, kept to a line that is read" do
      html =
        render_component(&CoreComponents.page_header/1,
          title: "Vault",
          explain: "Keys CYFR keeps for you."
        )

      doc = LazyHTML.from_fragment(html)

      assert doc |> LazyHTML.query("h2") |> LazyHTML.text() == "Vault"
      assert [explain] = doc |> LazyHTML.query("[data-explain]") |> Enum.to_list()
      assert String.trim(LazyHTML.text(explain)) == "Keys CYFR keeps for you."
      assert explain |> LazyHTML.attribute("class") |> hd() =~ "max-w-prose-line"

      bare = render_component(&CoreComponents.page_header/1, title: "Vault")

      assert bare |> LazyHTML.from_fragment() |> LazyHTML.query("[data-explain]") |> Enum.count() ==
               0
    end

    test "a part carries its heading and at most one line under it" do
      assigns = %{}

      html =
        rendered_to_string(~H"""
        <CoreComponents.part id="dock" title="Dock" explain="Where your open tinctures stand.">
          <button>Always show</button>
        </CoreComponents.part>
        """)

      doc = LazyHTML.from_fragment(html)
      assert doc |> LazyHTML.query("section#dock h3") |> LazyHTML.text() == "Dock"
      assert doc |> LazyHTML.query("section#dock [data-explain]") |> Enum.count() == 1
      assert html =~ "Always show"
    end
  end

  describe "a press is answered" do
    defp button(attrs) do
      assigns = %{attrs: attrs}

      rendered_to_string(~H"""
      <CoreComponents.button {@attrs}>Finish</CoreComponents.button>
      """)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("button")
    end

    test "the main act is the one solid button, and the others beside it are quiet" do
      class = &(&1 |> LazyHTML.attribute("class") |> hd())

      assert class.(button(%{})) =~ "bg-accent-primary"
      assert class.(button(%{variant: "primary"})) =~ "bg-accent-primary"

      for quiet <- ~w(ghost secondary danger) do
        refute class.(button(%{variant: quiet})) =~ "bg-accent-primary", quiet
        refute class.(button(%{variant: quiet})) =~ "text-on-accent", quiet
      end
    end

    test "a press that takes more than a moment says what it is doing, and takes no second press" do
      busy = button(%{busy: true, busy_label: "Checking the code…"})
      assert String.trim(LazyHTML.text(busy)) == "Checking the code…"
      assert LazyHTML.attribute(busy, "disabled") == [""]
      assert LazyHTML.attribute(busy, "aria-busy") == ["true"]
      assert LazyHTML.attribute(busy, "data-busy") == [""]

      idle = button(%{})
      assert String.trim(LazyHTML.text(idle)) == "Finish"
      assert LazyHTML.attribute(idle, "disabled") == []
      assert LazyHTML.attribute(idle, "data-busy") == []

      # The spinner is every button's, shown while it is busy and between a
      # press and the server's answer.
      assert idle |> LazyHTML.query(".btn-spinner") |> Enum.count() == 1
      assert @css =~ ".phx-click-loading > .btn-spinner"
      assert @css =~ ".btn[data-busy] > .btn-spinner"
    end

    test "a refusal stands under the field it is about, in the place of the field's help" do
      render = fn refusal ->
        assigns = %{refusal: refusal}

        rendered_to_string(~H"""
        <CoreComponents.form_field label="Name" for="name" hint="Letters and digits." refusal={@refusal}>
          <CoreComponents.input id="name" name="name" />
        </CoreComponents.form_field>
        """)
        |> LazyHTML.from_fragment()
      end

      refused = render.("That name is taken.")
      assert refused |> LazyHTML.query("label[for=name]") |> LazyHTML.text() == "Name"

      # A form's label is a label; in a list of settings it is the setting's
      # name, at the size and in the ink of what is read.
      label = fn html ->
        html |> LazyHTML.query("label[for=name]") |> LazyHTML.attribute("class") |> hd()
      end

      assert label.(refused) =~ "text-label"
      assert label.(refused) =~ "text-text-secondary"

      assigns = %{}

      named =
        rendered_to_string(~H"""
        <CoreComponents.form_field setting label="Name" for="name">
          <CoreComponents.input id="name" name="name" />
        </CoreComponents.form_field>
        """)
        |> LazyHTML.from_fragment()

      assert label.(named) =~ "text-read"
      assert label.(named) =~ "text-text-primary"
      refute label.(named) =~ "text-label"

      assert [alert] =
               refused
               |> LazyHTML.query("input#name ~ [role=alert]#name-refusal")
               |> Enum.to_list()

      assert String.trim(LazyHTML.text(alert)) == "That name is taken."
      refute LazyHTML.text(refused) =~ "Letters and digits."

      # The field names its refusal, so a screen reader says it with the field.
      assert LazyHTML.attribute(LazyHTML.query(refused, "input#name"), "aria-describedby") == [
               "name-refusal"
             ]

      fine = render.(nil)
      assert fine |> LazyHTML.query("[role=alert]") |> Enum.count() == 0
      assert LazyHTML.text(fine) =~ "Letters and digits."
    end

    test "a thing just made is marked where it stands, for a moment" do
      assert CoreComponents.made_class(true) == "made"
      assert CoreComponents.made_class(false) == nil
      assert @css =~ ~r/\.made\s*\{\s*animation: made [0-9.]+s ease-out 1;/
    end

    test "one of a few shows the chosen one, which is the press's answer" do
      html =
        render_component(&CoreComponents.segmented/1,
          name: "Appearance",
          event: "set_appearance",
          param: "appearance",
          chosen: "light",
          options: [{"system", "System"}, {"light", "Light"}, {"dark", "Dark"}]
        )

      doc = LazyHTML.from_fragment(html)

      assert doc
             |> LazyHTML.query(~s(button[aria-pressed="true"]))
             |> LazyHTML.attribute("phx-value-appearance") ==
               ["light"]

      assert doc |> LazyHTML.query("button[phx-click=set_appearance]") |> Enum.count() == 3
    end
  end
end
