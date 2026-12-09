# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.CompendiumLiveTest do
  @moduledoc """
  Provenance in the Compendium: a bundled copy wears its badge,
  offers Reset and no Remove (it isn't the athanor's to delete); Reset
  restores the shipped bytes over an edit; a newer shipped version is
  offered as Update and pulled in beside the copy. A consent whose head
  or profile row is damaged, or that the store cannot answer, is said as
  such and never offered a grant over a consent that exists. A setup plan
  the call is refused is said in the refusal's sentence, on the expand and
  on the refresh after a grant, in place of the plan, its badge and the
  grant.
  """

  use PrismWeb.ConnCase, async: false

  require Ecto.Query

  alias Sanctum.Test.ConsentFixtures

  @ref "r:local.shelf-tool"
  @profile "prof_shelf_tool"

  @valid_wasm Cyfr.Test.Guests.wasm(:reagent)

  @version_dir ["entries", "local", "r", "shelf-tool", "1.0.0"]

  # The shipped copy's Reset, offered once its row is open on its versions.
  @reset ~s(button[phx-click="ask_reset"][phx-value-ref="r:local.shelf-tool:1.0.0"])

  # The guest's WIT folder, written into the unit folder `dir` as a
  # unit's files are laid: each file's segments under the unit.
  defp lay_wit!(dir) do
    for {segments, bytes} <- Cyfr.Test.Guests.unit_files(:reagent) do
      path = Path.join([dir | segments])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes)
    end
  end

  setup %{conn: conn} do
    # A private seed tree shipping one reagent; the suite's shared seed
    # stays untouched.
    base = Path.join(System.tmp_dir!(), "compendium_live_#{System.unique_integer([:positive])}")
    seed = Path.join(base, "seed")
    shipped = Path.join([seed, "entries", "local", "r", "shelf-tool", "1.0.0"])
    File.mkdir_p!(shipped)

    File.write!(
      Path.join(shipped, "cyfr-manifest.json"),
      Jason.encode!(%{"version" => "1.0.0", "description" => "shipped"})
    )

    File.write!(Path.join(shipped, "reagent.wasm"), @valid_wasm)
    lay_wit!(shipped)

    prev_seed = Application.fetch_env!(:arca, :seed_path)
    Application.put_env(:arca, :seed_path, seed)

    on_exit(fn ->
      Application.put_env(:arca, :seed_path, prev_seed)
      File.rm_rf!(base)
    end)

    user = test_user()
    conn = log_in_user(conn, user)

    # Signing in copied the shipped version into the athanor the view
    # will mount; the scan mints its row.
    ctx =
      Sanctum.Context.internal(
        Arca.Test.SuiteBoot.instance(),
        user_id: "_test",
        athanor_id: seated_athanor().id,
        scope: :athanor
      )

    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)

    {:ok, conn: conn, ctx: ctx, seed: seed}
  end

  test "a scan's refusals stay listed on the page, each in its sentence, until the next scan",
       %{conn: conn, ctx: ctx} do
    max = Prima.HostAPI.max_artifact_bytes()
    core_module = <<0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00>>
    manifest = &Jason.encode!(%{"version" => &1})
    unit = &["entries", "local", "r", &1, &2]

    # Two refusals, twenty entries: more than the log's 12rem shows at once.
    big = for patch <- 1..3, do: "1.0.#{patch}"
    core = for patch <- 1..17, do: "1.0.#{patch}"

    for version <- big do
      Arca.Test.UnitFixtures.lay_unit!(ctx, unit.("big-tool", version), [
        {"cyfr-manifest.json", manifest.(version)},
        {"reagent.wasm", Prima.Test.PaddedComponent.pad(@valid_wasm, max + 1)}
      ])
    end

    for version <- core do
      Arca.Test.UnitFixtures.lay_unit!(ctx, unit.("core-tool", version), [
        {"cyfr-manifest.json", manifest.(version)},
        {"reagent.wasm", core_module}
      ])
    end

    {view, _html} = mount_athanor(conn, "/compendium")
    view |> element("button[phx-click=register]") |> render_click()

    Prima.Test.Wait.wait_until(
      fn -> render(view) =~ "entries; 20 not registered, listed on this page" end,
      5_000,
      "the scan that refuses"
    )

    log = view |> element("#register-log") |> render()

    for version <- big do
      assert log =~
               "big-tool #{version} was not registered: The reagent is #{max + 1} bytes, " <>
                 "and a reagent runs only up to #{max} bytes; make it smaller to register it."
    end

    for version <- core do
      assert log =~
               "core-tool #{version} was not registered: The binary is a core WebAssembly " <>
                 "module, not a component; CYFR registers and runs WebAssembly components only."
    end

    # The next scan, which refuses nothing, leaves no list.
    actor = Sanctum.Context.actor(ctx)
    for version <- big, do: :ok = Arca.delete_tree(actor, unit.("big-tool", version))
    for version <- core, do: :ok = Arca.delete_tree(actor, unit.("core-tool", version))

    view |> element("button[phx-click=register]") |> render_click()

    Prima.Test.Wait.wait_until(
      fn -> not has_element?(view, "#register-log") end,
      5_000,
      "the scan that refuses nothing"
    )

    refute render(view) =~ "was not registered"
  end

  # The store made unable to read `table` for the rest of the test: the
  # table renamed inside the test's sandbox transaction, which the sandbox
  # rolls back on every exit of the test, the table's name with it. This
  # file is synchronous (`async: false`) because the rename is seen by
  # every process on the test's connection.
  defp unreadable!(table) do
    Arca.Repo.query!("ALTER TABLE #{table} RENAME TO #{table}_unreadable")
    :ok
  end

  defp expanded_html(conn) do
    {view, _html} = mount_athanor(conn, "/compendium")
    render_click(view, "toggle_expand", %{"ref" => "r:local.shelf-tool"})
    {view, render(view)}
  end

  test "the tinctures are grouped under Tinctures", %{conn: conn, ctx: ctx} do
    {:ok, _} = Compendium.Scaffold.create(ctx, "shelf-app", "t", "0.1.0")
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {view, _html} = mount_athanor(conn, "/compendium")

    assert has_element?(view, ~s(section[data-kind="t"] h3), "Tinctures")
    assert has_element?(view, ~s(section[data-kind="t"] [data-glossary="tincture"]))
    refute render(view) =~ ~r/>\s*Apps\s*</
  end

  # The words a person first meets here, each with its sentence
  # (`Prima.Glossary`), and the list filtered by the kind's letter.
  test "says what the Compendium, an entry and a reference are, and filters by kind", %{
    conn: conn,
    ctx: ctx
  } do
    {:ok, _} = Compendium.Scaffold.create(ctx, "shelf-app", "t", "0.1.0")
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {view, _html} = mount_athanor(conn, "/compendium")

    for {word, key} <- [compendium: "compendium", entry: "entry", reference: "reference"] do
      assert has_element?(view, ~s([data-glossary="#{key}"]), Prima.Glossary.sentence(word))
    end

    assert has_element?(view, ~s(section[data-kind="r"] h3), "Reagents")
    assert has_element?(view, ~s(section[data-kind="r"] [data-glossary="reagent"]))

    view |> element(~s(button[phx-click="filter_kind"][phx-value-kind="t"])) |> render_click()
    assert has_element?(view, ~s(section[data-kind="t"]))
    refute has_element?(view, ~s(section[data-kind="r"]))

    view |> element(~s(button[phx-click="filter_kind"][phx-value-kind="r"])) |> render_click()
    assert has_element?(view, ~s(section[data-kind="r"]))
    refute has_element?(view, ~s(section[data-kind="t"]))
  end

  test "a bundled copy wears its badge, offers Reset and no Remove", %{conn: conn} do
    {view, html} = expanded_html(conn)

    assert html =~ "shelf-tool"
    assert html =~ ~r/>\s*bundled\s*</
    refute has_element?(view, ~s(button[phx-click="ask_remove"]))

    # Reset asks first, naming the copy by its name and version.
    view |> element(@reset, "Reset") |> render_click()

    assert ask_card(view) == %{
             title: "Reset shelf-tool 1.0.0 to the shipped version?",
             sentence: "Any edits to it are lost.",
             label: "Reset to shipped"
           }
  end

  test "Reset restores the shipped bytes over an edit", %{conn: conn, ctx: ctx} do
    :ok = Arca.put(Sanctum.Context.actor(ctx), @version_dir ++ ["notes.txt"], "edited")
    assert {:ok, true} = Arca.Overlay.edited?(Sanctum.Context.actor(ctx), @version_dir)

    {view, _html} = expanded_html(conn)
    render_click(view, "reset", %{"ref" => "r:local.shelf-tool:1.0.0"})
    assert render(view) =~ "Reset shelf-tool 1.0.0 to the shipped version"

    # The edit is gone; the copy matches the shipped version again, and a
    # fresh mount agrees.
    refute Arca.exists?(Sanctum.Context.actor(ctx), @version_dir ++ ["notes.txt"])
    assert {:ok, false} = Arca.Overlay.edited?(Sanctum.Context.actor(ctx), @version_dir)

    {_view, html} = expanded_html(conn)
    assert html =~ ~r/>\s*bundled\s*</
  end

  test "a grant is asked in the page's system layer, not drawn on the page, and the plan is read again once granted",
       %{conn: conn, ctx: ctx} do
    {view, _html} = expanded_html(conn)

    view |> element("button[phx-click=open_consent]", "Grant access") |> render_click()
    html = render(view)

    assert html =~ ~s(data-kind="grant")
    assert has_element?(view, "#system-layer-title", "Grant shelf-tool")
    # The person's own athanor is named as theirs.
    assert has_element?(view, ".consent-sheet__subtitle", "in your athanor")
    assert has_element?(view, ~s(#system-layer-dialog [data-test="grant-sheet"]))
    refute has_element?(view, "#consent-sheet-dialog")

    view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()

    # The layer asks its sheet for the walk, commits, and reports.
    Prima.Test.Wait.wait_until(
      fn -> :sys.get_state(view.pid).socket.assigns.grant_prompt == nil end,
      5_000,
      "the grant"
    )

    html = render(view)
    refute html =~ ~s(data-kind="grant")
    assert :sys.get_state(view.pid).socket.assigns.grant_prompt == nil
    assert {:ok, [_profile | _]} = Sanctum.Consent.profiles(ctx, "r:local.shelf-tool")
  end

  test "a grant asked here opens on the plan's suggestion, and a need the reagent reads " <>
         "itself links to the update this page offers",
       %{conn: conn, ctx: ctx} do
    manifest = fn version ->
      %{
        "name" => "shelf-model",
        "version" => version,
        "publisher" => "local",
        "needs" => %{
          "api_key" => %{
            "type" => "api_key:shelf.example",
            "reason" => "to call the shelf's model",
            "fields" => ["SHELF_KEY"],
            "hosts" => ["api.shelf.example"]
          }
        },
        "caps" => %{"egress" => %{"domains" => ["api.shelf.example"]}}
      }
    end

    # A shipped reagent that reads its key itself, and a newer version
    # shipped since.
    {:ok, _} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "shelf-model", "1.0.0",
        manifest: manifest.("1.0.0"),
        wasm: @valid_wasm,
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    Arca.Test.UnitFixtures.seed_entry!("r", "local", "shelf-model", "1.1.0",
      manifest: manifest.("1.1.0"),
      wasm: @valid_wasm,
      unit_files: Cyfr.Test.Guests.unit_files(:reagent)
    )

    grant = fn ->
      {view, _html} = mount_athanor(conn, "/compendium")
      render_click(view, "toggle_expand", %{"ref" => "r:local.shelf-model"})
      render(view)
      view |> element("button[phx-click=open_consent]", "Grant access") |> render_click()
      render(view)
      view
    end

    # No vault entry it may read: the sheet names the newer version,
    # linking to this page's row for the reagent, where Update is.
    view = grant.()

    assert has_element?(
             view,
             ~s(#system-layer-dialog a[data-test="grant-update"]),
             "Update r:local.shelf-model to 1.1.0"
           )

    [href] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(a[data-test="grant-update"]))
      |> LazyHTML.attribute("href")

    assert href =~ "/compendium?"

    assert URI.decode_query(URI.parse(href).query) == %{
             "ref" => "r:local.shelf-model",
             "setup" => "true"
           }

    # An entry it may read: the grant opens with it bound.
    person = %{Sanctum.TestContext.local() | athanor_id: ctx.athanor_id}

    {:ok, entry} =
      Sanctum.TestContext.create_vault(person, %{
        name: "shelf key",
        kind: "api_key",
        provider_hint: "shelf.example",
        fields: %{"SHELF_KEY" => "sk-shelf"},
        destination: %{"hosts" => ["api.shelf.example"]},
        disclose: true
      })

    view = grant.()

    assert has_element?(
             view,
             ~s(#system-layer-dialog [data-test="grant-pick"][aria-pressed="true"]),
             entry.name
           )
  end

  test "a newer shipped version is offered as Update and pulled in beside the copy", %{
    conn: conn,
    ctx: ctx,
    seed: seed
  } do
    newer = Path.join([seed, "entries", "local", "r", "shelf-tool", "1.1.0"])
    File.mkdir_p!(newer)

    File.write!(
      Path.join(newer, "cyfr-manifest.json"),
      Jason.encode!(%{"version" => "1.1.0", "description" => "shipped"})
    )

    File.write!(Path.join(newer, "reagent.wasm"), @valid_wasm)
    lay_wit!(newer)

    {view, html} = expanded_html(conn)
    assert html =~ "Update to 1.1.0"
    refute html =~ "1.1.0</span>"

    render_click(view, "pull", %{"ref" => "r:local.shelf-tool:1.1.0"})

    # The copy lands, registered, and the page shows it as the latest
    # version with nothing left to update to, named as a person reads it:
    # by its name and version, never its reference.
    Prima.Test.Wait.wait_until(fn -> render(view) =~ "Pulled shelf-tool 1.1.0" end)

    html = render(view)
    refute html =~ "Pulled r:"
    refute html =~ "Update to"
    assert html =~ "1.1.0"

    newer_dir = ["entries", "local", "r", "shelf-tool", "1.1.0"]
    assert Arca.Overlay.unit_status(Sanctum.Context.actor(ctx), newer_dir) == {:ok, :shipped}
    assert Arca.Overlay.unit_status(Sanctum.Context.actor(ctx), @version_dir) == {:ok, :shipped}

    assert {:ok, %{version: "1.1.0"}} =
             Compendium.Registry.get_latest(ctx, "shelf-tool", "local", "r")
  end

  test "a pull asked while the CYFR is closing starts nothing and says so", %{
    conn: conn,
    ctx: ctx,
    seed: seed
  } do
    newer = Path.join([seed, "entries", "local", "r", "shelf-tool", "1.1.0"])
    File.mkdir_p!(newer)

    File.write!(
      Path.join(newer, "cyfr-manifest.json"),
      Jason.encode!(%{"version" => "1.1.0", "description" => "shipped"})
    )

    File.write!(Path.join(newer, "reagent.wasm"), @valid_wasm)
    lay_wit!(newer)

    {view, html} = expanded_html(conn)
    assert html =~ "Update to 1.1.0"

    instance = ctx.instance
    on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
    assert {:ok, _out} = Cyfr.Instances.Gate.begin_close(instance)

    assert render_click(view, "pull", %{"ref" => "r:local.shelf-tool:1.1.0"}) =~
             "Failed to start pull"

    assert {:ok, %{version: "1.0.0"}} =
             Compendium.Registry.get_latest(ctx, "shelf-tool", "local", "r")
  end

  describe "the consent section over a head it cannot read" do
    # A damaged head or profile row, or one the store cannot answer, is
    # said in the section's own sentence and offered no grant, which could
    # not repair it; a head never granted is still a grant to make.

    test "a damaged head is said in its own sentence, and no grant is offered over it",
         %{conn: conn, ctx: ctx} do
      grant_head!(ctx)
      :ok = ConsentFixtures.hand_edit_head!(ctx, @profile, scope: "sideways")

      {view, _html} = expanded_html(conn)

      assert has_element?(
               view,
               ~s([data-test="consent-unreadable"]),
               "this profile's consent is damaged and cannot be used — " <>
                 "revoke profile #{@profile} and grant it again"
             )

      refute render(view) =~ "Needs grant"
      refute has_element?(view, "button[phx-click=open_consent]", "Grant access")

      Cyfr.Test.Sandbox.end_views()
    end

    @tag :capture_log
    test "a head the store cannot answer is said in its own sentence, and no grant is offered",
         %{conn: conn, ctx: ctx} do
      grant_head!(ctx)
      {view, _html} = mount_athanor(conn, "/compendium")
      Arca.Repo.query!("ALTER TABLE consents RENAME TO consents_unavailable")
      render_click(view, "toggle_expand", %{"ref" => @ref})

      assert has_element?(
               view,
               ~s([data-test="consent-unreadable"]),
               "this profile's consent cannot be read right now — try again"
             )

      refute render(view) =~ "Needs grant"
      refute has_element?(view, "button[phx-click=open_consent]", "Grant access")

      Cyfr.Test.Sandbox.end_views()
    end

    test "a profile row that does not decode is said in its own sentence, and no grant is offered",
         %{conn: conn, ctx: ctx} do
      :ok =
        ConsentFixtures.seed_profile!(ctx, %{
          id: @profile,
          source_ref: @ref,
          kind: :owner,
          label: "default",
          status: :active
        })

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(p in Arca.Schemas.Profile,
            where: p.athanor_id == ^ctx.athanor_id and p.id == @profile
          ),
          set: [kind: "sideways"]
        )

      {view, _html} = expanded_html(conn)

      assert has_element?(
               view,
               ~s([data-test="consent-unreadable"]),
               "this profile is damaged and cannot be used — " <>
                 "revoke profile #{@profile} and grant it again"
             )

      refute render(view) =~ "Needs grant"
      refute has_element?(view, "button[phx-click=open_consent]", "Grant access")

      Cyfr.Test.Sandbox.end_views()
    end

    @tag :capture_log
    test "a profile list the store cannot answer is said in its own sentence, and no grant is offered",
         %{conn: conn, ctx: ctx} do
      grant_head!(ctx)
      {view, _html} = mount_athanor(conn, "/compendium")
      Arca.Repo.query!("ALTER TABLE profiles RENAME TO profiles_unavailable")
      render_click(view, "toggle_expand", %{"ref" => @ref})

      assert has_element?(
               view,
               ~s([data-test="consent-unreadable"]),
               "this entry's consent cannot be read right now — try again"
             )

      refute render(view) =~ "Needs grant"
      refute has_element?(view, "button[phx-click=open_consent]", "Grant access")

      Cyfr.Test.Sandbox.end_views()
    end

    test "a head never granted is still a grant to make", %{conn: conn, ctx: ctx} do
      :ok =
        ConsentFixtures.seed_profile!(ctx, %{
          id: @profile,
          source_ref: @ref,
          kind: :owner,
          label: "default",
          status: :active
        })

      {view, html} = expanded_html(conn)

      assert html =~ "Needs grant"
      assert has_element?(view, "button[phx-click=open_consent]", "Grant access")
      refute has_element?(view, ~s([data-test="consent-unreadable"]))

      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "a reagent whose lender is damaged" do
    # A borrower whose dependency's lending profile has a head whose bytes
    # fail their digest, or do not parse, is not ready; the grant the page
    # offers to ask is refused in the damage's own sentence, and no grant
    # sheet opens offering that lender again.
    @lend_dep "r:local.shelf-lend-dep"
    @borrower "r:local.shelf-borrower"

    test "a lender head failing its digest or not parsing is refused in its own sentence, " <>
           "and no grant sheet offers it",
         %{conn: conn, ctx: ctx} do
      person = %{Sanctum.TestContext.local() | athanor_id: ctx.athanor_id}

      ship_reagent!(ctx, "shelf-lend-dep", %{
        "needs" => %{
          "api_key" => %{
            "type" => "api_key:example.com",
            "reason" => "to call the example API",
            "fields" => ["KEY"],
            "attach" => %{
              "in" => "header",
              "name" => "Authorization",
              "template" => "Bearer {value}"
            },
            "hosts" => ["api.example.com"]
          }
        },
        "caps" => %{"egress" => %{"domains" => ["api.example.com"]}}
      })

      ship_reagent!(ctx, "shelf-borrower", %{
        "dependencies" => %{"static" => [%{"ref" => @lend_dep}]}
      })

      {:ok, entry} =
        Sanctum.TestContext.create_vault(person, %{
          name: "shelf-lend-key",
          kind: "api_key",
          provider_hint: "example.com",
          fields: %{"KEY" => "k"},
          destination: %{"hosts" => ["api.example.com"]}
        })

      walk!(person, %{ref: @lend_dep, bindings: [%{need: "api_key", entry_id: entry.id}]})
      walk!(person, %{ref: @borrower, selections: [%{dep: @lend_dep, label: "default"}]})
      {:ok, [%{id: lender}]} = Sanctum.Consent.profiles(person, @lend_dep)

      # Whole, the lender is offered.
      assert {:ok, %{dependency_needs: [%{candidates: [%{profile_id: ^lender}]}]}} =
               Sanctum.Consent.Plan.plan(person, %{ref: @borrower})

      refused =
        "Cannot ask for this grant: A profile that lends a key here is damaged and cannot " <>
          "lend its key — revoke profile #{lender} and grant it again."

      :ok =
        ConsentFixtures.hand_edit_head!(person, lender,
          blob_digest: "sha256:" <> String.duplicate("0", 64)
        )

      assert_grant_refused(conn, refused)

      :ok =
        ConsentFixtures.hand_edit_head!(person, lender,
          resolved_policy: "not a blob",
          blob_digest: Prima.Digest.sha256("not a blob")
        )

      assert_grant_refused(conn, refused)

      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "a reagent whose dependency is stored damaged" do
    # Inspecting the reagent walks its dependencies and finds one stored
    # damaged: the card says so in the detail's place and offers no grant.
    # A grant over it is refused too (`Sanctum.Consent.PlanTest`).
    @damaged_dep "r:local.shelf-damaged-dep"
    @damaged_app "r:local.shelf-damaged-app"

    test "the card shows the damage and offers no grant", %{conn: conn, ctx: ctx} do
      ship_reagent!(ctx, "shelf-damaged-dep", %{
        "needs" => %{
          "api_key" => %{
            "type" => "api_key:example.com",
            "reason" => "to call the example API",
            "fields" => ["KEY"],
            "attach" => %{
              "in" => "header",
              "name" => "Authorization",
              "template" => "Bearer {value}"
            },
            "hosts" => ["api.example.com"]
          }
        },
        "caps" => %{"egress" => %{"domains" => ["api.example.com"]}}
      })

      ship_reagent!(ctx, "shelf-damaged-app", %{
        "dependencies" => %{"static" => [%{"ref" => @damaged_dep}]}
      })

      Arca.Repo.query!(
        "UPDATE entries SET manifest = '{not json' WHERE name = 'shelf-damaged-dep'"
      )

      Arca.Cache.delete_match(:_)

      {view, _html} = mount_athanor(conn, "/compendium")
      render_click(view, "toggle_expand", %{"ref" => @damaged_app})
      render(view)

      assert has_element?(
               view,
               ~s([data-test="detail-refused"]),
               Prima.Refusal.message({:corrupt, {:manifest, @damaged_dep}})
             )

      refute has_element?(view, "button[phx-click=open_consent]")
      assert {:ok, []} = Sanctum.Consent.profiles(ctx, @damaged_app)

      Cyfr.Test.Sandbox.end_views()
    end
  end

  # The borrower expanded: not ready, and the grant it offers to ask is
  # refused in `refused`, with no grant sheet.
  defp assert_grant_refused(conn, refused) do
    {view, _html} = mount_athanor(conn, "/compendium")
    render_click(view, "toggle_expand", %{"ref" => @borrower})
    assert render(view) =~ "Needs grant"

    view |> element("button[phx-click=open_consent]", "Grant access") |> render_click()

    assert render(view) =~ refused
    refute has_element?(view, ~s(#system-layer-dialog [data-test="grant-sheet"]))
  end

  defp ship_reagent!(ctx, name, manifest) do
    {:ok, _} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", name, "1.0.0",
        manifest:
          Map.merge(manifest, %{
            "name" => name,
            "version" => "1.0.0",
            "publisher" => "local"
          }),
        wasm: @valid_wasm,
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )
  end

  # The consent walk a person makes: plan, preview, commit.
  defp walk!(ctx, decisions) do
    {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: decisions.ref})
    {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

    {:ok, _committed} =
      Sanctum.Consent.Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })
  end

  test "a grant announced on the registry's topic leaves the expanded row as it reads",
       %{conn: conn, ctx: ctx} do
    {view, _html} = expanded_html(conn)
    assert has_element?(view, @reset, "Reset")

    actor = Sanctum.Context.actor(ctx)

    :ok =
      Cyfr.Bus.broadcast(
        actor,
        Cyfr.Bus.entries(actor),
        Cyfr.Bus.Entries.new(actor, :changed, ref: @ref, name: "shelf-tool")
      )

    # Heard and handled before the render below answers.
    _ = :sys.get_state(view.pid)
    assert has_element?(view, @reset, "Reset")

    Cyfr.Test.Sandbox.end_views()
  end

  describe "a setup plan the call is refused" do
    # A refused `setup_plan` call is said in its own sentence where the
    # plan, its badge and the grant would be, on the expand and on the
    # refresh after a grant alike: never as an entry with no plan, and
    # never as the plan read before the grant.

    @tag :capture_log
    test "on expand, the refusal is said in place of the plan, its badge and the grant",
         %{conn: conn, ctx: ctx} do
      seed_headless_profile!(ctx)
      {view, _html} = mount_athanor(conn, "/compendium")
      refuse_next_setup_plan!(view)
      render_click(view, "toggle_expand", %{"ref" => @ref})

      # The expand's other read answered: the row is open on its versions.
      assert has_element?(view, @reset, "Reset")
      assert_plan_refused(view)

      Cyfr.Test.Sandbox.end_views()
    end

    @tag :capture_log
    test "on the refresh after a grant, the refusal is said in place of the plan read before it",
         %{conn: conn, ctx: ctx} do
      seed_headless_profile!(ctx)
      {view, html} = expanded_html(conn)

      assert html =~ "Needs grant"
      refute has_element?(view, ~s([data-test="setup-plan-refused"]))

      view |> element("button[phx-click=open_consent]", "Grant access") |> render_click()
      refuse_next_setup_plan!(view)
      view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()

      Prima.Test.Wait.wait_until(
        fn -> :sys.get_state(view.pid).socket.assigns.grant_prompt == nil end,
        5_000,
        "the grant"
      )

      # The grant was made; the plan that said it was needed is gone.
      assert {:ok, %{revision: 1}} = Sanctum.Consent.head_consent(ctx, @profile)
      assert_plan_refused(view)

      Cyfr.Test.Sandbox.end_views()
    end
  end

  # What the person reads where the consent section's plan would be: the
  # refusal's sentence, and neither a badge, a grant nor the sentence for
  # an entry with no plan.
  defp assert_plan_refused(view) do
    assert has_element?(
             view,
             ~s([data-test="setup-plan-refused"]),
             "shelf-tool 1.0.0 could not be read: " <>
               "The store could not answer — retry shortly"
           )

    html = render(view)
    refute html =~ "Needs grant"
    refute html =~ ~r/>\s*Ready\s*</
    refute html =~ "No setup plan available for this entry."
    refute has_element?(view, "button[phx-click=open_consent]", "Grant access")
  end

  # The next `setup_plan` call `view` makes is refused as a store that
  # cannot answer refuses it: once the gate has admitted that call, and
  # before its handler reads the entry, the registry's table is
  # renamed in the test's sandbox. The view's reads before it, the
  # expand's inspect among them, answer as they would.
  defp refuse_next_setup_plan!(view) do
    pid = view.pid
    handler = "compendium-live-refused-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:cyfr, :sanctum, :decision, :admitted],
        fn _event, _measurements, meta, _config ->
          if self() == pid and meta[:tool] == "entry" and meta[:action] == "setup_plan" do
            :telemetry.detach(handler)
            # The view's process is not bound to a CYFR outside its calls.
            Arca.Instance.bind(Arca.Test.SuiteBoot.instance(), fn ->
              Arca.Repo.query!("ALTER TABLE entries RENAME TO entries_unavailable")
            end)
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # The shelf tool's owner profile with no head: a grant to make.
  defp seed_headless_profile!(ctx) do
    :ok =
      ConsentFixtures.seed_profile!(ctx, %{
        id: @profile,
        source_ref: @ref,
        kind: :owner,
        label: "default",
        status: :active
      })
  end

  # The shelf tool's owner profile with a head, as a commit leaves it.
  defp grant_head!(ctx) do
    :ok =
      ConsentFixtures.seed_head!(
        ctx,
        %{id: @profile, source_ref: @ref, kind: :owner, label: "default", status: :active},
        %{
          id: "cons_shelf_tool",
          revision: 1,
          scope: :versionless,
          shape_digest: "sha256:shape",
          commit_digest: "sha256:commit",
          resolved_policy: "{}",
          activation: %{@ref => "sha256:act"},
          vault_refs: []
        }
      )
  end

  test "an expanded entry shows its description and tags", %{conn: conn} do
    ctx = %{Sanctum.TestContext.local(:prism) | athanor_id: seated_athanor().id}

    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        @valid_wasm,
        %{
          name: "described-tool",
          version: "1.0.0",
          publisher: "local",
          description: "A distinctive description",
          tags: ["distinctive-tag"],
          manifest: Jason.encode!(%{})
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    {view, _html} = mount_athanor(conn, "/compendium")
    render_click(view, "toggle_expand", %{"ref" => "r:local.described-tool"})
    html = view |> element(~s(tr[class="bg-gray-900/60"])) |> render()

    assert html =~ "A distinctive description"
    assert html =~ "distinctive-tag"
  end

  describe "the expanded row" do
    test "links the reagent's run page", %{conn: conn} do
      {view, _html} = expanded_html(conn)

      assert has_element?(
               view,
               ~s(a[data-test="run-page"][href$="/compendium/r:local.shelf-tool:1.0.0"])
             )
    end

    test "lists each grant with Revoke, and a revoke leaves the reagent with none",
         %{conn: conn, ctx: ctx} do
      profile = ConsentFixtures.grant_tincture!(ctx, @ref)
      {view, _html} = expanded_html(conn)
      grant = ~s([id="grants-#{@ref}-#{profile}"])

      assert has_element?(view, grant, "Your grant")

      view |> element(grant <> " button", "Revoke") |> render_click()

      assert ask_card(view) == %{
               title: "Revoke this grant?",
               sentence: "The entry asks for your grant again before it next runs.",
               label: "Revoke grant"
             }

      assert {:ok, [%{id: ^profile}]} = Sanctum.Consent.profiles(ctx, @ref)
      answer_ask(view)

      refute has_element?(view, grant)
      assert {:ok, []} = Sanctum.Consent.profiles(ctx, @ref)
      assert has_element?(view, ~s([id="grants-#{@ref}"]), "No grants.")
    end

    # The expanded row drawn afresh, so its grants are read again.
    defp reexpanded(view) do
      render_click(view, "toggle_expand", %{"ref" => @ref})
      render_click(view, "toggle_expand", %{"ref" => @ref})
      view
    end

    defp set_profile!(ctx, id, changes) do
      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(p in Arca.Schemas.Profile,
            where: p.athanor_id == ^ctx.athanor_id and p.id == ^id
          ),
          set: changes
        )
    end

    test "a grant whose head is missing or damaged says so, and only one that reads is granted",
         %{conn: conn, ctx: ctx} do
      profile = ConsentFixtures.grant_tincture!(ctx, @ref)
      {view, _html} = expanded_html(conn)
      grant = ~s([id="grants-#{@ref}-#{profile}"])
      assert has_element?(view, grant, "Granted · revision 1")

      set_profile!(ctx, profile, head_consent_id: nil)
      reexpanded(view)
      assert has_element?(view, grant, "Not granted: no grant is recorded for it.")
      refute has_element?(view, grant, "Granted ·")

      set_profile!(ctx, profile, head_consent_id: "cons_shelf_tool")
      :ok = ConsentFixtures.hand_edit_head!(ctx, profile, scope: "sideways")
      reexpanded(view)
      assert has_element?(view, grant, "Damaged: it cannot be read.")
      refute has_element?(view, grant, "Granted ·")

      :ok = ConsentFixtures.hand_edit_head!(ctx, profile, scope: "versionless")
      reexpanded(view)
      assert has_element?(view, grant, "Granted · revision 1")
    end

    test "another athanor's grant of the reagent, the administrator's among them, is neither listed nor revocable",
         %{conn: conn, ctx: ctx} do
      own = ConsentFixtures.grant_tincture!(ctx, @ref)

      foreign =
        for {id, athanor_id} <- [
              {"prof_other_person", "ath_other_person_#{System.unique_integer([:positive])}"},
              {"prof_administrator", "ath_administrator_#{System.unique_integer([:positive])}"}
            ] do
          Arca.Test.Actor.athanor!(athanor_id)
          other = %{ctx | athanor_id: athanor_id}

          :ok =
            ConsentFixtures.seed_head!(
              other,
              %{id: id, kind: :owner, source_ref: @ref, label: "default", status: :active},
              %{
                id: "cons_" <> id,
                revision: 1,
                scope: :versionless,
                pinned_version: "",
                invoke_mode: :open_inert,
                shape_digest: "sha256:shape",
                commit_digest: "sha256:commit",
                resolved_policy: ConsentFixtures.empty_policy(@ref),
                activation: %{@ref => "sha256:act"}
              }
            )

          {other, id}
        end

      {view, _html} = expanded_html(conn)
      assert has_element?(view, ~s([id="grants-#{@ref}-#{own}"]), "Your grant")

      for {other, id} <- foreign do
        refute has_element?(view, ~s([id="grants-#{@ref}-#{id}"]))

        # Asked for anyway, by the page's event and by the operation as the
        # person: neither reaches another athanor's row.
        view
        |> with_target(~s([id="grants-#{@ref}"]))
        |> render_click("revoke", %{"profile" => id})

        person = :sys.get_state(view.pid).socket.assigns.context

        assert {:error, _not_theirs} =
                 Sanctum.Gate.call_external("profile", person, %{
                   "action" => "revoke",
                   "profile_id" => id
                 })

        assert {:ok, %{status: "active"}} =
                 Arca.ProfileStorage.get(Sanctum.Context.actor(other), id)
      end
    end

    @tag :capture_log
    test "a revoke the store refuses says so on the page, and the grant stays listed",
         %{conn: conn, ctx: ctx} do
      profile = ConsentFixtures.grant_tincture!(ctx, @ref)
      {view, _html} = expanded_html(conn)
      grant = ~s([id="grants-#{@ref}-#{profile}"])

      assert {:ok, [%{id: ^profile, status: :active}]} = Sanctum.Consent.profiles(ctx, @ref)

      # The profiles cannot be read when the revoke comes: the operation
      # refuses it before it writes, and the page says so, the grant still
      # listed as it was.
      :ok = unreadable!("profiles")
      view |> element(grant <> " button", "Revoke") |> render_click()
      answer_ask(view)

      assert has_element?(view, ~s([id="grants-#{@ref}"]), "The grant was not revoked:")
      assert has_element?(view, grant, "Granted · revision 1")
      Cyfr.Test.Sandbox.end_views()
    end
  end
end
