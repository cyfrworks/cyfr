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
  effect, a gradient, an animation and an entity are each refused, and so
  is any element or attribute not known here. What drawing programs leave
  beside the shapes (an XML declaration, a plain document type line,
  comments, titles, metadata, ids, their own attributes) is passed over
  and never written. A refusal is one sentence that says what to do about
  the file.

  ## The reader's own bounds

  It is a reader of this one shape of file and no general XML parser: it
  resolves no entity, opens nothing, and hands every name back as a piece
  of the file's own text, compared with the lists below. **No atom is ever
  made from what a file says**, since atoms are never freed and the table
  is the whole server's. It goes over the bytes once and ends at the first
  thing it refuses. A file holds at most `max_bytes/0` bytes, 200 shapes
  and 16 levels; a number is at most 10,000 either way, a stroke 2,000
  wide, and the transforms over a shape together, the `svg`'s among them,
  scale it at most 100 times and move it at most 100,000, so no shape asks
  a browser for a surface beyond the picture's. The `svg`'s own paint is
  written once for each layer, so what is written stays near what was
  read.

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

  @max_bytes 8 * 1024
  @max_elements 200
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
                        letter-spacing word-spacing writing-mode)
  @passed_prefixes ~w(xmlns: xml: inkscape: sodipodi: sketch: serif: data- aria- font- text-)
  @passed_elements ~w(title desc metadata defs sodipodi:namedview)

  # What to do about a file, `{file}` its name. One a drawing program makes
  # by itself is mended by the plain export.
  @plain "Save {file} again as a plain SVG."
  @smaller "Draw {file} at a smaller size."
  @flat "Use plain colours only in {file}."
  @script "Remove the script from {file}."
  @link "Remove the link from {file}."
  @clones "Turn the cloned shapes in {file} into shapes of their own."
  @page "Remove the web page from {file}."
  @words_as_shapes "Turn the text in {file} into shapes."
  @still "Remove the animation from {file}."
  @markers "Remove the line markers from {file}."
  @clipping "Remove the clipping from {file}."
  @sized "Set the page size in {file}."
  @hidden "Remove the hidden shapes from {file}."

  # What must be the drawing's own say, or nothing.
  @unless_none %{
    "filter" => "Remove the filter from {file}.",
    "mask" => "Remove the mask from {file}.",
    "clip-path" => @clipping,
    "marker" => @markers,
    "marker-start" => @markers,
    "marker-mid" => @markers,
    "marker-end" => @markers,
    "stroke-dasharray" => "Use solid lines in {file}, not dashed ones."
  }

  @refused %{
    "script" => @script,
    "handler" => @script,
    "listener" => @script,
    "a" => @link,
    "use" => @clones,
    "style" => "Remove the stylesheet from {file}.",
    "link" => "Remove the stylesheet from {file}.",
    "image" => "Remove the picture from {file}.",
    "feimage" => "Remove the picture from {file}.",
    "foreignobject" => @page,
    "iframe" => @page,
    "object" => @page,
    "embed" => @page,
    "video" => "Remove the video from {file}.",
    "audio" => "Remove the sound from {file}.",
    "text" => @words_as_shapes,
    "tspan" => @words_as_shapes,
    "textpath" => @words_as_shapes,
    "animate" => @still,
    "animatemotion" => @still,
    "animatetransform" => @still,
    "animatecolor" => @still,
    "set" => @still
  }
  # Refused where they would be drawn; passed over inside `defs`, where
  # nothing can reach them.
  @effects %{
    "lineargradient" => "Use plain colours in {file}, not a gradient.",
    "radialgradient" => "Use plain colours in {file}, not a gradient.",
    "pattern" => "Use plain colours in {file}, not a pattern.",
    "filter" => "Remove the filter from {file}.",
    "mask" => "Remove the mask from {file}.",
    "clippath" => @clipping,
    "marker" => @markers,
    "symbol" => @clones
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
          place: :canvas | {number(), number(), number(), number()},
          main: Colour.t() | nil,
          accent: Colour.t() | nil,
          tones: [{String.t(), Colour.t()}],
          paint: shape(),
          shapes: [shape()]
        }

  @doc "The most bytes a part's file holds."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "The most shapes a part holds, its groups among them."
  @spec max_shapes() :: pos_integer()
  def max_shapes, do: @max_elements

  # ---------------------------------------------------------------------------
  # Reading
  # ---------------------------------------------------------------------------

  @doc """
  A drawing from its file, or one sentence that says what to do about the
  file, by the name a person knows it by.
  """
  @spec read(binary(), String.t()) :: {:ok, t()} | {:error, String.t()}
  def read(bytes, file \\ "the file") when is_binary(bytes) and is_binary(file) do
    if byte_size(bytes) > @max_bytes,
      do: {:error, too_large(file)},
      else: {:ok, drawing(bytes)}
  catch
    {:refused, sentence} -> {:error, String.replace(sentence, "{file}", file)}
  end

  @doc "The sentence a file past `max_bytes/0` is refused with, unread."
  @spec too_large(String.t()) :: String.t()
  def too_large(file), do: "Make #{file} smaller than #{div(@max_bytes, 1024)} KB."

  defp drawing(bytes) do
    if not String.valid?(bytes) or bytes =~ ~r/[\x00-\x08\x0B\x0C\x0E-\x1F]/, do: no_svg()

    case bytes |> without_mark() |> prolog() |> open() do
      {"svg", attrs, ended, rest} ->
        {head, over} = root(attrs)
        at = %{depth: 1, over: over}
        {children, rest} = if ended, do: {[], rest}, else: body(rest, "svg", at, [])
        if children(rest, :outside) != "", do: no_svg()

        if count(children) > @max_elements,
          do: refuse("Use at most #{@max_elements} shapes in {file}.")

        # Each name with the first colour the drawing gives it.
        tones = Enum.uniq_by(named([%{head.paint | children: children}]), &elem(&1, 0))
        Map.merge(head, %{tones: tones, shapes: children})

      _other ->
        no_svg()
    end
  end

  defp count(shapes), do: Enum.sum_by(shapes, &(1 + count(&1.children)))

  defp without_mark(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp without_mark(bytes), do: bytes

  # What an XML file may open with, one declaration and one plain document
  # type line, nothing either says being read. One that declares anything
  # of its own is refused.
  defp prolog(bytes) do
    rest =
      case String.trim_leading(bytes) do
        "<?xml" <> <<c, _::binary>> = declared when c in [?\s, ?\t, ?\r, ?\n] ->
          {_declaration, rest} = upto(declared, "?>")
          rest

        rest ->
          rest
      end

    case children(rest, :outside) do
      "<!DOCTYPE" <> rest ->
        {type, rest} = upto(rest, ">")
        if String.contains?(type, ["[", "<"]), do: refuse(@plain)
        children(rest, :outside)

      rest ->
        rest
    end
  end

  # What stands between elements: blank space and comments, passed over.
  # Any other text is refused, except in what is itself `:passed` over.
  defp children(bytes, where) do
    case bytes do
      "<!--" <> rest ->
        {_comment, rest} = upto(rest, "-->")
        children(rest, where)

      "<!DOCTYPE" <> _ when where == :outside ->
        bytes

      "<!" <> _ ->
        refuse(@plain)

      "<?" <> _ ->
        refuse(@plain)

      "<" <> _ ->
        bytes

      "" ->
        ""

      _text ->
        {text, rest} = text(bytes)

        if where != :passed and String.trim(text) != "",
          do: if(where == :shapes, do: refuse(@words_as_shapes), else: no_svg())

        children(rest, where)
    end
  end

  defp text(bytes) do
    case :binary.match(bytes, "<") do
      {at, 1} -> split(bytes, at)
      :nomatch -> {bytes, ""}
    end
  end

  # An element's children up to its close, which must be its own. `at` is
  # where the reading stands: its depth, and the transforms over it together.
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
            if inner.depth > @max_depth, do: refuse("Ungroup the shapes in {file}.")
            {inside, rest} = if ended, do: {[], rest}, else: body(rest, child, inner, [])
            if child != "g" and inside != [], do: refuse(@plain)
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
        if sentence = @refused[local(child)], do: refuse(sentence)
        if inward?(attrs), do: refuse(@effects[local(child)] || @plain)
        Enum.each(attrs, fn {attr, value} -> harmful(attr, value) end)
        if length(stack) > @max_depth, do: refuse("Ungroup the shapes in {file}.")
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
    do: refuse(@plain)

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

  @spec refused_element(String.t()) :: no_return()
  defp refused_element(name) do
    word = local(name)
    refuse(@refused[word] || @effects[word] || "Remove <#{name}> from {file}.")
  end

  # ---------------------------------------------------------------------------
  # Attributes
  # ---------------------------------------------------------------------------

  # What no attribute may be, on a shape or passed over.
  defp harmful(name, value) do
    local = local(name)

    cond do
      String.starts_with?(local, "on") -> refuse(@script)
      local in ~w(href src) -> refuse(@link)
      reaches?(value) -> refuse(reached(name, value))
      name == "style" and value =~ "\\" -> refuse(@plain)
      true -> :ok
    end
  end

  # Whether an `href` names something in this same file, as a gradient names
  # the one it takes its colours from: no link, and refused as what it is on.
  # Its `#`, and white space before it, may be written as the character's
  # number.
  @inward ~r/\A(?:\s|&#(?:0*(?:9|10|13|32)|x0*(?:9|[aA]|[dD]|20));)*(?:#|&#(?:0*35|x0*23);)/
  defp inward?(attrs),
    do: Enum.any?(attrs, fn {name, value} -> local(name) == "href" and value =~ @inward end)

  defp reaches?(value), do: value =~ ~r/url\s*\(|@import|javascript:/i

  # What names something else in the file: the clipping, the effect or the
  # marker it puts on a shape, and a colour otherwise.
  defp reached("style", style) do
    Enum.find_value(declarations(style), @flat, fn {name, value} ->
      reaches?(value) && @unless_none[name]
    end)
  end

  defp reached(name, _value), do: @unless_none[name] || @flat

  # What the `svg` says: where the shapes stand, the colours its tones stand
  # around, and the paint and the transform over every shape, as a `g` of
  # its own; and that transform, which the shapes' own count with.
  defp root(attrs) do
    attrs = checked(attrs, ~w(viewBox width height x y style) ++ @painted)
    given = Map.new(attrs)

    {paint, over} =
      shape("g", Enum.filter(attrs, &(elem(&1, 0) in ["style" | @painted])), %{
        depth: 0,
        over: {1.0, 0.0, 0.0, 1.0, 0.0, 0.0}
      })

    {%{
       place: place(given),
       main: marked(given["data-main"]),
       accent: marked(given["data-accent"]),
       paint: paint
     }, over}
  end

  defp marked(nil), do: nil

  defp marked(value) do
    case Colour.parse(value) do
      {:ok, colour} -> colour
      :error -> refuse("Write data-main and data-accent in {file} as #rrggbb.")
    end
  end

  defp place(%{"data-place" => "canvas"}), do: :canvas

  defp place(%{"viewBox" => box}) do
    case numbers(box) do
      [x, y, width, height] when width >= 1 and height >= 1 -> {x, y, width, height}
      _other -> refuse(@sized)
    end
  end

  defp place(%{"width" => width, "height" => height}) do
    case {length_of(width), length_of(height)} do
      {width, height} when width >= 1 and height >= 1 -> {0.0, 0.0, width, height}
      _other -> refuse(@sized)
    end
  catch
    {:refused, _of_a_shape} -> refuse(@sized)
  end

  defp place(_unsaid), do: refuse(@sized)

  # Every attribute known, or passed over, or refused by its name.
  defp checked(attrs, known) do
    Enum.filter(attrs, fn {name, value} ->
      harmful(name, value)

      cond do
        name in known -> true
        name in ~w(data-from data-below data-layer data-place data-main data-accent) -> true
        hidden?(name, value) -> refuse(@hidden)
        name in ~w(display visibility) -> false
        sentence = @unless_none[name] -> String.trim(value) != "none" and refuse(sentence)
        name in @passed_attributes -> false
        String.starts_with?(name, @passed_prefixes) -> false
        true -> refuse("Remove #{name} from {file}.")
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
        for {name, value} <- declarations(style),
            {name, value} <- declared(name, value),
            into: given,
            do: {name, value}
    end
  end

  defp declarations(style) do
    for declaration <- String.split(style, ";"),
        [name, value] <- [String.split(declaration, ":", parts: 2)],
        do: {String.trim(name), String.trim(value)}
  end

  defp declared("transform", _value), do: refuse(@plain)

  defp declared(name, value) do
    cond do
      name in @painted -> [{name, value}]
      hidden?(name, value) -> refuse(@hidden)
      sentence = @unless_none[name] -> if value == "none", do: [], else: refuse(sentence)
      true -> []
    end
  end

  defp pixels(nil), do: nil

  defp pixels(value) do
    case Integer.parse(value) do
      {size, ""} when size in 1..512 -> size
      _other -> refuse("Write data-from and data-below in {file} as 1 to 512.")
    end
  end

  defp layer(nil, _depth), do: false
  defp layer("behind", 1), do: true

  defp layer("behind", _deeper),
    do: refuse("Put data-layer in {file} on a group right under the svg.")

  defp layer(_other, _depth), do: refuse("Write data-layer in {file} as behind.")

  # ---------------------------------------------------------------------------
  # Values
  # ---------------------------------------------------------------------------

  defp value(name, value) when name in @paints, do: paint(value)
  defp value("d", value), do: {:text, path(value)}

  defp value("points", value) do
    points = numbers(value)
    if rem(length(points), 2) != 0, do: refuse(@plain)
    {:text, Enum.map_join(points, " ", &number_text/1)}
  end

  defp value(name, value) when name in @shares do
    share = length_of(value)
    if share < 0 or share > 1, do: refuse("Write each opacity in {file} as 0 to 1.")
    {:text, number_text(share)}
  end

  defp value("stroke-width", value),
    do: {:text, number_text(held(value, @max_stroke))}

  defp value("stroke-miterlimit", value) do
    limit = length_of(value)
    if limit < 0 or limit > 100, do: refuse("Write each stroke-miterlimit in {file} as 0 to 100.")
    {:text, number_text(limit)}
  end

  defp value(name, value) when is_map_key(@words, name) do
    word = String.trim(value)
    if word in @words[name], do: {:text, word}, else: refuse(@plain)
  end

  defp value(name, value) when name in @lengths,
    do: {:text, number_text(held(value, @max_number))}

  defp value(_coordinate, value), do: {:text, number_text(length_of(value))}

  defp held(value, most) do
    number = length_of(value)
    if number < 0, do: refuse("Write each size in {file} as 0 or more.")
    if number > most, do: refuse(@smaller)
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
      :error -> refuse("Write every colour in {file} as #rrggbb.")
    end
  end

  defp length_of(value) do
    case numbers(String.replace_suffix(String.trim(value), "px", "")) do
      [number] -> number
      _other -> refuse(@plain)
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

  # One number at the front of `text`, at most 23 characters long and within
  # `@max_number`, read digit by digit: a part may be nothing but numbers.
  defp number(<<sign, rest::binary>> = text) when sign in [?+, ?-],
    do: signed(text, rest, if(sign == ?-, do: -1, else: 1))

  defp number(text), do: signed(text, text, 1)

  defp signed(text, rest, sign) do
    {whole, digits, rest} = digits(rest, 0, 0)

    {value, digits, rest} =
      case rest do
        "." <> after_point ->
          {both, more, rest} = digits(after_point, whole, 0)
          if more > 23, do: refuse(@plain)
          {both / power(more), digits + more, rest}

        _rest ->
          {whole, digits, rest}
      end

    {value, rest} = exponent(rest, value)
    length = byte_size(text) - byte_size(rest)
    if digits == 0 or length > 23, do: refuse(@plain)
    if value > @max_number, do: refuse(@smaller)
    {sign * value, rest}
  end

  # Digits as a whole number, and how many: past 23 no more are added up.
  defp digits(<<c, rest::binary>>, sum, count) when c in ?0..?9,
    do: digits(rest, if(count < 24, do: sum * 10 + c - ?0, else: sum), count + 1)

  defp digits(rest, sum, count), do: {sum, count, rest}

  # An `e` after a number is its power of ten, of one digit or two.
  defp exponent(<<e, sign, a, rest::binary>>, value)
       when e in [?e, ?E] and sign in [?+, ?-] and a in ?0..?9,
       do: raised(rest, a - ?0, sign, value)

  defp exponent(<<e, a, rest::binary>>, value) when e in [?e, ?E] and a in ?0..?9,
    do: raised(rest, a - ?0, ?+, value)

  defp exponent(rest, value), do: {value, rest}

  defp raised(<<b, rest::binary>>, a, sign, value) when b in ?0..?9,
    do: {scaled(value, a * 10 + b - ?0, sign), rest}

  defp raised(rest, a, sign, value), do: {scaled(value, a, sign), rest}

  defp scaled(value, power, ?-), do: value / power(power)
  defp scaled(value, power, ?+), do: value * power(power)

  for n <- 0..99, do: defp(power(unquote(n)), do: unquote(Integer.pow(10, n)))

  # At most six decimals, and a whole number as one.
  defp number_text(number) when is_integer(number), do: Integer.to_string(number)

  defp number_text(number) do
    whole = trunc(number)

    if whole == number,
      do: Integer.to_string(whole),
      else: :erlang.float_to_binary(number, [:compact, decimals: 6])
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

  # Written onto one binary as it is read: a part may be all path, and a
  # page draws many.
  defp path(text) do
    case blank(text) do
      "" -> ""
      <<c, _::binary>> = rest when c in [?M, ?m] -> commands(rest, "")
      _other -> refuse(@plain)
    end
  end

  defp commands("", written), do: written

  defp commands(<<c, rest::binary>>, written) do
    written = <<written::binary, c>>

    case @arity[lower(c)] do
      nil -> refuse(@plain)
      0 -> commands(blank(rest), written)
      arity -> groups(blank(rest), arity, lower(c), written, 0)
    end
  end

  # A command's numbers, `read` of them so far: one group or more, each whole.
  defp groups(rest, arity, command, written, read) do
    at = rem(read, arity)

    if read > 0 and at == 0 and command?(rest) do
      commands(rest, written)
    else
      {number, rest} = if command == ?a and at in [3, 4], do: flag(rest), else: number(rest)
      written = <<written::binary, number_text(number)::binary, " ">>
      groups(blank(rest), arity, command, written, read + 1)
    end
  end

  defp command?(""), do: true
  defp command?(<<c, _::binary>>), do: c in ?a..?z or c in ?A..?Z

  # An arc's flags are one digit, often with nothing after them.
  defp flag(<<c, rest::binary>>) when c in [?0, ?1], do: {c - ?0, rest}
  defp flag(_other), do: refuse(@plain)

  defp lower(c) when c in ?A..?Z, do: c + 32
  defp lower(c), do: c

  # ---------------------------------------------------------------------------
  # Transforms
  # ---------------------------------------------------------------------------

  # At most as long as a drawing program writes one, since the search for
  # its steps begins again at every letter.
  defp transform(text) when byte_size(text) > 512, do: refuse(@plain)

  defp transform(text) do
    parts = Regex.scan(~r/([a-zA-Z]+)\s*\(([^()]*)\)/, text, capture: :all_but_first)

    if parts == [] or length(parts) > @max_depth or
         String.replace(text, ~r/[a-zA-Z]+\s*\([^()]*\)|[\s,]+/, "") != "",
       do: refuse(@plain)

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
  defp step(_other, _numbers), do: refuse(@plain)

  defp times({a, b, c, d, e, f}, {g, h, i, j, k, l}) do
    {a * g + c * h, b * g + d * h, a * i + c * j, b * i + d * j, a * k + c * l + e,
     b * k + d * l + f}
  end

  # The transforms over a shape together, within what a picture needs.
  defp within({a, b, c, d, e, f} = matrix) do
    if Enum.any?([a, b, c, d], &(abs(&1) > @max_scale)) or
         Enum.any?([e, f], &(abs(&1) > @max_move)),
       do: refuse(@smaller)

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

  @spec no_svg() :: no_return()
  defp no_svg, do: refuse("Choose an SVG in place of {file}.")

  @spec refuse(String.t()) :: no_return()
  defp refuse(sentence), do: throw({:refused, sentence})

  # ---------------------------------------------------------------------------
  # Writing
  # ---------------------------------------------------------------------------

  defp named(shapes) do
    Enum.flat_map(shapes, fn shape ->
      for({_attr, {:named, name, colour}} <- shape.attrs, do: {name, colour}) ++
        named(shape.children)
    end)
  end

  @doc """
  A drawing's shapes as the text of an SVG, those `behind` the character
  or those before it, as they stand at `size` pixels, under the paint its
  `svg` gives them all. `colour` answers a named colour from its name and
  the one the drawing gives it.
  """
  @spec write(t(), %{size: pos_integer(), behind: boolean()}, (String.t(), Colour.t() ->
                                                                 Colour.t())) :: iolist()
  def write(%{paint: paint, shapes: shapes}, %{size: size, behind: behind}, colour) do
    case Enum.filter(shapes, &(&1.behind == behind)) do
      [] -> []
      layer when paint.attrs == [] -> Enum.map(layer, &written(&1, size, colour))
      layer -> [written(%{paint | children: layer}, size, colour)]
    end
  end

  defp written(%{from: from, below: below}, size, _colour)
       when (from != nil and size < from) or (below != nil and size >= below),
       do: []

  defp written(%{tag: tag, attrs: attrs, children: children}, size, colour) do
    written = for {name, value} <- attrs, do: [" ", name, "=\"", value_text(value, colour), "\""]
    inside = for child <- children, [_ | _] = drawn <- [written(child, size, colour)], do: drawn

    # A group with nothing in it, at this size, is nothing.
    case {tag, inside} do
      {"g", []} -> []
      {"g", inside} -> ["<g", written, ">", inside, "</g>"]
      {tag, []} -> ["<", tag, written, "/>"]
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
