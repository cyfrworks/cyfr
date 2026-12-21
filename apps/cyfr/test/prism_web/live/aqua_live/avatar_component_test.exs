# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive.AvatarComponentTest do
  # A crew member's avatar on Aqua's page: its face on its row, and the
  # picker a person opens under it, which writes each choice to the
  # member's file, adds a part from a file of theirs by the door Aqua's
  # own writes take, and removes one of theirs.
  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.AquaPage, only: [tree!: 0]

  @part ~s(<svg viewBox="0 0 10 10"><rect x="0" y="0" width="10" height="10" fill="var\(--main, #336699\)"/></svg>)
  @dom "#aqua-avatar-web"

  setup %{conn: conn} do
    tree!()
    user = test_user()
    athanor = Sanctum.Test.People.athanor!(user.user_id)
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
    assert {:ok, [_ | _]} = Aqua.packs(ctx)

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "create", "name" => "web", "title" => "Web"})

    {view, _html} = mount_athanor(log_in_user(conn, user), "/aqua", athanor)
    {:ok, view: view, ctx: ctx, actor: Sanctum.Context.actor(ctx)}
  end

  defp picker!(view) do
    view |> element("#aqua-card-web-edit") |> render_click()
    view |> element(@dom <> "-toggle", "Change") |> render_click()
  end

  defp tab!(view, tab), do: view |> element(@dom <> "-tab-" <> tab) |> render_click()

  defp avatar(ctx) do
    {:ok, %{avatar: avatar}} = Aqua.Files.Agent.get(ctx, "web")
    avatar
  end

  defp add!(view, filename, bytes) do
    view
    |> file_input(@dom <> "-add", :part, [
      %{name: filename, content: bytes, type: "image/svg+xml"}
    ])
    |> render_upload(filename)
  end

  test "a row wears its member's face, an image and nothing else, and the picker opens only when pressed",
       %{view: view, ctx: ctx} do
    face = Aqua.faces(ctx, 48)["web"]
    assert has_element?(view, ~s(#aqua-card-web img[src="#{face}"]))
    refute has_element?(view, "#aqua-card-web svg:not(.icon) path")

    view |> element("#aqua-card-web-edit") |> render_click()
    refute has_element?(view, @dom <> "-tab-palette")
    view |> element(@dom <> "-toggle") |> render_click()
    assert has_element?(view, @dom <> ~s( [role="group"][aria-label="Fur"] button[title="Plum"]))
    assert avatar(ctx) == nil
  end

  test "each choice is written as it is pressed and keeps the rest, a colour of the person's own among them, and Start over takes it off",
       %{view: view, ctx: ctx} do
    picker!(view)
    {:ok, %{worn: worn}} = Aqua.wardrobe(ctx, "web", nil, nil)

    view |> element(@dom <> ~s( button[title="Plum"])) |> render_click()
    assert avatar(ctx) == Map.put(worn, "palette", "plum")

    tab!(view, "hat")
    view |> element(@dom <> "-part-cyfr-scholar-beret") |> render_click()

    view
    |> element(@dom <> "-main-own")
    |> render_change(%{"key" => "hat.main", "value" => "#abcdef"})

    assert %{"hat" => "cyfr:scholar-beret", "hat.main" => "#abcdef", "palette" => "plum"} =
             avatar(ctx)

    face = Aqua.faces(ctx, 48)["web"]
    assert has_element?(view, ~s(#aqua-card-web img)) and render(view) =~ face

    # Nothing in the slot, and its colours with it.
    view |> element(@dom <> "-none") |> render_click()
    refute Map.has_key?(avatar(ctx), "hat") or Map.has_key?(avatar(ctx), "hat.main")

    view |> element(@dom <> "-start-over") |> render_click()
    assert avatar(ctx) == nil
    refute has_element?(view, @dom <> "-start-over")
  end

  test "a colour a browser never sends is refused where it is stored", %{view: view, ctx: ctx} do
    picker!(view)

    view
    |> element(@dom <> "-palette-own")
    |> render_change(%{"key" => "palette", "value" => "red;background:url(x)"})

    assert has_element?(view, @dom <> ~s( [data-test="notice"]), "each colour as '#rrggbb'")
    assert avatar(ctx) == nil
  end

  test "a person's own part is added from a file and worn, and Remove, asked first, takes it away",
       %{view: view, ctx: ctx, actor: actor} do
    picker!(view)
    tab!(view, "hat")
    add!(view, "My Crown.svg", @part)

    assert %{"hat" => "mine:my-crown"} = avatar(ctx)
    path = "aqua/scrolls/mine/skills/avatars/hat/my-crown.svg"
    assert {:ok, %{content: @part}} = Arca.Files.read(actor, path)

    # The same name again is another part, never written over the first.
    add!(view, "My Crown.svg", String.replace(@part, "336699", "112233"))
    assert %{"hat" => "mine:my-crown-2"} = avatar(ctx)
    assert {:ok, %{content: @part}} = Arca.Files.read(actor, path)

    view |> element(@dom <> "-part-mine-my-crown") |> render_click()
    view |> element(@dom <> "-remove", "Remove My crown") |> render_click()
    assert ask_card(view).title =~ "Remove My crown?"
    assert {:ok, _still} = Arca.Files.read(actor, path)

    answer_ask(view)
    assert {:error, {:not_found, _, _}} = Arca.Files.read(actor, path)
    refute has_element?(view, @dom <> "-part-mine-my-crown")

    # A shipped part offers no Remove, and a file it did not offer is not removed.
    view |> element(@dom <> "-part-cyfr-scholar-beret") |> render_click()
    refute has_element?(view, @dom <> "-remove")

    view
    |> with_target(@dom)
    |> render_click("remove", %{"file" => "aqua/scrolls/mine/skills/avatars/SKILL.md"})

    assert {:ok, _} = Arca.Files.read(actor, "aqua/scrolls/mine/skills/avatars/SKILL.md")
  end

  test "a file that is more than drawing is refused in its own words, and nothing is kept",
       %{view: view, ctx: ctx, actor: actor} do
    picker!(view)
    tab!(view, "hat")

    for {name, bytes, words} <- [
          {"bad.svg", ~s(<svg viewBox="0 0 9 9"><script>x</script></svg>),
           "`bad.svg` holds a script"},
          {"photo.svg", <<0xFF, 0xD8, 0xFF, 0xE0>>, "`photo.svg` is not an SVG drawing"}
        ] do
      add!(view, name, bytes)
      assert has_element?(view, @dom <> ~s( [data-test="notice"]), words)
    end

    assert {:error, _} =
             Arca.Files.read(actor, "aqua/scrolls/mine/skills/avatars/hat/bad.svg")

    assert avatar(ctx) == nil
  end
end
