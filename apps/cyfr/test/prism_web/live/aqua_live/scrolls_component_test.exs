# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive.ScrollsComponentTest do
  # The Scrolls group of the Aqua page as a view of `aqua/scrolls/`: its
  # buttons make the writes Files makes there, bringing a pack in shows the
  # one sheet first and keeps exactly what it showed, and every card reads
  # in one column at narrow width with its actions in one menu.
  use PrismWeb.ConnCase, async: false

  alias Aqua.Files.PackArchive

  setup %{conn: conn} do
    test_path = Path.join(System.tmp_dir!(), "scrolls_page_#{:rand.uniform(1_000_000)}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    on_exit(fn -> File.rm_rf(test_path) end)

    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
    {:ok, conn: conn, ctx: ctx, athanor: athanor, actor: Sanctum.Context.actor(ctx)}
  end

  defp section(view), do: with_target(view, "#aqua-scrolls-section")

  defp settled(fun, label), do: Prima.Test.Wait.wait_until(fun, 2_000, label)

  defp upload!(view, filename, bytes) do
    input = file_input(view, "#aqua-bring-form", :pack, [%{name: filename, content: bytes}])
    render_upload(input, filename)
    view |> form("#aqua-bring-form") |> render_submit()
  end

  defp servers_pack do
    PackArchive.tar_gz([
      {"srv/.claude-plugin/plugin.json",
       ~s({"name": "srv", "mcpServers": [{"inline-one": {"command": "a"}}, "./servers.json"]}),
       false},
      {"srv/servers.json", ~s({"mcpServers": {"from-file": {"command": "b"}}}), false},
      {"srv/.mcp.json", ~s({"mcpServers": {"dot-mcp": {"command": "c"}}}), false},
      {"srv/skills/look/SKILL.md", "---\nname: look\ndescription: d\n---\n\nLook.\n", false},
      {"srv/skills/how/SKILL.md",
       "---\nname: how\ndescription: d\ndisable-model-invocation: true\n---\n\nAsk.\n", false},
      {"srv/skills/look/run.sh", "#!/bin/sh\n", true}
    ])
  end

  test "bringing a pack in shows the sheet's sentence and each server of all three ways, and Bring in keeps the digest agreed to",
       %{conn: conn, ctx: ctx, actor: actor} do
    {view, _html} = mount_athanor(conn, "/aqua/tools")
    upload!(view, "srv.tar.gz", servers_pack())

    sheet = view |> element("#aqua-pack-sheet") |> render()

    # The act of trust's sentence, word for word as the plan writes it.
    trust =
      "Its scripts and hooks run in your programs' sessions with each program's own access: " <>
        "its sign-in, any value from your Vault you gave that program, its folder's files, " <>
        "and its network, this CYFR's approved private hosts among it. Switching the pack " <>
        "off takes it out of your programs at their next start, and undoes nothing it " <>
        "already did. Bring in only packs you trust."

    assert sheet =~ trust |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

    servers = view |> element("#aqua-sheet-servers") |> render()
    for name <- ["inline-one", "from-file", "dot-mcp"], do: assert(servers =~ name)

    {:ok, shown} = Aqua.Files.Packs.sheet(ctx, servers_pack(), "srv.tar.gz")
    view |> element("#aqua-sheet-confirm") |> render_click()

    settled(fn -> has_element?(view, "#aqua-pack-srv") end, "the brought pack's card")
    {:ok, raw} = Arca.get(actor, ~w(aqua scrolls srv .cyfr-pack.json))
    assert {:ok, %{origin: "brought", agreed: agreed}} = Aqua.Files.Packs.decode_record(raw)
    assert agreed == shown.agreed

    # A scroll its author kept from the model is marked so on the card,
    # which a bring-in leaves open.
    assert view |> element("#aqua-scroll-kept-srv-how") |> render() =~ "used when named"
    refute has_element?(view, "#aqua-scroll-kept-srv-look")

    # Opening a scroll shows its files, the one that runs marked so, and a
    # brought pack's scroll offers Copy to my pack, never Edit.
    view |> section() |> render_click("scroll_open", %{"pack" => "srv", "folder" => "look"})
    assert view |> element("#aqua-scroll-open") |> render() =~ "run.sh"
    assert view |> element("#aqua-scroll-open") |> render() =~ "runs"
    refute has_element?(view, "#aqua-scroll-open button[phx-click=scroll_edit]")

    view |> element("#aqua-scroll-open button[phx-click=scroll_copy]") |> render_click()
    assert {:ok, %{name: "mine:look"}} = Aqua.skill(ctx, "mine:look")
  end

  # Bring in is pressed on the sheet, so its refusal is drawn there, beside
  # the button, never at the top of the section above the sheet.
  test "a refused Bring in says why inside the sheet where it was pressed",
       %{conn: conn, actor: actor} do
    {view, _html} = mount_athanor(conn, "/aqua/tools")
    upload!(view, "srv.tar.gz", servers_pack())

    # Another writer holds the unit the pack lands in.
    {:ok, _held} = Arca.StorageUnits.register_draft(actor, "aqua", "scrolls/srv", "wrt_other")

    view |> element("#aqua-sheet-confirm") |> render_click()

    said = ~s(#aqua-pack-sheet [data-test="bring-said"][role="alert"])
    settled(fn -> has_element?(view, said) end, "the refusal in the sheet")

    assert view |> element(said) |> render() =~
             "Could not bring it in: Another write to this unit is running now"

    # Said once, there: the section's own notice above the sheet is empty.
    refute has_element?(view, ~s(#aqua-scrolls-section > div[role="alert"]))
  end

  # A second view's sheet, pressed after the first view brought the same
  # pack in, says in the sheet that the pack changed, not above it.
  test "a pack changed since its sheet was shown is said in the sheet", %{conn: conn} do
    {first, _html} = mount_athanor(conn, "/aqua/tools")
    {second, _html} = mount_athanor(conn, "/aqua/tools")
    for view <- [first, second], do: upload!(view, "srv.tar.gz", servers_pack())

    first |> element("#aqua-sheet-confirm") |> render_click()
    settled(fn -> has_element?(first, "#aqua-pack-srv") end, "the first view's pack")

    second |> element("#aqua-sheet-confirm") |> render_click()

    assert second
           |> element(~s(#aqua-pack-sheet [data-test="bring-said"][role="alert"]))
           |> render() =~
             "The pack changed since the sheet was shown"

    refute has_element?(second, ~s(#aqua-scrolls-section > div[role="alert"]))
  end

  # The browser keeps the group's open or closed as the person left it, so
  # the sheet, once drawn, opens its group itself and takes focus, which
  # also scrolls it into view: an offer's Read its sheet lands with the
  # sheet in sight. The commands name the group that holds the sheet.
  test "the sheet opens its group and takes focus when it is drawn", %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/aqua/tools")
    upload!(view, "srv.tar.gz", servers_pack())

    sheet =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#aqua-pack-sheet")

    assert LazyHTML.attribute(sheet, "tabindex") == ["-1"]
    [mounted] = LazyHTML.attribute(sheet, "phx-mounted")

    assert [["set_attr", %{"attr" => ["open", _], "to" => group}], ["focus", focus]] =
             Jason.decode!(mounted)

    # Focus is the sheet's own, and the group named is the sheet's.
    assert focus == %{}
    assert group == "#aqua-scrolls"
    assert has_element?(view, "details#aqua-scrolls #aqua-pack-sheet")
  end

  test "a brought pack's update is a newer file, and a long name wraps beside its switch",
       %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/aqua/tools")
    upload!(view, "srv.tar.gz", servers_pack())
    view |> element("#aqua-sheet-confirm") |> render_click()
    settled(fn -> has_element?(view, "#aqua-pack-srv") end, "the brought pack's card")

    menu = view |> element("#aqua-pack-menu-srv") |> render()
    assert menu =~ "Add a newer file"
    refute menu =~ "Check for an update"

    [class] =
      view
      |> element("#aqua-pack-srv")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="pack-name"]))
      |> LazyHTML.attribute("class")

    assert "wrap-anywhere" in String.split(class)
  end

  test "a name taken while the New pack form was open is refused at Save", %{
    conn: conn,
    ctx: ctx,
    actor: actor
  } do
    {view, _} = mount_athanor(conn, "/aqua/tools")
    view |> section() |> render_click("pack_new", %{})

    assert {:ok, _} =
             Arca.Files.write(
               actor,
               "aqua/scrolls/garden/skills/tulips/SKILL.md",
               "---\nname: tulips\ndescription: d\n---\n\nmade in Files\n"
             )

    view
    |> form("#aqua-scroll-editor", %{
      "pack" => "garden",
      "scroll" => "roses",
      "description" => "d",
      "content" => "r"
    })
    |> render_submit()

    assert {:error, :not_found} = Aqua.skill(ctx, "garden:roses")
  end

  test "a declaration the sheet cannot read is named by its key, never left out", %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/aqua/tools")

    upload!(
      view,
      "odd.tar.gz",
      PackArchive.tar_gz([
        {"odd/.claude-plugin/plugin.json",
         ~s({"name": "odd", "hooks": 5, "mcpServers": "./server.mcpb"}), false},
        {"odd/server.mcpb", "bundle", false},
        {"odd/skills/one/SKILL.md", "---\nname: one\ndescription: d\n---\n\nOne.\n", false}
      ])
    )

    sheet = view |> element("#aqua-pack-sheet") |> render()
    assert sheet =~ "This pack declares hooks CYFR could not read."
    assert sheet =~ "This pack declares mcpServers CYFR could not read."
  end

  test "New pack is one act, refused under cyfr or a name already here; New scroll and Edit write the scroll, Delete goes through its owner, Remove is the Files write",
       %{conn: conn, ctx: ctx, actor: actor} do
    {view, _html} = mount_athanor(conn, "/aqua/tools")

    # One act: a pack's name and its first scroll's name.
    view |> section() |> render_click("pack_new", %{})

    view
    |> form("#aqua-scroll-editor", %{
      "pack" => "garden",
      "scroll" => "roses",
      "description" => "How the roses are kept",
      "content" => "Prune in March."
    })
    |> render_submit()

    settled(fn -> has_element?(view, "#aqua-pack-garden") end, "the new pack's card")
    {:ok, raw} = Arca.get(actor, ~w(aqua scrolls garden .cyfr-pack.json))
    assert {:ok, %{origin: "own", on: true}} = Aqua.Files.Packs.decode_record(raw)
    assert {:ok, %{body: "Prune in March."}} = Aqua.skill(ctx, "garden:roses")

    for {name, says} <- [
          {"garden", "already here"},
          {"cyfr", "already here"},
          {"-x", "letters, digits"}
        ] do
      view |> section() |> render_click("pack_new", %{})

      html =
        view
        |> form("#aqua-scroll-editor", %{
          "pack" => name,
          "scroll" => "more",
          "description" => "d",
          "content" => "c"
        })
        |> render_submit()

      assert html =~ says
      view |> section() |> render_click("editor_cancel", %{})
    end

    assert {:error, :not_found} = Aqua.skill(ctx, "garden:more")

    # New scroll and Edit in a pack of the person's own.
    view |> section() |> render_click("scroll_new", %{"pack" => "garden"})

    view
    |> form("#aqua-scroll-editor", %{
      "scroll" => "ivy",
      "description" => "d",
      "content" => "Climb."
    })
    |> render_submit()

    assert {:ok, %{body: "Climb."}} = Aqua.skill(ctx, "garden:ivy")

    view |> section() |> render_click("scroll_open", %{"pack" => "garden", "folder" => "ivy"})
    view |> section() |> render_click("scroll_edit", %{})

    view
    |> form("#aqua-scroll-editor", %{"description" => "d", "content" => "Climb higher."})
    |> render_submit()

    assert {:ok, %{body: "Climb higher."}} = Aqua.skill(ctx, "garden:ivy")

    # Delete: asked first in the owner's words, then `aqua.skill_delete`
    # takes the scroll by its name and says what it removed.
    view |> section() |> render_click("scroll_open", %{"pack" => "garden", "folder" => "ivy"})
    view |> element("#aqua-scroll-open button[phx-click=ask_scroll_delete]") |> render_click()

    assert ask_card(view) == %{
             title: "Delete the scroll garden:ivy?",
             sentence: "It cannot be brought back.",
             label: "Delete"
           }

    assert {:ok, %{body: "Climb higher."}} = Aqua.skill(ctx, "garden:ivy")
    answer_ask(view)
    # The act runs once the section has the answer; the open scroll then closes.
    refute has_element?(view, "#aqua-scroll-open")
    assert render(view) =~ "Deleted the scroll garden:ivy."
    assert {:ok, []} = Arca.list_typed(actor, ~w(aqua scrolls garden skills ivy))
    assert {:error, :not_found} = Aqua.skill(ctx, "garden:ivy")

    # Remove: the pack's folder goes; CYFR's own refuses.
    view |> section() |> render_click("pack_remove", %{"pack" => "garden"})
    assert {:ok, []} = Arca.list_typed(actor, ~w(aqua scrolls garden))

    assert view |> section() |> render_click("pack_remove", %{"pack" => "cyfr"}) =~
             "cannot be deleted"

    assert {:ok, %{name: "cyfr:research"}} = Aqua.skill(ctx, "cyfr:research")
  end

  @tag :astra
  test "S78 the first scroll appears in an empty mine pack", %{conn: conn, ctx: ctx} do
    :ok = Aqua.Files.Packs.settle(ctx, fill: true)
    {view, _} = mount_athanor(conn, "/aqua/tools")
    settled(fn -> has_element?(view, "#aqua-pack-mine", "0 scrolls") end, "empty mine")

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "skill_create",
        "name" => "mine:studio-standup",
        "description" => "Status",
        "content" => "Standup."
      })

    settled(fn -> has_element?(view, "#aqua-pack-mine", "1 scroll") end, "new scroll")
    view |> section() |> render_click("pack_open", %{"pack" => "mine"})
    assert has_element?(view, "#aqua-pack-mine", "studio-standup")
  end

  @tag :astra
  test "S78 one switch should not cause two extra status calls", %{conn: conn, ctx: ctx} do
    :ok = Aqua.Files.Packs.settle(ctx, fill: true)
    {view, _} = mount_athanor(conn, "/aqua/tools")
    settled(fn -> has_element?(view, "#aqua-pack-mine", "0 scrolls") end, "empty mine")

    statuses = fn ->
      {:ok, calls} = Sanctum.CallLog.list(ctx, tool: "aqua")
      Enum.count(calls, &(&1.action == "status"))
    end

    before = statuses.()
    view |> section() |> render_click("pack_switch", %{"pack" => "mine", "on" => "false"})
    assert has_element?(view, "#aqua-pack-mine [role=switch][aria-checked=false]")
    render(view)
    assert statuses.() - before <= 1
  end

  # Bring in commits through the packs' one door and is heard in a second
  # tab; a write into a pack through Files is another owner's and is not
  # (a limit, named in the pull request): the second tab shows it at its
  # next reload.
  test "a second tab hears Bring in, and not a write into a pack through Files",
       %{conn: conn, ctx: ctx, actor: actor} do
    :ok = Aqua.Files.Packs.settle(ctx, fill: true)
    {one, _} = mount_athanor(conn, "/aqua/tools")
    {two, _} = mount_athanor(conn, "/aqua/tools")
    settled(fn -> has_element?(two, "#aqua-pack-mine", "0 scrolls") end, "empty mine")
    upload!(one, "srv.tar.gz", servers_pack())
    one |> element("#aqua-sheet-confirm") |> render_click()
    settled(fn -> has_element?(one, "#aqua-pack-srv") end, "brought pack")
    settled(fn -> has_element?(two, "#aqua-pack-srv") end, "the second tab hears it")

    {:ok, _} =
      Arca.Files.write(
        actor,
        "aqua/scrolls/mine/skills/ivy/SKILL.md",
        "---\nname: ivy\ndescription: d\n---\n\nClimb.\n"
      )

    assert {:ok, _} = Aqua.skill(ctx, "mine:ivy")
    {fresh, _} = mount_athanor(conn, "/aqua/tools")
    assert has_element?(fresh, "#aqua-pack-mine", "1 scroll")
    assert has_element?(two, "#aqua-pack-mine", "0 scrolls")
  end

  # A scroll Aqua writes while the page is open shows there at once: the
  # page hears the write, with no reload (the walk's S78).
  test "a scroll written while the page is open shows in its pack without a reload",
       %{conn: conn, ctx: ctx} do
    create = fn name ->
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "skill_create",
          "name" => "mine:" <> name,
          "description" => "Climb walls",
          "content" => "Climb."
        })
    end

    create.("ivy")
    {view, _html} = mount_athanor(conn, "/aqua/tools")
    mine = "#aqua-pack-mine"
    settled(fn -> has_element?(view, mine, "1 scroll") end, "mine read, with ivy")

    create.("fern")
    settled(fn -> has_element?(view, mine, "2 scrolls") end, "mine read again, with fern")
  end

  # Aqua changed the scroll open on the page and its view kept the old
  # body until it was closed and opened again (the walk's N1). The view
  # and an open Edit's scroll read again on the notice that reads the
  # packs, one read of a scroll that is both; the Edit keeps what is in
  # it and says what is so of its scroll.
  describe "a scroll changed while it is open" do
    @changed "This scroll changed since you opened it. A save from this form is refused " <>
               "and shows the scroll as it is now."

    setup %{conn: conn, ctx: ctx} do
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "skill_create",
          "name" => "mine:ivy",
          "description" => "Climb walls",
          "content" => "Climb."
        })

      {view, _html} = mount_athanor(conn, "/aqua/tools")
      open_scroll!(view, "ivy")
      {:ok, view: view}
    end

    test "the open view reads Aqua's write, and an open Edit keeps its fields and says so",
         %{ctx: ctx, view: view} do
      aqua_writes!(ctx, view, "Climb higher.", &shows?(&1, "Climb higher."))
      edit_scroll!(view)
      fields = editor_fields(view)
      assert note(view) == nil

      aqua_writes!(ctx, view, "Climb highest.", &shows?(&1, "Climb highest."))
      assert view |> element("#aqua-scroll-open pre") |> render() =~ "Climb highest."
      assert note(view) == @changed
      # The fields stand where they stood, with what they held: the page
      # patched while the person types keeps the same fields, and what is
      # typed in them is the browser's to keep, in the field the cursor is
      # not in too (the LiveView client leaves an ignored element alone).
      assert editor_fields(view) == fields

      for field <- ["input[name=description]", "textarea[name=content]"] do
        assert has_element?(view, ~s(#aqua-scroll-editor #{field}[phx-update="ignore"]))
      end

      # As the note says: refused, and the form then shows the scroll.
      view
      |> form("#aqua-scroll-editor", %{"description" => "Climb walls", "content" => "Mine."})
      |> render_submit()

      assert {:ok, %{body: "Climb highest."}} = Aqua.skill(ctx, "mine:ivy")
      assert view |> element("#aqua-scroll-editor textarea") |> render() =~ "Climb highest."
    end

    test "a scroll put back to the revision the Edit opened on says nothing, and its save lands",
         %{ctx: ctx, view: view} do
      edit_scroll!(view)
      aqua_writes!(ctx, view, "Climb higher.", &shows?(&1, "Climb higher."))
      assert note(view) == @changed

      aqua_writes!(ctx, view, "Climb.", &(note(&1) == nil))
      assert note(view) == nil

      view
      |> form("#aqua-scroll-editor", %{"description" => "Climb walls", "content" => "Mine."})
      |> render_submit()

      assert {:ok, %{body: "Mine."}} = Aqua.skill(ctx, "mine:ivy")
    end

    test "an Edit whose view was closed hears the change too", %{ctx: ctx, view: view} do
      edit_scroll!(view)
      view |> element("#aqua-scroll-open button[phx-click=scroll_close]") |> render_click()
      refute has_element?(view, "#aqua-scroll-open")

      {:ok, %{content_digest: read}} = Aqua.skill(ctx, "mine:ivy")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "skill_update",
          "name" => "mine:ivy",
          "content" => "Climb higher.",
          "expected_digest" => read
        })

      settled(fn -> note(view) == @changed end, "the Edit's note")
    end

    test "a scroll removed while its Edit is open is said, and its save is refused with the words kept",
         %{ctx: ctx, view: view} do
      edit_scroll!(view)
      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "skill_delete", "name" => "mine:ivy"})

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "skill_create",
          "name" => "mine:fern",
          "description" => "Ferns",
          "content" => "Grow."
        })

      settled(fn -> not has_element?(view, "#aqua-scroll-open") end, "the view closed")

      assert note(view) ==
               "This scroll was removed since you opened it, so a save from this form is " <>
                 "refused. Your words stay here to copy."

      view
      |> form("#aqua-scroll-editor", %{"description" => "Climb walls", "content" => "Mine."})
      |> render_submit()

      assert render(view) =~ "Could not keep that scroll: Scroll not found: mine:ivy"
      assert has_element?(view, "#aqua-scroll-editor")
      assert {:error, :not_found} = Aqua.skill(ctx, "mine:ivy")
    end

    test "a view and an Edit of one scroll are one read of it per notice",
         %{ctx: ctx, view: view} do
      edit_scroll!(view)
      target = {Aqua, :scroll_view, 3}
      on_exit(fn -> :erlang.trace_pattern(target, false, [:global]) end)
      1 = :erlang.trace_pattern(target, true, [:global])
      1 = :erlang.trace(view.pid, true, [:call, {:tracer, self()}])

      aqua_writes!(ctx, view, "Climb higher.", &shows?(&1, "Climb higher."))
      assert_receive {:trace, _, :call, {Aqua, :scroll_view, _}}, 2_000
      refute_receive {:trace, _, :call, {Aqua, :scroll_view, _}}, 200
    end
  end

  # The editor form's children up to its body, each by its tag and id,
  # and what its fields hold: a patch keeps a field, and what the person
  # typed in it, only where the new page has it at the same place.
  defp editor_fields(view) do
    [{"form", _attrs, children}] =
      view
      |> element("#aqua-scroll-editor")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.to_tree()

    {before, [body | _]} =
      children |> Enum.filter(&is_tuple/1) |> Enum.split_while(&(elem(&1, 0) != "textarea"))

    Enum.map(before ++ [body], fn {tag, attrs, _} = child ->
      {tag, List.keyfind(attrs, "id", 0), List.keyfind(attrs, "value", 0),
       [child] |> LazyHTML.from_tree() |> LazyHTML.text()}
    end)
  end

  # Aqua's write of mine:ivy, over the revision it read, and the page
  # once `heard` holds of it.
  defp aqua_writes!(ctx, view, content, heard) do
    {:ok, %{content_digest: read}} = Aqua.skill(ctx, "mine:ivy")

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "skill_update",
        "name" => "mine:ivy",
        "content" => content,
        "expected_digest" => read
      })

    settled(fn -> heard.(view) end, "the notice heard")
  end

  defp shows?(view, body), do: has_element?(view, "#aqua-scroll-open pre", body)

  # What the open Edit says of its scroll, from one render; nil for nothing.
  defp note(view) do
    found =
      view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#aqua-scroll-editor-note")

    if Enum.empty?(found), do: nil, else: found |> LazyHTML.text() |> String.trim()
  end

  # A scroll edited in two windows of one person: the second Save wrote
  # over the first with no word (the walk's S29). Each window saves
  # against what it opened; the later one is refused, says so and shows
  # the scroll as it is, and a reload of the section meanwhile does not
  # move what the open form saves against.
  test "a scroll saved in two windows refuses the later save and shows the scroll as it is",
       %{conn: conn, ctx: ctx} do
    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "skill_create",
        "name" => "mine:ivy",
        "description" => "Old line",
        "content" => "Climb."
      })

    {one, _html} = mount_athanor(conn, "/aqua/tools")
    {two, _html} = mount_athanor(conn, "/aqua/tools")

    for view <- [one, two] do
      open_scroll!(view, "ivy")
      edit_scroll!(view)
    end

    one
    |> form("#aqua-scroll-editor", %{"description" => "Old line", "content" => "Window one."})
    |> render_submit()

    assert render(one) =~ "Kept the scroll mine:ivy."
    send(two.pid, {:refresh, :skills})

    two
    |> form("#aqua-scroll-editor", %{"description" => "Old line", "content" => "Window two."})
    |> render_submit()

    assert render(two) =~
             "This scroll changed since you opened it. The form now shows it as it is; " <>
               "make your change again."

    refute render(two) =~ "Kept the scroll mine:ivy."
    assert two |> element("#aqua-scroll-editor textarea") |> render() =~ "Window one."
    assert {:ok, %{body: "Window one."}} = Aqua.skill(ctx, "mine:ivy")

    # Made again on what it now holds, the save lands.
    two
    |> form("#aqua-scroll-editor", %{"description" => "Old line", "content" => "Both windows."})
    |> render_submit()

    assert {:ok, %{body: "Both windows."}} = Aqua.skill(ctx, "mine:ivy")
  end

  # A save sends only the fields the person changed, with the revision it
  # opened: a field left as it was is never written back.
  test "a save sends only the field the person changed, with the revision it opened",
       %{conn: conn, ctx: ctx} do
    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "skill_create",
        "name" => "mine:ivy",
        "description" => "Old",
        "content" => "Climb."
      })

    {:ok, %{content_digest: read}} = Aqua.skill(ctx, "mine:ivy")
    {view, _html} = mount_athanor(conn, "/aqua/tools")
    open_scroll!(view, "ivy")
    edit_scroll!(view)

    target = {Sanctum.Gate, :call_external, 3}
    on_exit(fn -> :erlang.trace_pattern(target, false, [:global]) end)
    1 = :erlang.trace_pattern(target, true, [:global])
    1 = :erlang.trace(view.pid, true, [:call, {:tracer, self()}])

    view
    |> form("#aqua-scroll-editor", %{"description" => "Old", "content" => "Up."})
    |> render_submit()

    assert_receive {:trace, _, :call,
                    {Sanctum.Gate, :call_external,
                     ["aqua", _, %{"action" => "skill_update"} = args]}},
                   3_000

    assert args == %{
             "action" => "skill_update",
             "name" => "mine:ivy",
             "content" => "Up.",
             "expected_digest" => read
           }
  end

  # The save resolved the scroll by its name again: an earlier scroll of
  # the name added after the editor opened, byte for byte the same, was
  # written in its place and the save said it was kept. The save is about
  # the scroll it opened; the form then shows the one its name now names,
  # and a save made again on it lands there.
  test "a save after an earlier scroll of its name was added is refused, and lands on that one made again",
       %{conn: conn, ctx: ctx, actor: actor} do
    ivy!(actor, "bbb", "Old body")
    {view, _html} = mount_athanor(conn, "/aqua/tools")
    open_scroll!(view, "bbb")
    edit_scroll!(view)
    ivy!(actor, "aaa", "Old body")

    view
    |> form("#aqua-scroll-editor", %{"description" => "Old", "content" => "My change"})
    |> render_submit()

    assert render(view) =~ "This scroll changed since you opened it."
    assert {:ok, %{body: "Old body"}} = Aqua.scroll_view(ctx, "mine", "aaa")
    assert {:ok, %{body: "Old body"}} = Aqua.scroll_view(ctx, "mine", "bbb")

    view
    |> form("#aqua-scroll-editor", %{"description" => "Old", "content" => "My change again"})
    |> render_submit()

    assert {:ok, %{body: "My change again"}} = Aqua.scroll_view(ctx, "mine", "aaa")
    assert {:ok, %{body: "Old body"}} = Aqua.scroll_view(ctx, "mine", "bbb")
  end

  defp ivy!(actor, folder, body, extra \\ "") do
    {:ok, _} =
      Arca.Files.write(
        actor,
        "aqua/scrolls/mine/skills/#{folder}/SKILL.md",
        "---\nname: ivy\ndescription: Old\ndisable-model-invocation: true\n" <>
          extra <> "---\n\n" <> body <> "\n"
      )
  end

  defp open_scroll!(view, folder),
    do: view |> section() |> render_click("scroll_open", %{"pack" => "mine", "folder" => folder})

  defp edit_scroll!(view),
    do: view |> element("#aqua-scroll-open button[phx-click=scroll_edit]") |> render_click()

  # Editing the second of two scrolls named ivy wrote the first, which
  # its name names to the owner.
  test "a scroll an earlier one shadows offers no Edit and says why", %{
    conn: conn,
    actor: actor,
    ctx: ctx
  } do
    ivy!(actor, "aaa", "First.")
    ivy!(actor, "bbb", "Second.")
    {view, _html} = mount_athanor(conn, "/aqua/tools")
    open_scroll!(view, "bbb")

    assert {:ok, %{shadowed: true}} = Aqua.scroll_view(ctx, "mine", "bbb")
    refute has_element?(view, "#aqua-scroll-open button[phx-click=ask_scroll_delete]")
    refute has_element?(view, "#aqua-scroll-open button[phx-click=scroll_edit]")

    assert has_element?(
             view,
             "#aqua-scroll-open",
             "Another scroll of that name comes first; Files can still remove it."
           )

    view |> section() |> render_click("scroll_edit", %{})
    refute has_element?(view, "#aqua-scroll-editor")
    assert {:ok, %{body: "First."}} = Aqua.scroll_view(ctx, "mine", "aaa")
  end

  # The rewrite kept name, description and body alone, so an unchanged
  # save dropped disable-model-invocation and the scroll went to the index.
  test "a save keeps every manifest field the form does not show", %{
    conn: conn,
    actor: actor,
    ctx: ctx
  } do
    ivy!(actor, "ivy", "Body.", "license: MIT\n")
    {view, _html} = mount_athanor(conn, "/aqua/tools")
    open_scroll!(view, "ivy")
    edit_scroll!(view)
    assert {:ok, %{kept: true}} = Aqua.scroll_view(ctx, "mine", "ivy")

    view
    |> form("#aqua-scroll-editor", %{"description" => "New", "content" => "Body."})
    |> render_submit()

    assert {:ok, %{kept: true, description: "New"}} = Aqua.scroll_view(ctx, "mine", "ivy")
    {:ok, %{content: manifest}} = Arca.Files.read(actor, "aqua/scrolls/mine/skills/ivy/SKILL.md")
    {:ok, meta, "Body."} = Aqua.Files.Agent.parse_frontmatter(manifest)
    assert %{"disable-model-invocation" => true, "license" => "MIT"} = meta
  end

  # The textarea gives a CRLF body back as LF: an untouched body read as
  # changed and was written back with its line ends changed.
  test "an untouched body the browser sent back with LF line ends is not written",
       %{conn: conn, ctx: ctx} do
    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "skill_create",
        "name" => "mine:ivy",
        "description" => "Old",
        "content" => "First.\r\nSecond."
      })

    {view, _html} = mount_athanor(conn, "/aqua/tools")
    open_scroll!(view, "ivy")
    edit_scroll!(view)
    assert {:ok, %{body: "First.\r\nSecond."}} = Aqua.skill(ctx, "mine:ivy")

    view
    |> form("#aqua-scroll-editor", %{"description" => "New", "content" => "First.\nSecond."})
    |> render_submit()

    assert {:ok, %{body: "First.\r\nSecond.", description: "New"}} =
             Aqua.skill(ctx, "mine:ivy")
  end

  # Edit after a save opened on the scroll as it was before the save.
  test "Edit after a save opens on what was saved", %{conn: conn, ctx: ctx} do
    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "skill_create",
        "name" => "mine:ivy",
        "description" => "Old",
        "content" => "Climb."
      })

    {view, _html} = mount_athanor(conn, "/aqua/tools")
    open_scroll!(view, "ivy")
    edit_scroll!(view)

    view
    |> form("#aqua-scroll-editor", %{"description" => "Fresh", "content" => "Climb higher."})
    |> render_submit()

    assert {:ok, %{description: "Fresh", body: "Climb higher."}} = Aqua.skill(ctx, "mine:ivy")
    edit_scroll!(view)
    assert has_element?(view, "#aqua-scroll-editor input[name=description][value=Fresh]")
    assert has_element?(view, "#aqua-scroll-editor textarea", "Climb higher.")
  end

  # Delete names the scroll to its owner: a folder whose scroll took
  # another name before the press is not the scroll the card named.
  test "a Delete whose folder's scroll was renamed before the press leaves the folder",
       %{conn: conn, actor: actor} do
    {:ok, _} =
      Arca.Files.write(
        actor,
        "aqua/scrolls/mine/skills/fern/SKILL.md",
        "---\nname: ivy\ndescription: d\n---\n\nIn the shade.\n"
      )

    {view, _html} = mount_athanor(conn, "/aqua/tools")
    view |> section() |> render_click("ask_pack_remove", %{"pack" => "mine"})

    assert ask_card(view) == %{
             title: "Remove the pack mine and its scrolls?",
             sentence: "Scrolls you wrote cannot be brought back.",
             label: "Remove"
           }

    view |> element(~s(#system-layer [data-test="prompt-dismiss"])) |> render_click()
    open_scroll!(view, "fern")
    view |> element("#aqua-scroll-open button[phx-click=ask_scroll_delete]") |> render_click()
    assert ask_card(view).title =~ "mine:ivy"

    {:ok, _} =
      Arca.Files.write(
        actor,
        "aqua/scrolls/mine/skills/fern/SKILL.md",
        "---\nname: mint\ndescription: d\n---\n\nAnother.\n"
      )

    answer_ask(view)
    render(view)

    assert {:ok, %{content: content}} =
             Arca.Files.read(actor, "aqua/scrolls/mine/skills/fern/SKILL.md")

    assert content =~ "mint"
  end

  test "a switch takes a pack out of the index, and a scroll past the bound says why",
       %{conn: conn, ctx: ctx, actor: actor} do
    {:ok, _} =
      Arca.Files.write(
        actor,
        "aqua/scrolls/mine/skills/too-big/SKILL.md",
        ~s(---\nname: "too-big"\ndescription: "d"\n---\n\n) <> String.duplicate("a", 131_072)
      )

    {view, _html} = mount_athanor(conn, "/aqua/tools")
    view |> section() |> render_click("pack_open", %{"pack" => "mine"})

    assert view |> element("#aqua-scroll-too-large-mine-too-big") |> render() =~
             "Aqua does not use this scroll"

    view |> section() |> render_click("pack_switch", %{"pack" => "cyfr", "on" => "false"})
    assert {:error, :not_found} = Aqua.skill(ctx, "cyfr:research")
    assert has_element?(view, "#aqua-pack-cyfr [role=switch][aria-checked=false]")

    view |> section() |> render_click("pack_switch", %{"pack" => "cyfr", "on" => "true"})
    assert {:ok, _} = Aqua.skill(ctx, "cyfr:research")
  end

  test "the closed group meets the word with its plain sentence beside its title",
       %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/aqua/tools")

    # Closed, the group shows its summary alone: the sentence is there,
    # beside the title, and nowhere in the body it hides.
    refute has_element?(view, "details#aqua-scrolls[open]")
    assert has_element?(view, "details#aqua-scrolls > summary", "Scrolls")

    assert has_element?(
             view,
             "details#aqua-scrolls > summary [data-glossary-summary]",
             Prima.Glossary.sentence(:scroll)
           )

    refute view
           |> element("details#aqua-scrolls > div")
           |> render() =~ Prima.Glossary.sentence(:scroll)
  end

  test "at narrow width the cards are one column, each card's actions in one menu, and Download is offered on every card",
       %{conn: conn, athanor: athanor, actor: actor} do
    {:ok, _} =
      Arca.Files.write(actor, "aqua/scrolls/mine/skills/a/SKILL.md", "---\nname: a\n---\n\nb\n")

    {view, _html} = mount_athanor(conn, "/aqua/tools")

    # As many 15rem columns as the section holds, read from the section's
    # width: one in a narrow section at any window.
    assert has_element?(
             view,
             ~S|#aqua-scrolls-section div.grid[class~="grid-cols-[repeat(auto-fill,minmax(15rem,1fr))]"]|
           )

    for pack <- ["cyfr", "mine"] do
      assert has_element?(view, "#aqua-pack-#{pack} details#aqua-pack-menu-#{pack} summary")

      assert view |> element("#aqua-pack-menu-#{pack} a[download]") |> render() =~
               "/a/#{Sanctum.Tenancy.Athanors.route_slug(athanor)}/scrolls/download/#{pack}"
    end
  end

  # GitHub's archive of cursor/plugins at main, served to this test alone:
  # `codeload.github.com` is put in the resolver's own table at a public
  # address, and a request is answered by a stub before anything is
  # dialled, each one to that address told to the test. The stub answers
  # every request made through `Req` meanwhile, the page's reads of the
  # worker services among them, with a 404, so it is set after any turn
  # the test runs.
  defp serve_github! do
    lookup = :inet_db.res_option(:lookup)
    address = {140, 82, 121, 10}

    on_exit(fn ->
      Req.Test.set_req_test_to_private()
      Req.default_options([])
      :inet_db.del_host(address)
      :inet_db.set_lookup(lookup)
    end)

    :inet_db.set_lookup([:file | lookup])
    :inet_db.add_host(address, [~c"codeload.github.com"])
    Req.default_options(plug: {Req.Test, :pack_offer})
    Req.Test.set_req_test_to_shared()

    archive =
      PackArchive.tar_gz([
        {"plugins-main/advisor/SKILL.md", "---\nname: advisor\ndescription: d\n---\n\nA.\n",
         false},
        {"plugins-main/pstack/.cursor-plugin/plugin.json",
         ~s({"name": "pstack", "version": "1.4.0"}), false},
        {"plugins-main/pstack/skills/plan/SKILL.md",
         "---\nname: plan\ndescription: d\n---\n\nPlan.\n", false},
        {"plugins-main/pstack/scripts/check.sh", "#!/bin/sh\n", true}
      ])

    test = self()

    github = address |> :inet.ntoa() |> to_string()

    Req.Test.stub(:pack_offer, fn conn ->
      if conn.host == github, do: send(test, {:fetched, conn.method, conn.request_path})

      if conn.host == github and conn.request_path == "/cursor/plugins/tar.gz/main",
        do: Plug.Conn.send_resp(conn, 200, archive),
        else: Plug.Conn.send_resp(conn, 404, "Not Found")
    end)
  end

  # The sheet the offer of pstack opened, Bring in pressed, and the pack
  # landed as the sheet showed it.
  defp brought_in!(view, actor) do
    assert_received {:fetched, "GET", "/cursor/plugins/tar.gz/main"}
    refute_received {:fetched, _method, _path}
    assert has_element?(view, "#aqua-sheet-choose option[selected][value=pstack]")
    assert view |> element("#aqua-pack-sheet") |> render() =~ "from cursor/plugins at main"

    view |> element("#aqua-sheet-confirm") |> render_click()
    settled(fn -> has_element?(view, "#aqua-pack-pstack") end, "the brought pack's card")

    {:ok, raw} = Arca.get(actor, ~w(aqua scrolls pstack .cyfr-pack.json))

    assert {:ok, %{origin: "brought", source: "cursor/plugins at main", folder: "pstack"}} =
             Aqua.Files.Packs.decode_record(raw)

    assert {:ok, "#!/bin/sh\n"} = Arca.get(actor, ~w(aqua scrolls pstack scripts check.sh))
  end

  # An Aqua's offer of a pack: its card's Read its sheet opens the page at
  # `?pack_offer=<row>`.
  test "the offer's link opens the sheet of the offered folder, and Bring in lands it",
       %{conn: conn, actor: actor} do
    serve_github!()

    {:ok, thread} = Arca.Test.Days.thread(actor)

    {:ok, row} =
      Arca.ThreadStorage.append(actor, thread.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        kind: "tool_result",
        status: "proposed",
        content: "proposed",
        payload: %{
          "tool_call_id" => "c1",
          "name" => "aqua",
          "proposal" => %{
            "pack" => "pstack",
            "owner" => "cursor",
            "repo" => "plugins",
            "ref" => "main",
            "folder" => "pstack"
          }
        }
      })

    {view, _html} = mount_athanor(conn, "/aqua/tools?pack_offer=#{row.id}")
    settled(fn -> has_element?(view, "#aqua-pack-sheet") end, "the offer's sheet")
    brought_in!(view, actor)
  end

  # Slice B end to end: Aqua offers the pack in a turn of the person's
  # (`aqua.skill_pack`, B2), the thread pane draws the offer's card, its
  # Read its sheet opens this page on the sheet of the row the loop kept
  # (B1), and Bring in lands the pack. The model is scripted; the turn is
  # the real loop's.
  test "Aqua's offer in a turn, its card's Read its sheet, the sheet and Bring in, end to end",
       %{conn: conn, ctx: ctx, athanor: athanor, actor: actor} do
    {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
    ready_athanor!(athanor.id, ctx.user_id)
    Cyfr.Test.Sandbox.stop_work_on_exit()

    offer = %{
      "action" => "skill_pack",
      "owner" => "cursor",
      "repo" => "plugins",
      "ref" => "main",
      "folder" => "pstack",
      "name" => "pstack"
    }

    script_model!([model_call("c1", "aqua", offer), model_reply("It waits for you here.")])

    {:ok, today} = Aqua.Day.current(ctx)

    {:ok, pane, _html} =
      live_isolated(conn, PrismWeb.ThreadPaneLive,
        session: view_session(%{"athanor_id" => athanor.id, "thread_id" => today.id})
      )

    pane |> form("form", %{"message" => "bring in pstack from cursor/plugins"}) |> render_submit()

    link = ~s(a[id*="-proposal-"][id$="-sheet"])

    Prima.Test.Wait.wait_until(
      fn -> has_element?(pane, link, "Read its sheet") end,
      60_000,
      "the offer's card"
    )

    serve_github!()

    {:ok, view, _html} = pane |> element(link) |> render_click() |> follow_redirect(conn)
    settled(fn -> has_element?(view, "#aqua-pack-sheet") end, "the offer's sheet")
    brought_in!(view, actor)

    Cyfr.Test.Sandbox.end_views()
  end

  test "Download gives a pack as the archive it would be brought in by, and another athanor's is not found",
       %{conn: conn, actor: actor, athanor: athanor} do
    {:ok, _} =
      Arca.Files.write(actor, "aqua/scrolls/mine/skills/a/SKILL.md", "---\nname: a\n---\n\nb\n")

    response = get(conn, athanor_path("/scrolls/download/mine"))
    assert response.status == 200
    assert ["application/gzip" <> _] = get_resp_header(response, "content-type")
    {:ok, entries} = PackArchive.read(response.resp_body)
    assert Enum.map(entries, & &1.path) == ["mine/skills/a/SKILL.md"]

    # Another athanor, where the signed-in person holds no seat, holds a
    # pack of that very name: its route answers as a missing one does.
    other = Sanctum.Test.People.athanor!(test_user().user_id)
    refute other.id == athanor.id
    theirs = Sanctum.Context.actor(%{Sanctum.TestContext.local() | athanor_id: other.id})

    {:ok, _} =
      Arca.Files.write(
        theirs,
        "aqua/scrolls/mine/skills/a/SKILL.md",
        "---\nname: a\n---\n\ntheirs\n"
      )

    slug = Sanctum.Tenancy.Athanors.route_slug(other)
    assert get(conn, "/a/#{slug}/scrolls/download/mine").status == 404
  end
end
