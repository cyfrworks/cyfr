# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Avatar do
  @moduledoc """
  The crew's avatars: a character and what it wears, put together from the
  parts of a set.

  ## A set is a scroll's folder

  The parts stand beside a scroll named `avatars`, in a pack's
  `skills/avatars/` (`Aqua.Files.Packs`): the scroll says how a part is
  drawn, `set.json` how the parts fit (`Aqua.Avatar.Set`), and each part
  is one drawing at `<slot>/<name>.svg` (`Aqua.Avatar.Drawing`). The
  character is a part too, so nothing here knows which animal it is. CYFR's
  own set ships in the pack `cyfr` and follows the release with it. A pack
  whose folder has a `set.json` holds a set of its own, named by the pack,
  a pack brought in among them; one without adds its parts to `cyfr`'s. A
  part is named `<pack>:<name>`.

  Being files of a pack, they cost what a scroll's files do: a program
  that loads packs carries the drawings in its copy, a part added is a
  new copy at its next session, and the scroll is one line of Aqua's list
  of scrolls. The pack's switch, which is about what programs carry, hides
  no avatar.

  ## A crew member's avatar

  The `avatar` of its file (`Aqua.Files.Agent`), a flat map of text:

      avatar:
        set: "cyfr"                 # the set, `cyfr` when absent
        palette: "plum"             # one of the set's, or a colour
        head: "cyfr:capybara"       # a slot's part
        hat: "mine:crown"
        hat.main: "#a83232"         # that part's own colours
        hat.accent: "#f2eee7"

  A slot it does not name is empty. A part that is gone is not drawn, and
  a slot that is never empty falls back to the one below. A member with no
  avatar wears what its name picks from the shipped parts, the same each
  time: each part is scored with the name and the highest wins, so a part
  added to a release changes the few faces it wins and no other.

  ## What a part may do

  Nothing. `admit/3` refuses, as any write into the pack is made, a part
  that holds more than shapes in plain colours. A drawing is read by that
  same rule each time it is drawn, since a pack brought in is kept as its
  author made it, and what is drawn is text written anew from what was
  read. It reaches a page as the address of an image alone
  (`data:image/svg+xml`), in which a browser runs no script and fetches
  nothing.

  One call reads each file it needs once, however many members wear it.
  """

  alias Aqua.Avatar.Colour
  alias Aqua.Avatar.Drawing
  alias Aqua.Avatar.Set
  alias Aqua.Files.Agent, as: AquaAgent
  alias Aqua.Files.Packs
  alias Aqua.Files.Path, as: AquaPath
  alias Sanctum.Context

  @scroll "avatars"
  @record "set.json"
  @part ".svg"
  @max_parts 100
  @max_choices 48

  @tones ~w(main accent)

  @type avatar :: %{String.t() => String.t()}

  @typedoc "One part offered: its name, title and picture, and its file when the person may remove it."
  @type offer :: %{
          ref: String.t(),
          title: String.t(),
          picture: String.t(),
          tones: [String.t()],
          file: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # Names
  # ---------------------------------------------------------------------------

  @doc "The scroll of a pack that holds its avatar parts, by its full name."
  @spec scroll(String.t()) :: String.t()
  def scroll(pack), do: Packs.full_name(pack, @scroll)

  @doc """
  A new part's name and its path inside `pack`, from its slot and the name
  of the file a person chose: that name's letters and digits in lower
  case, `part` when it has none, and numbered while `taken` holds it, so a
  file added never writes over one that is there.
  """
  @spec part(String.t(), String.t(), String.t(), [String.t()]) :: {String.t(), String.t()}
  def part(pack, slot, filename, taken) do
    name =
      filename
      |> Path.basename()
      |> Path.rootname()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 40)
      |> String.trim("-")

    name = if name == "", do: "part", else: name

    name =
      [name]
      |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{name}-#{&1}"))
      |> Enum.find(&(Packs.full_name(pack, &1) not in taken))

    {Packs.full_name(pack, name),
     Enum.join([AquaPath.skills_dirname(), @scroll, slot, name <> @part], "/")}
  end

  # ---------------------------------------------------------------------------
  # The rule a write meets
  # ---------------------------------------------------------------------------

  @doc """
  Whether a pack may hold what a write leaves in its `skills/avatars/`,
  asked for the files the write changes (`Aqua.Files.Packs.admit_edit/4`):
  a part is a drawing this module draws, `set.json` a record it reads, and
  nothing stands there but them and Markdown. At most #{@max_parts} parts.
  """
  @spec admit([{Arca.Storage.path(), binary()}], [{Arca.Storage.path(), binary()}]) ::
          :ok | {:error, {:invalid_argument, String.t()}}
  def admit(current, next) do
    held = Map.new(current)

    changed =
      for {[skills, @scroll | rel] = path, bytes} <- next,
          skills == AquaPath.skills_dirname(),
          Map.get(held, path) != bytes,
          do: {rel, bytes}

    with :ok <- Enum.find_value(changed, :ok, &refusal/1) do
      if changed != [] and Enum.count(next, &part?/1) > @max_parts,
        do: refuse("A pack holds at most #{@max_parts} avatar parts: remove one first"),
        else: :ok
    end
  end

  defp part?({[skills, @scroll, _slot, file], _bytes}),
    do: skills == AquaPath.skills_dirname() and String.ends_with?(file, @part)

  defp part?(_other), do: false

  defp refusal({[@record], bytes}) do
    case Set.read(bytes) do
      {:ok, _record} -> nil
      {:error, words} -> refuse("#{@record} #{words}")
    end
  end

  defp refusal({[slot, file], bytes}) do
    if Set.slot_name?(slot) and part_name(file) != nil do
      case Drawing.read(bytes) do
        {:ok, _drawing} -> nil
        {:error, words} -> refuse("#{file} #{words}: an avatar part is shapes in plain colours")
      end
    else
      misplaced([slot, file])
    end
  end

  defp refusal({rel, _bytes}), do: misplaced(rel)

  defp misplaced(rel) do
    if not String.ends_with?(List.last(rel), ".md"),
      do:
        refuse(
          "#{Enum.join(rel, "/")} is no avatar part: a part is skills/avatars/<slot>/<name>.svg"
        )
  end

  defp part_name(file) do
    name = Path.rootname(file, @part)
    if name != file and AquaPath.valid_name?(name), do: name
  end

  defp refuse(sentence), do: {:error, {:invalid_argument, sentence}}

  # ---------------------------------------------------------------------------
  # What a crew file may say
  # ---------------------------------------------------------------------------

  @doc """
  An avatar as a crew file keeps it, checked: names by the packs' grammar,
  and a colour a colour and nothing else. An empty one is none. Whether
  its parts stand is asked when it is drawn.
  """
  @spec check(term()) :: {:ok, avatar() | nil} | {:error, :avatar_invalid}
  def check(none) when none in [nil, %{}], do: {:ok, nil}

  def check(%{} = avatar) when map_size(avatar) <= @max_choices do
    Enum.reduce_while(avatar, {:ok, %{}}, fn {key, value}, {:ok, kept} ->
      case is_binary(key) and is_binary(value) and choice(String.split(key, "."), value) do
        {:ok, value} -> {:cont, {:ok, Map.put(kept, key, value)}}
        _other -> {:halt, {:error, :avatar_invalid}}
      end
    end)
  end

  def check(_other), do: {:error, :avatar_invalid}

  defp choice(["set"], value), do: valid(AquaPath.valid_name?(value), value)

  defp choice(["palette"], value) do
    with :error <- Colour.parse(value), do: valid(AquaPath.valid_name?(value), value)
  end

  defp choice([slot], value),
    do: valid(Set.slot_name?(slot) and match?({:ok, _, _}, Packs.split_name(value)), value)

  defp choice([slot, tone], value) when tone in @tones,
    do: if(Set.slot_name?(slot), do: Colour.parse(value), else: :error)

  defp choice(_other, _value), do: :error

  defp valid(true, value), do: {:ok, value}
  defp valid(false, _value), do: :error

  # ---------------------------------------------------------------------------
  # Faces
  # ---------------------------------------------------------------------------

  @doc """
  The avatars of the athanor's crew at `size` pixels, by name, each the
  address of an image. `names` are drawn too: a member taken out of the
  crew, whose lines stay, wears what its name picks once its file is gone.
  None when the store cannot be read.
  """
  @spec faces(Context.t(), pos_integer(), [String.t()]) :: %{String.t() => String.t()}
  def faces(%Context{} = ctx, size, names \\ []) when is_integer(size) do
    with {:ok, sets} <- sets(ctx),
         {:ok, agents, _errors} <- AquaAgent.list(ctx) do
      crew = Map.new(for a <- agents, not AquaPath.soul?(a.name), do: {a.name, a})

      worn =
        for name <- Enum.uniq(Map.keys(crew) ++ names), not AquaPath.soul?(name) do
          member = Map.get(crew, name, %{})
          {name, look(sets, member[:avatar], name), runs_on(member)}
        end

      drawings = read(ctx, sets, Enum.flat_map(worn, fn {_name, look, _on} -> refs(look) end))
      Map.new(worn, fn {name, look, on} -> {name, draw(look, drawings, on, size)} end)
    else
      _unread -> %{}
    end
  end

  # What a member runs on, as a set's `glow` names it.
  defp runs_on(%{program: program}) when is_binary(program), do: program

  defp runs_on(%{brain_ref: ref}) when is_binary(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %{name: name}} -> name
      _other -> nil
    end
  end

  defp runs_on(_member), do: nil

  @doc """
  What a crew member's avatar is chosen from: the sets, and the parts of
  the one it wears with a picture of each, its colours, and the avatar as
  it stands, every choice said (`worn`), the one its name picks when it has
  none, and the pack a part of the person's own is added to, nil for a set
  that was brought in, which is kept as it came. `brain` is the member's
  `program` or `brain_ref`, whose light it wears.
  """
  @spec wardrobe(Context.t(), String.t(), avatar() | nil, map()) ::
          {:ok, map()} | {:error, term()}
  def wardrobe(%Context{} = ctx, name, avatar, brain \\ %{}) do
    with {:ok, sets} <- sets(ctx) do
      look = look(sets, avatar, name)
      set = look.set
      all = for {slot, parts} <- set.parts, {ref, _path} <- parts, do: {slot, ref}
      drawings = read(ctx, sets, for({slot, ref} <- all, do: {set.name, slot, ref}))

      [%{slot: first} = character | _] = set.record.slots
      body = {character, drawings[{set.name, first, picked(first, set, name, true)}]}

      slots =
        for slot <- set.record.slots do
          offers =
            for {ref, path} <- Enum.sort(Map.get(set.parts, slot.slot, %{})),
                %{} = drawing <- [drawings[{set.name, slot.slot, ref}]],
                do: offer(set, slot, ref, path, drawing, body)

          Map.merge(slot, %{offers: offers})
        end

      {:ok,
       %{
         sets: Enum.sort(Map.keys(sets)),
         set: set.name,
         slots: slots,
         palette: set.record.palette,
         swatches: set.record.swatches,
         worn: said(look),
         picture: draw(look, drawings, runs_on(brain), 128),
         add_to: add_to(sets, set)
       }}
    end
  end

  # CYFR's set takes parts from any pack that is no set itself, `mine`
  # first.
  defp add_to(sets, %{name: name, own: own}) do
    cond do
      name in own -> name
      name != Packs.cyfr() -> nil
      not is_map_key(sets, Packs.mine()) -> Packs.mine()
      true -> @scroll
    end
  end

  defp offer(set, slot, ref, path, drawing, body) do
    {:ok, pack, name} = Packs.split_name(ref)

    %{
      ref: ref,
      title: title(name),
      picture: picture(set, slot, drawing, body),
      tones: Enum.filter(@tones, &(&1 in drawing.names)),
      file: if(pack in set.own, do: Enum.join(path, "/"))
    }
  end

  defp title(name) do
    {first, rest} = name |> String.replace(~r/[-_]+/, " ") |> String.split_at(1)
    String.upcase(first) <> rest
  end

  # A look as a crew file would say it, whole.
  defp said(look) do
    parts =
      for {slot, %{ref: ref} = part} <- look.parts,
          {key, value} <- [
            {slot, ref},
            {slot <> ".main", part.main},
            {slot <> ".accent", part.accent}
          ],
          value != nil,
          into: %{},
          do: {key, value}

    Map.merge(parts, %{"set" => look.set.name, "palette" => look.palette})
  end

  # ---------------------------------------------------------------------------
  # The sets
  # ---------------------------------------------------------------------------

  # The athanor's sets by name, read under the actor: each pack's record
  # and its parts' paths. A record that cannot be read makes no set, and
  # its parts are offered nowhere.
  defp sets(ctx) do
    actor = Context.actor(ctx)
    _seeded = Aqua.Files.Seed.ensure(ctx)

    with {:ok, packs} <- packs(actor) do
      held = for pack <- packs, %{} = folder <- [folder(actor, pack)], do: folder
      {sets, added} = Enum.split_with(held, &(&1.record != nil))
      sets = Map.new(sets, &{&1.name, &1})

      case sets[Packs.cyfr()] do
        nil ->
          if sets == %{}, do: {:error, :not_found}, else: {:ok, sets}

        shipped ->
          {:ok, Map.put(sets, Packs.cyfr(), Enum.reduce(added, shipped, &added/2))}
      end
    end
  end

  defp added(folder, set) do
    parts =
      Map.merge(set.parts, folder.parts, fn _slot, ours, theirs -> Map.merge(ours, theirs) end)

    %{set | parts: parts, own: folder.own ++ set.own}
  end

  defp packs(actor) do
    case Arca.list_typed(actor, AquaPath.scrolls_root()) do
      {:ok, entries} ->
        {:ok, Enum.sort(for {name, :dir} <- entries, AquaPath.valid_name?(name), do: name)}

      {:error, _} = error ->
        error
    end
  end

  defp folder(actor, pack) do
    dir = AquaPath.scroll_dir(pack, @scroll)

    with {:ok, [_ | _] = leaves} <- Arca.list_recursive(actor, dir),
         {:ok, record} <- record(actor, dir, leaves) do
      parts =
        for(
          leaf <- leaves,
          [slot, file] <- [Enum.drop(leaf, length(dir))],
          Set.slot_name?(slot),
          name = part_name(file),
          do: {slot, Packs.full_name(pack, name), leaf}
        )
        |> Enum.sort()
        |> Enum.take(@max_parts)
        |> Enum.group_by(&elem(&1, 0), fn {_slot, ref, leaf} -> {ref, leaf} end)
        |> Map.new(fn {slot, named} -> {slot, Map.new(named)} end)

      %{
        name: pack,
        record: record,
        parts: parts,
        own: if(own?(actor, pack), do: [pack], else: [])
      }
    else
      _none -> nil
    end
  end

  defp record(actor, dir, leaves) do
    if (dir ++ [@record]) in leaves do
      with {:ok, bytes} <- Arca.get(actor, dir ++ [@record]), do: Set.read(bytes)
    else
      {:ok, nil}
    end
  end

  defp own?(actor, pack) do
    with {:ok, raw} <- Arca.get(actor, AquaPath.pack_dir(pack) ++ [AquaPath.record_name()]),
         {:ok, %{origin: origin}} <- Packs.decode_record(raw) do
      origin == "own"
    else
      _unread -> false
    end
  end

  # The drawings of `refs`, each file read once. One that is gone, or that
  # no part may be, is nil and drawn nowhere.
  defp read(ctx, sets, refs) do
    actor = Context.actor(ctx)

    Map.new(Enum.uniq(refs), fn {set, slot, ref} = key ->
      with path when is_list(path) <- sets[set].parts[slot][ref],
           {:ok, bytes} <- Arca.get(actor, path),
           {:ok, drawing} <- Drawing.read(bytes) do
        {key, drawing}
      else
        _none -> {key, nil}
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Choosing
  # ---------------------------------------------------------------------------

  # What a member wears of a set that is here: its own choices, or what
  # its name picks.
  defp look(sets, avatar, name) do
    avatar = avatar || %{}
    chosen? = avatar != %{}
    set = sets[avatar["set"] || Packs.cyfr()] || sets[Packs.cyfr()] || hd(Map.values(sets))

    parts =
      for %{slot: slot, always: always} <- set.record.slots, into: %{} do
        held = Map.get(set.parts, slot, %{})

        cond do
          chosen? and is_map_key(held, avatar[slot]) ->
            {slot, part(avatar[slot], avatar[slot <> ".main"], avatar[slot <> ".accent"])}

          chosen? and not always ->
            {slot, nil}

          true ->
            {slot, slot |> picked(set, name, always) |> then(&(&1 && part(&1, nil, nil)))}
        end
      end

    %{
      set: set,
      parts: Map.reject(parts, &(elem(&1, 1) == nil)),
      palette: palette(set, avatar, name)
    }
  end

  defp part(ref, main, accent), do: %{ref: ref, main: main, accent: accent}

  # The set's own parts alone, never one a person added: a file added must
  # change no face it was not chosen for.
  defp picked(slot, set, name, always) do
    own =
      for {ref, _path} <- Map.get(set.parts, slot, %{}),
          String.starts_with?(ref, set.name <> ":"),
          do: ref

    highest(if(always, do: own, else: [nil | own]), {name, slot})
  end

  defp palette(set, avatar, name) do
    names = Enum.map(set.record.palette.choices, & &1.name)
    said = avatar["palette"]

    cond do
      said in names -> said
      is_binary(said) and Colour.parse(said) != :error -> said
      avatar == %{} -> highest(names, {name, "palette"})
      true -> hd(names)
    end
  end

  defp highest([], _by), do: nil
  defp highest(choices, by), do: Enum.max_by(choices, &:erlang.phash2({by, &1}))

  defp refs(look), do: for({slot, %{ref: ref}} <- look.parts, do: {look.set.name, slot, ref})

  # ---------------------------------------------------------------------------
  # Drawing
  # ---------------------------------------------------------------------------

  # The one place a character is put together: what stands behind it, then
  # each slot in the set's order.
  defp draw(look, drawings, on, size) do
    %{set: %{name: name, record: record}} = look
    named = named(record, look.palette, on)

    layers =
      for slot <- record.slots,
          part = look.parts[slot.slot],
          %{} = drawing <- [drawings[{name, slot.slot, part.ref}]],
          do: {slot, drawing, part}

    drawn =
      for behind <- [true, false], {slot, drawing, part} <- layers do
        drawing
        |> Drawing.write(%{size: size, behind: behind}, colours(named, drawing, part))
        |> placed(drawing.place, slot.box)
      end

    image({0, 0, record.canvas, record.canvas}, size, drawn)
  end

  # One part in its own colours, for the picture it is chosen by: alone, or
  # on the character where the part says little without it.
  defp picture(%{record: record}, slot, drawing, {_character, body} = under) do
    named = named(record, hd(record.palette.choices).name, nil)
    slot_at = slot.at
    layers = if slot.dressed and body, do: [under, {slot, drawing}], else: [{slot, drawing}]

    drawn =
      for behind <- [true, false], {slot, drawing} <- layers do
        drawing
        |> Drawing.write(
          %{size: slot_at, behind: behind},
          colours(named, drawing, part(nil, nil, nil))
        )
        |> placed(drawing.place, slot.box)
      end

    image(slot.view, 64, drawn)
  end

  # The colours every part of an avatar shares: the character's and the
  # light's.
  defp named(record, palette, on) do
    glow = record.glow[on] || record.glow["default"]

    record.palette
    |> palette_colours(palette)
    |> Map.merge(%{"glow" => glow, "glow-core" => Colour.lighter(glow, 0.35)})
  end

  defp palette_colours(%{choices: [first | _] = choices, main: main}, chosen) do
    case Enum.find(choices, &(&1.name == chosen)) do
      %{colours: colours} ->
        colours

      nil ->
        {:ok, chosen} = Colour.parse(chosen)
        Map.new(first.colours, fn {n, c} -> {n, Colour.tone(c, first.colours[main], chosen)} end)
    end
  end

  # A part's `main` and `accent` tones stand around the colour chosen for
  # them, and are the drawing's own while none is.
  defp colours(named, drawing, part) do
    fn
      "main", given ->
        if part.main, do: Colour.tone(given, drawing.main, part.main), else: given

      "accent", given ->
        if part.accent, do: Colour.tone(given, drawing.accent, part.accent), else: given

      name, given ->
        Map.get(named, name, given)
    end
  end

  # A drawing not made for the canvas, fitted into its slot's box and
  # centred there.
  defp placed(shapes, :canvas, _box), do: shapes

  defp placed(shapes, {x, y, width, height}, {left, top, wide, high}) do
    scale = min(wide / width, high / height)
    x = left + (wide - width * scale) / 2 - x * scale
    y = top + (high - height * scale) / 2 - y * scale

    [
      "<g transform=\"matrix(",
      number(scale),
      " 0 0 ",
      number(scale),
      " ",
      number(x),
      " ",
      number(y),
      ")\">",
      shapes,
      "</g>"
    ]
  end

  defp number(value), do: :erlang.float_to_binary(value / 1, decimals: 4)

  defp image({x, y, width, height}, size, drawn) do
    box = Enum.map_intersperse([x, y, width, height], " ", &number/1)

    svg = [
      "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"#{size}\" height=\"#{size}\" viewBox=\"",
      box,
      "\">",
      drawn,
      "</svg>"
    ]

    "data:image/svg+xml;base64," <> Base.encode64(IO.iodata_to_binary(svg))
  end
end
