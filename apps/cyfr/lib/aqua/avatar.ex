# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Avatar do
  @moduledoc """
  The crew's avatars: a character and what it wears, put together from the
  parts of a set.

  ## A set is a scroll's folder

  The parts stand beside a scroll in a pack's `skills/avatars/`
  (`Aqua.Files.Packs`, which says what a pack and a scroll are): the scroll
  says how a part is drawn, `set.json` how the parts fit
  (`Aqua.Avatar.Set`), and each part is one drawing at
  `<slot>/<name>.svg` (`Aqua.Avatar.Drawing`). The character is a part
  too, so nothing here knows which animal it is. CYFR's own set ships in
  the pack `cyfr` and follows the release with it. A pack whose folder has
  a `set.json` holds a set of its own, named by the pack, a pack brought
  in among them; one without adds its parts to `cyfr`'s, at most
  100 of them in all, the person's own pack's first. A part is named
  `<pack>:<name>`.

  Being files of a pack, they cost what a scroll's files do: a program
  that loads packs carries the drawings in its copy, a part added is a
  new copy at its next session, and the scroll is one line of Aqua's list
  of scrolls. The pack's switch, which is about what programs and Aqua
  read as scrolls, hides no part and refuses none.

  ## A crew member's avatar

  The `avatar` of its file (`Aqua.Files.Agent`), a flat map of text:

      avatar:
        set: "cyfr"                 # the set, `cyfr` when absent
        palette: "#a7a6a3"          # one of the set's, or a colour
        arcane: "#55d5ef"           # the light of everything lit
        head: "mine:otter"          # a slot's part
        hat: "mine:crown"
        hat.main: "#a83232"         # that part's own colours
        hat.accent: "#f2eee7"

  The light is one for the whole face, whatever part is lit, and until it is
  chosen it is the colour of the program or key the member runs on; a part's
  own colours never change it. A slot it does not name is empty. A part that is gone is not drawn, and
  a slot that is never empty falls back to the one below. A member with no
  avatar wears what its name picks from the set's own parts, the same each
  time: each part is scored with the name and the highest wins, so a part
  added to a release changes the few faces it wins and no other.

  ## What a part may do, and cost

  Nothing. `admit/2` refuses, as any write into the pack is made, a part
  that holds more than shapes in plain colours. A drawing is read by that
  same rule each time it is drawn, since a pack brought in is kept as its
  author made it, and what is drawn is text written anew from what was
  read. It reaches a page as the address of an image alone
  (`data:image/svg+xml`), in which a browser runs no script and fetches
  nothing.

  A file past its bound is known by its size and never read. One call reads
  each file it needs once, however many members wear it and at however many
  sizes, and looks into no pack but CYFR's and those the members' avatars
  name. A face is at most 18 KB, of files read and of text written: one
  whose parts come to more is drawn as its name's own, never cut short.
  Measured on a desktop's processor: forty members in the largest parts a
  person may add, no two alike, take about 110 ms and 0.9 MB of a page, and
  the picker over CYFR's set with 100 parts added about 200 ms.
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
  @max_parts 60
  @max_added 100
  @max_choices 48
  # A name a crew file may hold, its pack's and its part's together.
  @max_ref 255
  @max_face 18 * 1024
  # A person's own scroll of parts, as the first part they add makes it.
  @manifest """
  ---
  name: "avatars"
  description: "My avatar parts"
  ---

  The avatar parts I added.
  """

  @tones ~w(main accent)

  @type avatar :: %{String.t() => String.t()}

  @typedoc """
  One part offered: its name, title and picture, the tones a person may
  change each with the colour it is drawn in, and its file when the person
  may remove it.
  """
  @type offer :: %{
          ref: String.t(),
          title: String.t(),
          picture: String.t(),
          tones: [{String.t(), Colour.t()}],
          file: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # A part of the person's own
  # ---------------------------------------------------------------------------

  @doc """
  Adds the drawing a person chose, `bytes` of the file named `filename`, to
  `slot` of the set shown, `set`: into that set's own pack where it is the
  person's, and for CYFR's into the person's pack `mine`. One edit of the
  pack, which makes the scroll with it where there is none, so a refusal
  leaves nothing. The part is named by the file's letters and digits, and
  numbered while that name is taken in the pack as it is then. Answers the
  part's name, or a refusal in one sentence.
  """
  @spec add(Context.t(), String.t(), String.t(), String.t(), binary()) ::
          {:ok, String.t()} | {:error, term()}
  def add(%Context{} = ctx, set, slot, filename, bytes) do
    with {:ok, sets} <- sets(ctx),
         %{record: record} = shown <- sets[set] || {:error, :not_found},
         true <- Enum.any?(record.slots, &(&1.slot == slot)) || {:error, :not_found},
         pack when is_binary(pack) <- add_to(sets, shown) || {:error, :not_found},
         {:ok, _drawing} <- drawn(bytes, filename),
         {:ok, [_slot, file]} <-
           Packs.add_beside(ctx, pack, @scroll, @manifest, bytes, fn held ->
             # The set the part is for, as the pack stands under the edit.
             if [@record] in held == (pack == set),
               do: {:ok, [slot, free_name(filename, slot, held) <> @part]},
               else: refuse("Open the avatar again: its parts changed.")
           end) do
      {:ok, Packs.full_name(pack, part_name(file))}
    end
  end

  defp drawn(bytes, filename) do
    with {:error, sentence} <- Drawing.read(bytes, shown_name(filename)), do: refuse(sentence)
  end

  # A file by the name the person knows it by, short enough for a sentence.
  defp shown_name(filename) do
    name = Path.basename(filename)
    if String.length(name) > 40, do: String.slice(name, 0, 39) <> "…", else: name
  end

  defp free_name(filename, slot, held) do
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

    [name]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{name}-#{&1}"))
    |> Enum.find(&([slot, &1 <> @part] not in held))
  end

  # The one pack a person's own part goes to for a set: the set's, where it
  # is theirs, and `mine` for CYFR's, unless `mine` holds a set itself. None
  # for a set that was brought in, which is kept as it came.
  defp add_to(sets, %{name: name, own: own}) do
    cond do
      name in own -> name
      name == Packs.cyfr() and not is_map_key(sets, Packs.mine()) -> Packs.mine()
      true -> nil
    end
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
        do: refuse("Remove one of your avatar parts first: a pack holds #{@max_parts}."),
        else: :ok
    end
  end

  defp part?({[skills, @scroll, _slot, file], _bytes}),
    do: skills == AquaPath.skills_dirname() and String.ends_with?(file, @part)

  defp part?(_other), do: false

  defp refusal({[], _bytes}),
    do: refuse("Name the file something else: skills/avatars is a folder.")

  defp refusal({[@record], bytes}) do
    case Set.read(bytes) do
      {:ok, _record} -> nil
      {:error, sentence} -> refuse(sentence)
    end
  end

  defp refusal({[slot, file], bytes}) do
    if Set.slot_name?(slot) and part_name(file) != nil do
      case Drawing.read(bytes, file) do
        {:ok, _drawing} -> nil
        {:error, sentence} -> refuse(sentence)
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
          "Put #{List.last(rel)} in a slot's folder as an SVG: skills/avatars/<slot>/<name>.svg."
        )
  end

  defp part_name(file) do
    name = Path.rootname(file, @part)
    if name != file and AquaPath.valid_name?(name) and byte_size(name) <= 64, do: name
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
      case is_binary(key) and is_binary(value) and byte_size(value) <= @max_ref and
             choice(String.split(key, "."), value) do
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

  defp choice(["arcane"], value), do: Colour.parse(value)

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
  The avatars of the crew members `names` at `size` pixels, by name, each
  the address of an image; at a list of sizes, such a map by size, from
  the same reading. A member whose file is gone wears what its name picks.
  The soul is no crew member and has none. None when the store cannot be
  read.
  """
  @spec faces(Context.t(), pos_integer(), [String.t()]) :: %{String.t() => String.t()}
  @spec faces(Context.t(), [pos_integer()], [String.t()]) ::
          %{pos_integer() => %{String.t() => String.t()}}
  def faces(ctx, size, names) when is_integer(size), do: faces(ctx, [size], names)[size]

  def faces(%Context{} = ctx, sizes, names) when is_list(sizes) do
    names = names |> Enum.uniq() |> Enum.reject(&AquaPath.soul?/1)

    _seeded = Aqua.Files.Seed.ensure(ctx)
    members = for name <- names, do: {name, member(ctx, name)}

    with [_ | _] <- members,
         {:ok, sets} <- sets(ctx, named_packs(members)) do
      worn =
        for {name, member} <- members,
            do: {name, look(sets, member[:avatar], name), runs_on(member)}

      held = read(ctx, sets, for({_name, look, _on} <- worn, do: look))
      drawn = for {name, look, on} <- worn, do: {name, on, drawn_at(sizes, look, held, on)}

      # A face past the bound is its name's own, whose parts are read then.
      over = for {name, on, nil} <- drawn, do: {name, look(sets, nil, name), on}
      held = read(ctx, sets, for({_name, look, _on} <- over, do: look))

      plain =
        for {name, look, on} <- over, do: {name, on, drawn_at(sizes, look, held, on)}

      for size <- sizes, into: %{} do
        {size, for({name, _on, %{^size => face}} <- drawn ++ plain, into: %{}, do: {name, face})}
      end
    else
      _none -> Map.new(sizes, &{&1, %{}})
    end
  end

  # The packs a face of `members` may be drawn from: CYFR's, and those their
  # avatars name.
  defp named_packs(members) do
    named =
      for {_name, %{avatar: %{} = avatar}} <- members,
          {key, value} <- avatar,
          pack <- if(key == "set", do: [value], else: pack_of(value)),
          do: pack

    Enum.uniq([Packs.cyfr() | named])
  end

  defp pack_of(value) do
    case Packs.split_name(value) do
      {:ok, pack, _part} -> [pack]
      _no_part -> []
    end
  end

  # A look at each size, or nil when one is past what a face may be.
  defp drawn_at(sizes, look, held, on) do
    faces = for size <- sizes, face = draw(look, held, on, size), into: %{}, do: {size, face}
    if map_size(faces) == length(sizes), do: faces
  end

  defp member(ctx, name) do
    with true <- AquaPath.valid_name?(name),
         {:ok, bytes} <- Arca.get(Context.actor(ctx), AquaPath.agent_file(name)),
         {:ok, member} <- AquaAgent.parse(name, bytes) do
      member
    else
      _gone -> %{}
    end
  end

  # What a member runs on, as a set's `arcane` names it.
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
  it stands, every choice said (`worn`; the light only when it is chosen, and
  as it shows in `arcane`), the one its name picks when it has
  none, and the pack a part of the person's own is added to, nil for a set
  that takes none (`add/5`). `picture` is nil while what is worn comes to
  more than a face may be. `brain` is the member's `program` or
  `brain_ref`, whose light it wears.
  """
  @spec wardrobe(Context.t(), String.t(), avatar() | nil, map()) ::
          {:ok, map()} | {:error, term()}
  def wardrobe(%Context{} = ctx, name, avatar, brain) do
    with {:ok, sets} <- sets(ctx) do
      look = look(sets, avatar, name)
      set = look.set
      on = runs_on(brain)
      # Every part of the set, each as a look of its own.
      parts =
        for {slot, ref, _path} <- set.parts, do: %{look | parts: %{slot => part(ref, nil, nil)}}

      held = read(ctx, sets, parts)

      [%{slot: first} = character | _] = set.record.slots
      body = {character, held.drawings[{set.name, first, picked(first, set, name, true)}]}

      slots =
        for slot <- set.record.slots do
          offers =
            for {ref, path} <- Enum.sort(held(set, slot.slot)),
                %{} = drawing <- [held.drawings[{set.name, slot.slot, ref}]],
                do: offer(set, slot, ref, path, drawing, body, arcane(look, on))

          Map.merge(slot, %{offers: offers})
        end

      {:ok,
       %{
         sets: Enum.sort(Map.keys(sets)),
         set: set.name,
         slots: slots,
         palette: set.record.palette,
         swatches: set.record.swatches,
         arcane: Map.put(set.record.arcane, :shown, arcane(look, on)),
         worn: said(look),
         picture: draw(look, held, on, 128),
         add_to: add_to(sets, set)
       }}
    end
  end

  defp offer(set, slot, ref, path, drawing, body, arcane) do
    {:ok, pack, name} = Packs.split_name(ref)

    %{
      ref: ref,
      title: title(name),
      picture: picture(set, slot, drawing, body, arcane),
      tones:
        for {tone, drawn} <- drawing.tones, tone in @tones do
          {tone, if(tone == "main", do: drawing.main, else: drawing.accent) || drawn}
        end,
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

    parts = if look.arcane, do: Map.put(parts, "arcane", look.arcane), else: parts
    Map.merge(parts, %{"set" => look.set.name, "palette" => look.palette})
  end

  # ---------------------------------------------------------------------------
  # The sets
  # ---------------------------------------------------------------------------

  defp sets(ctx) do
    _seeded = Aqua.Files.Seed.ensure(ctx)
    sets(ctx, :all)
  end

  # The athanor's sets by name, of `packs` alone where they are given, read
  # under the actor: each pack's record and its parts' paths. A record that
  # cannot be read makes no set, and its parts are offered nowhere.
  defp sets(ctx, packs) do
    with {:ok, folders} <- Packs.beside_scrolls(ctx, @scroll, packs) do
      held = for folder <- folders, %{} = parts <- [folder(ctx, folder)], do: parts
      {sets, added} = Enum.split_with(held, &(&1.record != nil))
      sets = Map.new(sets, &{&1.name, &1})

      case sets[Packs.cyfr()] do
        nil -> if sets == %{}, do: {:error, :not_found}, else: {:ok, sets}
        shipped -> {:ok, Map.put(sets, Packs.cyfr(), with_added(shipped, added))}
      end
    end
  end

  # CYFR's set with the parts of the packs that hold none of their own, in
  # the packs' order, up to the bound.
  defp with_added(shipped, folders) do
    parts = folders |> Enum.flat_map(& &1.parts) |> Enum.take(@max_added)
    %{shipped | parts: shipped.parts ++ parts, own: Enum.flat_map([shipped | folders], & &1.own)}
  end

  # A pack's folder as a set or an addition to one: its record, nil when it
  # has none, and its parts, `{slot, name, path}`.
  defp folder(ctx, %{pack: pack, origin: origin, files: files}) do
    dir = AquaPath.scroll_dir(pack, @scroll)

    with {:ok, record} <- record(ctx, dir, files) do
      parts =
        for [slot, file] <- files,
            Set.slot_name?(slot),
            name = part_name(file),
            ref = Packs.full_name(pack, name),
            byte_size(ref) <= @max_ref,
            do: {slot, ref, dir ++ [slot, file]}

      %{
        name: pack,
        record: record,
        parts: Enum.take(parts, @max_parts),
        own: if(origin == "own", do: [pack], else: [])
      }
    else
      _unread -> nil
    end
  end

  defp record(ctx, dir, files) do
    if [@record] in files do
      path = dir ++ [@record]

      with size when is_integer(size) <- size(ctx, path, Set.max_bytes()),
           {:ok, bytes} <- Arca.get(Context.actor(ctx), path),
           do: Set.read(bytes)
    else
      {:ok, nil}
    end
  end

  # A file's bytes when they are at most `most`, asked of the store before a
  # byte of it is read; nil for a longer one, and for none.
  defp size(ctx, path, most) do
    case Arca.usage(Context.actor(ctx), path) do
      {:ok, %{files: 1, bytes: bytes}} when bytes <= most -> bytes
      _past_or_gone -> nil
    end
  end

  defp held(set, slot), do: for({^slot, ref, path} <- set.parts, into: %{}, do: {ref, path})

  # The drawings `looks` wear, by part, and the size of each file; each file
  # is read once, its size asked first. A drawing is nil when its file is
  # gone or past its bound, or is one no part may be, and drawn nowhere;
  # nothing is read for a look that does not fit.
  defp read(ctx, sets, looks) do
    sizes =
      for {set, slot, ref} = key <- looks |> Enum.flat_map(&refs/1) |> Enum.uniq(), into: %{} do
        path = held(sets[set], slot)[ref]
        {key, path && {path, size(ctx, path, Drawing.max_bytes())}}
      end

    keys = for look <- looks, fits?(look, sizes), key <- refs(look), uniq: true, do: key
    %{sizes: sizes, drawings: Map.new(keys, &{&1, drawing(ctx, sizes[&1])})}
  end

  # Whether the files a look wears together are within what a face may be.
  defp fits?(look, sizes) do
    look
    |> refs()
    |> Enum.sum_by(fn key ->
      case sizes[key] do
        {_path, size} when is_integer(size) -> size
        _none -> 0
      end
    end) <= @max_face
  end

  defp drawing(ctx, {path, size}) when is_integer(size) do
    with {:ok, bytes} <- Arca.get(Context.actor(ctx), path),
         {:ok, drawing} <- Drawing.read(bytes) do
      drawing
    else
      _none -> nil
    end
  end

  defp drawing(_ctx, _none), do: nil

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
        held = held(set, slot)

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
      palette: palette(set, avatar, name),
      arcane: avatar["arcane"]
    }
  end

  defp part(ref, main, accent), do: %{ref: ref, main: main, accent: accent}

  # The set's own parts alone, never one a person added: a file added must
  # change no face it was not chosen for.
  defp picked(slot, set, name, always) do
    own =
      for {^slot, ref, _path} <- set.parts, String.starts_with?(ref, set.name <> ":"), do: ref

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
  # each slot in the set's order. Nil for one past what a face may be.
  defp draw(look, %{sizes: sizes, drawings: drawings}, on, size) do
    %{set: %{name: name, record: record}} = look
    named = named(record, look.palette, arcane(look, on))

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

    if fits?(look, sizes) and IO.iodata_length(drawn) <= @max_face,
      do: image({0, 0, record.canvas, record.canvas}, size, drawn)
  end

  # One part in its own colours, for the picture it is chosen by: alone, or
  # on the character where the part says little without it.
  defp picture(%{record: record}, slot, drawing, {_character, body} = under, arcane) do
    named = named(record, hd(record.palette.choices).name, arcane)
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

  # The one light of a face: the colour chosen, or that of what the member
  # runs on.
  defp arcane(%{arcane: nil, set: %{record: %{arcane: %{by: by}}}}, on),
    do: by[on] || by["default"]

  defp arcane(%{arcane: chosen}, _on), do: chosen

  # The colours every part of an avatar shares: the character's and the
  # light's.
  defp named(record, palette, arcane) do
    record.palette
    |> palette_colours(palette)
    |> Map.merge(%{"glow" => arcane, "glow-core" => Colour.lighter(arcane, 0.35)})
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
