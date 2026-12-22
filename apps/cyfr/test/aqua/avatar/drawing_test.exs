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
    assert {:error, sentence} = Drawing.read(bytes, "cap.svg")
    # One short sentence, which names the file.
    assert sentence =~ ~r/\A[A-Z][^.]*cap\.svg[^.]*\.\z/ or
             sentence =~ ~r/\A[A-Z].*cap\.svg.*\.\z/

    assert String.length(sentence) <= 80
    sentence
  end

  # What is drawn, both layers, each named colour as the drawing gives it.
  defp drawn(bytes, size \\ 128, colour \\ fn _name, given -> given end) do
    assert {:ok, drawing} = Drawing.read(bytes)

    for behind <- [true, false], into: "" do
      drawing |> Drawing.write(%{size: size, behind: behind}, colour) |> IO.iodata_to_binary()
    end
  end

  test "whatever is not drawing is refused, in one sentence that says what to do" do
    for {inside, says} <- [
          {"<script>alert(1)</script>", "Remove the script from cap.svg."},
          {"<SCRIPT>alert(1)</SCRIPT>", "Remove the script from cap.svg."},
          {"<svg:script>alert(1)</svg:script>", "Remove the script from cap.svg."},
          {~s(<path d="M0 0" onload="alert\(1\)"/>), "Remove the script from cap.svg."},
          {~s(<g ONCLICK="alert\(1\)"/>), "Remove the script from cap.svg."},
          {~s(<a href="https://x.test">#{@part}</a>), "Remove the link from cap.svg."},
          {~s(<path d="M0 0" href="https://x.test"/>), "Remove the link from cap.svg."},
          {~s(<path d="M0 0" xlink:href="//x.test"/>), "Remove the link from cap.svg."},
          {~s(<use/>), "Turn the cloned shapes in cap.svg into shapes of their own."},
          {~s(<image/>), "Remove the picture from cap.svg."},
          {"<foreignObject><p>x</p></foreignObject>", "Remove the web page from cap.svg."},
          {"<iframe/>", "Remove the web page from cap.svg."},
          {"<style>path{fill:red}</style>", "Remove the stylesheet from cap.svg."},
          {"<text>hello</text>", "Turn the text in cap.svg into shapes."},
          {"hello", "Turn the text in cap.svg into shapes."},
          {~s(<path d="M0 0" fill="url\(#a\)"/>), "Use plain colours only in cap.svg."},
          {~s(<path d="M0 0" fill="url  \(https://x.test\)"/>),
           "Use plain colours only in cap.svg."},
          {~s(<path d="M0 0" style="fill:URL\(https://x.test\)"/>),
           "Use plain colours only in cap.svg."},
          {~s(<path d="M0 0" style="background:url\(https://x.test\)"/>),
           "Use plain colours only in cap.svg."},
          {~s(<path d="M0 0" style="fill:u\\72l\(x\)"/>), "Save cap.svg again as a plain SVG."},
          {~s(<path d="M0 0" filter="blur\(4px\)"/>), "Remove the filter from cap.svg."},
          {~s(<path d="M0 0" style="mask:x"/>), "Remove the mask from cap.svg."},
          {"<linearGradient/>", "Use plain colours in cap.svg, not a gradient."},
          {~s(<defs><linearGradient xlink:href="#a"/></defs>#{@part}),
           "Use plain colours in cap.svg, not a gradient."},
          {~s(<defs><linearGradient xlink:href="&#35;a"/></defs>#{@part}),
           "Use plain colours in cap.svg, not a gradient."},
          {~s(<defs><linearGradient xlink:href="&#x20;&#x23;a"/></defs>#{@part}),
           "Use plain colours in cap.svg, not a gradient."},
          {~s(<defs><linearGradient xlink:href="&#47;&#35;a"/></defs>#{@part}),
           "Remove the link from cap.svg."},
          {~s(<defs><linearGradient xlink:href="https://x.test"/></defs>#{@part}),
           "Remove the link from cap.svg."},
          {"<mask/>", "Remove the mask from cap.svg."},
          {~s(<animate attributeName="d"/>), "Remove the animation from cap.svg."},
          {~s(<set attributeName="href" to="x"/>), "Remove the animation from cap.svg."},
          {~s(<path d="M0 0" stroke-dasharray="0.0001"/>),
           "Use solid lines in cap.svg, not dashed ones."},
          {~s(<path d="M0 0" display="none"/>), "Remove the hidden shapes from cap.svg."},
          {~s(<path d="M0 0" visibility="hidden"/>), "Remove the hidden shapes from cap.svg."},
          {~s(<path d="M0 0" style="display:none"/>), "Remove the hidden shapes from cap.svg."},
          {"<blink/>", "Remove <blink> from cap.svg."},
          {~s(<path d="M0 0" zoom="9"/>), "Remove zoom from cap.svg."},
          {"<?php echo 1 ?>", "Save cap.svg again as a plain SVG."},
          {"<![CDATA[x]]>", "Save cap.svg again as a plain SVG."},
          {"<!ENTITY a 'x'>", "Save cap.svg again as a plain SVG."}
        ] do
      assert refusal(svg(inside)) == says
    end
  end

  test "what is clipped, masked, filtered or marked by something else in the file is told as that" do
    for {name, says} <- [
          {"clip-path", "Remove the clipping from cap.svg."},
          {"mask", "Remove the mask from cap.svg."},
          {"filter", "Remove the filter from cap.svg."},
          {"marker", "Remove the line markers from cap.svg."},
          {"marker-start", "Remove the line markers from cap.svg."},
          {"marker-mid", "Remove the line markers from cap.svg."},
          {"marker-end", "Remove the line markers from cap.svg."},
          {"fill", "Use plain colours only in cap.svg."}
        ],
        given <- [~s(#{name}="url\(#a\)"), ~s(style="stroke:red; #{name}: url\(#a\)")],
        shape <- [~s(<g #{given}>#{@part}</g>), "<defs><g #{given}/></defs>" <> @part] do
      assert refusal(svg(shape)) == says
    end

    assert {:ok, _} = Drawing.read(svg(~s(<g clip-path="none" marker="none">#{@part}</g>)))
  end

  test "a plain document type is passed over, and one that declares anything of its own is refused" do
    declaration = ~s(<?xml version="1.0" encoding="UTF-8"?>\n)

    for doctype <- [
          "<!DOCTYPE svg>",
          ~s(<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://x.test/svg11.dtd">),
          ~s(<!-- made by hand -->\n<!DOCTYPE svg  PUBLIC '-//W3C//DTD SVG 1.1//EN'\n 'http://x.test/svg11.dtd'>\n<!-- and more -->)
        ],
        before <- ["", declaration] do
      assert drawn(before <> doctype <> svg(@part)) == drawn(svg(@part))
    end

    plain = "Save cap.svg again as a plain SVG."

    for doctype <- [
          "<!DOCTYPE svg []>",
          ~s(<!DOCTYPE svg [<!ENTITY a "x">]>),
          ~s(<!DOCTYPE svg [<!ENTITY a SYSTEM "file:///etc/passwd">]>),
          ~s(<!DOCTYPE svg PUBLIC "x" "y" [<!ATTLIST svg onload CDATA "x">]>),
          ~s(<!DOCTYPE svg <!ENTITY a "x">>),
          ~s(<!ENTITY a "x">),
          ~s(<?xml-stylesheet href="https://x.test/a.css"?>)
        ],
        before <- ["", declaration] do
      assert refusal(before <> doctype <> svg(@part)) == plain
    end

    # One alone, and before the drawing.
    refusal("<!DOCTYPE svg><!DOCTYPE svg>" <> svg(@part))
    refusal(svg("<!DOCTYPE svg>" <> @part))
    refusal(svg(@part) <> "<!DOCTYPE svg>")

    # A reference is no value a shape may have.
    assert refusal(svg(~s(<path d="&a;"/>))) == plain
    assert refusal(svg(~s(<path d="M0 0" fill="&#117;rl"/>))) =~ "#rrggbb"
  end

  test "a real export of Inkscape 0.92, blake3's own logo, gets in as it was saved" do
    bytes = File.read!(Path.expand("../../support/fixtures/inkscape_export.svg", __DIR__))
    assert bytes =~ "sodipodi:namedview" and bytes =~ "<metadata"
    assert {:ok, %{place: {0, 0, width, _}, shapes: [_layer]}} = Drawing.read(bytes)
    assert_in_delta width, 13.356, 0.001
    out = drawn(bytes)
    assert length(String.split(out, "<path")) == 3
    refute out =~ ~r/inkscape|font|Nasalization|id=/
  end

  test "what a part may not hold is refused inside what is passed over too" do
    for {inside, says} <- [
          {"<metadata><script>alert(1)</script></metadata>", "script"},
          {"<defs><g><script/></g></defs>", "script"},
          {~s(<title onclick="x">t</title>), nil},
          {~s(<defs><path onload="alert\(1\)"/></defs>), "script"},
          {~s(<desc><g xlink:href="x"/></desc>), "link"},
          {"<defs><style>x</style></defs>", "stylesheet"}
        ] do
      bytes = svg(inside <> @part)
      if says, do: assert(refusal(bytes) =~ says), else: refute(drawn(bytes) =~ "onclick")
    end
  end

  test "no name a file holds becomes an atom, in any place a name can stand" do
    names = for n <- 1..5_000, do: "zq#{n}x#{:rand.uniform(1_000_000_000)}"
    some = fn from, each -> names |> Enum.slice(from, 250) |> Enum.map_join(each) end

    files = [
      svg(some.(0, &"<#{&1}/>")),
      svg("<metadata>" <> some.(900, &"<#{&1}/>") <> "</metadata>" <> @part),
      svg("<defs>" <> some.(1800, &"<g #{&1}='1'/>") <> "</defs>" <> @part),
      svg(some.(2700, &"<title data-#{&1}='1'/>")),
      svg(@part, names |> Enum.slice(3600, 40) |> Enum.map_join(" ", &"xmlns:#{&1}='u:#{&1}'")),
      svg("<title>" <> some.(3700, &"&#{&1};") <> "</title>" <> @part),
      ~s(<?xml version="1.0" encoding="#{Enum.at(names, 4700)}" standalone="#{Enum.at(names, 4701)}"?>) <>
        svg(@part),
      svg(some.(4400, &"<path d='M0 0' fill='var(--#{String.replace(&1, ~r/\d/, "q")}, #fff)'/>"))
    ]

    # Every code path once before the count, so its own atoms are there.
    Enum.each(files, &Drawing.read/1)
    before = :erlang.system_info(:atom_count)
    read = Enum.map(files, &Drawing.read/1)
    assert :erlang.system_info(:atom_count) - before < 50

    for name <- names, do: assert_raise(ArgumentError, fn -> String.to_existing_atom(name) end)

    # The first is refused at its first unknown name; the names passed over
    # are read past.
    assert {:error, "Remove <zq1" <> _} = hd(read)
    assert Enum.count(read, &match?({:ok, _}, &1)) >= 5
  end

  # The work of reading `bytes`, counted by the runtime and not by a clock.
  defp work(bytes) do
    {_, before} = :erlang.process_info(self(), :reductions)
    _read = Drawing.read(bytes)
    {_, done} = :erlang.process_info(self(), :reductions)
    done - before
  end

  test "a file four times as long is at most some four times the work, whatever is in it" do
    long = fn length ->
      fill = fn text -> String.duplicate(text, div(length, byte_size(text))) end

      [
        nested: fill.("<g>"),
        open_comments: "<svg>" <> fill.("<!-- "),
        open_names: "<" <> fill.("a"),
        attributes: "<svg " <> fill.("a='1' "),
        letters: svg(~s(<g transform="#{fill.("a")}"/>)),
        style: svg(~s(<g style="#{fill.("fill:red;")}"/>)),
        references: svg(~s(<g data-x="#{fill.("url ")}"/>)),
        spaces: svg(~s(<g data-x="url#{fill.(" ")}"/>)),
        digits: svg(~s(<path d="M#{fill.("9")}"/>)),
        decimals: svg(~s(<path d="M.#{fill.("9")}"/>)),
        path: svg(~s(<path d="M0 0#{fill.("l1 1")}"/>)),
        tenths: svg(~s(<path d="M0 0l#{fill.(".1")}"/>)),
        points: svg(~s(<polygon points="#{fill.("1 1 ")}"/>)),
        blank: fill.(" "),
        shapes: svg(fill.("<g/>"))
      ]
    end

    # Loaded, so that the first is not charged for it.
    for {_name, bytes} <- long.(100), do: Drawing.read(bytes)

    for {{name, short}, {name, whole}} <- Enum.zip(long.(1_975), long.(7_900)) do
      {less, more} = {work(short), work(whole)}
      assert more <= 6 * less + 2_000, "#{name} took #{more} steps, and a quarter of it #{less}"
    end
  end

  test "a file is held to its bytes, shapes, depth and attributes" do
    big = svg(String.duplicate(@part, 300))
    assert byte_size(big) > Drawing.max_bytes()
    assert refusal(big) == "Make cap.svg smaller than 8 KB."
    assert drawn(svg(String.duplicate("<g/>", 200))) == ""
    assert refusal(svg(String.duplicate("<g/>", 201))) == "Use at most 200 shapes in cap.svg."
    assert refusal(svg(String.duplicate("<g>", 20))) == "Ungroup the shapes in cap.svg."

    # Depth and attributes are bounded in what is passed over too.
    deep = String.duplicate("<x>", 20) <> String.duplicate("</x>", 20)
    assert refusal(svg("<defs>#{deep}</defs>")) == "Ungroup the shapes in cap.svg."
    many = fn n -> "<defs><g #{Enum.map_join(1..n, " ", &"a#{&1}=''")}/></defs>" end
    assert {:ok, _} = Drawing.read(svg(many.(48)))
    assert refusal(svg(many.(49))) == "Save cap.svg again as a plain SVG."
  end

  test "the svg's own paint is written once for each layer, however many shapes stand under it" do
    paint = ~s(fill="#123456" stroke="#654321" stroke-width="3" transform="scale\(2\)")
    shapes = String.duplicate(~s(<path d="M0 0"/>), 60)
    behind = ~s(<g data-layer="behind"><path d="M1 1"/></g>)
    out = drawn(svg(shapes <> behind <> shapes, paint))
    assert length(String.split(out, "#123456")) == 3

    assert length(String.split(out, "scale")) == 1 and
             length(String.split(out, "matrix(2 0 0 2 0 0)")) == 3

    assert out =~ ~r/\A<g [^>]*><g><path d="M1 1 "\/><\/g><\/g><g /
  end

  test "no part is written out much longer than it was read" do
    group = &String.duplicate(&1, min(200, div(7_900, byte_size(&1))))

    for inside <- [
          group.("<g/>"),
          group.(~s|<path d="M0 0" transform="rotate(1)"/>|),
          group.(~s|<path d="M0 0" fill="red" stroke="red"/>|),
          ~s(<path d="M0 0l#{String.duplicate(".1", 3_800)}"/>),
          ~s(<polygon points="#{String.duplicate("1-1 ", 1_900)}"/>)
        ] do
      assert byte_size(drawn(svg(inside))) <= 3 * Drawing.max_bytes()
    end
  end

  test "a number, a stroke and a shape's size are bounded, the svg's own transform with the rest" do
    smaller = "Draw cap.svg at a smaller size."

    for shape <- [
          ~s(<path d="M0 0L10001 0"/>),
          ~s(<path d="M0 0L-10001 0"/>),
          ~s(<path d="M0 0L1e99 0"/>),
          ~s(<rect x="0" y="0" width="99999" height="1"/>),
          ~s(<path d="M0 0" stroke-width="2001"/>),
          ~s(<g transform="scale\(101\)">#{@part}</g>),
          # Each within the bound, and together past it.
          ~s(<g transform="scale\(50\)"><g transform="scale\(50\)">#{@part}</g></g>),
          ~s(<g transform="scale\(50\) scale\(50\)">#{@part}</g>),
          ~s(<g transform="scale\(90\) translate\(9000\)">#{@part}</g>),
          ~s(<path d="M0 0" transform="rotate\(1e9\)"/>)
        ],
        do: assert(refusal(svg(shape)) == smaller)

    half = ~s(<g transform="scale\(50\)">#{@part}</g>)
    assert {:ok, _} = Drawing.read(svg(half))
    assert refusal(svg(half, ~s(transform="scale\(3\)"))) == smaller
    assert refusal(svg(@part, ~s(transform="scale\(101\)"))) == smaller

    for {shape, says} <- [
          {~s(<path d="M0 0" stroke-miterlimit="101"/>), "Write each stroke-miterlimit"},
          {~s(<path d="M0 0" stroke-width="-1"/>), "Write each size in cap.svg as 0 or more."},
          {~s(<rect width="-1" height="2"/>), "Write each size in cap.svg as 0 or more."},
          {~s(<path d="M0 0" opacity="2"/>), "Write each opacity"},
          {~s(<path d="M0 0" opacity="-0.1"/>), "Write each opacity"},
          {~s(<path d="M0 0 NaN Infinity"/>), "plain SVG"},
          {~s(<path d="M0 0L1.#{String.duplicate("1", 24)} 0"/>), "plain SVG"},
          {~s(<path d="M0 0L#{String.duplicate("0", 24)}1 0"/>), "plain SVG"},
          {~s(<path d="M0 0L1..2 0"/>), nil},
          {~s(<path d="M0 0L. 0"/>), "plain SVG"},
          {~s(<path d="L0 0"/>), "plain SVG"},
          {~s(<path d="M0 0L"/>), "plain SVG"},
          {~s(<path d="M0 0Lz"/>), "plain SVG"},
          {~s(<path d="M0 0X1"/>), "plain SVG"},
          {~s(<path d="M0"/>), "plain SVG"},
          {~s(<path d="M0 0a1 1 0 2 1 3 3"/>), "plain SVG"},
          {~s(<polygon points="1 2 3"/>), "plain SVG"},
          {~s(<circle cx="1 2"/>), "plain SVG"}
        ] do
      if says, do: assert(refusal(svg(shape)) =~ says), else: refusal(svg(shape))
    end
  end

  test "a word, a transform and a mark of the drawing's own are each one CYFR knows, or refused" do
    plain = "Save cap.svg again as a plain SVG."

    for {inside, says} <- [
          # The words of a file that are written out as they stand.
          {~s(<path d="M0 0" stroke-linecap='x" onpointerdown="y'/>), plain},
          {~s(<path d="M0 0" stroke-linejoin="arcs"/>), plain},
          {~s(<path d="M0 0" fill-rule='"'/>), plain},
          {~s(<path d="M0 0" style='stroke-linecap:"'/>), plain},
          {~s(<g transform="scale\(1\) x"/>), plain},
          {~s(<g transform="scale"/>), plain},
          {~s(<g transform="spin\(1\)"/>), plain},
          {~s(<g transform="scale\(1 2 3\)"/>), plain},
          {~s(<g transform="#{String.duplicate("scale\(1\)", 17)}"/>), plain},
          {~s(<g transform="scale\(1\)#{String.duplicate(" ", 510)}"/>), plain},
          {~s(<g style="transform:scale\(9\)"/>), plain},
          {~s(<path d="M0 0"><path d="M0 0"/></path>), plain},
          {~s(<path d="M0 0" data-from="0"/>),
           "Write data-from and data-below in cap.svg as 1 to 512."},
          {~s(<path d="M0 0" data-below="513"/>),
           "Write data-from and data-below in cap.svg as 1 to 512."},
          {~s(<path d="M0 0" data-from="4x"/>),
           "Write data-from and data-below in cap.svg as 1 to 512."},
          {~s(<g><g data-layer="behind"/></g>),
           "Put data-layer in cap.svg on a group right under the svg."},
          {~s(<g data-layer="top"/>), "Write data-layer in cap.svg as behind."},
          {~s(<path d="M0 0" fill="hsl\(1 2 3\)"/>), "Write every colour in cap.svg as #rrggbb."}
        ] do
      assert refusal(svg(inside)) == says
    end

    for word <- ~w(butt round square),
        do: assert(drawn(svg(~s(<g stroke-linecap="#{word}">#{@part}</g>))) =~ word)

    assert {:ok, _} =
             Drawing.read(svg(~s(<g transform="#{String.duplicate("scale\(1\)", 16)}"/>)))
  end

  test "what is not one whole SVG is refused as no drawing" do
    long = String.duplicate("a", 65)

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
          svg(@part) <> "more",
          # Bytes no text has, in what would be passed over.
          svg("<title>a\x01b</title>" <> @part),
          svg("<title>a\x00b</title>" <> @part),
          svg("<title>" <> <<0xFF>> <> "</title>" <> @part),
          svg("<title data-#{long}='1'/>" <> @part),
          svg("<title><#{long}/></title>" <> @part),
          ~s(<svg viewBox="0 0 1 1"><g a=1/></svg>),
          ~s(<svg viewBox="0 0 1 1"><g fill="red" fill="blue"/></svg>),
          ~s(<svg viewBox="0 0 1 1"><g id="<"/></svg>)
        ] do
      assert refusal(bytes) == "Choose an SVG in place of cap.svg."
    end

    for svg <- [
          ~s(<svg>#{@part}</svg>),
          ~s(<svg viewBox="0 0 0 0">#{@part}</svg>),
          ~s(<svg viewBox="0 0 9">#{@part}</svg>),
          ~s(<svg width="0" height="9">#{@part}</svg>),
          ~s(<svg width="9mm" height="9mm">#{@part}</svg>)
        ],
        do: assert(refusal(svg) == "Set the page size in cap.svg.")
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

    assert refusal(svg(~s(<path d="M0 0" fill="var\(--main, url\(x\)\)"/>))) =~ "plain colours"
    assert refusal(svg(~s(<path d="M0 0" fill="var\(--main\)"/>))) =~ "#rrggbb"

    assert refusal(svg(@part, ~s(data-main="red"))) ==
             "Write data-main and data-accent in cap.svg as #rrggbb."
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
