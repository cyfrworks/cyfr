# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Avatar.DrawingTest do
  @moduledoc """
  The one reader of an avatar part (`Aqua.Avatar.Drawing`): what it refuses
  and in which words, that nothing a file says becomes an atom or reaches
  what is written, and that numbers and work are bounded.
  """

  # The atom table is the whole VM's: no other test may add to it meanwhile.
  use ExUnit.Case, async: false

  alias Aqua.Avatar.Drawing

  doctest Aqua.Avatar.Colour

  @part ~s(<path d="M1 1L9 9" fill="#ff0000"/>)

  defp svg(inside, attrs \\ ""),
    do: ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" #{attrs}>#{inside}</svg>)

  defp refusal(bytes) do
    assert {:error, words} = Drawing.read(bytes)
    words
  end

  # What is drawn, both layers, each named colour as the drawing gives it.
  defp drawn(bytes, size \\ 128, colour \\ fn _name, given -> given end) do
    assert {:ok, drawing} = Drawing.read(bytes)

    for behind <- [true, false], into: "" do
      drawing |> Drawing.write(%{size: size, behind: behind}, colour) |> IO.iodata_to_binary()
    end
  end

  test "whatever is not drawing is refused, in words that name it" do
    for {inside, words} <- [
          {"<script>alert(1)</script>", "a script"},
          {"<SCRIPT>alert(1)</SCRIPT>", "a script"},
          {"<svg:script>alert(1)</svg:script>", "a script"},
          {~s(<path d="M0 0" onload="alert\(1\)"/>), "a script (`onload`)"},
          {~s(<g ONCLICK="alert\(1\)"/>), "a script (`ONCLICK`)"},
          {~s(<a href="https://x.test">#{@part}</a>), "a link"},
          {~s(<path d="M0 0" href="https://x.test"/>), "a link"},
          {~s(<path d="M0 0" xlink:href="//x.test"/>), "a link"},
          {~s(<use href="#a"/>), "a reference (`use`)"},
          {~s(<image href="https://x.test/a.png"/>), "a picture inside it"},
          {"<foreignObject><p>x</p></foreignObject>", "a page inside it"},
          {"<iframe/>", "a page inside it"},
          {"<style>path{fill:red}</style>", "a stylesheet"},
          {"<text>hello</text>", "text"},
          {"hello", "text"},
          {~s(<path d="M0 0" fill="url\(#a\)"/>), "a reference (`url`)"},
          {~s(<path d="M0 0" fill="url  \(https://x.test\)"/>), "a reference (`url`)"},
          {~s(<path d="M0 0" style="fill:URL\(https://x.test\)"/>), "a reference (`url`)"},
          {~s(<path d="M0 0" style="background:url\(https://x.test\)"/>), "a reference (`url`)"},
          {~s(<path d="M0 0" style="fill:u\\72l\(x\)"/>), "a `style` CYFR cannot read"},
          {~s(<path d="M0 0" filter="blur\(4px\)"/>), "an effect (`filter`)"},
          {~s(<path d="M0 0" style="mask:x"/>), "an effect (`mask`)"},
          {"<linearGradient/>", "a gradient"},
          {"<mask/>", "an effect (`mask`)"},
          {~s(<animate attributeName="d"/>), "an animation"},
          {~s(<set attributeName="href" to="x"/>), "an animation"},
          {~s(<path d="M0 0" stroke-dasharray="0.0001"/>), "a dashed line"},
          {~s(<path d="M0 0" display="none"/>), "a hidden shape"},
          {"<blink/>", "`<blink>`"},
          {~s(<path d="M0 0" zoom="9"/>), "`zoom`"},
          {"<?php echo 1 ?>", "a processing instruction"},
          {"<![CDATA[x]]>", "a document type or an entity"}
        ] do
      assert refusal(svg(inside)) =~ "holds " <> words
    end
  end

  test "a document type is refused before anything it declares is read, whatever follows it" do
    for doctype <- [
          "<!DOCTYPE svg>",
          ~s(<!DOCTYPE svg [<!ENTITY a "x">]>),
          ~s(<!DOCTYPE svg [<!ENTITY a SYSTEM "file:///etc/passwd">]>),
          ~s(<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://x.test/svg11.dtd">)
        ] do
      assert refusal(doctype <> svg(@part)) == "holds a document type or an entity"

      assert refusal(~s(<?xml version="1.0"?>\n) <> doctype <> svg(@part)) ==
               "holds a document type or an entity"
    end

    # With none declared, a reference to one is no value a shape may have.
    assert refusal(svg(~s(<path d="&a;"/>))) =~ "cannot read"
    assert refusal(svg(~s(<path d="M0 0" fill="&#117;rl"/>))) =~ "a colour CYFR cannot read"
  end

  test "what a part may not hold is refused inside what is passed over too" do
    for {inside, words} <- [
          {"<metadata><script>alert(1)</script></metadata>", "a script"},
          {"<defs><g><script/></g></defs>", "a script"},
          {~s(<title onclick="x">t</title>), nil},
          {~s(<defs><path onload="alert\(1\)"/></defs>), "a script (`onload`)"},
          {~s(<desc><a xlink:href="x"/></desc>), "a link"},
          {"<defs><style>x</style></defs>", "a stylesheet"}
        ] do
      bytes = svg(inside <> @part)
      if words, do: assert(refusal(bytes) =~ words), else: refute(drawn(bytes) =~ "onclick")
    end
  end

  test "no name a file holds becomes an atom, in any place a name can stand" do
    names = for n <- 1..5_000, do: "zq#{n}x#{:rand.uniform(1_000_000_000)}"
    some = fn from, each -> names |> Enum.slice(from, 900) |> Enum.map_join(each) end

    files = [
      svg(some.(0, &"<#{&1}/>")),
      svg("<metadata>" <> some.(900, &"<#{&1}/>") <> "</metadata>" <> @part),
      svg("<defs>" <> some.(1800, &"<g #{&1}='1'/>") <> "</defs>" <> @part),
      svg(some.(2700, &"<g data-#{&1}='1'/>")),
      svg(@part, names |> Enum.slice(3600, 40) |> Enum.map_join(" ", &"xmlns:#{&1}='u:#{&1}'")),
      svg("<title>" <> some.(3700, &"&#{&1};") <> "</title>" <> @part),
      ~s(<?xml version="1.0" encoding="#{Enum.at(names, 4700)}" standalone="#{Enum.at(names, 4701)}"?>) <>
        svg(@part),
      svg(some.(0, &"<path d='M0 0' fill='var(--#{String.replace(&1, ~r/\d/, "q")}, #fff)'/>"))
    ]

    # Every code path once before the count, so its own atoms are there.
    Enum.each(files, &Drawing.read/1)
    before = :erlang.system_info(:atom_count)
    read = Enum.map(files, &Drawing.read/1)
    assert :erlang.system_info(:atom_count) - before < 50

    for name <- names, do: assert_raise(ArgumentError, fn -> String.to_existing_atom(name) end)

    # The first is refused at its first unknown name; the names passed over
    # are read past.
    assert {:error, "holds `<zq1" <> _} = hd(read)
    assert Enum.count(read, &match?({:ok, _}, &1)) >= 5
  end

  test "a file costs no more than its 32 KB, whatever is in it" do
    fill = fn text -> String.duplicate(text, div(31_000, byte_size(text))) end

    for {name, bytes} <- [
          nested: fill.("<g>"),
          open_comments: "<svg>" <> fill.("<!-- "),
          open_names: "<" <> fill.("a"),
          attributes: "<svg " <> fill.("a='1' "),
          letters: svg(~s(<g transform="#{fill.("a")}"/>)),
          style: svg(~s(<g style="#{fill.("fill:red;")}"/>)),
          references: svg(~s(<g data-x="#{fill.("url ")}"/>)),
          spaces: svg(~s(<g data-x="url#{fill.(" ")}"/>)),
          digits: svg(~s(<path d="M#{fill.("9")}"/>)),
          path: svg(~s(<path d="M0 0#{fill.("l1 1")}"/>)),
          points: svg(~s(<polygon points="#{fill.("1 1 ")}"/>)),
          blank: fill.(" "),
          shapes: svg(fill.("<g/>"))
        ] do
      {micros, _read} = :timer.tc(fn -> Drawing.read(bytes) end)
      assert micros < 1_000_000, "#{name} took #{micros} µs"
    end

    big = svg(String.duplicate(@part, 2_000))
    assert byte_size(big) > Drawing.max_bytes()
    assert refusal(big) == "is larger than 32 KB"
    assert refusal(svg(fill.("<g/>"))) == "holds more than 500 shapes"
    assert refusal(svg(String.duplicate("<g>", 20))) =~ "is nested past"
  end

  test "a number, a stroke and a shape's size are bounded" do
    for shape <- [
          ~s(<path d="M0 0L10001 0"/>),
          ~s(<path d="M0 0L1e99 0"/>),
          ~s(<rect x="0" y="0" width="99999" height="1"/>),
          ~s(<circle cx="0" cy="0" r="-1"/>),
          ~s(<path d="M0 0" stroke-width="2001"/>),
          ~s(<path d="M0 0" stroke-width="-1"/>),
          ~s(<path d="M0 0" opacity="2"/>),
          ~s(<g transform="scale\(101\)">#{@part}</g>),
          # Each within the bound, and together past it.
          ~s(<g transform="scale\(50\)"><g transform="scale\(50\)">#{@part}</g></g>),
          ~s(<g transform="scale\(50\) scale\(50\)">#{@part}</g>),
          ~s(<g transform="scale\(90\) translate\(9000\)">#{@part}</g>),
          ~s(<path d="M0 0" transform="rotate\(1e9\)"/>)
        ],
        do: assert(refusal(svg(shape)) =~ ~r/holds .*(size|past|cannot read)/)

    assert refusal(svg(~s(<path d="M0 0 NaN Infinity"/>))) =~ "cannot read"
  end

  test "what is not one whole SVG is refused as no drawing" do
    for bytes <- [
          "",
          "hello",
          <<0xFF, 0xD8, 0xFF>>,
          "<html></html>",
          "<svg",
          svg("<g>"),
          svg("</g>"),
          svg("<g></path>"),
          svg(@part) <> svg(@part),
          ~s(<svg viewBox="0 0 1 1"><g a=1/></svg>),
          ~s(<svg viewBox="0 0 1 1"><g fill="red" fill="blue"/></svg>),
          ~s(<svg viewBox="0 0 1 1"><g fill="<"/></svg>)
        ] do
      assert refusal(bytes) == "is not an SVG drawing CYFR can read"
    end

    assert refusal(~s(<svg>#{@part}</svg>)) =~ "says no `viewBox`"
    assert refusal(~s(<svg viewBox="0 0 0 0">#{@part}</svg>)) =~ "`viewBox`"
  end

  test "what is written is written anew: a drawing program's leavings and a file's own text are not in it" do
    bytes = """
    <?xml version="1.0" encoding="UTF-8" standalone="no"?>
    <!-- Created with Inkscape -->
    <svg id="svg1" width="24px" height="24" viewBox="0 0 24 24" version="1.1"
         xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape"
         xmlns="http://www.w3.org/2000/svg" fill="none" stroke="currentColor" stroke-width="2">
      <title>secret title</title>
      <sodipodi:namedview id="n1" pagecolor="#ffffff"><inkscape:page x="0"/></sodipodi:namedview>
      <defs id="defs1"/>
      <g inkscape:label="Layer 1" inkscape:groupmode="layer" id="layer1" class="st0">
        <path d="m8,3 -4,0a2 2 0 01.5.5" style="fill:#F00;stroke-width:1.5px;-inkscape-stroke:none;stroke-dasharray:none"/>
        <rect x="1" y="2" width="3" height="4" fill="rgb(1, 2, 3)" stroke="Black"/>
      </g>
    </svg>
    """

    assert drawn(bytes) ==
             ~s(<g fill="none" stroke="#1f2620" stroke-width="2"><g>) <>
               ~s(<path d="m8 3 -4 0 a2 2 0 0 1 0.5 0.5 " fill="#ff0000" stroke-width="1.5"/>) <>
               ~s(<rect x="1" y="2" width="3" height="4" fill="#010203" stroke="#000000"/></g></g>)
  end

  test "a named colour is what is chosen for it, and only ever a colour" do
    bytes = svg(~s(<path d="M0 0" fill="var\(--main, #82384C\)" stroke="#123456"/>))
    assert drawn(bytes) =~ ~s(fill="#82384c" stroke="#123456")
    assert drawn(bytes, 128, fn "main", _ -> "#00ff00" end) =~ ~s(fill="#00ff00")

    for not_a_colour <- [~s("/><script>), "red;", "url(#a)", "#12345", nil],
        do: assert(drawn(bytes, 128, fn "main", _ -> not_a_colour end) =~ ~s(fill="#82384c"))

    assert refusal(svg(~s(<path d="M0 0" fill="var\(--main, url\(x\)\)"/>))) =~ "reference"
    assert refusal(svg(~s(<path d="M0 0" fill="var\(--main\)"/>))) =~ "a colour CYFR cannot read"
    assert refusal(svg(@part, ~s(data-main="red"))) =~ "main or accent colour"
  end

  test "a shape is drawn at its own sizes, and behind the character where it is marked" do
    bytes =
      svg(
        ~s(<g data-layer="behind"><circle cx="1" cy="1" r="1"/></g>) <>
          ~s(<path d="M0 0" data-from="48"/><rect x="0" y="0" width="1" height="1" data-below="33"/>)
      )

    {:ok, drawing} = Drawing.read(bytes)

    write =
      &IO.iodata_to_binary(Drawing.write(drawing, %{size: &1, behind: &2}, fn _, c -> c end))

    assert write.(128, true) =~ "circle"
    refute write.(128, false) =~ "circle"
    assert write.(48, false) =~ "path"
    refute write.(47, false) =~ "path"
    refute write.(33, false) =~ "rect"
    assert write.(32, false) =~ "rect"
    refute drawn(bytes) =~ "data-"
  end
end
