# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.LookTest do
  @moduledoc """
  The one look every page shares: the roles a page's colours are, each
  with a light and a dark value that can be read; the one scale of text;
  no page that draws with another; and the shared components, which answer
  a press in one way (`PrismWeb.CoreComponents`).
  """

  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias PrismWeb.CoreComponents

  @css File.read!(Path.expand("../../assets/css/app.css", __DIR__))

  # Every page, its parts and its frames.
  defp pages do
    root = Path.expand("../../lib/prism_web", __DIR__)

    for file <- Path.wildcard(root <> "/**/*.{ex,heex}"),
        do: {Path.relative_to(file, root), File.read!(file)}
  end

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
                     wait wait-surface scrim) do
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

      # A state's ink on the ground named for it: the strip's two numbers
      # among them, work's and what waits'.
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

      # The fizz, on the ground a thread is read on.
      for side <- [0, 1] do
        ratio = contrast(of.("wait", side), of.("surface-raised", side))
        assert ratio >= 3.0, "wait on surface-raised, #{side}: #{Float.round(ratio, 2)}"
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

    test "the style that holds the crew's faces takes a name and an address that cannot end it, and no other" do
      face = "data:image/svg+xml;base64,PHN2Zy8+"
      out = "</style><script>alert(1)</script>"
      style = fn faces -> render_component(&PrismWeb.Drawings.faces/1, id: "f", faces: faces) end

      assert style.(%{"web" => face}) =~ ~s|[data-face="web"]{background-image:url("#{face}")}|

      for {name, src} <- [
            {~s(web"]{}) <> out, face},
            {"web\n", face},
            {"web", face <> ~s|")}| <> out},
            {"web", "https://x.test/a.svg"}
          ] do
        said = style.(%{name => src})
        refute said =~ "data-face" or said =~ "script" or said =~ "x.test"
      end
    end

    test "give a tincture without an icon the same flask each time" do
      flask = fn name -> render_component(&PrismWeb.Drawings.flask/1, name: name) end
      assert flask.("release-checklist") == flask.("release-checklist")
      assert length(for name <- 1..40, uniq: true, do: flask.("t#{name}")) > 6
    end
  end

  describe "every page" do
    test "with no session draws with the same roles, which it carries whole" do
      for outcome <- [nil, :done, :failed] do
        page =
          CyfrWeb.MinimalPage.send_page(
            Plug.Test.conn(:get, "/"),
            200,
            "Connected",
            "<p>Close this window.</p>",
            outcome: outcome
          ).resp_body

        assert pairs(page) == roles()

        used =
          for [_, name] <- Regex.scan(~r/var\((--color-[a-z-]+)\)/, page), uniq: true, do: name

        assert length(used) >= 7
        assert used -- Map.keys(roles()) == []
        # No colour but the roles': without their values none is left.
        refute String.replace(page, ~r/--color-[a-z-]+:[^;]+;/, "") =~
                 ~r/#[0-9a-f]{3,8}\b|rgba?\(/i
      end
    end

    # What a page may not draw with: a colour named or written out, whoever
    # names it, and a size beside the scale's.
    @drawn "bg|text|border|ring|divide|outline|placeholder|from|via|to|fill|stroke|shadow|accent|caret|decoration"
    @hues "gray|slate|zinc|neutral|stone|red|orange|amber|yellow|lime|green|emerald|teal|cyan|sky|blue|indigo|violet|purple|fuchsia|pink|rose"
    @raw Regex.compile!(
           "(?<![\\w-])(?:(?:#{@drawn})(?:-[xytrbl])?-(?:(?:#{@hues})-\\d{2,3}|black|white|\\[[^\\]\\s]*\\])" <>
             "|text-(?:xs|sm|base|lg|xl|[2-9]xl)" <>
             "|\\[(?:color|background[a-z-]*|border[a-z-]*color|fill|stroke|font|font-size):[^\\]\\s]*\\]" <>
             "|style=\"[^\"]*\")(?![\\w-])"
         )

    defp raw(source), do: @raw |> Regex.scan(source) |> List.flatten() |> Enum.uniq()

    test "draws with the roles and the scale alone: no colour named or written out, and no size of its own" do
      # The guard itself, on each way there is round it, and on what is no colour.
      ways =
        ~w|bg-[white] bg-[#ff0000] text-black text-[11pt] text-[clamp(10px,2vw,12px)] text-red-500
           text-xs bg-white border-t-[red] from-teal-200 [color:red] [font-size:11px]| ++
          [~s(style="color: red")]

      assert raw("hover:" <> Enum.join(ways, " md:")) == ways

      assert raw(
               "text-read bg-scrim/35 border-current text-inherit bg-transparent w-[3px] " <>
                 "border-t [&>svg]:block [overflow-wrap:anywhere] text-text-primary"
             ) == []

      for {name, rem} <- [{"read", "1"}, {"note", "0.9375"}, {"label", "0.875"}] do
        assert @css =~ "--text-#{name}: #{rem}rem;", name
      end

      for {file, source} <- pages() do
        # A QR code is read by a camera, dark on white in either mode: the
        # one ground that is no role.
        allowed =
          if file == "live/settings_live/invitation_links.ex", do: ["bg-[white]"], else: []

        assert raw(source) == allowed, file
      end
    end

    # A faded word is read worse than its ink says, and no role holds it.
    test "says held, waiting and off in an ink, never by fading the words" do
      faded =
        for {file, source} <- pages(),
            [class] <- Regex.scan(~r/(?<![\w-])(?:[a-z-]+:)*opacity-(?!0\b|100\b)[^\s"]+/, source),
            do: {file, class}

      # A spinner's two rings, the blurred picture behind a tincture that
      # opens, and a thread's picture under the pointer: none holds a word.
      assert Enum.sort(faded) == [
               {"live/compendium_live.ex", "opacity-25"},
               {"live/compendium_live.ex", "opacity-75"},
               {"live/registry_live.ex", "opacity-25"},
               {"live/registry_live.ex", "opacity-75"},
               {"live/shell_live.ex", "opacity-60"},
               {"live/thread_pane_live.ex", "hover:opacity-90"}
             ]

      # A card's controls, held as it opens, are in the muted ink, which is
      # read on every ground, and the solid one on a ground it is read on.
      assert @css =~
               ~r/\n\.system-card \[aria-disabled="true"\],\n\.system-card \[aria-disabled="true"\] \* \{\s*color: var\(--color-text-muted\);\s*\}/

      assert @css =~
               ~r/\n\.system-card \.bg-accent-primary\[aria-disabled="true"\] \{\s*background: var\(--color-surface-overlay\);\s*\}/
    end

    test "marks a state in a colour that is seen on the page's grounds" do
      roles = roles()

      marks =
        for {file, source} <- pages(),
            [_, role] <-
              Regex.scan(
                ~r/defp \w*(?:_dot|_dot_class|phase_color)\([^)]*\), do: "bg-([a-z-]+)/,
                source
              ),
            uniq: true,
            do: {file, role}

      assert length(marks) >= 12

      for {file, role} <- marks, side <- [0, 1], ground <- ~w(surface-base surface-raised) do
        of = &elem(roles["--color-" <> &1], side)
        ratio = contrast(of.(role), of.(ground))
        assert ratio >= 3.0, "#{file}: #{role} on #{ground}: #{Float.round(ratio, 2)}"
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

    test "its acts take a line of their own, and more, where they do not fit beside its title" do
      assigns = %{}

      html =
        rendered_to_string(~H"""
        <CoreComponents.page_header title="Aqua">
          <:actions><span id="act">Checking…</span></:actions>
        </CoreComponents.page_header>
        """)

      acts = html |> LazyHTML.from_fragment() |> LazyHTML.query("div:has(> #act)")
      classes = acts |> LazyHTML.attribute("class") |> hd() |> String.split()
      assert "flex-wrap" in classes and "min-w-0" in classes
      refute "shrink-0" in classes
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

    test "a button is as high as a press needs: 40 beside a field, 44, and 48 for a page's one act" do
      class = &(button(%{size: &1}) |> LazyHTML.attribute("class") |> hd())
      assert class.("sm") =~ "min-h-10"
      assert class.("md") =~ "min-h-11"
      assert class.("lg") =~ "min-h-12"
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

      # And whatever else its form says describes it: one attribute, both read.
      for field <- [
            &CoreComponents.input/1,
            &CoreComponents.textarea/1,
            &CoreComponents.secret_field(Map.put(&1, :field, "key"))
          ] do
        html = render_component(field, id: "key", "aria-describedby": "key-goes")

        assert Regex.scan(~r/aria-describedby="([^"]*)"/, html) == [
                 [~s(aria-describedby="key-refusal key-goes"), "key-refusal key-goes"]
               ]
      end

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
