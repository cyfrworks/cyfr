# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Avatar.Drawing do
  @moduledoc """
  One part of an avatar, read from the SVG a person, Aqua or a pack's
  author wrote, and written anew from what was read.

  `read/1` is the one reader, asked when a part is written and again when
  it is drawn, so a file that reached the store by another way is held to
  the same rule. `write/3` never copies a byte of the file: every name in
  what it writes is this module's own, and every value was read into a
  number, a colour, a word of a short list or a path's commands.

  ## What a part may hold

  The elements `g`, `path`, `circle`, `ellipse`, `rect`, `line`,
  `polyline` and `polygon` under one `svg`, with their geometry, their
  colours and strokes, their opacity and a transform. A script, a handler,
  a link, a reference (`url()`, `use`), a stylesheet, a picture, text, an
  effect, a gradient, an animation, a document type and an entity are each
  refused by name, and so is any element or attribute not known here. What
  drawing programs leave beside the shapes (titles, metadata, ids, their
  own attributes) is passed over and never written.

  ## The reader's own bounds

  It is a reader of this one shape of file and no general XML parser: it
  resolves no entity, opens nothing, and hands every name back as a piece
  of the file's own text, compared with the lists below. **No atom is ever
  made from what a file says**, since atoms are never freed and the table
  is the whole server's. It goes over the bytes once and ends at the first
  thing it refuses. A file holds at most `max_bytes/0` bytes, 500 elements
  and 16 levels; a number is at most 10,000 either way, a stroke 2,000
  wide, and the transforms over a shape together scale it at most
  100 times and move it at most 100,000, so no shape asks a browser for a
  surface beyond the picture's.

  ## What a drawing says of itself

    * a colour is `#rrggbb`, or a named one with the colour it has until
      another is chosen, `var(--main, #82384c)`;
    * `data-main` and `data-accent` on the `svg` are the colours the
      part's `main` and `accent` tones stand around
      (`Aqua.Avatar.Colour.tone/3`);
    * `data-place="canvas"` on the `svg` says the shapes stand where they
      are drawn on the set's canvas; any other drawing is fitted into its
      slot's box;
    * `data-from` and `data-below` on a shape draw it from that size in
      pixels up, or below it;
    * `data-layer="behind"` on a child of the `svg` draws it behind the
      whole character.
  """

  alias Aqua.Avatar.Colour

  @max_bytes 32 * 1024
  @max_elements 500
  @max_depth 16
  @max_attributes 48
  @max_number 10_000
  @max_stroke 2_000
  @max_scale 100
  @max_move 100_000

  @numbers %{
    "circle" => ~w(cx cy r),
    "ellipse" => ~w(cx cy rx ry),
    "rect" => ~w(x y width height rx ry),
    "line" => ~w(x1 y1 x2 y2),
    "polyline" => [],
    "polygon" => [],
    "path" => [],
    "g" => []
  }
  @lengths ~w(r rx ry width height)

  @words %{
    "stroke-linecap" => ~w(butt round square),
    "stroke-linejoin" => ~w(miter round bevel),
    "fill-rule" => ~w(nonzero evenodd)
  }
  @paints ~w(fill stroke)
  @shares ~w(opacity fill-opacity stroke-opacity)
  @painted @paints ++
             @shares ++ Map.keys(@words) ++ ~w(stroke-width stroke-miterlimit transform)

  # What a drawing program leaves beside a shape and no picture needs.
  @passed_attributes ~w(id class version baseProfile xmlns enable-background role overflow
                        preserveAspectRatio clip-rule paint-order vector-effect color
                        shape-rendering color-rendering image-rendering text-rendering
                        color-interpolation color-interpolation-filters stroke-dashoffset
                        mix-blend-mode isolation solid-color solid-opacity text-anchor
                        letter-spacing word-spacing writing-mode marker)
  @passed_prefixes ~w(xmlns: xml: inkscape: sodipodi: sketch: serif: data- aria- font- text-)
  @passed_elements ~w(title desc metadata defs sodipodi:namedview)

  # What must be the drawing's own say, or nothing.
  @unless_none %{
    "filter" => "an effect (`filter`)",
    "mask" => "an effect (`mask`)",
    "clip-path" => "an effect (`clip-path`)",
    "marker-start" => "a reference (`marker`)",
    "marker-mid" => "a reference (`marker`)",
    "marker-end" => "a reference (`marker`)",
    "stroke-dasharray" => "a dashed line"
  }

  @refused %{
    "script" => "a script",
    "handler" => "a script",
    "listener" => "a script",
    "a" => "a link",
    "use" => "a reference (`use`)",
    "style" => "a stylesheet",
    "link" => "a stylesheet",
    "image" => "a picture inside it",
    "feimage" => "a picture inside it",
    "foreignobject" => "a page inside it",
    "iframe" => "a page inside it",
    "object" => "a page inside it",
    "embed" => "a page inside it",
    "video" => "a video",
    "audio" => "a sound",
    "text" => "text",
    "tspan" => "text",
    "textpath" => "text",
    "animate" => "an animation",
    "animatemotion" => "an animation",
    "animatetransform" => "an animation",
    "animatecolor" => "an animation",
    "set" => "an animation"
  }
  # Refused where they would be drawn; passed over inside `defs`, where
  # nothing can reach them.
  @effects %{
    "lineargradient" => "a gradient",
    "radialgradient" => "a gradient",
    "pattern" => "a pattern",
    "filter" => "an effect (`filter`)",
    "mask" => "an effect (`mask`)",
    "clippath" => "an effect (`clipPath`)",
    "marker" => "a reference (`marker`)",
    "symbol" => "a reference (`symbol`)"
  }

  @named_colours %{
    "black" => "#000000",
    "white" => "#ffffff",
    "red" => "#ff0000",
    "green" => "#008000",
    "blue" => "#0000ff",
    "yellow" => "#ffff00",
    "orange" => "#ffa500",
    "purple" => "#800080",
    "pink" => "#ffc0cb",
    "brown" => "#a52a2a",
    "gold" => "#ffd700",
    "gray" => "#808080",
    "grey" => "#808080",
    "silver" => "#c0c0c0"
  }

  @typep value :: {:text, iodata()} | {:named, String.t(), Colour.t()}
  @opaque shape :: %{
            tag: String.t(),
            attrs: [{String.t(), value()}],
            from: pos_integer() | nil,
            below: pos_integer() | nil,
            behind: boolean(),
            children: [shape()]
          }
  @type t :: %{
          place: :canvas | {float(), float(), float(), float()},
          main: Colour.t() | nil,
          accent: Colour.t() | nil,
          names: [String.t()],
          shapes: [shape()]
        }

  @doc "The most bytes a part's file holds."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  # ---------------------------------------------------------------------------
  # Reading
  # ---------------------------------------------------------------------------

  @doc """
  A drawing from its file, or what the file is or holds that no part may,
  as the words that follow its name in a sentence ("holds a script").
  """
  @spec read(binary()) :: {:ok, t()} | {:error, String.t()}
  def read(bytes) when is_binary(bytes) do
    if byte_size(bytes) > @max_bytes,
      do: {:error, "is larger than #{div(@max_bytes, 1024)} KB"},
      else: drawing(bytes)
  catch
    {:refused, words} -> {:error, words}
  end

  defp drawing(bytes) do
    if not String.valid?(bytes) or bytes =~ ~r/[\x00-\x08\x0B\x0C\x0E-\x1F]/, do: no_svg()

    rest = bytes |> without_mark() |> prolog()

    case open(rest) do
      {"svg", attrs, ended, rest} ->
        {children, rest} = if ended, do: {[], rest}, else: body(rest, "svg", start(), [])
        if children(rest, :outside) != "", do: no_svg()

        if count(children) > @max_elements,
          do: refuse("holds more than #{@max_elements} shapes")

        root(attrs, children)

      _other ->
        no_svg()
    end
  end

  defp count(shapes), do: Enum.sum_by(shapes, &(1 + count(&1.children)))

  defp without_mark(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp without_mark(bytes), do: bytes

  # The one line an XML file may open with; nothing it says is read.
  defp prolog(bytes) do
    case String.trim_leading(bytes) do
      "<?xml" <> rest ->
        {_declaration, rest} = upto(rest, "?>")
        children(rest, :outside)

      rest ->
        children(rest, :outside)
    end
  end

  # What stands between elements: blank space and comments, passed over.
  # Any other text is refused, except in what is itself `:passed` over.
  defp children(bytes, where) do
    case bytes do
      "<!--" <> rest ->
        {_comment, rest} = upto(rest, "-->")
        children(rest, where)

      "<!" <> _ ->
        refuse("holds a document type or an entity")

      "<?" <> _ ->
        refuse("holds a processing instruction")

      "<" <> _ ->
        bytes

      "" ->
        ""

      _text ->
        {text, rest} = text(bytes)

        if where != :passed and String.trim(text) != "",
          do: if(where == :shapes, do: refuse("holds text"), else: no_svg())

        children(rest, where)
    end
  end

  defp text(bytes) do
    case :binary.match(bytes, "<") do
      {at, 1} -> split(bytes, at)
      :nomatch -> {bytes, ""}
    end
  end

  # Where a reading stands: the depth, and the transforms over it together.
  defp start, do: %{depth: 1, over: {1.0, 0.0, 0.0, 1.0, 0.0, 0.0}}

  # An element's children up to its close, which must be its own.
  defp body(bytes, name, at, shapes) do
    case children(bytes, :shapes) do
      "</" <> rest ->
        {Enum.reverse(shapes), close(rest, name)}

      "" ->
        no_svg()

      rest ->
        {child, attrs, ended, rest} = open(rest)

        cond do
          child in @passed_elements ->
            body(if(ended, do: rest, else: pass(rest, [child])), name, at, shapes)

          Map.has_key?(@numbers, child) ->
            {shape, over} = shape(child, attrs, at)
            inner = %{depth: at.depth + 1, over: over}
            if inner.depth > @max_depth, do: refuse("is nested past #{@max_depth} levels")
            {inside, rest} = if ended, do: {[], rest}, else: body(rest, child, inner, [])
            if child != "g" and inside != [], do: refuse("holds a shape inside a shape")
            body(rest, name, at, [%{shape | children: inside} | shapes])

          true ->
            refused_element(child)
        end
    end
  end

  # What a passed element holds, to its close: nothing in it is kept, and
  # what no part may hold is refused in it all the same.
  defp pass(bytes, []), do: bytes

  defp pass(bytes, [name | above] = stack) do
    case children(bytes, :passed) do
      "</" <> rest ->
        rest |> close(name) |> pass(above)

      "" ->
        no_svg()

      rest ->
        {child, attrs, ended, rest} = open(rest)
        if words = @refused[local(child)], do: refuse("holds " <> words)
        Enum.each(attrs, fn {attr, value} -> harmful(attr, value) end)
        if length(stack) > @max_depth, do: refuse("is nested past #{@max_depth} levels")
        pass(rest, if(ended, do: stack, else: [child | stack]))
    end
  end

  # ---------------------------------------------------------------------------
  # Tags
  # ---------------------------------------------------------------------------

  # `<name attributes>` or `<name attributes/>`: the name, the attributes
  # in order, whether it closed itself, and the rest.
  defp open("<" <> rest) do
    {name, rest} = name(rest)
    {attrs, ended, rest} = attributes(rest, [], 0)
    {name, attrs, ended, rest}
  end

  defp open(_other), do: no_svg()

  defp close(bytes, name) do
    case name(bytes) do
      {^name, rest} ->
        case String.trim_leading(rest) do
          ">" <> rest -> rest
          _other -> no_svg()
        end

      _other ->
        no_svg()
    end
  end

  defp attributes(_bytes, _attrs, count) when count > @max_attributes,
    do: refuse("holds an element with more than #{@max_attributes} attributes")

  defp attributes(bytes, attrs, count) do
    case String.trim_leading(bytes) do
      "/>" <> rest ->
        {Enum.reverse(attrs), true, rest}

      ">" <> rest ->
        {Enum.reverse(attrs), false, rest}

      rest ->
        {name, rest} = name(rest)

        with "=" <> rest <- String.trim_leading(rest),
             <<quote, rest::binary>> when quote in [?", ?'] <- String.trim_leading(rest) do
          {value, rest} = upto(rest, <<quote>>)
          if String.contains?(value, "<"), do: no_svg()
          if List.keymember?(attrs, name, 0), do: no_svg()
          attributes(rest, [{name, value} | attrs], count + 1)
        else
          _other -> no_svg()
        end
    end
  end

  # A name as a piece of the file, at most 64 bytes of it.
  defp name(bytes) do
    case name_length(bytes, 0) do
      length when length in 1..64 -> split(bytes, length)
      _none_or_long -> no_svg()
    end
  end

  defp name_length(<<c, rest::binary>>, n)
       when c in ?a..?z or c in ?A..?Z or c in [?_, ?:] or
              (n > 0 and (c in ?0..?9 or c in [?-, ?.])),
       do: if(n > 64, do: n, else: name_length(rest, n + 1))

  defp name_length(_rest, n), do: n

  defp upto(bytes, mark) do
    case :binary.match(bytes, mark) do
      {at, length} ->
        {before, rest} = split(bytes, at)
        {before, binary_part(rest, length, byte_size(rest) - length)}

      :nomatch ->
        no_svg()
    end
  end

  defp split(bytes, at),
    do: {binary_part(bytes, 0, at), binary_part(bytes, at, byte_size(bytes) - at)}

  # An element's or attribute's name without its prefix, in lower case.
  defp local(name), do: name |> String.split(":") |> List.last() |> String.downcase()

  defp refused_element(name) do
    word = local(name)

    refuse(
      "holds " <> (@refused[word] || @effects[word] || "`<#{name}>`, which CYFR does not draw")
    )
  end

  # ---------------------------------------------------------------------------
  # Attributes
  # ---------------------------------------------------------------------------

  # What no attribute may be, on a shape or passed over.
  defp harmful(name, value) do
    local = local(name)

    cond do
      String.starts_with?(local, "on") -> refuse("holds a script (`#{name}`)")
      local in ~w(href src) -> refuse("holds a link")
      value =~ ~r/url\s*\(|@import|javascript:/i -> refuse("holds a reference (`url`)")
      name == "style" and value =~ "\\" -> refuse("holds a `style` CYFR cannot read")
      true -> :ok
    end
  end

  defp root(attrs, children) do
    attrs = checked(attrs, ~w(viewBox width height x y style) ++ @painted)

    given = Map.new(attrs)
    main = marked(given["data-main"])
    accent = marked(given["data-accent"])

    # Paint said on the `svg` holds for every shape in it.
    {painted, _over} =
      shape("g", Enum.filter(attrs, &(elem(&1, 0) in ["style" | @painted])), start())

    shapes = if painted.attrs == [], do: children, else: under(painted, children)

    {:ok,
     %{
       place: place(given),
       main: main,
       accent: accent,
       names: shapes |> names() |> Enum.uniq(),
       shapes: shapes
     }}
  end

  # Each child of the `svg` under its paint, so that one behind the
  # character stays a child of its own.
  defp under(painted, children),
    do:
      for(
        child <- children,
        do: %{painted | behind: child.behind, children: [%{child | behind: false}]}
      )

  defp marked(nil), do: nil

  defp marked(value) do
    case Colour.parse(value) do
      {:ok, colour} -> colour
      :error -> refuse("names a main or accent colour that is no `#rrggbb`")
    end
  end

  defp place(%{"data-place" => "canvas"}), do: :canvas

  defp place(%{"viewBox" => box}) do
    case numbers(box) do
      [x, y, width, height] when width >= 1 and height >= 1 -> {x, y, width, height}
      _other -> refuse("has a `viewBox` CYFR cannot read")
    end
  end

  defp place(%{"width" => width, "height" => height}) do
    case {length_of(width), length_of(height)} do
      {width, height} when width >= 1 and height >= 1 -> {0.0, 0.0, width, height}
      _other -> refuse("has a size CYFR cannot read")
    end
  end

  defp place(_unsaid), do: refuse("says no `viewBox`, so its size is not known")

  # Every attribute known, or passed over, or refused by its name.
  defp checked(attrs, known) do
    Enum.filter(attrs, fn {name, value} ->
      harmful(name, value)

      cond do
        name in known -> true
        name in ~w(data-from data-below data-layer data-place data-main data-accent) -> true
        hidden?(name, value) -> refuse("holds a hidden shape")
        name in ~w(display visibility) -> false
        words = @unless_none[name] -> String.trim(value) != "none" and refuse("holds " <> words)
        name in @passed_attributes -> false
        String.starts_with?(name, @passed_prefixes) -> false
        true -> refuse("holds `#{name}`, which CYFR does not draw")
      end
    end)
  end

  defp hidden?("display", value), do: String.trim(value) == "none"
  defp hidden?("visibility", value), do: String.trim(value) in ~w(hidden collapse)
  defp hidden?(_name, _value), do: false

  defp shape(tag, attrs, %{over: over, depth: depth}) do
    geometry = @numbers[tag] ++ shape_text(tag)
    given = attrs |> checked(geometry ++ @painted ++ ["style"]) |> styled()

    matrix = if value = given["transform"], do: transform(value)
    over = if matrix, do: within(times(over, matrix)), else: over

    written =
      for name <- geometry ++ (@painted -- ["transform"]),
          value = given[name],
          do: {name, value(name, value)}

    {%{
       tag: tag,
       attrs:
         if(matrix, do: [{"transform", {:text, matrix_text(matrix)}} | written], else: written),
       from: pixels(given["data-from"]),
       below: pixels(given["data-below"]),
       behind: layer(given["data-layer"], depth),
       children: []
     }, over}
  end

  defp shape_text("path"), do: ["d"]
  defp shape_text(tag) when tag in ~w(polyline polygon), do: ["points"]
  defp shape_text(_tag), do: []

  # A `style` attribute's own declarations, each as the attribute of its
  # name, which it overrides.
  defp styled(attrs) do
    given = Map.new(attrs)

    case Map.pop(given, "style") do
      {nil, given} ->
        given

      {style, given} ->
        for declaration <- String.split(style, ";"),
            [name, value] <- [String.split(declaration, ":", parts: 2)],
            name = String.trim(name),
            value = String.trim(value),
            {name, value} <- declared(name, value),
            into: given,
            do: {name, value}
    end
  end

  defp declared("transform", _value), do: refuse("holds a transform in its `style`")

  defp declared(name, value) do
    cond do
      name in @painted -> [{name, value}]
      hidden?(name, value) -> refuse("holds a hidden shape")
      words = @unless_none[name] -> if value == "none", do: [], else: refuse("holds " <> words)
      true -> []
    end
  end

  defp pixels(nil), do: nil

  defp pixels(value) do
    case Integer.parse(value) do
      {size, ""} when size in 1..512 -> size
      _other -> refuse("holds a size mark that is no whole number of pixels")
    end
  end

  defp layer(nil, _depth), do: false
  defp layer("behind", 1), do: true
  defp layer("behind", _deeper), do: refuse("marks a layer inside a layer")
  defp layer(_other, _depth), do: refuse("names a layer other than `behind`")

  # ---------------------------------------------------------------------------
  # Values
  # ---------------------------------------------------------------------------

  defp value(name, value) when name in @paints, do: paint(value)
  defp value("d", value), do: {:text, path(value)}

  defp value("points", value) do
    points = numbers(value)
    if rem(length(points), 2) != 0, do: refuse("holds points CYFR cannot read")
    {:text, points |> Enum.map(&number_text/1) |> Enum.intersperse(" ")}
  end

  defp value(name, value) when name in @shares do
    share = length_of(value)
    if share < 0 or share > 1, do: refuse("holds an opacity past 0 to 1")
    {:text, number_text(share)}
  end

  defp value("stroke-width", value),
    do: {:text, number_text(held(value, @max_stroke, "a stroke"))}

  defp value("stroke-miterlimit", value), do: {:text, number_text(held(value, 100, "a stroke"))}

  defp value(name, value) when is_map_key(@words, name) do
    word = String.trim(value)
    if word in @words[name], do: {:text, word}, else: unread(name)
  end

  defp value(name, value) when name in @lengths,
    do: {:text, number_text(held(value, @max_number, "a shape"))}

  defp value(_coordinate, value), do: {:text, number_text(length_of(value))}

  defp held(value, most, what) do
    number = length_of(value)
    if number < 0 or number > most, do: refuse("holds #{what} of a size CYFR does not draw")
    number
  end

  # A colour, or a named one with what it is until another is chosen.
  defp paint(value) do
    word = value |> String.trim() |> String.downcase()

    cond do
      word in ~w(none transparent) ->
        {:text, "none"}

      word == "currentcolor" ->
        {:named, "main", "#1f2620"}

      named = @named_colours[word] ->
        {:text, named}

      match = Regex.run(~r/\Avar\(\s*--([a-z][a-z-]{0,23})\s*,\s*(#[0-9a-f]{3,6})\s*\)\z/, word) ->
        [_all, name, colour] = match
        {:named, name, colour(colour)}

      match = Regex.run(~r/\Argb\(\s*(\d{1,3})[\s,]+(\d{1,3})[\s,]+(\d{1,3})\s*\)\z/, word) ->
        [r, g, b] = match |> tl() |> Enum.map(&String.to_integer/1)
        {:text, Colour.rgb(r, g, b)}

      true ->
        {:text, colour(word)}
    end
  end

  defp colour(word) do
    case Colour.parse(word) do
      {:ok, colour} -> colour
      :error -> refuse("holds a colour CYFR cannot read: write it `#rrggbb`")
    end
  end

  defp length_of(value) do
    case numbers(String.replace_suffix(String.trim(value), "px", "")) do
      [number] -> number
      _other -> refuse("holds a size CYFR cannot read")
    end
  end

  # Numbers parted by space, commas or nothing but their own signs.
  defp numbers(text), do: numbers(blank(text), [])
  defp numbers("", read), do: Enum.reverse(read)

  defp numbers(text, read) do
    {number, rest} = number(text)
    numbers(blank(rest), [number | read])
  end

  defp blank(<<c, rest::binary>>) when c in [?\s, ?\t, ?\r, ?\n, ?,], do: blank(rest)
  defp blank(rest), do: rest

  # One number at the front of `text`: at most 24 characters of it, so no
  # digits are read that would not be kept, and within `@max_number`.
  defp number(text) do
    head = binary_part(text, 0, min(byte_size(text), 24))

    case Regex.run(~r/\A[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d{1,2})?/, head) do
      [digits] when byte_size(digits) < 24 ->
        {_digits, rest} = split(text, byte_size(digits))
        number = decimal(digits)
        if abs(number) > @max_number, do: refuse("holds a number past #{@max_number}")
        {number, rest}

      _none_or_long ->
        refuse("holds a number CYFR cannot read")
    end
  end

  # Elixir reads a float only with digits on both sides of its point.
  defp decimal(digits) do
    {sign, digits} =
      case digits do
        "-" <> digits -> {-1, digits}
        "+" <> digits -> {1, digits}
        digits -> {1, digits}
      end

    digits = if String.starts_with?(digits, "."), do: "0" <> digits, else: digits
    {number, _rest} = digits |> String.replace(~r/\.(?=\z|[eE])/, "") |> Float.parse()
    sign * number
  end

  defp number_text(number) do
    text = :erlang.float_to_binary(number / 1, [:compact, decimals: 6])
    String.replace_suffix(text, ".0", "")
  end

  # ---------------------------------------------------------------------------
  # Paths
  # ---------------------------------------------------------------------------

  @arity %{
    ?m => 2,
    ?l => 2,
    ?t => 2,
    ?h => 1,
    ?v => 1,
    ?c => 6,
    ?s => 4,
    ?q => 4,
    ?a => 7,
    ?z => 0
  }

  defp path(text) do
    case blank(text) do
      "" -> ""
      <<c, _::binary>> = rest when c in [?M, ?m] -> commands(rest, [])
      _other -> unread("path")
    end
  end

  defp commands("", written), do: Enum.reverse(written)

  defp commands(<<c, rest::binary>>, written) do
    case @arity[lower(c)] do
      nil -> unread("path")
      0 -> commands(blank(rest), [c | written])
      arity -> groups(blank(rest), arity, lower(c), [c | written], 0)
    end
  end

  # A command's numbers, one group or more of them.
  defp groups(<<c, _::binary>> = rest, _arity, _command, written, read)
       when read > 0 and (c in ?a..?z or c in ?A..?Z),
       do: commands(rest, written)

  defp groups("", _arity, _command, written, read) when read > 0, do: commands("", written)
  defp groups("", _arity, _command, _written, 0), do: unread("path")

  defp groups(rest, arity, command, written, read) do
    {numbers, rest} =
      Enum.map_reduce(1..arity, rest, fn n, rest ->
        {number, rest} =
          if command == ?a and n in [4, 5], do: flag(rest), else: number(rest)

        {number, blank(rest)}
      end)

    text = numbers |> Enum.map(&number_text/1) |> Enum.intersperse(" ")
    groups(rest, arity, command, [[text, " "] | written], read + 1)
  end

  # An arc's flags are one digit, often with nothing after them.
  defp flag(<<c, rest::binary>>) when c in [?0, ?1], do: {c - ?0, rest}
  defp flag(_other), do: unread("path")

  defp lower(c) when c in ?A..?Z, do: c + 32
  defp lower(c), do: c

  # ---------------------------------------------------------------------------
  # Transforms
  # ---------------------------------------------------------------------------

  # At most as long as a drawing program writes one, since the search for
  # its steps begins again at every letter.
  defp transform(text) when byte_size(text) > 512, do: unread("transform")

  defp transform(text) do
    parts = Regex.scan(~r/([a-zA-Z]+)\s*\(([^()]*)\)/, text, capture: :all_but_first)

    if parts == [] or length(parts) > @max_depth or
         String.replace(text, ~r/[a-zA-Z]+\s*\([^()]*\)|[\s,]+/, "") != "",
       do: unread("transform")

    Enum.reduce(parts, {1.0, 0.0, 0.0, 1.0, 0.0, 0.0}, fn [name, inside], matrix ->
      times(matrix, step(name, numbers(inside)))
    end)
  end

  defp step("translate", [x]), do: {1.0, 0.0, 0.0, 1.0, x, 0.0}
  defp step("translate", [x, y]), do: {1.0, 0.0, 0.0, 1.0, x, y}
  defp step("scale", [s]), do: {s, 0.0, 0.0, s, 0.0, 0.0}
  defp step("scale", [x, y]), do: {x, 0.0, 0.0, y, 0.0, 0.0}

  defp step("rotate", [degrees]) do
    angle = degrees * :math.pi() / 180
    {:math.cos(angle), :math.sin(angle), -:math.sin(angle), :math.cos(angle), 0.0, 0.0}
  end

  defp step("rotate", [degrees, x, y]) do
    {1.0, 0.0, 0.0, 1.0, x, y}
    |> times(step("rotate", [degrees]))
    |> times({1.0, 0.0, 0.0, 1.0, -x, -y})
  end

  defp step("matrix", [a, b, c, d, e, f]), do: {a, b, c, d, e, f}
  defp step(_other, _numbers), do: unread("transform")

  defp times({a, b, c, d, e, f}, {g, h, i, j, k, l}) do
    {a * g + c * h, b * g + d * h, a * i + c * j, b * i + d * j, a * k + c * l + e,
     b * k + d * l + f}
  end

  # The transforms over a shape together, within what a picture needs.
  defp within({a, b, c, d, e, f} = matrix) do
    if Enum.any?([a, b, c, d], &(abs(&1) > @max_scale)) or
         Enum.any?([e, f], &(abs(&1) > @max_move)),
       do: refuse("holds a shape of a size CYFR does not draw")

    matrix
  end

  defp matrix_text(matrix),
    do: [
      "matrix(",
      matrix |> Tuple.to_list() |> Enum.map(&number_text/1) |> Enum.intersperse(" "),
      ")"
    ]

  # ---------------------------------------------------------------------------
  # Refusals
  # ---------------------------------------------------------------------------

  defp no_svg, do: refuse("is not an SVG drawing CYFR can read")
  defp unread(what), do: refuse("holds a `#{what}` CYFR cannot read")

  @spec refuse(String.t()) :: no_return()
  defp refuse(words), do: throw({:refused, words})

  # ---------------------------------------------------------------------------
  # Writing
  # ---------------------------------------------------------------------------

  defp names(shapes) do
    Enum.flat_map(shapes, fn shape ->
      for({_attr, {:named, name, _colour}} <- shape.attrs, do: name) ++ names(shape.children)
    end)
  end

  @doc """
  A drawing's shapes as the text of an SVG, those `behind` the character
  or those before it, as they stand at `size` pixels. `colour` answers a
  named colour from its name and the one the drawing gives it.
  """
  @spec write(t(), %{size: pos_integer(), behind: boolean()}, (String.t(), Colour.t() ->
                                                                 Colour.t())) :: iodata()
  def write(%{shapes: shapes}, %{size: size, behind: behind}, colour) do
    for shape <- shapes, shape.behind == behind, do: written(shape, size, colour)
  end

  defp written(%{from: from, below: below}, size, _colour)
       when (from != nil and size < from) or (below != nil and size >= below),
       do: []

  defp written(%{tag: tag, attrs: attrs, children: children}, size, colour) do
    written = for {name, value} <- attrs, do: [" ", name, "=\"", value_text(value, colour), "\""]

    case children do
      [] when tag != "g" ->
        ["<", tag, written, "/>"]

      children ->
        ["<", tag, written, ">", Enum.map(children, &written(&1, size, colour)), "</", tag, ">"]
    end
  end

  defp value_text({:text, text}, _colour), do: text

  # A chosen colour is a colour here too, whatever chose it.
  defp value_text({:named, name, given}, colour) do
    case Colour.parse(colour.(name, given)) do
      {:ok, chosen} -> chosen
      :error -> given
    end
  end
end
