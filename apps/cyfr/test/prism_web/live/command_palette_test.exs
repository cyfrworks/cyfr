# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.CommandPaletteTest do
  # The palette's rows come from the same tool results the pages read, so
  # a row must carry the reference those results actually name.
  use PrismWeb.ConnCase, async: false

  setup do
    test_path = Path.join(System.tmp_dir!(), "palette_#{:rand.uniform(1_000_000)}")
    original = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    on_exit(fn ->
      # A turn the test left finishing may still write under the path; the
      # runners are stopped after this callback, so the removal tolerates it.
      File.rm_rf(test_path)

      if original,
        do: Application.put_env(:arca, :base_path, original),
        else: Application.delete_env(:arca, :base_path)
    end)

    :ok
  end

  test "an installed component is offered by its reference, not as a blank row",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)

    # The developer's lookups, components among them, are offered in dev.
    {:ok, row} = Sanctum.Tenancy.Users.get(user.user_id)
    {:ok, _} = Sanctum.Tenancy.Users.put_prefs(row, %{"mode" => "dev"})
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    {:ok, _} =
      Compendium.Registry.publish_bytes(ctx, Cyfr.Test.Guests.wasm(:catalyst), %{
        name: "palette-probe",
        version: "0.1.0",
        type: "catalyst",
        description: "Test catalyst"
      })

    {view, _html} = mount_athanor(conn, "/settings")

    html =
      view
      |> with_target("#command-palette")
      |> render_click("toggle", %{})

    assert html =~ "catalyst:local.palette-probe:0.1.0"
    assert has_element?(view, ~s(#command-palette [phx-value-to*="palette-probe"]))
    assert has_element?(view, ~s(#command-palette input[placeholder^="Search pages, components"]))
  end

  test "Search's own line names what the lite view searches, and no component", %{conn: conn} do
    conn = log_in_user(conn, test_user())
    seated_athanor()

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})

    assert has_element?(
             view,
             ~s|#command-palette input[placeholder="Search pages, tinctures, threads…  (Esc to close)"]|
           )
  end

  test "a tincture is offered in the Canvas mode, focused, and nothing names /tinctures",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    manifest = %{
      "name" => "palette-app",
      "type" => "tincture",
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html"}
    }

    Arca.Test.UnitFixtures.tenant_component!(ctx, "tincture", "local", "palette-app", "1.0.0",
      manifest: manifest,
      files: [{"index.html", "<!doctype html><title>palette-app</title>"}]
    )

    Prism.TinctureRegistry.reload_athanor(athanor.id)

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

    Arca.Test.UnitFixtures.tenant_component!(ctx, "tincture", "local", "palette-word", "1.0.0",
      manifest: %{
        "name" => "palette-word",
        "type" => "tincture",
        "version" => "1.0.0",
        "publisher" => "local",
        "tincture" => %{"entry" => "index.html"}
      },
      files: [{"index.html", "<!doctype html><title>palette-word</title>"}]
    )

    Prism.TinctureRegistry.reload_athanor(athanor.id)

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

    Arca.Test.UnitFixtures.tenant_component!(ctx, "tincture", "local", "palette-bird", "1.0.0",
      manifest: %{
        "name" => "palette-bird",
        "type" => "tincture",
        "version" => "1.0.0",
        "publisher" => "local",
        "description" => "A game of a small bird flying between pipes",
        "tincture" => %{"entry" => "index.html"}
      },
      files: [{"index.html", "<!doctype html><title>palette-bird</title>"}]
    )

    Arca.Test.UnitFixtures.tenant_component!(ctx, "tincture", "local", "api-kit", "1.0.0",
      manifest: %{
        "name" => "api-kit",
        "type" => "tincture",
        "version" => "1.0.0",
        "publisher" => "local",
        "tincture" => %{"entry" => "index.html"}
      },
      files: [{"index.html", "<!doctype html><title>api-kit</title>"}]
    )

    Prism.TinctureRegistry.reload_athanor(athanor.id)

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
      Arca.Test.UnitFixtures.tenant_component!(ctx, "tincture", publisher, "twin-dash", "1.0.0",
        manifest: %{
          "name" => "twin-dash",
          "type" => "tincture",
          "version" => "1.0.0",
          "publisher" => publisher,
          "tincture" => %{"entry" => "index.html"}
        },
        files: [{"index.html", "<!doctype html><title>twin-dash</title>"}]
      )
    end

    Prism.TinctureRegistry.reload_athanor(athanor.id)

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

  # A component row as the registry writes one, `inserted_at` naming how new
  # it is.
  defp component_row!(ctx, name, inserted_at, description \\ nil, type \\ "catalyst") do
    {:ok, _} =
      Arca.ComponentStorage.put_component(Sanctum.Context.actor(ctx), %{
        id: "cmp_#{name}",
        name: name,
        version: "0.1.0",
        component_type: type,
        description: description || name,
        tags: "[]",
        digest: "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower),
        release_digest: "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower),
        size: 100,
        exports: "[]",
        manifest: "{}",
        publisher: "local",
        publisher_id: "local|local|#{ctx.namespace}",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: inserted_at,
        updated_at: inserted_at
      })
  end

  test "an installed component is found by its name past every listing's bound",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {:ok, row} = Sanctum.Tenancy.Users.get(user.user_id)
    {:ok, _} = Sanctum.Tenancy.Users.put_prefs(row, %{"mode" => "dev"})
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    # `http` first, and the 1,000 a list answers at most newer than it.
    start = DateTime.utc_now() |> DateTime.add(-3_600) |> DateTime.truncate(:microsecond)
    component_row!(ctx, "http", start)
    component_row!(ctx, "fetcher", DateTime.add(start, 1), "Fetches pages, v1.2 and later")
    for n <- 1..1_000, do: component_row!(ctx, "newer-#{n}", DateTime.add(start, n + 1))

    actor = Sanctum.Context.actor(ctx)
    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "components")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "components", token, fn -> :acknowledged end)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})

    # By its plain name, by a kind and publisher before the start of its
    # name, and by the whole label it is shown by.
    for typed <- ["http", "catalyst:local.ht", "catalyst:local.http:0.1.0"] do
      view |> element("#command-palette input") |> render_keyup(%{"value" => typed})

      assert has_element?(
               view,
               ~s(#command-palette [phx-value-to="/components/catalyst:local.http:0.1.0"])
             ),
             typed

      refute has_element?(view, ~s(#command-palette [phx-value-to*="newer-"])), typed
    end

    # Text with a dot that no reference holds is searched as typed: a
    # description's words are still found.
    view |> element("#command-palette input") |> render_keyup(%{"value" => "v1.2"})

    assert has_element?(
             view,
             ~s(#command-palette [phx-value-to="/components/catalyst:local.fetcher:0.1.0"])
           )

    # A reference of another kind finds nothing of this one.
    view |> element("#command-palette input") |> render_keyup(%{"value" => "reagent:local.http"})
    refute has_element?(view, ~s(#command-palette [phx-value-to*="catalyst:local.http"]))
  end

  test "an installed component's row in Dev mode names each kind by its own word",
       %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    {:ok, row} = Sanctum.Tenancy.Users.get(user.user_id)
    {:ok, _} = Sanctum.Tenancy.Users.put_prefs(row, %{"mode" => "dev"})
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    at = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    component_row!(ctx, "hinted-app", at, nil, "tincture")
    component_row!(ctx, "hinted-cat", DateTime.add(at, 1))

    actor = Sanctum.Context.actor(ctx)
    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "components")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "components", token, fn -> :acknowledged end)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})
    view |> element("#command-palette input") |> render_keyup(%{"value" => "hinted"})

    app = ~s(#command-palette [phx-value-to="/components/tincture:local.hinted-app:0.1.0"])
    cat = ~s(#command-palette [phx-value-to="/components/catalyst:local.hinted-cat:0.1.0"])
    assert view |> element(app) |> render() =~ ~r{>\s*tincture\s*</span>}
    refute view |> element(app) |> render() =~ ~r{>\s*app\s*</span>}
    assert view |> element(cat) |> render() =~ ~r{>\s*catalyst\s*</span>}
  end

  test "a desktop is offered as the chooser of desktops, by the shell's key", %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}

    manifest = %{
      "name" => "palette-desk",
      "type" => "tincture",
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html", "desktop" => %{}}
    }

    Arca.Test.UnitFixtures.tenant_component!(ctx, "tincture", "local", "palette-desk", "1.0.0",
      manifest: manifest,
      files: [{"index.html", "<!doctype html><title>palette-desk</title>"}]
    )

    Prism.TinctureRegistry.reload_athanor(athanor.id)

    {view, _html} = mount_athanor(conn, "/settings")
    view |> with_target("#command-palette") |> render_click("toggle", %{})

    route = Sanctum.Tenancy.Athanors.route_slug(athanor)

    assert {:error, {:live_redirect, %{to: to}}} =
             view
             |> element(~s(#command-palette button[phx-value-to="/?shell=desktops"]), "desktop")
             |> render_click()

    assert to == "/a/#{route}/?shell=desktops"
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
end
