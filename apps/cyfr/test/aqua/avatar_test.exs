# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# Tells the test each file read from the store.
defmodule Aqua.AvatarTest.ReadsSeen do
  @moduledoc false
  use Arca.Storage.TestDouble

  def get(actor, path) do
    send(self(), {:read, List.last(path)})
    Arca.Adapters.Local.get(actor, path)
  end
end

defmodule Aqua.AvatarTest do
  @moduledoc """
  The crew's avatars at the domain's boundary: a set as files of a pack,
  the one door a part comes in by, what a member wears, and whose parts
  are offered to whom (`Aqua.Avatar`).
  """

  use ExUnit.Case, async: false

  alias Aqua.Avatar
  alias Aqua.Avatar.Drawing
  alias Aqua.Files.PackArchive
  alias Aqua.Files.Packs

  @seed Path.expand("../../../../seed", __DIR__)
  @shipped Path.join(@seed, "aqua/scrolls/cyfr/skills/avatars")

  @square ~s(<svg viewBox="0 0 10 10"><rect x="0" y="0" width="10" height="10" fill="var\(--main, #336699\)"/></svg>)
  @crown "aqua/scrolls/mine/skills/avatars/hat/crown.svg"
  @scroll "---\nname: avatars\ndescription: My avatar parts\n---\n\nMine.\n"

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    base = Path.join(System.tmp_dir!(), "avatar_test_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Prima.Test.Env.put_app_env(:arca, :seed_path, @seed)
    on_exit(fn -> File.rm_rf!(base) end)

    {ctx, other} = Sanctum.TestContext.two_contexts()
    # Each athanor's Aqua as its first read seeds it.
    for held <- [ctx, other], do: assert({:ok, [_ | _]} = Packs.list(held))
    {:ok, ctx: ctx, other: other, actor: Sanctum.Context.actor(ctx)}
  end

  defp aqua(ctx, action, args),
    do: Cyfr.Test.AquaTool.call(ctx, Map.put(args, "action", action))

  defp member!(ctx, name, avatar, brain \\ %{}) do
    args = Map.merge(%{"name" => name, "avatar" => avatar}, brain)
    assert {:ok, _made} = aqua(ctx, "create", args)
  end

  # A part of the person's own, by the calls Aqua and the page make.
  defp own!(ctx, slot, name, svg \\ @square) do
    if match?({:error, _}, Packs.skill(ctx, "mine:avatars")),
      do:
        assert(
          {:ok, _} =
            aqua(ctx, "skill_create", %{
              "name" => "mine:avatars",
              "description" => "Parts",
              "content" => "Mine."
            })
        )

    assert {:ok, _} = file(ctx, "skills/avatars/#{slot}/#{name}.svg", svg)
  end

  defp file(ctx, path, content),
    do: aqua(ctx, "skill_file", %{"name" => "mine:avatars", "path" => path, "content" => content})

  defp svg("data:image/svg+xml;base64," <> encoded), do: Base.decode64!(encoded)

  defp face(ctx, name, size \\ 128),
    do: ctx |> Avatar.faces(size, [name]) |> Map.fetch!(name) |> svg()

  defp offers(ctx, slot, avatar \\ nil) do
    {:ok, %{slots: slots}} = Avatar.wardrobe(ctx, "web", avatar, nil)
    Enum.find(slots, &(&1.slot == slot)).offers
  end

  test "the set that ships is one every part of which is drawn, in the slots its record names" do
    assert {:ok, record} = Avatar.Set.read(File.read!(Path.join(@shipped, "set.json")))
    slots = Enum.map(record.slots, & &1.slot)

    folders = for f <- File.ls!(@shipped), File.dir?(Path.join(@shipped, f)), do: f
    assert Enum.sort(folders) == Enum.sort(slots)

    for path <- Path.wildcard(Path.join(@shipped, "*/*.svg")) do
      assert {:ok, %{place: :canvas}} = Drawing.read(File.read!(path)), path
    end

    for %{slot: slot, always: true} <- record.slots,
        do: assert(File.ls!(Path.join(@shipped, slot)) != [])
  end

  test "a member with no avatar wears what its name picks, the same each time and unlike another's",
       %{ctx: ctx} do
    names = for n <- 1..12, do: "member#{n}"
    faces = Avatar.faces(ctx, 128, names)
    assert Avatar.faces(ctx, 128, Enum.reverse(names)) == faces
    assert faces |> Map.values() |> Enum.uniq() |> length() > 8

    # A part the person adds changes no face it was not chosen for.
    own!(ctx, "hat", "crown")
    own!(ctx, "head", "blob")
    assert Avatar.faces(ctx, 128, names) == faces
  end

  test "a member's avatar is kept with it, wears what it says and nothing else", %{ctx: ctx} do
    member!(ctx, "web", %{
      "palette" => "plum",
      "eyes" => "cyfr:wink",
      "hat" => "cyfr:scholar-beret",
      "hat.main" => "#00AA11"
    })

    {:ok, bytes} = Arca.get(Sanctum.Context.actor(ctx), ~w(aqua crew web.md))
    assert bytes =~ ~s(  hat.main: "#00aa11"\n)

    face = face(ctx, "web")
    # Plum's fur, the beret in its new colour and its trim as drawn.
    assert face =~ ~s(fill="#a18ab7") and face =~ ~s(fill="#00aa11") and
             face =~ ~s(fill="#d4a650")

    refute face =~ "#82384c"
    {:ok, %{worn: worn}} = Avatar.wardrobe(ctx, "web", %{"palette" => "plum"}, nil)
    # The slots a character is never without are filled, and no other.
    assert worn |> Map.keys() |> Enum.sort() == ~w(eyes head palette set)
  end

  test "the light is the colour of what the member runs on", %{ctx: ctx} do
    worn = %{"beside" => "cyfr:brew-flask"}
    member!(ctx, "keyed", worn, %{"brain_ref" => "r:local.openrouter"})
    member!(ctx, "coder", worn, %{"program" => "claude-code"})
    member!(ctx, "bare", worn)

    assert face(ctx, "keyed") =~ "#bb99f5"
    assert face(ctx, "coder") =~ "#f48d6e"
    assert face(ctx, "bare") =~ "#38d9c0"
  end

  test "the light's thin lines are left out below 48 pixels, and the eyes thicken at 32", %{
    ctx: ctx
  } do
    member!(ctx, "web", %{"hat" => "cyfr:nomad-brim", "eyes" => "cyfr:dots"})
    assert face(ctx, "web", 48) =~ ~s(stroke="#38d9c0")
    refute face(ctx, "web", 47) =~ ~s(stroke="#38d9c0")
    assert face(ctx, "web", 32) != String.replace(face(ctx, "web", 47), ~s("47"), ~s("32"))
  end

  test "a colour of the person's own takes the palette's place, its tones around it", %{ctx: ctx} do
    member!(ctx, "web", %{"palette" => "#3366CC"})
    face = face(ctx, "web")
    assert face =~ ~s(fill="#3366cc")
    refute face =~ "#cca466" or face =~ "#775927"
  end

  test "what is no name and no colour is never stored, and never drawn from a file that holds it",
       %{ctx: ctx, actor: actor} do
    member!(ctx, "web", %{"palette" => "plum"})

    for bad <- [
          %{"palette" => ~s("><script>)},
          %{"palette" => "url(#x)"},
          %{"hat.main" => "red"},
          %{"hat.main" => "#12345"},
          %{"hat.main" => "#123456;x"},
          %{"hat.glow" => "#123456"},
          %{"hat" => "../../x"},
          %{"hat" => "crown"},
          %{"Hat" => "cyfr:crown"},
          %{"set" => "a b"}
        ] do
      assert {:error, {:invalid_argument, sentence}} =
               aqua(ctx, "update", %{"name" => "web", "avatar" => bad})

      assert sentence =~ "An avatar names each part"
    end

    assert {:ok, %{avatar: %{"palette" => "plum"}}} = Aqua.Files.Agent.get(ctx, "web")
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

    assert {:ok, %{title: "Tom", avatar: nil}} = Aqua.Files.Agent.get(ctx, "tom")
    assert face(ctx, "tom") == plain
  end

  test "Aqua is drawn as herself: her file takes no avatar", %{ctx: ctx} do
    assert {:error, {:invalid_argument, "An avatar is a crew member's" <> _}} =
             aqua(ctx, "update", %{"name" => "aqua", "avatar" => %{"palette" => "plum"}})

    refute Map.has_key?(Avatar.faces(ctx, 28, ["aqua"]), "aqua")
  end

  test "a part of the person's own is offered beside the shipped ones, fitted to its slot, and gone with its file",
       %{ctx: ctx, actor: actor} do
    refute Enum.any?(offers(ctx, "hat"), & &1.file)
    own!(ctx, "hat", "crown")

    assert %{title: "Crown", tones: ["main"], file: @crown} =
             Enum.find(offers(ctx, "hat"), &(&1.ref == "mine:crown"))

    member!(ctx, "web", %{"hat" => "mine:crown", "hat.main" => "#ff00ff"})
    face = face(ctx, "web")
    # Ten units wide into the hat's box of 260 by 180, centred.
    assert face =~ ~s|<g transform="matrix(18.0000 0 0 18.0000 166.0000 6.0000)">|
    assert face =~ ~s(<rect x="0" y="0" width="10" height="10" fill="#ff00ff"/>)

    assert {:ok, _} = Arca.Files.delete(actor, @crown)
    refute Enum.any?(offers(ctx, "hat"), &(&1.ref == "mine:crown"))
    refute face(ctx, "web") =~ "<rect"
  end

  test "every door into a pack refuses a part that is more than drawing, and keeps nothing of it",
       %{ctx: ctx, actor: actor} do
    own!(ctx, "hat", "crown")
    script = ~s(<svg viewBox="0 0 9 9"><script>alert\(1\)</script></svg>)
    says = "`bad.svg` holds a script: an avatar part is shapes in plain colours"
    bad = "aqua/scrolls/mine/skills/avatars/hat/bad.svg"

    assert {:error, {:invalid_argument, ^says}} = file(ctx, "skills/avatars/hat/bad.svg", script)
    assert {:error, {:invalid_argument, ^says}} = Arca.Files.write(actor, bad, script)

    # Over a part that stands, which is kept as it was.
    assert {:error, {:invalid_argument, "`crown.svg` holds" <> _}} =
             Arca.Files.write(actor, @crown, script)

    assert {:error, {:invalid_argument, _}} =
             Arca.Files.update(actor, @crown, fn _svg -> {:ok, script} end)

    assert {:ok, %{content: @square}} = Arca.Files.read(actor, @crown)
    assert {:error, _} = Arca.Files.read(actor, bad)

    for {path, bytes, words} <- [
          {"hat/note.txt", "x", "is no avatar part"},
          {"hat/deep/crown.svg", @square, "is no avatar part"},
          {"crown.svg", @square, "is no avatar part"},
          {"HAT/crown.svg", @square, "is no avatar part"},
          {"set.json", "{}", "`set.json` names no `canvas`"}
        ] do
      assert {:error, {:invalid_argument, sentence}} =
               file(ctx, "skills/avatars/" <> path, bytes)

      assert sentence =~ words
    end

    # Beside another scroll a file is that scroll's own.
    body = "---\nname: ivy\ndescription: climb\n---\n\nClimb.\n"
    assert :ok = Packs.put_scroll(ctx, "mine:ivy", body, :create)
    assert :ok = Packs.put_file(ctx, "mine:ivy", "skills/ivy/page.svg", script)
  end

  test "a pack holds a hundred parts and no more", %{ctx: ctx, actor: actor} do
    own!(ctx, "hat", "p1")
    unit = ~w(aqua scrolls mine)

    fill = fn from, to ->
      Arca.Overlay.edit_unit(actor, unit, fn current ->
        next =
          current ++ for(n <- from..to, do: {["skills", "avatars", "hat", "p#{n}.svg"], @square})

        Packs.admit_edit(actor, unit, current, next)
      end)
    end

    assert :ok = fill.(2, 100)

    assert {:error, {:invalid_argument, "A pack holds at most 100 avatar parts" <> _}} =
             file(ctx, "skills/avatars/hat/p101.svg", @square)

    # A part already there is still changed.
    assert {:ok, _} =
             file(ctx, "skills/avatars/hat/p1.svg", String.replace(@square, "336699", "112233"))
  end

  test "a pack brought in with a set is a set of its own, whose bad parts are offered to nobody and drawn nowhere",
       %{ctx: ctx} do
    record =
      Jason.encode!(%{
        canvas: 100,
        slots: [
          %{slot: "head", title: "Character", always: true, box: [0, 0, 100, 100]},
          %{slot: "bow", title: "Bow", box: [0, 0, 50, 50]}
        ],
        palette: %{
          title: "Shell",
          main: "shell",
          choices: [%{name: "red", title: "Red", colours: %{shell: "#aa0000"}}]
        },
        glow: %{default: "#00ff00"}
      })

    head =
      ~s(<svg viewBox="0 0 100 100"><circle cx="50" cy="50" r="50" fill="var\(--shell, #aa0000\)"/></svg>)

    archive =
      PackArchive.tar_gz([
        {"crabs/.claude-plugin/plugin.json", ~s({"name": "crabs"}), false},
        {"crabs/skills/avatars/SKILL.md", @scroll, false},
        {"crabs/skills/avatars/set.json", record, false},
        {"crabs/skills/avatars/head/crab.svg", head, false},
        {"crabs/skills/avatars/bow/bad.svg", ~s(<svg viewBox="0 0 9 9"><script>x</script></svg>),
         false},
        {"crabs/skills/avatars/bow/tie.svg", @square, false}
      ])

    {:ok, sheet} = Packs.sheet(ctx, archive, "crabs.tar.gz")

    assert {:ok, _} =
             Packs.bring_in(ctx, archive, "crabs.tar.gz", %{
               "name" => sheet.name,
               "folder" => sheet.folder,
               "agreed" => sheet.agreed
             })

    # CYFR's own set is what it was, and its parts are not offered in the other.
    refute Enum.any?(offers(ctx, "hat"), &String.starts_with?(&1.ref, "crabs:"))
    assert {:ok, wardrobe} = Avatar.wardrobe(ctx, "web", %{"set" => "crabs"}, nil)
    assert wardrobe.sets == ["crabs", "cyfr"]
    assert wardrobe.add_to == nil

    assert [%{slot: "head"}, %{slot: "bow", offers: [%{ref: "crabs:tie", file: nil}]}] =
             wardrobe.slots

    member!(ctx, "web", %{"set" => "crabs", "bow" => "crabs:bad"})
    face = face(ctx, "web")
    assert face =~ ~s(viewBox="0.0000 0.0000 100.0000 100.0000") and face =~ ~s(fill="#aa0000")
    refute face =~ "script"

    # The pack goes, and the member is drawn from what ships.
    assert {:ok, _} = Arca.Files.delete(Sanctum.Context.actor(ctx), "aqua/scrolls/crabs")
    assert face(ctx, "web") =~ "512.0000"
  end

  test "one person's parts and choices are nothing to another", %{ctx: ctx, other: other} do
    own!(ctx, "hat", "crown")
    member!(ctx, "web", %{"hat" => "mine:crown"})

    refute Enum.any?(offers(other, "hat"), &(&1.ref == "mine:crown"))
    member!(other, "web", %{"hat" => "mine:crown"})
    assert face(ctx, "web") =~ "<rect"
    refute face(other, "web") =~ "<rect"
    refute Map.has_key?(Avatar.faces(other, 28), "tom")
  end

  test "however many wear a part, one call reads its file once", %{ctx: ctx} do
    for n <- 1..8,
        do: member!(ctx, "m#{n}", %{"hat" => "cyfr:ranger-hood", "eyes" => "cyfr:dots"})

    Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, __MODULE__.ReadsSeen)

    assert map_size(Avatar.faces(ctx, 28)) == 8
    reads = drain([])
    assert Enum.count(reads, &(&1 == "ranger-hood.svg")) == 1
    assert Enum.count(reads, &(&1 == "capybara.svg")) == 1
    refute "travel-cloak.svg" in reads
  end

  defp drain(seen) do
    receive do
      {:read, file} -> drain([file | seen])
    after
      0 -> seen
    end
  end

  test "a part a person adds is named by its file and never written over another" do
    assert Avatar.part("mine", "hat", "My Crown (final).svg", []) ==
             {"mine:my-crown-final", "skills/avatars/hat/my-crown-final.svg"}

    assert {"mine:crown-3", _} =
             Avatar.part("mine", "hat", "crown.svg", ["mine:crown", "mine:crown-2"])

    assert {"mine:part", _} = Avatar.part("mine", "hat", "../../é.svg", [])
  end
end
