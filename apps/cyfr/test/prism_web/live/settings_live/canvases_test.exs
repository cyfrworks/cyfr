# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsLive.CanvasesTest do
  # The person's two canvas settings on Settings' Preferences page: every
  # pick and every pull goes through the gate as the person. These drive
  # the LiveView itself.
  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.AquaPage, only: [shipped!: 1, tincture: 4]

  setup do
    Cyfr.Test.AquaPage.tree!()
  end

  describe "the canvas settings" do
    setup %{conn: conn} do
      user = test_user()
      mine = Sanctum.Test.People.athanor!(user.user_id)
      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: mine.id}

      installed!(ctx, "local", "garden", %{"canvas" => %{}})
      installed!(ctx, "alice", "garden", %{"canvas" => %{}})
      installed!(ctx, "local", "notes-app", %{})

      {:ok, conn: log_in_user(conn, user), athanor: mine, ctx: ctx}
    end

    # Tincture `name` of `publisher` installed in the athanor at `version`,
    # with `block` beside its entry.
    defp installed!(ctx, publisher, name, block, version \\ "1.0.0") do
      Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", publisher, name, version,
        manifest: tincture(publisher, name, version, block),
        files: [{"index.html", "<!doctype html><title>#{name}</title>"}]
      )

      Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
    end

    # The athanor's registry rows of local tincture `name`, by version.
    defp versions_held(ctx, name) do
      {:ok, rows} =
        Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx),
          kind: "t",
          publisher: "local",
          name: name,
          limit: :none
        )

      rows |> Enum.map(& &1.version) |> Enum.sort()
    end

    # The person's layout as the gate answers it to them.
    defp layout_keys(ctx) do
      {:ok, %{document: document}} = PrismWeb.Ops.call_tool(ctx, "layout.get", %{})
      Map.take(document, ["daily", "workspace"])
    end

    # The daily thread's apps as the layout stands: `ref` placed as a
    # window on the desk, written through the gate as the person. Answers
    # the layout's postures as read back.
    defp placed!(ctx, ref) do
      {:ok, %{document: document, revision: revision}} =
        PrismWeb.Ops.call_tool(ctx, "layout.get", %{})

      window = %{
        "tincture" => ref,
        "placement" => "window",
        "order" => 0,
        "minimised" => false,
        "geometry" => %{"x" => 1000, "y" => 1000, "w" => 3000, "h" => 5000}
      }

      {:ok, _} =
        PrismWeb.Ops.call_tool(ctx, "layout.edit", %{
          "document" => Map.put(document, "postures", %{"desk" => %{"tinctures" => [window]}}),
          "revision" => revision
        })

      postures(ctx)
    end

    defp postures(ctx) do
      {:ok, %{document: document}} = PrismWeb.Ops.call_tool(ctx, "layout.get", %{})
      document["postures"]
    end

    defp name_canvas!(ctx, key, ref) do
      {:ok, %{document: document, revision: revision}} =
        PrismWeb.Ops.call_tool(ctx, "layout.get", %{})

      {:ok, _} =
        PrismWeb.Ops.call_tool(ctx, "layout.edit", %{
          "document" => Map.put(document, key, ref),
          "revision" => revision
        })

      :ok
    end

    defp canvas_choices(view, key) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#aqua-canvas-#{key}-ref option")
      |> Enum.map(fn option ->
        [value] = LazyHTML.attribute(option, "value")
        {value, String.trim(LazyHTML.text(option))}
      end)
    end

    test "each lists every installed canvas, one of another publisher with its publisher",
         %{conn: conn, athanor: athanor} do
      {view, _html} = mount_athanor(conn, "/settings/preferences", athanor)

      for key <- ["daily", "workspace"] do
        shown = canvas_choices(view, key)
        assert {"t:local.garden", "garden"} in shown, key
        assert {"t:alice.garden", "garden by alice"} in shown, key
        refute Enum.any?(shown, fn {ref, _} -> ref == "t:local.notes-app" end), key
      end

      # They stand in a part of the page of their own, after Dock, always open.
      assert has_element?(view, "#dock ~ #canvases #aqua-canvases")
      refute has_element?(view, "#canvases details")
    end

    test "a pick writes its own key through the gate as the person and leaves the other, and the daily thread's apps where they stand",
         %{conn: conn, athanor: athanor, ctx: ctx} do
      placed = placed!(ctx, "t:local.notes-app")
      assert %{"desk" => %{"tinctures" => [%{"tincture" => "t:local.notes-app"}]}} = placed
      %{"workspace" => workspace} = layout_keys(ctx)
      {view, _html} = mount_athanor(conn, "/settings/preferences", athanor)

      view
      |> element("#aqua-canvas-daily")
      |> render_change(%{"key" => "daily", "ref" => "t:alice.garden"})

      assert layout_keys(ctx) == %{"daily" => "t:alice.garden", "workspace" => workspace}
      assert postures(ctx) == placed

      assert has_element?(
               view,
               ~s(#aqua-canvas-daily-ref option[selected][value="t:alice.garden"])
             )

      view
      |> element("#aqua-canvas-workspace")
      |> render_change(%{"key" => "workspace", "ref" => "t:local.garden"})

      assert layout_keys(ctx) == %{"daily" => "t:alice.garden", "workspace" => "t:local.garden"}
      assert postures(ctx) == placed
    end

    for key <- ["daily", "workspace"] do
      test "a canvas #{key} names that is not installed reads so",
           %{conn: conn, athanor: athanor, ctx: ctx} do
        key = unquote(key)
        other = if key == "daily", do: "workspace", else: "daily"
        name_canvas!(ctx, key, "t:bob.gone")
        name_canvas!(ctx, other, "t:local.garden")

        {view, _html} = mount_athanor(conn, "/settings/preferences", athanor)

        assert has_element?(
                 view,
                 ~s(#aqua-canvas-#{key} [data-test="aqua-canvas-missing"]),
                 "gone by bob is not installed"
               )

        assert {"t:bob.gone", "gone by bob, not installed"} in canvas_choices(view, key)
        refute has_element?(view, ~s(#aqua-canvas-#{other} [data-test="aqua-canvas-missing"]))
      end
    end

    test "a canvas CYFR ships and the athanor lacks has Install, whose press pulls it, and the settings then offer it with the person's picks left as they were",
         %{conn: conn, athanor: athanor, ctx: ctx} do
      shipped!([{"kanban", "1.0.0", %{"canvas" => %{}}}, {"notes", "1.0.0", %{}}])
      picks = layout_keys(ctx)
      {view, _html} = mount_athanor(conn, "/settings/preferences", athanor)

      offer = "#aqua-canvas-offer-kanban"
      assert has_element?(view, offer, "kanban")
      assert has_element?(view, offer <> ~s( [data-test="aqua-canvas-offer-version"]), "1.0.0")
      assert has_element?(view, offer <> ~s( button[data-test="install"]), "Install")
      # A shipped tincture that is no canvas is offered nothing here, nor is
      # a canvas the athanor holds that CYFR does not ship.
      refute has_element?(view, "#aqua-canvas-offer-notes")
      refute has_element?(view, "#aqua-canvas-offer-garden")
      refute {"t:local.kanban", "kanban"} in canvas_choices(view, "daily")

      # While the pull runs the button says so, and no press is taken.
      html = view |> element(offer <> " button") |> render_click()

      assert html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(offer <> " button[disabled]")
             |> LazyHTML.text() =~ "Installing…"

      render_async(view, 10_000)

      assert versions_held(ctx, "kanban") == ["1.0.0"]
      refute has_element?(view, offer)

      # What the pull pulled is said below the offers, as its owner
      # answered it, once its row has gone.
      assert has_element?(
               view,
               ~s(#aqua-canvases [data-test="pull-receipt"]),
               "Pulled kanban 1.0.0. Threads on this canvas show it when you go back to them."
             )

      for key <- ["daily", "workspace"],
          do: assert({"t:local.kanban", "kanban"} in canvas_choices(view, key), key)

      # Install switches no canvas: picking it is the person's own act.
      assert layout_keys(ctx) == picks
    end

    test "a canvas installed older than CYFR ships has Update to the shipped version, said to be kept once the person changed it, and one of the athanor's own newer than it has none",
         %{conn: conn, athanor: athanor, ctx: ctx} do
      installed!(ctx, "local", "canvas", %{"canvas" => %{}}, "0.10.0")
      shipped!([{"canvas", "0.10.1", %{"canvas" => %{}}}])
      {view, _html} = mount_athanor(conn, "/settings/preferences", athanor)

      offer = "#aqua-canvas-offer-canvas"

      # One the person never changed follows the release by itself at the
      # next start, and is offered meanwhile as a plain Update.
      assert has_element?(view, offer <> ~s( button[data-test="update"]), "Update")
      refute has_element?(view, offer <> ~s( [data-test="aqua-canvas-offer-kept"]))

      # Aqua wrote the version they stand on: it is theirs, kept, and the
      # newer one is offered.
      {:ok, _} =
        Arca.CanvasVersions.publish(
          Sanctum.Context.actor(ctx),
          Prima.EntryRef.canvas_key("local", "canvas"),
          %{Arca.CanvasVersions.empty() | allocated: "0.10.0", working: "0.10.0"},
          0
        )

      {view, _html} = mount_athanor(conn, "/settings/preferences", athanor)

      assert has_element?(
               view,
               offer <> ~s( [data-test="aqua-canvas-offer-version"]),
               "0.10.0 → 0.10.1"
             )

      assert has_element?(
               view,
               offer <> ~s( [data-test="aqua-canvas-offer-kept"]),
               "Yours was changed, so it stays as it is until you update."
             )

      assert has_element?(view, offer <> ~s( button[data-test="update"]), "Update")

      view |> element(offer <> " button") |> render_click()
      render_async(view, 10_000)

      assert "0.10.1" in versions_held(ctx, "canvas")
      refute has_element?(view, offer)

      # A version of the athanor's own above the shipped one sorts as the
      # newest held: nothing offers to bring the shipped one over it.
      installed!(ctx, "local", "canvas", %{"canvas" => %{}}, "0.10.2")
      {view, _html} = mount_athanor(conn, "/settings/preferences", athanor)
      refute has_element?(view, offer)
    end

    test "a pull refused says why beside its row and leaves the choice as it was",
         %{conn: conn, athanor: athanor, ctx: ctx} do
      shipped!([{"kanban", "1.0.0", %{"canvas" => %{}}}])
      {view, _html} = mount_athanor(conn, "/settings/preferences", athanor)

      # Another filler holds the athanor, so the copy is refused at once.
      {:ok, _claim} =
        Arca.ProvisioningClaims.claim(
          Sanctum.Context.actor(ctx),
          "boot_elsewhere/own_held",
          "first_need",
          60_000,
          :none
        )

      offer = "#aqua-canvas-offer-kanban"
      view |> element(offer <> " button") |> render_click()
      render_async(view, 10_000)

      assert has_element?(
               view,
               offer <> ~s( [data-test="notice"][role="alert"]),
               "this athanor is being prepared right now"
             )

      assert has_element?(view, offer <> ~s{ button[data-test="install"]:not([disabled])})
      refute {"t:local.kanban", "kanban"} in canvas_choices(view, "daily")
      assert versions_held(ctx, "kanban") == []
    end

    test "a pushed pull of anything the settings do not offer pulls nothing",
         %{conn: conn, athanor: athanor, ctx: ctx} do
      shipped!([{"kanban", "1.0.0", %{"canvas" => %{}}}, {"notes", "1.0.0", %{}}])
      {view, _html} = mount_athanor(conn, "/settings/preferences", athanor)

      # A shipped tincture that is no canvas, a version CYFR does not ship,
      # a reagent's letter, an installed canvas of another publisher, one
      # of another person's and one of the athanor's own: none starts a
      # pull, so Install stays pressable.
      for ref <- [
            "t:local.notes",
            "t:local.notes:1.0.0",
            "t:local.kanban:0.9.0",
            "r:local.kanban",
            "t:alice.garden",
            "t:bob.gone",
            "t:local.garden",
            "t:local.kanban"
          ] do
        html =
          view |> with_target("#aqua-canvases") |> render_click("canvas_pull", %{"ref" => ref})

        refute html =~ "Installing…", ref
        assert has_element?(view, "#aqua-canvas-offer-kanban button:not([disabled])"), ref
      end

      render_async(view, 10_000)
      assert versions_held(ctx, "notes") == []
      assert versions_held(ctx, "kanban") == []
    end

    test "a press on a row whose canvas landed another way since the page read it reads the settings again: the row goes and the canvas is a choice",
         %{conn: conn, athanor: athanor, ctx: ctx} do
      shipped!([{"kanban", "1.0.0", %{"canvas" => %{}}}])
      {view, _html} = mount_athanor(conn, "/settings/preferences", athanor)
      offer = "#aqua-canvas-offer-kanban"
      assert has_element?(view, offer <> ~s( button[data-test="install"]))

      # Pulled as Aqua or the Compendium page pulls it, which the page
      # does not hear.
      {:ok, _pulled} =
        PrismWeb.Ops.call_tool(ctx, "entry.pull", %{"reference" => "t:local.kanban:1.0.0"})

      html = view |> element(offer <> " button") |> render_click()

      refute html =~ "Installing…"
      refute has_element?(view, offer)

      for key <- ["daily", "workspace"],
          do: assert({"t:local.kanban", "kanban"} in canvas_choices(view, key), key)

      assert versions_held(ctx, "kanban") == ["1.0.0"]
    end
  end
end
