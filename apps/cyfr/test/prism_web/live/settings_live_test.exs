# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLiveTest do
  @moduledoc """
  Settings: the window with the list of every page at its left, the open
  page at its right, and Settings' own pages. The People, Platform, Memory
  and Setup pages are the administrator's and refuse anyone else at their
  addresses too; how Prism looks, light or dark, is every person's own. The person's name and their account's identifier are shown, and
  every key of their account is listed, a passkey by its maker and a
  device by its name, with the person's sessions here under each, each
  signed out on its own at once.
  """
  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias PrismWeb.MemoryWords
  alias Sanctum.Test.RegistryStub

  @administrators ~w(people platform memory setup)

  defp icons(view) do
    for item <- PrismWeb.Nav.items(true),
        has_element?(view, "#" <> PrismWeb.Nav.dom_id("settings-icon", item.key)),
        do: item.key
  end

  test "each page of what was recorded and built says in one line what it is for", %{conn: conn} do
    conn = log_in_user(conn, test_user())

    for {path, title} <- [
          {"/activities", "Activities"},
          {"/executions", "Executions"},
          {"/builds", "Builds"},
          {"/settings/system", "System"}
        ] do
      {view, _html} = mount_athanor(conn, path)
      settled_render(view)
      assert has_element?(view, "h2", title), path
      assert has_element?(view, "h2 + [data-explain]"), path
    end
  end

  describe "the window" do
    test "lists every page at its left, the Developer ones for everybody, the administrators' for an administrator alone",
         %{conn: conn} do
      person = test_user()
      {view, _html} = conn |> log_in_user(person) |> mount_athanor("/settings")

      assert icons(view) ==
               ~w(aqua account devices preferences files schedules vault api_keys webhooks
                  programs mcp_servers activities executions enforcements compendium builds
                  registry reports system tips legal)

      # The Developer pages stand in a group of their own, the last but About.
      assert has_element?(
               view,
               ~s(#settings-list section[aria-label="Developer"] #settings-icon-executions)
             )

      # No card of the person's own: the Account page is theirs.
      refute has_element?(view, "#settings-person")
      refute render(view) =~ "Your account on this CYFR"
      # The search stands on top of the list.
      assert has_element?(
               view,
               ~s(#settings-list-head #settings-search[phx-click*="command-palette"])
             )

      # Settings' own address is the list: there is no way back to show, and
      # the window says so for a screen that shows one of the two.
      assert has_element?(view, ~s(#settings-window[data-at="list"]))
      refute has_element?(view, "#settings-all")
      # Where both fit, the first page of the list is the one opened.
      assert has_element?(view, ~s(#settings-list[data-first="settings-icon-aqua"]))
    end

    test "the list stays beside each page it opens, the open one marked, with the way back for a phone",
         %{conn: conn} do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      conn = log_in_user(conn, ops)
      {view, _html} = mount_athanor(conn, "/settings")
      assert Enum.filter(icons(view), &(&1 in @administrators)) == @administrators
      all = icons(view)

      for key <- all do
        {view, _html} = mount_athanor(conn, "/settings")
        icon = view |> element("#" <> PrismWeb.Nav.dom_id("settings-icon", key))
        {:ok, page, _html} = icon |> render_click() |> follow_redirect(conn)
        id = PrismWeb.Nav.dom_id("settings-icon", key)

        assert has_element?(page, ~s(#settings-window[data-at="page"])), key
        # Every page is one press away from every other: the whole list is
        # still there, and says which page is open.
        assert icons(page) == all, key
        assert has_element?(page, ~s(#settings-list ##{id}[aria-current="page"])), key

        assert page
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query(~s(#settings-list [aria-current="page"]))
               |> Enum.count() == 1

        {:ok, list, _html} =
          page |> element("#settings-all") |> render_click() |> follow_redirect(conn)

        assert has_element?(list, ~s(#settings-window[data-at="list"])), key
        Cyfr.Test.Sandbox.end_views()
      end
    end

    test "an administrators' page refuses anyone else at its address, and draws none of itself",
         %{conn: conn} do
      conn = log_in_user(conn, test_user())

      for key <- @administrators do
        {view, _html} = mount_athanor(conn, "/settings/" <> key)
        assert has_element?(view, ~s([data-test="administrators-only"])), key
        refute has_element?(view, "#settings section"), key
      end
    end

    test "offers one Lock beside the search, on every page of Settings, on a device unlocked by its shell, and in no browser",
         %{conn: conn} do
      person = test_user()
      {view, _html} = conn |> log_in_user(person) |> mount_athanor("/settings")
      assert has_element?(view, "#settings-search")
      # The search's keys are offered only where a keyboard is the pointer's.
      assert has_element?(
               view,
               ~s(#settings-search [data-test="search-keys"][class~="pointer-coarse:hidden"])
             )

      refute has_element?(view, ~s([data-test="device-lock"]))

      %{account: account, dir: dir} = Sanctum.Test.DirectoryServer.member!(person.user_id)
      Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)

      {:ok, _} =
        Sanctum.Door.Store.allow(
          Arca.Test.SuiteBoot.instance(),
          "identifier",
          account.identifier,
          nil
        )

      device = Sanctum.Test.Devices.admitted!(account, hd(account.devices))
      ctx = Cyfr.Test.ProtectedDevice.connected!(device)
      answer = Cyfr.Test.ProtectedDevice.unlocked!(ctx, device.key)
      shell = post(build_conn(), "/auth/device/complete", %{"ticket" => answer.ticket})
      assert redirected_to(shell, 302)
      {:ok, athanor} = Sanctum.Tenancy.Athanors.get(ctx.instance, ctx.athanor_id)
      {view, _html} = mount_athanor(shell, "/settings", athanor)

      # A navigation to the shell's own /lock, in the search's row on top of
      # the list: on the list a phone shows, and beside every page.
      lock =
        ~s(#settings-list-head #settings-search + a[data-test="device-lock"]) <>
          ~s([href="#{PrismWeb.DeviceUnlockController.lock_url()}"])

      assert has_element?(view, lock, "Lock")

      {page, _html} = mount_athanor(shell, "/settings/account", athanor)
      assert has_element?(page, lock, "Lock")

      # One Lock, wherever Settings stands.
      for shown <- [view, page] do
        assert shown
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query(~s([data-test="device-lock"]))
               |> Enum.count() == 1
      end
    end
  end

  test "People tells each administrator they administer this CYFR until they close it, and " <>
         "nobody else",
       %{conn: conn} do
    notice = ~s(#administers a[href$="/settings/setup"])

    for _administrator <- 1..2 do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      conn = log_in_user(conn, ops)
      {view, _html} = mount_athanor(conn, "/settings/people")
      assert has_element?(view, "#administers", "You administer this CYFR.")
      assert has_element?(view, notice, "Set it up for the people you let in")
      # At the page's top, before what it lists.
      assert has_element?(view, "#administers ~ * #invite-cyfr")

      # A look at the setup page leaves it: only its × takes it away.
      {_setup, _html} = mount_athanor(conn, "/settings/setup")
      {view, _html} = mount_athanor(conn, "/settings/people")
      assert has_element?(view, notice)
      view |> element("#administers-close") |> render_click()
      refute has_element?(view, "#administers")
      assert has_element?(view, "#invite-cyfr")
      {view, _html} = mount_athanor(conn, "/settings/people")
      refute has_element?(view, "#administers")
    end

    {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/settings/people")
    refute has_element?(view, "#administers")
  end

  test "the people and the switch are shown to a platform admin and to nobody else; the " <>
         "switch asks first, lets anyone in, and off keeps everyone here",
       %{conn: conn} do
    person = test_user()
    {view, html} = conn |> log_in_user(person) |> mount_athanor("/settings/people")
    refute html =~ "Anyone with this CYFR"
    refute has_element?(view, ~s([data-test="door-switch-toggle"]))

    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    Sanctum.Test.People.admit!(ops.user_id)

    {admin_view, _html} =
      build_conn() |> log_in_user(ops) |> mount_athanor("/settings/people")

    for section <- ~w(invite-cyfr invited people-here door-switch) do
      assert has_element?(admin_view, "##{section}"), section
    end

    # Nobody asks at the door: there is no allowlist, request or allow by
    # name to read.
    page = render(admin_view)
    refute page =~ "Server allowlist"
    refute page =~ "door_resolve"
    refute has_element?(admin_view, "button[phx-click=door_allow]")
    PrismWeb.Vocabulary.refute_vocabulary(admin_view |> element("#door-switch") |> render())

    assert admin_view |> element(~s([data-test="door-switch-words"])) |> render() =~
             "Off: only people with an invitation."

    instance = Arca.Test.SuiteBoot.instance()
    stranger = "per_" <> Prima.Digest.sha256_hex("letin-#{System.unique_integer([:positive])}")
    assert {:error, :not_allowed} = Sanctum.Door.admit_identifier(instance, stranger)

    # On asks first, in words that say what it lets in.
    admin_view |> element(~s([data-test="door-switch-toggle"])) |> render_click()

    assert ask_card(admin_view) == %{
             title: "Let anyone with this CYFR's link join?",
             sentence: "People you removed can come back too.",
             label: "Turn on"
           }

    assert answer_ask(admin_view) =~ "Anyone with this CYFR&#39;s link can join now."
    assert {:ok, :allowed} = Sanctum.Door.admit_identifier(instance, stranger)

    assert admin_view |> element(~s([data-test="door-switch-toggle"])) |> render() =~
             ~s(aria-checked="true")

    # Off asks too, and everyone here stays.
    here = Sanctum.Door.Store.here(instance)
    admin_view |> element(~s([data-test="door-switch-toggle"])) |> render_click()

    assert ask_card(admin_view) == %{
             title: "Let only invited people join?",
             sentence: nil,
             label: "Turn off"
           }

    assert answer_ask(admin_view) =~ "everyone here stays"
    assert {:error, :not_allowed} = Sanctum.Door.admit_identifier(instance, stranger)
    assert Sanctum.Door.Store.here(instance) |> elem(1) |> length() == here |> elem(1) |> length()
  end

  @refused ~s([data-test="row-answer"][data-kind="refused"])
  @said ~s([data-test="row-answer"][data-kind="said"])

  # The page's one sentence of what it refused, as a person reads it,
  # where it was pressed: no toast says it.
  defp error_text(view), do: answer_text(view, @refused)

  # The page's one sentence of what it did, as a person reads it.
  defp flash_text(view), do: answer_text(view, @said)

  defp answer_text(view, selector) do
    refute has_element?(view, "#flash-info")
    refute has_element?(view, "#flash-error")

    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  # What the page asks before `operation` acts on `named`: the owner's
  # words, and the page's act.
  defp owner_ask(operation, named, label) do
    %{title: title, sentence: sentence} = Sanctum.Catalog.words(operation)
    %{title: "#{title} #{named}?", sentence: sentence, label: label}
  end

  describe "invitation links" do
    # What a link's Cancel asks before it cancels the link offered to `name`:
    # the owner's words, naming the row by when it was made (UTC until the
    # page's script runs).
    defp revoke_ask(name) do
      title = "Cancel the invitation for @#{name}?"
      asked = %{title: title, sentence: nil, label: "Cancel the invitation"}

      %{
        asked
        | title:
            ~r/\A#{Regex.escape(String.trim_trailing(title, "?"))} made \d{4}-\d\d-\d\d \d\d:\d\d UTC\?\z/
      }
    end

    defp asked?(view, %{title: title} = asked) do
      card = ask_card(view)
      card.title =~ title and Map.delete(card, :title) == Map.delete(asked, :title)
    end

    defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()
    defp words(html), do: html |> text() |> String.replace(~r/\s+/, " ")

    test "the administrator makes a link for a name, shown once, lists every link not used yet by whom it is for, whose and place, and cancels one",
         %{conn: conn} do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)

      # The administrator's invitation into a thread they sit in is listed
      # too, by the thread's title.
      {:ok, thread} =
        Sanctum.SharedThreads.create(
          Arca.Test.SuiteBoot.instance(),
          ops.user_id,
          "Settings thread"
        )

      ctx = Sanctum.TestContext.session!(ops.user_id)
      {:ok, %{invitation: threaded}} = Sanctum.Invitations.create(ctx, thread.id)

      {view, html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
      assert html =~ "Invite someone"

      assert has_element?(view, ~s([data-test="invite-cyfr"] [data-test="invitation-create"]))
      refute has_element?(view, ~s([data-test="invitation-new"]))

      assert has_element?(
               view,
               ~s(#invited [data-test="invited-row"]),
               ~r/Anyone with the link\s*By you · into Settings thread/
             )

      # Until which day, the reader's own; the hour is the new link's card's.
      assert has_element?(view, ~s(#invited time[data-local="day"]))

      assert has_element?(
               view,
               ~s([data-test="invitation-revoke"][phx-value-id="#{threaded.id}"])
             )

      assert has_element?(view, "#invitation-name-0")

      # The name binds the link to that person (`Sanctum.Invitations`).
      assert has_element?(
               view,
               "#invitation-form",
               "With an @name, only that person can use the link."
             )

      # The field's label is tied to it, and its refusal's place named by it.
      assert has_element?(
               view,
               ~s(#invitation-form label[for="invitation-name-0"]),
               "Their @name"
             )

      assert has_element?(
               view,
               ~s(#invitation-name-0[aria-describedby="invitation-name-0-refusal"])
             )

      view |> form("#invitation-form", %{"name" => "uj-wren"}) |> render_submit()

      # The form's boxes are new ones once the link is made, so the browser
      # keeps nothing typed into the last ones.
      refute has_element?(view, "#invitation-name-0")
      assert has_element?(view, ~s(#invitation-form input[name="name"][value=""]))

      link = view |> element(~s([data-test="invitation-link"])) |> render() |> text()

      assert String.starts_with?(
               link,
               Sanctum.shared_address(Arca.Test.SuiteBoot.instance()) <> "/invite#"
             )

      # It stands under the button that made it, before the list, and is
      # brought into the view as it is drawn.
      page = render(view)

      assert [created, made, listed] =
               for(
                 mark <- [
                   ~s(data-test="invitation-create"),
                   ~s(data-test="invitation-new"),
                   ~s(id="invited")
                 ],
                 do: page |> :binary.match(mark) |> elem(0)
               )

      assert created < made and made < listed
      assert has_element?(view, ~s([data-test="invitation-new"][phx-mounted*="phx:reveal"]))

      # The link names whom it is for.
      assert view |> element(~s([data-test="invitation-for"])) |> render() |> words() ==
               "Send this to @uj-wren"

      # Its expiry is the browser's to show, in the person's own zone; UTC
      # is only the element's text until the page's script runs.
      [expires] = view |> element("#invited") |> render() |> times() |> Enum.take(1)
      assert {:ok, _at, 0} = DateTime.from_iso8601(expires)

      refute view
             |> element("#invited")
             |> render()
             |> String.replace(~r{<time [^>]*data-local.*?</time>}s, "") =~ "UTC"

      code = link |> String.split("#") |> List.last()
      assert has_element?(view, ~s([data-test="invitation-copy"]))

      # A test CYFR's address is this computer's loopback, which the link
      # opens nowhere else than.
      assert has_element?(
               view,
               ~s([data-test="invitation-local"]),
               "opens only on the computer that runs CYFR"
             )

      [%{id: id, issued_by: issuer, name: "uj-wren"}] =
        Arca.Repo.all(from(i in Arca.Schemas.Invitation, where: is_nil(i.thread_id)))

      assert issuer == ops.user_id

      assert {:ok, %{name: "uj-wren"} = shown} =
               Sanctum.Invitations.lookup(Arca.Test.SuiteBoot.instance(), code)

      refute Map.has_key?(shown, :thread)

      assert has_element?(view, ~s(#invited [data-test="invited-row"]), ~r/@uj-wren\s*By you/)
      revoke = ~s(#invited [data-test="invitation-revoke"][phx-value-id="#{id}"])
      assert has_element?(view, revoke)
      assert view |> element(revoke) |> render() |> text() == "Cancel"

      # Shown once: the page read again lists the link and no longer shows it.
      {again, html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/people")
      refute has_element?(again, ~s([data-test="invitation-new"]))
      refute html =~ code

      again |> element(revoke) |> render_click()
      assert asked?(again, revoke_ask("uj-wren"))
      assert Arca.Repo.get!(Arca.Schemas.Invitation, id).revoked_at == nil
      # The owner's answer is what the page says of it.
      assert answer_ask(again) =~
               "The invitation for @uj-wren is cancelled: its link admits no one."

      refute has_element?(again, ~s(#invited [data-test="invited-row"]), "@uj-wren")
      refute has_element?(again, revoke)
      assert %DateTime{} = Arca.Repo.get!(Arca.Schemas.Invitation, id).revoked_at

      assert {:error, :invitation_invalid} =
               Sanctum.Invitations.lookup(Arca.Test.SuiteBoot.instance(), code)

      assert Arca.Repo.get!(Arca.Schemas.Invitation, threaded.id).revoked_at == nil
    end

    test "two links of one kind are told apart by when each was made, and the question that " <>
           "cancels one names the same row",
         %{conn: conn} do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      ctx = Sanctum.TestContext.session!(ops.user_id)
      {:ok, %{invitation: first}} = Sanctum.Invitations.create(ctx, nil)
      {:ok, %{invitation: second}} = Sanctum.Invitations.create(ctx, nil)

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")

      made =
        for %{id: id} <- [first, second],
            do: {id, Arca.Repo.get!(Arca.Schemas.Invitation, id).inserted_at}

      # Each row says when it was made, to the minute on the reader's own
      # day, by the page's script.
      for {_id, at} <- made do
        assert has_element?(
                 view,
                 ~s(#invited time[data-test="invitation-made"][data-local="clock"][datetime="#{DateTime.to_iso8601(at)}"])
               )
      end

      [_, {id, at}] = made

      view
      |> element(~s(#invited [data-test="invitation-revoke"][phx-value-id="#{id}"]))
      |> render_click()

      # One Cancel on the card: its no keeps the link.
      assert has_element?(view, "#system-layer [data-test=prompt-dismiss]", "Keep it")

      assert ask_card(view).title ==
               "Cancel the invitation into this CYFR made #{Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")}?"

      assert has_element?(
               view,
               ~s(#system-layer-title time[data-local="clock"][datetime="#{DateTime.to_iso8601(at)}"])
             )
    end

    test "Account says who came in by each link the person made, and when", %{conn: conn} do
      instance = Arca.Test.SuiteBoot.instance()
      maker = test_user()
      Sanctum.Test.People.admit!(maker.user_id)
      {:ok, thread} = Sanctum.SharedThreads.create(instance, maker.user_id, "Crew thread")
      ctx = Sanctum.TestContext.session!(maker.user_id)
      {:ok, %{code: code}} = Sanctum.Invitations.create(ctx, thread.id)
      leni = test_user()
      record_namespace!(leni)
      Sanctum.Test.People.admit!(leni.user_id)
      {:ok, hash} = Sanctum.Invitations.code_hash(code)
      {:ok, _} = Sanctum.Invitations.redeem_for(instance, hash, leni.user_id)

      {view, _html} = conn |> log_in_user(maker) |> mount_athanor("/settings/account")
      used = ~s(#invite-cyfr [data-test="invitation-used"])
      assert has_element?(view, used, "Used by @#{leni.namespace},")
      assert has_element?(view, used <> ~s( time[data-local="day"]))
    end

    test "revoking the link just shown takes it off the page; revoking another leaves it",
         %{conn: conn} do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      ctx = Sanctum.TestContext.session!(ops.user_id)
      {:ok, %{invitation: other}} = Sanctum.Invitations.create(ctx, nil, "uj-other")

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
      view |> form("#invitation-form", %{"name" => "uj-rook"}) |> render_submit()
      assert has_element?(view, ~s([data-test="invitation-link"]))

      [%{id: id}] =
        Arca.Repo.all(
          from(i in Arca.Schemas.Invitation,
            where: i.name == "uj-rook" and i.issued_by == ^ops.user_id
          )
        )

      view
      |> element(~s([data-test="invitation-revoke"][phx-value-id="#{other.id}"]))
      |> render_click()

      assert asked?(view, revoke_ask("uj-other"))
      answer_ask(view)
      assert has_element?(view, ~s([data-test="invitation-link"]))

      view
      |> element(~s([data-test="invitation-revoke"][phx-value-id="#{id}"]))
      |> render_click()

      assert asked?(view, revoke_ask("uj-rook"))
      answer_ask(view)

      refute has_element?(view, ~s(#invited [data-test="invited-row"]), "@uj-rook")
      refute has_element?(view, ~s([data-test="invitation-new"]))
      refute has_element?(view, ~s([data-test="invitation-copy"]))
    end

    test "a link used while its Revoke was asked says it was used and offers no Revoke after",
         %{conn: conn} do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      ctx = Sanctum.TestContext.session!(ops.user_id)
      {:ok, %{invitation: link}} = Sanctum.Invitations.create(ctx, nil, "uj-used")

      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
      revoke = ~s([data-test="invitation-revoke"][phx-value-id="#{link.id}"])
      view |> element(revoke) |> render_click()
      assert asked?(view, revoke_ask("uj-used"))

      Arca.Repo.query!(
        "UPDATE invitations SET redeemed_by = ?, redeemed_at = '2026-10-01 00:00:00.000000' " <>
          "WHERE id = ?",
        [ops.user_id, link.id]
      )

      html = answer_ask(view)
      assert html =~ "That invitation was used meanwhile, so it was not cancelled"
      refute html =~ "Could not revoke:"
      refute has_element?(view, revoke)
    end

    test "a person who is not the administrator sees their own thread links with Cancel, and makes none here",
         %{conn: conn} do
      person = test_user()
      {view, html} = conn |> log_in_user(person) |> mount_athanor("/settings/account")
      refute html =~ "Invitation links"
      refute has_element?(view, ~s([data-test="invite-cyfr"]))

      {:ok, thread} =
        Sanctum.SharedThreads.create(
          Arca.Test.SuiteBoot.instance(),
          person.user_id,
          "Crew thread"
        )

      ctx = Sanctum.TestContext.session!(person.user_id)
      {:ok, %{invitation: invitation}} = Sanctum.Invitations.create(ctx, thread.id, "uj-oren")

      {view, _html} = build_conn() |> log_in_user(person) |> mount_athanor("/settings/account")
      assert has_element?(view, ~s(#invite-cyfr tr), ~r/uj-oren\s*Crew thread\s*\S.*pending/)
      refute has_element?(view, ~s([data-test="invitation-create"]))

      # One word, Cancel, for the row's press, its question and what it did.
      assert view
             |> element(~s([data-test="invitation-revoke"][phx-value-id="#{invitation.id}"]))
             |> render()
             |> text() == "Cancel"

      view
      |> element(~s([data-test="invitation-revoke"][phx-value-id="#{invitation.id}"]))
      |> render_click()

      assert asked?(view, revoke_ask("uj-oren"))
      answer_ask(view)

      # The act runs once the page has the answer; its row then says so,
      # marked where it stands, and no notice says it again.
      assert has_element?(view, ~s(#invite-cyfr tr), ~r/uj-oren\s*Crew thread\s*\S.*cancelled/)
      assert has_element?(view, ~s(#invite-cyfr [data-test="invitation-name"].made), "uj-oren")
      refute has_element?(view, "#flash-info")
      assert %DateTime{} = Arca.Repo.get!(Arca.Schemas.Invitation, invitation.id).revoked_at
    end
  end

  test "a second person given the administrator's mark sees and uses the administrator's Settings; the last mark stays",
       %{conn: conn} do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    mira = test_user()
    for user <- [ops, mira], do: Sanctum.Test.People.admit!(user.user_id)
    {:ok, mira_row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), mira.user_id)

    {view, _html} = conn |> log_in_user(mira) |> mount_athanor("/settings/people")
    refute has_element?(view, "#people-here")

    {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/people")

    admins =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="person-standing"]))
      |> Enum.filter(&(LazyHTML.text(&1) =~ "Administrator"))

    assert Enum.count(admins) == 1

    assert has_element?(
             view,
             ~s([data-test="person"][data-id="#{ops.user_id}"] [data-test="person-standing"]),
             "Administrator · you"
           )

    # Nobody's menu is the reader's own.
    refute has_element?(
             view,
             ~s([data-test="person"][data-id="#{ops.user_id}"] [data-test="person-menu"])
           )

    # A person's menu is a menu its button names, which takes the focus,
    # walks by the arrows and shuts on Escape (the `Menu` hook).
    row = ~s([data-test="person"][data-id="#{mira.user_id}"])
    menu = "person-actions-" <> mira.user_id
    view |> element(row <> ~s( [data-test="person-menu"])) |> render_click()

    assert has_element?(
             view,
             row <> ~s( [data-test="person-menu"][aria-haspopup="menu"][aria-controls="#{menu}"])
           )

    assert has_element?(view, ~s(##{menu}[role="menu"][phx-hook="Menu"]))
    assert has_element?(view, ~s(##{menu} [role="menuitem"][data-test="person-make-admin"]))
    render_hook(view, "menu_shut", %{})
    refute has_element?(view, "#" <> menu)

    # Marking, from Mira's menu, asks the administrator to confirm, through
    # the system layer.
    view |> element(row <> ~s( [data-test="person-menu"])) |> render_click()
    view |> element(row <> ~s( [data-test="person-make-admin"])) |> render_click()

    assert [%{operation: "door.mark_admin"}] =
             Arca.Repo.all(
               from(c in Arca.Schemas.PendingConfirmation, where: c.user_id == ^ops.user_id)
             )

    {:ok, _} =
      Sanctum.Tenancy.Users.mark_platform_admin(
        Arca.Test.SuiteBoot.instance(),
        mira_row,
        ops.user_id
      )

    # Mira, now an administrator, sees the people and turns the switch on.
    {view, _html} = build_conn() |> log_in_user(mira) |> mount_athanor("/settings/people")

    assert has_element?(
             view,
             ~s([data-test="person"][data-id="#{mira.user_id}"] [data-test="person-standing"]),
             "Administrator · you"
           )

    identifier = "per_" <> Prima.Digest.sha256_hex("second-admin-#{mira.user_id}")
    view |> element(~s([data-test="door-switch-toggle"])) |> render_click()
    answer_ask(view)

    assert {:ok, :allowed} =
             Sanctum.Door.admit_identifier(Arca.Test.SuiteBoot.instance(), identifier)

    # The first administrator's mark comes off; the last one, Mira's, stays.
    {:ok, ops_row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), ops.user_id)

    {:ok, _} =
      Sanctum.Tenancy.Users.clear_platform_admin(
        Arca.Test.SuiteBoot.instance(),
        ops_row,
        mira.user_id
      )

    assert {:error, :last_admin} =
             Sanctum.Tenancy.Users.clear_platform_admin(
               Arca.Test.SuiteBoot.instance(),
               mira_row,
               mira.user_id
             )

    assert Sanctum.Tenancy.platform_admin?(Arca.Test.SuiteBoot.instance(), mira.user_id)
  end

  test "Preferences keeps whether the dock hides by itself", %{
    conn: conn
  } do
    user = test_user()
    instance = Arca.Test.SuiteBoot.instance()
    {view, _html} = conn |> log_in_user(user) |> mount_athanor("/settings/preferences")
    press = &~s([phx-click="set_dock"][phx-value-hide="#{&1}"])

    kept = fn ->
      {:ok, row} = Sanctum.Tenancy.Users.get(instance, user.user_id)
      Map.fetch(Sanctum.Tenancy.Users.prefs(row), "dock_autohide")
    end

    assert has_element?(view, press.(false) <> ~s([aria-pressed="true"]), "Always show")

    view |> element(press.(true), "Auto-hide") |> render_click()
    refute render(view) =~ "Hide by itself"
    assert has_element?(view, press.(true) <> ~s([aria-pressed="true"]))
    assert kept.() == {:ok, true}

    view |> element(press.(false)) |> render_click()
    assert kept.() == :error
  end

  test "the pages say in words what the request card, a setting and the sign-in are, tell of no Mode, and Remove asks first",
       %{conn: conn} do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    mira = test_user()
    record_namespace!(mira)
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, identifier} = Sanctum.Tenancy.Users.identifier(instance, mira.user_id)
    {:ok, own} = Sanctum.Door.Store.allow(instance, "identifier", identifier, ops.user_id)

    conn = log_in_user(conn, ops)
    {preferences, _html} = mount_athanor(conn, "/settings/preferences")
    # One mode: Preferences offers none, and says nothing of two.
    refute has_element?(preferences, "[phx-click=set_mode]")
    refute render(preferences) =~ ~r/\blite\b/

    {system, _html} = mount_athanor(conn, "/settings/system")
    assert has_element?(system, "#request-stats h3", "Your requests, last hour")
    assert has_element?(system, "#request-stats", "Nobody's athanor but yours is counted here.")

    # Every session's, the CYFR app's among them: no browser is named.
    {account, _html} = mount_athanor(conn, "/settings/account")

    # The account's own sign-in is the plain case: the page says nothing
    # of how the person signed in.
    refute has_element?(account, ~s([data-test="auth-method"]))
    refute render(account) =~ "Signed in with"

    # I12: no provider's name stands for how the person signed in.
    refute has_element?(account, "dt", "Provider")

    {:ok, %Cyfr.Platform.Settings.Roster.Entry{help: help}} =
      Cyfr.Platform.Settings.Roster.fetch("max_athanors")

    {platform, _html} = mount_athanor(conn, "/settings/platform")

    assert has_element?(
             platform,
             "#row-max_athanors",
             help
           )

    assert has_element?(platform, "#row-max_athanors label", "People on this CYFR")
    PrismWeb.Vocabulary.refute_vocabulary(platform |> element("#platform-settings") |> render())

    {view, _html} = mount_athanor(conn, "/settings/people")
    row = ~s([data-test="person"][data-id="#{mira.user_id}"])
    view |> element(row <> ~s( [data-test="person-menu"])) |> render_click()
    # The menu names its act and the person by their @name.
    assert has_element?(
             view,
             row <> ~s( [data-test="person-make-admin"]),
             "Make @#{mira.namespace} an administrator"
           )

    view |> element(row <> ~s( [data-test="person-remove"])) |> render_click()

    assert %{title: title, label: "Remove", sentence: sentence} = ask_card(view)
    assert title == "Remove @#{mira.namespace}?"
    assert sentence == "They are signed out everywhere and leave their chats."
    assert {:ok, %{id: still}} = Sanctum.Door.Store.get(instance, own.id)
    assert still == own.id

    # Done, it says what happened to whom, and no count.
    answer_ask(view)
    assert flash_text(view) == "@#{mira.namespace} is removed and signed out everywhere."

    for html <- [
          preferences |> element("#settings-body") |> render(),
          system |> element("#request-stats") |> render(),
          platform |> element("#host-decisions") |> render()
        ],
        do: PrismWeb.Vocabulary.refute_vocabulary(html)
  end

  test "People here offers an administrator no Remove or Block, and another person both, " <>
         "Remove only while the switch is off",
       %{conn: conn} do
    instance = Arca.Test.SuiteBoot.instance()
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    second = test_user()
    Sanctum.Test.People.admit!(second.user_id)
    {:ok, second_row} = Sanctum.Tenancy.Users.get(instance, second.user_id)
    {:ok, _} = Sanctum.Tenancy.Users.mark_platform_admin(instance, second_row, ops.user_id)
    mira = test_user()
    {:ok, identifier} = Sanctum.Tenancy.Users.identifier(instance, mira.user_id)
    {:ok, _} = Sanctum.Door.Store.allow(instance, "identifier", identifier, ops.user_id)

    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")

    menu = fn user_id ->
      row = ~s([data-test="person"][data-id="#{user_id}"])
      view |> element(row <> ~s( [data-test="person-menu"])) |> render_click()
      row
    end

    admin = menu.(second.user_id)
    assert has_element?(view, admin <> ~s( [data-test="person-clear-admin"]))
    refute has_element?(view, admin <> ~s( [data-test="person-remove"]))
    refute has_element?(view, admin <> ~s( [data-test="person-block"]))

    row = menu.(mira.user_id)
    assert has_element?(view, row <> ~s( [data-test="person-make-admin"]))
    assert has_element?(view, row <> ~s( [data-test="person-remove"]))
    assert has_element?(view, row <> ~s( [data-test="person-block"]))

    # While anyone may join, someone removed could come straight back:
    # the menu offers Block, and says why there is no Remove.
    {:ok, _} = Sanctum.Door.Store.allow(instance, "wildcard", "*", ops.user_id)
    {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/people")
    view |> element(row <> ~s( [data-test="person-menu"])) |> render_click()
    refute has_element?(view, row <> ~s( [data-test="person-remove"]))
    assert has_element?(view, row <> ~s( [data-test="person-block"]))
    assert has_element?(view, row <> ~s( [data-test="person-open-words"]), "block them instead")
  end

  test "People opens on who may join, a menu names each act and its person, and every act " <>
         "answers where it was pressed until the next press",
       %{conn: conn} do
    instance = Arca.Test.SuiteBoot.instance()
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    second = test_user()
    Sanctum.Test.People.admit!(second.user_id)
    {:ok, second_row} = Sanctum.Tenancy.Users.get(instance, second.user_id)
    {:ok, _} = Sanctum.Tenancy.Users.mark_platform_admin(instance, second_row, ops.user_id)
    mira = test_user()
    {:ok, identifier} = Sanctum.Tenancy.Users.identifier(instance, mira.user_id)
    {:ok, _} = Sanctum.Door.Store.allow(instance, "identifier", identifier, ops.user_id)

    {view, html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
    answer = ~s([data-test="row-answer"])
    here = fn user -> ~s([data-test="person"][data-id="#{user.user_id}"]) end

    # Who may join is the page's first part, above the invitation.
    assert has_element?(view, "#door-switch h3", "Who may join")
    [before, _after] = String.split(html, ~s(id="invite-cyfr"), parts: 2)
    assert before =~ ~s(id="door-switch")

    # A menu's item says what it does, to whom: none reads as done already.
    view |> element(here.(second) <> ~s( [data-test="person-menu"])) |> render_click()

    assert has_element?(
             view,
             here.(second) <> ~s( [data-test="person-clear-admin"]),
             ~r/Remove\s+this person\s+as administrator/
           )

    refute render(view) =~ "No longer an administrator"
    view |> element(here.(mira) <> ~s( [data-test="person-menu"])) |> render_click()

    actions =
      view |> element(here.(mira) <> ~s( [data-test="person-actions"])) |> render() |> words()

    # These two hold no @name here, and no id stands in a sentence for one.
    assert actions =~ "Make this person an administrator Remove this person Block this person"
    refute actions =~ "usr_"

    # A block answers in the row the person now has, under Blocked.
    view |> element(here.(mira) <> ~s( [data-test="person-block"])) |> render_click()
    answer_ask(view)
    blocked = ~s([data-test="blocked-row"])
    assert has_element?(view, blocked <> " " <> answer, "is blocked.")

    assert view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(answer) |> Enum.count() ==
             1

    refute has_element?(view, "#flash-info")

    # The next press takes the answer away.
    view |> element(blocked <> ~s( [data-test="blocked-menu"])) |> render_click()
    refute has_element?(view, answer)

    # The blocked row's menu names its acts' person as the members' does.
    # Each act is the menu's own row (`.menu`), which gives it its height
    # and its hover.
    assert has_element?(
             view,
             blocked <> ~s( .menu[data-test="blocked-actions"] > [data-test="unblock"])
           )

    menu = view |> element(blocked <> ~s( [data-test="blocked-actions"])) |> render() |> words()
    assert menu =~ "Unblock this person"
    assert menu =~ "Remove this person's disk"

    # An unblock leaves no row to answer in: it answers at Blocked's head.
    view |> element(blocked <> ~s( [data-test="unblock"])) |> render_click()
    answer_ask(view)
    refute has_element?(view, blocked)
    assert has_element?(view, "#blocked " <> answer, "is unblocked.")

    # The switch answers in its own part.
    view |> element(~s([data-test="door-switch-toggle"])) |> render_click()
    answer_ask(view)
    assert has_element?(view, "#door-switch " <> answer)
    refute has_element?(view, "#blocked " <> answer)
    refute has_element?(view, "#flash-info")
  end

  describe "System's Running now" do
    setup %{conn: conn} do
      person = test_user()
      conn = log_in_user(conn, person)
      athanor = seated_athanor()
      ctx = %{Sanctum.TestContext.local(:prism) | athanor_id: athanor.id}
      {:ok, conn: conn, athanor: athanor, ctx: ctx}
    end

    defp figure(view, name),
      do: view |> element(~s(#running-now [data-test="#{name}"])) |> render() |> words()

    test "tells anyone signed in the version and how much runs, each with the way to its page",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/settings/system")

      assert view |> element(~s([data-test="version"])) |> render() |> words() ==
               Prima.Version.current()

      assert has_element?(view, "#running-now h3", "Running now")
      assert figure(view, "running") == "0"
      assert figure(view, "in-flight") == "0"

      assert has_element?(
               view,
               ~s(#running-now a[href$="/executions?status=running"]),
               "Executions"
             )

      assert has_element?(view, ~s(#running-now a[href$="/activities"]), "Activities")
    end

    test "reads the requests in flight again as a request is announced",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/settings/system")
      assert figure(view, "in-flight") == "0"

      ctx = %{ctx | request_id: Prima.UUID7.request_id()}

      call =
        Prima.Decision.new(
          call_id: Prima.UUID7.generate_id("call"),
          request_id: ctx.request_id,
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          plane: :external,
          tool: "execution",
          action: "run",
          inserted_at: DateTime.utc_now(),
          admission: :admitted
        )

      :ok = Sanctum.Decisions.open(ctx, call, %{input: %{}})
      # Nothing announced it yet.
      assert figure(view, "in-flight") == "0"

      actor = Sanctum.Context.actor(ctx)

      :ok =
        Cyfr.Bus.broadcast(actor, Cyfr.Bus.requests(actor), Cyfr.Bus.Request.new(actor, :logged))

      wait_until(
        fn -> figure(view, "in-flight") == "1" end,
        5_000,
        "the request to show in flight"
      )

      assert figure(view, "running") == "0"
    end

    test "reads the executions running again as an execution is announced",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/settings/system")
      assert figure(view, "running") == "0"
      actor = Sanctum.Context.actor(ctx)

      {:ok, %{execution: run}} =
        Arca.Execution.admit(
          Arca.Test.SuiteBoot.instance(),
          %{
            id: "exec_system_#{System.unique_integer([:positive])}",
            reference: "r:local.system-hand:0.1.0",
            function: "api#run",
            user_id: ctx.user_id,
            athanor_id: ctx.athanor_id,
            origin: :interactive
          },
          reservation: %{budget_id: "bgt_#{System.unique_integer([:positive])}", cap: 4},
          grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
          verify: &Sanctum.ExecutionStanding.verify(Arca.Test.SuiteBoot.instance(), &1)
        )

      announce = fn kind ->
        :ok =
          Cyfr.Bus.broadcast(
            actor,
            Cyfr.Bus.executions(actor),
            Cyfr.Bus.Execution.new(actor, kind)
          )
      end

      announce.(:started)
      wait_until(fn -> figure(view, "running") == "1" end, 5_000, "the run to show running")

      {1, _, _, []} =
        Arca.Execution.mark_failed_if_running(
          Arca.Test.SuiteBoot.instance(),
          run.id,
          %{error_message: "ended"},
          Cyfr.Test.AttemptFixtures.standing(ctx.athanor_id)
        )

      announce.(:failed)
      wait_until(fn -> figure(view, "running") == "0" end, 5_000, "the run's end to show")
    end

    # A call of the athanor's admitted and not yet ended: one request in
    # flight once something announces it.
    defp open_call!(ctx, tool, action) do
      ctx = %{ctx | request_id: Prima.UUID7.request_id()}

      call =
        Prima.Decision.new(
          call_id: Prima.UUID7.generate_id("call"),
          request_id: ctx.request_id,
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          plane: :external,
          tool: tool,
          action: action,
          inserted_at: DateTime.utc_now(),
          admission: :admitted
        )

      :ok = Sanctum.Decisions.open(ctx, call, %{input: %{}})
      {ctx, call}
    end

    for kind <- ["schedule", "feed"] do
      test "counts a #{kind}'s fire in flight as it is announced, on the page already open",
           %{conn: conn, athanor: athanor} do
        {view, _html} = mount_athanor(conn, "/settings/system")
        assert figure(view, "in-flight") == "0"

        ctx = %{Sanctum.TestContext.local(:schedule) | athanor_id: athanor.id}
        {_ctx, _fire} = open_call!(ctx, "schedule", "fire")
        # Nothing announced it yet.
        assert figure(view, "in-flight") == "0"

        :telemetry.execute([:cyfr, :schedules, :fired], %{}, %{
          instance: Arca.Test.SuiteBoot.instance(),
          athanor_id: athanor.id,
          schedule_id: "sch_or_feed_1",
          kind: unquote(kind),
          occurrence_id: "occ_1",
          execution_id: "exec_1"
        })

        wait_until(
          fn -> figure(view, "in-flight") == "1" end,
          5_000,
          "the fire's request to show in flight"
        )
      end
    end

    test "counts a tincture's call in flight from its start to its stop, on the page already open",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/settings/system")
      assert figure(view, "in-flight") == "0"

      {ctx, call} = open_call!(ctx, "tincture", "invoke")
      actor = Sanctum.Context.actor(ctx)

      announce = fn kind ->
        :ok =
          Cyfr.Bus.broadcast(
            actor,
            Cyfr.Bus.tinctures(actor),
            Cyfr.Bus.Tinctures.new(actor, kind, %{request_id: ctx.request_id})
          )
      end

      announce.(:invoke_started)
      wait_until(fn -> figure(view, "in-flight") == "1" end, 5_000, "the call to show in flight")

      :ok = Sanctum.Decisions.close(ctx, call.call_id, %{result: {:ok, %{}}, duration_ms: 1})
      announce.(:invoke_stopped)
      wait_until(fn -> figure(view, "in-flight") == "0" end, 5_000, "the call's end to show")
    end

    test "says a list that could not be read could not be, never that nothing runs",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/settings/system")
      actor = Sanctum.Context.actor(ctx)
      tables = ~w(executions call_logs)

      {_result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          for table <- tables,
              do: Arca.Repo.query!("ALTER TABLE #{table} RENAME TO #{table}_unavailable")

          try do
            send(view.pid, Cyfr.Bus.Execution.new(actor, :started))
            send(view.pid, Cyfr.Bus.Request.new(actor, :logged))
            :sys.get_state(view.pid)
          after
            for table <- tables,
                do: Arca.Repo.query!("ALTER TABLE #{table}_unavailable RENAME TO #{table}")
          end
        end)

      assert figure(view, "running") == "Could not be read"
      assert figure(view, "in-flight") == "Could not be read"

      # Read again once the lists answer.
      send(view.pid, Cyfr.Bus.Execution.new(actor, :failed))
      send(view.pid, Cyfr.Bus.Request.new(actor, :logged))
      :sys.get_state(view.pid)
      assert figure(view, "running") == "0"
      assert figure(view, "in-flight") == "0"
    end
  end

  test "the request card names the page where a failed request with no execution is read", %{
    conn: conn
  } do
    person = test_user()
    {view, _html} = conn |> log_in_user(person) |> mount_athanor("/settings/system")

    assert has_element?(
             view,
             ~s(#request-stats [data-test="activities-link"][href$="/activities?time=1h"]),
             "Activities"
           )

    refute view |> element("#request-stats") |> render() =~ "Executions"

    # A failed call that starts no execution: revoking an invitation that
    # does not exist.
    {account, _html} = build_conn() |> log_in_user(person) |> mount_athanor("/settings/account")
    render_click(account, "invitation_revoke", %{"id" => "inv_missing"})

    {activities, _html} = build_conn() |> log_in_user(person) |> mount_athanor("/activities")
    assert has_element?(activities, "tr", ~r/invitation\.revoke.*failed/s)
  end

  test "the administrator reads the host's decisions and opens one, and no form closes an account",
       %{conn: conn} do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)

    # A refused call no athanor holds: a decision about the host.
    request_id = Prima.UUID7.request_id()

    anonymous =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        authenticated: false,
        permissions: [],
        request_id: request_id,
        via: :screen
      )

    {:error, _} = Sanctum.Gate.call_external("tools", anonymous, %{"action" => "list"})

    {:ok, [refused]} =
      Arca.DecisionLog.list_global(
        %Prima.Actor{instance: Arca.Test.SuiteBoot.instance(), platform_admin: true},
        request_id: request_id
      )

    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/platform")
    assert has_element?(view, "#host-decisions tr", ~r/tools\.list\s*refused/)

    view
    |> element(~s(#host-decisions button[phx-value-id="#{refused.call_id}"]))
    |> render_click()

    assert has_element?(view, "#host-decision dd", refused.call_id)

    # Closing an account for good is its account service's operator's act:
    # this CYFR keeps none to close.
    refute has_element?(view, "#tombstone-form")
    refute render(view) =~ "Close an account"

    # Someone who is not the administrator sees neither.
    person = test_user()
    {view, _html} = build_conn() |> log_in_user(person) |> mount_athanor("/settings/platform")
    refute has_element?(view, "#host-decisions")
  end

  # A key the platform administrator offers is shared from their own
  # vault; Settings holds no credential store of its own.
  test "a platform administrator's Settings offers no place to enter or list a key",
       %{conn: conn} do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    {view, html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")

    assert html =~ "People here"

    # No form makes a key: none names its kind or where it may go, and no
    # field takes a value.
    refute has_element?(view, ~s(select[name="kind"]))
    refute has_element?(view, ~s([name="destination_hosts"]))
    refute has_element?(view, ~s(input[type="password"]))

    # No card lists one: nothing on the page says a key is attach-only.
    refute html =~ "attach-only"
  end

  test "the page names each person, each allow waiting and each block by their name, or by " <>
         "their identifier while none is known",
       %{conn: conn} do
    instance = Arca.Test.SuiteBoot.instance()
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    n = System.unique_integer([:positive])
    held = test_user()
    record_namespace!(held)
    Sanctum.Test.People.admit!(held.user_id)
    blocked = test_user()
    record_namespace!(blocked)
    {:ok, _} = Sanctum.Door.Store.deny(instance, "person", blocked.user_id, ops.user_id)
    named = "per_" <> Prima.Digest.sha256_hex("named-#{n}")
    typed = "per_" <> Prima.Digest.sha256_hex("typed-#{n}")
    {:ok, _} = Sanctum.Door.Store.allow(instance, "identifier", named, ops.user_id, label: "fay")
    {:ok, _} = Sanctum.Door.Store.allow(instance, "identifier", typed, ops.user_id)

    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")

    assert has_element?(
             view,
             ~s([data-test="person"][data-id="#{held.user_id}"]),
             "@" <> held.namespace
           )

    refute has_element?(view, ~s([data-test="person"][data-id="#{blocked.user_id}"]))
    assert has_element?(view, ~s([data-test="blocked-row"]), "@" <> blocked.namespace)

    for name <- ["@fay", typed] do
      assert has_element?(
               view,
               ~s([data-test="waiting-row"]),
               ~r/#{Regex.escape(name)}\s*Can join, not joined yet/
             ),
             name
    end

    PrismWeb.Vocabulary.refute_vocabulary(view |> element("#invited") |> render())
    PrismWeb.Vocabulary.refute_vocabulary(view |> element("#people-here") |> render())

    # A day, in the reader's own zone once the page's script runs: when
    # someone came, and until when an allow or a link waits.
    assert has_element?(
             view,
             ~s([data-test="person"][data-id="#{held.user_id}"] time[data-local="day"])
           )

    assert has_element?(view, ~s([data-test="blocked-row"] time[data-local="day"]))

    # A blocked row's menu holds Unblock and Remove disk, which says what
    # it removes; the row itself offers no press of its own.
    row = ~s([data-test="blocked-row"])
    refute has_element?(view, row <> ~s( [data-test="unblock"]))
    view |> element(row <> ~s( [data-test="blocked-menu"])) |> render_click()
    assert has_element?(view, row <> ~s( [data-test="unblock"]), "Unblock")

    assert has_element?(
             view,
             row <> ~s( [data-test="door-remove-disk"][phx-value-person="#{blocked.user_id}"]),
             "Their files and their programs' folders and sign-ins here, for good"
           )

    # With no installation of the CYFR app, the page says nothing of them.
    refute has_element?(view, "#installs")
  end

  test "a block and an unblock each ask their own question and say what they did to whom, " <>
         "with a count only where there is one; the unblock that the private chats open again",
       %{conn: conn} do
    instance = Arca.Test.SuiteBoot.instance()
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    person = test_user()
    record_namespace!(person)
    {:ok, identifier} = Sanctum.Tenancy.Users.identifier(instance, person.user_id)
    {:ok, _} = Sanctum.Door.Store.allow(instance, "identifier", identifier, ops.user_id)
    name = "@" <> person.namespace

    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
    row = ~s([data-test="person"][data-id="#{person.user_id}"])
    view |> element(row <> ~s( [data-test="person-menu"])) |> render_click()
    view |> element(row <> ~s( [data-test="person-block"])) |> render_click()

    assert ask_card(view) == owner_ask("door.deny", name, "Block")

    assert ask_card(view).sentence ==
             "They are signed out, leave their chats, and cannot come back until you unblock them."

    denied = answer_ask(view)
    assert flash_text(view) == "#{name} is blocked."
    refute denied =~ "people signed out"
    assert {:error, :denied} = Sanctum.Door.admit_person(instance, %{id: person.user_id})
    refute has_element?(view, row)

    [%{id: deny_id}] =
      for %{effect: "deny", value: value} = entry <-
            elem({:ok, _} = Sanctum.Door.Store.list(instance), 1),
          value == identifier,
          do: entry

    blocked = ~s([data-test="blocked-row"][data-id="#{deny_id}"])
    view |> element(blocked <> ~s( [data-test="blocked-menu"])) |> render_click()
    view |> element(blocked <> ~s( [data-test="unblock"])) |> render_click()
    assert ask_card(view) == %{title: "Unblock #{name}?", sentence: nil, label: "Unblock"}

    # Unblocking lets somebody in: its button is no danger.
    refute view |> element("#system-layer [data-test=ask-act]") |> render() =~ "bg-red"
    answer_ask(view)

    assert flash_text(view) ==
             "#{name} is unblocked. They come in only with an invitation, or while anyone may join."

    # Unblocked, they are not here, and are asked in
    # as anyone is.
    assert {:error, :not_allowed} = Sanctum.Door.admit_person(instance, %{id: person.user_id})
    refute has_element?(view, row)
  end

  test "an @name of someone never here is blocked from the Blocked part, which always offers " <>
         "it, taking the invitation open for it; an @name nobody holds blocks nothing",
       %{conn: conn} do
    instance = Arca.Test.SuiteBoot.instance()
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    Sanctum.Test.People.admit!(ops.user_id)

    tls = Sanctum.Test.DirectoryServer.tls()
    Sanctum.Test.DirectoryServer.listen!()
    Sanctum.Test.DirectoryServer.seam!(tls)
    directory = Sanctum.Test.DirectoryServer.start!(tls)
    account = Sanctum.Test.DirectoryServer.account!(directory.dir, directory.url)
    n = System.unique_integer([:positive])
    [lou, nobody] = ["lou-#{n}", "nobody-#{n}"]
    RegistryStub.handles!(%{lou => account.identifier}, directory.url)

    admin = Sanctum.TestContext.session!(ops.user_id) |> Map.put(:platform_admin, true)
    {:ok, %{invitation: invitation, code: code}} = Sanctum.Invitations.create(admin, nil, lou)

    denies = fn ->
      for %{effect: "deny"} = entry <- elem({:ok, _} = Sanctum.Door.Store.list(instance), 1),
          do: entry
    end

    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")

    # Nobody is blocked, and the part is there, its one press and the line
    # saying whom it is for.
    refute has_element?(view, ~s([data-test="blocked-row"]))
    assert has_element?(view, ~s(#blocked [data-test="block-name-open"]), "Block an @name")

    assert has_element?(
             view,
             ~s(#blocked [data-test="block-name-words"]),
             "For someone who is not here: they can never come in, by any link."
           )

    refute has_element?(view, "#block-name-form")
    view |> element(~s([data-test="block-name-open"])) |> render_click()

    # The block is asked as every block is, and nothing is written before
    # the yes.
    view |> form("#block-name-form", %{"name" => "@" <> lou}) |> render_submit()
    assert ask_card(view) == owner_ask("door.deny", "@" <> lou, "Block")
    assert denies.() == []

    answer_ask(view)
    assert flash_text(view) == "@#{lou} is blocked. Their invitation is cancelled."

    assert {:error, :denied} = Sanctum.Door.admit_identifier(instance, account.identifier)
    assert %DateTime{} = Arca.Repo.get!(Arca.Schemas.Invitation, invitation.id).revoked_at
    assert {:error, :invitation_invalid} = Sanctum.Invitations.lookup(instance, code)
    assert has_element?(view, ~s([data-test="blocked-row"]), "@" <> lou)
    refute has_element?(view, ~s(#invited [data-test="invited-row"]), "@" <> lou)
    refute has_element?(view, "#block-name-form")

    # An @name nobody holds is said as such, before any question, since
    # the question is about the account it stands for, and the field stays
    # open.
    view |> element(~s([data-test="block-name-open"])) |> render_click()
    view |> form("#block-name-form", %{"name" => nobody}) |> render_submit()
    assert ask_card(view) == nil

    # Said under the field it is about, which its label and the field name.
    field = view |> element(~s(#block-name-form input[name="name"])) |> render()
    [id] = field |> LazyHTML.from_fragment() |> LazyHTML.attribute("id")
    assert field =~ ~s(aria-describedby="#{id}-refusal")
    assert has_element?(view, ~s(#block-name-form label[for="#{id}"]), "The @name to block")

    assert has_element?(
             view,
             "##{id}-refusal[role=alert]",
             "No one has that @name yet: check the spelling, or ask them to get one."
           )

    refute has_element?(view, "#flash-error")
    assert [%{label: ^lou}] = denies.()
    assert has_element?(view, "#block-name-form")

    # It goes when the field is changed, and when the form is sent again.
    view |> form("#block-name-form", %{"name" => nobody <> "x"}) |> render_change()
    refute has_element?(view, "#block-name-form [data-refusal]")
    view |> form("#block-name-form", %{"name" => nobody}) |> render_submit()
    assert has_element?(view, "#block-name-form [data-refusal]")
    view |> form("#block-name-form", %{"name" => "@" <> lou}) |> render_submit()
    refute has_element?(view, "#block-name-form [data-refusal]")
  end

  test "an @name field is one field: its ring is drawn around the whole of it, never inside " <>
         "beside the @",
       %{conn: conn} do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
    view |> element(~s([data-test="block-name-open"])) |> render_click()

    for field <- ["#invitation-name-0", "#block-name-0"] do
      [label] =
        view
        |> render()
        |> LazyHTML.from_document()
        |> LazyHTML.query("div:has(> #{field})")
        |> Enum.to_list()

      label_classes = label |> LazyHTML.attribute("class") |> hd() |> String.split()

      input_classes =
        view
        |> element(field)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("class")
        |> hd()
        |> String.split()

      assert "has-focus-visible:outline-3" in label_classes, field
      assert "focus-visible:outline-none" in input_classes, field
      refute Enum.any?(input_classes, &(&1 =~ ~r/^focus.*:(ring|outline-[0-9])/)), field
    end
  end

  test "the people the page could not read are said, never nobody", %{conn: conn} do
    # The page's session read the door within its bound and is trusted for
    # it, so the outage below fails the list's own read, not the session's,
    # which asks the same door.
    Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 600_000)
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    Sanctum.Test.People.admit!(ops.user_id)

    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
    assert has_element?(view, ~s([data-test="person"]))

    Arca.Repo.query!("ALTER TABLE server_allowlist RENAME TO server_allowlist_unavailable")

    ExUnit.CaptureLog.capture_log(fn ->
      send(view.pid, :load)
      render(view)
    end)

    Arca.Repo.query!("ALTER TABLE server_allowlist_unavailable RENAME TO server_allowlist")

    assert has_element?(view, ~s([data-test="door-unread"]), "The people here could not be read")
    refute has_element?(view, ~s([data-test="person"]))
  end

  test "an allow whose person never came is cancelled after asking, and comes in only by an " <>
         "invitation after",
       %{conn: conn} do
    instance = Arca.Test.SuiteBoot.instance()
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    Sanctum.Test.People.admit!(ops.user_id)
    id = "per_" <> Prima.Digest.sha256_hex("waiting-#{System.unique_integer([:positive])}")
    {:ok, allow} = Sanctum.Door.Store.allow(instance, "identifier", id, ops.user_id, label: "gil")

    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")

    view
    |> element(~s([data-test="waiting-cancel"][phx-value-id="#{allow.id}"]))
    |> render_click()

    assert ask_card(view) == %{
             title: "Cancel @gil's place here?",
             sentence: nil,
             label: "Cancel their place"
           }

    assert {:ok, :allowed} = Sanctum.Door.admit_identifier(instance, id)

    answer_ask(view)
    assert flash_text(view) == "@gil's place here is cancelled."
    assert {:error, :not_found} = Sanctum.Door.Store.get(instance, allow.id)
    assert {:error, :not_allowed} = Sanctum.Door.admit_identifier(instance, id)
    # The door's list is the whole suite's CYFR's: this test answers for
    # the place it made, whoever else is waiting there.
    refute has_element?(view, ~s([data-test="waiting-cancel"][phx-value-id="#{allow.id}"]))
  end

  # No page test has a CYFR of its own to find nobody invited in: the
  # part is drawn alone, with none.
  test "the Invited part says nobody is invited when no invitation waits and no place is kept, and never beside one" do
    part = fn assigns ->
      Phoenix.LiveViewTest.render_component(
        &PrismWeb.SettingsLive.PeopleLive.invited/1,
        Keyword.merge([invitations: [], waiting: [], people: []], assigns)
      )
      |> LazyHTML.from_fragment()
    end

    none = part.([])
    words = none |> LazyHTML.query(~s(#invited [data-test="invited-none"])) |> LazyHTML.text()
    assert String.trim(words) == "Nobody is invited now."
    assert none |> LazyHTML.query("li") |> Enum.count() == 0

    # An invitation used or cancelled is none waiting.
    used = part.(invitations: [%{id: "inv_1", state: "revoked", name: "ada"}])
    assert used |> LazyHTML.query(~s([data-test="invited-none"])) |> Enum.count() == 1

    waiting = part.(waiting: [%{id: "dor_1", name: "gil"}])
    assert waiting |> LazyHTML.query(~s([data-test="invited-none"])) |> Enum.count() == 0
    assert waiting |> LazyHTML.query(~s([data-test="waiting-row"])) |> Enum.count() == 1

    # A list that could not be read is said so, never as nobody.
    unread = part.(unread: "The invitations could not be read: the store is unavailable")
    assert unread |> LazyHTML.query(~s([data-test="invited-none"])) |> Enum.count() == 0
    assert unread |> LazyHTML.query(~s([data-test="invitations-unread"])) |> Enum.count() == 1
  end

  # A question is about what it showed: where that is another thing at
  # the yes, nothing is done, and the page says so and shows it as it is.
  describe "a question answered after what it showed changed" do
    defp newcomer_account! do
      tls = Sanctum.Test.DirectoryServer.tls()
      Sanctum.Test.DirectoryServer.listen!()
      Sanctum.Test.DirectoryServer.seam!(tls)
      directory = Sanctum.Test.DirectoryServer.start!(tls)
      account = Sanctum.Test.DirectoryServer.account!(directory.dir, directory.url)
      head = Sanctum.Test.DirectoryServer.cached!(account)

      {directory,
       %{
         identifier: account.identifier,
         directory_url: directory.url,
         head_hash: head.head_hash
       }}
    end

    defp administrator!(conn) do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      Sanctum.Test.People.admit!(ops.user_id)
      {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
      {ops, view}
    end

    test "Block by @name blocks the account it was asked about, and none the name stands " <>
           "for by the yes",
         %{conn: conn} do
      instance = Arca.Test.SuiteBoot.instance()
      {directory, first} = newcomer_account!()
      second = Sanctum.Test.DirectoryServer.account!(directory.dir, directory.url)
      name = "lou-#{System.unique_integer([:positive])}"
      RegistryStub.handles!(%{name => first.identifier}, directory.url)
      {_ops, view} = administrator!(conn)

      view |> element(~s([data-test="block-name-open"])) |> render_click()
      view |> form("#block-name-form", %{"name" => name}) |> render_submit()
      assert ask_card(view).title == "Block @#{name}?"

      # The registry gives the name to another account before the yes.
      RegistryStub.handles!(%{name => second.identifier}, directory.url)
      answer_ask(view)

      assert view |> element(@refused) |> render() =~
               "@#{name} belongs to another account now than when you were asked, so nobody was " <>
                 "blocked"

      for identifier <- [first.identifier, second.identifier] do
        assert {:ok, false} = Sanctum.Door.Store.denied(instance, nil, identifier)
      end

      refute has_element?(view, ~s([data-test="blocked-row"]))
    end

    test "Cancel of a waiting place puts out nobody who came in meanwhile", %{conn: conn} do
      instance = Arca.Test.SuiteBoot.instance()
      {_directory, account} = newcomer_account!()
      {ops, view} = administrator!(conn)

      {:ok, allow} =
        Sanctum.Door.Store.allow(instance, "identifier", account.identifier, ops.user_id,
          label: "gil"
        )

      send(view.pid, :load)
      render(view)

      view
      |> element(~s([data-test="waiting-cancel"][phx-value-id="#{allow.id}"]))
      |> render_click()

      assert ask_card(view).title == "Cancel @gil's place here?"
      # One Cancel on the card: its no keeps the place.
      assert has_element?(view, "#system-layer [data-test=prompt-dismiss]", "Keep it")

      # They come in before the yes.
      {:ok, %{person: gil}} = Sanctum.Newcomer.admit(instance, :open, account)
      answer_ask(view)

      assert error_text(view) == "@gil joined meanwhile, so their place was not cancelled."
      assert {:ok, :allowed} = Sanctum.Door.admit_person(instance, gil)
      assert {:ok, %{effect: "allow"}} = Sanctum.Door.Store.get(instance, allow.id)
      assert has_element?(view, ~s([data-test="person"][data-id="#{gil.id}"]))
    end

    test "Remove says a sign-out only where one happened: once anyone may join, it removes " <>
           "nothing, and Cancel of a place promises no invitation-only",
         %{conn: conn} do
      instance = Arca.Test.SuiteBoot.instance()
      person = test_user()
      record_namespace!(person)
      Sanctum.Test.People.admit!(person.user_id)
      {ops, view} = administrator!(conn)
      row = ~s([data-test="person"][data-id="#{person.user_id}"])
      view |> element(row <> ~s( [data-test="person-menu"])) |> render_click()
      view |> element(row <> ~s( [data-test="person-remove"])) |> render_click()

      # Another administrator lets anyone join before the yes.
      {:ok, _} = Sanctum.Door.Store.allow(instance, "wildcard", "*", ops.user_id)
      answer_ask(view)

      assert error_text(view) ==
               "Anyone with this CYFR's link can join now, so @#{person.namespace} was not removed."

      refute has_element?(view, @said)
      assert {:ok, :allowed} = Sanctum.Door.admit_person(instance, %{id: person.user_id})
      {:ok, own} = Sanctum.Tenancy.Users.identifier(instance, person.user_id)
      assert {:ok, true} = Sanctum.Door.Store.allowed(instance, "identifier", own)

      # A waiting place while anyone may join: the question says they can
      # still come in by the link.
      id = "per_" <> Prima.Digest.sha256_hex("open-#{System.unique_integer([:positive])}")

      {:ok, allow} =
        Sanctum.Door.Store.allow(instance, "identifier", id, ops.user_id, label: "kit")

      send(view.pid, :load)
      render(view)

      view
      |> element(~s([data-test="waiting-cancel"][phx-value-id="#{allow.id}"]))
      |> render_click()

      assert ask_card(view).sentence == "They can still join by this CYFR's link."
    end

    test "the switch asked about as it stood changes nothing once another turned it",
         %{conn: conn} do
      instance = Arca.Test.SuiteBoot.instance()
      {ops, view} = administrator!(conn)
      view |> element(~s([data-test="door-switch-toggle"])) |> render_click()
      {:ok, _} = Sanctum.Door.Store.allow(instance, "wildcard", "*", ops.user_id)
      answer_ask(view)

      assert view |> element(@refused) |> render() =~ "someone turned it on meanwhile"

      assert view |> element(~s([data-test="door-switch-toggle"])) |> render() =~
               ~s(aria-checked="true")
    end

    # Every question of the page against what another administrator can do
    # first: the yes does nothing and says what changed, of whom, never by
    # an entry's id.
    defp someone_here!(instance) do
      zed = test_user()
      record_namespace!(zed)
      Sanctum.Test.People.admit!(zed.user_id)
      {:ok, row} = Sanctum.Tenancy.Users.get(instance, zed.user_id)
      {zed, row, "@" <> zed.namespace}
    end

    defp ask_remove(view, zed) do
      row = ~s([data-test="person"][data-id="#{zed.user_id}"])
      view |> element(row <> ~s( [data-test="person-menu"])) |> render_click()
      view |> element(row <> ~s( [data-test="person-remove"])) |> render_click()
    end

    test "a Remove another administrator answered first by a block, a removal or the mark " <>
           "says so, and removes nothing",
         %{conn: conn} do
      instance = Arca.Test.SuiteBoot.instance()
      {ops, view} = administrator!(conn)
      rook = Sanctum.TestContext.session!(ops.user_id) |> Map.put(:platform_admin, true)

      # Blocked meanwhile.
      {zed, _row, name} = someone_here!(instance)
      send(view.pid, :load)
      render(view)
      ask_remove(view, zed)

      {:ok, _} =
        Sanctum.Providers.Door.handle(rook, %{"action" => "deny", "value" => zed.user_id})

      answer_ask(view)
      assert error_text(view) == "#{name} was blocked meanwhile, so they were not removed."

      # Removed meanwhile.
      {ida, _row, name} = someone_here!(instance)
      send(view.pid, :load)
      render(view)
      ask_remove(view, ida)
      {:ok, own} = Sanctum.Tenancy.Users.identifier(instance, ida.user_id)
      {:ok, entries} = Sanctum.Door.Store.list(instance)
      allow = Enum.find(entries, &(&1.value == own and &1.effect == "allow"))

      {:ok, _} =
        Sanctum.Providers.Door.handle(rook, %{
          "action" => "remove",
          "id" => allow.id,
          "effect" => "allow"
        })

      answer_ask(view)
      assert error_text(view) == "#{name} was removed meanwhile."

      # Made an administrator meanwhile.
      {kit, row, name} = someone_here!(instance)
      send(view.pid, :load)
      render(view)
      ask_remove(view, kit)
      {:ok, _} = Sanctum.Tenancy.Users.mark_platform_admin(instance, row, ops.user_id)
      answer_ask(view)
      assert error_text(view) == "#{name} is an administrator now, so they were not removed."
      assert {:ok, :allowed} = Sanctum.Door.admit_person(instance, %{id: kit.user_id})
    end

    test "an Unblock another administrator answered first says so, never an entry's id",
         %{conn: conn} do
      instance = Arca.Test.SuiteBoot.instance()
      {ops, view} = administrator!(conn)
      {zed, _row, name} = someone_here!(instance)
      rook = Sanctum.TestContext.session!(ops.user_id) |> Map.put(:platform_admin, true)

      {:ok, deny} =
        Sanctum.Providers.Door.handle(rook, %{"action" => "deny", "value" => zed.user_id})

      send(view.pid, :load)
      render(view)

      blocked = ~s([data-test="blocked-row"][data-id="#{deny.id}"])
      view |> element(blocked <> ~s( [data-test="blocked-menu"])) |> render_click()
      view |> element(blocked <> ~s( [data-test="unblock"])) |> render_click()

      {:ok, _} =
        Sanctum.Providers.Door.handle(rook, %{
          "action" => "remove",
          "id" => deny.id,
          "effect" => "deny"
        })

      answer_ask(view)

      assert error_text(view) ==
               "#{name} is not blocked any more: someone unblocked them meanwhile."

      refute error_text(view) =~ deny.id
    end

    # Two changes in a row: never an entry's id, never a raw not-found.
    test "an Unblock answered first by an unblock and a new block says so without an id",
         %{conn: conn} do
      instance = Arca.Test.SuiteBoot.instance()
      {ops, view} = administrator!(conn)
      {zed, _row, name} = someone_here!(instance)
      rook = Sanctum.TestContext.session!(ops.user_id) |> Map.put(:platform_admin, true)

      {:ok, deny} =
        Sanctum.Providers.Door.handle(rook, %{"action" => "deny", "value" => zed.user_id})

      send(view.pid, :load)
      render(view)
      blocked = ~s([data-test="blocked-row"][data-id="#{deny.id}"])
      view |> element(blocked <> ~s( [data-test="blocked-menu"])) |> render_click()
      view |> element(blocked <> ~s( [data-test="unblock"])) |> render_click()

      {:ok, _} =
        Sanctum.Providers.Door.handle(rook, %{
          "action" => "remove",
          "id" => deny.id,
          "effect" => "deny"
        })

      {:ok, again} =
        Sanctum.Providers.Door.handle(rook, %{"action" => "deny", "value" => zed.user_id})

      refute again.id == deny.id
      answer_ask(view)

      assert error_text(view) ==
               "#{name} was blocked again meanwhile, so they were not unblocked."

      assert {:error, :denied} = Sanctum.Door.admit_person(instance, %{id: zed.user_id})
    end

    test "a Remove answered first by a removal and a return says a change, never an id",
         %{conn: conn} do
      instance = Arca.Test.SuiteBoot.instance()
      {_ops, view} = administrator!(conn)
      {zed, _row, name} = someone_here!(instance)
      send(view.pid, :load)
      render(view)
      ask_remove(view, zed)

      {:ok, own} = Sanctum.Tenancy.Users.identifier(instance, zed.user_id)
      {:ok, entries} = Sanctum.Door.Store.list(instance)
      allow = Enum.find(entries, &(&1.value == own and &1.effect == "allow"))
      {:ok, _} = Sanctum.Door.Store.remove(instance, allow.id, "allow")
      Sanctum.Test.People.admit!(zed.user_id)
      answer_ask(view)

      text = error_text(view)

      assert text ==
               "#{name} changed meanwhile, so #{name} was not removed. The page shows them as " <>
                 "they are now."

      refute text =~ allow.id
      assert {:ok, :allowed} = Sanctum.Door.admit_person(instance, %{id: zed.user_id})
    end

    test "a Cancel of a place cancelled first, and a Block of someone made an administrator " <>
           "first, say so",
         %{conn: conn} do
      instance = Arca.Test.SuiteBoot.instance()
      {ops, view} = administrator!(conn)
      id = "per_" <> Prima.Digest.sha256_hex("gone-#{System.unique_integer([:positive])}")

      {:ok, allow} =
        Sanctum.Door.Store.allow(instance, "identifier", id, ops.user_id, label: "gil")

      send(view.pid, :load)
      render(view)

      view
      |> element(~s([data-test="waiting-cancel"][phx-value-id="#{allow.id}"]))
      |> render_click()

      {:ok, _} = Sanctum.Door.Store.remove(instance, allow.id, "allow")
      answer_ask(view)
      assert error_text(view) == "@gil's place was cancelled meanwhile."

      {kit, row, name} = someone_here!(instance)
      send(view.pid, :load)
      render(view)
      person = ~s([data-test="person"][data-id="#{kit.user_id}"])
      view |> element(person <> ~s( [data-test="person-menu"])) |> render_click()
      view |> element(person <> ~s( [data-test="person-block"])) |> render_click()
      {:ok, _} = Sanctum.Tenancy.Users.mark_platform_admin(instance, row, ops.user_id)
      answer_ask(view)
      assert error_text(view) == "#{name} is an administrator now, so they were not blocked."
    end
  end

  # A block, however it is pressed, takes every open invitation for the
  # person's @name and the ones they made, and says so.
  test "a block from a person's row withdraws the invitations open for their @name and those " <>
         "they made, and says so",
       %{conn: conn} do
    instance = Arca.Test.SuiteBoot.instance()
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    otto = test_user()
    record_namespace!(otto)
    Sanctum.Test.People.admit!(otto.user_id)
    admin = Sanctum.TestContext.session!(ops.user_id) |> Map.put(:platform_admin, true)
    {:ok, %{invitation: for_otto}} = Sanctum.Invitations.create(admin, nil, otto.namespace)
    {:ok, thread} = Sanctum.SharedThreads.create(instance, otto.user_id, "Otto's")

    {:ok, %{invitation: by_otto}} =
      Sanctum.Invitations.create(Sanctum.TestContext.session!(otto.user_id), thread.id)

    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
    row = ~s([data-test="person"][data-id="#{otto.user_id}"])
    view |> element(row <> ~s( [data-test="person-menu"])) |> render_click()
    view |> element(row <> ~s( [data-test="person-block"])) |> render_click()
    answer_ask(view)

    assert flash_text(view) == "@#{otto.namespace} is blocked. Their 2 invitations are cancelled."

    for %{id: id} <- [for_otto, by_otto],
        do: assert(%DateTime{} = Arca.Repo.get!(Arca.Schemas.Invitation, id).revoked_at)

    refute has_element?(view, ~s(#invited [data-test="invited-row"]), "@" <> otto.namespace)
  end

  test "the link just made goes from People once it is cancelled elsewhere, and a made time " <>
         "is never what a long title cuts",
       %{conn: conn} do
    instance = Arca.Test.SuiteBoot.instance()
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
    view |> form("#invitation-form", %{"name" => ""}) |> render_submit()
    assert has_element?(view, ~s([data-test="invitation-new"]))

    [%{id: id}] =
      Arca.Repo.all(from(i in Arca.Schemas.Invitation, where: i.issued_by == ^ops.user_id))

    admin = Sanctum.TestContext.session!(ops.user_id) |> Map.put(:platform_admin, true)
    {:ok, _} = Sanctum.Invitations.revoke(admin, id)

    wait_until(
      fn -> not has_element?(view, ~s([data-test="invitation-new"])) end,
      2_000,
      "the link cancelled elsewhere"
    )

    {:ok, thread} =
      Sanctum.SharedThreads.create(instance, ops.user_id, String.duplicate("Orders ", 12))

    {:ok, _} = Sanctum.Invitations.create(admin, thread.id)
    send(view.pid, :load)
    line = view |> element(~s([data-test="invited-line"])) |> render()
    refute line =~ "truncate"
    assert line =~ ~s(data-test="invitation-made")
  end

  # Several changes in a moment are one reading of the page's lists.
  test "six changes at once read the invitations once", %{conn: conn} do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
    render(view)
    test = self()
    handler = "people-reads-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:arca, :repo, :query],
      fn _e, _m, meta, _ ->
        if meta[:source] == "invitations", do: send(test, :invitations_read)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    :sys.suspend(view.pid)

    for _ <- 1..6,
        do: send(view.pid, %Cyfr.Bus.Notify{athanor_id: :platform, kind: :people_changed})

    :sys.resume(view.pid)
    render(view)
    :telemetry.detach(handler)

    assert_received :invitations_read
    refute_received :invitations_read
  end

  test "a Remove asked about someone removes their allow alone: a block another administrator " <>
         "made meanwhile stays, and the page says the entry changed",
       %{conn: conn} do
    instance = Arca.Test.SuiteBoot.instance()
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    person = test_user()
    {:ok, id} = Sanctum.Tenancy.Users.identifier(instance, person.user_id)
    {:ok, allow} = Sanctum.Door.Store.allow(instance, "identifier", id, ops.user_id)

    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")
    row = ~s([data-test="person"][data-id="#{person.user_id}"])
    view |> element(row <> ~s( [data-test="person-menu"])) |> render_click()
    view |> element(row <> ~s( [data-test="person-remove"])) |> render_click()
    assert ask_card(view).title =~ "Remove"

    # A second administrator blocks the account while the sheet is up.
    second = test_user()
    {:ok, row2} = Sanctum.Tenancy.Users.get(instance, second.user_id)
    {:ok, _} = Sanctum.Tenancy.Users.mark_platform_admin(instance, row2, ops.user_id)

    {:ok, _deny} =
      Sanctum.Providers.Door.handle(Sanctum.TestContext.session!(second.user_id), %{
        "action" => "deny",
        "value" => id
      })

    html = answer_ask(view)
    assert {:error, :denied} = Sanctum.Door.admit_identifier(instance, id)
    assert {:ok, %{effect: "deny"}} = Sanctum.Door.Store.get(instance, allow.id)
    assert html =~ "changed"
  end

  test "a list that could not be read says so with the refusal's sentence, never that there is none",
       %{conn: conn} do
    # The page's session read the door at its mount and is trusted within
    # its bound, so the outage fails the lists' own reads, not the
    # session's, which asks the same door.
    Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 600_000)
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")

    Arca.Repo.query!("ALTER TABLE invitations RENAME TO invitations_unavailable")
    Arca.Repo.query!("ALTER TABLE server_allowlist RENAME TO server_allowlist_unavailable")

    try do
      ExUnit.CaptureLog.capture_log(fn ->
        send(view.pid, :load)
        render(view)
      end)
    after
      Arca.Repo.query!("ALTER TABLE invitations_unavailable RENAME TO invitations")
      Arca.Repo.query!("ALTER TABLE server_allowlist_unavailable RENAME TO server_allowlist")
    end

    assert has_element?(
             view,
             ~s([data-test="door-unread"]),
             "The people here could not be read: "
           )

    assert has_element?(
             view,
             ~s([data-test="invitations-unread"]),
             "The invitations could not be read: "
           )

    refute has_element?(view, ~s([data-test="invited-none"]))
  end

  describe "a read that fails after the page was drawn" do
    setup %{conn: conn} do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      %{conn: log_in_user(conn, ops)}
    end

    # The page reads again; its process answers the render only after.
    defp read_again(view) do
      ExUnit.CaptureLog.capture_log(fn ->
        send(view.pid, :load)
        render(view)
      end)

      render(view)
    end

    test "the platform settings that could not be read show no revision as current, and no " <>
           "setting to save",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/settings/platform")
      assert has_element?(view, "#platform-settings")
      Arca.Repo.query!("ALTER TABLE platform_settings RENAME TO platform_settings_unavailable")
      read_again(view)

      assert has_element?(
               view,
               ~s([data-test="settings-unread"]),
               "The platform settings could not be read"
             )

      refute has_element?(view, "#platform-settings")
      refute has_element?(view, ~s([data-test="setting"]))
      refute has_element?(view, ~s([data-test="settings-save"]))
    end

    test "the host's decisions that could not be read say so, never that there are none",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/settings/platform")
      Arca.Repo.query!("ALTER TABLE decision_logs RENAME TO decision_logs_unavailable")
      html = read_again(view)

      assert has_element?(
               view,
               ~s([data-test="decisions-unread"]),
               "The decisions about the host could not be read"
             )

      refute html =~ "No decisions about the host yet"
    end
  end

  test "people are admitted under their account's name, which the people here and their " <>
         "public address show",
       %{conn: conn} do
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)

    tls = Sanctum.Test.DirectoryServer.tls()
    Sanctum.Test.DirectoryServer.listen!()
    Sanctum.Test.DirectoryServer.seam!(tls)
    directory = Sanctum.Test.DirectoryServer.start!(tls)

    [invited, joined, refused] =
      for _ <- 1..3 do
        account = Sanctum.Test.DirectoryServer.account!(directory.dir, directory.url)
        head = Sanctum.Test.DirectoryServer.cached!(account)

        %{
          identifier: account.identifier,
          directory_url: directory.url,
          head_hash: head.head_hash
        }
      end

    n = System.unique_integer([:positive])
    [mira, oren, wren] = for name <- ["mira", "oren", "wren"], do: "#{name}-#{n}"

    RegistryStub.handles!(
      %{mira => invited.identifier, oren => joined.identifier, wren => refused.identifier},
      directory.url
    )

    # One comes in by an invitation, one while anyone may join, and the
    # third, after the switch went off, is refused at the door.
    instance = Arca.Test.SuiteBoot.instance()
    admin = Sanctum.TestContext.session!(ops.user_id) |> Map.put(:platform_admin, true)
    {:ok, %{code: code}} = Sanctum.Invitations.create(admin, nil)
    {:ok, hash} = Sanctum.Invitations.code_hash(code)

    {:ok, %{person: first}} = Sanctum.Newcomer.admit(instance, {:invitation, hash}, invited)
    {:ok, _} = Sanctum.Door.Store.allow(instance, "wildcard", "*", ops.user_id)
    {:ok, %{person: second}} = Sanctum.Newcomer.admit(instance, :open, joined)
    :ok = Sanctum.Door.Store.switch_off(instance)

    assert {:error, {:door, :not_allowed}} = Sanctum.Newcomer.admit(instance, :open, refused)

    {view, _html} = conn |> log_in_user(ops) |> mount_athanor("/settings/people")

    for {person, name} <- [{first, mira}, {second, oren}] do
      assert has_element?(view, ~s([data-test="person"][data-id="#{person.id}"]), "@" <> name),
             name
    end

    refute render(view) =~ wren

    # Each one's athanor is at their name.
    for {person, name} <- [{first, mira}, {second, oren}] do
      assert {:ok, %{slug: ^name}} = Sanctum.Tenancy.Athanors.get_by_owner(instance, person.id)
    end
  end

  test "every administrator's open page shows who came in, each invitation made, used or " <>
         "taken back, an administrator made and a block, without a reload",
       %{conn: conn} do
    instance = Arca.Test.SuiteBoot.instance()
    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
    Sanctum.Test.People.admit!(ops.user_id)
    other = test_user()
    record_namespace!(other)
    Sanctum.Test.People.admit!(other.user_id)
    {:ok, row} = Sanctum.Tenancy.Users.get(instance, other.user_id)
    {:ok, _} = Sanctum.Tenancy.Users.mark_platform_admin(instance, row, ops.user_id)
    member = test_user()
    record_namespace!(member)
    Sanctum.Test.People.admit!(member.user_id)

    tls = Sanctum.Test.DirectoryServer.tls()
    Sanctum.Test.DirectoryServer.listen!()
    Sanctum.Test.DirectoryServer.seam!(tls)
    directory = Sanctum.Test.DirectoryServer.start!(tls)

    [invited, joined, never] =
      for _ <- 1..3 do
        account = Sanctum.Test.DirectoryServer.account!(directory.dir, directory.url)
        head = Sanctum.Test.DirectoryServer.cached!(account)

        %{
          identifier: account.identifier,
          directory_url: directory.url,
          head_hash: head.head_hash
        }
      end

    n = System.unique_integer([:positive])
    [ivy, joe, kit] = for name <- ["ivy", "joe", "kit"], do: "#{name}-#{n}"

    RegistryStub.handles!(
      %{ivy => invited.identifier, joe => joined.identifier, kit => never.identifier},
      directory.url
    )

    # Both administrators have the page open.
    [view, _other_view] =
      views =
      for {person, conn} <- [{ops, conn}, {other, build_conn()}] do
        {view, _html} = conn |> log_in_user(person) |> mount_athanor("/settings/people")
        view
      end

    shown = fn selector, text, what, views ->
      for view <- views,
          do: wait_until(fn -> has_element?(view, selector, text) end, 2_000, what)
    end

    gone = fn selector, text, what, views ->
      for view <- views,
          do: wait_until(fn -> not has_element?(view, selector, text) end, 2_000, what)
    end

    invited_row = ~s(#invited [data-test="invited-row"])
    admin = Sanctum.TestContext.session!(ops.user_id) |> Map.put(:platform_admin, true)

    # An invitation made, and one taken back, by an administrator elsewhere.
    {:ok, %{invitation: made}} = Sanctum.Invitations.create(admin, nil, "uj-made-#{n}")
    shown.(invited_row, "@uj-made-#{n}", "the invitation made", views)
    {:ok, _} = Sanctum.Invitations.revoke(admin, made.id)
    gone.(invited_row, "@uj-made-#{n}", "the invitation taken back", views)

    # An invitation used by the newcomer it was for.
    {:ok, %{code: code}} = Sanctum.Invitations.create(admin, nil, ivy)
    shown.(invited_row, "@" <> ivy, "the invitation for the newcomer", views)
    {:ok, hash} = Sanctum.Invitations.code_hash(code)
    {:ok, %{person: first}} = Sanctum.Newcomer.admit(instance, {:invitation, hash}, invited)

    shown.(
      ~s([data-test="person"][data-id="#{first.id}"]),
      "@" <> ivy,
      "the invited one here",
      views
    )

    gone.(invited_row, "@" <> ivy, "the invitation used", views)

    # Someone in while anyone may join, the switch written below the page.
    {:ok, _} = Sanctum.Door.Store.allow(instance, "wildcard", "*", ops.user_id)
    {:ok, %{person: second}} = Sanctum.Newcomer.admit(instance, :open, joined)

    shown.(
      ~s([data-test="person"][data-id="#{second.id}"]),
      "@" <> joe,
      "the one who joined",
      views
    )

    # A thread's invitation used by someone already here, on the page of
    # the administrator who sits in the thread.
    {:ok, thread} = Sanctum.SharedThreads.create(instance, ops.user_id, "Live thread #{n}")
    {:ok, %{code: code}} = Sanctum.Invitations.create(admin, thread.id)
    shown.(invited_row, "Live thread #{n}", "the thread's invitation", [view])
    {:ok, hash} = Sanctum.Invitations.code_hash(code)
    {:ok, _} = Sanctum.Invitations.redeem_for(instance, hash, member.user_id)
    gone.(invited_row, "Live thread #{n}", "the thread's invitation used", [view])

    # The other administrator marks someone, and blocks an @name never here
    # that an invitation was open for.
    second_admin = Sanctum.TestContext.session!(other.user_id) |> Map.put(:platform_admin, true)
    member_row = ~s([data-test="person"][data-id="#{member.user_id}"])
    refute has_element?(view, member_row, "Administrator")

    {:ok, _} =
      Sanctum.TestContext.confirming(
        second_admin,
        &Sanctum.Providers.Door.handle(&1, %{"action" => "mark_admin", "person" => member.user_id})
      )

    shown.(member_row, "Administrator", "the administrator made", views)

    {:ok, _} = Sanctum.Invitations.create(admin, nil, kit)
    shown.(invited_row, "@" <> kit, "the invitation for the name blocked", views)

    {:ok, _} =
      Sanctum.Providers.Door.handle(second_admin, %{"action" => "deny", "value" => "@" <> kit})

    shown.(~s([data-test="blocked-row"]), "@" <> kit, "the block", views)
    gone.(invited_row, "@" <> kit, "the invitation the block took back", views)
  end

  describe "the platform settings" do
    setup do
      pinned = Application.get_env(:cyfr, :deployment_pinned)
      instance = Arca.Test.SuiteBoot.instance()

      on_exit(fn ->
        Arca.PlatformSettings.invalidate(instance, :all)

        if pinned,
          do: Application.put_env(:cyfr, :deployment_pinned, pinned),
          else: Application.delete_env(:cyfr, :deployment_pinned)
      end)

      {:ok, instance: instance}
    end

    defp administrator_at_platform do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      build_conn() |> log_in_user(ops) |> mount_athanor("/settings/platform")
    end

    defp save(view, values),
      do: view |> form("#platform-settings", %{"value" => values}) |> render_submit()

    # What the row answered: what it did as its own line, a refusal under
    # its field.
    defp answer(view, key),
      do:
        view
        |> element(~s(#row-#{key} [data-test="row-answer"], #setting-#{key}-refusal))
        |> render()

    # The store revision the page read its form at and writes against,
    # which it holds: `render/1` first, so what it was sent has been served.
    defp settings_revision!(view) do
      render(view)
      :sys.get_state(view.pid).socket.assigns.settings_revision
    end

    @elsewhere ~s([data-test="settings-elsewhere"])
    @stale "Not saved: these settings were changed elsewhere."

    # Another administrator's write, made at the owner and told on the bus.
    defp elsewhere!(instance, key, value) do
      {:ok, _} = Cyfr.Platform.Settings.set(Sanctum.system_context(instance), key, value)
      :ok
    end

    defp field(key), do: "input[name='value[#{key}]']"

    test "are the administrator's, each by a person's name in its part, a pin read-only, and no machine setting among them",
         %{conn: conn} do
      Application.put_env(:cyfr, :deployment_pinned, [{"max_athanors", 5}])

      person = test_user()
      {view, html} = conn |> log_in_user(person) |> mount_athanor("/settings/platform")
      refute html =~ "People and chats"
      refute has_element?(view, "#platform-settings")

      {view, html} = administrator_at_platform()

      for {part, title} <- Cyfr.Platform.Settings.Roster.groups() do
        heading = if part == :advanced, do: "summary", else: "h3"
        assert has_element?(view, "#settings-#{part} #{heading}", title)
      end

      assert html =~ "A change applies to new work at once"
      refute html =~ "Store revision"

      # A name and a sentence a person reads; the key and the variable
      # only once the page's one switch shows them, for every row at once.
      row = view |> element("#row-session_ttl_hours") |> render()
      assert row =~ "Signed out after idle"
      assert row =~ "0 never signs anyone out"

      assert has_element?(
               view,
               "#row-session_ttl_hours input[name='value[session_ttl_hours]'][value='30']"
             )

      assert has_element?(view, ~s(#row-session_ttl_hours [data-test="setting-unit"]), "days")

      refute html =~ "CYFR_SESSION_TTL_HOURS"
      refute has_element?(view, "#platform-settings details:not(#settings-advanced)")
      refute has_element?(view, ~s([data-test="setting-own-name"]))

      switch = element(view, ~s([data-test="settings-own-names"]))
      assert render(switch) =~ "Show each setting&#39;s own name"
      render_click(switch)

      assert has_element?(
               view,
               ~s(#row-session_ttl_hours [data-test="setting-own-name"]),
               "session_ttl_hours · CYFR_SESSION_TTL_HOURS · in hours"
             )

      names = view |> render() |> LazyHTML.from_fragment()
      shown = LazyHTML.query(names, ~s([data-test="setting-own-name"]))
      assert Enum.count(shown) == Enum.count(LazyHTML.query(names, ~s([data-test="setting"])))

      render_click(switch)
      refute has_element?(view, ~s([data-test="setting-own-name"]))

      # An empty field says what empty is: no limit, or the default as the
      # page shows it.
      assert has_element?(
               view,
               "input[name='value[max_people_per_thread]'][placeholder='No limit']"
             )

      assert has_element?(view, "input[name='value[session_ttl_hours]'][placeholder='30']")
      assert has_element?(view, "input[name='value[max_feeds_per_athanor]'][placeholder='1,000']")

      # What acts on the whole machine is the operator's: no row offers it.
      refute has_element?(view, "#row-log_level")
      refute has_element?(view, "#row-mcp_rate_limit_max")

      # A pinned key is the environment's: its value, and no field.
      assert has_element?(
               view,
               ~s(#row-max_athanors [data-test="setting-pinned"]),
               "Set on the server"
             )

      assert has_element?(view, ~s(#row-max_athanors [data-test="setting-value"]), "5")
      refute has_element?(view, "input[name='value[max_athanors]']")
    end

    test "one Save sends only the fields that changed, in the unit shown, and each row says what became of it",
         %{instance: instance} do
      {view, _html} = administrator_at_platform()
      drawn = settings_revision!(view)
      {:ok, %{settings: rows_before}} = Arca.PlatformSettings.all(instance)

      # Nothing changed: no Save is offered, and a submit writes nothing,
      # so no setting on its default becomes an administrator's.
      refute has_element?(view, ~s([data-test="settings-save"]))
      save(view, %{})
      assert settings_revision!(view) == drawn

      assert {:ok, %{settings: ^rows_before, revision: ^drawn}} =
               Arca.PlatformSettings.all(instance)

      view
      |> form("#platform-settings", %{"value" => %{"session_ttl_hours" => "7"}})
      |> render_change()

      assert has_element?(view, ~s([data-test="settings-save"]), "Save changes")
      assert has_element?(view, ~s([data-test="settings-changed-count"]), "1 changed")

      save(view, %{"session_ttl_hours" => "7", "frame_invocation_max" => "240"})

      assert Arca.PlatformSettings.effective(instance, "session_ttl_hours") == {:ok, 168}
      assert Arca.PlatformSettings.effective(instance, "frame_invocation_max") == {:ok, 240}
      assert {:ok, %{settings: rows}} = Arca.PlatformSettings.all(instance)

      assert Enum.sort(Enum.map(rows -- rows_before, & &1.key)) ==
               ~w(frame_invocation_max session_ttl_hours)

      for key <- ~w(session_ttl_hours frame_invocation_max) do
        assert answer(view, key) =~ "Saved."
        assert has_element?(view, ~s(#row-#{key} [data-test="setting-changed"]), "Changed")
      end

      refute has_element?(view, ~s([data-test="settings-save"]))
      refute render(view) =~ "frame_invocation_max saved"

      # A stored value that is the default's own is no change to show,
      # and can still be taken back.
      save(view, %{"session_ttl_hours" => "30"})
      assert {:ok, %{value: 720}} = Arca.PlatformSettings.get(instance, "session_ttl_hours")
      refute has_element?(view, ~s(#row-session_ttl_hours [data-test="setting-changed"]))
      assert has_element?(view, ~s(#row-session_ttl_hours [data-test="setting-reset"]))

      # An emptied field is the default again.
      save(view, %{"frame_invocation_max" => ""})
      assert Arca.PlatformSettings.get(instance, "frame_invocation_max") == {:error, :not_found}
      assert answer(view, "frame_invocation_max") =~ "Back to its default."
      assert has_element?(view, "input[name='value[frame_invocation_max]'][value='120']")
    end

    test "a refused change says why under its field, the changes after it are not sent and say so, and the ones before it are saved",
         %{instance: instance} do
      {view, _html} = administrator_at_platform()

      save(view, %{
        "max_people_per_thread" => "12",
        "session_ttl_hours" => "0.01",
        "mcp_subscription_max_concurrent" => "9"
      })

      assert Arca.PlatformSettings.effective(instance, "max_people_per_thread") == {:ok, 12}
      assert answer(view, "max_people_per_thread") =~ "Saved."

      refused = answer(view, "session_ttl_hours")
      assert refused =~ "Not saved: it must come to a whole number of hours."

      # The refusal stands under its field, tied to it as its label is.
      assert has_element?(view, "#setting-session_ttl_hours-refusal[role=alert]")

      assert has_element?(
               view,
               ~s(#setting-session_ttl_hours[aria-describedby="setting-session_ttl_hours-refusal"])
             )

      assert has_element?(
               view,
               ~s(#row-session_ttl_hours label[for="setting-session_ttl_hours"]),
               "Signed out after idle"
             )

      # No press is left at work once it was answered, refused or not.
      refute has_element?(view, "#platform-settings [data-busy]")
      refute has_element?(view, "#platform-settings button[disabled]")
      assert Arca.PlatformSettings.get(instance, "session_ttl_hours") == {:error, :not_found}

      assert answer(view, "mcp_subscription_max_concurrent") =~
               "Not saved: a change before it was refused."

      assert Arca.PlatformSettings.get(instance, "mcp_subscription_max_concurrent") ==
               {:error, :not_found}

      # What was not saved keeps the person's words, and Save is still there.
      assert has_element?(view, "input[name='value[session_ttl_hours]'][value='0.01']")
      assert has_element?(view, "input[name='value[mcp_subscription_max_concurrent]'][value='9']")
      assert has_element?(view, ~s([data-test="settings-changed-count"]), "2 changed")

      # A refusal goes when its own field is changed, and no other's does.
      view
      |> form("#platform-settings", %{
        "value" => %{"session_ttl_hours" => "2", "mcp_subscription_max_concurrent" => "9"}
      })
      |> render_change()

      refute has_element?(view, "#setting-session_ttl_hours-refusal")
      assert has_element?(view, "#setting-mcp_subscription_max_concurrent-refusal")

      # And when the form is sent again: what is said then is that send's.
      save(view, %{"session_ttl_hours" => "2", "mcp_subscription_max_concurrent" => "9"})
      refute has_element?(view, "#platform-settings [data-refusal]")
      assert answer(view, "mcp_subscription_max_concurrent") =~ "Saved."

      # A value under the floor is refused with its range.
      save(view, %{"session_ttl_hours" => "30", "frame_invocation_max" => "0"})
      assert answer(view, "frame_invocation_max") =~ "from 1 to 1000000000"
      assert Arca.PlatformSettings.get(instance, "frame_invocation_max") == {:error, :not_found}
    end

    # A form is what it was read as, until the person asks for it again.
    test "a change made elsewhere is told in one line, the fields stay as they were read, and the button reads them again",
         %{instance: instance} do
      {view, _html} = administrator_at_platform()
      read_at = settings_revision!(view)
      refute has_element?(view, @elsewhere)

      elsewhere!(instance, "max_athanors", "888")
      elsewhere!(instance, "session_ttl_hours", "49")

      # Nothing of it is taken in: no value, no unit, no revision.
      assert settings_revision!(view) == read_at
      assert has_element?(view, field("max_athanors") <> "[value='10000']")
      assert has_element?(view, field("session_ttl_hours") <> "[value='30'][placeholder='30']")
      assert has_element?(view, ~s(#row-session_ttl_hours [data-test="setting-unit"]), "days")

      # It is told at the Save bar, with the way to read them again; with
      # nothing typed there is nothing to save and nothing to lose.
      assert has_element?(view, @elsewhere, "These settings were changed elsewhere.")
      assert has_element?(view, ~s([data-test="settings-read"]), "Show them as they are now")
      refute has_element?(view, ~s([data-test="settings-save"]))
      refute has_element?(view, ~s([data-test="settings-read-loses"]))

      view |> element(~s([data-test="settings-read"])) |> render_click()

      refute has_element?(view, @elsewhere)
      assert settings_revision!(view) == read_at + 2
      assert has_element?(view, field("max_athanors") <> "[value='888']")

      # 49 hours is no whole number of days: the field, its placeholder and
      # its sentence all read in hours.
      assert has_element?(view, field("session_ttl_hours") <> "[value='49'][placeholder='720']")
      assert has_element?(view, ~s(#row-session_ttl_hours [data-test="setting-unit"]), "hours")
      row = view |> element("#row-session_ttl_hours") |> render()
      assert row =~ "Empty goes back to 720 hours."
      refute row =~ "30 days"
    end

    test "the button that reads again says a draft will be lost, and drops it",
         %{instance: instance} do
      {view, _html} = administrator_at_platform()

      view
      |> form("#platform-settings", %{"value" => %{"max_people_per_thread" => "12"}})
      |> render_change()

      elsewhere!(instance, "max_athanors", "888")

      assert has_element?(view, ~s([data-test="settings-save"]))

      assert has_element?(
               view,
               ~s([data-test="settings-read-loses"]),
               "Your unsaved changes here will be lost."
             )

      view |> element(~s([data-test="settings-read"])) |> render_click()

      assert has_element?(view, field("max_people_per_thread") <> "[value='']")
      assert has_element?(view, field("max_athanors") <> "[value='888']")
      refute has_element?(view, ~s([data-test="settings-save-bar"]))
      assert Arca.PlatformSettings.get(instance, "max_people_per_thread") == {:error, :not_found}
    end

    # The reviewer's first case. The row this page did not touch still
    # holds what was read, as a focused field does in a browser: it is no
    # draft, and nothing of it is written.
    test "a Save of one row after a save elsewhere to another writes nothing: neither the row typed nor the row untouched",
         %{instance: instance} do
      elsewhere!(instance, "session_ttl_hours", "49")
      {view, _html} = administrator_at_platform()
      assert has_element?(view, field("session_ttl_hours") <> "[value='49']")

      elsewhere!(instance, "session_ttl_hours", "72")

      save(view, %{"max_people_per_thread" => "12"})

      assert Arca.PlatformSettings.effective(instance, "session_ttl_hours") == {:ok, 72}
      assert Arca.PlatformSettings.get(instance, "max_people_per_thread") == {:error, :not_found}
      assert answer(view, "max_people_per_thread") =~ @stale
      refute has_element?(view, ~s(#row-session_ttl_hours [data-test="row-answer"]))
      refute has_element?(view, "#setting-session_ttl_hours-refusal")
      assert has_element?(view, @elsewhere)

      # The form is still the one read: the row untouched, the draft kept.
      assert has_element?(view, field("session_ttl_hours") <> "[value='49']")
      assert has_element?(view, ~s(#row-session_ttl_hours [data-test="setting-unit"]), "hours")
      assert has_element?(view, field("max_people_per_thread") <> "[value='12']")
    end

    # The second: a stale write is stale whatever it carries.
    test "a draft that is no valid value is told it is stale, not that its number is wrong, and keeps its field and unit as read",
         %{instance: instance} do
      {view, _html} = administrator_at_platform()

      view
      |> form("#platform-settings", %{"value" => %{"session_ttl_hours" => "0.01"}})
      |> render_change()

      elsewhere!(instance, "session_ttl_hours", "49")
      save(view, %{"session_ttl_hours" => "0.01"})

      refusal = answer(view, "session_ttl_hours")
      assert refusal =~ @stale
      refute refusal =~ "whole number"
      assert Arca.PlatformSettings.effective(instance, "session_ttl_hours") == {:ok, 49}
      assert has_element?(view, field("session_ttl_hours") <> "[value='0.01'][placeholder='30']")
      assert has_element?(view, ~s(#row-session_ttl_hours [data-test="setting-unit"]), "days")
      assert has_element?(view, @elsewhere)
    end

    test "5 typed as days is never saved as 5 hours", %{instance: instance} do
      {view, _html} = administrator_at_platform()

      view
      |> form("#platform-settings", %{"value" => %{"session_ttl_hours" => "5"}})
      |> render_change()

      elsewhere!(instance, "session_ttl_hours", "49")
      save(view, %{"session_ttl_hours" => "5"})

      assert Arca.PlatformSettings.effective(instance, "session_ttl_hours") == {:ok, 49}
      assert answer(view, "session_ttl_hours") =~ @stale

      # Read again and typed again, it is 5 hours only if hours is what the field says.
      view |> element(~s([data-test="settings-read"])) |> render_click()
      assert has_element?(view, ~s(#row-session_ttl_hours [data-test="setting-unit"]), "hours")
      save(view, %{"session_ttl_hours" => "120"})
      assert Arca.PlatformSettings.effective(instance, "session_ttl_hours") == {:ok, 120}
    end

    # The third: every write carries the revision, a reset from an emptied
    # field and from a row's own control among them.
    test "an emptied field after a save elsewhere is refused as stale, and says nothing of a default",
         %{instance: instance} do
      {view, _html} = administrator_at_platform()
      assert has_element?(view, field("max_athanors") <> "[value='10000']")

      elsewhere!(instance, "max_athanors", "888")
      save(view, %{"max_athanors" => ""})

      assert Arca.PlatformSettings.effective(instance, "max_athanors") == {:ok, 888}
      refusal = answer(view, "max_athanors")
      assert refusal =~ @stale
      refute render(view) =~ "Back to its default."
      assert has_element?(view, @elsewhere)
    end

    test "Back to default after a write elsewhere is refused as stale, and goes through once the page has read again",
         %{instance: instance} do
      {view, _html} = administrator_at_platform()
      save(view, %{"frame_invocation_max" => "240"})
      {:ok, %{revision: revision}} = Arca.PlatformSettings.all(instance)

      # A write nothing announces: the page has not heard of it.
      {:ok, _} =
        Arca.PlatformSettings.put(instance, "device_label", "elsewhere", revision, "other")

      reset = "button[phx-click=setting_reset][phx-value-key=frame_invocation_max]"
      view |> element(reset) |> render_click()
      assert answer(view, "frame_invocation_max") =~ @stale
      assert Arca.PlatformSettings.effective(instance, "frame_invocation_max") == {:ok, 240}
      assert has_element?(view, @elsewhere)

      view |> element(~s([data-test="settings-read"])) |> render_click()
      view |> element(reset) |> render_click()
      assert Arca.PlatformSettings.get(instance, "frame_invocation_max") == {:error, :not_found}
      assert answer(view, "frame_invocation_max") =~ "Back to its default."
      assert has_element?(view, field("frame_invocation_max") <> "[value='120']")
    end

    # The fourth: a range is said in the unit the number was typed in.
    test "a number past a setting's range is refused with the range in the unit of its field",
         %{instance: instance} do
      {view, _html} = administrator_at_platform()
      save(view, %{"session_ttl_hours" => "999999"})

      refusal = answer(view, "session_ttl_hours")
      assert refusal =~ "Not saved: it must be from 0 to 36,500 days."
      refute words(refusal) =~ "hours"
      assert Arca.PlatformSettings.get(instance, "session_ttl_hours") == {:error, :not_found}
    end

    test "the page's own writes move its revision and set the row they wrote, and nothing is read from the store for them",
         %{instance: instance} do
      {view, _html} = administrator_at_platform()
      read_at = settings_revision!(view)

      save(view, %{"session_ttl_hours" => "0.5", "max_people_per_thread" => "12"})

      assert Arca.PlatformSettings.effective(instance, "session_ttl_hours") == {:ok, 12}
      assert settings_revision!(view) == read_at + 2
      # Its own writes are not a change made elsewhere.
      refute has_element?(view, @elsewhere)
      # The row reads as it was written, in the unit it was read in.
      assert has_element?(view, field("session_ttl_hours") <> "[value='0.5']")
      assert has_element?(view, ~s(#row-session_ttl_hours [data-test="setting-unit"]), "days")
      refute has_element?(view, ~s([data-test="settings-save"]))

      # A second administrator's page was told, and saves only after reading again.
      {other, _html} = administrator_at_platform()
      save(view, %{"max_people_per_thread" => "13"})
      assert has_element?(other, @elsewhere)
      save(other, %{"max_people_per_thread" => "20"})
      assert Arca.PlatformSettings.effective(instance, "max_people_per_thread") == {:ok, 13}
      other |> element(~s([data-test="settings-read"])) |> render_click()
      save(other, %{"max_people_per_thread" => "20"})
      assert Arca.PlatformSettings.effective(instance, "max_people_per_thread") == {:ok, 20}
    end
  end

  describe "Appearance" do
    defp appearance(person) do
      {:ok, user} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), person.user_id)
      Sanctum.Tenancy.Users.prefs(user)["appearance"]
    end

    defp pressed(view, choice),
      do:
        has_element?(
          view,
          ~s(#appearance button[phx-value-appearance="#{choice}"][aria-pressed="true"])
        )

    test "starts on System, and Light or Dark is kept with the person's preferences",
         %{conn: conn} do
      person = test_user()
      {view, _} = conn |> log_in_user(person) |> mount_athanor("/settings/preferences")
      assert pressed(view, "system")
      assert appearance(person) == nil

      for choice <- ~w(light dark) do
        view
        |> element(~s(#appearance button[phx-value-appearance="#{choice}"]))
        |> render_click()

        assert appearance(person) == choice
        # The choice made shows itself, and nothing else says it was kept.
        assert pressed(view, choice)
        refute has_element?(view, "#flash-info")
      end

      view |> element(~s(#appearance button[phx-value-appearance="system"])) |> render_click()
      assert appearance(person) == nil
      assert pressed(view, "system")
    end

    # A choice made on another of the person's screens: this page shows
    # what is stored, for Appearance and for the Dock alike.
    test "a change made on another screen is the one this page marks", %{conn: conn} do
      person = test_user()
      conn = log_in_user(conn, person)
      {here, _} = mount_athanor(conn, "/settings/preferences")
      {there, _} = mount_athanor(conn, "/settings/preferences")
      dock = &~s(#dock [phx-click="set_dock"][phx-value-hide="#{&1}"][aria-pressed="true"])

      there |> element(~s(#appearance button[phx-value-appearance="dark"])) |> render_click()
      there |> element(~s(#dock [phx-value-hide="true"])) |> render_click()

      wait_until(fn -> pressed(here, "dark") end, 2_000, "Dark marked on the other screen")
      refute pressed(here, "system")
      wait_until(fn -> has_element?(here, dock.(true)) end, 2_000, "Auto-hide marked there")

      there |> element(~s(#appearance button[phx-value-appearance="system"])) |> render_click()
      wait_until(fn -> pressed(here, "system") end, 2_000, "System marked again")
    end

    # The page as the server first sends it carries the choice, on the
    # desktop's element the stylesheet reads, so no script decides it and
    # the first paint is the chosen one.
    test "the chosen one is on the page as the server first sends it, and System writes nothing",
         %{conn: conn} do
      person = test_user()
      conn = log_in_user(conn, person)
      path = athanor_path("/settings/preferences")

      shell = fn ->
        conn
        |> get(path)
        |> html_response(200)
        |> LazyHTML.from_document()
        |> LazyHTML.query("#shell")
      end

      assert LazyHTML.attribute(shell.(), "data-theme") == []

      {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), person.user_id)

      for choice <- ~w(light dark) do
        {:ok, _} =
          Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{
            "appearance" => choice
          })

        assert LazyHTML.attribute(shell.(), "data-theme") == [choice]
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The person's name and the keys on their account
  # ---------------------------------------------------------------------------

  describe "your name" do
    test "shows the name this CYFR recorded and the account's identifier", %{conn: conn} do
      person = test_user()
      %{identifier: identifier} = Sanctum.TestContext.account!(person.user_id)
      {view, _html} = conn |> log_in_user(person) |> mount_athanor("/settings/account")

      assert view |> element(~s([data-test="identity-name"])) |> render() =~
               "@" <> person.namespace

      # The account's identifier and the person's id here stand under
      # Details, each with its Copy, and nowhere else on the page.
      details = "details#account-details"

      assert view |> element(details <> ~s( [data-test="identity-identifier"])) |> render() =~
               identifier

      assert view |> element(details <> ~s( [data-test="identity-user-id"])) |> render() =~
               person.user_id

      refute has_element?(view, details <> "[open]")

      for {id, what} <- [{identifier, "your account id"}, {person.user_id, "your user id"}] do
        assert view
               |> element(details <> ~s( button[data-copy][aria-label="Copy #{what}"]))
               |> render() =~ id
      end

      outside =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#settings-body")
        |> LazyHTML.to_html()
        |> String.replace(~r{<details id="account-details".*?</details>}s, "")

      refute outside =~ identifier
      refute outside =~ person.user_id
      refute outside =~ ~r/\b(per|usr)_[0-9a-z]/

      PrismWeb.Vocabulary.refute_vocabulary(
        view
        |> element(~s([data-test="identity"]))
        |> render()
      )
    end

    test "the page is one sentence, the name and the way out: no profile card, and no solid button",
         %{conn: conn} do
      {view, _html} = conn |> log_in_user(test_user()) |> mount_athanor("/settings/account")
      body = view |> element("#settings-body") |> render()

      assert has_element?(
               view,
               "#settings header [data-explain], #settings [data-explain]",
               "Who you are on this CYFR."
             )

      refute body =~ "User Profile"
      refute has_element?(view, "#settings-body dt", "Namespace")
      refute has_element?(view, "#settings-body dt", "Email")
      refute has_element?(view, ~s(#settings-body [data-test="auth-method"]))

      # Sign out says what it ends, and is a quiet control: with a name
      # recorded nothing on the page is the solid button.
      assert has_element?(
               view,
               "#account-sign-out",
               "Ends your sign-in in this browser. Signing in again with your @name brings everything back."
             )

      # The browser's own POST, with its token, by the shared button.
      sign_out =
        ~s(#account-sign-out form#settings-sign-out[method="post"][action="/auth/logout"])

      assert has_element?(view, sign_out <> ~s( button.btn[type="submit"]), "Sign out")
      assert has_element?(view, sign_out <> ~s( input[type="hidden"][name="_csrf_token"]))

      refute body =~ "bg-accent-primary"
    end
  end

  describe "finishing your name" do
    # The shell's rule for a page's fields: a label and a refusal are tied
    # to their field by `form_field`, never written raw beside a control.
    test "the page and its name form write no label or refusal by hand" do
      for file <- ~w(live/settings_live/account_live.ex components/identity_card.ex) do
        source = File.read!(Path.expand("../../../lib/prism_web/" <> file, __DIR__))
        refute source =~ "<label", file
        refute source =~ ~s(role="alert"), file
      end

      card =
        File.read!(Path.expand("../../../lib/prism_web/components/identity_card.ex", __DIR__))

      assert card =~
               ~s(<.form_field label="Your @name" for="identity-name-input" refusal={@error}>)

      assert card =~ ~s(phx-change="identity_name_changed")
    end

    test "a person with no name here types theirs, and it is recorded once cyfr.run says it is theirs",
         %{conn: conn} do
      person = test_user()
      %{account: account, dir: dir} = Sanctum.Test.DirectoryServer.member!(person.user_id)
      stranger = Sanctum.Test.DirectoryServer.account!(dir.dir, dir.url)

      RegistryStub.handles!(
        %{"mira" => account.identifier, "taken" => stranger.identifier},
        dir.url
      )

      {view, _html} =
        conn |> log_in_user(person, claim: false) |> mount_athanor("/settings/account")

      refute has_element?(view, ~s([data-test="identity-name"]))
      card = view |> element(~s([data-test="identity"])) |> render()
      assert card =~ "Finish getting your @name"

      # The form's is the one solid button of the page.
      assert [solid] =
               view
               |> element("#settings-body")
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query(".bg-accent-primary")
               |> Enum.to_list()

      assert solid |> LazyHTML.text() |> String.trim() == "Finish getting your @name"
      PrismWeb.Vocabulary.refute_vocabulary(card)

      for {typed, sentence} <- [
            {"taken", "@taken is another account&#39;s name, not yours"},
            {"unheld", "No one has @unheld at cyfr.run yet"}
          ] do
        view
        |> element(~s([data-test="identity-name-form"]))
        |> render_submit(%{"name" => typed})

        # The refusal stands under the field it is about, tied to it, and
        # goes as the field changes.
        refusal = ~s([data-test="identity-name-form"] #identity-name-input-refusal[role="alert"])
        error = view |> element(refusal) |> render()
        assert error =~ sentence

        assert has_element?(
                 view,
                 ~s([data-test="identity-name-form"] label[for="identity-name-input"])
               )

        view
        |> element(~s([data-test="identity-name-form"]))
        |> render_change(%{"name" => typed <> "x"})

        refute has_element?(view, refusal)
        PrismWeb.Vocabulary.refute_vocabulary(error)
      end

      view
      |> element(~s([data-test="identity-name-form"]))
      |> render_submit(%{"name" => "@mira"})

      assert view |> element(~s([data-test="identity-name"])) |> render() =~ "@mira"
      refute has_element?(view, ~s([data-test="identity-name-form"]))

      assert {:ok, %{namespace: "mira"}} =
               Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), person.user_id)
    end
  end

  describe "your devices" do
    @apple "fbfc3007-154e-4ecc-8c0b-6e020557d7bd"
    @safari "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Safari/605.1.15"

    # A session the key `kid` signed for at the account's cached head, in
    # the person's own athanor: its token and its row's id.
    defp keyed_session!(person, kid, user_agent) do
      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      hash = Sanctum.Session.token_hash(token)

      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.get_by_owner(Arca.Test.SuiteBoot.instance(), person.user_id)

      {:ok, %{head_hash: head}} =
        Arca.PersonIdentities.get(
          Prima.Actor.system(Arca.Test.SuiteBoot.instance()),
          person.user_id
        )

      {browser, system} = Sanctum.UserAgent.words(user_agent)

      :ok =
        Arca.SessionStorage.create_session(
          Arca.Test.SuiteBoot.instance(),
          hash,
          %{
            user_id: person.user_id,
            address: Sanctum.private_address(Arca.Test.SuiteBoot.instance()),
            email: person.email,
            provider: "passkey",
            athanor_id: athanor.id,
            kid: kid,
            head: head,
            browser: browser,
            system: system,
            expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
          },
          lock: %{user_id: person.user_id, athanor_id: nil, source: nil},
          verify: fn _rows -> :ok end
        )

      {:ok, rows} = Arca.SessionStorage.list_live(Arca.Test.SuiteBoot.instance(), person.user_id)
      {token, Enum.find(rows, &(&1.token_hash == hash)).id}
    end

    # The terminal's client here, named as its hello named it.
    defp named_device!(person, {pub, _priv}, name) do
      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.get_by_owner(Arca.Test.SuiteBoot.instance(), person.user_id)

      {:ok, %{head_hash: head}} =
        Arca.PersonIdentities.get(
          Prima.Actor.system(Arca.Test.SuiteBoot.instance()),
          person.user_id
        )

      {:ok, _client} =
        Arca.PairedClients.record(
          Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), athanor.id),
          %{
            user_id: person.user_id,
            source_kind: "device_cert",
            source_id: "req_#{System.unique_integer([:positive])}",
            device_public_key: pub,
            kid: Prima.Identity.Key.kid(pub),
            head: head,
            display_name: name
          }
        )

      :ok
    end

    defp signed_in_as(conn, token),
      do:
        Plug.Test.init_test_session(conn, %{
          "sanctum_session_token" => token,
          "instance" => Arca.Test.SuiteBoot.instance_id()
        })

    defp text(view, selector),
      do: view |> element(selector) |> render() |> String.replace(~r/\s+/, " ")

    # When a key was added, as its row's Details name the instant, in ms.
    defp added_at(view, kid) do
      [at] =
        view
        |> element(~s([data-test="device"][data-kid="#{kid}"] [data-test="device-added"]))
        |> render()
        |> times()

      {:ok, at, 0} = DateTime.from_iso8601(at)
      DateTime.to_unix(at, :millisecond)
    end

    test "lists every key of the account by its maker or name, with its sessions here, and links to the account pages for removal",
         %{conn: conn} do
      person = test_user()
      %{account: account, dir: dir} = Sanctum.Test.DirectoryServer.member!(person.user_id)
      account = Sanctum.Test.DirectoryServer.add_passkey!(dir.dir, account, aaguid: @apple)
      _head = Sanctum.Test.DirectoryServer.cached!(account)

      [device] = account.devices
      device_kid = Sanctum.Test.DirectoryServer.kid(device)
      passkey_kid = Prima.Identity.Key.kid(hd(account.passkeys).pub)
      [_genesis, device_added, passkey_added] = account.log

      conn = log_in_user(conn, person)
      named_device!(person, device, "Moon's terminal")
      {own, own_id} = keyed_session!(person, passkey_kid, @safari)
      {_terminal, terminal_id} = keyed_session!(person, device_kid, nil)

      {view, _html} = conn |> signed_in_as(own) |> mount_athanor("/settings/devices")
      card = text(view, ~s([data-test="devices"]))

      PrismWeb.Vocabulary.refute_vocabulary(
        view
        |> element(~s([data-test="devices"]))
        |> render()
      )

      passkey_row = text(view, ~s([data-test="device"][data-kid="#{passkey_kid}"]))

      assert text(view, ~s([data-kid="#{passkey_kid}"] [data-test="device-name"])) =~
               ~r/>\s*Apple Passwords passkey\s*</

      assert added_at(view, passkey_kid) == passkey_added.at
      assert passkey_row =~ "Safari on macOS"
      assert passkey_row =~ "this browser"

      device_row = text(view, ~s([data-test="device"][data-kid="#{device_kid}"]))

      assert text(view, ~s([data-kid="#{device_kid}"] [data-test="device-name"])) =~
               ~r/>\s*Moon&#39;s terminal\s*</

      assert added_at(view, device_kid) == device_added.at

      # The session the page stands on comes first, its key's row before the
      # other's.
      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(~s([data-test="device"]))
             |> LazyHTML.attribute("data-kid") == [passkey_kid, device_kid]

      # A key's code and when it was added are under its row's Details, and
      # nowhere else in the row.
      for kid <- [passkey_kid, device_kid] do
        row = view |> element(~s([data-test="device"][data-kid="#{kid}"])) |> render()
        doc = LazyHTML.from_fragment(row)
        [code] = doc |> LazyHTML.query(~s(details [data-test="device-code"])) |> Enum.to_list()
        code = String.trim(LazyHTML.text(code))
        assert code =~ ~r/\A[0-9a-f]{16}\z/

        outside =
          row
          |> String.replace(~r{<details.*?</details>}s, "")
          |> LazyHTML.from_fragment()
          |> LazyHTML.text()

        refute outside =~ code
        refute outside =~ "added"
      end

      # Each way to leave names what it ends, with its sentence beside it.
      own_session = ~s([data-test="session"][data-id="#{own_id}"] [data-test="session-end"])
      assert text(view, own_session) =~ ~r/>\s*Sign out this browser\s*</

      assert has_element?(
               view,
               ~s([data-kid="#{passkey_kid}"] [data-test="session-scope"]),
               "Signing out ends a sign-in here. Signing in again brings it back."
             )

      # Each is seen to be a button, with what it ends said before it.
      for {kid, said, press} <- [
            {passkey_kid, "session-scope", "session-end"},
            {device_kid, "pairing-scope", "pairing-remove"}
          ] do
        row = ~s([data-test="device"][data-kid="#{kid}"])
        assert has_element?(view, ~s(#{row} button.border[data-test="#{press}"]))

        assert view |> element(row) |> render() =~
                 ~r/data-test="#{said}".*data-test="#{press}"/s
      end

      assert has_element?(
               view,
               ~s([data-kid="#{device_kid}"] [data-test="pairing-scope"]),
               "keeps it out until you allow it again. A passkey made on this device still " <>
                 "signs you in here."
             )

      assert has_element?(
               view,
               ~s([data-kid="#{device_kid}"] [data-test="device-everywhere"]),
               "ends this device everywhere, on your account's own page."
             )

      assert has_element?(
               view,
               ~s([data-kid="#{passkey_kid}"] [data-test="device-everywhere"]),
               "ends this passkey everywhere, on your account's own page."
             )

      # Every time on the card is the browser's to show, in the one form a
      # person reads a time, in their own zone: none is written in UTC here
      # but as an element's text until the page's script runs.
      refute String.replace(card, ~r{<time [^>]*data-local.*?</time>}s, "") =~ "UTC"

      for time <- view |> element(~s([data-test="devices"])) |> render() |> times(),
          do: assert({:ok, _at, 0} = DateTime.from_iso8601(time))

      refute device_row =~ "this browser"

      # One row for the device's key, its client here and its session: the
      # two lists join on the key.
      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(~s([data-test="device"]))
             |> Enum.count() == 2

      here = ~s([data-test="device"][data-kid="#{device_kid}"] )
      assert has_element?(view, here <> ~s([data-test="pairing-remove"]), "Remove from this CYFR")

      assert has_element?(
               view,
               here <> ~s([data-test="device-account"][href="#{dir.url}/account/devices"]),
               "Remove from your account"
             )

      # A session signs out alone: the terminal's goes, its key stays listed.
      view
      |> element(~s([data-test="session-end"][phx-value-id="#{terminal_id}"]))
      |> render_click()

      refute has_element?(view, ~s([data-test="session"][data-id="#{terminal_id}"]))
      assert has_element?(view, ~s([data-test="device"][data-kid="#{device_kid}"]))
      # Its leaving the list is the answer: no notice says it again.
      refute render(view) =~ "Signed out."
      refute has_element?(view, "#flash-info")
    end

    test "signing out the session the page stands on leaves the page", %{conn: conn} do
      person = test_user()
      %{account: account} = Sanctum.Test.DirectoryServer.member!(person.user_id)
      device_kid = Sanctum.Test.DirectoryServer.kid(hd(account.devices))

      conn = log_in_user(conn, person)
      {own, own_id} = keyed_session!(person, device_kid, @safari)
      {view, _html} = conn |> signed_in_as(own) |> mount_athanor("/settings/devices")

      view |> element(~s([data-test="session-end"][phx-value-id="#{own_id}"])) |> render_click()
      assert_redirect(view, "/login")

      assert {:error, :invalid_session} =
               Sanctum.Session.load(Arca.Test.SuiteBoot.instance(), own, :screen)
    end
  end

  describe "the administrator's setup" do
    @market %{
      "hosts" => ["api.market.example"],
      "methods" => ["GET"],
      "paths" => ["/v1/quotes"]
    }

    # A person signed in to their own athanor, an administrator or not.
    defp person!(admin?) do
      user = test_user()
      if admin?, do: {:ok, _} = Sanctum.TestContext.ensure_platform(user.user_id)

      {:ok, own} =
        Sanctum.Tenancy.Athanors.get_by_owner(Arca.Test.SuiteBoot.instance(), user.user_id)

      ctx =
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: user.user_id,
          athanor_id: own.id,
          permissions: [:*],
          scope: :athanor,
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      %{
        user: user,
        conn: log_in_user(build_conn(), user),
        own: own,
        ctx: Sanctum.TestContext.via(ctx, :prism)
      }
    end

    defp key!(%{ctx: ctx}, name, destination) do
      {:ok, %{entry: entry}} =
        Sanctum.TestContext.confirming(
          ctx,
          &Sanctum.Gate.call_external("vault", &1, %{
            "action" => "create",
            "name" => name,
            "kind" => "api_key",
            "fields" => %{"MARKET_KEY" => "mk-sentinel-#{name}"},
            "destination" => destination,
            "disclose" => false
          })
        )

      entry
    end

    defp texts(view, selector) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
    end

    test "How people reach this CYFR says who can come in, shows both addresses, and changes nothing" do
      admin = person!(true)
      instance = Arca.Test.SuiteBoot.instance()
      state = ~s([data-test="setup-reach"] [data-test="setup-state"])

      Cyfr.Test.SanctumValues.browser!({:tailnet, "https://cyfr.tail1234.ts.net"})
      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)

      # With a browser address, a link opens anywhere, and the form says nothing of this computer.
      refute has_element?(view, ~s([data-test="invitation-form-local"]))

      assert texts(view, state) == ["Your devices on Tailscale"]
      assert has_element?(view, state <> ~s([data-done="true"]))

      assert texts(view, ~s([data-test="setup-reach-now"] dt)) ==
               ["On the computer that runs CYFR", "From other computers"]

      assert texts(view, ~s([data-test="setup-reach-now"] dd)) ==
               [Sanctum.private_address(instance), "https://cyfr.tail1234.ts.net"]

      refute has_element?(view, ~s|[data-test="setup-reach"] button:not([data-copy])|)
      refute has_element?(view, ~s([data-test="setup-reach"] form))

      assert texts(view, ~s([data-test="setup-reach-how"])) == [
               "People open it in a browser at its address. The CYFR app's link to it is " <>
                 "not connected."
             ]

      # The command that changes it is folded away, with a Copy.
      assert has_element?(view, "#setup-reach-change:not([open])", "cyfr access")

      assert has_element?(
               view,
               ~s(#setup-reach-change [data-copy][aria-label="Copy cyfr access"])
             )

      # With no browser address nobody else can come in, and the step says so first.
      Cyfr.Test.SanctumValues.browser!(nil)
      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)

      assert texts(view, state) == ["Only the computer that runs CYFR"]
      assert has_element?(view, state <> ~s([data-done="false"]))

      assert texts(view, ~s([data-test="setup-reach-now"] dd)) ==
               [Sanctum.private_address(instance), "No address yet"]

      assert texts(view, ~s([data-test="setup-reach-how"])) ==
               ["No one on another computer can come in yet."]

      refute render(view) =~ "Kind"
      PrismWeb.Vocabulary.refute_vocabulary(view |> element(~s([data-test="setup"])) |> render())

      # With the link connected, the usual case since the first run turns
      # it on, people come in with the CYFR app by it, from anywhere.
      :ok = Sanctum.Link.channel_open(instance, "cyfr://link/1/4000/setup")
      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)
      assert has_element?(view, state <> ~s([data-done="true"]))
      # Reached by the app's link alone, it is not that computer alone.
      assert texts(view, state) == ["With the CYFR app"]

      assert texts(view, ~s([data-test="setup-reach-how"])) == [
               "People come in with the CYFR app: send them an invitation link, which they " <>
                 "paste under Connect to CYFR Server. A browser needs an address of its own."
             ]

      Cyfr.Test.SanctumValues.browser!({:tailnet, "https://cyfr.tail1234.ts.net"})
      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)

      assert texts(view, ~s([data-test="setup-reach-how"])) ==
               ["People open it in a browser at its address, or with the CYFR app."]

      PrismWeb.Vocabulary.refute_vocabulary(view |> element(~s([data-test="setup"])) |> render())
    end

    # A hosted person keeps no machine: nothing sends them to one.
    test "a hosted CYFR's administrator is sent to no machine that runs CYFR" do
      admin = person!(true)
      Cyfr.Test.SanctumValues.browser!({:domain, "https://studio.example.com"})
      Cyfr.Test.SanctumValues.private!(nil)

      # It has no private address to come in at: the page opens at its own.
      conn =
        %{build_conn() | host: "studio.example.com"}
        |> Sanctum.ClientIp.put_ingress(:proxy)
        |> CyfrWeb.ConnCase.admitted(Arca.Test.SuiteBoot.instance())
        |> log_in_user(admin.user, address: "https://studio.example.com")

      {view, _html} = mount_athanor(conn, "/settings/setup", admin.own)

      [setup] = texts(view, ~s([data-test="setup"]))
      refute setup =~ "machine"
      refute setup =~ "cyfr backup"
      refute setup =~ "cyfr access"

      # Nor is it told of the CYFR app's link, which a hosted CYFR has none of.
      assert texts(view, ~s([data-test="setup-reach-how"])) ==
               ["People open it in a browser at its address."]

      assert texts(view, ~s([data-test="setup-backup-hosted"])) == [
               "Your CYFR is hosted, so its host keeps the copies: ask them how often one is " <>
                 "made, and how to have one put back."
             ]
    end

    test "opens for an administrator, and says each step in one sentence, the rest folded away" do
      admin = person!(true)
      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)

      assert has_element?(view, ~s([data-test="setup"]))
      assert has_element?(view, "[data-explain]", "What to do before other people come in")

      assert texts(view, ~s([data-test="setup"] > li [data-test="setup-title"])) == [
               "1. How people reach this CYFR",
               "2. Invite people",
               "3. Share a key (optional)",
               "4. A second administrator",
               "5. Keep a copy"
             ]

      [_reach, let_in, share, administrators, copy] =
        texts(view, ~s([data-test="setup"] > li [data-test="setup-says"]))

      assert let_in =~ "An invitation link lets one new person in, once."
      assert let_in =~ "anyone with this CYFR's link"
      assert share =~ "what each new person's Aqua uses when it fits"
      assert share =~ "a daily cap per person before you confirm"
      assert administrators =~ "Make a second one"
      assert copy =~ "the database, the files stored on this machine"
      assert copy =~ "keep it as safe as CYFR itself"

      # Inviting is not theirs alone: anyone here invites into a chat.
      [more] = texts(view, ~s([data-test="setup-administrators-more"]))
      refute more =~ "invite people"
      assert more =~ "Anyone here can invite someone into a chat they are in."
      assert has_element?(view, "#setup-administrators-more:not([open])")

      # What to run, and what putting a copy back costs, are folded away.
      [how] = texts(view, ~s([data-test="setup-backup-how"]))
      assert how =~ "A running CYFR stops for the snapshot and starts again afterwards."
      assert how =~ "Files kept in S3 storage are not in it"
      refute how =~ "everything"
      assert has_element?(view, "#setup-backup-how:not([open])")

      assert has_element?(view, ~s(#setup-backup-how [data-copy][aria-label="Copy cyfr backup"]))
      # `cyfr restore` alone names no copy, so it is not one to run.
      refute has_element?(view, ~s(#setup-backup-how [data-copy][aria-label="Copy cyfr restore"]))
      assert how =~ "run there the cyfr restore command that cyfr backup printed."

      assert how =~
               "What was made since the copy is gone, and everyone signs in again. API keys and " <>
                 "webhooks wait to be enabled again, every key in the Vault to be entered again, " <>
                 "and a shared key to be shared again. CYFR asks again where someone had answered " <>
                 "Always. People blocked or removed since are in again."

      assert has_element?(view, ~s([data-test="setup"] a[href$="/settings/people#people-here"]))
      assert has_element?(view, ~s([data-test="setup"] a[href$="/settings/people#invite-cyfr"]))
      assert has_element?(view, ~s([data-test="setup"] a[href$="/settings/people#door-switch"]))

      PrismWeb.Vocabulary.refute_vocabulary(view |> element(~s([data-test="setup"])) |> render())

      # No key yet: the step says where one is connected, and is marked neither way.
      assert has_element?(view, ~s([data-test="setup-no-key"]), "Connect one on your Aqua page.")
      refute has_element?(view, ~s([data-test="setup-share"] [data-test="setup-state"]))
      Cyfr.Test.Sandbox.end_views()
    end

    test "each step says what is true once its store says so, inviting never done while nobody can reach this CYFR, and the next step to do has the one solid button" do
      admin = person!(true)
      Sanctum.Test.People.admit!(admin.user.user_id)
      Cyfr.Test.SanctumValues.browser!(nil)

      state = fn view, step ->
        ~s([data-test="#{step}"] [data-test="setup-state"]) |> then(&texts(view, &1))
      end

      done = fn view, step ->
        has_element?(view, ~s([data-test="#{step}"] [data-test="setup-state"][data-done="true"]))
      end

      solid = fn view -> texts(view, ~s([data-test="setup"] a[data-solid="true"])) end
      steps = ~w(setup-reach setup-let-in setup-share setup-administrators)

      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)
      render(view)

      for step <- steps, do: refute(done.(view, step), step)
      assert state.(view, "setup-administrators") == ["Only you"]
      # Reaching it is the first thing to do, and has no button here.
      assert solid.(view) == []

      # An invitation made while nobody can reach this CYFR lets nobody in.
      {people, _html} = mount_athanor(admin.conn, "/settings/people", admin.own)
      people |> form("#invitation-form") |> render_submit()

      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)
      render(view)
      refute done.(view, "setup-let-in")
      assert state.(view, "setup-let-in") == ["Nobody can reach this CYFR yet"]

      Cyfr.Test.SanctumValues.browser!({:tailnet, "https://cyfr.tail1234.ts.net"})
      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)
      render(view)
      assert done.(view, "setup-let-in")
      assert state.(view, "setup-let-in") == ["1 invitation waiting"]
      assert solid.(view) == ["Choose someone"]

      # That invitation cancelled, nobody is invited: a cancelled one is
      # not counted, and inviting is the next thing to do again.
      people |> element(~s([data-test="invitation-revoke"])) |> render_click()
      answer_ask(people)
      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)
      render(view)
      refute done.(view, "setup-let-in")
      assert state.(view, "setup-let-in") == ["Nobody invited yet"]
      assert solid.(view) == ["Invite someone"]
      people |> form("#invitation-form") |> render_submit()

      second = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(second.user_id)
      Sanctum.Test.People.admit!(second.user_id)

      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)
      render(view)

      for step <- steps -- ["setup-share"], do: assert(done.(view, step), step)
      assert state.(view, "setup-let-in") == ["1 other person here, 1 invitation waiting"]
      assert state.(view, "setup-administrators") == ["2 administrators"]
      refute done.(view, "setup-share")
      assert solid.(view) == []
      Cyfr.Test.Sandbox.end_views()
    end

    test "opens for nobody but an administrator, read from their row as it is now" do
      person = person!(false)
      {view, _html} = mount_athanor(person.conn, "/settings/setup", person.own)
      refute has_element?(view, ~s([data-test="setup"]))
      assert has_element?(view, ~s([data-test="administrators-only"]))

      # An administrator whose mark was taken away while signed in: the
      # session still remembers the capability, the row does not.
      admin = person!(true)
      {view, _html} = mount_athanor(admin.conn, "/settings", admin.own)
      icon = element(view, "#settings-icon-setup")
      assert has_element?(icon)

      {1, _} =
        Arca.Repo.update_all(
          from(u in Arca.Schemas.User, where: u.id == ^admin.user.user_id),
          set: [platform_admin_at: nil]
        )

      {:ok, view, _html} = icon |> render_click() |> follow_redirect(admin.conn)
      refute has_element?(view, ~s([data-test="setup"]))

      # Nor does the first step's event open a sheet outside the setup.
      market = key!(admin, "market key", @market)
      render_click(view, "setup_share", %{"id" => market.id})
      refute has_element?(view, "#system-layer-dialog [data-kind=share]")
      Cyfr.Test.Sandbox.end_views()
    end

    test "a mark taken away while the setup is open closes it at its next act, which does " <>
           "nothing" do
      admin = person!(true)
      market = key!(admin, "market key", @market)
      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)
      share = ~s([data-test="setup-key-share"][phx-value-id="#{market.id}"])
      assert has_element?(view, share)

      {1, _} =
        Arca.Repo.update_all(
          from(u in Arca.Schemas.User, where: u.id == ^admin.user.user_id),
          set: [platform_admin_at: nil]
        )

      view |> element(share) |> render_click()
      refute has_element?(view, "#system-layer-dialog [data-kind=share]")
      refute has_element?(view, ~s([data-test="setup"]))
      assert render(view) =~ "You no longer administer this CYFR, so nothing was done."
      Cyfr.Test.Sandbox.end_views()
    end

    test "the first step's event acts on a listed key alone: keys not read, or outside the " <>
           "person's own athanor, open nothing and keep the page up" do
      admin = person!(true)
      market = key!(admin, "market key", @market)
      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)

      for state <- [:unread, :not_own] do
        :sys.replace_state(view.pid, fn channel ->
          update_in(channel.socket, &Phoenix.Component.assign(&1, :setup_keys, state))
        end)

        render_click(view, "setup_share", %{"id" => market.id})
        assert Process.alive?(view.pid), inspect(state)
        refute has_element?(view, "#system-layer-dialog [data-kind=share]"), inspect(state)
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "the first step lists the administrator's shareable keys, the newest first, and " <>
           "opens the sharing sheet at everyone with the daily cap per person; what is made " <>
           "is what the sheet shows when confirmed" do
      admin = person!(true)
      # Named so the alphabet orders them the other way round: the step
      # orders them by when each was made.
      older = key!(admin, "alpha key", @market)
      newer = key!(admin, "zulu key", @market)
      _not_shareable = key!(admin, "open key", %{"hosts" => ["api.market.example"]})

      {1, _} =
        Arca.Repo.update_all(
          from(e in Arca.Schemas.VaultEntry, where: e.id == ^older.id),
          set: [inserted_at: ~U[2026-01-01 00:00:00.000000Z]]
        )

      {view, _html} = mount_athanor(admin.conn, "/settings/setup", admin.own)

      assert texts(view, ~s([data-test="setup-key"] > span:first-child)) ==
               ["zulu key", "alpha key"]

      view
      |> element(~s([data-test="setup-key-share"][phx-value-id="#{newer.id}"]))
      |> render_click()

      sheet = "#system-layer-dialog form#system-layer-share"
      assert has_element?(view, sheet <> ~s( input[name="audience"][value="everyone"][checked]))
      assert has_element?(view, sheet <> ~s( input[name="person_daily"][value="50"]))
      refute view |> element(sheet <> ~s( input[name="total_daily"])) |> render() =~ ~s(value="5)

      assert texts(view, ~s([data-test="share-everyone"])) == [
               "You administer this CYFR, so a key you share with everyone is also what each " <>
                 "new person's Aqua uses when it fits."
             ]

      # The preset is not submitted by itself: a submit naming no audience
      # makes nothing, whatever the sheet started from.
      view |> element(sheet) |> render_submit(%{"audience" => ""})

      assert has_element?(
               view,
               "#system-layer-dialog [role=alert]",
               "Choose who it is shared with"
             )

      # The administrator changes the cap before confirming: what is made is
      # what the sheet shows then.
      typed = %{"audience" => "everyone", "person_daily" => "20", "total_daily" => ""}
      view |> form(sheet, typed) |> render_change()
      view |> form(sheet, typed) |> render_submit()

      assert {:ok, [%{ref: ref, operation: "share.create"}]} =
               Arca.PendingConfirmations.list_open(
                 Sanctum.Context.actor(admin.ctx),
                 admin.user.user_id
               )

      Sanctum.TestContext.prove!(admin.ctx, ref)

      shares = fn ->
        {:ok, %{shares: shares}} =
          Sanctum.Gate.call_external("share", admin.ctx, %{"action" => "list"})

        shares
      end

      wait_until(fn -> shares.() != [] end, 2_000, "the share made once confirmed")

      assert [%{entry_id: entry_id, audience: "everyone", person_daily: 20, total_daily: nil}] =
               shares.()

      assert entry_id == newer.id

      wait_until(
        fn ->
          has_element?(
            view,
            ~s([data-test="setup-key"]:first-child),
            "Shared with everyone"
          )
        end,
        2_000,
        "the step reads the key shared"
      )

      refute has_element?(
               view,
               ~s([data-test="setup-key-share"][phx-value-id="#{newer.id}"])
             )

      # A key already shared with everyone opens no second sheet.
      render_click(view, "setup_share", %{"id" => newer.id})
      refute has_element?(view, "#system-layer-dialog [data-kind=share]")

      # The share stands under the Vault page's Shared by you with the cap
      # that was confirmed.
      [share] = shares.()
      {vault, _html} = mount_athanor(admin.conn, "/vault", admin.own)

      assert texts(
               vault,
               ~s([data-test="shared-by-you-row"][data-id="#{share.id}"] [data-test="share-line"])
             ) == ["zulu key, shared with everyone, 0 today, at most 20 a person a day"]

      Cyfr.Test.Sandbox.end_views()
    end
  end

  # The instants of every time the page's `LocalTimes` hook shows.
  defp times(html),
    do:
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("time[data-local]")
      |> LazyHTML.attribute("datetime")

  describe "memory use" do
    @mib 1_048_576
    @boot String.duplicate("f", 32)

    defp record!(counters, names, endpoint \\ "wrk_page", after_rev \\ 0, wall \\ :given) do
      {:ok, claim} =
        Arca.JobClaims.claim(
          Arca.Test.SuiteBoot.instance(),
          "memory",
          Arca.JobClaims.instance_key(),
          "boot_page",
          60_000
        )

      report = %{
        boot: @boot,
        budget: 8_000 * @mib,
        work: 4_800 * @mib,
        floor: Prima.LocusPool.floor_bytes(),
        used: 1_000 * @mib,
        wall: wall,
        counters: counters,
        next: nil
      }

      {:ok, _stored} =
        Arca.MemoryRecord.store(
          Arca.Test.SuiteBoot.instance(),
          claim,
          :none,
          endpoint,
          after_rev,
          report,
          names,
          90
        )

      :ok
    end

    defp used(rev, athanor_id, opts) do
      %{
        rev: rev,
        day: Keyword.get(opts, :day, Date.utc_today()),
        athanor: athanor_id,
        kind: Keyword.get(opts, :kind, "program"),
        subject: Keyword.get(opts, :subject),
        bytes: Keyword.get(opts, :mib, 0) * @mib,
        mib_ms: Keyword.get(opts, :mib_ms, 0),
        measured_ms: Keyword.get(opts, :measured_ms, 0),
        cpu_ms: Keyword.get(opts, :cpu_ms, 0),
        peak_bytes: Keyword.get(opts, :peak, 0) * @mib,
        cap: Keyword.get(opts, :cap, 0),
        machine: Keyword.get(opts, :machine, 0),
        either: 0
      }
    end

    defp own_athanor_id(person) do
      _conn = log_in_user(build_conn(), person)
      seated_athanor().id
    end

    test "the administrator reads who used what by person, kind and name, and nobody else does" do
      terry = test_user()
      alice = test_user()
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      t = own_athanor_id(terry)
      a = own_athanor_id(alice)

      record!(
        [
          used(1, t,
            subject: "srv_t",
            mib: 500,
            mib_ms: 1_800_000_000,
            measured_ms: 3_900_000,
            peak: 700,
            cap: 1
          ),
          used(2, a, kind: "run", mib: 40, measured_ms: 45_000, peak: 40, machine: 2)
        ],
        %{{t, "srv_t"} => %{name: "claude", shown: "program"}}
      )

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")
      section = view |> element("#memory-use") |> render()

      assert section =~ "Memory use"

      # Whose memory this is, and where a person's own is.
      assert render(view) =~ "Everyone&#39;s memory on this CYFR, by person."

      assert has_element?(
               view,
               ~s(#memory-use [data-test="memory-whose"] a[href$="/programs"]),
               "Programs"
             )

      assert section =~
               "In use: 1000.0 MB / 4.7 GB, of which the work listed below uses 540.0 MB now; " <>
                 "40.0 MB more is kept ready for the next run."

      assert section =~ "claude"
      assert section =~ "500.0 MB"
      assert section =~ "Day (UTC)"
      used = view |> cells("#memory-days") |> Enum.map(&Enum.at(&1, 3))

      assert [
               "461.5 MB on average",
               "at most 700.0 MB, for 1 hour 5 minutes in all",
               "Ended for memory: " <> ended(cap: 1)
             ] in used

      assert [
               "0 B on average",
               "at most 40.0 MB, for 45 seconds in all",
               "Ended for memory: " <> ended(machine: 2)
             ] in used

      assert section =~ "Counted a few seconds ago."
      PrismWeb.Vocabulary.refute_vocabulary(section)

      for person <- [terry, alice] do
        {view, html} = build_conn() |> log_in_user(person) |> mount_athanor("/settings/memory")
        refute html =~ "Memory use"
        refute has_element?(view, "#memory-use")
      end
    end

    # "In use" is the machine's charges, which can exceed what the rows
    # read for reasons the record does not carry: the page says how much
    # of it the rows account for, never why, and nothing when they
    # account for all of it or more.
    test "the total says how much of it the work listed below uses" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      o = own_athanor_id(ops)

      record!(
        [
          used(1, o, kind: "program", subject: "srv_o", mib: 500),
          used(2, o, kind: "run", mib: 40)
        ],
        %{{o, "srv_o"} => %{name: "everything", shown: "program"}}
      )

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")

      use_line = fn ->
        view
        |> element(~s(#memory-use [data-test="memory-in-use"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.trim()
      end

      assert use_line.() ==
               "In use: 1000.0 MB / 4.7 GB, of which the work listed below uses 540.0 MB now; " <>
                 "40.0 MB more is kept ready for the next run."

      set_endpoint = fn fields ->
        Arca.Repo.update_all(
          from(e in Arca.Schemas.MemoryEndpoint, where: e.endpoint == "wrk_page"),
          set: fields
        )

        send(view.pid, :memory)
      end

      set_endpoint.(floor: 0)

      assert use_line.() ==
               "In use: 1000.0 MB / 4.7 GB, of which the work listed below uses 540.0 MB now."

      set_endpoint.(used: 540 * @mib)
      assert use_line.() == "In use: 540.0 MB / 4.7 GB."

      set_endpoint.(used: 500 * @mib)
      assert use_line.() == "In use: 500.0 MB / 4.7 GB."
    end

    # The ledger check (plan native-locus §23): where each person's work
    # runs in a VM of their own, the keeper charges the VM once, by its
    # reading, its sessions inside it nothing of their own, and counts only
    # their readings, the guest's, by subject, never added to the VM's.
    # While a start is under way the VM is charged at least its reading at
    # that start's admission and the allowance of every start since, so two
    # starts in a VM hold what the same two hold on the host. The page
    # shows the report's numbers as they are: in use is the VM's charge,
    # the work listed its sessions', and the VM's own memory is the part
    # the rows do not account for, under no name.
    test "a person's VM is in use as one charge, its sessions listed by their own readings" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      o = own_athanor_id(ops)

      names = %{
        {o, "srv_a"} => %{name: "claude", shown: "program"},
        {o, "srv_b"} => %{name: "codex", shown: "program"}
      }

      use_line = fn view ->
        view
        |> element(~s(#memory-use [data-test="memory-in-use"]))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.trim()
      end

      # The machine keeps the warm floor beside the person's VM, which the
      # page says apart from what is in use.
      floor = Prima.LocusPool.floor_bytes()
      kept = "; #{div(floor, @mib)}.0 MB more is kept ready for the next run."
      assert kept == "; 40.0 MB more is kept ready for the next run."

      charged = fn used ->
        Arca.Repo.update_all(
          from(e in Arca.Schemas.MemoryEndpoint, where: e.endpoint == "wrk_page"),
          set: [used: used * @mib, floor: floor]
        )
      end

      # A first session boots the VM: its start holds its allowance and
      # the VM's own, 384 MiB and the own of a guest of the work less the
      # floor, 4,760 MiB (432 MiB, whole), and its guest reads it at 90 MiB.
      first = 384 + div(Prima.LocusPool.machine_bytes(4_800 * @mib - floor), @mib)
      record!([used(1, o, subject: "srv_a", mib: 90)], names)
      charged.(first)
      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")

      assert use_line.(view) ==
               "In use: #{first}.0 MB / 4.7 GB, of which the work listed below uses 90.0 MB now" <>
                 kept

      assert cells(view, ~s(#memory-use [data-test="memory-machine"] table)) == [
               ["@#{ops_name(o)}", "program", "claude", "90.0 MB"]
             ]

      # A second session joins: the charge is the VM's reading, 520 MiB,
      # and the two sessions' readings sum to less, never on top of it.
      record!(
        [used(2, o, subject: "srv_a", mib: 140), used(3, o, subject: "srv_b", mib: 60)],
        names,
        "wrk_page",
        1
      )

      charged.(520)
      send(view.pid, :memory)

      assert use_line.(view) ==
               "In use: 520.0 MB / 4.7 GB, of which the work listed below uses 200.0 MB now" <>
                 kept

      # The VM's release: nothing is in use, as before its boot.
      record!(
        [used(4, o, subject: "srv_a", mib: 0), used(5, o, subject: "srv_b", mib: 0)],
        names,
        "wrk_page",
        3
      )

      charged.(0)
      send(view.pid, :memory)
      assert use_line.(view) == "In use: 0 B / 4.7 GB" <> kept
    end

    test "a program marked mcp reads as an mcp program, its terminal as a terminal" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      o = own_athanor_id(ops)

      record!(
        [
          used(1, o, kind: "program", subject: "srv_e", mib: 246, measured_ms: 1_000),
          used(2, o, kind: "terminal", subject: "srv_e", mib: 233, measured_ms: 1_000)
        ],
        %{{o, "srv_e"} => %{name: "everything", shown: "tool"}}
      )

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")

      assert cells(view, ~s(#memory-use [data-test="memory-machine"] table)) == [
               ["@#{ops_name(o)}", "terminal", "everything", "233.0 MB"],
               ["@#{ops_name(o)}", "mcp program", "everything", "246.0 MB"]
             ]

      assert view |> cells("#memory-days") |> Enum.map(&Enum.at(&1, 2)) ==
               [["everything", "terminal"], ["everything", "mcp program"]]
    end

    test "each day's row says its use in a person's units, in four columns that stack when narrow" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      o = own_athanor_id(ops)
      me = "@" <> ops_name(o)

      record!(
        [
          used(1, o, kind: "run", peak: 28, measured_ms: 0),
          used(5, o, kind: "terminal", subject: "srv_z", peak: 0, measured_ms: 0),
          used(2, o, kind: "build", mib_ms: 162 * 20_000, measured_ms: 20_000, peak: 318),
          used(3, o,
            kind: "program",
            subject: "srv_e",
            mib_ms: 192 * 600_000,
            measured_ms: 600_000,
            peak: 246
          ),
          used(4, o,
            kind: "terminal",
            subject: "srv_s",
            mib_ms: 95 * 7_200_000,
            measured_ms: 7_200_000,
            peak: 143,
            cap: 2,
            machine: 1
          )
        ],
        %{
          {o, "srv_e"} => %{name: "everything", shown: "tool"},
          {o, "srv_s"} => %{name: "shell", shown: "terminal"}
        }
      )

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")

      table =
        view |> element("#memory-days") |> render() |> LazyHTML.from_fragment()

      assert table |> LazyHTML.query("thead th") |> Enum.map(&String.trim(LazyHTML.text(&1))) ==
               ["Day (UTC)", "Person", "What", "Used"]

      today = Date.to_iso8601(Date.utc_today())

      # A row that was ended says so under what it used; one that was not
      # says nothing of it. With no time measured the cell is one line.
      assert cells(view, "#memory-days") == [
               [
                 today,
                 me,
                 [MemoryWords.kind(:build)],
                 ["162.0 MB on average", "at most 318.0 MB, for 20 seconds in all"]
               ],
               [today, me, [MemoryWords.kind(:run)], ["at most 28.0 MB"]],
               [today, me, [MemoryWords.kind(:terminal)], ["nothing measured"]],
               [
                 today,
                 me,
                 ["shell", MemoryWords.kind(:terminal)],
                 [
                   "95.0 MB on average",
                   "at most 143.0 MB, for 2 hours in all",
                   "Ended for memory: " <> ended(cap: 2, machine: 1)
                 ]
               ],
               [
                 today,
                 me,
                 ["everything", MemoryWords.kind(:tool)],
                 ["192.0 MB on average", "at most 246.0 MB, for 10 minutes in all"]
               ]
             ]

      # Below the width its four columns fit at, the page's own and not the
      # window's (the shared table's), the table is no table: its heading
      # goes from sight and each row and cell stacks, so nothing scrolls
      # sideways and no column is held in place.
      classes = fn selector ->
        table |> LazyHTML.query(selector) |> Enum.flat_map(&LazyHTML.attribute(&1, "class"))
      end

      for {selector, narrow, wide} <- [
            {"table", "block", "@3xl:table"},
            {"thead", "sr-only", "@3xl:not-sr-only"},
            {"tbody tr", "block", "@3xl:table-row"},
            {"tbody td", ~r/\bblock\b/, "@3xl:table-cell"}
          ],
          class <- classes.(selector) do
        assert class =~ narrow
        assert class =~ wide
        refute class =~ "sticky"
      end
    end

    # A day's endings as the shared words say them, joined as a row joins them.
    defp ended(counts) do
      %{cap: 0, machine: 0, either: 0}
      |> Map.merge(Map.new(counts))
      |> MemoryWords.ended()
      |> Enum.join("; ")
    end

    # N20: the days are the shared table, which never scrolls sideways:
    # each cell under its column's label while rows stack, every cell's
    # words wrapping inside the card, a day kept whole.
    test "the days' table is the shared one and scrolls nothing sideways" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      o = own_athanor_id(ops)
      record!([used(1, o, kind: "run", mib_ms: 1_000, measured_ms: 1_000, peak: 1)], %{})

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")
      days = view |> element("#memory-days") |> render() |> LazyHTML.from_fragment()

      refute view |> element("#memory-days") |> render() =~ "overflow-x-auto"

      labels =
        days |> LazyHTML.query("tbody td") |> Enum.flat_map(&LazyHTML.attribute(&1, "data-label"))

      assert labels == ["Day (UTC)", "Person", "What", "Used"]

      for cell <- LazyHTML.query(days, "tbody td") do
        classes = cell |> LazyHTML.attribute("class") |> hd() |> String.split()
        assert "[overflow-wrap:anywhere]" in classes
        refute "sm:whitespace-nowrap" in classes
      end
    end

    test "a stacked day row breaks a long person's name inside its card" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      o = own_athanor_id(ops)
      long = String.duplicate("w", 39)

      Arca.Repo.update_all(from(a in Arca.Schemas.Athanor, where: a.id == ^o), set: [slug: long])
      record!([used(1, o, kind: "run", mib_ms: 1_000, measured_ms: 1_000, peak: 1)], %{})

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")

      [person] =
        view
        |> element("#memory-days")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("tbody td:nth-child(2)")
        |> Enum.to_list()

      assert String.trim(LazyHTML.text(person)) == "@" <> long

      # Broken where it would be, as every cell of the shared table is.
      classes = person |> LazyHTML.attribute("class") |> hd() |> String.split()
      assert "[overflow-wrap:anywhere]" in classes
    end

    # Each row's cells, their words with runs of space, no-break ones
    # among them, as one: a cell of lines as the list of its lines.
    defp cells(view, selector) do
      words =
        &(&1
          |> LazyHTML.text()
          |> String.replace("\u00a0", " ")
          |> String.split()
          |> Enum.join(" "))

      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("tbody tr")
      |> Enum.map(fn row ->
        row
        |> LazyHTML.query("td")
        |> Enum.map(fn cell ->
          case Enum.to_list(LazyHTML.query(cell, "span.block")) do
            [] -> words.(cell)
            lines -> Enum.map(lines, words)
          end
        end)
      end)
    end

    defp ops_name(athanor_id) do
      {:ok, athanor} = Sanctum.Tenancy.Athanors.get(Arca.Test.SuiteBoot.instance(), athanor_id)
      athanor.slug
    end

    test "the days show seven at a time, the newest first" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      o = own_athanor_id(ops)
      today = Date.utc_today()

      record!(
        for(
          n <- 0..8,
          do: used(n + 1, o, kind: "build", day: Date.add(today, -n), measured_ms: 1_000)
        ),
        %{}
      )

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")
      days = view |> element("#memory-days") |> render()

      assert days =~ Date.to_iso8601(today)
      assert days =~ Date.to_iso8601(Date.add(today, -6))
      refute days =~ Date.to_iso8601(Date.add(today, -7))

      view |> element(~s([data-test="memory-more"])) |> render_click()
      days = view |> element("#memory-days") |> render()

      assert days =~ Date.to_iso8601(Date.add(today, -8))
      refute has_element?(view, ~s([data-test="memory-more"]))
    end

    test "a mark taken away shows no more days, though the page still offers them" do
      # The page's context is kept as read for a minute, so only the
      # click's own read of the record can see the mark gone.
      Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 60_000)
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      o = own_athanor_id(ops)
      today = Date.utc_today()

      record!(
        for(
          n <- 0..8,
          do: used(n + 1, o, kind: "build", day: Date.add(today, -n), measured_ms: 1_000)
        ),
        %{}
      )

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")
      assert view |> element("#memory-days") |> render() =~ Date.to_iso8601(Date.add(today, -6))

      # The mark taken away as `Sanctum.TestContext.ensure_platform/1` sets it.
      {1, _} =
        Arca.Repo.update_all(from(u in Arca.Schemas.User, where: u.id == ^ops.user_id),
          set: [platform_admin_at: nil]
        )

      view |> element(~s([data-test="memory-more"])) |> render_click()
      section = view |> element("#memory-use") |> render()

      refute section =~ Date.to_iso8601(Date.add(today, -7))
      refute section =~ Date.to_iso8601(Date.add(today, -8))
      refute section =~ Date.to_iso8601(today)
      assert section =~ "Memory use cannot be read right now."
    end

    # The page's guard reads the person's standing before any message is
    # served, so a store that cannot say who administers stops the page
    # there; the read fails here at the record's own table.
    test "a record that cannot be read keeps nothing of it, and says so" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      o = own_athanor_id(ops)
      record!([used(1, o, subject: "srv_o", mib: 500, peak: 500)], %{})

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")
      assert view |> element("#memory-use") |> render() =~ "500.0 MB"

      Arca.Repo.query!("ALTER TABLE memory_endpoints RENAME TO memory_endpoints_unavailable")

      try do
        ExUnit.CaptureLog.capture_log(fn ->
          send(view.pid, :memory)
          section = view |> element("#memory-use") |> render()

          assert section =~ "Memory use cannot be read right now."
          refute section =~ "500.0 MB"
          refute section =~ "Nothing has reported its memory yet"
        end)
      after
        Arca.Repo.query!("ALTER TABLE memory_endpoints_unavailable RENAME TO memory_endpoints")
      end
    end

    # Each line of the section where each person's programs run, as a person reads it.
    defp wall_lines(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-test="programs-wall"] p))
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
    end

    @spaces "Each person's programs run in a space of their own on this machine, not in a small " <>
              "computer of their own"

    test "where each person's programs run is the sentence of the wall the programs' keeper reported" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)

      for {wall, lines} <- [
            given: [
              "Each person's programs run in a small computer of their own on this machine."
            ],
            lacking: [
              @spaces <> ".",
              "On a machine that can run virtual machines, cyfr update turns that on, and says " <>
                "first what it removes. If it has and this still shows, the locus log says why " <>
                "where it starts."
            ],
            no_room: [@spaces <> ": the machine has too little memory for one beside CYFR."]
          ] do
        record!([], %{}, Opus.Programs.local(), 0, wall)
        {view, html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")
        assert wall_lines(view) == lines, inspect(wall)

        # Under the numbers, which come from the same read and are what
        # the page is opened for; what is past the first sentence is
        # folded away.
        [_before, later] = String.split(render(view), ~s(data-test="memory-use"), parts: 2)
        assert later =~ ~s(data-test="programs-wall"), inspect(wall)

        assert has_element?(view, "#programs-wall-more:not([open])") == length(lines) > 1,
               inspect(wall)

        refute Enum.join(wall_lines(view), " ") =~ ~r/\b(VM|KVM|namespace|wall|keeper|guest)\b/i
        assert html =~ ~s(data-test="programs-wall")
      end
    end

    @unknown [
      "CYFR has not heard from this machine yet. Until it has, take each person's programs " <>
        "to run in a space of their own here, not in a small computer of their own."
    ]

    test "a programs service that has stopped answering, or never has, is not yet known, never the wall" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      record!([], %{}, Opus.Programs.local(), 0, :given)
      record!([], %{}, "wrk_page", 0, :given)

      Arca.Repo.update_all(
        from(e in Arca.Schemas.MemoryEndpoint, where: e.endpoint == ^Opus.Programs.local()),
        set: [heard_at: DateTime.add(DateTime.utc_now(), -3_600, :second)]
      )

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")
      assert wall_lines(view) == @unknown

      Arca.Repo.delete_all(Arca.Schemas.MemoryEndpoint)

      start_supervised!(%{
        id: :programs_box,
        start:
          {Agent, :start_link, [fn -> nil end, [name: Opus.Programs.via(Opus.Programs.local())]]}
      })

      send(view.pid, :memory)
      assert wall_lines(view) == @unknown
    end

    test "with no programs service, and to a person who is not the administrator, nothing is said of it" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      record!([], %{}, "wrk_page", 0, :given)

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("#memory-use")
             |> Enum.count() == 1

      refute has_element?(view, ~s([data-test="programs-wall"]))

      record!([], %{}, Opus.Programs.local(), 0, :given)

      {view, _html} =
        build_conn() |> log_in_user(test_user()) |> mount_athanor("/settings/memory")

      refute has_element?(view, ~s([data-test="programs-wall"]))
    end

    test "a service that has not answered is said as the service it is, never as a machine" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      o = own_athanor_id(ops)
      record!([used(1, o, subject: "srv_o", mib: 500, peak: 500)], %{})
      silent = [Opus.Programs.local(), Prima.LocusPool.builds_endpoint(), "wrk_gone"]
      for endpoint <- silent, do: record!([], %{}, endpoint)
      an_hour_ago = DateTime.add(DateTime.utc_now(), -3_600, :second)

      Arca.Repo.update_all(from(e in Arca.Schemas.MemoryEndpoint, where: e.endpoint in ^silent),
        set: [heard_at: an_hour_ago]
      )

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")
      section = view |> element("#memory-use") |> render()

      refute section =~ "Machine"
      assert section =~ "Counted a few seconds ago."

      # One stop is one sentence, as the shared words say it, its time an
      # element the person's browser shows in their own zone, by the clock
      # on their today (`PrismWeb.CoreComponents.timed/1`).
      {before, _at, rest} =
        PrismWeb.MemoryWords.silent(for e <- silent, do: %{endpoint: e, heard_at: an_hour_ago})

      assert before =~ "The services for builds, programs and runs (wrk_gone) have not answered"

      said =
        view
        |> element(~s(#memory-use [data-test="memory-unanswered"]))
        |> render()
        |> LazyHTML.from_fragment()

      assert [iso] =
               said
               |> LazyHTML.query(~s(time[data-local="clock"]))
               |> LazyHTML.attribute("datetime")

      {:ok, at, 0} = DateTime.from_iso8601(iso)
      assert abs(DateTime.diff(at, an_hour_ago)) <= 1

      assert said |> LazyHTML.text() |> String.trim() ==
               before <> Calendar.strftime(at, "%Y-%m-%d %H:%M UTC") <> rest

      assert section |> String.split(~s(data-test="memory-machine")) |> length() == 2
    end

    test "one machine holding no person's work says so without naming a machine" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      record!([], %{})

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")
      section = view |> element("#memory-use") |> render()

      assert section =~ "No person&#39;s work uses memory now."
      refute section =~ "on it now"
      refute section =~ "Machine"

      # The line under the total says the rows account for none of it.
      assert section =~
               "In use: 1000.0 MB / 4.7 GB; 40.0 MB more is kept ready for the next run."
    end

    test "a row keeps its place when its size passes another's" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      o = own_athanor_id(ops)

      names = %{
        {o, "srv_b"} => %{name: "bee", shown: "program"},
        {o, "srv_a"} => %{name: "ant", shown: "program"}
      }

      record!(
        [
          used(1, o, kind: "program", subject: "srv_b", mib: 900),
          used(2, o, kind: "program", subject: "srv_a", mib: 600),
          used(3, o, kind: "run", mib: 300)
        ],
        names
      )

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")

      rows = fn ->
        view
        |> element(~s(#memory-use [data-test="memory-machine"] table))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("tbody tr")
        |> Enum.map(fn row ->
          row |> LazyHTML.query("td") |> Enum.drop(1) |> Enum.map(&String.trim(LazyHTML.text(&1)))
        end)
      end

      assert rows.() == [
               ["run", "—", "300.0 MB"],
               ["program", "ant", "600.0 MB"],
               ["program", "bee", "900.0 MB"]
             ]

      record!(
        [
          used(4, o, kind: "program", subject: "srv_b", mib: 50),
          used(5, o, kind: "program", subject: "srv_a", mib: 800),
          used(6, o, kind: "run", mib: 950)
        ],
        names,
        "wrk_page",
        3
      )

      send(view.pid, :memory)

      assert rows.() == [
               ["run", "—", "950.0 MB"],
               ["program", "ant", "800.0 MB"],
               ["program", "bee", "50.0 MB"]
             ]
    end

    test "two rows of one person and kind with no name keep their places when their sizes cross" do
      ops = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)
      o = own_athanor_id(ops)

      record!(
        [
          used(1, o, kind: "terminal", subject: "srv_a", mib: 900),
          used(2, o, kind: "terminal", subject: "srv_b", mib: 600)
        ],
        %{}
      )

      {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/memory")

      sizes = fn ->
        view
        |> element(~s(#memory-use [data-test="memory-machine"] table))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("tbody tr td:last-child")
        |> Enum.map(&String.trim(LazyHTML.text(&1)))
      end

      assert sizes.() == ["900.0 MB", "600.0 MB"]

      record!(
        [
          used(3, o, kind: "terminal", subject: "srv_a", mib: 800),
          used(4, o, kind: "terminal", subject: "srv_b", mib: 950)
        ],
        %{},
        "wrk_page",
        2
      )

      send(view.pid, :memory)

      assert sizes.() == ["800.0 MB", "950.0 MB"]
    end
  end
end
