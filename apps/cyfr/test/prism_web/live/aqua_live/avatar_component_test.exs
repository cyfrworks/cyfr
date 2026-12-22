# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive.AvatarComponentTest do
  # A crew member's avatar on Aqua's page: its face on its row, and the
  # picker a person opens under it, which writes each choice to the
  # member's file, adds a part from a file of theirs by the door Aqua's
  # own writes take, and removes one of theirs.
  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.AquaPage, only: [tree!: 0]

  alias Aqua.Files.Packs
  alias Cyfr.Test.AvatarSet

  @part ~s(<svg viewBox="0 0 10 10"><rect x="0" y="0" width="10" height="10" fill="var\(--main, #336699\)"/></svg>)
  @dom "#aqua-avatar-web"
  @notice @dom <> ~s( [data-test="notice"])

  setup %{conn: conn} do
    tree!()
    AvatarSet.lay!()
    user = test_user()
    athanor = Sanctum.Test.People.athanor!(user.user_id)
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
    assert {:ok, [_ | _]} = Aqua.packs(ctx)
    aqua!(ctx, "create", %{"name" => "web", "title" => "Web"})

    {view, _html} = mount_athanor(log_in_user(conn, user), "/aqua", athanor)
    {:ok, view: view, ctx: ctx, actor: Sanctum.Context.actor(ctx)}
  end

  defp aqua!(ctx, action, args),
    do: assert({:ok, _} = Cyfr.Test.AquaTool.call(ctx, Map.put(args, "action", action)))

  # A scroll of parts of a pack's own, `files` beside it, as Aqua writes one.
  defp pack!(ctx, pack, files) do
    name = pack <> ":avatars"
    aqua!(ctx, "skill_create", %{"name" => name, "description" => "Own", "content" => "Own."})

    for {path, bytes} <- files,
        do: assert(:ok = Packs.put_file(ctx, name, "skills/avatars/" <> path, bytes))
  end

  defp picker!(view, tab \\ nil) do
    view |> element("#aqua-card-web-edit") |> render_click()
    view |> element(@dom <> "-toggle", "Change") |> render_click()
    if tab, do: tab!(view, tab)
  end

  defp tab!(view, tab), do: view |> element(@dom <> "-tab-" <> tab) |> render_click()
  defp part(ref), do: ~s(#{@dom} button[phx-value-ref="#{ref}"])
  defp wear!(view, ref), do: view |> element(part(ref)) |> render_click()

  # One of the colours offered for `of`, pressed as its button says it.
  defp swatch!(view, title, of \\ "hat.main") do
    button = ~s( button[phx-click="colour"][phx-value-of="#{of}"][title="#{title}"])
    view |> element(@dom <> button) |> render_click()
  end

  # The set `solo`: one character, one pair of eyes, one coat, one light and
  # the parts `more`.
  defp solo!(ctx, more) do
    coat = %{name: "grey", title: "Grey", colours: %{coat: "#888888"}}

    record =
      AvatarSet.record(%{
        palette: %{title: "Coat", main: "coat", choices: [coat]},
        arcane: %{title: "Light", swatches: ["#00cc99"]}
      })

    pack!(
      ctx,
      "solo",
      [{"set.json", record}, {"head/cub.svg", @part}, {"eyes/open.svg", @part}] ++ more
    )
  end

  # `presses` of Shuffle, each a known one: the page's own process draws them
  # from the seed given here. Answers the avatar each left.
  defp shuffle!(view, ctx, presses, seed \\ 7) do
    :sys.replace_state(view.pid, fn state ->
      :rand.seed(:exsss, seed)
      state
    end)

    for _press <- 1..presses do
      view |> element(@dom <> "-shuffle", "Shuffle") |> render_click()
      avatar(ctx)
    end
  end

  defp shown(ctx, avatar) do
    {:ok, %{picture: picture}} = Aqua.wardrobe(ctx, "web", avatar)
    picture
  end

  defp avatar(ctx) do
    {:ok, %{avatar: avatar}} = Aqua.Files.Agent.get(ctx, "web")
    avatar
  end

  defp face(ctx, size \\ 48), do: Aqua.faces(ctx, size, ["web"])["web"]

  defp row_face(ctx), do: ~s(#aqua-card-web img[src="#{face(ctx)}"])

  defp add!(view, filename, bytes) do
    view
    |> file_input(@dom <> "-add", :part, [
      %{name: filename, content: bytes, type: "image/svg+xml"}
    ])
    |> render_upload(filename)
  end

  test "a row wears its member's face, an image and nothing else, and the picker opens only when pressed",
       %{view: view, ctx: ctx} do
    assert has_element?(view, row_face(ctx))

    view |> element("#aqua-card-web-edit") |> render_click()
    refute has_element?(view, @dom <> "-tab-palette")
    view |> element(@dom <> "-toggle") |> render_click()
    assert has_element?(view, @dom <> ~s( [role="group"][aria-label="Coat"] button[title="Red"]))
    assert avatar(ctx) == nil
  end

  test "the face beside what Aqua runs on is drawn at its own size, without the lines its row's keeps",
       %{view: view, ctx: ctx} do
    aqua!(ctx, "update", %{"name" => "web", "avatar" => %{"hat" => "cyfr:cap"}})
    aqua!(ctx, "update", %{"name" => "aqua", "member" => "web"})
    seat = ~s(#aqua-runs-on [data-test="aqua-runs-on"] img)
    Prima.Test.Wait.wait_until(fn -> has_element?(view, seat) end, 3_000, "Aqua's member's face")

    assert face(ctx, 36) != face(ctx, 48)
    assert has_element?(view, ~s(#{seat}[src="#{face(ctx, 36)}"]))
    assert has_element?(view, ~s(#aqua-card-web img[src="#{face(ctx, 48)}"]))
  end

  test "each choice is written as it is pressed and keeps the rest, a colour of the person's own among them, and Start over takes it off",
       %{view: view, ctx: ctx} do
    picker!(view)
    {:ok, %{worn: worn}} = Aqua.wardrobe(ctx, "web", nil)

    swatch!(view, "Red", "palette")
    assert avatar(ctx) == Map.put(worn, "palette", "red")

    tab!(view, "hat")
    wear!(view, "cyfr:cap")
    # What a person may change starts at the colour the part is drawn in.
    assert has_element?(view, @dom <> ~s(-main-own input[type="color"][value="#804020"]))
    swatch!(view, "#225588")
    assert %{"hat" => "cyfr:cap", "hat.main" => "#225588"} = avatar(ctx)

    view
    |> element(@dom <> "-main-own")
    |> render_change(%{"of" => "hat.main", "colour" => "#abcdef"})

    assert %{"hat" => "cyfr:cap", "hat.main" => "#abcdef", "palette" => "red"} = avatar(ctx)
    assert has_element?(view, @dom <> ~s(-main-own input[type="color"][value="#abcdef"]))
    assert has_element?(view, row_face(ctx))

    # As it was drawn again, and then nothing in the slot.
    view |> element(@dom <> ~s(-main button), "As drawn") |> render_click()
    refute Map.has_key?(avatar(ctx), "hat.main")
    view |> element(@dom <> "-none") |> render_click()
    refute Map.has_key?(avatar(ctx), "hat")

    view |> element(@dom <> "-start-over") |> render_click()
    assert avatar(ctx) == nil
    refute has_element?(view, @dom <> "-start-over")
  end

  test "Shuffle puts on another face at each press, a part offered in every slot, written as the same choices made by hand",
       %{view: view, ctx: ctx} do
    pack!(ctx, "mine", [{"hat/crown.svg", @part}])
    refute has_element?(view, @dom <> "-shuffle")
    picker!(view, "hat")
    wear!(view, "cyfr:cap")
    swatch!(view, "#225588")

    worn = [avatar(ctx) | shuffle!(view, ctx, 24)]
    faces = for avatar <- worn, do: shown(ctx, avatar)
    for [was, now] <- Enum.chunk_every(faces, 2, 1, :discard), do: assert(now != was)
    assert has_element?(view, row_face(ctx))

    # Everything offered comes up, the person's own part too, and nothing else:
    # a recolour stays behind with the part it was given to.
    {:ok, offered} = Aqua.wardrobe(ctx, "web", nil)

    choices =
      Map.merge(
        Map.new(offered.slots, &{&1.slot, Enum.map(&1.offers, fn offer -> offer.ref end)}),
        %{"set" => ["cyfr"], "palette" => ["grey", "red"], "arcane" => offered.arcane.swatches}
      )

    assert "mine:crown" in choices["hat"]

    for avatar <- tl(worn), do: assert(Map.keys(avatar) == Map.keys(choices))

    for {key, values} <- choices do
      assert worn |> tl() |> Enum.map(& &1[key]) |> Enum.uniq() |> Enum.sort() ==
               Enum.sort(values)
    end

    # The controls show what was put on, and by hand it is the same avatar.
    last = avatar(ctx)

    for {slot, ref} <- Map.take(last, ~w(head eyes mark hat side)) do
      tab!(view, slot)
      assert has_element?(view, part(ref) <> ~s([aria-pressed="true"]))
    end

    view |> element(@dom <> "-start-over") |> render_click()

    for {slot, ref} <- Map.take(last, ~w(head eyes mark hat side)) do
      tab!(view, slot)
      wear!(view, ref)
    end

    tab!(view, "palette")
    swatch!(view, String.capitalize(last["palette"]), "palette")
    swatch!(view, last["arcane"], "arcane")
    assert avatar(ctx) == last
  end

  test "Shuffle passes over parts too large to draw together",
       %{view: view, ctx: ctx} do
    big = ~s(<svg viewBox="0 0 9 9"><path d="M0 0L#{String.duplicate("9 9 ", 2_000)}"/></svg>)
    pack!(ctx, "mine", for(slot <- ["hat", "mark", "side"], do: {slot <> "/big.svg", big}))
    picker!(view)
    worn = shuffle!(view, ctx, 24)
    for avatar <- worn, do: assert(shown(ctx, avatar) != nil)
    assert Enum.any?(worn, &("mine:big" in Map.values(&1)))
  end

  test "a set with nothing to choose between has no Shuffle", %{view: view, ctx: ctx} do
    solo!(ctx, [])
    picker!(view)
    assert has_element?(view, @dom <> "-shuffle")
    view |> element(@dom <> "-set") |> render_change(%{"set" => "solo"})
    assert has_element?(view, @dom <> "-tab-palette")
    refute has_element?(view, @dom <> "-shuffle")
  end

  test "a Shuffle that found no other face says so and writes nothing, and the next press finds one",
       %{view: view, ctx: ctx} do
    other = String.replace(@part, "336699", "112233")
    same = for n <- 1..12, do: {"hat/same-#{n}.svg", @part}
    solo!(ctx, [{"hat/other.svg", other} | same])
    picker!(view)
    view |> element(@dom <> "-set") |> render_change(%{"set" => "solo"})
    tab!(view, "hat")
    wear!(view, "solo:same-1")
    before = avatar(ctx)

    # A seed whose first press draws the same hat ten times, and its next not.
    assert shuffle!(view, ctx, 1, 4) == [before]
    assert has_element?(view, @notice, "Press Shuffle again: it found no new face.")
    view |> element(@dom <> "-shuffle") |> render_click()
    assert %{"hat" => "solo:other"} = avatar(ctx)
    refute has_element?(view, @notice)
  end

  test "a slot whose part is gone shows None as chosen, and the next choice leaves nothing of it in the file",
       %{view: view, ctx: ctx} do
    gone = %{"palette" => "red", "hat" => "cyfr:gone", "hat.main" => "#010203"}
    aqua!(ctx, "update", %{"name" => "web", "avatar" => gone})
    Prima.Test.Wait.wait_until(fn -> has_element?(view, row_face(ctx)) end, 3_000, "its face")
    picker!(view, "hat")

    assert has_element?(view, @dom <> ~s(-none[aria-pressed="true"]))
    refute has_element?(view, @dom <> ~s( button[phx-value-ref*=":"][aria-pressed="true"]))
    refute has_element?(view, @dom <> "-main")

    tab!(view, "mark")
    wear!(view, "cyfr:wires")
    assert %{"mark" => "cyfr:wires", "palette" => "red"} = avatar(ctx)
    refute Enum.any?(avatar(ctx), fn {key, _value} -> key =~ "hat" end)
  end

  test "the one light of the face has a row beside the coat's, which shows the colour it has until one is chosen",
       %{view: view, ctx: ctx} do
    picker!(view)
    pressed = @dom <> ~s(-arcane button[phx-value-of="arcane"][aria-pressed="true"])
    assert has_element?(view, @dom <> ~s( [role="group"][aria-label="Light"]))
    assert has_element?(view, pressed <> ~s([title="#00cc99"]))

    # Another choice does not choose it.
    swatch!(view, "Red", "palette")
    refute Map.has_key?(avatar(ctx), "arcane")
    swatch!(view, "#ffee00", "arcane")
    assert %{"arcane" => "#ffee00", "palette" => "red"} = avatar(ctx)
    assert has_element?(view, pressed <> ~s([title="#ffee00"]))

    view
    |> element(@dom <> "-arcane-own")
    |> render_change(%{"of" => "arcane", "colour" => "#abcdef"})

    assert %{"arcane" => "#abcdef"} = avatar(ctx)
  end

  test "a colour a browser never sends is refused where it is stored", %{view: view, ctx: ctx} do
    picker!(view)

    view
    |> element(@dom <> "-palette-own")
    |> render_change(%{"of" => "palette", "colour" => "red;background:url(x)"})

    assert has_element?(view, @notice, "Choose again: that was not saved.")
    assert avatar(ctx) == nil
  end

  test "a set with no swatches opens, a part's own colour still to choose", %{
    view: view,
    ctx: ctx
  } do
    pack!(ctx, "shell", [{"set.json", AvatarSet.record(%{swatches: []})}, {"hat/own.svg", @part}])
    picker!(view)
    view |> element(@dom <> "-set") |> render_change(%{"set" => "shell"})
    tab!(view, "hat")
    wear!(view, "shell:own")
    assert has_element?(view, @dom <> ~s(-main-own input[type="color"][value="#336699"]))
  end

  test "a person's own part is added from a file and worn as drawn, and Remove, asked first, takes it away",
       %{view: view, ctx: ctx, actor: actor} do
    picker!(view, "hat")
    wear!(view, "cyfr:cap")
    swatch!(view, "#225588")
    assert has_element?(view, @dom <> "-add", "Add your own")
    add!(view, "My Crown.svg", @part)

    # The cap's colour was the cap's.
    assert %{"hat" => "mine:my-crown"} = avatar(ctx)
    refute Map.has_key?(avatar(ctx), "hat.main")
    path = "aqua/scrolls/mine/skills/avatars/hat/my-crown.svg"
    assert {:ok, %{content: @part}} = Arca.Files.read(actor, path)

    # And chosen from the list it starts as drawn too.
    swatch!(view, "#225588")
    wear!(view, "cyfr:cap")
    wear!(view, "mine:my-crown")
    refute Map.has_key?(avatar(ctx), "hat.main")

    view |> element(@dom <> "-remove", "Remove My crown") |> render_click()
    assert ask_card(view).title =~ "Remove My crown?"
    assert {:ok, _still} = Arca.Files.read(actor, path)

    answer_ask(view)
    assert {:error, {:not_found, _, _}} = Arca.Files.read(actor, path)
    refute has_element?(view, part("mine:my-crown"))

    # A shipped part offers no Remove, and a file it did not offer is not removed.
    wear!(view, "cyfr:cap")
    refute has_element?(view, @dom <> "-remove")
    manifest = "aqua/scrolls/mine/skills/avatars/SKILL.md"
    view |> with_target(@dom) |> render_click("remove", %{"file" => manifest})
    assert {:ok, _} = Arca.Files.read(actor, manifest)
  end

  test "a part Aqua adds while the picker is open shows there, and an upload of its name is another part",
       %{view: view, ctx: ctx, actor: actor} do
    picker!(view, "hat")
    refute has_element?(view, part("mine:crown"))
    pack!(ctx, "mine", [{"hat/crown.svg", @part}])

    Prima.Test.Wait.wait_until(
      fn -> has_element?(view, part("mine:crown")) end,
      3_000,
      "the crown"
    )

    add!(view, "crown.svg", String.replace(@part, "336699", "112233"))
    assert %{"hat" => "mine:crown-2"} = avatar(ctx)

    assert {:ok, %{content: @part}} =
             Arca.Files.read(actor, "aqua/scrolls/mine/skills/avatars/hat/crown.svg")
  end

  test "parts of two packs whose names run together stay two on the page", %{view: view, ctx: ctx} do
    pack!(ctx, "art-fair", [{"hat/crown.svg", @part}])
    pack!(ctx, "art", [{"hat/fair-crown.svg", @part}])
    picker!(view, "hat")

    ids =
      view
      |> element(@dom)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[id]")
      |> LazyHTML.attribute("id")

    assert Enum.uniq(ids) == ids

    for ref <- ["art-fair:crown", "art:fair-crown"] do
      wear!(view, ref)
      assert %{"hat" => ^ref} = avatar(ctx)
    end
  end

  test "a file is refused in one sentence that says what to do, and nothing is kept of it or made for it",
       %{view: view, ctx: ctx} do
    picker!(view, "hat")

    for {name, bytes, says} <- [
          {"Bad hat.svg", ~s(<svg viewBox="0 0 9 9"><script>x</script></svg>),
           "Remove the script from Bad hat.svg."},
          {"photo.svg", <<0xFF, 0xD8, 0xFF, 0xE0>>, "Choose an SVG in place of photo.svg."}
        ] do
      add!(view, name, bytes)

      assert view
             |> element(@notice)
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.text()
             |> String.trim() == says
    end

    assert avatar(ctx) == nil
    assert {:error, :not_found} = Packs.skill(ctx, "mine:avatars")

    view
    |> file_input(@dom <> "-add", :part, [%{name: "a.svg", content: String.duplicate(" ", 9_000)}])
    |> render_upload("a.svg")

    assert has_element?(view, @notice, "Choose an SVG smaller than 8 KB.")
  end

  test "where the person's pack is a set itself, CYFR's says where their own goes", %{
    view: view,
    ctx: ctx
  } do
    pack!(ctx, "mine", [{"set.json", AvatarSet.record()}])
    picker!(view, "hat")
    refute has_element?(view, @dom <> "-add")
    assert has_element?(view, @dom, "Choose the set mine to add your own.")
    view |> element(@dom <> "-set") |> render_change(%{"set" => "mine"})
    tab!(view, "hat")
    add!(view, "crown.svg", @part)
    assert %{"set" => "mine", "hat" => "mine:crown"} = avatar(ctx)
  end

  test "parts too large together are said so, and the row keeps a whole face", %{
    view: view,
    ctx: ctx
  } do
    big = ~s(<svg viewBox="0 0 9 9"><path d="M0 0L#{String.duplicate("9 9 ", 2_000)}"/></svg>)
    pack!(ctx, "mine", for(slot <- ["hat", "eyes", "side"], do: {slot <> "/big.svg", big}))
    plain = face(ctx)
    picker!(view, "hat")
    worn = Map.new(["hat", "eyes", "side"], &{&1, "mine:big"})

    for {slot, ref} <- worn do
      tab!(view, slot)
      wear!(view, ref)
    end

    assert has_element?(view, @dom, "Take one part off: together they are too large to draw.")
    assert worn = Map.take(avatar(ctx), Map.keys(worn))
    assert map_size(worn) == 3
    assert face(ctx) == plain
    assert has_element?(view, ~s(#aqua-card-web img[src="#{plain}"]))
  end
end
