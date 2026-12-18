# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.CommandPaletteTest do
  # The palette's rows come from the same tool results the pages read, so
  # a row must carry the reference those results actually name.
  use PrismWeb.ConnCase, async: false

  setup do
    test_path = Path.join(System.tmp_dir!(), "palette_#{:rand.uniform(1_000_000)}")
    original = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      # A turn the test left finishing may still write under the path; the
      # runners are stopped after this callback, so the removal tolerates it.
      File.rm_rf(test_path)

      if original,
        do: Application.put_env(:arca, :test_storage, original),
        else: Application.delete_env(:arca, :test_storage)
    end)

    :ok
  end

  test "an installed entry is offered by its reference, not as a blank row",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)

    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    entry_row!(ctx, "palette-probe", DateTime.utc_now() |> DateTime.truncate(:microsecond))
    acknowledged!(ctx)

    {view, _html} = mount_athanor(conn, "/settings")

    html =
      view
      |> with_target("#command-palette")
      |> render_click("toggle", %{})

    assert html =~ "r:local.palette-probe:0.1.0"

    assert has_element?(
             view,
             ~s(#command-palette [phx-value-to="/compendium/r:local.palette-probe:0.1.0"])
           )

    assert has_element?(
             view,
             ~s|#command-palette input[placeholder="Search settings, tinctures, threads…  (Esc to close)"]|
           )
  end

  # What a person types for a setting finds it, on the page that holds it:
  # the words are theirs, not the page's name.
  describe "the search finds settings" do
    setup %{conn: conn} do
      conn = log_in_user(conn, test_user())
      {view, _html} = mount_athanor(conn, "/settings")
      view |> with_target("#command-palette") |> render_click("toggle", %{})
      {:ok, view: view}
    end

    defp typed(view, text) do
      view |> with_target("#command-palette") |> render_keyup("search", %{"value" => text})

      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#command-palette button[phx-click=pick]")
      |> LazyHTML.attribute("phx-value-to")
    end

    test "\"dock\" finds Preferences' Dock, opened at its place", %{view: view} do
      assert typed(view, "dock") == ["/settings/preferences#dock"]
      assert has_element?(view, "#command-palette button[phx-click=pick]", "Preferences")
      assert typed(view, "auto-hide") == ["/settings/preferences#dock"]
      assert typed(view, "dark") == ["/settings/preferences#appearance"]
    end

    test "\"key\" finds the Vault and API Keys", %{view: view} do
      found = typed(view, "key")
      assert "/vault" in found
      assert "/api-keys" in found
    end

    # A word is matched from its start: "lock" is no part of "block", which
    # People is found by. This device has no lock, so there is none to find.
    test "\"lock\" finds no page for the \"block\" in its words" do
      admin = test_user()
      {:ok, _} = Sanctum.TestContext.ensure_platform(admin.user_id)
      {view, _html} = build_conn() |> log_in_user(admin) |> mount_athanor("/settings")
      view |> with_target("#command-palette") |> render_click("toggle", %{})

      assert "/settings/people" in typed(view, "block")
      assert typed(view, "lock") == []
    end

    # Lock is where a device's own shell unlocked it, and nowhere else: a
    # browser has none to find.
    test "\"lock\" finds Lock on a device its own shell unlocked, and the pick goes to the shell's lock" do
      conn = log_in_user(build_conn(), test_user(), provider: "unlock")
      {view, _html} = mount_athanor(conn, "/settings")
      view |> with_target("#command-palette") |> render_click("toggle", %{})

      assert typed(view, "lock") == ["lock"]
      assert has_element?(view, "#command-palette button[phx-click=pick]", "Lock")

      assert {:error, {:redirect, %{to: to}}} =
               view |> element(~s(#command-palette button[phx-value-to="lock"])) |> render_click()

      assert to == PrismWeb.DeviceUnlockController.lock_url()
    end

    test "a pick of Lock from a browser, which has none, goes nowhere", %{view: view} do
      view |> with_target("#command-palette") |> render_click("pick", %{"to" => "lock"})
      refute has_element?(view, "#command-palette input")
    end

    test "it lists no call of the app's own, typed or not", %{view: view} do
      for text <- ["", "call", "request", "list"] do
        refute Enum.any?(typed(view, text), &String.starts_with?(&1, "/activities?")), text
      end

      refute has_element?(view, "#command-palette button[phx-click=pick]", "Request")
    end
  end

  test "a tincture is offered in the Canvas mode, focused, and nothing names /tinctures",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    manifest = %{
      "name" => "palette-app",
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html"}
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "palette-app", "1.0.0",
      manifest: manifest,
      files: [{"index.html", "<!doctype html><title>palette-app</title>"}]
    )

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), athanor.id)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})

    assert has_element?(
             view,
             ~s(#command-palette [phx-value-to="/?publisher=local&tincture_name=palette-app"])
           )

    refute has_element?(view, ~s(#command-palette [phx-value-to*="/tinctures"]))
  end

  test "a tincture is named a tincture: its hint, its kind and the word that finds it",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "palette-word", "1.0.0",
      manifest: %{
        "name" => "palette-word",
        "version" => "1.0.0",
        "publisher" => "local",
        "tincture" => %{"entry" => "index.html"}
      },
      files: [{"index.html", "<!doctype html><title>palette-word</title>"}]
    )

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), athanor.id)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})
    view |> element("#command-palette input") |> render_keyup(%{"value" => "tincture"})

    item = ~s(#command-palette [phx-value-to="/?publisher=local&tincture_name=palette-word"])
    assert has_element?(view, item, "Tincture")
    assert view |> element(item) |> render() =~ ~r{>\s*tincture\s*</span>}
    refute view |> element(item) |> render() =~ ~r{>\s*app\s*<}i

    html = view |> element("#command-palette input") |> render_keyup(%{"value" => "app"})
    refute html =~ "palette-word"
  end

  test "an administrator's Search finds People by block, and nobody else's does", %{conn: conn} do
    people = ~s(#command-palette [phx-value-to$="/settings/people"])

    for {person, found?} <- [{test_user(), false}, {test_user(), true}] do
      if found?, do: {:ok, _} = Sanctum.TestContext.ensure_platform(person.user_id)
      {view, _html} = conn |> recycle() |> log_in_user(person) |> mount_athanor("/settings")
      view |> with_target("#command-palette") |> render_click("toggle", %{})
      view |> element("#command-palette input") |> render_keyup(%{"value" => "block"})
      assert has_element?(view, people, "People") == found?
    end
  end

  # An app is listed by its name, the name its desktop tile shows, while
  # its description still finds it; a row whose name holds what is typed
  # comes before one found by its other words; Enter opens the first result for what the field holds, and with
  # none opens nothing.
  test "an app is listed by its name, found by its description, and Enter opens the first result",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "palette-bird", "1.0.0",
      manifest: %{
        "name" => "palette-bird",
        "version" => "1.0.0",
        "publisher" => "local",
        "description" => "A game of a small bird flying between pipes",
        "tincture" => %{"entry" => "index.html"}
      },
      files: [{"index.html", "<!doctype html><title>palette-bird</title>"}]
    )

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "api-kit", "1.0.0",
      manifest: %{
        "name" => "api-kit",
        "version" => "1.0.0",
        "publisher" => "local",
        "tincture" => %{"entry" => "index.html"}
      },
      files: [{"index.html", "<!doctype html><title>api-kit</title>"}]
    )

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), athanor.id)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})
    view |> element("#command-palette input") |> render_keyup(%{"value" => "pipes"})
    html = view |> element("#command-palette") |> render()

    item = ~s(#command-palette [phx-value-to="/?publisher=local&tincture_name=palette-bird"])

    assert view |> element(item) |> render() =~
             ~r{<span class="flex-1 truncate">\s*palette-bird\s*</span>}

    refute html =~ "flying between pipes"
    assert html =~ "Enter opens the first"
    refute html =~ "↑ ↓ navigate"

    assert view |> element("#command-palette form") |> render_submit(%{"value" => "zz-none"}) =~
             "No matches."

    # The API Keys page (`/api-keys`) matches "api-k" by its address alone,
    # and pages are listed before apps; the app whose name holds it comes
    # first.
    assert {:error, {:live_redirect, %{to: to}}} =
             view |> element("#command-palette form") |> render_submit(%{"value" => "api-k"})

    assert to == athanor_path("/?publisher=local&tincture_name=api-kit", athanor)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> element("#command-palette form") |> render_submit(%{"value" => "flying"})

    assert to == athanor_path("/?publisher=local&tincture_name=palette-bird", athanor)
  end

  # Two publishers' apps of one name never read alike: each row shows its
  # publisher, and each names its own app's address.
  test "two apps of one name are each listed by publisher and name", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    for publisher <- ["local", "acme"] do
      Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", publisher, "twin-dash", "1.0.0",
        manifest: %{
          "name" => "twin-dash",
          "version" => "1.0.0",
          "publisher" => publisher,
          "tincture" => %{"entry" => "index.html"}
        },
        files: [{"index.html", "<!doctype html><title>twin-dash</title>"}]
      )
    end

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), athanor.id)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})
    view |> element("#command-palette input") |> render_keyup(%{"value" => "twin"})

    for publisher <- ["local", "acme"] do
      item =
        ~s(#command-palette [phx-value-to="/?publisher=#{publisher}&tincture_name=twin-dash"])

      assert view |> element(item) |> render() =~
               ~r{<span class="flex-1 truncate">\s*#{publisher}\.twin-dash\s*</span>}
    end
  end

  # The page a person is at offers its own request; the search lists no
  # other call, the app's own among them.
  test "the page at a request offers that request, and the search lists no other call",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)

    ctx = %{
      Sanctum.TestContext.local(:prism)
      | user_id: user.user_id,
        athanor_id: seated_athanor().id,
        request_id: Prima.UUID7.request_id()
    }

    call =
      Prima.Decision.new(
        call_id: Prima.UUID7.generate_id("call"),
        request_id: ctx.request_id,
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        plane: :external,
        tool: "palette",
        action: "pick",
        inserted_at: DateTime.add(DateTime.utc_now(), 60),
        admission: :admitted
      )

    :ok = Sanctum.Decisions.open(ctx, call, %{input: %{}})
    item = ~s(#command-palette [phx-value-to="/activities?id=#{ctx.request_id}"])

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})
    refute has_element?(view, item)
    refute has_element?(view, "#command-palette", "palette / pick")

    {view, _html} = mount_athanor(conn, "/activities?id=#{ctx.request_id}")
    view |> with_target("#command-palette") |> render_click("toggle", %{})
    assert has_element?(view, item, "Open this request")

    assert {:error, {:live_redirect, %{to: to}}} = view |> element(item) |> render_click()
    assert to =~ ~r{/activities\?id=#{ctx.request_id}\z}
  end

  # An entry row as the registry writes one, `inserted_at` naming how new
  # it is.
  defp entry_row!(ctx, name, inserted_at, description \\ nil, kind \\ "r", publisher \\ "local") do
    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
        id: "cmp_#{name}",
        name: name,
        version: "0.1.0",
        kind: kind,
        description: description || name,
        tags: "[]",
        digest: "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower),
        release_digest: "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower),
        size: 100,
        exports: "[]",
        manifest: "{}",
        publisher: publisher,
        publisher_id: "#{publisher}|local|#{ctx.namespace}",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: inserted_at,
        updated_at: inserted_at
      })
  end

  # The rows these tests write are the registry's: the root's projection is
  # told it holds them, so a read derives nothing over them.
  defp acknowledged!(ctx) do
    actor = Sanctum.Context.actor(ctx)
    projection = hd(Prima.EntryPath.base_prefix())
    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, projection)

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, projection, token, fn -> :acknowledged end)

    :ok
  end

  test "an installed entry is found by its name past every listing's bound",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    # `http` first, and the 1,000 a list answers at most newer than it.
    start = DateTime.utc_now() |> DateTime.add(-3_600) |> DateTime.truncate(:microsecond)
    entry_row!(ctx, "http", start)
    entry_row!(ctx, "fetcher", DateTime.add(start, 1), "Fetches pages, v1.2 and later")
    for n <- 1..1_000, do: entry_row!(ctx, "newer-#{n}", DateTime.add(start, n + 1))

    acknowledged!(ctx)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})

    # By its plain name, by a kind and publisher before the start of its
    # name, and by its reference typed on to the whole label it is shown
    # by, its version among it.
    label = "r:local.http:0.1.0"

    typing =
      for n <- String.length("r:local.http")..String.length(label), do: String.slice(label, 0, n)

    for typed <- ["http", "r:local.ht" | typing] do
      view |> element("#command-palette input") |> render_keyup(%{"value" => typed})

      assert has_element?(
               view,
               ~s(#command-palette [phx-value-to="/compendium/r:local.http:0.1.0"])
             ),
             typed

      refute has_element?(view, ~s(#command-palette [phx-value-to*="newer-"])), typed
    end

    # Text with a dot that no reference holds is searched as typed: a
    # description's words are still found.
    view |> element("#command-palette input") |> render_keyup(%{"value" => "v1.2"})

    assert has_element?(
             view,
             ~s(#command-palette [phx-value-to="/compendium/r:local.fetcher:0.1.0"])
           )

    # A reference of another kind finds nothing of this one.
    view |> element("#command-palette input") |> render_keyup(%{"value" => "t:local.http"})
    refute has_element?(view, ~s(#command-palette [phx-value-to*="r:local.http"]))
  end

  test "an entry whose publisher has dots is found by its whole reference", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    # A blank description: only the reference's name part can find it.
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    entry_row!(ctx, "widget", now, "", "r", "stripe.com")
    acknowledged!(ctx)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})

    for typed <- ["r:stripe.com.widget:0.1.0", "r:stripe.com.widget", "r:stripe.com.wid"] do
      view |> element("#command-palette input") |> render_keyup(%{"value" => typed})

      assert has_element?(
               view,
               ~s(#command-palette [phx-value-to="/compendium/r:stripe.com.widget:0.1.0"])
             ),
             typed
    end
  end

  test "an entry is found by its reference past every newer entry of a like name",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    # `http` first, and fifty newer whose names hold its name: a search for
    # the name answers them before it.
    start = DateTime.utc_now() |> DateTime.add(-3_600) |> DateTime.truncate(:microsecond)
    entry_row!(ctx, "http", start, "")
    for n <- 1..50, do: entry_row!(ctx, "http-#{n}", DateTime.add(start, n), "")
    acknowledged!(ctx)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})

    for typed <- ["r:local.http:0.1.0", "r:local.http"] do
      view |> element("#command-palette input") |> render_keyup(%{"value" => typed})

      assert has_element?(
               view,
               ~s(#command-palette [phx-value-to="/compendium/r:local.http:0.1.0"])
             ),
             typed
    end
  end

  test "an installed entry's row in Dev mode names each kind by its own word",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    at = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    entry_row!(ctx, "hinted-app", at, nil, "t")
    entry_row!(ctx, "hinted-tool", DateTime.add(at, 1))

    acknowledged!(ctx)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})
    view |> element("#command-palette input") |> render_keyup(%{"value" => "hinted"})

    app = ~s(#command-palette [phx-value-to="/compendium/t:local.hinted-app:0.1.0"])
    tool = ~s(#command-palette [phx-value-to="/compendium/r:local.hinted-tool:0.1.0"])
    assert view |> element(app) |> render() =~ ~r{>\s*tincture\s*</span>}
    refute view |> element(app) |> render() =~ ~r{>\s*app\s*</span>}
    assert view |> element(tool) |> render() =~ ~r{>\s*reagent\s*</span>}
    assert view |> element(tool) |> render() =~ ~r{>\s*Entry\s*</span>}
  end

  test "Tinctures closes the palette and asks the desktop for its door", %{conn: conn} do
    conn = log_in_user(conn, test_user())
    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})

    view
    |> element(~s(#command-palette [phx-value-to="door"]), "Tinctures")
    |> render_click()

    assert_push_event(view, "show_door", %{})
    refute has_element?(view, ~s(#command-palette [phx-value-to="door"]))
  end

  test "Dev mode's Open the canvas, on an address that names a tincture, closes the palette and " <>
         "asks the desktop for the canvas it shows",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {view, _html} = mount_athanor(conn, "/?publisher=local&tincture_name=palette-x")
    view |> with_target("#command-palette") |> render_click("toggle", %{})

    view
    |> element(~s(#command-palette [phx-value-to="canvas"]), "Open the canvas")
    |> render_click()

    assert_push_event(view, "show_canvas", %{})
    refute has_element?(view, ~s(#command-palette [phx-value-to]))
  end

  test "a canvas is offered as Preferences at the canvas settings", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    manifest = %{
      "name" => "palette-desk",
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html", "canvas" => %{}}
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "palette-desk", "1.0.0",
      manifest: manifest,
      files: [{"index.html", "<!doctype html><title>palette-desk</title>"}]
    )

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), athanor.id)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})

    route = Sanctum.Tenancy.Athanors.route_slug(athanor)

    assert {:error, {:live_redirect, %{to: to}}} =
             view
             |> element(
               ~s(#command-palette button[phx-value-to="/settings/preferences#canvases"]),
               "canvas"
             )
             |> render_click()

    assert to == "/a/#{route}/settings/preferences#canvases"
  end

  # A workspace thread of `athanor_id` titled `title`, as the store writes one.
  defp thread!(athanor_id, title) do
    now = DateTime.utc_now()
    id = Prima.UUID7.generate_id("thread")

    {1, _} =
      Arca.Repo.insert_all(Arca.Schemas.Thread, [
        %{
          id: id,
          athanor_id: athanor_id,
          kind: "workspace",
          workspace_state: "done",
          title: title,
          created_by: Prima.Author.system(),
          last_message_at: now,
          inserted_at: now,
          updated_at: now
        }
      ])

    id
  end

  # The field's search is debounced, so the Escape that closes the palette
  # sends one after the close.
  test "Search closed and opened again is empty, though the field's last search came after the close",
       %{conn: conn} do
    {view, _html} = mount_athanor(log_in_user(conn, test_user()), "/settings")
    palette = with_target(view, "#command-palette")

    render_click(palette, "toggle", %{})
    render_keyup(palette, "search", %{"value" => "vau"})
    assert has_element?(view, ~s(#command-palette input[value="vau"]))

    render_click(palette, "close", %{})
    render_keyup(palette, "search", %{"value" => "vau"})
    render_click(palette, "toggle", %{})

    assert has_element?(view, ~s(#command-palette input[value=""]))
    assert has_element?(view, ~s(#command-palette [phx-value-to="/settings"]))
  end

  test "a typed title lists the person's thread, which opens through the desktop's threads key, and another athanor's never",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    other = test_user()
    theirs = Sanctum.Test.People.athanor!(other.user_id)

    mine = thread!(athanor.id, "Moon Report")
    not_mine = thread!(theirs.id, "Moon Report too")

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})
    view |> element("#command-palette input") |> render_keyup(%{"value" => "mOOn rep"})

    assert has_element?(
             view,
             ~s(#command-palette button[phx-value-to="/?shell=threads&ref=#{mine}"]),
             "Moon Report"
           )

    refute has_element?(view, ~s(#command-palette [phx-value-to*="#{not_mine}"]))

    route = Sanctum.Tenancy.Athanors.route_slug(athanor)

    assert {:error, {:live_redirect, %{to: to}}} =
             view
             |> element(~s(#command-palette button[phx-value-to="/?shell=threads&ref=#{mine}"]))
             |> render_click()

    assert to == "/a/#{route}/?shell=threads&ref=#{mine}"
  end

  # The one name: Search finds a thread by the name the list shows, a pair
  # by its other person and a daily thread by its day in words.
  test "Search finds a pair by its other person's name and today's thread by its weekday, each by the name the list shows",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    instance = Arca.Test.SuiteBoot.instance()
    peer = test_user(%{name: "Quill #{System.unique_integer([:positive])}"})
    name = Sanctum.Tenancy.Users.public_name(instance, peer.user_id)
    for person <- [user.user_id, peer.user_id], do: Sanctum.Test.People.admit!(person, instance)
    {:ok, pair} = Sanctum.SharedThreads.pair(instance, user.user_id, peer.user_id)
    me = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
    day = Aqua.today(me)
    {:ok, today} = Arca.ThreadStorage.daily(Sanctum.Context.actor(me), day)
    words = Calendar.strftime(day, "%a %-d %b %Y")
    row = fn id -> ~s(#command-palette button[phx-value-to="/?shell=threads&ref=#{id}"]) end

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})

    # Its key is named for the person's keyboard, Ctrl+Shift+K off a Mac.
    assert has_element?(
             view,
             ~s(#command-palette span[class*="html[data-mac]_&]:hidden"]),
             "Ctrl+Shift+K"
           )

    view |> element("#command-palette input") |> render_keyup(%{"value" => "quill"})

    assert has_element?(view, row.(pair.id), name)

    # A thread's name wraps whole, with its name as its title, since what
    # tells two threads apart ends it; every other row keeps to one line.
    assert has_element?(view, row.(pair.id) <> ~s( span.break-words[title="#{name}"]), name)
    refute render(view) =~ "A shared thread"

    # A talk of two is told from a group of the same people.
    assert has_element?(view, row.(pair.id), "DM")
    {:ok, group} = Sanctum.SharedThreads.create(instance, user.user_id, "Quill club")
    view |> element("#command-palette input") |> render_keyup(%{"value" => "quill c"})
    assert has_element?(view, row.(group.id), "group")
    view |> element("#command-palette input") |> render_keyup(%{"value" => "quill"})

    for typed <- [Calendar.strftime(day, "%a"), words] do
      view |> element("#command-palette input") |> render_keyup(%{"value" => typed})
      assert has_element?(view, row.(today.id), words)
    end
  end
end
