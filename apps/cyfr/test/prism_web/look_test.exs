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
    components/drawings.ex
    components/layouts.ex
    components/layouts/app.html.heex
    components/layouts/root.html.heex
    components/layouts/desktop.html.heex
    live/settings_live.ex
    live/settings_live/page.ex
    live/settings_live/preferences_live.ex
    live/settings_live/people_live.ex
    live/settings_live/platform_live.ex
    live/settings_live/memory_live.ex
    live/settings_live/setup_live.ex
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
    live/aqua_panel_live.ex
    live/shell_live/door.ex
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
                     border-control border-focus status-success status-error status-warning
                     status-info work-surface warning-surface error-surface magic
                     wait wait-surface) do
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
      for side <- [0, 1], fill <- ~w(accent-primary accent-hover accent-muted) do
        ratio = contrast(of.("on-accent", side), of.(fill, side))
        assert ratio >= 4.5, "on-accent on #{fill}: #{Float.round(ratio, 2)}"
      end

      # A state's ink on the ground named for it.
      for side <- [0, 1],
          {ink, ground} <- [
            {"status-success", "work-surface"},
            {"status-warning", "warning-surface"},
            {"magic", "wait-surface"},
            {"status-error", "error-surface"}
          ] do
        ratio = contrast(of.(ink, side), of.(ground, side))
        assert ratio >= 4.5, "#{ink} on #{ground}: #{Float.round(ratio, 2)}"
      end

      # The mark that something waits, which its words stand beside, on every
      # ground it stands on: the strip and its rows, a person's and today's
      # tile, and the ground of its own words.
      for side <- [0, 1],
          ground <- ~w(surface-base surface-raised surface-overlay accent-primary
                       work-surface warning-surface error-surface wait-surface) do
        ratio = contrast(of.("wait", side), of.(ground, side))
        assert ratio >= 3.0, "wait on #{ground}, #{side}: #{Float.round(ratio, 2)}"
      end

      # A status said in words, and a link, on every ground a page has.
      for side <- [0, 1],
          surface <- ~w(surface-base surface-raised surface-overlay),
          ink <- ~w(status-success status-error status-warning status-info magic accent-hover) do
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

    test "a browser's bar and an installed app's first screen show the pages' ground" do
      {light, dark} = roles()["--color-surface-base"]
      read = &File.read!(Path.expand("../../" <> &1, __DIR__))

      assert Regex.scan(
               ~r/name="theme-color" media="\(prefers-color-scheme: (\w+)\)" content="([^"]+)"/,
               read.("lib/prism_web/components/layouts.ex"),
               capture: :all_but_first
             ) == [["light", light], ["dark", dark]]

      # A manifest holds one colour for both modes.
      assert %{"background_color" => ^dark, "theme_color" => ^dark} =
               Jason.decode!(read.("priv/static/manifest.webmanifest"))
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

  describe "the dock" do
    test "says a tincture is minimised in an ink that is read, never by fading its name" do
      css = File.read!(Path.expand("../../assets/css/canvas_chrome.css", __DIR__))

      [[_, name]] =
        Regex.scan(~r/\n\.canvas-dock-app\[data-canvas-minimised="true"\] \{([^}]*)\}/, css)

      assert [_, ink] = Regex.run(~r/^\s*color: var\(--color-([a-z-]+)\);\s*$/, name)
      roles = roles()

      for side <- [0, 1], ground <- ~w(surface-raised surface-overlay) do
        of = &elem(roles["--color-" <> &1], side)
        ratio = contrast(of.(ink), of.(ground))
        assert ratio >= 4.5, "#{ink} on #{ground}: #{Float.round(ratio, 2)}"
      end
    end
  end

  describe "an avatar" do
    test "draws its letter in an ink that is read on its ground, on every tint, in light and in dark" do
      roles = roles()
      tints = for key <- 1..200, uniq: true, do: CoreComponents.tint(key)
      assert length(tints) >= 4

      for tint <- tints, side <- [0, 1] do
        ["bg-" <> ground, "text-" <> ink] = String.split(tint, " ")
        of = &elem(roles["--color-" <> &1], side)
        ratio = contrast(of.(ink), of.(ground))
        assert ratio >= 4.5, "#{ink} on #{ground}: #{Float.round(ratio, 2)}"
      end

      html = render_component(&CoreComponents.avatar/1, name: "ada")
      assert html =~ CoreComponents.tint("ada")
      assert html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim() == "A"
    end
  end

  describe "the drawings" do
    test "hold every icon a page names" do
      names =
        for file <- Path.wildcard(Path.expand("../../lib/prism_web/**/*.{ex,heex}", __DIR__)),
            [_, name] <- Regex.scan(~r/(?:<\.icon\s+name=|\bicon: )"([a-z]+)"/, File.read!(file)),
            # The nav's Aqua wears its face.
            name != "aqua",
            uniq: true,
            do: name

      assert length(names) >= 20
      assert names -- PrismWeb.Drawings.icons() == []
    end

    test "give a tincture without an icon the same flask each time" do
      flask = fn name -> render_component(&PrismWeb.Drawings.flask/1, name: name) end
      assert flask.("release-checklist") == flask.("release-checklist")
      assert length(for name <- 1..40, uniq: true, do: flask.("t#{name}")) > 6
    end
  end

  describe "what every page shares" do
    test "names its colours by the roles, never by a grey or a hue of Tailwind's" do
      for {file, source} <- shared() do
        found =
          Regex.scan(
            ~r/\b(?:bg|text|border|ring|divide|outline|placeholder|from|to|fill|stroke)-(?:gray|slate|zinc|blue|red|amber|green|emerald|yellow|indigo|purple|sky|orange|rose|teal|violet)-\d{2,3}\b|\b(?:text|bg|border)-white\b/,
            source
          )

        assert found == [], "#{file} draws with #{inspect(Enum.uniq(found))}"
      end
    end

    test "sets text in the scale's sizes alone: 16 for what is read, 15, 14 for a label, nothing smaller" do
      for {name, rem} <- [{"read", "1"}, {"note", "0.9375"}, {"label", "0.875"}] do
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

      # A form's label is secondary in size; in a list of settings it is the
      # setting's name, at the size of what is read.
      label = fn html ->
        html |> LazyHTML.query("label[for=name]") |> LazyHTML.attribute("class") |> hd()
      end

      assert label.(refused) =~ "text-note"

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
      refute label.(named) =~ "text-note"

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
