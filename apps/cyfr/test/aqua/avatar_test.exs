# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# Tells the test each file read from the store and how much of it, each file
# measured, and each folder listed.
defmodule Aqua.AvatarTest.ReadsSeen do
  @moduledoc false
  use Arca.Storage.TestDouble

  def get(actor, path) do
    with {:ok, bytes} <- Arca.Adapters.Local.get(actor, path) do
      send(self(), {:seen, :read, path, byte_size(bytes)})
      {:ok, bytes}
    end
  end

  def usage(actor, path) do
    send(self(), {:seen, :measured, path, 0})
    Arca.Adapters.Local.usage(actor, path)
  end

  def list_recursive(actor, path) do
    send(self(), {:seen, :listed, path, 0})
    Arca.Adapters.Local.list_recursive(actor, path)
  end
end

# Runs what the test left with it once, as the record of the pack `mine` is
# read: another writer's edit between a read of the packs and the next.
defmodule Aqua.AvatarTest.Meanwhile do
  @moduledoc false
  use Arca.Storage.TestDouble

  def get(actor, path) do
    if "mine" in path and List.last(path) == ".cyfr-pack.json",
      do: (Process.delete(__MODULE__) || fn -> :ok end).()

    Arca.Adapters.Local.get(actor, path)
  end
end

defmodule Aqua.AvatarTest do
  @moduledoc """
  The crew's avatars at the domain's boundary: a set as files of a pack,
  the one door a part comes in by, what a member wears, what it costs, and
  whose parts are offered to whom (`Aqua.Avatar`). The examples wear the
  tests' own set (`Cyfr.Test.AvatarSet`); the shipped one is held to its
  own record and offered whole, and no drawing of it is named here.
  """

  use ExUnit.Case, async: false

  alias Aqua.Avatar
  alias Aqua.Avatar.Drawing
  alias Aqua.Files.Agent, as: AquaAgent
  alias Aqua.Files.PackArchive
  alias Aqua.Files.Packs
  alias Cyfr.Test.AvatarSet

  @shipped Path.expand("../../../../seed/aqua/scrolls/cyfr/skills/avatars", __DIR__)

  @square ~s(<svg viewBox="0 0 10 10"><rect x="0" y="0" width="10" height="10" fill="var\(--main, #336699\)"/></svg>)
  @scroll "---\nname: avatars\ndescription: My avatar parts\n---\n\nMine.\n"
  @script ~s(<svg viewBox="0 0 9 9"><script>alert\(1\)</script></svg>)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    base = Path.join(System.tmp_dir!(), "avatar_test_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    AvatarSet.lay!()
    on_exit(fn -> File.rm_rf!(base) end)

    {ctx, other} = Sanctum.TestContext.two_contexts()
    # Each athanor's Aqua as its first read seeds it.
    for held <- [ctx, other], do: assert({:ok, [_ | _]} = Packs.list(held))

    {:ok, ctx: ctx, other: other, actor: Sanctum.Context.actor(ctx)}
  end

  defp aqua(ctx, action, args),
    do: Cyfr.Test.AquaTool.call(ctx, Map.put(args, "action", action))

  # A member as a person makes one, its face then set as the picker does.
  defp member!(ctx, name, avatar, brain \\ %{}) do
    assert {:ok, _made} = aqua(ctx, "create", Map.merge(%{"name" => name}, brain))
    if avatar, do: wear!(ctx, name, avatar)
  end

  defp wear!(ctx, name, avatar),
    do: assert({:ok, _} = aqua(ctx, "update", %{"name" => name, "avatar" => avatar}))

  # A part of the person's own, by the calls Aqua makes.
  defp own!(ctx, slot, name, svg \\ @square, pack \\ "mine") do
    if match?({:error, _}, Packs.skill(ctx, pack <> ":avatars")), do: scroll!(ctx, pack)
    assert {:ok, _} = file(ctx, "#{slot}/#{name}.svg", svg, pack)
  end

  defp scroll!(ctx, pack) do
    args = %{"name" => pack <> ":avatars", "description" => "Parts", "content" => "Parts."}
    assert {:ok, _} = aqua(ctx, "skill_create", args)
  end

  defp file(ctx, path, content, pack \\ "mine") do
    aqua(ctx, "skill_file", %{
      "name" => pack <> ":avatars",
      "path" => "skills/avatars/" <> path,
      "content" => content
    })
  end

  # Parts put into a pack at once, by the rule a write of them meets.
  defp parts!(ctx, pack, parts) do
    if match?({:error, _}, Packs.skill(ctx, pack <> ":avatars")), do: scroll!(ctx, pack)
    actor = Sanctum.Context.actor(ctx)
    unit = Aqua.Files.Path.pack_dir(pack)

    Arca.Overlay.edit_unit(actor, unit, fn current ->
      added =
        for {slot, name, svg} <- parts, do: {["skills", "avatars", slot, name <> ".svg"], svg}

      Packs.admit_edit(actor, unit, current, current ++ added)
    end)
  end

  defp bring!(ctx, name, files) do
    files = [{"SKILL.md", @scroll} | files]

    archive =
      PackArchive.tar_gz([
        {"#{name}/.claude-plugin/plugin.json", ~s({"name": "#{name}"}), false}
        | for({path, bytes} <- files, do: {"#{name}/skills/avatars/#{path}", bytes, false})
      ])

    {:ok, sheet} = Packs.sheet(ctx, archive, name <> ".tar.gz")
    agreed = %{"name" => sheet.name, "folder" => sheet.folder, "agreed" => sheet.agreed}
    assert {:ok, _} = Packs.bring_in(ctx, archive, name <> ".tar.gz", agreed)
  end

  # The next release's set as the boot after an update brings it: `change`
  # made to the seed's folder of parts, then the packs settled against it.
  defp release!(ctx, change) do
    seed = Application.fetch_env!(:arca, :seed_path)
    change.(Path.join(seed, "aqua/scrolls/cyfr/skills/avatars"))
    assert :ok = Packs.settle(ctx)
  end

  defp svg("data:image/svg+xml;base64," <> encoded), do: Base.decode64!(encoded)

  defp face(ctx, name, size \\ 128),
    do: ctx |> Avatar.faces(size, [name]) |> Map.fetch!(name) |> svg()

  defp wardrobe(ctx, avatar \\ nil) do
    assert {:ok, wardrobe} = Avatar.wardrobe(ctx, "web", avatar)
    wardrobe
  end

  defp offers(ctx, slot, avatar \\ nil),
    do: Enum.find(wardrobe(ctx, avatar).slots, &(&1.slot == slot)).offers

  defp refs(ctx, slot), do: Enum.map(offers(ctx, slot), & &1.ref)

  defp counting!,
    do: Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, __MODULE__.ReadsSeen)

  # What the store was asked since the last look: `{asked, path, bytes}`.
  defp drain(seen \\ []) do
    receive do
      {:seen, asked, path, bytes} -> drain([{asked, path, bytes} | seen])
    after
      0 -> seen
    end
  end

  defp read(seen), do: for({:read, path, _bytes} <- seen, do: List.last(path))
  defp bytes(seen), do: seen |> Enum.map(&elem(&1, 2)) |> Enum.sum()

  # What a call costs, in what no machine changes: every part asked of the
  # store once and read once, and each file read parsed once. Answers what
  # `fun` does and the parts read.
  defp once!(fun) do
    counting!()
    parser = {Drawing, :read, 2}
    :erlang.trace_pattern(parser, true, [:call_count])
    answer = fun.()
    {:call_count, parses} = :erlang.trace_info(parser, :call_count)
    :erlang.trace_pattern(parser, false, [:call_count])

    seen = for {_asked, path, _bytes} = one <- drain(), part?(path), do: one
    parts = read(seen)
    assert Enum.uniq(seen) == seen
    assert Enum.sort(for({:measured, path, _} <- seen, do: List.last(path))) == Enum.sort(parts)
    assert parses == length(parts)
    {answer, parts, bytes(seen)}
  end

  defp part?(path), do: String.ends_with?(List.last(path), ".svg")

  # The largest drawing a person may add: `n` tells it from another.
  defp largest(n, bytes \\ Drawing.max_bytes()) do
    open = ~s(<svg viewBox="0 0 10 10"><title>#{n}</title><path d="M0 0L)
    close = ~s("/></svg>)
    open <> String.duplicate("9 9 ", div(bytes - byte_size(open <> close), 4)) <> close
  end

  test "the set that ships is whole by its own record: every slot's folder, every part drawn, every colour its own, every face within its bound",
       %{} do
    assert {:ok, record} = Avatar.Set.read(File.read!(Path.join(@shipped, "set.json")))
    slots = Enum.map(record.slots, & &1.slot)
    folders = for f <- File.ls!(@shipped), File.dir?(Path.join(@shipped, f)), do: f
    assert Enum.sort(folders) == Enum.sort(slots)

    known = Map.keys(hd(record.palette.choices).colours) ++ ~w(main accent glow glow-core)
    for choice <- record.palette.choices, do: assert(Map.keys(choice.colours) -- known == [])

    largest =
      for %{slot: slot, always: always} <- record.slots do
        files = Path.wildcard(Path.join([@shipped, slot, "*"]))
        if always, do: assert(files != [])

        for path <- files do
          assert Path.extname(path) == ".svg"
          assert Aqua.Files.Path.valid_name?(Path.basename(path, ".svg"))
          assert {:ok, drawing} = Drawing.read(File.read!(path)), path
          for {name, _} <- drawing.tones, do: assert(name in known, "#{path} names #{name}")
          File.stat!(path).size
        end
        |> Enum.max(fn -> 0 end)
      end

    # Whatever a name picks fits, with room left for a part of a person's own.
    assert Enum.sum(largest) + Drawing.max_bytes() <= 20 * 1024
  end

  test "the set that ships is offered whole, each part under a title of its own, and its largest parts fit a face together",
       %{ctx: ctx} do
    release!(ctx, fn folder ->
      File.rm_rf!(folder)
      File.cp_r!(@shipped, folder)
    end)

    slots = wardrobe(ctx).slots

    for %{slot: slot, offers: offers} <- slots do
      files =
        for f <- File.ls!(Path.join(@shipped, slot)), do: "cyfr:" <> Path.rootname(f, ".svg")

      assert Enum.map(offers, & &1.ref) == Enum.sort(files)
      titles = Enum.map(offers, & &1.title)
      assert Enum.uniq(titles) == titles
      for title <- titles, do: assert(title =~ ~r/\A[A-Z][a-z]*( [a-z]+)*\z/)
    end

    size = fn slot, "cyfr:" <> name ->
      File.stat!(Path.join([@shipped, slot, name <> ".svg"])).size
    end

    worn =
      Map.new(slots, fn %{slot: slot, offers: offers} ->
        {slot, offers |> Enum.map(& &1.ref) |> Enum.max_by(&size.(slot, &1))}
      end)

    assert wardrobe(ctx, worn).picture != nil
  end

  test "a release that drops, adds and redraws parts is what a CYFR already set up offers, and a member goes without a part that is gone",
       %{ctx: ctx} do
    hood = %{"hat" => "cyfr:hood", "hat.main" => "#010203"}
    worn = Map.merge(hood, %{"eyes" => "cyfr:shut", "side" => "cyfr:lamp", "palette" => "red"})
    member!(ctx, "web", worn)
    # A part of the person's own under a name the release will take.
    own!(ctx, "hat", "crown")
    member!(ctx, "tom", %{"hat" => "mine:crown", "eyes" => "cyfr:open", "palette" => "red"})
    tom = face(ctx, "tom")
    assert face(ctx, "web") =~ "#010203"

    release!(ctx, fn folder ->
      for gone <- ["hat/hood.svg", "eyes/shut.svg"], do: File.rm!(Path.join(folder, gone))
      File.write!(Path.join(folder, "hat/crown.svg"), String.replace(@square, "336699", "abcdef"))
      File.write!(Path.join(folder, "side/lamp.svg"), String.replace(@square, "336699", "fedcba"))
    end)

    # The bare slot stays bare, the one never empty has the part left, and
    # the rest is worn as it was, redrawn where the release redrew it.
    face = face(ctx, "web")
    refute face =~ "#010203"
    assert face =~ ~s(fill="#cc4444") and face =~ ~s(cx="35") and face =~ ~s(fill="#fedcba")

    assert wardrobe(ctx, worn).worn == %{
             "set" => "cyfr",
             "palette" => "red",
             "head" => "cyfr:cub",
             "eyes" => "cyfr:open",
             "side" => "cyfr:lamp"
           }

    # The file still says it, and is changed as any other.
    assert {:ok, _} = aqua(ctx, "update", %{"name" => "web", "title" => "Web"})
    assert {:ok, %{title: "Web", avatar: ^worn}} = AquaAgent.get(ctx, "web")

    # Two of one name are two parts, and the person's is the one worn.
    assert refs(ctx, "hat") == ["cyfr:cap", "cyfr:crown", "mine:crown"]
    assert face(ctx, "tom") == tom
    member!(ctx, "ann", %{"hat" => "cyfr:crown"})
    assert face(ctx, "ann") =~ "#abcdef"
  end

  test "a member with no avatar wears what its name picks, the same each time and unlike another's",
       %{ctx: ctx} do
    names = for n <- 1..12, do: "member#{n}"
    faces = Avatar.faces(ctx, 128, names)
    assert Avatar.faces(ctx, 128, Enum.reverse(names)) == faces
    assert faces |> Map.values() |> Enum.uniq() |> length() > 6

    # A part the person adds changes no face it was not chosen for.
    own!(ctx, "hat", "crown")
    own!(ctx, "head", "blob")
    assert Avatar.faces(ctx, 128, names) == faces
  end

  test "a member's avatar is kept with it, wears what it says and nothing else", %{ctx: ctx} do
    member!(ctx, "web", %{
      "palette" => "red",
      "eyes" => "cyfr:shut",
      "hat" => "cyfr:cap",
      "hat.main" => "#00AA11"
    })

    {:ok, bytes} = Arca.get(Sanctum.Context.actor(ctx), ~w(aqua crew web.md))
    assert bytes =~ ~s(  hat.main: "#00aa11"\n)

    face = face(ctx, "web")
    # The red coat, the cap in its new colour, and its trim as drawn.
    assert face =~ ~s(fill="#cc4444") and face =~ ~s(fill="#00aa11") and
             face =~ ~s(fill="#d0a040")

    refute face =~ "#804020" or face =~ "#402010"

    # The slots a character is never without are filled, and no other.
    assert wardrobe(ctx, %{"palette" => "red"}).worn |> Map.keys() |> Enum.sort() ==
             ~w(eyes head palette set)
  end

  test "a face with no light chosen has the set's first, whatever its member runs on", %{
    ctx: ctx
  } do
    worn = %{"side" => "cyfr:lamp", "eyes" => "cyfr:shut"}
    member!(ctx, "keyed", worn, %{"brain_ref" => "r:local.openrouter"})
    member!(ctx, "coder", worn, %{"program" => "claude-code"})
    member!(ctx, "bare", worn)

    assert face(ctx, "bare") =~ ~s(fill="#00cc99")
    assert face(ctx, "keyed") == face(ctx, "bare")
    assert face(ctx, "coder") == face(ctx, "bare")
  end

  test "one arcane colour lights the whole face, a marking and every lit part, and no part's own colour moves it",
       %{ctx: ctx} do
    lit = %{
      "mark" => "cyfr:wires",
      "hat" => "cyfr:cap",
      "side" => "cyfr:lamp",
      "eyes" => "mine:lens"
    }

    own!(
      ctx,
      "eyes",
      "lens",
      ~s|<svg viewBox="0 0 9 9"><path d="M1 1H8" fill="var(--glow, #ffffff)"/></svg>|
    )

    member!(ctx, "web", lit)
    lights = fn colour -> length(String.split(face(ctx, "web"), colour)) - 1 end
    # None chosen: the set's own, in all four.
    assert lights.("#00cc99") == 4
    assert wardrobe = wardrobe(ctx, lit)
    assert wardrobe.arcane.shown == "#00cc99"
    refute Map.has_key?(wardrobe.worn, "arcane")

    wear!(ctx, "web", Map.put(lit, "arcane", "#FFEE00"))
    assert lights.("#ffee00") == 4 and lights.("#00cc99") == 0

    # A part's Colour and Trim are its own, and leave the light where it was.
    tinted =
      Map.merge(lit, %{"arcane" => "#ffee00", "hat.main" => "#010203", "hat.accent" => "#040506"})

    wear!(ctx, "web", tinted)
    assert face(ctx, "web") =~ "#010203" and face(ctx, "web") =~ "#040506"
    assert lights.("#ffee00") == 4
    assert wardrobe(ctx, tinted).worn["arcane"] == "#ffee00"

    assert {:error, _} =
             aqua(ctx, "update", %{"name" => "web", "avatar" => %{"arcane" => "cyfr:wires"}})
  end

  test "each size is drawn as its shapes are marked, several from one reading, and a layer behind stands behind",
       %{ctx: ctx} do
    member!(ctx, "web", %{"hat" => "cyfr:cap", "eyes" => "cyfr:open"})
    member!(ctx, "hooded", %{"hat" => "cyfr:hood"})
    sizes = Avatar.faces(ctx, [48, 47, 32], ["web"])
    glow = ~s(stroke="#00cc99")
    assert svg(sizes[48]["web"]) =~ glow
    refute svg(sizes[47]["web"]) =~ glow
    assert svg(sizes[47]["web"]) =~ ~s(r="2") and svg(sizes[32]["web"]) =~ ~s(r="6")
    assert sizes[47] == Avatar.faces(ctx, 47, ["web"])

    assert [behind, _coat] = String.split(face(ctx, "hooded"), "<circle cx=\"50\"", parts: 2)
    assert behind =~ ~s(<rect x="10")
  end

  test "a colour of the person's own takes the palette's place, its tones around it", %{ctx: ctx} do
    member!(ctx, "web", %{"palette" => "#3366CC"})
    face = face(ctx, "web")
    assert face =~ ~s(fill="#3366cc")
    refute face =~ "#888888" or face =~ "#222222"
  end

  test "what is no name and no colour is never stored, and never drawn from a file that holds it",
       %{ctx: ctx, actor: actor} do
    member!(ctx, "web", %{"palette" => "red"})

    for bad <- [
          %{"palette" => ~s("><script>)},
          %{"palette" => "url(#x)"},
          %{"palette" => String.duplicate("a", 300)},
          %{"hat.main" => "red"},
          %{"hat.main" => "#12345"},
          %{"hat.main" => "#123456;x"},
          %{"hat.glow" => "#123456"},
          %{"hat" => "../../x"},
          %{"hat" => "crown"},
          %{"hat" => "mine:" <> String.duplicate("a", 251)},
          %{"Hat" => "mine:crown"},
          %{"set" => "a b"},
          %{"set" => String.duplicate("a", 256)},
          Map.new(1..49, &{"slot#{&1}", "mine:crown"})
        ] do
      assert {:error, {:invalid_argument, "An avatar names each part" <> _}} =
               aqua(ctx, "update", %{"name" => "web", "avatar" => bad})
    end

    assert {:ok, %{avatar: %{"palette" => "red"}}} = AquaAgent.get(ctx, "web")
    plain = face(ctx, "tom")

    # Written past the tool, it is no avatar, and the member still stands.
    :ok =
      Arca.put(actor, ~w(aqua crew tom.md), """
      ---
      title: Tom
      avatar:
        palette: '"/><script>alert(1)</script>'
      ---
      """)

    assert {:ok, %{title: "Tom", avatar: nil}} = AquaAgent.get(ctx, "tom")
    assert face(ctx, "tom") == plain
  end

  test "a face alone is changed in place: every other byte of the file stays, and nothing a turn checks moves",
       %{ctx: ctx, actor: actor} do
    written = """
    ---
    title: 'Web'   # as the person wrote it
    program: claude-code
    model: "123"
    avatar: {palette: red}
    options:
        effort: "8"
    ---
    """

    assert {:ok, _} = Arca.Files.write(actor, "aqua/crew/web.md", written)
    {:ok, before} = AquaAgent.get(ctx, "web")
    wear!(ctx, "web", %{"palette" => "#123456", "true" => "mine:crown"})

    kept = String.replace(written, "avatar: {palette: red}\n", "")
    {:ok, bytes} = Arca.get(actor, ~w(aqua crew web.md))

    assert bytes ==
             String.replace(
               kept,
               ~r/---\n\z/,
               ~s(avatar:\n  palette: "#123456"\n  "true": "mine:crown"\n---\n)
             )

    assert {:ok, %{model: "123", options: %{"effort" => "8"}} = now} = AquaAgent.get(ctx, "web")
    assert now.avatar == %{"palette" => "#123456", "true" => "mine:crown"}
    assert AquaAgent.capability_digest(now) == AquaAgent.capability_digest(before)

    # Taken off, the file is what it was without one.
    assert {:ok, _} = aqua(ctx, "update", %{"name" => "web", "avatar" => nil})
    assert {:ok, ^kept} = Arca.get(actor, ~w(aqua crew web.md))
  end

  test "a face is set by an update alone, and Aqua, drawn as herself, has none", %{ctx: ctx} do
    assert {:error, _unknown} =
             aqua(ctx, "create", %{"name" => "web", "avatar" => %{"palette" => "red"}})

    assert {:error, {:invalid_argument, "An avatar is a crew member's" <> _}} =
             aqua(ctx, "update", %{"name" => "aqua", "avatar" => %{"palette" => "red"}})

    assert Avatar.faces(ctx, 28, ["aqua"]) == %{}
  end

  test "a part of the person's own is offered beside the shipped ones, fitted to its slot, and gone with its file",
       %{ctx: ctx, actor: actor} do
    refute Enum.any?(offers(ctx, "hat"), & &1.file)
    own!(ctx, "hat", "red-crown")
    crown = "aqua/scrolls/mine/skills/avatars/hat/red-crown.svg"

    assert %{title: "Red crown", tones: [{"main", "#336699"}], file: ^crown} =
             Enum.find(offers(ctx, "hat"), &(&1.ref == "mine:red-crown"))

    assert %{tones: tones} = Enum.find(offers(ctx, "hat"), &(&1.ref == "cyfr:cap"))
    assert tones == [{"main", "#804020"}, {"accent", "#d0a040"}]

    member!(ctx, "web", %{"hat" => "mine:red-crown", "hat.main" => "#ff00ff"})
    face = face(ctx, "web")
    # Ten units wide into the hat's box of 40 by 20, centred.
    assert face =~ ~s|<g transform="matrix(2.0000 0 0 2.0000 40.0000 0.0000)">|
    assert face =~ ~s(<rect x="0" y="0" width="10" height="10" fill="#ff00ff"/>)

    assert {:ok, _} = Arca.Files.delete(actor, crown)
    refute "mine:red-crown" in refs(ctx, "hat")
    refute face(ctx, "web") =~ "<rect"
  end

  test "every door into a pack refuses a part that is more than drawing, and keeps nothing of it",
       %{ctx: ctx, actor: actor} do
    own!(ctx, "hat", "crown")
    folder = "aqua/scrolls/mine/skills/avatars"
    crown = folder <> "/hat/crown.svg"
    bad = folder <> "/hat/bad.svg"
    says = "Remove the script from bad.svg."

    assert {:error, {:invalid_argument, ^says}} = file(ctx, "hat/bad.svg", @script)
    assert {:error, {:invalid_argument, ^says}} = Arca.Files.write(actor, bad, @script)

    # Over a part that stands, which is kept as it was.
    assert {:error, {:invalid_argument, _}} = Arca.Files.write(actor, crown, @script)

    assert {:error, {:invalid_argument, _}} =
             Arca.Files.update(actor, crown, fn _svg -> {:ok, @script} end)

    assert {:ok, %{content: @square}} = Arca.Files.read(actor, crown)
    assert {:error, _} = Arca.Files.read(actor, bad)

    for {path, bytes, says} <- [
          {"hat/note.txt", "x", "Put note.txt in a slot's folder"},
          {"hat/deep/crown.svg", @square, "Put crown.svg in a slot's folder"},
          {"crown.svg", @square, "Put crown.svg in a slot's folder"},
          {"HAT/crown.svg", @square, "Put crown.svg in a slot's folder"},
          {"hat/#{String.duplicate("a", 65)}.svg", @square, "in a slot's folder"},
          {"set.json", "{}", "Give set.json a canvas"}
        ] do
      assert {:error, {:invalid_argument, sentence}} = file(ctx, path, bytes)
      assert sentence =~ says
    end

    # Beside another scroll a file is that scroll's own.
    body = "---\nname: ivy\ndescription: climb\n---\n\nClimb.\n"
    assert :ok = Packs.put_scroll(ctx, "mine:ivy", body, :create)
    assert :ok = Packs.put_file(ctx, "mine:ivy", "skills/ivy/page.svg", @script)
  end

  test "a file where the parts' folder belongs is answered with a refusal", %{actor: actor} do
    assert {:error, {:invalid_argument, "Name the file something else" <> _}} =
             Arca.Files.write(actor, "aqua/scrolls/mine/skills/avatars", "not a folder")
  end

  test "a pack holds sixty parts and no more", %{ctx: ctx} do
    assert :ok = parts!(ctx, "mine", for(n <- 1..60, do: {"hat", "p#{n}", @square}))

    assert {:error, {:invalid_argument, "Remove one of your avatar parts first" <> _}} =
             file(ctx, "hat/p61.svg", @square)

    # A part already there is still changed.
    assert {:ok, _} = file(ctx, "hat/p1.svg", String.replace(@square, "336699", "112233"))
  end

  test "CYFR's set takes a hundred parts of other packs, the person's own pack's first", %{
    ctx: ctx
  } do
    for pack <- ["ant", "bee"],
        do: assert(:ok = parts!(ctx, pack, for(n <- 1..60, do: {"hat", "p#{n}", @square})))

    assert :ok = parts!(ctx, "mine", for(n <- 1..30, do: {"hat", "p#{n}", @square}))

    counts = Enum.frequencies_by(refs(ctx, "hat"), &hd(String.split(&1, ":")))
    assert counts == %{"cyfr" => 2, "mine" => 30, "ant" => 60, "bee" => 10}

    # One brought in with more than a pack may hold is taken so far too.
    many = for n <- 1..61, do: {"hat/p#{n}.svg", @square}
    bring!(ctx, "crabs", [{"set.json", AvatarSet.record()} | many])
    assert length(offers(ctx, "hat", %{"set" => "crabs"})) == 60
  end

  describe "a part added from a person's file" do
    test "makes the scroll with the first, is named by its file and never written over another",
         %{ctx: ctx, actor: actor} do
      assert {:error, :not_found} = Packs.skill(ctx, "mine:avatars")

      assert {:ok, "mine:my-crown-final"} =
               Avatar.add(ctx, "cyfr", "hat", "My Crown (final).svg", @square)

      assert {:ok, %{name: "mine:avatars"}} = Packs.skill(ctx, "mine:avatars")

      # Another writer took the next name meanwhile: decided as it lands.
      own!(ctx, "hat", "crown")
      other = String.replace(@square, "336699", "112233")
      assert {:ok, "mine:crown-2"} = Avatar.add(ctx, "cyfr", "hat", "crown.svg", other)
      assert {:ok, "mine:crown-3"} = Avatar.add(ctx, "cyfr", "hat", "crown.svg", other)
      assert {:ok, "mine:part"} = Avatar.add(ctx, "cyfr", "hat", "../../é.svg", other)

      assert {:ok, %{content: @square}} =
               Arca.Files.read(actor, "aqua/scrolls/mine/skills/avatars/hat/crown.svg")

      # Another slot has names of its own.
      assert {:ok, "mine:crown"} = Avatar.add(ctx, "cyfr", "eyes", "crown.svg", other)
    end

    test "that is refused leaves no scroll, no folder and no pack behind", %{
      ctx: ctx,
      actor: actor
    } do
      assert {:ok, _} = Arca.Files.delete(actor, "aqua/scrolls/mine")

      for {bytes, says} <- [
            {@script, "Remove the script from My hat.svg."},
            {<<0xFF, 0xD8, 0xFF>>, "Choose an SVG in place of My hat.svg."},
            {String.duplicate(" ", 9_000), "Make My hat.svg smaller than 8 KB."}
          ] do
        assert {:error, {:invalid_argument, ^says}} =
                 Avatar.add(ctx, "cyfr", "hat", "My hat.svg", bytes)
      end

      assert {:error, :not_found} = Avatar.add(ctx, "cyfr", "tail", "a.svg", @square)
      assert {:error, :not_found} = Avatar.add(ctx, "gone", "hat", "a.svg", @square)
      assert {:error, :not_found} = Packs.pack(ctx, "mine")

      # And one that is not makes the pack again.
      assert {:ok, "mine:a"} = Avatar.add(ctx, "cyfr", "hat", "a.svg", @square)
      assert {:ok, %{origin: "own"}} = Packs.pack(ctx, "mine")
    end

    test "goes to the person's pack whether it is switched on or off, where its parts still show",
         %{ctx: ctx} do
      assert {:ok, "mine:one"} = Avatar.add(ctx, "cyfr", "hat", "one.svg", @square)
      member!(ctx, "web", %{"hat" => "mine:one"})
      assert :ok = Packs.switch(ctx, "mine", false)
      assert {:error, _off} = Packs.skill(ctx, "mine:avatars")

      assert {:ok, "mine:two"} = Avatar.add(ctx, "cyfr", "hat", "two.svg", @square)
      assert ["cyfr:cap", "cyfr:hood", "mine:one", "mine:two"] = refs(ctx, "hat")
      assert face(ctx, "web") =~ "<rect"
      assert {:ok, %{on: false}} = Packs.pack(ctx, "mine")
    end

    test "goes to the set it is for or nowhere, never into another set's folder or a pack guessed at",
         %{ctx: ctx} do
      for pack <- ["mine", "avatars"] do
        scroll!(ctx, pack)
        assert {:ok, _} = file(ctx, "set.json", AvatarSet.record(), pack)
      end

      # CYFR's set has no pack to take one: `mine` is a set itself.
      assert wardrobe(ctx).add_to == nil
      assert {:error, :not_found} = Avatar.add(ctx, "cyfr", "hat", "crown.svg", @square)

      assert wardrobe(ctx, %{"set" => "mine"}).add_to == "mine"
      assert {:ok, "mine:crown"} = Avatar.add(ctx, "mine", "hat", "crown.svg", @square)
      assert ["mine:crown"] = Enum.map(offers(ctx, "hat", %{"set" => "mine"}), & &1.ref)
      refute "mine:crown" in refs(ctx, "hat")
    end

    test "is refused when the pack became a set while it was being added", %{ctx: ctx} do
      scroll!(ctx, "mine")
      Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, Aqua.AvatarTest.Meanwhile)

      Process.put(Aqua.AvatarTest.Meanwhile, fn ->
        assert {:ok, _} = file(ctx, "set.json", AvatarSet.record())
      end)

      assert {:error, {:invalid_argument, "Open the avatar again" <> _}} =
               Avatar.add(ctx, "cyfr", "hat", "crown.svg", @square)

      assert offers(ctx, "hat", %{"set" => "mine"}) == []
    end
  end

  test "only what the packs' owner counts as a scroll is a set or adds to one", %{
    ctx: ctx,
    actor: actor
  } do
    crown = "aqua/scrolls/mine/skills/avatars/hat/crown.svg"
    assert {:ok, _} = Arca.Files.write(actor, crown, @square)
    assert {:error, :not_found} = Packs.skill(ctx, "mine:avatars")
    refute "mine:crown" in refs(ctx, "hat")

    # The first part added makes the folder a scroll, and both are offered.
    assert {:ok, "mine:hat"} = Avatar.add(ctx, "cyfr", "hat", "hat.svg", @square)
    assert "mine:crown" in refs(ctx, "hat") and "mine:hat" in refs(ctx, "hat")
  end

  test "a pack brought in with a set is a set of its own, for its person alone, whose bad parts are offered to nobody and drawn nowhere",
       %{ctx: ctx, other: other, actor: actor} do
    shell = [
      %{slot: "head", title: "Character", always: true, box: [0, 0, 100, 100]},
      %{slot: "bow", title: "Bow", box: [0, 0, 50, 50]}
    ]

    head =
      ~s(<svg viewBox="0 0 100 100"><circle cx="50" cy="50" r="50" fill="var\(--coat, #aa0000\)"/></svg>)

    bring!(ctx, "crabs", [
      {"set.json", AvatarSet.record(%{slots: shell, swatches: []})},
      {"head/crab.svg", head},
      {"bow/bad.svg", @script},
      {"bow/tie.svg", @square}
    ])

    # CYFR's own set is what it was, and its parts are not offered in the other.
    refute Enum.any?(refs(ctx, "hat"), &String.starts_with?(&1, "crabs:"))
    wardrobe = wardrobe(ctx, %{"set" => "crabs"})
    assert wardrobe.sets == ["crabs", "cyfr"]
    assert wardrobe.add_to == nil and wardrobe.swatches == []

    assert [%{slot: "head"}, %{slot: "bow", offers: [%{ref: "crabs:tie", file: nil}]}] =
             wardrobe.slots

    assert {:error, :not_found} = Avatar.add(ctx, "crabs", "bow", "a.svg", @square)

    # The other person has no such set, while it stands here.
    for held <- [ctx, other], do: member!(held, "web", %{"set" => "crabs", "bow" => "crabs:bad"})
    crab = ~s(<circle cx="50" cy="50" r="50")
    assert face(ctx, "web") =~ crab
    refute face(ctx, "web") =~ "script"
    assert wardrobe(other, %{"set" => "crabs"}).sets == ["cyfr"]
    refute face(other, "web") =~ crab

    # The pack goes, and the member is drawn from what ships.
    assert {:ok, _} = Arca.Files.delete(actor, "aqua/scrolls/crabs")
    refute face(ctx, "web") =~ crab
  end

  test "the shipped scroll tells Aqua the limits a part is held to" do
    said = File.read!(Path.join(@shipped, "SKILL.md")) |> String.replace(~r/\s+/, " ")

    assert said =~
             "At most #{div(Drawing.max_bytes(), 1024)} KB and #{Drawing.max_shapes()} shapes."
  end

  test "one person's parts and choices are nothing to another", %{ctx: ctx, other: other} do
    own!(ctx, "hat", "crown")
    member!(ctx, "web", %{"hat" => "mine:crown", "palette" => "#111111"})
    member!(other, "web", %{"hat" => "mine:crown", "palette" => "#eeeeee"})
    member!(ctx, "tom", %{"palette" => "#010203"})

    refute "mine:crown" in refs(other, "hat")
    assert face(ctx, "web") =~ "<rect" and face(ctx, "web") =~ ~s(fill="#111111")
    refute face(other, "web") =~ "<rect"
    assert face(other, "web") =~ ~s(fill="#eeeeee")

    # A change of the one leaves the other's, and a member only one has is
    # no one the other knows.
    wear!(ctx, "web", %{"palette" => "#222222"})
    assert face(ctx, "web") =~ ~s(fill="#222222") and face(other, "web") =~ ~s(fill="#eeeeee")
    refute face(other, "tom") =~ "#010203"
  end

  describe "what faces cost" do
    test "however many wear a part, at however many sizes, one call reads its file once", %{
      ctx: ctx
    } do
      for n <- 1..8, do: member!(ctx, "m#{n}", %{"hat" => "cyfr:cap", "eyes" => "cyfr:open"})
      counting!()

      assert %{48 => row, 36 => seat} = Avatar.faces(ctx, [48, 36], for(n <- 1..8, do: "m#{n}"))
      assert map_size(row) == 8 and map_size(seat) == 8
      reads = read(drain())

      for file <- ["cap.svg", "cub.svg", "open.svg"],
          do: assert(Enum.count(reads, &(&1 == file)) == 1)

      refute "hood.svg" in reads
    end

    test "forty members in the largest parts a person may add are within a page's megabyte, each file read and parsed once",
         %{ctx: ctx} do
      # Two parts and the character are just within a face, and every member
      # wears two that no other does.
      parts =
        for n <- 1..80, do: {Enum.at(["hat", "side"], rem(n, 2)), "p#{n}", largest(n, 8_190)}

      for {pack, some} <- Enum.zip(["mine", "more"], Enum.chunk_every(parts, 60)),
          do: assert(:ok = parts!(ctx, pack, some))

      ref = fn n -> if(n <= 60, do: "mine", else: "more") <> ":p#{n}" end
      names = for n <- 1..40, do: "m#{n}"

      for {name, n} <- Enum.with_index(names, 1),
          do: member!(ctx, name, %{"side" => ref.(2 * n - 1), "hat" => ref.(2 * n)})

      {faces, read, bytes} = once!(fn -> Avatar.faces(ctx, 28, names) end)
      # Eighty parts, and of the set's own the character and the eyes a name picks.
      {added, shipped} = Enum.split_with(read, &String.starts_with?(&1, "p"))
      assert length(added) == 80 and "cub.svg" in shipped and length(shipped) <= 3
      assert bytes <= 83 * Drawing.max_bytes()
      assert map_size(faces) == 40
      # Drawn as chosen, not as the default.
      assert svg(faces["m1"]) =~ "L9 9"
      page = PrismWeb.Drawings.faces(%{__changed__: nil, id: "f", faces: faces})
      assert page |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_length() <= 1_000_000
      # A face's text is at most 18 KB, beside the svg around it.
      for {_name, face} <- faces, do: assert(byte_size(svg(face)) <= 18 * 1024 + 256)
    end

    test "a face past its bound is drawn as its name's own, never cut short, and the picker says so",
         %{ctx: ctx} do
      for slot <- ["hat", "eyes", "side"], do: own!(ctx, slot, "big", largest(slot))
      plain = face(ctx, "web")
      # Together past it by their files, of which none is read.
      worn = %{"hat" => "mine:big", "eyes" => "mine:big", "side" => "mine:big"}
      member!(ctx, "web", worn)
      counting!()
      assert face(ctx, "web") == plain
      refute "big.svg" in read(drain())
      assert wardrobe(ctx, worn).picture == nil
      assert wardrobe(ctx, Map.delete(worn, "hat")).picture != nil

      # And past it only as it is written out.
      turned = String.duplicate(~s|<g transform="rotate(1)"><path d="M0 0" fill="red"/></g>|, 100)
      grows = ~s(<svg viewBox="0 0 10 10">#{turned}</svg>)
      for slot <- ["hat", "eyes", "side"], do: own!(ctx, slot, "grows", grows)
      worn = Map.new(worn, fn {slot, _} -> {slot, "mine:grows"} end)
      assert 3 * byte_size(grows) < 18 * 1024
      wear!(ctx, "web", worn)
      assert face(ctx, "web") == plain
    end

    test "the picker over a full pack reads and parses each part once", %{ctx: ctx} do
      parts =
        for n <- 1..60, do: {Enum.at(["head", "eyes", "hat"], rem(n, 3)), "p#{n}", largest(n)}

      assert :ok = parts!(ctx, "mine", parts)
      {wardrobe, read, bytes} = once!(fn -> wardrobe(ctx) end)
      assert Enum.count(read, &String.starts_with?(&1, "p")) == 60
      assert bytes <= length(read) * Drawing.max_bytes()

      pictures = for slot <- wardrobe.slots, offer <- slot.offers, do: offer.picture
      assert length(pictures) == length(read)
      # A picture is its part, on the character at most.
      for picture <- pictures, do: assert(byte_size(svg(picture)) <= 3 * Drawing.max_bytes())
    end

    test "a face looks into no pack but CYFR's and those avatars name, and what is not a part is listed and no more",
         %{ctx: ctx} do
      stray =
        for n <- 1..60,
            folder <- ["hat/", "notes/", ""],
            do: {"#{folder}stray#{n}.txt", "stray"}

      for pack <- ["lots", "more"], do: bring!(ctx, pack, [{"hat/cap.svg", @square} | stray])
      member!(ctx, "web", %{"hat" => "cyfr:cap"})
      member!(ctx, "tom", %{"hat" => "lots:cap"})
      looked = fn pack, seen -> for {asked, path, _} <- seen, pack in path, do: {asked, path} end
      counting!()

      face(ctx, "web")
      seen = drain()
      assert looked.("lots", seen) == [] and looked.("more", seen) == []

      assert face(ctx, "tom") =~ "<rect"
      seen = drain()
      assert looked.("more", seen) == []
      assert [_once] = for({:listed, _} = one <- looked.("lots", seen), do: one)
      refute Enum.any?(looked.("lots", seen), fn {_, path} -> List.last(path) =~ "stray" end)
      assert "cap.svg" in read(seen)

      # The picker, which offers what every pack adds, reads none of it either.
      assert ["lots:cap", "more:cap"] = refs(ctx, "hat") -- ["cyfr:cap", "cyfr:hood"]

      refute Enum.any?(drain(), fn {asked, path, _} ->
               asked != :listed and List.last(path) =~ "stray"
             end)
    end

    test "a file past its bound in a pack brought in is refused by its size, before a byte of it is read",
         %{ctx: ctx} do
      big = String.duplicate("a", 1_000_000)
      for n <- 1..3, do: bring!(ctx, "sets#{n}", [{"set.json", big}])
      bring!(ctx, "bigs", [{"hat/big.svg", big}, {"hat/fine.svg", @square}])
      member!(ctx, "web", %{"hat" => "bigs:big"})
      counting!()

      refute face(ctx, "web") =~ "aaaa"
      assert "bigs:fine" in refs(ctx, "hat") and "bigs:big" not in refs(ctx, "hat")
      assert drain() |> Enum.map(&elem(&1, 2)) |> Enum.max() < 100_000
    end
  end
end
