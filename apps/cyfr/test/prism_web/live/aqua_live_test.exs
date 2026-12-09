# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# A store that cannot give the Aqua crew listing; every other read is the
# local adapter's.
defmodule PrismWeb.AquaLiveTest.UnreadableCrew do
  @moduledoc false
  use Arca.Storage.TestDouble

  @crew Compendium.AquaPath.crew_root()

  def list_typed(_actor, @crew), do: {:error, :eacces}
  def list_typed(actor, path), do: Arca.Adapters.Local.list_typed(actor, path)
end

defmodule PrismWeb.AquaLiveTest do
  # The Aqua page shows the tree of the person's own athanor, and every
  # write lands there through the `aqua` and `notes` tools. These drive the LiveView
  # itself: a test of the tool alone cannot catch a handler that reads
  # the wrong context or a card that offers a verb the tool refuses.
  use PrismWeb.ConnCase, async: false

  import ExUnit.CaptureLog, only: [with_log: 2]
  import Cyfr.Test.ChatFixture, only: [held: 1]
  import Cyfr.Test.ScriptedBackends, only: [drives!: 4, hello: 1, sent!: 1]

  alias Cyfr.Test.{ChatFixture, ScriptedBackends}

  # What Aqua's header says while Aqua runs on no one: the steps on this
  # page, without naming it.
  @runs_on_none "Aqua isn't set up yet — set up a program or add a key, make a crew " <>
                  "member and choose the one Aqua runs on"

  setup do
    test_path = Path.join(System.tmp_dir!(), "aqua_live_#{:rand.uniform(1_000_000)}")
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

  defp get_agent(ctx, name),
    do: Cyfr.Test.AquaTool.call(ctx, %{"action" => "get", "name" => name})

  # The crew members these tests make, as the person makes one on the Aqua
  # page: the seed ships none.
  @members %{
    "claude-code" => %{"title" => "Claude Code", "program" => "claude-code", "model" => "opus"},
    "openai-codex" => %{
      "title" => "OpenAI Codex",
      "program" => "openai-codex",
      "model" => "gpt-6.1-sol"
    },
    "opencode" => %{"title" => "OpenCode", "program" => "opencode"},
    "explorer" => %{
      "title" => "Explorer",
      "brain_ref" => "r:local.gemini",
      "model" => "gemini-pro-latest"
    }
  }

  defp member!(ctx, name) do
    args = Map.merge(%{"action" => "create", "name" => name}, Map.fetch!(@members, name))
    {:ok, %{"created" => ^name}} = Cyfr.Test.AquaTool.call(ctx, args)
    :ok
  end

  # The storage adapter for the rest of the test.
  defp storage!(adapter) do
    original = Application.get_env(:arca, :test_storage_adapter)
    Application.put_env(:arca, :test_storage_adapter, adapter)

    on_exit(fn ->
      if original,
        do: Application.put_env(:arca, :test_storage_adapter, original),
        else: Application.delete_env(:arca, :test_storage_adapter)
    end)
  end

  test "a person's page edits their own tree, and a write lands in it alone",
       %{conn: conn} do
    user = test_user()
    mine = Sanctum.Test.People.athanor!(user.user_id)
    theirs = Sanctum.Test.People.athanor!(test_user().user_id)
    conn = log_in_user(conn, user)

    mine_ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: mine.id}
    their_ctx = %{mine_ctx | athanor_id: theirs.id}

    {:ok, _} =
      Cyfr.Test.AquaTool.call(mine_ctx, %{
        "action" => "create",
        "name" => "tom",
        "title" => "Tom"
      })

    refute Arca.exists?(Sanctum.Context.actor(their_ctx), Compendium.AquaPath.agent_file("tom"))

    {view, html} = mount_athanor(conn, "/aqua", mine)
    assert html =~ "aqua-card-tom"

    view
    |> with_target("#aqua-agents")
    |> render_click("editor_update_field", %{
      "name" => "tom",
      "field" => "title",
      "value" => "My Tom"
    })

    assert {:ok, %{"title" => "My Tom"}} = get_agent(mine_ctx, "tom")
    refute Arca.exists?(Sanctum.Context.actor(their_ctx), Compendium.AquaPath.agent_file("tom"))
  end

  test "the person's browser setting stands beside the soul's capabilities, which leave the browser's actions to it",
       %{conn: conn} do
    user = test_user()
    mine = Sanctum.Test.People.athanor!(user.user_id)
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: mine.id}

    {view, _html} = mount_athanor(conn, "/aqua", mine)
    switch = ~s([data-test="aqua-browser-switch"])

    assert has_element?(view, switch <> ~s([aria-checked="true"]), "On")

    assert has_element?(
             view,
             ~s([data-test="aqua-browser-add"] a[href*="programs?add=browser&"]),
             "Add Aqua's browser"
           )

    # The second, for work kept apart, is offered beside it.
    assert has_element?(
             view,
             ~s([data-test="aqua-browser-add-apart"] a[href*="programs?add=browser-apart"]),
             "Add the second browser"
           )

    # The setting decides the browser's own actions, so no checkbox offers
    # them; turning it on is the person's switch alone, so none offers
    # that either, and turning it off stays a tool the soul is offered.
    refute has_element?(view, ~s([phx-value-key="browser.open"]))
    refute has_element?(view, ~s([phx-value-key="browser.read"]))
    refute has_element?(view, ~s([phx-value-key="browser.turn_on"]))
    assert has_element?(view, ~s([phx-value-key="browser.turn_off"]))

    # The group's header says what a turn would have: Aqua's browser is not
    # added, and where to add it.
    browser = "#aqua-group-family-browser"
    assert has_element?(view, browser <> " summary", "not added yet")

    assert has_element?(
             view,
             browser <> ~s( a[href*="programs?add=browser&"]),
             "Add it"
           )

    # Off, the group has none of its entries on; on again, all of them.
    view |> element(switch) |> render_click()
    assert {:ok, false} = Aqua.BrowserSetting.allowed?(ctx)
    assert has_element?(view, switch <> ~s([aria-checked="false"]), "Off")

    settled(
      fn -> Enum.all?(entries(view, browser), fn {_key, on} -> not on end) end,
      "none of the browser's entries on"
    )

    view |> element(switch) |> render_click()
    assert {:ok, true} = Aqua.BrowserSetting.allowed?(ctx)
    assert has_element?(view, switch <> ~s([aria-checked="true"]))
    settled(fn -> Enum.all?(entries(view, browser), &elem(&1, 1)) end, "all of them on")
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

    defp tincture(publisher, name, version, block) do
      %{
        "name" => name,
        "version" => version,
        "publisher" => publisher,
        "tincture" => Map.put(block, "entry", "index.html")
      }
    end

    # A seed of the test's own, the suite's copied, shipping each local
    # tincture `units` names, `{name, version, block}`.
    defp shipped!(units) do
      Cyfr.Test.SeedBundle.isolate_from!(Application.fetch_env!(:arca, :seed_path))

      for {name, version, block} <- units do
        Arca.Test.UnitFixtures.seed_entry!("t", "local", name, version,
          manifest: tincture("local", name, version, block),
          files: [{"index.html", "<!doctype html><title>#{name}</title>"}]
        )
      end

      :ok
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
      {:ok, %{document: document}} = PrismWeb.Ops.call_tool(ctx, "layout/get", %{})
      Map.take(document, ["daily", "workspace"])
    end

    # The daily thread's apps as the layout stands: `ref` placed as a
    # window on the desk, written through the gate as the person. Answers
    # the layout's postures as read back.
    defp placed!(ctx, ref) do
      {:ok, %{document: document, revision: revision}} =
        PrismWeb.Ops.call_tool(ctx, "layout/get", %{})

      window = %{
        "tincture" => ref,
        "placement" => "window",
        "order" => 0,
        "minimised" => false,
        "geometry" => %{"x" => 1000, "y" => 1000, "w" => 3000, "h" => 5000}
      }

      {:ok, _} =
        PrismWeb.Ops.call_tool(ctx, "layout/edit", %{
          "document" => Map.put(document, "postures", %{"desk" => %{"tinctures" => [window]}}),
          "revision" => revision
        })

      postures(ctx)
    end

    defp postures(ctx) do
      {:ok, %{document: document}} = PrismWeb.Ops.call_tool(ctx, "layout/get", %{})
      document["postures"]
    end

    defp name_canvas!(ctx, key, ref) do
      {:ok, %{document: document, revision: revision}} =
        PrismWeb.Ops.call_tool(ctx, "layout/get", %{})

      {:ok, _} =
        PrismWeb.Ops.call_tool(ctx, "layout/edit", %{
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
      {view, _html} = mount_athanor(conn, "/aqua", athanor)

      for key <- ["daily", "workspace"] do
        shown = canvas_choices(view, key)
        assert {"t:local.garden", "garden"} in shown, key
        assert {"t:alice.garden", "garden by alice"} in shown, key
        refute Enum.any?(shown, fn {ref, _} -> ref == "t:local.notes-app" end), key
      end

      refute has_element?(view, ~s(#aqua-canvases[open]))
      # The canvas settings are no tools: they stand after what Aqua may use.
      assert has_element?(view, "#aqua-canvases")
      refute has_element?(view, "#aqua-may-use #aqua-canvases")
    end

    test "a pick writes its own key through the gate as the person and leaves the other, and the daily thread's apps where they stand",
         %{conn: conn, athanor: athanor, ctx: ctx} do
      placed = placed!(ctx, "t:local.notes-app")
      assert %{"desk" => %{"tinctures" => [%{"tincture" => "t:local.notes-app"}]}} = placed
      %{"workspace" => workspace} = layout_keys(ctx)
      {view, _html} = mount_athanor(conn, "/aqua", athanor)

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

        {view, _html} = mount_athanor(conn, "/aqua", athanor)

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
      {view, _html} = mount_athanor(conn, "/aqua", athanor)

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

      for key <- ["daily", "workspace"],
          do: assert({"t:local.kanban", "kanban"} in canvas_choices(view, key), key)

      # Install switches no canvas: picking it is the person's own act.
      assert layout_keys(ctx) == picks
    end

    test "a canvas installed older than CYFR ships has Update to the shipped version, and one of the athanor's own newer than it has none",
         %{conn: conn, athanor: athanor, ctx: ctx} do
      installed!(ctx, "local", "canvas", %{"canvas" => %{}}, "0.9.6")
      shipped!([{"canvas", "0.10.0", %{"canvas" => %{}}}])
      {view, _html} = mount_athanor(conn, "/aqua", athanor)

      offer = "#aqua-canvas-offer-canvas"

      assert has_element?(
               view,
               offer <> ~s( [data-test="aqua-canvas-offer-version"]),
               "0.9.6 → 0.10.0"
             )

      assert has_element?(view, offer <> ~s( button[data-test="update"]), "Update")

      view |> element(offer <> " button") |> render_click()
      render_async(view, 10_000)

      assert "0.10.0" in versions_held(ctx, "canvas")
      refute has_element?(view, offer)

      # A version of the athanor's own above the shipped one sorts as the
      # newest held: nothing offers to bring the shipped one over it.
      installed!(ctx, "local", "canvas", %{"canvas" => %{}}, "0.10.1")
      {view, _html} = mount_athanor(conn, "/aqua", athanor)
      refute has_element?(view, offer)
    end

    test "a pull refused says why beside its row and leaves the choice as it was",
         %{conn: conn, athanor: athanor, ctx: ctx} do
      shipped!([{"kanban", "1.0.0", %{"canvas" => %{}}}])
      {view, _html} = mount_athanor(conn, "/aqua", athanor)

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
      {view, _html} = mount_athanor(conn, "/aqua", athanor)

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
        html = view |> with_target("#aqua-agents") |> render_click("canvas_pull", %{"ref" => ref})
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
      {view, _html} = mount_athanor(conn, "/aqua", athanor)
      offer = "#aqua-canvas-offer-kanban"
      assert has_element?(view, offer <> ~s( button[data-test="install"]))

      # Pulled as Aqua or the Compendium page pulls it, which the page
      # does not hear.
      {:ok, _pulled} =
        PrismWeb.Ops.call_tool(ctx, "entry/pull", %{"reference" => "t:local.kanban:1.0.0"})

      html = view |> element(offer <> " button") |> render_click()

      refute html =~ "Installing…"
      refute has_element?(view, offer)

      for key <- ["daily", "workspace"],
          do: assert({"t:local.kanban", "kanban"} in canvas_choices(view, key), key)

      assert versions_held(ctx, "kanban") == ["1.0.0"]
    end

    test "?canvases=1 opens the page at the settings", %{conn: conn, athanor: athanor} do
      {view, _html} = mount_athanor(conn, "/aqua?canvases=1", athanor)

      assert has_element?(view, ~s(#aqua-canvases[open]))
      assert has_element?(view, ~s(#aqua-canvases[phx-mounted*="aqua-canvas-daily-ref"]))
    end
  end

  # Seat the soul on a crew member of its own that names `ref`, and put it
  # back afterwards: Aqua runs on the brain of the member it names, and the
  # agent files live in the suite's shared tree, so a write left behind is
  # the next test's starting state.
  defp soul_names_brain!(ctx, ref) do
    {:ok, soul} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "get", "name" => "aqua"})
    was = soul["member"]

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "create",
        "name" => "brain",
        "title" => "Brain",
        "brain_ref" => ref
      })

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => "brain"})

    on_exit(fn ->
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => was})
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "delete", "name" => "brain"})
    end)

    :ok
  end

  # The chat fixture, which speaks the model reagents' interface,
  # published as `name` at 0.1.0 with `needs`: a brain when `name` is one
  # of Aqua's fixed list (`Aqua.Models.brains/0`), `openai` or
  # `openrouter`, and none under any other.
  defp publish_brain!(ctx, name, needs) do
    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        Cyfr.Test.Guests.wasm(:chat_fixture),
        %{
          name: name,
          version: "0.1.0",
          description: "A model reagent",
          manifest:
            Jason.encode!(%{
              "needs" => needs,
              "caps" => %{
                "egress" => %{
                  "domains" => Enum.flat_map(Map.values(needs), &(&1["hosts"] || []))
                }
              }
            })
        },
        unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
      )

    :ok
  end

  # The catalogue this athanor's pages read, as a load left it, forgotten
  # when the test ends.
  # The brain `openai` granted at 1.0.0, whose 2.0.0 declares a tool
  # that grant does not hold: a brain the setup offers and a source the
  # consent status lists.
  defp overlapping_brain!(ctx) do
    name = "openai"
    ref = "r:local." <> name

    publish = fn version, tools ->
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:chat_fixture),
          %{
            name: name,
            version: version,
            description: "A local model",
            manifest: Jason.encode!(%{"caps" => %{"tools" => tools}})
          },
          unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
        )
    end

    publish.("1.0.0", [])
    grant!(ctx, ref, %{bindings: []})
    publish.("2.0.0", ["notes.keep"])
    remember_catalogue!(%{}, %{})
    name
  end

  defp overlap_row(name), do: ~s([id="aqua-consent-drift-r:local.#{name}"])

  defp remember_catalogue!(models, refs) do
    athanor = seated_athanor()

    :ok =
      PrismWeb.ModelCatalog.remember(Cyfr.Test.Instances.a(), athanor.id, %{
        "models" => models,
        "refs" => refs
      })

    on_exit(fn -> PrismWeb.ModelCatalog.forget(Cyfr.Test.Instances.a(), athanor.id) end)
  end

  # What the page's picker offers, and the reference each provider names.
  defp picker(view) do
    assigns = :sys.get_state(view.pid).socket.assigns
    {assigns.models_by_provider, assigns.brain_refs}
  end

  # The reference of every `models` call traced, in the order made.
  defp models_asked(asked \\ []) do
    receive do
      {:trace, _pid, :call, {Aqua.Models, :ask_models, [_ctx, ref]}} ->
        models_asked([ref | asked])
    after
      0 -> Enum.reverse(asked)
    end
  end

  # What a program with no sign-in answers its listing with.
  @signed_out "Claude Code is not signed in: sign it in on its terminal."

  # The page's panel of programs and keys rendered alone
  # (`PrismWeb.AquaLive.programs_panel/1`), with what the page holds for it.
  defp panel_html(assigns) do
    render_component(
      &PrismWeb.AquaLive.programs_panel/1,
      Map.merge(
        %{
          programs: [],
          providers: {:ok, []},
          known: %{},
          listings: %{},
          said: %{},
          checking_all: false,
          athanor: "home",
          asking: %{},
          model_errors: %{},
          model_refused: %{},
          models_loaded: true,
          models_by_provider: %{}
        },
        assigns
      )
    )
  end

  # The words of each element `selector` finds, its spaces and lines run
  # into one space, as a person reads them.
  defp words(view, selector),
    do: Enum.map(texts(view, selector), &String.replace(&1, ~r/\s+/, " "))

  # The window's own sign-in, which a row's Sign in starts in the row's
  # folder, refused by its driver, so its holder is gone before the test
  # goes on: the person turns to the program's own terminal.
  defp sign_in_refused!(view, fake, %{id: server} = row) do
    kept = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), server)
    assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}, 5_000
    hello!(fake, row)
    id = sign_in_line!(server)
    say(fake, row, %{"t" => "refused", "id" => id, "reason" => "Not now."})

    settled(
      fn -> has_element?(view, ~s(#set-up-window [data-test="set-up-said"]), "Not now.") end,
      "the window's sign-in refused"
    )
  end

  # The driver's hello, once a running session of `row` reads its first
  # line.
  defp hello!(fake, %{id: server} = row) do
    assert_receive {:session, "recv", %{"after" => 0, "session" => session}, %{server: ^server}},
                   5_000

    if match?(%{^session => %{running: true}}, ScriptedBackends.sessions(fake, server)),
      do:
        say(fake, row, %{
          "t" => "hello",
          "v" => Opus.Brain.Wire.version(),
          "driver" => Arca.McpServerStorage.driver(row),
          "boot" => "b#{System.unique_integer([:positive])}"
        }),
      else: hello!(fake, row)
  end

  defp sign_in_line!(server) do
    assert_receive {:session, "send", %{"lines" => [line]}, %{server: ^server}}, 5_000

    case Jason.decode!(line) do
      %{"t" => "sign_in", "id" => id} -> id
      _another -> sign_in_line!(server)
    end
  end

  # The id of each row `selector` finds, in its order.
  defp row_ids(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.flat_map(&LazyHTML.attribute(&1, "id"))
  end

  # The Set up window's own terminal, pressed once the window offers it:
  # the window's sign-in that the row's press started is asked first.
  defp own_terminal!(view) do
    button = ~s{#set-up-window [data-test="set-up-terminal"]:not([disabled])}
    settled(fn -> has_element?(view, button) end, "the window's own terminal")
    view |> element(button) |> render_click()
  end

  # The programs and keys read again, as the page reads them after a
  # write of its own.
  defp reread_setup(view), do: send(view.pid, {:refresh, :setup})

  defp soul_names_missing_brain!(ctx),
    do: soul_names_brain!(ctx, "r:local.openrouter")

  # The page talks to its sections with `send_update`; a test that is about
  # a section's own state says so the same way.
  defp send_update_agents(view, assigns) do
    :sys.replace_state(view.pid, & &1)

    Phoenix.LiveView.send_update(
      view.pid,
      PrismWeb.AquaLive.AgentsComponent,
      Keyword.put(Enum.to_list(assigns), :id, "aqua-agents")
    )

    render(view)
  end

  test "the Aqua page offers an administrator this CYFR's setup next until Settings has " <>
         "opened it, and offers it to nobody else",
       %{conn: conn} do
    admin = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(admin.user_id)
    next = ~s([data-test="admin-next"] a[href$="/settings?setup=1"])

    {view, _html} = mount_athanor(log_in_user(conn, admin), "/aqua")
    assert has_element?(view, next, "Next: set up this CYFR for the people you let in")

    # Settings opens the administrator's setup and writes that it was seen.
    {settings, _html} = mount_athanor(log_in_user(build_conn(), admin), "/settings?setup=1")
    assert has_element?(settings, ~s([data-test="setup"]))

    {view, _html} = mount_athanor(log_in_user(build_conn(), admin), "/aqua")
    refute has_element?(view, ~s([data-test="admin-next"]))

    person = test_user()
    {view, _html} = mount_athanor(log_in_user(build_conn(), person), "/aqua")
    refute has_element?(view, ~s([data-test="admin-next"]))
    Cyfr.Test.Sandbox.end_views()
  end

  describe "the athanor's page" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
      {:ok, conn: conn, ctx: ctx, athanor: athanor}
    end

    # Aqua on a member whose program is not installed: Aqua's card says so
    # in the sentence Aqua's turn is refused with, naming the member, and
    # both it and the member's row offer the program's Set up.
    test "Aqua's card says its chosen member's program is missing", %{conn: conn, ctx: ctx} do
      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      :ok = member!(ctx, "claude-code")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "member" => "claude-code"
        })

      {:ok, roster} = Aqua.AgentConfig.roster(ctx)
      assert Aqua.Models.model_status(ctx, roster)["aqua"] == {:program_missing, "claude-code"}
      {view, _html} = mount_athanor(conn, "/aqua")
      sentence = Prima.Refusal.message({:crew_unready, "Claude Code", :program_missing})

      assert has_element?(view, ~s(#aqua-card-aqua [data-test="program-refused"]), sentence)
      assert has_element?(view, ~s(#aqua-card-aqua [data-test="set-up"]), "Set up Claude Code")

      assert texts(view, ~s(#aqua-card-claude-code [data-test="program-refused"])) == [sentence]
      set_up = ~s(#aqua-card-claude-code [data-test="set-up"])
      assert has_element?(view, set_up, "Set up Claude Code")

      view |> element(set_up) |> render_click()
      assert has_element?(view, ~s(#set-up-window [data-test="set-up"]), "Set up Claude Code")
      Cyfr.Test.Sandbox.end_views()
    end

    # A new athanor's Aqua runs on no one; the card names who it runs on and,
    # while that member does not stand, says why in the sentence Aqua's
    # turn is refused with (`Prima.Refusal`).
    test "Aqua's card names the member it runs on and says why it cannot run, as its turn does",
         %{conn: conn, ctx: ctx} do
      said = fn view ->
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#aqua-card-aqua [data-test="aqua-runs-on-refused"]))
        |> LazyHTML.text()
        |> String.trim()
      end

      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")
      runs_on = ~s(#aqua-header [data-test="aqua-runs-on"])
      runs_here = ~s(#aqua-card-explorer [data-test="aqua-runs-here"])
      refute has_element?(view, runs_on)
      assert has_element?(view, ~s(#aqua-card-explorer [data-test="run-aqua-on"]), "Explorer")
      assert said.(view) == @runs_on_none

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      for {edit, reason, shown} <- [
            {%{"member" => "ghost"}, {:aqua_runs_on, :missing, "ghost"},
             "Runs on ghost · no program or key yet"},
            {%{"member" => "explorer"}, nil, "Runs on Explorer · gemini · gemini-pro-latest"}
          ] do
        {:ok, _} =
          Cyfr.Test.AquaTool.call(ctx, Map.merge(%{"action" => "update", "name" => "aqua"}, edit))

        send_update_agents(view, load: true)

        if reason,
          do: assert(said.(view) == Prima.Refusal.message(reason)),
          else: refute(has_element?(view, ~s(#aqua-card-aqua [data-test="aqua-runs-on-refused"])))

        # Runs on names the member the file holds, one the crew lacks too.
        assert words(view, runs_on) == [shown]
        assert has_element?(view, runs_here) == (reason == nil)
      end

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "explorer",
          "disabled" => true
        })

      send_update_agents(view, load: true)
      assert said.(view) == Prima.Refusal.message({:aqua_runs_on, :disabled, "explorer"})
      Cyfr.Test.Sandbox.end_views()
    end

    # Sign in is the person's press, offered while the program is known
    # signed out, as its driver's account answer alone says: it opens the
    # program's Set up, whose own terminal starts the program in its row's
    # folder, at a size the frame corrects when it attaches, shown in the
    # window. No ask starts while it runs; when it ends the program is
    # asked again, and an answer that it is signed in readies the member.
    test "Sign in opens Set up, whose own terminal runs here, and asks again when the terminal ends",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "claude-code")
      row = brain_row!(ctx, "claude-code")
      home = row.id
      kept = Prima.Instance.Wire.encode_home(ctx.instance, home)
      fake = backends!()
      card = "#aqua-card-claude-code"
      state = card <> ~s( [data-test="member-state"])
      sign_in = card <> ~s( [data-test="sign-in"])
      failed = card <> ~s( [data-test="listing-failed"])
      window = "#set-up-window"

      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "claude-code")

      lists!(
        fake,
        row,
        fn -> has_element?(view, failed, @signed_out) end,
        {:signed_out, @signed_out}
      )

      assert has_element?(view, state, "Needs sign-in")
      view |> element(card <> "-done") |> render_click()
      refute has_element?(view, card <> "-model")
      refute_received {:session, "open", %{"mode" => "terminal"}, _fields}

      view |> element(sign_in) |> render_click()
      assert has_element?(view, window <> ~s( [data-test="set-up"]), "Set up Claude Code")
      sign_in_refused!(view, fake, row)
      own_terminal!(view)

      assert_receive {:session, "open",
                      %{
                        "mode" => "terminal",
                        "home_id" => ^kept,
                        "argv" => [],
                        "rows" => 24,
                        "cols" => 80
                      }, _fields},
                     5_000

      # The terminal stands in the window, and an editor opened meanwhile
      # waits for it: nothing is asked beside it.
      session = sign_in_terminal!(view)
      edit!(view, "claude-code")
      assert has_element?(view, card, "Asking Claude Code…")
      refute_received {:session, "open", %{"mode" => "run"}, _fields}

      assert view
             |> element("#terminal-#{session}-screen")
             |> render_hook("terminal_ready", %{"session" => session, "rows" => 30, "cols" => 100})

      assert has_element?(view, state, "Needs sign-in")
      ScriptedBackends.end_sessions(fake, home)
      lists!(fake, row, fn -> has_element?(view, state, "Ready") end)

      assert has_element?(view, window <> ~s( [data-test="terminal-ended"]))
      refute has_element?(view, sign_in)
      assert has_element?(view, card <> ~s(-model option[value="haiku"]))

      view |> element(window <> ~s( [data-test="terminal-dismiss"])) |> render_click()
      refute has_element?(view, window <> ~s( [data-test="terminal"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # A load asks each program whose row stands, and the member's row and
    # the program's row say what that ask was answered and nothing else,
    # whatever the account cache holds: Not checked, with Try again, when
    # it was refused; Checking… while it runs; signed out or signed in as
    # the program said.
    test "a load asks each installed program and says signed in or out as it answered",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      card = "#aqua-card-claude-code"
      state = card <> ~s( [data-test="member-state"])
      brain = "#aqua-program-claude-code"
      kept = Prima.Instance.Wire.encode_home(ctx.instance, row.id)
      key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), row.id, row.epoch, :account)
      :ok = Arca.Cache.put(key, :signed_in, 600_000)

      ScriptedBackends.refuse_once(fake, "open", "capacity")
      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, state, "Not checked") end, "not checked")
      assert has_element?(view, brain <> ~s([data-state="not_checked"]), "Not checked")
      refute has_element?(view, state, "Ready")
      refute has_element?(view, brain <> ~s([data-state="signed_in"]))

      view |> element(card <> ~s( [data-test="check-again"])) |> render_click()
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}, 5_000
      assert has_element?(view, state, "Checking…")
      assert has_element?(view, brain <> ~s([data-state="checking"]), "Checking…")
      refute has_element?(view, brain <> ~s([data-state="signed_in"]))

      lists!(
        fake,
        row,
        fn -> has_element?(view, state, "Needs sign-in") end,
        {:signed_out, @signed_out}
      )

      assert has_element?(view, brain <> ~s([data-state="signed_out"]), "Needs sign-in")
      Cyfr.Test.Sandbox.end_views()

      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, state, "Ready") end)
      assert has_element?(view, brain <> ~s([data-state="signed_in"]), "Ready")
      Cyfr.Test.Sandbox.end_views()
    end

    # OpenCode answers on its own free models with nothing signed in, and
    # its driver's listing names no account: the member's row and the
    # program's row say it needs no sign-in, never that it is signed in.
    # Its row's one button is its check, which the window runs as it
    # opens; answered, the row offers nothing more.
    test "OpenCode's member and program rows say it needs no sign-in once it answered, and " <>
           "its row offers its check, never a Sign in",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      :ok = member!(ctx, "opencode")
      state = ~s(#aqua-card-opencode [data-test="member-state"])
      brain = "#aqua-program-opencode"

      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, state, "No sign-in needed") end)
      assert has_element?(view, brain <> ~s([data-state="installed"]), "No sign-in needed")
      refute has_element?(view, brain, "Ready")
      refute has_element?(view, brain <> ~s( [data-test="sign-in"]))

      view |> element(brain <> ~s( [data-test="check"]), "Check") |> render_click()

      drives!(
        fake,
        row,
        fn -> has_element?(view, ~s(#set-up-check[data-done="true"])) and idle?(view) end,
        %{
          "check" => &%{"t" => "ready", "id" => &1["id"]},
          "models" => &listed(&1["id"], listing(), row)
        }
      )

      refute has_element?(view, brain <> " button")
      Cyfr.Test.Sandbox.end_views()
    end

    # A person's press goes ahead of every load ask not yet started: with
    # a load ask out, the terminal Set up asked for waits for it alone and
    # opens before the asks that remain, which start only once the
    # terminal ends, the program it ran first.
    test "a Sign in's terminal goes ahead of the load's asks, and no ask runs beside it",
         %{conn: conn, ctx: ctx} do
      fake = backends!()

      [claude, codex, agy, opencode] =
        Enum.map(~w(claude-code openai-codex antigravity opencode), &brain_row!(ctx, &1))

      kept = fn row -> Prima.Instance.Wire.encode_home(ctx.instance, row.id) end
      claude_kept = kept.(claude)
      codex_kept = kept.(codex)
      sign_in = ~s(#aqua-program-claude-code [data-test="sign-in"])

      hello = fn row ->
        say(fake, row, %{
          "t" => "hello",
          "v" => Opus.Brain.Wire.version(),
          "driver" => Arca.McpServerStorage.driver(row),
          "boot" => "b#{System.unique_integer([:positive])}"
        })
      end

      {view, _html} = mount_athanor(conn, "/aqua")

      # Claude Code answers signed out, and the load's next ask goes out.
      lists!(fake, claude, fn -> has_element?(view, sign_in) end, {:signed_out, @signed_out})

      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^codex_kept}, _fields},
                     5_000

      view |> element(sign_in) |> render_click()
      sign_in_refused!(view, fake, claude)
      own_terminal!(view)
      refute_receive {:session, "open", _open, _fields}, 300

      hello.(codex)
      refuse_models!(fake, codex)

      assert_receive {:session, "open", %{"mode" => "terminal", "home_id" => ^claude_kept},
                      _fields},
                     5_000

      refute_receive {:session, "open", %{"mode" => "run"}, _fields}, 300
      flush_sessions()
      ScriptedBackends.end_sessions(fake, claude.id)

      # One ask runs at a time, so the first open is the one running.
      for {row, name} <- [{claude, "claude-code"}, {agy, "antigravity"}, {opencode, "opencode"}] do
        assert_receive {:session, "open", %{"mode" => "run", "home_id" => home}, _fields}, 5_000
        assert home == kept.(row)
        refused_listing!(fake, row)
        state = ~s(#aqua-program-#{name}[data-state="not_checked"])
        settled(fn -> has_element?(view, state) end, name <> " answered")
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # The frame's Close ends the program, and that is the terminal's end
    # too: the program is asked again.
    test "closing the terminal Set up showed asks the program again", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      brain = "#aqua-program-claude-code"
      frame = ~s(#set-up-window [data-test="terminal"])

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
      view |> element(brain <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_refused!(view, fake, row)
      own_terminal!(view)
      settled(fn -> has_element?(view, frame) end, "the window's terminal")

      view |> element(frame <> ~s( [data-test="terminal-close"])) |> render_click()
      lists!(fake, row, fn -> has_element?(view, brain <> ~s([data-state="signed_in"])) end)

      assert has_element?(
               view,
               frame <> ~s( [data-test="terminal-ended"]),
               "The program was closed."
             )

      Cyfr.Test.Sandbox.end_views()
    end

    # The page's one task out starts a program's holder and can outlive the
    # page, so it holds a ticket of the CYFR's opening, taken while the
    # page waits; a closing CYFR refuses it with nothing run.
    test "while the CYFR closes, Set up's own terminal opens none, records no call and says the CYFR rests",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      brain = "#aqua-program-claude-code"
      instance = ctx.instance

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
      view |> element(brain <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_refused!(view, fake, row)
      flush_load()

      on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
      assert {:ok, out} = Cyfr.Instances.Gate.begin_close(instance)
      own_terminal!(view)

      settled(
        fn ->
          has_element?(
            view,
            ~s(#set-up-window [data-test="set-up-opening"]),
            "This CYFR is resting. Try again in a moment."
          )
        end,
        "the refusal"
      )

      refute_receive {:session, "open", _open, _fields}, 200
      refute_received {:control, "sync", _message, _fields}
      assert Cyfr.Instances.Gate.tickets(instance) == out

      {:ok, decisions} = Arca.DecisionLog.list(Sanctum.Context.actor(ctx), tool: "mcp_servers")
      refute Enum.any?(decisions, &(&1.action == "open"))

      Cyfr.Test.Sandbox.end_views()
    end

    test "a terminal the service has not opened holds the page task's tickets and its terminal's, " <>
           "which a close counts",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      brain = "#aqua-program-claude-code"
      frame = ~s(#set-up-window [data-test="terminal"])
      instance = ctx.instance

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
      view |> element(brain <> ~s( [data-test="sign-in"])) |> render_click()
      sign_in_refused!(view, fake, row)
      base = Cyfr.Instances.Gate.tickets(instance)

      ScriptedBackends.hold(fake, "open")
      own_terminal!(view)
      assert_receive {:held, "open", service}, 5_000
      # The task's ticket (`Cyfr.HeldTask`), its call's (`PrismWeb.Ops.run_to_end/2`)
      # and the terminal's.
      assert Cyfr.Instances.Gate.tickets(instance) == base + 3

      on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
      assert Cyfr.Instances.Gate.begin_close(instance) == {:ok, base + 3}
      :ok = Cyfr.Instances.Gate.reopen(instance)

      send(service, :go)
      settled(fn -> has_element?(view, frame) end, "the window's terminal")
      Cyfr.Test.Sandbox.end_views()
    end

    # Set up's own terminal shows the person's running terminal of the row
    # when one runs, whichever open started it, so the kept folder never
    # runs a second of the program from here; once that terminal has
    # ended, it opens one of its own.
    test "Set up's own terminal shows the program's running terminal, and opens one only when none runs",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "claude-code")
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      home = row.id
      sign_in = ~s(#aqua-program-claude-code [data-test="sign-in"])
      window = "#set-up-window"
      signed_out = {:signed_out, @signed_out}
      ended = window <> ~s( [data-test="terminal-ended"])
      ended? = fn view -> has_element?(view, ended) end

      # The row's Sign in opens the window on its sign-in; its own terminal
      # comes, and nothing is asked beside it.
      own = fn view ->
        view |> element(sign_in) |> render_click()
        sign_in_refused!(view, fake, row)
        own_terminal!(view)
        session = sign_in_terminal!(view)
        refute_received {:session, "open", %{"mode" => "run"}, _fields}
        session
      end

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, signed_out}])
      first = own.(view)

      # A terminal opens under its lifetime's key, which its id is a handle of.
      key_of = fn id ->
        [{pid, _person}] = Registry.lookup(Opus.Programs.Registry, {:terminal, id})
        :sys.get_state(pid).lifetime.key
      end

      assert opened(home) == [key_of.(first)]
      Cyfr.Test.Sandbox.end_views()

      # The same on a page opened again shows the same terminal and opens none.
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, signed_out}])
      assert own.(view) == first
      assert opened(home) == []

      ScriptedBackends.end_sessions(fake, home)

      # Both read from one render: the end and the ask it starts land in
      # one, and two reads could pair the Sign in from before the end with
      # the end itself, leaving that ask unanswered.
      lists!(
        fake,
        row,
        fn ->
          page = view |> render() |> LazyHTML.from_fragment()
          Enum.all?([sign_in, ended], &(page |> LazyHTML.query(&1) |> Enum.any?()))
        end,
        signed_out
      )

      Prima.Test.Wait.wait_until(
        fn -> Registry.lookup(Opus.Programs.Registry, {:terminal, first}) == [] end,
        5_000,
        "the first terminal to end"
      )

      # Back to the steps, its own terminal again opens one of its own.
      view |> element(window <> ~s( button[phx-click="steps"])) |> render_click()
      own_terminal!(view)
      settled(fn -> not ended?.(view) end, "a terminal of its own")
      second = sign_in_terminal!(view)
      refute second == first
      assert key_of.(second) in opened(home)
      Cyfr.Test.Sandbox.end_views()
    end

    # A crew member whose brain needs nothing of the person, never granted,
    # waits on the person's grant alone: its card says so, never Model
    # connected, and its Connect opens the setup.
    test "a crew member whose brain needs only the grant says so on its card, with Connect",
         %{conn: conn, ctx: ctx} do
      publish_brain!(ctx, "openai", %{})

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "opener",
          "title" => "Opener",
          "brain_ref" => "r:local.openai"
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      card = "#aqua-card-opener"
      assert has_element?(view, card, "Not connected — it needs only your grant")
      refute has_element?(view, card, "Model connected")
      assert has_element?(view, card <> ~s( a[data-test="connect"]), "Connect")
    end

    # A crew member whose brain is a program names the row by its name.
    # While the athanor has no row of that name, its row says so as a turn
    # on it is refused, and offers the program's Set up; once the row
    # stands as a brain's and an editor's ask read it signed out, its
    # sign-in; once an answer says it is signed in, it is ready. Either way
    # its models and efforts are the ones its program lists, read from the
    # row's driver when asked; before the row is there the member's own
    # model stands alone.
    test "a crew member on a program brain offers its Set up, then its sign-in, " <>
           "with the models and efforts its program lists",
         %{conn: conn, ctx: ctx} do
      fake = backends!()

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "coder",
          "title" => "Coder",
          "program" => "claude-code",
          "model" => "opus"
        })

      card = "#aqua-card-coder"
      state = card <> ~s( [data-test="member-state"])
      set_up = card <> ~s( [data-test="set-up"])
      {view, _html} = mount_athanor(conn, "/aqua")

      assert texts(view, card <> ~s( [data-test="program-refused"])) == [
               Prima.Refusal.message({:crew_unready, "Coder", :program_missing})
             ]

      assert has_element?(view, set_up, "Set up Claude Code")
      view |> element(set_up) |> render_click()
      assert has_element?(view, ~s(#set-up-window [data-test="set-up"]), "Set up Claude Code")
      view |> element(~s(#set-up-window [data-test="set-up-close"])) |> render_click()

      refute has_element?(view, card <> ~s( [data-test="sign-in"]))
      refute has_element?(view, card <> ~s( [data-test="connect"]))
      refute has_element?(view, card <> " button[phx-click=open_consent]")
      assert words(view, card <> ~s( [data-test="runs-on"])) == ["Claude Code · opus"]
      refute has_element?(view, "#aqua-card-coder-options")
      refute_received {:session, "open", _open, _fields}

      row = brain_row!(ctx, "claude-code")
      send_update_agents(view, load: true)
      reread_setup(view)
      settled(fn -> not has_element?(view, set_up) end, "the program's row read standing")

      # The row's driver refuses the listing, reading the account signed
      # out: the row offers its sign-in, the editor says it in the
      # refusal's words, and the member is not ready.
      edit!(view, "coder")

      lists!(
        fake,
        row,
        fn -> has_element?(view, card <> ~s( [data-test="listing-failed"]), @signed_out) end,
        {:signed_out, @signed_out}
      )

      assert has_element?(view, card <> ~s( [data-test="sign-in"]), "Sign in")
      assert has_element?(view, card <> ~s( [data-test="listing-failed"]), @signed_out)
      assert has_element?(view, state, "Needs sign-in")
      refute has_element?(view, card <> " button[phx-click=open_consent]")

      # The row's driver lists its program's models, for the person here:
      # each listing the page asks for is answered, until the card shows it.
      listed = [
        {"", "The program's default"},
        {"default", "Default (recommended)"},
        {"opus", "Opus"},
        {"haiku", "Haiku"}
      ]

      view |> element(card <> ~s( [data-test="list-again"])) |> render_click()
      lists!(fake, row, fn -> model_choices(view, "coder") == listed end)
      assert has_element?(view, state, "Ready")
      refute has_element?(view, card <> ~s( [data-test="sign-in"]))

      assert texts(view, "#aqua-card-coder-option-effort option") == [
               "default",
               "low",
               "high",
               "max"
             ]

      # A model it lists is the member's model, and only its model.
      view
      |> element("#aqua-card-coder-model")
      |> render_change(%{"name" => "coder", "brain" => "program", "value" => "haiku"})

      assert {:ok, %{"program" => "claude-code", "brain_ref" => nil, "model" => "haiku"}} =
               Cyfr.Test.AquaTool.call(ctx, %{"action" => "get", "name" => "coder"})
    end

    # The model a program takes when a member names none is marked among
    # the models it lists, and the program's default stays the empty
    # value: a member left on it follows whatever the program takes, so no
    # model is written for it.
    test "a program member's model list marks the program's default, and the empty value " <>
           "writes no model",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "claude-code")

      lists!(
        fake,
        row,
        fn -> has_element?(view, ~s(#aqua-card-claude-code-model option[value="haiku"])) end,
        {:default, "haiku"}
      )

      assert model_choices(view, "claude-code") == [
               {"", "The program's default"},
               {"default", "Default (recommended)"},
               {"opus", "Opus"},
               {"haiku", "Haiku (the program's default)"}
             ]

      model!(view, "claude-code", "")

      assert {:ok, %{"program" => "claude-code", "brain_ref" => nil, "model" => nil}} =
               get_agent(ctx, "claude-code")

      settled(
        fn -> has_element?(view, ~s(#aqua-card-claude-code-model option[value=""][selected])) end,
        "the program's default chosen"
      )
    end

    # A row of the member's program's name that stands but is no brain's,
    # disabled or not one a brain runs in (a bare harness among them), is
    # never read as not installed: no install is offered over it, and the
    # card says what to change on the Programs page.
    test "a program member whose row of that name stands disabled or unfit says so and offers no install",
         %{conn: conn, ctx: ctx} do
      {:ok, _idle} =
        Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "idle-claude",
          transport: "program",
          mark: "driven",
          url: nil,
          home: "kept",
          enabled: false,
          config_json: Jason.encode!(%{"command" => "cyfr-claude-code claude", "env" => %{}})
        })

      _bare = program_row!(ctx, "bare-claude", "npx -y @anthropic-ai/claude-code")

      for {name, program} <- [{"idle", "idle-claude"}, {"bare", "bare-claude"}] do
        {:ok, _} =
          Cyfr.Test.AquaTool.call(ctx, %{
            "action" => "create",
            "name" => name,
            "program" => program
          })
      end

      {view, _html} = mount_athanor(conn, "/aqua")

      for {name, program, state} <- [
            {"idle", "idle-claude", :program_disabled},
            {"bare", "bare-claude", :program_unfit}
          ] do
        card = "#aqua-card-" <> name
        assert has_element?(view, card, Prima.Refusal.message({:crew_unready, name, state}))
        refute has_element?(view, card <> ~s( a[data-test="install-program"]))
        refute has_element?(view, card <> ~s( [data-test="sign-in"]))
        refute has_element?(view, card, "not installed")

        [href] =
          view
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query(card <> ~s( a[data-test="open-program"]))
          |> LazyHTML.attribute("href")

        assert URI.decode_query(URI.parse(href).query) == %{"name" => program}
      end
    end

    test "the shipped soul offers no Delete; a crew member is disabled and enabled from its editor",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")

      refute has_element?(view, "#aqua-header button[phx-click=ask_removal]")
      refute has_element?(view, "#aqua-header button[phx-click=editor_set_disabled]")

      # The athanor's own: a Delete and a Disable.
      edit!(view, "explorer")
      assert has_element?(view, "#aqua-card-explorer", "yours")
      assert has_element?(view, "#aqua-card-explorer button[phx-click=ask_removal]", "Delete")

      view
      |> element("#aqua-card-explorer button[phx-click=editor_set_disabled]", "Disable")
      |> render_click()

      assert {:ok, %{"disabled" => true}} = get_agent(ctx, "explorer")

      # Still on the page — `list` drops it, the page does not — as
      # disabled, with the way back. The write answers before the section
      # re-reads, so the card is awaited.
      disabled = ~s(#aqua-card-explorer [data-test="member-state"])
      settled(fn -> has_element?(view, disabled, "Disabled") end, "the disabled row")

      view
      |> element("#aqua-card-explorer button[phx-click=editor_set_disabled]", "Enable")
      |> render_click()

      assert {:ok, %{"disabled" => false}} = get_agent(ctx, "explorer")
    end

    test "restoring the shipped files reverts an edited soul and keeps what the athanor made",
         %{conn: conn, ctx: ctx} do
      {:ok, %{"content" => shipped_prompt}} = get_agent(ctx, "aqua")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "content" => "Answer in French."
        })

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "scout"
        })

      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "Restore shipped files"

      view |> element("#aqua-restore button[phx-click=ask_restore_shipped]") |> render_click()
      assert ask_card(view) == restore_shipped_ask()
      answer_ask(view)
      # The restore runs once the section has the answer, which it then shows.
      assert has_element?(view, "#aqua-restore-result")

      assert {:ok, %{"content" => ^shipped_prompt}} = get_agent(ctx, "aqua")
      assert {:ok, %{"name" => "scout"}} = get_agent(ctx, "scout")

      html = render(view)
      assert html =~ "aqua/aqua.md"
      assert html =~ "aqua/crew/scout.md"
      assert has_element?(view, "#aqua-restore-result", "Kept (1)")
    end

    # A restore puts an edited rules file back too, so the page names it
    # before the press, in the blurb and in what the press asks.
    test "restoring the shipped files names the rules file before it puts it back",
         %{conn: conn, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      shipped = File.read!(Path.expand("../../../../../seed/aqua/rules.md", __DIR__))
      {:ok, _} = Arca.Files.write(actor, "aqua/rules.md", "Answer in French.\n")

      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(
               view,
               "#aqua-restore p",
               "Aqua's own file and the athanor's rules file, aqua/rules.md, ship with the server."
             )

      view |> element("#aqua-restore button[phx-click=ask_restore_shipped]") |> render_click()
      assert ask_card(view) == restore_shipped_ask()
      assert {:ok, %{content: "Answer in French.\n"}} = Arca.Files.read(actor, "aqua/rules.md")
      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result")

      assert {:ok, %{content: ^shipped}} = Arca.Files.read(actor, "aqua/rules.md")
      assert has_element?(view, "#aqua-restore-result", "aqua/rules.md")
    end

    test "removing everything the athanor made deletes a crew member it made too",
         %{conn: conn, ctx: ctx} do
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "scout"
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "scout")
      assert has_element?(view, "#aqua-card-scout", "yours")

      view |> element("#aqua-restore button[phx-click=ask_restore_all]") |> render_click()

      assert ask_card(view) == %{
               title: "Remove everything this athanor made?",
               sentence:
                 "Every edited copy goes back to what shipped, and every crew member this " <>
                   "athanor made is deleted. Your packs of scrolls are kept. This cannot be undone.",
               label: "Remove everything"
             }

      assert {:ok, _} = get_agent(ctx, "scout")
      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result")

      assert {:error, _} = get_agent(ctx, "scout")
      settled(fn -> not has_element?(view, "#aqua-card-scout") end, "the scout card to go")
      refute has_element?(view, "#aqua-card-scout")
      assert has_element?(view, "#aqua-restore-result", "aqua/crew/scout.md")
    end

    test "a crew member made here is offered the soul's tools and holds none of its own",
         %{conn: conn, ctx: ctx} do
      {:ok, %{"tools" => soul_tools}} = get_agent(ctx, "aqua")
      assert soul_tools != []
      :ok = open_brain!(ctx)

      {view, _html} = mount_athanor(conn, "/aqua")

      assert make!(view, "#aqua-new-member", "scout", "reagent:openai", "open-1") =~
               "Made scout."

      assert {:ok, %{"type" => "crew", "tools" => ^soul_tools}} = get_agent(ctx, "scout")

      assert {:ok, %{"tools" => ^soul_tools}} = get_agent(ctx, "aqua")

      {:ok, bytes} =
        Arca.get(Sanctum.Context.actor(ctx), Compendium.AquaPath.crew_file("scout"))

      refute bytes =~ "tools:"
      # Nor a prompt: its file is its frontmatter alone, its title and what
      # it runs on.
      assert bytes ==
               "---\ntitle: scout\nbrain_ref: r:local.openai\nmodel: open-1\n---\n"

      # Its card says what it is good at and what to avoid, and edits no
      # capabilities, which are the soul's, and no prompt, which only the
      # soul has.
      edit!(view, "scout")
      assert has_element?(view, "#aqua-card-scout-description")
      assert has_element?(view, "#aqua-card-scout-avoid")
      refute has_element?(view, "#aqua-card-scout [phx-click=editor_edit_prompt]")
      assert has_element?(view, "#aqua-header [phx-click=editor_edit_prompt]", "Edit prompt")

      assert has_element?(
               view,
               "#aqua-card-scout",
               "Offered Aqua's tools on every job."
             )

      refute has_element?(view, "#aqua-card-scout input[phx-click=editor_toggle_capability]")
      assert has_element?(view, "#aqua-may-use input[phx-click=editor_toggle_capability]")
    end

    test "the pinned page is written from the page and is what the soul reads",
         %{conn: conn, ctx: ctx} do
      # The athanor's one pinned page is `about-you`.
      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "About you"
      assert html =~ "Nothing pinned yet."

      view |> with_target("#aqua-notes-section") |> render_click("about_edit", %{})

      view
      |> form("#aqua-about form", %{"content" => "We ship on Fridays."})
      |> render_submit()

      assert render(view) =~ "We ship on Fridays."
      assert {:ok, %{name: "about-you", content: "We ship on Fridays."}} = Aqua.Notes.pinned(ctx)

      # The pinned page is not a note in the drawer.
      refute has_element?(view, "#aqua-notes button[phx-value-name=about-you]")
    end

    test "a page Aqua wrote says so; learned in a deleted thread it is marked with Remove, " <>
           "which removes it as read and no newer page",
         %{conn: conn, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      {:ok, learned} = Arca.Test.Days.thread(actor)

      by_aqua = [kept_by: Prima.Author.agent(), thread: learned.id]

      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Flies to Lisbon.", by_aqua)

      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "Flies to Lisbon."
      assert has_element?(view, "#aqua-about-by", "Written by Aqua. Edit it to make it yours.")
      refute has_element?(view, "#aqua-about-deleted")

      {:ok, _} = Arca.ThreadStorage.delete(actor, learned.id)
      {view, html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, "#aqua-about-deleted", "a thread that has since been deleted")
      assert html =~ "Flies to Lisbon."

      # A page written after the section read it is not what Remove removes.
      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Flies to Lisbon on the 3rd.", by_aqua)
      html = view |> with_target("#aqua-notes-section") |> render_click("about_remove", %{})
      assert html =~ "Could not remove it"
      assert {:ok, %{content: "Flies to Lisbon on the 3rd."}} = Aqua.Notes.pinned(ctx)

      # Read again, Remove removes it.
      assert has_element?(view, "#aqua-about-deleted")
      view |> with_target("#aqua-notes-section") |> render_click("about_remove", %{})
      assert :none = Aqua.Notes.pinned(ctx)
      assert render(view) =~ "Nothing pinned yet."
    end

    test "a save over a page Aqua wrote since the editor opened is refused and keeps Aqua's",
         %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Prefers mornings.")
      {view, _html} = mount_athanor(conn, "/aqua")
      view |> with_target("#aqua-notes-section") |> render_click("about_edit", %{})

      {:ok, _} =
        Aqua.Notes.pin(ctx, "about-you", "Prefers mornings and tea.",
          kept_by: Prima.Author.agent()
        )

      html =
        view |> form("#aqua-about form", %{"content" => "Prefers evenings."}) |> render_submit()

      assert html =~ "Could not pin that"
      assert {:ok, %{content: "Prefers mornings and tea."}} = Aqua.Notes.pinned(ctx)
    end

    test "the pinned editor counts bytes, and the tool's refusal over the cap is the flash",
         %{conn: conn, ctx: ctx} do
      cap = Aqua.Notes.pin_max_bytes()
      # Two bytes a character: well under the cap in characters, over it in bytes.
      too_long = String.duplicate("é", div(cap, 2) + 10)
      assert String.length(too_long) < cap
      assert byte_size(too_long) > cap

      {view, _html} = mount_athanor(conn, "/aqua")
      view |> with_target("#aqua-notes-section") |> render_click("about_edit", %{})

      html =
        view
        |> with_target("#aqua-notes-section")
        |> render_click("about_change", %{"content" => too_long})

      assert html =~ "#{byte_size(too_long)} / #{cap} bytes"
      assert html =~ "text-red-400"

      html = view |> form("#aqua-about form", %{"content" => too_long}) |> render_submit()
      assert html =~ "Could not pin that"
      assert html =~ "at most #{cap} bytes"
      assert :none = Aqua.Notes.pinned(ctx)
    end

    test "the notes drawer lists what was kept here, opens one, and forgets on request",
         %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.keep(ctx, "plan", "Ship Friday.\nThen rest.")

      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "plan"
      refute html =~ "Ship Friday."

      assert view
             |> with_target("#aqua-notes-section")
             |> render_click("note_open", %{"name" => "plan"}) =~
               "Ship Friday."

      view
      |> with_target("#aqua-notes-section")
      |> render_click("note_forget", %{"name" => "plan"})

      refute render(view) =~ "Ship Friday."
      assert {:ok, %{notes: notes}} = Aqua.Notes.list(ctx)
      refute Enum.any?(notes, &(&1.name == "plan"))
    end

    test "a note write refreshes the drawer", %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.keep(ctx, "plan", "Ship Friday.")

      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "plan"

      # Kept out of band after the page loaded: the drawer is stale until
      # a write from the page refreshes it.
      {:ok, _} = Aqua.Notes.keep(ctx, "retro", "Rest Monday.")
      refute render(view) =~ "retro"

      # The write answers, then the drawer reloads on its own message.
      assert view
             |> with_target("#aqua-notes-section")
             |> render_click("note_forget", %{"name" => "plan"}) =~
               "Forgot the note: plan"

      assert has_element?(view, "#aqua-notes button[phx-value-name=retro]")
      refute has_element?(view, "#aqua-notes button[phx-value-name=plan]")
    end

    test "the first paint is the frame and its spinner — no empty state the load has not earned",
         %{conn: conn} do
      html = conn |> get(athanor_path("/aqua")) |> html_response(200)
      assert html =~ "Loading Aqua…"

      for line <- [
            "own file is missing",
            "Nothing pinned yet.",
            "Nothing kept yet.",
            "No scrolls here.",
            "Shipped files",
            "New crew member",
            "to make a crew member"
          ] do
        refute html =~ line, "the dead render says #{inspect(line)}"
      end

      # Loaded, the sections are there, and where a member is made with
      # them: with no program or key connected, the programs and keys stand
      # with the way to make one, in place of a form that could make nothing.
      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "Shipped files"
      assert has_element?(view, "#aqua-about")
      assert has_element?(view, "#aqua-notes")
      assert has_element?(view, "#aqua-scrolls")
      assert has_element?(view, "#aqua-programs")
      refute has_element?(view, "#aqua-new-member")
      refute has_element?(view, "#aqua-new-member-open")
      assert has_element?(view, ~s([data-test="new-member-waits"]))
    end

    # A store that cannot give the agents: the page says so in place of the
    # cards, the new-member form and the missing soul's note, and offers no
    # model to install or connect. One that answers with no agents is an
    # athanor with no soul, as before.
    @tag :capture_log
    test "an agents list that cannot be read says so, and offers nothing to create or connect",
         %{conn: conn} do
      storage!(PrismWeb.AquaLiveTest.UnreadableCrew)
      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(
               view,
               ~s([data-test="agents-unavailable"]),
               "Aqua and its crew members cannot be read right now — try again."
             )

      refute render(view) =~ "own file is missing"
      refute has_element?(view, ~s(#aqua-new-member, [data-test="new-member-waits"]))
      refute has_element?(view, "button[phx-click=install_brain]")
      refute has_element?(view, "button[phx-click=open_consent]")
    end

    test "a store that answers with no agents still says Aqua's own file is missing", %{
      conn: conn,
      ctx: ctx
    } do
      # Every agent the fill shipped goes, unit by unit, as a reset of the
      # whole root would take them.
      assert :ok =
               Arca.Overlay.with_internal_writes(fn ->
                 Arca.delete_tree(Sanctum.Context.actor(ctx), ["aqua"])
               end)

      {view, _html} = mount_athanor(conn, "/aqua")

      assert render(view) =~ "own file is missing"
      refute has_element?(view, ~s([data-test="agents-unavailable"]))
    end

    test "a crew member drawn while Aqua's own file is missing offers no Run Aqua on", %{
      conn: conn,
      ctx: ctx
    } do
      assert :ok =
               Arca.Overlay.with_internal_writes(fn ->
                 Arca.delete_tree(Sanctum.Context.actor(ctx), ["aqua"])
               end)

      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")

      assert render(view) =~ "own file is missing"
      assert has_element?(view, "#aqua-card-explorer")
      refute has_element?(view, ~s([data-test="run-aqua-on"]))
    end

    test "a brain the athanor does not hold is offered an Install, which refuses while it cannot be fetched",
         %{conn: conn, ctx: ctx} do
      # The soul names a model reagent nothing here holds, which the seed
      # does not ship either: the page says so and offers to fetch it,
      # rather than leaving a dead end.
      :ok = soul_names_missing_brain!(ctx)

      # The soul's card: a crew member whose brain is not here says so on
      # its own card.
      {view, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, "#aqua-card-aqua", "not installed here yet")
      assert has_element?(view, "#aqua-card-aqua button[phx-click=install_brain]")

      before = Task.Supervisor.children(Prism.TaskSupervisor)

      view
      |> element("#aqua-card-aqua button[phx-click=install_brain]")
      |> render_click()

      fetch = page_tasks(view, before)

      # The click only starts the fetch; its refusal reaches the page when
      # the task answers. The page tells the section which install ended
      # while it serves that answer, so a render asked for once the refusal
      # shows is served after the section has heard.
      Prima.Test.Wait.wait_until(
        fn -> render(view) =~ "Could not install" end,
        5_000,
        "the install's refusal"
      )

      html = render(view)
      assert html =~ "Could not install"

      # The button comes back: a refused fetch must not leave the page
      # showing "Installing…" with nothing to click.
      refute html =~ "Installing…"

      assert has_element?(
               view,
               "#aqua-card-aqua button[phx-click=install_brain]:not([disabled])"
             )

      # The fetch has answered; it is gone before the sandbox it queried is
      # released.
      Prima.Test.Wait.wait_until(
        fn -> not Enum.any?(Task.Supervisor.children(Prism.TaskSupervisor), &(&1 in fetch)) end,
        5_000,
        "the install's fetch to end"
      )
    end

    test "an install that lands leaves the model asking for a key, not asking to be installed",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      :ok = soul_names_brain!(ctx, ref)

      {view, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, "#aqua-card-aqua", "not installed here yet")

      # What a pull that succeeds leaves behind: the row, with a required
      # need and no consent bound to it yet.
      publish_brain!(ctx, "openai", %{
        "api_key" => %{
          "type" => "api_key:newmodel.test",
          "reason" => "to call the model with your key",
          "fields" => ["NEWMODEL_API_KEY"],
          "required" => true,
          "hosts" => ["api.newmodel.example"]
        }
      })

      # The install task answers under the focus it started with.
      tag = CyfrWeb.ContextGuard.capture(:sys.get_state(view.pid).socket)
      send(view.pid, {:brain_installed, tag, ref, {:ok, %{}}})

      html = settled_render(view)
      assert html =~ "Installed #{ref}."
      refute has_element?(view, "#aqua-card-aqua", "not installed here yet")
      assert has_element?(view, "#aqua-card-aqua", "the model has no key yet")
      refute has_element?(view, "#aqua-card-aqua button[phx-click=install_brain]")

      # And the way on is live: Connect leads to the key rows, which list
      # the release that landed, and its row's Add key opens the grant in
      # the page's system layer and nowhere on the page.
      assert has_element?(view, ~s(#aqua-card-aqua a[data-test="connect"][href="#aqua-keys"]))
      view |> element(~s(#aqua-key-openai [data-test="add-key"]), "Add key") |> render_click()

      html = render(view)
      assert html =~ ref
      assert html =~ "to call the model with your key"
      assert has_element?(view, ~s(#system-layer-dialog [data-test="grant-needs"]))
    end

    # The model's consent exists but is damaged, or the store cannot answer
    # it: connecting a key cannot repair it, so none is offered, and the
    # page says which.
    @tag :capture_log
    test "a model whose consent is damaged or unreadable says so, and offers no Connect",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      profile = "prof_brokenmodel"
      :ok = soul_names_brain!(ctx, ref)

      publish_brain!(ctx, "openai", %{
        "api_key" => %{
          "type" => "api_key:brokenmodel.test",
          "reason" => "to call the model with your key",
          "fields" => ["BROKENMODEL_API_KEY"],
          "required" => true,
          "hosts" => ["api.brokenmodel.example"]
        }
      })

      :ok =
        Sanctum.Test.ConsentFixtures.seed_head!(
          ctx,
          %{id: profile, source_ref: ref, kind: :owner, label: "default", status: :active},
          %{
            id: "cons_brokenmodel",
            revision: 1,
            scope: :versionless,
            shape_digest: "sha256:shape",
            commit_digest: "sha256:commit",
            resolved_policy: "{}",
            activation: %{ref => "sha256:act"},
            vault_refs: []
          }
        )

      :ok = Sanctum.Test.ConsentFixtures.hand_edit_head!(ctx, profile, scope: "sideways")

      {view, _html} = mount_athanor(conn, "/aqua")
      settled_render(view)

      assert has_element?(
               view,
               "span",
               "A consent this model runs under is damaged and cannot be used — " <>
                 "revoke the damaged profile and grant it again."
             )

      refute render(view) =~ "the model has no key yet"
      refute has_element?(view, ~s(#aqua-card-aqua a[data-test="connect"]))
      refute has_element?(view, "#aqua-card-aqua button[phx-click=open_consent]")

      # The store stops answering: the panel reads the model again.
      :ok = Sanctum.Test.ConsentFixtures.hand_edit_head!(ctx, profile, scope: "versionless")
      Arca.Repo.query!("ALTER TABLE consents RENAME TO consents_unavailable")

      Phoenix.LiveView.send_update(view.pid, PrismWeb.AquaLive.AgentsComponent,
        id: "aqua-agents",
        load: true
      )

      assert has_element?(
               view,
               "span",
               "A consent this model runs under cannot be read right now — try again."
             )

      refute has_element?(view, ~s(#aqua-card-aqua a[data-test="connect"]))
      refute has_element?(view, "#aqua-card-aqua button[phx-click=open_consent]")

      Cyfr.Test.Sandbox.end_views()
    end

    test "the key row of a brain whose consent is damaged links this athanor's Compendium",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      profile = "prof_damagedbrain"

      publish_brain!(ctx, "openai", %{
        "api_key" => %{
          "type" => "api_key:damagedbrain.test",
          "reason" => "to call the model with your key",
          "fields" => ["DAMAGEDBRAIN_API_KEY"],
          "required" => true,
          "hosts" => ["api.damagedbrain.example"]
        }
      })

      :ok =
        Sanctum.Test.ConsentFixtures.seed_head!(
          ctx,
          %{id: profile, source_ref: ref, kind: :owner, label: "default", status: :active},
          %{
            id: "cons_damagedbrain",
            revision: 1,
            scope: :versionless,
            shape_digest: "sha256:shape",
            commit_digest: "sha256:commit",
            resolved_policy: "{}",
            activation: %{ref => "sha256:act"},
            vault_refs: []
          }
        )

      :ok = Sanctum.Test.ConsentFixtures.hand_edit_head!(ctx, profile, scope: "sideways")

      {view, _html} = mount_athanor(conn, "/aqua")
      settled_render(view)

      row = "#aqua-key-openai"
      assert has_element?(view, row <> ~s([data-state="consent_damaged"]))
      assert has_element?(view, row <> ~s( [data-test="key-state"]), "Its consent is damaged")

      # The lite view's menu and Search leave the Compendium out: the row's
      # link is the way there.
      route = Sanctum.Tenancy.Athanors.route_slug(seated_athanor())

      assert has_element?(
               view,
               row <> ~s( a[data-test="consent-damaged"][href="/a/#{route}/compendium"]),
               "Revoke it on the Compendium"
             )

      Cyfr.Test.Sandbox.end_views()
    end

    test "connecting a brain from its key row binds the key in the system layer, shows what the " <>
           "provider answered, and a refused key takes that brain's models off the picker",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      :ok = soul_names_brain!(ctx, ref)

      # The picker as the catalogue left it: models the brain answered
      # under its previous key, beside another brain's.
      picker = %{"openai" => ["keyed-old-1"], "openrouter" => ["other-1"]}
      refs = %{"openai" => ref, "openrouter" => "r:local.openrouter"}
      remember_catalogue!(picker, refs)

      # The brain is the test reagent, which has no `models` of the model
      # reagents' interface, so its one `models` call lists nothing and
      # declines nothing.
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "openai",
            version: "0.1.0",
            description: "A model reagent",
            manifest:
              Jason.encode!(%{
                "needs" => %{
                  "api_key" => %{
                    "type" => "api_key:keyed.test",
                    "reason" => "to call the model with your key",
                    "fields" => ["KEYED_API_KEY"],
                    "required" => true,
                    "hosts" => ["api.keyed.example"]
                  }
                },
                "caps" => %{"egress" => %{"domains" => ["api.keyed.example"]}}
              })
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      # The provider the need names; the model reads its key itself, so
      # the entry is disclosed.
      params = %{
        name: "keyed key",
        kind: "api_key",
        provider_hint: "keyed.test",
        fields: %{"KEYED_API_KEY" => "sk-keyed"},
        destination: %{"hosts" => ["api.keyed.example"]},
        disclose: true
      }

      entering =
        Sanctum.TestContext.confirmed(ctx, :credential_entry, %{
          operation: "vault.create",
          arguments: params,
          resource: params.name
        })

      {:ok, entry} = Sanctum.Vault.create(entering, params)

      {view, _html} = mount_athanor(conn, "/aqua")
      key = "#aqua-key-openai"
      said = key <> ~s( [data-test="row-said"])
      view |> element(key <> ~s( [data-test="add-key"]), "Add key") |> render_click()

      # No sheet on the page itself: the grant is the layer's.
      refute has_element?(view, "#consent-sheet-dialog")
      assert has_element?(view, ~s(#system-layer-dialog [data-test="grant-sheet"]))

      view
      |> element(
        ~s(#system-layer-dialog [data-test="grant-pick"][phx-value-entry_id="#{entry.id}"])
      )
      |> render_click()

      render(view)

      # Every `models` call the page makes from here on, counted where each
      # one is made (`Aqua.Models`), for whichever path asks.
      :erlang.trace(:all, true, [:call, {:tracer, self()}])
      :erlang.trace_pattern({Aqua.Models, :ask_models, 2}, true, [:local])

      view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()

      # The layer asks its sheet for the walk, then commits; the page then
      # asks the brain for its models once and shows what it answered.
      Prima.Test.Wait.wait_until(
        fn -> has_element?(view, said, "openai answered: ") end,
        5_000,
        "the brain's answer"
      )

      refute has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))

      # What the brain answered its one `models` call, in CYFR's words for
      # a call the test reagent has no function for: no model list.
      assert [<<"openai answered: ", _sentence::binary>>] = words(view, said)

      # Connecting asked the brain once, and nothing asked it again: the
      # page's mailbox is served before the count is read.
      _ = :sys.get_state(view.pid)
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern({Aqua.Models, :ask_models, 2}, false, [:local])
      assert models_asked() == [ref]

      # The refused key offers none of the old models; nothing else moved.
      assert picker(view) == {%{"openrouter" => ["other-1"]}, refs}

      # A provider that gave no list and did not refuse the key gave no
      # answer: the row says so, offers no key to replace, and no member
      # can be made on it.
      assert words(view, key <> ~s( [data-test="key-state"])) == ["No answer"]
      refute has_element?(view, key <> ~s( [data-test="replace-key"]))
      assert has_element?(view, ~s([data-test="new-member-waits"]))

      {:ok, [%{id: profile_id} | _]} = Sanctum.Consent.profiles(ctx, ref)
      {:ok, head} = Sanctum.Consent.head_consent(ctx, profile_id)
      assert Enum.any?(head.vault_refs, &(&1.vault_entry_id == entry.id))

      # The page opened again asks nothing of the person and still says
      # it: the listing every load runs carries what the provider said.
      {view, _html} = mount_athanor(conn, "/aqua")

      Prima.Test.Wait.wait_until(
        fn -> words(view, key <> ~s( [data-test="key-state"])) == ["No answer"] end,
        10_000,
        "what the provider said, read again"
      )

      refute has_element?(view, key <> ~s( [data-test="replace-key"]))
      assert has_element?(view, ~s([data-test="new-member-waits"]))

      # The brain's models call runs beside the page; it ends before the test does.
      Cyfr.Test.Sandbox.end_views()
    end

    # The row of a brain whose key is saved, in each state the page can
    # hold for it (`PrismWeb.AquaLive.programs_panel/1`): only a provider
    # that listed models reads connected, and only a refused key of the
    # person's own is theirs to replace.
    test "a saved key reads one state at a time: asked, key saved, connected, no models, " <>
           "no answer, or not connected with the way to replace it" do
      brain = %{
        provider: "openai",
        ref: "r:local.openai",
        need: %{qualifier: "keyed.test", reason: nil},
        state: :ready,
        shared: nil
      }

      row = fn assigns ->
        tree =
          %{providers: {:ok, [brain]}}
          |> Map.merge(assigns)
          |> panel_html()
          |> LazyHTML.from_fragment()

        words = fn selector ->
          tree
          |> LazyHTML.query(selector)
          |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
        end

        %{
          state: words.(~s(#aqua-key-openai [data-test="key-state"])),
          replace: words.(~s(#aqua-key-openai [data-test="replace-key"]))
        }
      end

      # The page's first listing is still out, or a grant here is asking.
      asking = %{state: ["Asking…"], replace: []}
      assert row.(%{models_loaded: false}) == asking
      assert row.(%{asking: %{"r:local.openai" => 1}}) == asking

      # The listing came back with nothing for it.
      assert row.(%{}) == %{state: ["Key saved"], replace: []}

      assert row.(%{models_by_provider: %{"openai" => ["m-1", "m-2"]}}) ==
               %{state: ["Connected · 2 models"], replace: []}

      # The key was taken and there is nothing to choose.
      assert row.(%{models_by_provider: %{"openai" => []}}) == %{
               state: ["No models"],
               replace: []
             }

      # No answer is not a refused key: nothing to replace.
      assert row.(%{model_errors: %{"openai" => "the listing did not answer"}}) ==
               %{state: ["No answer"], replace: []}

      refused = %{model_refused: %{"openai" => "invalid x-api-key"}}

      assert row.(refused) ==
               %{
                 state: ["Not connected"],
                 replace: ["If the key is wrong, replace it in the Vault with its Rotate button."]
               }

      # The link is the Vault's, on the words that name it.
      assert Map.merge(%{providers: {:ok, [brain]}}, refused)
             |> panel_html()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(~s([data-test="replace-key"] a[href="/a/home/vault"]))
             |> LazyHTML.text() == "replace it in the Vault"

      # A key someone shared is not the person's to replace, and while it
      # is asked the row says only that.
      shared = %{brain | shared: %{owner: "Mira", person_daily: nil}}

      assert row.(Map.put(refused, :providers, {:ok, [shared]})) ==
               %{state: ["Not connected"], replace: []}

      assert %{state: ["Asking…"]} = row.(%{providers: {:ok, [shared]}, models_loaded: false})
      assert %{state: ["Not asked yet"]} = row.(%{providers: {:ok, [shared]}})

      # A brain that takes no key has none saved and none to replace.
      keyless = %{brain | need: nil}
      assert %{state: ["Granted"]} = row.(%{providers: {:ok, [keyless]}})

      assert row.(Map.put(refused, :providers, {:ok, [keyless]})) ==
               %{state: ["Not connected"], replace: []}
    end

    # A member's row reads its key as the key's row reads it, and Aqua on
    # it reads the same.
    test "a crew member on a key whose provider is not connected is not ready, and says why in " <>
           "the key row's words",
         %{conn: conn, ctx: ctx} do
      # Aqua as it ships, with the crew's grant, which a member holds none of.
      shipped_and_granted!(ctx)
      ref = "r:local.openai"
      publish_brain!(ctx, "openai", %{})
      grant!(ctx, ref, %{bindings: []})
      remember_catalogue!(%{"openai" => ["m-1"]}, %{"openai" => ref})

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "scout",
          "title" => "Scout",
          "brain_ref" => ref,
          "model" => "m-1"
        })

      # A second member on the key, which Aqua does not run on.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "lookout",
          "title" => "Lookout",
          "brain_ref" => ref,
          "model" => "m-1"
        })

      run_on = ~s(#aqua-card-lookout [data-test="run-aqua-on"])

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "member" => "scout"
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      row = "#aqua-card-scout"
      aqua = ~s(#aqua-header [data-test="aqua-state"])

      settled(
        fn -> has_element?(view, row <> ~s( [data-test="member-state"]), "Ready") end,
        "ready"
      )

      assert has_element?(view, aqua, "Ready")
      assert has_element?(view, row <> ~s( [data-test="aqua-runs-here"]))
      tag = CyfrWeb.ContextGuard.capture(:sys.get_state(view.pid).socket.assigns.context)

      for {answer, down} <- [
            {{:refused, "invalid x-api-key"}, "openai is not connected."},
            {{:ok, []}, "openai answered with no models."},
            {{:error, "the listing did not answer"}, "openai gave no answer."},
            {{:ok, ["m-1"]}, nil}
          ] do
        send(view.pid, {:setup_answer, tag, ref, answer})

        if down do
          settled(fn -> words(view, row <> ~s( [data-test="member-down"])) == [down] end, down)
          assert has_element?(view, row <> ~s( [data-test="member-state"]), "Not ready")
          assert has_element?(view, aqua, "Not ready")
          assert has_element?(view, run_on <> "[disabled]")
        else
          settled(fn -> not has_element?(view, row <> ~s( [data-test="member-down"])) end, "up")
          assert has_element?(view, row <> ~s( [data-test="member-state"]), "Ready")
          assert has_element?(view, aqua, "Ready")
          assert has_element?(view, run_on <> ":not([disabled])")
        end
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a provider that lists no models is not connected, and its row says no models",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      publish_brain!(ctx, "openai", %{})
      grant!(ctx, ref, %{bindings: []})
      remember_catalogue!(%{"openai" => []}, %{"openai" => ref})

      {view, _html} = mount_athanor(conn, "/aqua")
      state = ~s(#aqua-key-openai [data-test="key-state"])
      settled(fn -> words(view, state) == ["No models"] end, "the empty list")
      assert has_element?(view, ~s([data-test="new-member-waits"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # Each ask carries its number and its answer comes back with it, so
    # of two answers for a brain the one asked last stands, whichever
    # arrives last.
    test "an answer asked before the one the page holds for a brain does not replace it, " <>
           "whichever arrives last, and one asked after does",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      publish_brain!(ctx, "openai", %{})
      grant!(ctx, ref, %{bindings: []})
      remember_catalogue!(%{"openai" => ["previous-model"]}, %{"openai" => ref})
      {view, _html} = mount_athanor(conn, "/aqua")
      standing = fn -> words(view, ~s(#aqua-key-openai [data-test="key-state"])) end
      settled(fn -> standing.() == ["Connected · one model"] end, "the first catalogue")
      socket = :sys.get_state(view.pid).socket
      tag = CyfrWeb.ContextGuard.capture(socket.assigns.context)
      asked = socket.assigns.asks

      listed = %{"models" => %{"openai" => ["previous-model"]}, "refs" => %{"openai" => ref}}

      refused = %{
        "refs" => %{"openai" => ref},
        "refused" => %{"openai" => "invalid x-api-key"}
      }

      catalogue = &send(view.pid, {:list_models_result, tag, &1, {:ok, &2}})

      # A grant's answer, then the page's first catalogue arriving again.
      send(view.pid, {:setup_answer, tag, ref, {:refused, "invalid x-api-key"}})
      assert standing.() == ["Not connected"]
      catalogue.(asked, listed)
      assert standing.() == ["Not connected"]
      assert elem(picker(view), 0) == %{}

      # Two catalogues out at once: A asked under the working key, the key
      # rotated, B asked; B's refusal arrives first and A's list after it.
      catalogue.(asked + 11, refused)
      assert standing.() == ["Not connected"]
      catalogue.(asked + 10, listed)
      assert standing.() == ["Not connected"]

      assert words(view, ~s(#aqua-key-openai [data-test="row-said"])) == [
               "openai answered: invalid x-api-key"
             ]

      assert elem(picker(view), 0) == %{}

      # One asked after them replaces what the page holds.
      catalogue.(asked + 12, listed)
      assert standing.() == ["Connected · one model"]
      assert elem(picker(view), 0) == %{"openai" => ["previous-model"]}

      Cyfr.Test.Sandbox.end_views()
    end

    # Only Aqua's own brains are brains: another publisher's reagent of a
    # brain's name is never offered, and an answer for a brain's versioned
    # release fills that brain's picker entry, never another's.
    test "reconnecting a brain by its versioned reference fills its own picker entry, never " <>
           "another brain's, and another publisher's reagent of its name is not offered",
         %{conn: conn, ctx: ctx} do
      # acme's reagent named openai, as a pull installs it.
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: "openai",
            version: "1.0.0",
            publisher: "acme",
            description: "acme's reagent",
            manifest: Jason.encode!(%{})
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      # The brain answers its models with the chat fixture's one model.
      publish_brain!(ctx, "openai", %{})

      refs = %{"openai" => "r:local.openai", "openrouter" => "r:local.openrouter"}
      remember_catalogue!(%{"openai" => ["old-model"], "openrouter" => ["other-model"]}, refs)

      {view, _html} = mount_athanor(conn, "/aqua")
      assert row_ids(view, "#aqua-keys > div") == ["aqua-key-openai"]

      # A ready card's "Change the key" names the resolved, versioned
      # release.
      render_click(view, "open_consent", %{"ref" => "r:local.openai:0.1.0"})
      assert has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))

      :erlang.trace(:all, true, [:call, {:tracer, self()}])
      :erlang.trace_pattern({Aqua.Models, :ask_models, 2}, true, [:local])
      view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()

      # The row reads the old list as one model too, so the answer is
      # awaited where only it shows: the picker's entry.
      Prima.Test.Wait.wait_until(
        fn -> elem(picker(view), 0)["openai"] == ["chat-fixture"] end,
        10_000,
        "the brain's answer"
      )

      assert render(view) =~ "openai answered with one model."

      _ = :sys.get_state(view.pid)
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern({Aqua.Models, :ask_models, 2}, false, [:local])
      assert models_asked() == ["r:local.openai:0.1.0"]

      # The brain's entry is replaced whole; the other brain's is untouched.
      assert picker(view) ==
               {%{"openai" => ["chat-fixture"], "openrouter" => ["other-model"]}, refs}

      # The brain's models call runs beside the page; it ends before the test does.
      Cyfr.Test.Sandbox.end_views()
    end

    # Aqua's brains are its fixed list (`Aqua.Models.brains/0`): a
    # reagent of another name is never offered, whatever it exports.
    test "the key rows list every installed brain with what it needs and the press that " <>
           "connects it, and a brain installed later joins them; a reagent of another name " <>
           "never does",
         %{conn: conn, ctx: ctx} do
      publish_brain!(ctx, "openai", %{
        "api_key" => %{
          "type" => "api_key:keyed.test",
          "reason" => "to call Keyed with your key (keyed.test/keys)",
          "fields" => ["KEYED_API_KEY"],
          "required" => true,
          "hosts" => ["api.keyed.example"]
        }
      })

      # A reagent of another name that speaks the same interface.
      publish_brain!(ctx, "mybrain", %{})

      :ok = soul_names_brain!(ctx, "r:local.openai")

      {view, _html} = mount_athanor(conn, "/aqua")
      assert row_ids(view, "#aqua-keys > div") == ["aqua-key-openai"]

      assert has_element?(
               view,
               "#aqua-key-openai",
               "a key: to call Keyed with your key (keyed.test/keys)"
             )

      assert has_element?(view, ~s(#aqua-key-openai [data-test="add-key"]), "Add key")

      # A brain installed afterwards is offered with no change to the page.
      publish_brain!(ctx, "openrouter", %{})

      {view, _html} = mount_athanor(conn, "/aqua")
      assert row_ids(view, "#aqua-keys > div") == ["aqua-key-openai", "aqua-key-openrouter"]
      assert has_element?(view, "#aqua-key-openrouter", "needs only your grant")
      assert has_element?(view, ~s(#aqua-key-openai [data-test="add-key"]), "Add key")
      assert has_element?(view, ~s(#aqua-key-openrouter [data-test="add-key"]), "Grant")
    end

    test "the card of a crew member with no harness or key offers the choice in its field",
         %{conn: conn, ctx: ctx} do
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "proofreader",
          "title" => "proofreader"
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      row = "#aqua-card-proofreader"

      settled(fn -> has_element?(view, row) end, "the new card")
      assert words(view, row <> ~s( [data-test="runs-on"])) == ["no program or key yet"]
      assert has_element?(view, row <> ~s( [data-test="member-state"]), "Not ready")
      edit!(view, "proofreader")

      assert choices(view, "#aqua-card-proofreader-harness option[selected]") == [
               {"", "Choose a program or key"}
             ]

      refute has_element?(view, ~s(#aqua-card-proofreader a[data-test="connect"]))
    end

    test "Enter in a crew member's Good at saves it, as leaving the field does",
         %{conn: conn, ctx: ctx} do
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "tidy",
          "title" => "Tidy"
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "tidy")

      view
      |> form("#aqua-card-tidy-description", %{"value" => "proofreading"})
      |> render_submit()

      assert {:ok, %{"description" => "proofreading"}} = get_agent(ctx, "tidy")
    end

    # A model reagent whose grant predates a tool it now declares is both
    # a key row and a row of the consent status. The button pressed
    # decides what its grant was for: the key row's is a brain's, answered
    # by its models call; the status row's Grant again a source's.
    test "a brain that is also a status row is granted as a brain from its key row",
         %{conn: conn, ctx: ctx} do
      name = overlapping_brain!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, overlap_row(name), "Grant again") end, "the row")

      view |> element("#aqua-key-#{name} button[phx-click=open_consent]") |> render_click()
      assert has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))
      view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()

      Prima.Test.Wait.wait_until(
        fn ->
          words(view, ~s(#aqua-key-#{name} [data-test="row-said"])) == [
            "#{name} answered with one model."
          ]
        end,
        10_000,
        "the brain asked for its models"
      )

      refute render(view) =~ "#{name} consented."
      Cyfr.Test.Sandbox.end_views()
    end

    test "a brain that is also a status row is consented as a source from its Grant again",
         %{conn: conn, ctx: ctx} do
      name = overlapping_brain!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")

      open_grant!(view, overlap_row(name))
      view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()
      settled(fn -> render(view) =~ "#{name} consented." end, "the source consented")
      Cyfr.Test.Sandbox.end_views()
    end

    test "a brain that needs nothing asks only for the grant, and is connected once granted",
         %{conn: conn, ctx: ctx} do
      # The chat fixture answers its models with one model.
      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:chat_fixture),
          %{
            name: "openai",
            version: "0.1.0",
            description: "A model reagent",
            manifest: Jason.encode!(%{})
          },
          unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
        )

      {view, _html} = mount_athanor(conn, "/aqua")
      key = "#aqua-key-openai"
      state = key <> ~s( [data-test="key-state"])

      assert has_element?(view, key <> ~s([data-state="needs_grant"]))
      assert has_element?(view, key, "needs only your grant")
      assert words(view, state) == ["Needs only your grant"]
      assert has_element?(view, ~s([data-test="new-member-waits"]))

      view |> element(key <> ~s( [data-test="add-key"]), "Grant") |> render_click()

      assert has_element?(
               view,
               ~s(#system-layer-dialog [data-kind="grant"]),
               "This reagent asks for no credentials."
             )

      view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()

      Prima.Test.Wait.wait_until(
        fn -> words(view, state) == ["Connected · one model"] end,
        10_000,
        "the brain connected"
      )

      assert has_element?(view, key <> ~s([data-state="ready"]))

      assert words(view, key <> ~s( [data-test="row-said"])) == [
               "openai answered with one model."
             ]

      # A connected brain is a member's: the form to make one is offered,
      # and Aqua waits for a member to run on.
      refute has_element?(view, ~s([data-test="new-member-waits"]))
      assert has_element?(view, "#aqua-new-member-open")

      assert has_element?(
               view,
               ~s(#aqua-card-aqua [data-test="aqua-runs-on-refused"]),
               @runs_on_none
             )

      # The brain's models call runs beside the page; it ends before the test does.
      Cyfr.Test.Sandbox.end_views()
    end

    # A new athanor: the seed ships no crew and its Aqua runs on no one, so
    # each program row offers its Set up, the crew waits on a program or a
    # key, Aqua says it runs on no one, and the daily thread says what is
    # left to do, with the way here.
    test "a new athanor's page waits on a program or key, then a member, and its daily thread says so",
         %{conn: conn, athanor: athanor} do
      {view, _html} = mount_athanor(conn, "/aqua")

      for %{name: name} <- Opus.Programs.Definition.brains(),
          do:
            assert(
              has_element?(
                view,
                ~s(#aqua-program-#{name}[data-state="program_missing"] [data-test="set-up"])
              )
            )

      assert has_element?(
               view,
               ~s([data-test="new-member-waits"]),
               "Set up a program or add a key above to make a crew member."
             )

      refute has_element?(view, "#aqua-new-member")
      refute has_element?(view, "#aqua-new-member-open")

      # On the Aqua page itself the header says the steps without naming
      # the page.
      assert has_element?(
               view,
               ~s(#aqua-card-aqua [data-test="aqua-runs-on-refused"]),
               @runs_on_none
             )

      refute render(view) =~ "on your Aqua page"

      # The daily thread's pane says it in Aqua's own sentence, with the way
      # to this page.
      {:ok, pane, _html} =
        live_isolated(conn, PrismWeb.ThreadPaneLive,
          session: view_session(%{"athanor_id" => athanor.id})
        )

      sentence = Prima.Refusal.message({:aqua_runs_on, :none, nil})

      settled(
        fn -> has_element?(pane, ~s([data-test="model-unseated"]), sentence) end,
        "the pane's sentence"
      )

      assert has_element?(
               pane,
               ~s(a[data-test="model-connect"][href="#{athanor_path("/aqua", athanor)}"]),
               "Open your Aqua page."
             )

      Cyfr.Test.Sandbox.end_views()
    end

    # A program brain whose row stands: while its program's listing is
    # refused, as a program with no sign-in refuses it, its row and the
    # form say so in the refusal's words, the row offers its Sign in, and
    # no member can be made on it; once the listing answers it is signed
    # in, and the form offers it among the harnesses, with the models its
    # program lists once it is chosen. Make with a name and a model writes
    # that member on the program and asks nothing; with either missing it
    # writes nothing. Chosen for Aqua, the member asks nothing and Aqua's
    # grant stays as it was, and Aqua answers on the program. Without
    # Aqua's grant (the person revoked it), choosing grants nothing either:
    # what Aqua may use says so and offers the grant, which opens Aqua's
    # own confirmation; granted there, Aqua is ready and answers.
    for grant <- [:standing, :revoked] do
      @tag grant: grant
      test "a program brain signs in from its row, Make writes the member the person names, " <>
             "and Aqua answers on it, Aqua's grant #{grant}",
           %{conn: conn, ctx: ctx, grant: grant} do
        on_exit(fn ->
          Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
        end)

        # Aqua's grant, as the fill mints it over a seed whose hands Aqua's
        # tools need are installed; the seed's own member stands on a brain
        # not installed here.
        Cyfr.Test.SeedBundle.lay!(~w(files http))
        :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)

        :ok =
          Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Compendium.AquaPath.soul_file())

        {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
        {:ok, _} = Compendium.AgentIndex.sync(ctx)
        {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)

        if grant == :revoked do
          {:ok, %{revoked: [_ | _]}} =
            Sanctum.Consent.revoke_source(ctx, Prima.AgentRef.soul_ref())
        end

        fake = backends!()
        %{name: name, title: title} = Opus.Programs.Definition.brain("claude-code")
        row = brain_row!(ctx, name)
        brain = "#aqua-program-" <> name
        new = "#aqua-new-member"
        harness = "program:" <> name
        member = "Opus"

        {view, _html} = mount_athanor(conn, "/aqua")

        # Its load ask not yet answered, it reads Checking… and is offered.
        # No model is offered before it is chosen.
        assert has_element?(view, brain <> ~s([data-state="checking"]), "Checking…")
        offered = ~s( select[name="brain"] optgroup[label="Programs"] option)
        new_member!(view, new)
        assert choices(view, new <> offered) == [{harness, title}]
        refute has_element?(view, new <> ~s( select[name="model"]))

        # Chosen, it is asked, and its driver reads it signed out.
        view |> form(new, %{"name" => member, "brain" => harness}) |> render_change()

        lists!(
          fake,
          row,
          fn -> has_element?(view, new <> ~s( [data-test="listing-failed"]), @signed_out) end,
          {:signed_out, @signed_out}
        )

        assert has_element?(view, brain <> ~s([data-state="signed_out"]), "Needs sign-in")
        assert has_element?(view, brain <> ~s( [data-test="sign-in"]), "Sign in")
        assert has_element?(view, new <> ~s( [data-test="listing-failed"]), @signed_out)
        refute has_element?(view, new <> offered)
        refute has_element?(view, new <> ~s( select[name="model"]))

        # The form says what to do next: sign it in, or ask again. Nothing
        # says to connect one first.
        assert has_element?(view, new <> ~s( [data-test="listing-sign-in"]), "Sign in")
        assert has_element?(view, new <> ~s( [data-test="list-again"]), "Try again")
        refute has_element?(view, ~s([data-test="new-member-waits"]))

        # Signed in, as the account member says: the form offers it, by its
        # title, and its row asks nothing more.
        view |> element(new <> ~s( [data-test="list-again"])) |> render_click()
        lists!(fake, row, fn -> has_element?(view, brain <> ~s([data-state="signed_in"])) end)
        assert choices(view, new <> offered) == [{harness, title}]
        assert has_element?(view, brain <> ~s([data-state="signed_in"]), "Ready")
        refute has_element?(view, brain <> ~s( [data-test="sign-in"]))
        refute has_element?(view, ~s([data-test="new-member-waits"]))

        assert choices(view, new <> ~s( select[name="model"] option)) == [
                 {"", "Choose a model"},
                 {"default", "Default (recommended)"},
                 {"opus", "Opus"},
                 {"haiku", "Haiku"}
               ]

        assert has_element?(view, new <> ~s( button[type="submit"]), "Make crew member")

        # No name, no harness or no model, no member.
        for {sent, said} <- [
              {%{"name" => " ", "model" => "opus"}, "Give the crew member a name first."},
              {%{"brain" => "", "model" => "opus"}, "Choose a program or key first."},
              {%{"model" => ""}, "Choose a model first."}
            ] do
          assert view
                 |> with_target("#aqua-agents")
                 |> render_submit(
                   "make_member",
                   Map.merge(%{"name" => member, "brain" => harness}, sent)
                 ) =~ said
        end

        assert {:error, _} = get_agent(ctx, member)

        # A member is its harness, its model, its effort and its access: the
        # form offers the efforts of the model picked, and no Access while
        # the driver lists one choice, so the form sends none; what it is
        # good at and should avoid are the person's to write, or to leave
        # empty.
        view
        |> form(new, %{"name" => member, "brain" => harness, "model" => "opus"})
        |> render_change()

        assert texts(view, new <> ~s( select[name="options[effort]"] option)) ==
                 ["default", "low", "high", "max"]

        refute has_element?(view, new <> ~s( [name="options[access]"]))

        # An access the driver does not list writes nothing, and the form
        # shows the driver's own choices again.
        assert view
               |> form(new)
               |> render_submit(%{"model" => "opus", "options" => %{"access" => "plan"}}) =~
                 "That program or key does not offer what was chosen — choose again."

        assert {:error, _} = get_agent(ctx, member)

        assert has_element?(
                 view,
                 new <> ~s| input[name="description"][placeholder="Good at (optional)"]|
               )

        assert has_element?(
                 view,
                 new <> ~s| input[name="avoid"][placeholder="Avoid (optional)"]|
               )

        view
        |> form(new, %{
          "model" => "opus",
          "options" => %{"effort" => "high"},
          "description" => " Builds things "
        })
        |> render_submit()

        # The member is the person's name for it, never the harness's.
        assert {:ok,
                %{
                  "title" => ^member,
                  "program" => ^name,
                  "brain_ref" => nil,
                  "model" => "opus",
                  "description" => "Builds things",
                  "avoid" => "",
                  "options" => %{"effort" => "high"}
                }} = get_agent(ctx, member)

        assert {:error, _} = get_agent(ctx, name)
        assert render(view) =~ "Made #{member}."
        card = "#aqua-card-" <> member
        state = card <> ~s( [data-test="member-state"])
        settled(fn -> has_element?(view, state, "Ready") end, "ready")

        # Made, the form is closed, and its row names its harness and its
        # model, by the name the listing gives it ("Opus" for the id "opus").
        refute has_element?(view, new)
        assert has_element?(view, new <> "-open", "New crew member")
        assert words(view, card <> ~s( [data-test="runs-on"])) == ["#{title} · Opus"]

        refute has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))

        # Chosen for Aqua: nothing is asked, and Aqua's grant is what it was.
        actor = Sanctum.Context.actor(ctx)
        granted = aqua_grant!(actor)
        # Revoked, Aqua holds no grant at all; standing, the one the fill made.
        assert granted == [] == (grant == :revoked)

        view
        |> element(card <> ~s( [data-test="run-aqua-on"]), "Run Aqua on #{member}")
        |> render_click()

        runs_on = "Runs on #{member} · #{title} · Opus"

        settled(
          fn -> words(view, ~s(#aqua-header [data-test="aqua-runs-on"])) == [runs_on] end,
          "Aqua on #{member}"
        )

        if grant == :revoked do
          line = ~s(#aqua-may-use [data-test="aqua-grant-held"])
          settled(fn -> has_element?(view, line) end, "Aqua's grant asked")
          refute has_element?(view, ~s(#aqua-header [data-test="aqua-state"]), "Ready")

          assert has_element?(
                   view,
                   line <> ~s( [data-test="aqua-grant"]),
                   "You have not granted yet what Aqua and its crew members may use."
                 )

          refute has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))
          assert aqua_grant!(actor) == granted
          view |> element(line <> " button[phx-click=open_consent]", "Grant") |> render_click()
          assert has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))
          view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()
        end

        settled(
          fn -> has_element?(view, ~s(#aqua-header [data-test="aqua-state"]), "Ready") end,
          "Aqua seated"
        )

        assert has_element?(
                 view,
                 card <> ~s( [data-test="aqua-runs-here"]),
                 "Aqua runs on #{member}"
               )

        refute has_element?(view, ~s(#aqua-may-use [data-test="aqua-grant-held"]))
        refute has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))
        if grant == :standing, do: assert(aqua_grant!(actor) == granted)

        # Aqua answers, its turn on the program the member names.
        person = %{ctx | origin: :interactive}
        {:ok, thread} = Arca.Test.Days.thread(actor)

        assert {:ok, %{accepted: true, admitted: :turn, turn_id: turn_id}} =
                 Aqua.Runner.send_message(person, thread.id, "@aqua hello")

        answers!(fake, row, "Hello from Claude Code.", fn ->
          match?({:ok, %{status: "completed"}}, Aqua.Tape.turn(ctx, turn_id))
        end)

        assert ["Hello from Claude Code."] =
                 for(
                   %{turn_id: ^turn_id, author: "aqua", kind: "text", content: said} <-
                     Arca.ThreadStorage.messages(actor, thread.id),
                   do: said
                 )

        Cyfr.Test.Sandbox.end_views()
      end
    end

    # As many members run on one harness or key as the person makes, each
    # under the name they gave it; CYFR names none after what it runs on.
    test "two members made on one key run on it under the names the person gave them",
         %{conn: conn, ctx: ctx} do
      :ok = open_brain!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")

      for name <- ["Opus", "Sonnet"] do
        assert make!(view, "#aqua-new-member", name, "reagent:openai", "open-1") =~
                 "Made #{name}."

        assert {:ok, %{"title" => ^name, "brain_ref" => "r:local.openai"}} = get_agent(ctx, name)
      end

      assert {:error, _} = get_agent(ctx, "openai")

      # New crew member opens the form again for a third, and a name a
      # member holds is refused as a member that exists.
      assert make!(view, "#aqua-new-member", "Opus", "reagent:openai", "open-1") =~
               "Make failed: Crew member &#39;Opus&#39; already exists"

      {view, _html} = mount_athanor(conn, "/aqua")

      for name <- ["Opus", "Sonnet"],
          do: assert(words(view, "#aqua-card-#{name} [data-test=runs-on]") == ["openai · open-1"])

      Cyfr.Test.Sandbox.end_views()
    end

    # A key's options are what its `describe` declares for the model
    # picked in the form, read as a card reads a brain's options: none
    # before a model is picked, none for a model that declares none, every
    # one it declares for one that does, and Make writes each one chosen,
    # cast to its kind, as it does for a program.
    test "the form offers every option a key declares for the model picked, and Make writes " <>
           "the ones chosen",
         %{conn: conn, ctx: ctx} do
      described_open!(ctx, %{
        "open-1" => [
          %{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]},
          %{"name" => "budget", "kind" => "integer", "default" => 4}
        ],
        "open-2" => []
      })

      new = "#aqua-new-member"
      effort = new <> ~s( select[name="options[effort]"])
      budget = new <> ~s( input[name="options[budget]"][type="number"])
      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, new, "Opus", "reagent:openai")
      refute has_element?(view, effort)
      # A key has no access to choose.
      refute has_element?(view, new <> ~s( [name="options[access]"]))

      pick = %{"name" => "Opus", "brain" => "reagent:openai"}
      view |> form(new, Map.put(pick, "model", "open-1")) |> render_change()
      settled(fn -> has_element?(view, effort) end, "the model's options")
      assert texts(view, effort <> " option") == ["default", "low", "high"]
      assert has_element?(view, budget <> ~s|[placeholder="default (4)"]|)
      assert has_element?(view, new <> ~s( option[value="open-1"][selected]))

      view |> form(new, Map.put(pick, "model", "open-2")) |> render_change()
      settled(fn -> not has_element?(view, effort) end, "no options for open-2")
      refute has_element?(view, budget)

      view |> form(new, Map.put(pick, "model", "open-1")) |> render_change()
      settled(fn -> has_element?(view, effort) end, "open-1's options again")

      view
      |> form(new, Map.merge(pick, %{"options" => %{"effort" => "high", "budget" => "9"}}))
      |> render_submit()

      assert {:ok,
              %{
                "brain_ref" => "r:local.openai",
                "model" => "open-1",
                "options" => %{"effort" => "high", "budget" => 9}
              }} = get_agent(ctx, "Opus")

      Cyfr.Test.Sandbox.end_views()
    end

    # Access as a choice shown only for two or more is a harness's: a key
    # that declares an option of that name has it shown in the member's
    # editor as any other option it declares.
    test "a key's own option named access shows in the member's editor", %{conn: conn, ctx: ctx} do
      described_open!(ctx, %{
        "open-1" => [%{"name" => "access", "kind" => "enum", "values" => ["local-only", "wide"]}]
      })

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "brain_ref" => "r:local.openai",
          "model" => "open-1",
          "options" => %{"access" => "local-only"}
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      access = "#aqua-card-mine-option-access"
      edit!(view, "mine")
      settled(fn -> has_element?(view, access) end, "the key's options")
      assert [{"local-only", _shown}] = choices(view, access <> " option[selected]")
      Cyfr.Test.Sandbox.end_views()
    end

    # As a browser drives the form: each field's change is sent with the
    # form as it stands, and Make sends the form with nothing added. What
    # the form holds survives each render (a field the page did not show
    # again would be sent empty), so the member made is what was chosen.
    test "the form driven as a browser does, a change for each field and then Make, makes the " <>
           "member chosen",
         %{conn: conn, ctx: ctx} do
      described_open!(ctx, %{
        "open-1" => [],
        "open-2" => [
          %{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]},
          %{"name" => "budget", "kind" => "integer"}
        ]
      })

      new = "#aqua-new-member"
      {view, _html} = mount_athanor(conn, "/aqua")

      new_member!(view, new)

      settled(
        fn -> has_element?(view, new <> ~s( option[value="reagent:openai"])) end,
        "the key offered"
      )

      change = fn field -> view |> form(new, field) |> render_change() end
      change.(%{"name" => "Sonnet"})
      change.(%{"description" => "Quick edits"})
      change.(%{"brain" => "reagent:openai"})
      change.(%{"model" => "open-2"})
      settled(fn -> has_element?(view, new <> ~s( [name="options[effort]"])) end, "the options")
      change.(%{"options" => %{"effort" => "low"}})
      change.(%{"options" => %{"budget" => "7"}})
      change.(%{"avoid" => "Long jobs"})

      # The form holds what was entered.
      assert has_element?(view, new <> ~s( input[name="name"][value="Sonnet"]))
      assert has_element?(view, new <> ~s( option[value="reagent:openai"][selected]))
      assert has_element?(view, new <> ~s( option[value="open-2"][selected]))

      assert has_element?(
               view,
               new <> ~s( [name="options[effort]"] option[value="low"][selected])
             )

      assert has_element?(view, new <> ~s( input[name="options[budget]"][value="7"]))
      assert has_element?(view, new <> ~s( input[name="description"][value="Quick edits"]))

      assert view |> form(new) |> render_submit() =~ "Made Sonnet."

      assert {:ok,
              %{
                "title" => "Sonnet",
                "brain_ref" => "r:local.openai",
                "model" => "open-2",
                "description" => "Quick edits",
                "avoid" => "Long jobs",
                "options" => %{"effort" => "low", "budget" => 7}
              }} = get_agent(ctx, "Sonnet")

      # Made, the form closes; opened again, another harness or key lists
      # other models and options: choosing one drops the model and the
      # options chosen on the last.
      refute has_element?(view, new)
      new_member!(view, new)
      change.(%{"name" => "Haiku"})
      change.(%{"brain" => "reagent:openai"})
      change.(%{"model" => "open-2"})
      settled(fn -> has_element?(view, new <> ~s( [name="options[effort]"])) end, "the options")
      change.(%{"options" => %{"effort" => "high"}})
      change.(%{"brain" => ""})
      refute has_element?(view, new <> ~s( select[name="model"]))
      change.(%{"brain" => "reagent:openai"})
      refute has_element?(view, new <> ~s( option[value="open-2"][selected]))
      refute has_element?(view, new <> ~s( [name="options[effort]"]))
      assert has_element?(view, new <> ~s( input[name="name"][value="Haiku"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # Make writes an option only if the model it names offers it: one left
    # from the model picked before, sent with another that offers none
    # (or whose options have not answered yet), writes nothing, says to
    # choose again, and the form then shows that model's own choices.
    test "Make refuses an effort the model it names does not offer, and writes the member " <>
           "once chosen again",
         %{conn: conn, ctx: ctx} do
      described_open!(ctx, %{
        "open-1" => [%{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]}],
        "open-2" => []
      })

      new = "#aqua-new-member"
      effort = new <> ~s( select[name="options[effort]"])
      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, new, "Opus", "reagent:openai")
      pick = %{"name" => "Opus", "brain" => "reagent:openai"}

      view |> form(new, Map.put(pick, "model", "open-1")) |> render_change()
      settled(fn -> has_element?(view, effort) end, "open-1's efforts")

      # Switched to open-2 as Make is pressed, open-1's effort still chosen.
      html =
        view
        |> with_target("#aqua-agents")
        |> render_submit(
          "make_member",
          Map.merge(pick, %{"model" => "open-2", "options" => %{"effort" => "high"}})
        )

      assert html =~ "That program or key does not offer what was chosen — choose again."
      refute html =~ "Made "
      assert {:error, _} = get_agent(ctx, "Opus")
      assert has_element?(view, new <> ~s( option[value="open-2"][selected]))
      assert has_element?(view, new <> ~s( input[name="name"][value="Opus"]))
      settled(fn -> not has_element?(view, effort) end, "open-2's own choices")

      view |> form(new, Map.put(pick, "model", "open-2")) |> render_submit()

      assert {:ok,
              %{
                "brain_ref" => "r:local.openai",
                "model" => "open-2",
                "options" => options
              }} =
               get_agent(ctx, "Opus")

      assert options == %{}
      Cyfr.Test.Sandbox.end_views()
    end

    # A member's editor names the program or key it runs on as a field of
    # its own. Another chosen there is asked for its list and writes
    # nothing; the model picked of it moves the member in one write, and
    # an option that model does not list is taken off in the same write.
    test "a card names the member's harness or key and moves it to another, whose models and " <>
           "options it then offers",
         %{conn: conn, ctx: ctx, athanor: athanor} do
      Cyfr.Test.SeedBundle.lay!(~w(files http))
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
      :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Compendium.AquaPath.soul_file())
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Compendium.AgentIndex.sync(ctx)
      {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)

      described_open!(ctx, %{
        "open-1" => [
          %{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]},
          %{"name" => "budget", "kind" => "integer"}
        ],
        "open-2" => []
      })

      fake = backends!()
      %{name: program, title: title} = Opus.Programs.Definition.brain("claude-code")
      row = brain_row!(ctx, program)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "Opus",
          "title" => "Opus",
          "brain_ref" => "r:local.openai",
          "model" => "open-1",
          "options" => %{"effort" => "high", "budget" => 9}
        })

      field = "#aqua-card-Opus-harness"
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "Opus")

      settled(
        fn -> has_element?(view, field <> ~s( option[value="program:#{program}"])) end,
        "the program offered"
      )

      assert has_element?(view, field, "Program or key")

      assert choices(view, field <> " option") == [
               {"program:" <> program, title},
               {"reagent:openai", "openai"}
             ]

      assert choices(view, field <> " option[selected]") == [{"reagent:openai", "openai"}]

      assert model_choices(view, "Opus") == [
               {"openai::open-1", "open-1"},
               {"openai::open-2", "open-2"}
             ]

      # The program chosen is asked, and nothing is written.
      unmoved = get_agent(ctx, "Opus")
      view |> form(field, %{"harness" => "program:" <> program}) |> render_change()
      assert get_agent(ctx, "Opus") == unmoved

      lists!(fake, row, fn ->
        has_element?(view, ~s(#aqua-card-Opus-model option[value="opus"]))
      end)

      assert model_choices(view, "Opus") == [
               {"-", "Choose a model"},
               {"", "The program's default"},
               {"default", "Default (recommended)"},
               {"opus", "Opus"},
               {"haiku", "Haiku"}
             ]

      assert has_element?(view, field <> ~s( option[value="program:#{program}"][selected]))

      # Its model picked: moved, the effort that model takes too is kept,
      # and the option it does not list is taken off.
      model!(view, "Opus", "opus")

      assert {:ok,
              %{
                "program" => ^program,
                "brain_ref" => nil,
                "model" => "opus",
                "options" => %{"effort" => "high"} = options
              }} = get_agent(ctx, "Opus")

      assert options == %{"effort" => "high"}

      settled(
        fn -> has_element?(view, ~s(#aqua-card-Opus-option-effort option[value="low"])) end,
        "the card on the program"
      )

      refute has_element?(view, "#aqua-card-Opus-access")

      assert model_choices(view, "Opus") == [
               {"", "The program's default"},
               {"default", "Default (recommended)"},
               {"opus", "Opus"},
               {"haiku", "Haiku"}
             ]

      assert texts(view, "#aqua-card-Opus-option-effort option") ==
               ["default", "low", "high", "max"]

      # Back to the key: nothing is written until its model is picked.
      moved = get_agent(ctx, "Opus")
      view |> form(field, %{"harness" => "reagent:openai"}) |> render_change()
      assert get_agent(ctx, "Opus") == moved
      assert has_element?(view, field <> ~s( option[value="reagent:openai"][selected]))

      assert model_choices(view, "Opus") == [
               {"-", "Choose a model"},
               {"openai::open-1", "open-1"},
               {"openai::open-2", "open-2"}
             ]

      refute has_element?(view, "#aqua-card-Opus-access")
      model!(view, "Opus", "openai::open-1")

      assert {:ok,
              %{
                "program" => nil,
                "brain_ref" => "r:local.openai",
                "model" => "open-1",
                "options" => options
              }} = get_agent(ctx, "Opus")

      assert options == %{"effort" => "high"}

      # A member whose file holds no model.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "Opus", "model" => nil})

      send(view.pid, {:refresh, :agents})

      settled(
        fn -> has_element?(view, ~s(#aqua-card-Opus [data-test="needs-model"])) end,
        "no model"
      )

      # A key has no default model: with none chosen the member is not
      # ready, its row says a model is to be chosen and names it so.
      unchosen = Prima.Refusal.message({:crew_unready, "Opus", :no_model})
      assert unchosen == "Opus has no model chosen yet — choose one on its card on the Aqua page"
      state = ~s(#aqua-card-Opus [data-test="member-state"])
      assert has_element?(view, ~s(#aqua-card-Opus [data-test="needs-model"]), unchosen)
      assert has_element?(view, state, "Not ready")

      assert words(view, ~s(#aqua-card-Opus [data-test="runs-on"])) == [
               "openai · no model chosen yet"
             ]

      # Aqua on that member has no model to answer with, and its thread
      # says so, with the way to the Aqua page.
      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => "Opus"})

      {:ok, pane, _html} =
        live_isolated(conn, PrismWeb.ThreadPaneLive,
          session: view_session(%{"athanor_id" => athanor.id})
        )

      settled(
        fn ->
          has_element?(pane, ~s(a[data-test="model-connect"]), "Connect one on your Aqua page.")
        end,
        "the pane's line"
      )

      # A model chosen, it is ready.
      view
      |> element("#aqua-card-Opus-model")
      |> render_change(%{"name" => "Opus", "value" => "openai::open-2"})

      # open-2 takes no effort.
      assert {:ok, %{"model" => "open-2", "options" => left}} = get_agent(ctx, "Opus")
      assert left == %{}

      settled(fn -> has_element?(view, state, "Ready") end, "ready again")
      refute has_element?(view, ~s(#aqua-card-Opus [data-test="needs-model"]))
      assert words(view, ~s(#aqua-card-Opus [data-test="runs-on"])) == ["openai · open-2"]

      # One not connected here writes nothing.
      before = get_agent(ctx, "Opus")

      assert view
             |> with_target("#aqua-agents")
             |> render_change("editor_set_harness", %{
               "name" => "Opus",
               "harness" => "program:openai-codex"
             }) =~ "That program or key is not connected here."

      assert get_agent(ctx, "Opus") == before
      Cyfr.Test.Sandbox.end_views()
    end

    # The model catalogue is kept a minute, so a key it still lists may
    # no longer be connected: the form offers only a key the setup reads
    # as connected, and Make reads that again, so a page that still shows
    # the key makes nothing and says why.
    test "Make on a key no longer connected makes nothing", %{conn: conn, ctx: ctx} do
      :ok = open_brain!(ctx)
      form = "#aqua-new-member"
      on_exit(fn -> Cyfr.Test.AquaTool.call(ctx, %{"action" => "delete", "name" => "Late"}) end)

      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, form, "Late", "reagent:openai")
      {:ok, %{revoked: [_ | _]}} = Sanctum.Consent.revoke_source(ctx, "r:local.openai")

      assert view
             |> form(form, %{"name" => "Late", "brain" => "reagent:openai", "model" => "open-1"})
             |> render_submit() =~ "That program or key is not connected here."

      assert {:error, _} = get_agent(ctx, "Late")

      # The refusal reads the setup again, and the key is offered no more.
      settled(
        fn -> not has_element?(view, ~s(option[value="reagent:openai"])) end,
        "the key withdrawn"
      )

      # A page opened now, the catalogue still listing the key's models,
      # does not offer it.
      {fresh, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(fresh, "#aqua-key-openai") end, "the keys read")
      assert {%{"openai" => ["open-1"]}, _refs} = picker(fresh)
      refute has_element?(fresh, ~s(option[value="reagent:openai"]))
      refute has_element?(fresh, form)
      refute has_element?(fresh, form <> "-open")
      Cyfr.Test.Sandbox.end_views()
    end

    test "a card moves no member to a key no longer connected", %{conn: conn, ctx: ctx} do
      :ok = open_brain!(ctx)
      field = "#aqua-card-Mover-harness"

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "Mover",
          "title" => "Mover",
          "brain_ref" => "r:local.openrouter"
        })

      on_exit(fn -> Cyfr.Test.AquaTool.call(ctx, %{"action" => "delete", "name" => "Mover"}) end)
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "Mover")

      settled(
        fn -> has_element?(view, field <> ~s( option[value="reagent:openai"])) end,
        "the card offers the key"
      )

      {:ok, %{revoked: [_ | _]}} = Sanctum.Consent.revoke_source(ctx, "r:local.openai")
      before = get_agent(ctx, "Mover")

      assert view |> form(field, %{"harness" => "reagent:openai"}) |> render_change() =~
               "That program or key is not connected here."

      assert get_agent(ctx, "Mover") == before

      settled(
        fn -> not has_element?(view, field <> ~s( option[value="reagent:openai"])) end,
        "the key withdrawn"
      )

      {fresh, _html} = mount_athanor(conn, "/aqua")
      edit!(fresh, "Mover")
      settled(fn -> has_element?(fresh, field) end, "the card read")
      assert {%{"openai" => ["open-1"]}, _refs} = picker(fresh)
      refute has_element?(fresh, ~s(option[value="reagent:openai"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # A person reads Aqua, crew member, harness, key and scroll: nothing
    # the Aqua page shows them, in its text or in a hint, a placeholder or
    # what one of its asks says, says "soul".
    test "nothing a person reads on the Aqua page says soul", %{conn: conn, ctx: ctx} do
      :ok = open_brain!(ctx)
      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")

      settled(
        fn ->
          has_element?(view, "#aqua-card-explorer") and has_element?(view, "#aqua-restore")
        end,
        "the page read"
      )

      page = view |> render() |> LazyHTML.from_fragment()

      hints =
        for attribute <- ~w(title placeholder aria-label alt),
            said <- LazyHTML.attribute(LazyHTML.query(page, "[#{attribute}]"), attribute),
            do: said

      # Each control that asks first, pressed: its card's words, the card
      # then closed with nothing done.
      asks =
        for button <- LazyHTML.query(page, ~s([phx-click^="ask_"])) do
          [attributes] = LazyHTML.attributes(button)

          pressed =
            for {name, value} <- attributes,
                name == "phx-click" or String.starts_with?(name, "phx-value-"),
                into: "",
                do: ~s([#{name}="#{value}"])

          view |> element(pressed) |> render_click()
          %{title: title, sentence: sentence, label: label} = ask_card(view)
          view |> element(~s(#system-layer [data-test="prompt-dismiss"])) |> render_click()
          Enum.join([title, sentence, label], "\n")
        end

      assert asks != []
      read = [LazyHTML.text(page) | hints ++ asks]

      assert read |> Enum.join("\n") |> String.contains?("Aqua")
      assert Enum.filter(read, &(&1 =~ ~r/soul/i)) == []
      Cyfr.Test.Sandbox.end_views()
    end

    # What the form makes, the person made: the member is the athanor's
    # own, and a restore of the shipped files keeps it as it is.
    test "a member made from the form is the athanor's own, and a restore keeps its file",
         %{conn: conn, ctx: ctx} do
      :ok = open_brain!(ctx)
      actor = Sanctum.Context.actor(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      make!(view, "#aqua-new-member", "Opus", "reagent:openai", "open-1")
      edit!(view, "Opus")
      settled(fn -> has_element?(view, "#aqua-card-Opus", "yours") end, "the made member's card")
      refute has_element?(view, "#aqua-card-Opus", "shipped")
      {:ok, bytes} = Arca.get(actor, Compendium.AquaPath.crew_file("Opus"))

      view |> element("#aqua-restore button[phx-click=ask_restore_shipped]") |> render_click()
      assert ask_card(view) == restore_shipped_ask()
      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result", "Kept (1)")
      assert render(view) =~ "aqua/crew/Opus.md"
      assert {:ok, ^bytes} = Arca.get(actor, Compendium.AquaPath.crew_file("Opus"))
      Cyfr.Test.Sandbox.end_views()
    end

    # The shipped API brains are the model reagents of Aqua's fixed list,
    # each a key row, and each program brain CYFR ships is one program row,
    # in the order CYFR ships them, which no key row reads the same name of.
    test "with the shipped brains installed, the page offers each API brain as a key row and " <>
           "each program brain CYFR ships as a program row, once each",
         %{conn: conn, ctx: ctx} do
      shipped = ~w(openai openrouter)
      Cyfr.Test.SeedBundle.lay!(shipped)
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Compendium.AgentIndex.sync(ctx)
      {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)

      {view, _html} = mount_athanor(conn, "/aqua")
      keys = for "aqua-key-" <> name <- row_ids(view, "#aqua-keys > div"), do: name

      programs =
        for "aqua-program-" <> name <- row_ids(view, ~s(#aqua-programs [id^="aqua-program-"])),
            do: name

      assert Enum.sort(keys) == Enum.sort(shipped)
      assert programs == Enum.map(Opus.Programs.Definition.brains(), & &1.name)
      assert keys -- programs == keys, "a program brain's name is no model reagent's beside it"
      Cyfr.Test.Sandbox.end_views()
    end

    # Each program brain CYFR ships is a program row, named by its title.
    # Not installed, its Set up opens the window for it; once its row
    # stands and its program's listing is refused, as a program with no
    # sign-in refuses it, its row offers its Sign in; once the listing
    # answers it is signed in, and a crew member's editor offers it as a
    # harness and then the models its program lists. Choosing it makes
    # that crew member name the program and no model reagent, and asks
    # nothing, since a member holds no consent of its own. Its access
    # saved, a move to a key takes the program away again, and the access
    # with it in the same write, so the member answers on the key's brain
    # once a model of the key's is chosen.
    for %{name: name, title: title, command: command} <- Opus.Programs.Definition.brains() do
      @tag brain: {name, title, command}
      test "the page offers #{name} as a program brain, sets it up, signs it in and makes it " <>
             "a crew member's harness; a move to a key takes it back",
           %{conn: conn, ctx: ctx, brain: {name, title, command}} do
        fake = backends!()
        publish_brain!(ctx, "openai", %{})
        grant!(ctx, "r:local.openai", %{bindings: []})
        remember_catalogue!(%{"openai" => ["open-1"]}, %{"openai" => "r:local.openai:0.1.0"})
        {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "create", "name" => "mine"})
        {:ok, before} = get_agent(ctx, "mine")
        assert before["program"] == nil

        {view, _html} = mount_athanor(conn, "/aqua")
        brain = "#aqua-program-" <> name
        offered = ~s(#aqua-card-mine-harness optgroup option[value="program:#{name}"])
        need = if name == "opencode", do: "free models, no sign-in needed", else: "your own plan"
        assert has_element?(view, brain <> ~s([data-state="program_missing"]), "Not installed")
        assert has_element?(view, brain, title)
        assert has_element?(view, brain, need)

        view |> element(brain <> ~s( [data-test="set-up"]), "Set up") |> render_click()
        assert has_element?(view, ~s(#set-up-window [data-test="set-up"]), "Set up #{title}")
        view |> element(~s(#set-up-window [data-test="set-up-close"])) |> render_click()

        # Its row stands: asked, Checking… until it answers, and offered.
        # Chosen on an editor it is asked again, and has no sign-in yet.
        row = program_row!(ctx, name, command)
        reread_setup(view)

        settled(
          fn -> has_element?(view, brain <> ~s([data-state="checking"]), "Checking…") end,
          "checking"
        )

        refute has_element?(view, brain <> ~s( [data-test="set-up"]))
        harness!(view, "mine", "program:#{name}")

        lists!(
          fake,
          row,
          fn -> has_element?(view, ~s(#aqua-card-mine [data-test="list-again"])) end,
          {:signed_out, @signed_out}
        )

        assert has_element?(view, brain <> ~s([data-state="signed_out"]), "Needs sign-in")
        assert has_element?(view, brain <> ~s( [data-test="sign-in"]), "Sign in")
        refute has_element?(view, offered)
        assert get_agent(ctx, "mine") == {:ok, before}

        # Signed in, as its account member says; OpenCode's driver names
        # none, so it needs no sign-in, and its row offers its check, the
        # step it has, never a Sign in.
        {answered, state} =
          if name == "opencode",
            do: {"installed", "No sign-in needed"},
            else: {"signed_in", "Ready"}

        listing = [
          %{"id" => "the-model", "name" => "The model", "efforts" => []},
          %{"id" => "other", "name" => "Other", "efforts" => []}
        ]

        view |> element(~s(#aqua-card-mine [data-test="list-again"])) |> render_click()

        lists!(
          fake,
          row,
          fn -> has_element?(view, brain <> ~s([data-state="#{answered}"])) end,
          listing
        )

        assert has_element?(view, brain <> ~s([data-state="#{answered}"]), state)
        refute has_element?(view, brain <> ~s( [data-test="sign-in"]))
        assert has_element?(view, brain <> ~s( [data-test="check"])) == (name == "opencode")
        assert choices(view, offered) == [{"program:#{name}", title}]
        assert get_agent(ctx, "mine") == {:ok, before}

        settled(
          fn ->
            model_choices(view, "mine") == [
              {"-", "Choose a model"},
              {"", "The program's default"},
              {"the-model", "The model"},
              {"other", "Other"}
            ]
          end,
          "the program's models on the card"
        )

        model!(view, "mine", "the-model")

        assert get_agent(ctx, "mine") ==
                 {:ok,
                  %{
                    before
                    | "program" => name,
                      "model" => "the-model",
                      "brain_ref" => nil
                  }}

        # A member holds no consent of its own: picking its brain asks nothing.
        _ = render(view)
        refute has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))

        # Its driver lists one access choice, which tells a person nothing:
        # the card shows none.
        refute has_element?(view, "#aqua-card-mine-access")

        # Saved elsewhere, the access is the member's own.
        [choice] = driver_access(command)

        {:ok, _} =
          Cyfr.Test.AquaTool.call(ctx, %{
            "action" => "update",
            "name" => "mine",
            "options_patch" => %{"access" => choice["id"]}
          })

        saved = %{"access" => choice["id"]}

        assert get_agent(ctx, "mine") ==
                 {:ok,
                  %{
                    before
                    | "program" => name,
                      "model" => "the-model",
                      "brain_ref" => nil,
                      "options" => saved
                  }}

        # A key is a model reagent: once its model is picked the program goes,
        # and so does the access, in the same write: an API brain has none
        # to choose.
        described!(ctx, "r:local.openai:0.1.0", %{"open-1" => []})
        on_program = get_agent(ctx, "mine")
        harness!(view, "mine", "reagent:openai")
        assert get_agent(ctx, "mine") == on_program
        model!(view, "mine", "openai::open-1")

        assert get_agent(ctx, "mine") ==
                 {:ok, %{before | "brain_ref" => "r:local.openai", "model" => "open-1"}}

        settled(fn -> not has_element?(view, "#aqua-card-mine-access") end, "no access")

        # And the member answers a post on its new brain.
        Cyfr.Test.Sandbox.end_views()
        answered_on_open!(ctx, "mine")
      end
    end

    # A move takes off only what the new harness does not list, applied to
    # the member's options as they stand when it lands: an option set
    # elsewhere since the page read them is kept.
    test "a move keeps an option set elsewhere since the page read it", %{conn: conn, ctx: ctx} do
      fake = backends!()
      claude = brain_row!(ctx, "claude-code")
      codex = brain_row!(ctx, "openai-codex")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "title" => "Mine",
          "program" => "claude-code",
          "model" => "opus",
          "options" => %{"effort" => "high", "access" => "default"}
        })

      {view, _html} = mount_athanor(conn, "/aqua")

      edit!(view, "mine")

      lists_each!(fake, [claude, codex], fn ->
        has_element?(view, ~s(#aqua-card-mine-harness option[value="program:openai-codex"])) and
          has_element?(view, ~s(#aqua-card-mine-option-effort option[value="low"]))
      end)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "mine",
          "options_patch" => %{"effort" => "low"}
        })

      harness!(view, "mine", "program:openai-codex")

      lists_each!(fake, [claude, codex], fn ->
        has_element?(view, ~s(#aqua-card-mine-model option[value="opus"]))
      end)

      model!(view, "mine", "opus")

      assert {:ok, %{"program" => "openai-codex", "model" => "opus", "options" => options}} =
               get_agent(ctx, "mine")

      assert options == %{"effort" => "low"}
      Cyfr.Test.Sandbox.end_views()
    end

    # What a model chosen takes off is held to the member's options as they stand
    # when it lands: a value saved elsewhere since the page read them, one
    # the new model does not list, goes, and the member answers on it.
    test "a model chosen takes off a value saved elsewhere since the page read it that the new " <>
           "model does not list",
         %{conn: conn, ctx: ctx} do
      publish_brain!(ctx, "openai", %{})
      grant!(ctx, "r:local.openai", %{bindings: []})

      remember_catalogue!(%{"openai" => ["open-1", "open-2"]}, %{
        "openai" => "r:local.openai:0.1.0"
      })

      described!(ctx, "r:local.openai:0.1.0", %{
        "open-1" => [%{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]}],
        "open-2" => [%{"name" => "effort", "kind" => "enum", "values" => ["low"]}]
      })

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "title" => "Mine",
          "brain_ref" => "r:local.openai",
          "model" => "open-1",
          "options" => %{"effort" => "low"}
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      pick = ~s(#aqua-card-mine-model option[value="openai::open-2"])
      edit!(view, "mine")
      settled(fn -> has_element?(view, pick) end, "the card's models")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "mine",
          "options_patch" => %{"effort" => "high"}
        })

      view |> form("#aqua-card-mine-model", %{"value" => "openai::open-2"}) |> render_change()

      assert {:ok,
              %{
                "brain_ref" => "r:local.openai",
                "model" => "open-2",
                "options" => options
              }} =
               get_agent(ctx, "mine")

      assert options == %{}
      Cyfr.Test.Sandbox.end_views()
      answered_on_open!(ctx, "mine")
    end

    # A model picked on a card names the card's whole brain: a card left
    # open on Claude Code while the member was moved to Codex elsewhere
    # puts the member back on Claude Code with the model picked, holding
    # only what Claude Code lists, and its next turn runs there.
    test "a model picked on a card left open on another program puts the member on the card's " <>
           "program",
         %{conn: conn, ctx: ctx} do
      Cyfr.Test.SeedBundle.lay!(~w(files http))
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
      :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Compendium.AquaPath.soul_file())
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Compendium.AgentIndex.sync(ctx)
      {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)

      fake = backends!()
      claude = brain_row!(ctx, "claude-code")
      codex = brain_row!(ctx, "openai-codex")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "title" => "Mine",
          "program" => "claude-code",
          "model" => "opus",
          "options" => %{"effort" => "high"}
        })

      {view, _html} = mount_athanor(conn, "/aqua")

      edit!(view, "mine")

      lists_each!(fake, [claude, codex], fn ->
        has_element?(view, ~s(#aqua-card-mine-model option[value="haiku"]))
      end)

      # The load's ask of Codex, one program to an ask, runs after the
      # editor's.
      loaded!(view, fake, [{claude, {:refused, "Not now."}}, {codex, {:refused, "Not now."}}])

      # Elsewhere: moved to Codex, with an effort and Codex's access saved.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "mine",
          "program" => "openai-codex",
          "model" => "gpt-6.1-sol",
          "options_patch" => %{"effort" => "low", "access" => "full-access"}
        })

      view |> form("#aqua-card-mine-model", %{"value" => "haiku"}) |> render_change()

      assert {:ok,
              %{
                "program" => "claude-code",
                "brain_ref" => nil,
                "model" => "haiku",
                "options" => options
              }} = get_agent(ctx, "mine")

      assert options == %{"effort" => "low"}
      Cyfr.Test.Sandbox.end_views()

      actor = Sanctum.Context.actor(ctx)
      {:ok, room} = Arca.Test.Days.thread(actor)
      {:ok, thread} = Aqua.Tape.crew_thread(ctx, room.id, "mine")

      turn_id = handed!(ctx, room, thread, "hello")

      answers!(fake, claude, "Hello from Claude Code.", fn ->
        match?({:ok, %{status: "completed"}}, Aqua.Tape.turn(ctx, turn_id))
      end)

      assert_received {:driver_start, %{"config" => config}}
      assert config == %{"model" => "haiku", "effort" => "low"}
    end

    # The program a card's pick names is the one its form showed, not the
    # page's copy of the member: a pick that lands after the card has
    # moved to an API brain still puts the member on that program, and
    # never leaves it with no brain.
    test "a model picked on a program's card lands after the card moved to an API brain " <>
           "and names the program its form showed",
         %{conn: conn, ctx: ctx} do
      Cyfr.Test.SeedBundle.lay!(~w(files http))
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
      :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Compendium.AquaPath.soul_file())
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Compendium.AgentIndex.sync(ctx)
      {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)
      open_brain!(ctx)

      fake = backends!()
      claude = brain_row!(ctx, "claude-code")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "title" => "Mine",
          "program" => "claude-code",
          "model" => "opus"
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      shown = ~s(#aqua-card-mine-model input[name="program"][value="claude-code"])

      edit!(view, "mine")

      lists_each!(fake, [claude], fn ->
        has_element?(view, ~s(#aqua-card-mine-model option[value="haiku"]))
      end)

      assert has_element?(view, shown)

      # The card moves to an API brain before the pick lands.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "mine",
          "program" => nil,
          "brain_ref" => "r:local.openai",
          "model" => "open-1"
        })

      send(view.pid, {:refresh, :agents})
      settled(fn -> not has_element?(view, shown) end, "the card on the API brain")

      # The pick the program's form sent, as it showed the card.
      view
      |> with_target("#aqua-agents")
      |> render_change("editor_set_model", %{
        "name" => "mine",
        "brain" => "program",
        "program" => "claude-code",
        "value" => "haiku"
      })

      assert {:ok, %{"program" => "claude-code", "brain_ref" => nil, "model" => "haiku"}} =
               get_agent(ctx, "mine")
    end

    # A program's pick that names no program, or names one that is no
    # text, changes nothing and leaves the page open.
    test "a program's model pick that names no program changes nothing", %{conn: conn, ctx: ctx} do
      open_brain!(ctx)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "title" => "Mine",
          "brain_ref" => "r:local.openai",
          "model" => "open-1"
        })

      {:ok, before} = get_agent(ctx, "mine")
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "mine")
      settled(fn -> has_element?(view, "#aqua-card-mine-model") end, "the card")

      for {program, value} <- [{"", ""}, {%{"a" => "b"}, "haiku"}] do
        view
        |> with_target("#aqua-agents")
        |> render_change("editor_set_model", %{
          "name" => "mine",
          "brain" => "program",
          "program" => program,
          "value" => value
        })

        assert has_element?(view, "#aqua-card-mine-model")
        assert get_agent(ctx, "mine") == {:ok, before}
      end
    end

    # Access is a choice only where a program's driver lists two or more:
    # with fewer, one tells a person nothing, so the form, the editor and
    # the closed card show none, a form that shows none sends none and the
    # member stores none, and the driver runs its first. A member's stored
    # access is kept through a write of another option.
    for {count, access} <- [
          {0, []},
          {1, [%{"id" => "default", "name" => "Default mode"}]},
          {2,
           [
             %{"id" => "default", "name" => "Default mode"},
             %{"id" => "plan", "name" => "Plan mode"}
           ]}
        ] do
      @tag access: access
      test "with #{count} access choices, Access shows only for two or more, and a stored " <>
             "access is kept",
           %{conn: conn, ctx: ctx, access: access} do
        fake = backends!()
        row = brain_row!(ctx, "claude-code")
        %{title: title} = Opus.Programs.Definition.brain("claude-code")
        listing = {:access, access}
        shown? = match?([_, _ | _], access)

        {:ok, _} =
          Cyfr.Test.AquaTool.call(ctx, %{
            "action" => "create",
            "name" => "Kept",
            "program" => "claude-code",
            "model" => "opus",
            "options" => %{"access" => "default"}
          })

        {view, _html} = mount_athanor(conn, "/aqua")
        new = "#aqua-new-member"
        choose!(view, new, "Made", "program:claude-code")

        lists!(
          fake,
          row,
          fn -> has_element?(view, new <> ~s( select[name="model"] option[value="opus"])) end,
          listing
        )

        view |> form(new, %{"model" => "opus"}) |> render_change()
        picker = new <> ~s( select[name="options[access]"])
        assert has_element?(view, new <> ~s( [name="options[access]"])) == shown?

        if shown? do
          refute has_element?(view, picker <> "[disabled]")

          assert choices(view, picker <> " option") == [
                   {"default", "Default mode"},
                   {"plan", "Plan mode"}
                 ]

          view |> form(new, %{"options" => %{"access" => "plan"}}) |> render_submit()
        else
          view |> form(new) |> render_submit()
        end

        assert {:ok, %{"program" => "claude-code", "model" => "opus", "options" => made}} =
                 get_agent(ctx, "Made")

        assert made == if(shown?, do: %{"access" => "plan"}, else: %{})

        # The rows name each one's program and model.
        settled(fn -> has_element?(view, "#aqua-card-Made") end, "Made's row")

        for member <- ["Made", "Kept"],
            do:
              assert(
                words(view, "#aqua-card-#{member} [data-test=runs-on]") == ["#{title} · Opus"]
              )

        # The editor offers it alike, the one stored chosen, and saves the
        # one picked, and a write of another option keeps the access stored.
        edit!(view, "Kept")

        lists!(
          fake,
          row,
          fn -> has_element?(view, ~s(#aqua-card-Kept-option-effort option[value="low"])) end,
          listing
        )

        assert has_element?(view, "#aqua-card-Kept-access") == shown?

        # Where it is a choice, the one picked in the editor is saved.
        if shown? do
          assert choices(view, "#aqua-card-Kept-access select:not([disabled]) option") == [
                   {"default", "Default mode"},
                   {"plan", "Plan mode"}
                 ]

          assert choices(view, "#aqua-card-Kept-access option[selected]") == [
                   {"default", "Default mode"}
                 ]

          view |> form("#aqua-card-Kept-access", %{"value" => "plan"}) |> render_change()
          assert {:ok, %{"options" => picked}} = get_agent(ctx, "Kept")
          assert picked == %{"access" => "plan"}
        end

        view |> form("#aqua-card-Kept-option-effort", %{"value" => "low"}) |> render_change()

        assert {:ok, %{"options" => kept}} = get_agent(ctx, "Kept")
        assert kept == %{"access" => if(shown?, do: "plan", else: "default"), "effort" => "low"}
        Cyfr.Test.Sandbox.end_views()
      end
    end

    # A member moved from one program brain to the other keeps each option
    # whose value the new program lists, and drops any other: the access
    # the first driver listed is none of the second's, so it goes, and the
    # member's turn on the second program starts with no access named,
    # taking that driver's first choice, and answers.
    for {from, to} <- [{"claude-code", "openai-codex"}, {"openai-codex", "claude-code"}] do
      @tag move: {from, to}
      test "a member moved from #{from} to #{to} drops the access #{to} does not list, and " <>
             "answers on #{to}",
           %{conn: conn, ctx: ctx, move: {from, to}} do
        # The crew's grant, as the fill mints it over a seed whose hands
        # Aqua's tools need are installed.
        Cyfr.Test.SeedBundle.lay!(~w(files http))
        :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)

        :ok =
          Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Compendium.AquaPath.soul_file())

        {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
        {:ok, _} = Compendium.AgentIndex.sync(ctx)
        {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)

        fake = backends!()
        from_row = brain_row!(ctx, from)
        to_row = brain_row!(ctx, to)
        [from_access] = driver_access(Arca.McpServerStorage.driver(from_row))

        {:ok, _} =
          Cyfr.Test.AquaTool.call(ctx, %{
            "action" => "create",
            "name" => "mine",
            "title" => "Mine",
            "program" => from,
            "model" => "opus",
            "options" => %{"effort" => "high", "access" => from_access["id"]}
          })

        {view, _html} = mount_athanor(conn, "/aqua")
        edit!(view, "mine")

        lists_each!(fake, [from_row, to_row], fn ->
          has_element?(view, ~s(#aqua-card-mine-harness option[value="program:#{to}"])) and
            has_element?(view, ~s(#aqua-card-mine-option-effort option[value="low"]))
        end)

        # Each driver lists one access choice, so neither card shows one.
        refute has_element?(view, "#aqua-card-mine-access")

        unmoved = get_agent(ctx, "mine")
        harness!(view, "mine", "program:#{to}")
        assert get_agent(ctx, "mine") == unmoved

        lists_each!(fake, [from_row, to_row], fn ->
          has_element?(view, ~s(#aqua-card-mine-model option[value="opus"]))
        end)

        # Its model chosen from the new program's listing, the effort stays.
        model!(view, "mine", "opus")

        assert {:ok,
                %{
                  "program" => ^to,
                  "model" => "opus",
                  "brain_ref" => nil,
                  "options" => options
                }} = get_agent(ctx, "mine")

        assert options == %{"effort" => "high"}

        refute has_element?(view, "#aqua-card-mine-access")

        Cyfr.Test.Sandbox.end_views()

        # A post to the member runs on the new program, which starts with
        # the effort kept and no access named.
        actor = Sanctum.Context.actor(ctx)
        {:ok, room} = Arca.Test.Days.thread(actor)
        {:ok, thread} = Aqua.Tape.crew_thread(ctx, room.id, "mine")

        turn_id = handed!(ctx, room, thread, "hello")

        answers!(fake, to_row, "Hello from #{to}.", fn ->
          match?({:ok, %{status: "completed"}}, Aqua.Tape.turn(ctx, turn_id))
        end)

        assert_received {:driver_start, %{"config" => config}}
        assert config == %{"model" => "opus", "effort" => "high"}

        assert ["Hello from #{to}."] ==
                 for(
                   %{turn_id: ^turn_id, sent_by: "mine", kind: "text", content: said} <-
                     Arca.ThreadStorage.messages(actor, thread.id),
                   do: said
                 )
      end
    end

    test "a key keeps its model containing the picker separator", %{conn: conn, ctx: ctx} do
      publish_brain!(ctx, "openai", %{})
      grant!(ctx, "r:local.openai", %{bindings: []})

      remember_catalogue!(
        %{"openai" => ["vendor::model"]},
        %{"openai" => "r:local.openai:0.1.0"}
      )

      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "create", "name" => "mine"})
      {:ok, before} = get_agent(ctx, "mine")

      {view, _html} = mount_athanor(conn, "/aqua")

      harness!(view, "mine", "reagent:openai")
      model!(view, "mine", "openai::vendor::model")

      assert get_agent(ctx, "mine") ==
               {:ok, %{before | "brain_ref" => "r:local.openai", "model" => "vendor::model"}}

      Cyfr.Test.Sandbox.end_views()
    end

    # Aqua answers with the brain, model and options of the crew member it
    # runs on: the crew's grant does not follow that member, so choosing
    # one asks nothing and grants nothing.
    test "choosing the crew member Aqua runs on asks nothing",
         %{conn: conn, ctx: ctx} do
      publish_brain!(ctx, "openai", %{})
      grant!(ctx, "r:local.openai", %{bindings: []})

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "mine",
          "title" => "Mine",
          "brain_ref" => "r:local.openai",
          "model" => "open-1"
        })

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      {view, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, ~s(#aqua-key-openai[data-state="ready"]))
      # Each member's row names the key and the model Aqua would run on.
      assert words(view, ~s(#aqua-card-mine [data-test="runs-on"])) == ["openai · open-1"]

      view
      |> element(~s(#aqua-card-mine [data-test="run-aqua-on"]), "Run Aqua on Mine")
      |> render_click()

      assert {:ok, %{"member" => "mine", "brain_ref" => "r:local.openai", "model" => "open-1"}} =
               get_agent(ctx, "aqua")

      _ = render(view)
      refute has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))

      # The page names who Aqua runs on, and Aqua has no model of its own.
      settled(
        fn -> has_element?(view, ~s(#aqua-card-mine [data-test="aqua-runs-here"]), "Mine") end,
        "Aqua on Mine"
      )

      assert words(view, ~s(#aqua-header [data-test="aqua-runs-on"])) == [
               "Runs on Mine · openai · open-1"
             ]

      refute has_element?(view, "#aqua-card-aqua-model")

      Cyfr.Test.Sandbox.end_views()
    end

    test "an unrelated reload does not re-enable Install while its fetch is running",
         %{conn: conn, ctx: ctx} do
      :ok = soul_names_missing_brain!(ctx)

      {view, _html} = mount_athanor(conn, "/aqua")

      # The section is told an install started, then reloaded for an
      # unrelated reason. A button re-enabled here invites a second
      # download of the same reagent.
      send_update_agents(view, installing: "r:local.openrouter")
      send_update_agents(view, load: true)

      assert has_element?(view, "button[phx-click=install_brain][disabled]")

      # The install that ends is the one named, and only then.
      send_update_agents(view, installed: "r:someone.else", said: {:info, "Installed."})
      assert has_element?(view, "button[phx-click=install_brain][disabled]")

      send_update_agents(view, installed: "r:local.openrouter", said: {:info, "Installed."})
      assert has_element?(view, "button[phx-click=install_brain]:not([disabled])")
    end

    test "a key bound from the page drops the kept catalogue, so the picker is read again",
         %{conn: conn, ctx: ctx} do
      athanor = seated_athanor()

      :ok =
        PrismWeb.ModelCatalog.remember(Cyfr.Test.Instances.a(), athanor.id, %{
          "models" => %{"openrouter" => ["kept-model-1"]},
          "refs" => %{"openrouter" => "r:local.openrouter"}
        })

      on_exit(fn -> PrismWeb.ModelCatalog.forget(Cyfr.Test.Instances.a(), athanor.id) end)

      # The page reads the kept catalogue. A key only the catalogue lists
      # is not a connected one, so no form offers it.
      :ok = member!(ctx, "explorer")
      publish_brain!(ctx, "openai", %{})
      {view, _html} = mount_athanor(conn, "/aqua")

      settled(
        fn -> elem(picker(view), 0) == %{"openrouter" => ["kept-model-1"]} end,
        "the kept catalogue read"
      )

      refute has_element?(view, ~s(option[value="reagent:openrouter"]))

      # The grant is asked in the page's system layer; confirmed there, the
      # page hears it.
      view |> element(~s(#aqua-key-openai [data-test="add-key"]), "Grant") |> render_click()
      assert has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))
      view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()

      # The row says the provider is asked, or already what it answered.
      Prima.Test.Wait.wait_until(
        fn -> has_element?(view, ~s(#aqua-key-openai [data-test="row-said"]), "openai") end,
        5_000,
        "the grant"
      )

      # The kept entry is gone: a load from here finds no hit to hand back,
      # whatever a fresh run answers.
      PrismWeb.ModelCatalog.load(ctx)
      refute_received {:list_models_result, _tag, {:ok, %{"models" => %{"openrouter" => _}}}}

      # The page's models call and this load's run both run beside the test;
      # each ends before it does.
      Cyfr.Test.Sandbox.end_views()
    end

    test "the prompt editor is a dialog with a sibling backdrop and an Escape of its own",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/aqua")
      refute has_element?(view, "#prompt-editor")

      view
      |> with_target("#aqua-agents")
      |> render_click("editor_edit_prompt", %{"name" => "aqua"})

      assert has_element?(view, "#prompt-editor textarea[name=content]")

      # A click into the textarea must not cancel: no cancel binding sits on
      # an ancestor of the content — the backdrop is a sibling, and Escape
      # is bound to the dialog's own root.
      refute has_element?(view, "#prompt-editor[phx-click]")
      refute has_element?(view, "#prompt-editor [phx-click-away]")
      assert has_element?(view, ~s(#prompt-editor[phx-keydown][phx-key="Escape"]))

      view |> element("#prompt-editor") |> render_keydown(%{"key" => "Escape"})
      refute has_element?(view, "#prompt-editor")
    end

    test "the prompt editor saves the soul's prompt it opened, and refuses to save over another " <>
           "member's edit made since",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/aqua")
      agents = with_target(view, "#aqua-agents")

      render_click(agents, "editor_edit_prompt", %{"name" => "aqua"})
      html = view |> form("#prompt-editor form", %{"content" => "# Mine"}) |> render_submit()

      refute html =~ "Save failed"
      assert {:ok, %{"content" => "# Mine"}} = get_agent(ctx, "aqua")
      refute has_element?(view, "#prompt-editor")

      render_click(agents, "editor_edit_prompt", %{"name" => "aqua"})
      assert has_element?(view, "#prompt-editor textarea[name=content]", "# Mine")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "content" => "# Theirs"
        })

      html = view |> form("#prompt-editor form", %{"content" => "# Again"}) |> render_submit()

      assert html =~ "The prompt changed since you opened it"
      assert {:ok, %{"content" => "# Theirs"}} = get_agent(ctx, "aqua")
      assert has_element?(view, "#prompt-editor textarea[name=content]")
    end

    # Nothing runs a prompt CYFR no longer shows: a crew file that still
    # holds one stands on the page as the sentence that says what to do.
    test "a crew member whose file still holds a prompt is shown as what to change, in place of its card",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "claude-code")

      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          Compendium.AquaPath.agent_file("explorer"),
          "---\ntitle: Explorer\n---\n\nYou are the explorer.\n"
        )

      {view, _html} = mount_athanor(conn, "/aqua")

      settled(fn -> has_element?(view, "#aqua-refused-explorer") end, "the explorer's sentence")

      assert has_element?(
               view,
               "#aqua-refused-explorer[data-test=crew-refused]",
               Compendium.AquaAgent.prompt_refused("explorer")
             )

      refute has_element?(view, "#aqua-card-explorer")
      assert has_element?(view, "#aqua-card-claude-code")
      Cyfr.Test.Sandbox.end_views()
    end

    # A box ticked offers the soul the tool, and every crew member with
    # it; cleared, it takes it off. The provider's own search is the
    # Search group's switch on the same list.
    test "a checkbox offers the soul a tool and takes it off again; a crew member holds none",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")
      {:ok, before} = get_agent(ctx, "aqua")
      refute "storage.write" in before["tools"]
      assert "native_search" in before["tools"]

      for {key, during, box, on} <- [
            {"storage.write", Enum.sort(["storage.write" | before["tools"]]),
             ~s(#aqua-may-use input[phx-click=editor_toggle_capability][phx-value-key="storage.write"]),
             "[checked]"},
            {"native_search", before["tools"] -- ["native_search"],
             "#aqua-may-use #aqua-group-search-switch", ~s([aria-checked="true"])}
          ] do
        ticked? = key in before["tools"]
        assert has_element?(view, box <> on) == ticked?

        view |> element(box) |> render_click()
        assert {:ok, %{before | "tools" => during}} == get_agent(ctx, "aqua")
        assert {:ok, %{"tools" => ^during}} = get_agent(ctx, "explorer")

        settled(
          fn -> has_element?(view, box <> on) == not ticked? end,
          "#{key}'s switch after the first click"
        )

        view |> element(box) |> render_click()
        assert {:ok, before} == get_agent(ctx, "aqua")

        settled(
          fn -> has_element?(view, box <> on) == ticked? end,
          "#{key}'s switch after the second click"
        )
      end

      # A crew member's own write is refused.
      html =
        view
        |> with_target("#aqua-agents")
        |> render_click("editor_toggle_capability", %{
          "name" => "explorer",
          "key" => "storage.list",
          "on" => "true"
        })

      assert html =~ "A crew member is offered the soul&#39;s tools and has none of its own"
      assert {:ok, before} == get_agent(ctx, "aqua")
    end

    # A soul whose file lists its tools under the retired `tool_policy`:
    # the section says what to change in place of every card, and the
    # rest of the page renders.
    test "a soul that still holds tool_policy says what to change in place of every card",
         %{conn: conn, ctx: ctx} do
      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          Compendium.AquaPath.soul_file(),
          "---\ntitle: Aqua\ntool_policy:\n  files.read: auto\n---\n\nsoul\n"
        )

      {view, _html} = mount_athanor(conn, "/aqua")

      assert texts(view, ~s([data-test="agents-unavailable"])) == [
               Prima.AgentRef.tool_policy_retired()
             ]

      refute has_element?(view, "[id^=aqua-card-]")
      refute has_element?(view, ~s(#aqua-new-member, [data-test="new-member-waits"]))
      refute render(view) =~ "own file is missing"
      assert has_element?(view, "#aqua-notes")
    end

    # The soul's list names one action an entry, so what the page shows is
    # what a turn is offered: a file that names a tool's actions as `tool.*`
    # is refused, and the section names the entry and says what to write.
    test "a soul whose tools list holds a wildcard names the entry in place of every card",
         %{conn: conn, ctx: ctx} do
      :ok =
        Arca.put(
          Sanctum.Context.actor(ctx),
          Compendium.AquaPath.soul_file(),
          "---\ntitle: Aqua\ntools:\n  - storage.*\n  - files.read\n---\n\nsoul\n"
        )

      {view, _html} = mount_athanor(conn, "/aqua")

      assert texts(view, ~s([data-test="agents-unavailable"])) == [
               Prima.AgentRef.tools_entry_invalid("storage.*")
             ]

      assert Prima.AgentRef.tools_entry_invalid("storage.*") =~ "`storage.*`"
      assert Prima.AgentRef.tools_entry_invalid("storage.*") =~ "list each action by name"
      refute has_element?(view, "[id^=aqua-card-]")
    end

    # Opening the page asks each program whose row stands once, and a
    # reload of its sections asks nothing more. Until it answers, the
    # member's row shows the stored model by its id while no name is known,
    # and Checking…, as the program's row does. A press opens the editor,
    # which asks again.
    test "opening the page asks each program once, and opening an editor asks again",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      home = Prima.Instance.Wire.encode_home(ctx.instance, row.id)
      :ok = member!(ctx, "claude-code")
      card = "#aqua-card-claude-code"

      {view, _html} = mount_athanor(conn, "/aqua")
      runs_on = card <> ~s( [data-test="runs-on"])
      settled(fn -> has_element?(view, runs_on) end, "the row")
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^home}, _fields}, 5_000
      reread_setup(view)
      send_update_agents(view, load: true)
      _ = render(view)
      refute_receive {:session, "open", _open, _fields}, 500

      assert words(view, runs_on) == ["Claude Code · opus"]
      refute has_element?(view, card <> "-model")
      assert has_element?(view, card <> ~s( [data-test="member-state"]), "Checking…")
      refute has_element?(view, card <> ~s( [data-test="program-signed-out"]))
      refute has_element?(view, card <> ~s( [data-test="run-aqua-on"][disabled]))

      assert has_element?(
               view,
               ~s(#aqua-program-claude-code[data-state="checking"]),
               "Checking…"
             )

      loaded!(view, fake, [{row, {:refused, "Not now."}}])

      edit!(view, "claude-code")
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^home}, _fields}, 5_000
      lists!(fake, row, fn -> has_element?(view, card <> ~s(-model option[value="haiku"])) end)

      # What was listed is known: a page opened later names the model by it
      # before its own ask answers.
      flush_sessions()
      {later, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> words(later, runs_on) == ["Claude Code · Opus"] end, "the name")
      loaded!(later, fake, [{row, {:refused, "Not now."}}])
      Cyfr.Test.Sandbox.end_views()
    end

    # A CYFR with no room is not a program signed out: the member stays as
    # it was, the form to make one stays, and the editor says there is no
    # room, with Try again, which asks again.
    test "a full CYFR keeps the member and the form, and reads nothing signed out",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      {:ok, before} = get_agent(ctx, "claude-code")
      card = "#aqua-card-claude-code"

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:refused, "Not now."}}])
      ScriptedBackends.refuse_once(fake, "open", "capacity")
      edit!(view, "claude-code")

      settled(
        fn ->
          has_element?(
            view,
            card <> ~s( [data-test="listing-failed"]),
            "could not start: no more programs, or no more of this program's sessions, may " <>
              "run on this CYFR at once. Stop one on the Programs page, or wait."
          )
        end,
        "no room said"
      )

      refute has_element?(view, card <> ~s( [data-test="sign-in"]))
      refute render(view) =~ "signed out"
      refute render(view) =~ "cannot be read right now"
      assert has_element?(view, ~s(#aqua-program-claude-code[data-state="not_checked"]))
      assert has_element?(view, "#aqua-new-member-open", "New crew member")
      assert get_agent(ctx, "claude-code") == {:ok, before}

      view |> element(card <> ~s( [data-test="list-again"])) |> render_click()
      lists!(fake, row, fn -> has_element?(view, card <> ~s(-model option[value="haiku"])) end)
      refute has_element?(view, card <> ~s( [data-test="listing-failed"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # Effort follows the model: each model takes efforts of its own, a
    # change of model clears one the new model does not list, and a model
    # with none disables Effort.
    test "a model change clears an effort the new model does not list", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      effort = "#aqua-card-claude-code-option-effort"

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "claude-code",
          "options_patch" => %{"effort" => "max", "access" => "default"}
        })

      listing = [
        %{"id" => "opus", "name" => "Opus", "efforts" => ["low", "high", "max"]},
        %{"id" => "sonnet", "name" => "Sonnet", "efforts" => ["low", "max"]},
        %{"id" => "haiku", "name" => "Haiku", "efforts" => []}
      ]

      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "claude-code")

      lists!(
        fake,
        row,
        fn -> has_element?(view, effort <> ~s( option[value="high"])) end,
        listing
      )

      assert texts(view, effort <> " option") == ["default", "low", "high", "max"]

      model!(view, "claude-code", "sonnet")

      assert {:ok,
              %{"model" => "sonnet", "options" => %{"effort" => "max", "access" => "default"}}} =
               get_agent(ctx, "claude-code")

      settled(fn -> texts(view, effort <> " option") == ["default", "low", "max"] end, "Sonnet's")

      model!(view, "claude-code", "haiku")
      assert {:ok, %{"model" => "haiku", "options" => options}} = get_agent(ctx, "claude-code")
      assert options == %{"access" => "default"}
      settled(fn -> has_element?(view, effort <> " select[disabled]") end, "Effort disabled")
      Cyfr.Test.Sandbox.end_views()
    end

    # A failed ask wipes nothing: the stored values stand, and an edit that
    # needs the list is refused with Try again.
    test "a failed ask keeps every stored value, and an edit that needs the list is refused",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      card = "#aqua-card-claude-code"

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "claude-code",
          "options_patch" => %{"effort" => "max", "access" => "default"}
        })

      {:ok, before} = get_agent(ctx, "claude-code")
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "claude-code")
      why = "Claude Code did not list its models: it did not answer in time."

      lists!(
        fake,
        row,
        fn -> has_element?(view, card <> ~s( [data-test="listing-failed"]), why) end,
        {:refused, why}
      )

      refute has_element?(view, card <> ~s( [data-test="program-signed-out"]))

      for {event, sent} <- [
            {"editor_set_model",
             %{"brain" => "program", "program" => "claude-code", "value" => "haiku"}},
            {"editor_set_option", %{"option" => "effort", "value" => "low"}}
          ] do
        assert view
               |> with_target("#aqua-agents")
               |> render_change(event, Map.put(sent, "name", "claude-code")) =~ "Try again"

        assert get_agent(ctx, "claude-code") == {:ok, before}
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # A program the form finds signed out is a step the form offers, not a
    # dead end: its Sign in opens the program's Set up, whose own terminal
    # stands in its window, and the form keeps what was entered.
    test "the form offers Sign in for a program it finds signed out, and opens its terminal",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      new = "#aqua-new-member"
      sign_in = ~s( [data-test="listing-sign-in"])

      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, new, "Maker", "program:claude-code")

      lists!(
        fake,
        row,
        fn -> has_element?(view, new <> sign_in) end,
        {:signed_out, @signed_out}
      )

      view |> element(new <> sign_in) |> render_click()
      assert has_element?(view, ~s(#set-up-window [data-test="set-up"]), "Set up Claude Code")
      sign_in_refused!(view, fake, row)
      own_terminal!(view)
      assert sign_in_terminal!(view)
      assert has_element?(view, new <> ~s( input[name="name"][value="Maker"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # Make takes a model its program lists and that model's effort alone.
    test "Make refuses a model the program does not list and an effort its model does not take",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      new = "#aqua-new-member"

      listing = [
        %{"id" => "opus", "name" => "Opus", "efforts" => ["high"]},
        %{"id" => "haiku", "name" => "Haiku", "efforts" => []}
      ]

      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, new, "Maker", "program:claude-code")
      lists!(fake, row, fn -> has_element?(view, new <> ~s( option[value="haiku"])) end, listing)

      pick = %{"name" => "Maker", "brain" => "program:claude-code"}

      for sent <- [
            %{"model" => "invented"},
            %{"model" => "haiku", "options" => %{"effort" => "high"}}
          ] do
        assert view
               |> with_target("#aqua-agents")
               |> render_submit("make_member", Map.merge(pick, sent)) =~
                 "does not offer what was chosen"

        assert {:error, _} = get_agent(ctx, "Maker")
      end

      view |> form(new, Map.put(pick, "model", "opus")) |> render_change()
      view |> form(new, %{"options" => %{"effort" => "high"}}) |> render_change()
      view |> form(new, %{"model" => "haiku"}) |> render_change()
      assert has_element?(view, new <> ~s( select[name="options[effort]"][disabled]))
      refute has_element?(view, new <> ~s( option[value="high"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # A write is decided on the member as it is stored when it lands: the
    # model and the effort are checked together and written together, so an
    # editor left open puts no effort of the last model on the next.
    test "an edit left open cannot put the previous model's effort on its successor",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      effort = "#aqua-card-claude-code-option-effort"
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "claude-code")

      listing = [
        %{"id" => "opus", "name" => "Opus", "efforts" => ["low", "max"]},
        %{"id" => "haiku", "name" => "Haiku", "efforts" => []}
      ]

      lists!(fake, row, fn -> has_element?(view, effort <> " option[value=max]") end, listing)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "claude-code",
          "model" => "haiku"
        })

      view |> form(effort, %{"value" => "max"}) |> render_change()
      {:ok, saved} = get_agent(ctx, "claude-code")
      assert {saved["model"], saved["options"]["effort"]} == {"haiku", nil}
      Cyfr.Test.Sandbox.end_views()
    end

    # A write needs the list this opening of the editor asked for and got.
    # An earlier opening's, a pending ask and a failed one authorize
    # nothing, however the pick reaches the page.
    test "only the list this opening asked for authorizes a write", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      card = "#aqua-card-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "claude-code")
      lists!(fake, row, fn -> has_element?(view, card <> "-model option[value=haiku]") end)
      view |> element(card <> "-done") |> render_click()
      {:ok, before} = get_agent(ctx, "claude-code")

      edit!(view, "claude-code")

      picks = [
        {"editor_set_model",
         %{"brain" => "program", "program" => "claude-code", "value" => "haiku"}},
        {"editor_set_option", %{"option" => "effort", "value" => "low"}}
      ]

      pick = fn {event, sent} ->
        html =
          view
          |> with_target("#aqua-agents")
          |> render_change(event, Map.put(sent, "name", "claude-code"))

        assert get_agent(ctx, "claude-code") == {:ok, before}
        assert html =~ "Try again"
      end

      # Pending, then refused.
      Enum.each(picks, pick)

      lists!(
        fake,
        row,
        fn -> has_element?(view, card <> " [data-test=listing-failed]") end,
        {:refused, "Could not list models"}
      )

      Enum.each(picks, pick)
      Cyfr.Test.Sandbox.end_views()
    end

    # Set up's terminal is one thing at a time: an ask already out is let
    # end, then the terminal opens before any other, and nothing is asked
    # until it ends, whatever is pressed meanwhile.
    test "Set up's terminal asks nothing beside it", %{conn: conn, ctx: ctx} do
      fake = backends!()
      claude = brain_row!(ctx, "claude-code")
      codex = brain_row!(ctx, "openai-codex")
      :ok = member!(ctx, "claude-code")
      :ok = member!(ctx, "openai-codex")
      card = "#aqua-card-claude-code"
      home = claude.id
      key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), home, claude.epoch, :account)
      :ok = Arca.Cache.put(key, :signed_out, 600_000)

      codex_card = "#aqua-card-openai-codex"
      codex_kept = Prima.Instance.Wire.encode_home(ctx.instance, codex.id)

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{claude, {:signed_out, @signed_out}}, {codex, {:refused, "Not now."}}])
      settled(fn -> has_element?(view, card <> " [data-test=sign-in]") end, "signed out")
      edit!(view, "openai-codex")

      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^codex_kept}, _fields},
                     5_000

      view |> element(card <> " [data-test=sign-in]") |> render_click()
      sign_in_refused!(view, fake, claude)
      own_terminal!(view)
      refute_receive {:session, "open", %{"mode" => "terminal"}, _fields}, 500

      screen = ~s(#set-up-window [id$="-screen"][data-session])
      lists!(fake, codex, fn -> has_element?(view, screen) end, {:refused, "Not now."})

      view |> element(codex_card <> ~s( [data-test="list-again"])) |> render_click()
      refute_receive {:session, "open", %{"mode" => "run"}, _fields}, 500
      assert has_element?(view, codex_card, "Asking OpenAI Codex…")

      ScriptedBackends.end_sessions(fake, home)

      lists_each!(fake, [claude, codex], fn ->
        has_element?(view, ~s(#aqua-program-claude-code[data-state="signed_in"])) and
          has_element?(view, ~s(#aqua-card-openai-codex-model option[value="haiku"]))
      end)

      Cyfr.Test.Sandbox.end_views()
    end

    # A listing whose task is lost ends as failed, with Try again, and the
    # next press is asked.
    test "a lost listing task fails its listing and leaves Try again", %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      card = "#aqua-card-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:refused, "Not now."}}])
      settled(fn -> has_element?(view, card <> "-edit") end, "the card")
      before = Process.list()
      edit!(view, "claude-code")
      home = row.id
      kept = Prima.Instance.Wire.encode_home(ctx.instance, home)
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}, 5_000

      assert [task] =
               for(
                 pid <- Process.list() -- before,
                 {:dictionary, held} <- [Process.info(pid, :dictionary)],
                 match?([page | _] when page == view.pid, held[:"$callers"]),
                 do: pid
               )

      # Lost alone, as a task lost after it let the page go is.
      :sys.replace_state(view.pid, fn state ->
        Process.unlink(task)
        state
      end)

      Cyfr.Test.Sandbox.kill_between_queries(task)

      settled(
        fn -> has_element?(view, card <> ~s( [data-test="listing-failed"]), "did not answer") end,
        "the lost listing said"
      )

      # The lost caller's holder ends with it and closes its session, which
      # no driver answered: the retry's is then the row's one session.
      assert_receive {:session, "close", %{"home_id" => ^kept}, _fields}, 5_000

      over = fn ->
        not Enum.any?(ScriptedBackends.sessions(fake, home), fn {_id, session} ->
          session.running
        end)
      end

      settled(over, "the lost caller's session ended")
      view |> element(card <> ~s( [data-test="list-again"])) |> render_click()
      lists!(fake, row, fn -> has_element?(view, card <> ~s(-model option[value="haiku"])) end)
      Cyfr.Test.Sandbox.end_views()
    end

    # A real sign-out reads on the member's row, and on Aqua when it runs
    # on that member, each with Sign in; a member signed out is not one
    # Aqua is put on. A page that only reads says it, and asks nothing.
    test "a known sign-out reads on the member and on Aqua on it, offers Sign in, and keeps " <>
           "Aqua off it",
         %{conn: conn, ctx: ctx} do
      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "member" => "claude-code"
        })

      key =
        Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), row.id, row.epoch, :account)

      :ok = Arca.Cache.put(key, :signed_out, 600_000)

      state = ~s(#aqua-card-claude-code [data-test="member-state"])
      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
      settled(fn -> has_element?(view, state, "Needs sign-in") end, "signed out")
      assert has_element?(view, ~s(#aqua-header [data-test="aqua-state"]), "Needs sign-in")

      for card <- ["#aqua-card-claude-code", "#aqua-card-aqua"] do
        assert has_element?(
                 view,
                 card <> ~s( [data-test="program-signed-out"]),
                 "Claude Code's program is signed out. Sign it in, or choose another."
               )

        assert has_element?(view, card <> ~s( [data-test="sign-in"]), "Sign in")
      end

      refute_receive {:session, "open", _open, _fields}, 500
      Cyfr.Test.Sandbox.end_views()

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})

      {view, _html} = mount_athanor(conn, "/aqua")
      loaded!(view, fake, [{row, {:signed_out, @signed_out}}])
      settled(fn -> has_element?(view, state, "Needs sign-in") end, "signed out")

      assert has_element?(
               view,
               ~s(#aqua-card-claude-code [data-test="run-aqua-on"][disabled]),
               "Run Aqua on Claude Code"
             )

      Cyfr.Test.Sandbox.end_views()
    end

    # A person reads what an action does, never the operation's id.
    test "a permission shows its action's declared title", %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/aqua")

      row =
        "#aqua-may-use label:has([phx-value-key='aqua.skill_create']) [data-test=aqua-entry-name]"

      labels =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(row)
        |> LazyHTML.text()
        |> String.trim()

      assert labels == Aqua.action_title("aqua", "skill_create")
      refute texts(view, "#aqua-may-use label") |> Enum.any?(&(&1 == "aqua.skill_create"))
    end

    # A brain's options are what its `describe` declares: the card offers
    # each by its kind and writes the value cast to that kind, and an empty
    # one takes the option off.
    test "a brain's declared options are edited on the card, each as its kind",
         %{conn: conn, ctx: ctx} do
      # No brain here is ready, so the page reads no options of its own;
      # the explorer's are given as a ready brain's `describe` declares
      # them, again after each write's re-read of the section.
      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "explorer")
      assert has_element?(view, "#aqua-card-explorer")
      refute has_element?(view, "[id$=-options]")

      declared = [
        %{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]},
        %{"name" => "budget", "kind" => "integer", "default" => 4}
      ]

      change = fn option, value ->
        send_update_agents(view, brain_options: %{"explorer" => declared})

        view
        |> element("#aqua-card-explorer-option-#{option}")
        |> render_change(%{"name" => "explorer", "option" => option, "value" => value})
      end

      send_update_agents(view, brain_options: %{"explorer" => declared})
      assert has_element?(view, "#aqua-card-explorer-options select[aria-label=effort]")

      assert has_element?(
               view,
               ~s{#aqua-card-explorer-options input[aria-label=budget][placeholder="default (4)"]}
             )

      for {option, value, want} <- [{"effort", "high", "high"}, {"budget", "8", 8}] do
        change.(option, value)
        assert {:ok, %{"options" => %{^option => ^want}}} = get_agent(ctx, "explorer")
      end

      change.("effort", "")
      assert {:ok, %{"options" => %{"budget" => 8} = options}} = get_agent(ctx, "explorer")
      refute Map.has_key?(options, "effort")

      # A value outside what the brain declares is refused on the page.
      assert change.("budget", "many") =~ "That option takes a whole number"
      assert {:ok, %{"options" => %{"budget" => 8}}} = get_agent(ctx, "explorer")
    end

    # Each page sends the one option it changed; neither writes back the
    # options it read, so two people editing different options of one
    # brain at once keep both.
    test "two pages editing different brain options at once keep both",
         %{conn: conn, ctx: ctx} do
      declared = [
        %{"name" => "effort", "kind" => "enum", "values" => ["low", "high"]},
        %{"name" => "budget", "kind" => "integer"}
      ]

      edits = [{"effort", "high"}, {"budget", "8"}]
      :ok = member!(ctx, "explorer")

      views =
        for _edit <- edits do
          {view, _html} = mount_athanor(conn, "/aqua")
          edit!(view, "explorer")
          assert has_element?(view, "#aqua-card-explorer")
          send_update_agents(view, brain_options: %{"explorer" => declared})
          view
        end

      views
      |> Enum.zip(edits)
      |> Enum.map(fn {view, {option, value}} ->
        Task.async(fn ->
          view
          |> element("#aqua-card-explorer-option-#{option}")
          |> render_change(%{"name" => "explorer", "option" => option, "value" => value})
        end)
      end)
      |> Task.await_many(30_000)

      assert {:ok, %{"options" => %{"effort" => "high", "budget" => 8}}} =
               get_agent(ctx, "explorer")
    end

    test "the capability matrix is the soul's alone, its destructive rows among it",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(view, ~s(#aqua-may-use input[phx-value-key="files.delete"]))
      edit!(view, "explorer")
      refute has_element?(view, ~s(#aqua-card-explorer input[phx-value-key="files.delete"]))
    end

    test "a tools edit lands on the list as it is now, not on the copy the page loaded",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/aqua")
      {:ok, %{"tools" => shipped}} = get_agent(ctx, "aqua")

      # Another member's edit, after this page read the soul.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["vault.list"]
        })

      # A toggle on the soul's card keeps it…
      view
      |> with_target("#aqua-agents")
      |> render_click("editor_toggle_capability", %{
        "name" => "aqua",
        "key" => "storage.write",
        "on" => "true"
      })

      want = Enum.sort(["storage.write", "vault.list" | shipped])
      assert {:ok, %{"tools" => ^want}} = get_agent(ctx, "aqua")

      # …and another, after yet another edit, keeps both.
      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["vault.get"]
        })

      view
      |> with_target("#aqua-agents")
      |> render_click("editor_toggle_capability", %{
        "name" => "aqua",
        "key" => "storage.write",
        "on" => "false"
      })

      want = Enum.sort(["vault.get", "vault.list" | shipped])
      assert {:ok, %{"tools" => ^want}} = get_agent(ctx, "aqua")
    end

    # The page's outcome: a program with no row is added once, installed,
    # signed in on the page its driver names with the code the person
    # pastes, and checked, all in the Set up window; its row then says
    # Ready with the plan its account answer named.
    test "Set up on a program with no row adds it once, installs it, shows the sign-in's page " <>
           "and takes its code, checks it, and the row says Ready with the plan",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      program = "#aqua-program-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")

      settled(
        fn -> has_element?(view, program <> ~s([data-state="program_missing"])) end,
        "a row"
      )

      view |> element(program <> ~s( [data-test="set-up"])) |> render_click()
      assert has_element?(view, "#set-up-window", "Set up Claude Code")

      view |> element(~s([data-test="set-up-install"])) |> render_click()
      confirmed!(ctx, "mcp_servers.create")
      assert [row] = rows(ctx, "claude-code")

      installed = fn ->
        has_element?(view, ~s(#set-up-install[data-done="true"])) and
          has_element?(view, program <> ~s( [data-test="sign-in"]))
      end

      drives!(fake, row, installed, %{
        "update" => &%{"t" => "updated", "id" => &1["id"], "after" => "2.1.339"},
        "models" => &listed(&1["id"], {:signed_out, @signed_out}, row)
      })

      assert has_element?(view, "#set-up-install", "2.1.339")

      page = "https://claude.ai/oauth/authorize?state=page-canary-41b7"
      view |> element(~s(#set-up-window [data-test="set-up-sign-in"])) |> render_click()

      drives!(fake, row, fn -> has_element?(view, "#set-up-code") end, %{
        "sign_in" =>
          &%{"t" => "signing_in", "id" => &1["id"], "way" => "link_code", "link" => page},
        "models" => &listed(&1["id"], {:signed_out, @signed_out}, row)
      })

      assert has_element?(view, ~s(#set-up-code a[href="#{page}"][rel="noopener noreferrer"]))
      assert has_element?(view, ~s(#set-up-code [data-test="set-up-open"]), "Open claude.ai")
      assert has_element?(view, ~s(#set-up-code input[name="code"]))

      view |> form("#set-up-code", %{"code" => "code-canary-9e2c"}) |> render_submit()
      assert has_element?(view, ~s(#set-up-code [data-test="set-up-finish"][disabled]))

      signed_in = fn id -> Map.put(listed(id, listing(), row), "plan", "Max") end

      drives!(
        fake,
        row,
        fn ->
          has_element?(view, ~s(#set-up-check[data-done="true"])) and
            has_element?(view, program, "Ready · Max") and idle?(view)
        end,
        %{
          "code" => &%{"t" => "accepted", "id" => &1["id"]},
          "models" => &signed_in.(&1["id"]),
          "check" => &%{"t" => "ready", "id" => &1["id"]}
        }
      )

      assert has_element?(view, "#set-up-sign-in", "Signed in · Max")
      assert has_element?(view, "#set-up-check", "Answered")
      assert has_element?(view, program <> ~s([data-state="signed_in"]))
      refute has_element?(view, program <> " button")
      assert [_one] = rows(ctx, "claude-code")
      Cyfr.Test.Sandbox.end_views()
    end

    # Closed half way, a program keeps its next step as its row's button:
    # installed and not signed in, Sign in, which opens the window at its
    # sign-in, started.
    test "Set up closed after the install leaves Sign in as the row's button, which opens the " <>
           "window at its sign-in",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      program = "#aqua-program-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")

      lists!(
        fake,
        row,
        fn -> has_element?(view, program <> ~s([data-state="signed_out"])) end,
        {:signed_out, @signed_out}
      )

      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      assert has_element?(view, ~s(#set-up-install[data-done="true"]))

      drives!(fake, row, fn -> has_element?(view, "#set-up-code") end, %{
        "sign_in" =>
          &%{
            "t" => "signing_in",
            "id" => &1["id"],
            "way" => "link_code",
            "link" => "https://claude.ai/oauth/authorize?state=s"
          }
      })

      view |> element(~s(#set-up-window button[phx-click="close"]), "Close") |> render_click()
      refute has_element?(view, "#set-up-window")
      assert has_element?(view, program <> ~s( [data-test="sign-in"]), "Sign in")
      Cyfr.Test.Sandbox.end_views()
    end

    # A program that signed in or answered here is installed, whatever ask
    # the page runs of it next: with that ask held, the window keeps its
    # install done, and its own terminal and Check again stay offered.
    test "after a sign-in, the window keeps its install done while the page asks the program " <>
           "again",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      program = "#aqua-program-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")

      lists!(
        fake,
        row,
        fn -> has_element?(view, program <> ~s([data-state="signed_out"])) end,
        {:signed_out, @signed_out}
      )

      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()

      drives!(fake, row, fn -> has_element?(view, "#set-up-code") end, %{
        "sign_in" =>
          &%{
            "t" => "signing_in",
            "id" => &1["id"],
            "way" => "link_code",
            "link" => "https://claude.ai/oauth/authorize?state=held"
          }
      })

      view |> form("#set-up-code", %{"code" => "a-code"}) |> render_submit()

      # The login's own listing answers; every later one is held.
      first_listing = fn command ->
        if Process.put(:listed_once, true), do: nil, else: listed(command["id"], listing(), row)
      end

      drives!(
        fake,
        row,
        fn ->
          has_element?(view, "#set-up-sign-in", "Signed in") and
            has_element?(view, ~s(#set-up-check[data-done="true"])) and not idle?(view)
        end,
        %{
          "code" => &%{"t" => "accepted", "id" => &1["id"]},
          "models" => first_listing,
          "check" => &%{"t" => "ready", "id" => &1["id"]}
        }
      )

      assert has_element?(view, ~s(#set-up-install[data-done="true"]))
      refute has_element?(view, ~s([data-test="set-up-install"]))
      assert has_element?(view, ~s{[data-test="set-up-terminal"]:not([disabled])})
      assert has_element?(view, ~s(#set-up-check button[phx-click="check"]), "Check again")
      refute idle?(view)

      drives!(fake, row, fn -> idle?(view) end, %{
        "models" => &listed(&1["id"], listing(), row)
      })

      Cyfr.Test.Sandbox.end_views()
    end

    # A sign-in's page whose host is not plain ASCII (a look-alike of the
    # vendor's) is not drawn, and a device code with nothing left once its
    # control and direction characters are taken out draws no box: each is
    # said as the window's own sentence.
    test "a sign-in page of a look-alike host and a device code of nothing are said, never drawn",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      program = "#aqua-program-claude-code"
      {view, _html} = mount_athanor(conn, "/aqua")

      lists!(
        fake,
        row,
        fn -> has_element?(view, program <> ~s([data-state="signed_out"])) end,
        {:signed_out, @signed_out}
      )

      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()

      drives!(fake, row, fn -> has_element?(view, ~s([data-test="set-up-said"])) end, %{
        "sign_in" =>
          &%{
            "t" => "signing_in",
            "id" => &1["id"],
            "way" => "link_code",
            "link" => "https://cl\u0430ude.ai/oauth/authorize?state=look-alike"
          }
      })

      assert has_element?(view, "#set-up-sign-in", "The sign-in named a page CYFR does not open.")
      refute has_element?(view, "#set-up-window a[href^='https://']")
      refute has_element?(view, "#set-up-code")

      view |> element(~s(#set-up-window [data-test="set-up-sign-in"])) |> render_click()

      drives!(
        fake,
        row,
        fn -> has_element?(view, "#set-up-sign-in", "could not be shown here") end,
        %{
          "sign_in" =>
            &%{
              "t" => "signing_in",
              "id" => &1["id"],
              "way" => "device_code",
              "link" => "https://claude.ai/device",
              "code" => "\u202E\u0007"
            }
        }
      )

      refute has_element?(view, ~s([data-test="set-up-device-code"]))
      ScriptedBackends.end_sessions(fake, row.id)
      Cyfr.Test.Sandbox.end_views()
    end

    # A program whose last check was not answered says so as its row's
    # state, in amber, never Ready above the check's sentence, and offers
    # Check.
    test "a program signed in whose last check was not answered says so as its row's state " <>
           "and offers Check",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      program = "#aqua-program-claude-code"
      key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), row.id, row.epoch, :checked)
      :ok = Arca.Cache.put(key, %{at: DateTime.utc_now(), ready: false}, 600_000)
      {view, _html} = mount_athanor(conn, "/aqua")

      lists!(fake, row, fn -> has_element?(view, program <> ~s([data-state="signed_in"])) end)

      assert has_element?(
               view,
               program <> ~s( [data-test="program-state"].text-amber-300),
               "Did not answer"
             )

      assert has_element?(
               view,
               program <> ~s( button[data-test="check"][phx-value-start="check"]),
               "Check"
             )

      refute has_element?(view, program, "Ready")
      Cyfr.Test.Sandbox.end_views()
    end

    # With no key rows, the key rows' place says so and links where a
    # model for a key is added, which "Use an API key instead" lands on.
    test "with no key rows, the key rows' place links the Compendium" do
      none = panel_html(%{providers: {:ok, []}}) |> LazyHTML.from_fragment()

      assert none
             |> LazyHTML.query(~s(#aqua-keys [data-test="no-keys"] a[href="/a/home/compendium"]))
             |> LazyHTML.text()
             |> String.trim() == "Add a model from the Compendium"

      unread = panel_html(%{providers: nil}) |> LazyHTML.from_fragment()
      assert unread |> LazyHTML.query(~s([data-test="no-keys"])) |> Enum.count() == 0
    end

    # The sign-in's page and its code reach the person and the login, and
    # nothing else: the link only as an escaped href with its host apart,
    # a device code in its own box with control and right-to-left
    # characters stripped, neither in the page's assigns, a log, a record
    # or a row once the sign-ins ended, one refused and one signed in; a
    # reload offers a new sign-in.
    test "a sign-in's link and code are drawn only where the person uses them and are kept in " <>
           "no assigns, log, request record, activity row or table once it ends",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      program = "#aqua-program-claude-code"
      page = "https://claude.ai/oauth/authorize?state=page-canary-c7a1"
      pasted = "code-canary-5f3d#state-canary-08e2"
      device = "WXYZ-1234"
      sent_device = "WXYZ\u202E-12\u000734"
      Prima.Test.Env.configure_logger(level: :debug)

      {{waiting, drawn_device, held_waiting, ended, assigns, line}, log} =
        with_log([level: :debug], fn ->
          {view, _html} = mount_athanor(conn, "/aqua")

          lists!(
            fake,
            row,
            fn -> has_element?(view, program <> ~s([data-state="signed_out"])) end,
            {:signed_out, @signed_out}
          )

          view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()

          drives!(fake, row, fn -> has_element?(view, "#set-up-code") end, %{
            "sign_in" =>
              &%{"t" => "signing_in", "id" => &1["id"], "way" => "link_code", "link" => page}
          })

          waiting = render(view)
          view |> form("#set-up-code", %{"code" => pasted}) |> render_submit()

          # The program refuses the pasted code: the sign-in ends, said,
          # and the window offers it again.
          {session, line} = sent!("code")

          ScriptedBackends.write_session(
            fake,
            session,
            Jason.encode!(%{"t" => "refused", "id" => line["id"], "reason" => "Wrong code."})
          )

          settled(fn -> has_element?(view, "#set-up-sign-in", "Wrong code.") end, "refused")

          # A device code with a right-to-left override and a control
          # character in it is drawn in its own labelled box, without them.
          view |> element(~s(#set-up-window [data-test="set-up-sign-in"])) |> render_click()

          drives!(
            fake,
            row,
            fn -> has_element?(view, ~s([data-test="set-up-device-code"])) end,
            %{
              "sign_in" =>
                &%{
                  "t" => "signing_in",
                  "id" => &1["id"],
                  "way" => "device_code",
                  "link" => "https://claude.ai/device",
                  "code" => sent_device
                }
            }
          )

          drawn_device = texts(view, ~s([data-test="set-up-device-code"] code))
          held_waiting = held(set_up_assigns(view))

          # Driven until the page asked the program again after the
          # sign-in and the check, and holds no ask.
          drives!(
            fake,
            row,
            fn ->
              has_element?(view, "#set-up-sign-in", "Signed in") and
                has_element?(view, ~s(#set-up-check[data-done="true"])) and
                has_element?(view, program <> ~s([data-state="signed_in"])) and idle?(view)
            end,
            %{
              "code" => &%{"t" => "accepted", "id" => &1["id"]},
              "models" => &listed(&1["id"], listing(), row),
              "check" => &%{"t" => "ready", "id" => &1["id"]}
            }
          )

          ended = render(view)
          assigns = held({:sys.get_state(view.pid).socket.assigns, set_up_assigns(view)})
          Cyfr.Test.Sandbox.end_views()
          {waiting, drawn_device, held_waiting, ended, assigns, line}
        end)

      assert drawn_device == [device]
      assert line["code"] == pasted

      {:ok, records} = Sanctum.RequestLog.list(ctx, tool: "mcp_servers")
      {:ok, decisions} = Sanctum.Decisions.list(ctx, [])

      for canary <- [page, pasted, device, sent_device] do
        assert ChatFixture.leaks(canary,
                 page: ended,
                 assigns: assigns,
                 log: log,
                 records: records,
                 decisions: decisions,
                 cache: Arca.Cache.match(:_)
               ) == [],
               canary
      end

      # The scan finds what is there: the page was drawn while the person
      # used it, the window held the device code while it was shown, and
      # the code reached the login.
      assert ChatFixture.leaks(page, page: waiting) == [{:term, :page}]
      assert ChatFixture.leaks(device, assigns: held_waiting) == [{:term, :assigns}]
      assert ChatFixture.leaks(pasted, driver: line) == [{:term, :driver}]

      # A reload offers a sign-in again, never the old code field.
      {view, _html} = mount_athanor(conn, "/aqua")

      lists!(
        fake,
        row,
        fn -> has_element?(view, program <> ~s( [data-test="sign-in"])) end,
        {:signed_out, @signed_out}
      )

      view |> element(program <> ~s( [data-test="sign-in"])) |> render_click()
      assert has_element?(view, "#set-up-sign-in", "Opening the sign-in…")
      refute has_element?(view, "#set-up-code")
      Cyfr.Test.Sandbox.end_views()
    end

    # P16: a program chosen in the member form while the page's load asks
    # it is listed once, the load's answer serving the choice, and the
    # models it listed last show while that ask runs.
    test "a program chosen while the load asks it is listed once, and its last list shows " <>
           "meanwhile",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      kept = Prima.Instance.Wire.encode_home(ctx.instance, row.id)

      listing = %{
        models: [%{id: "opus", name: "Opus (kept)", efforts: ["high"]}],
        access: [],
        default: nil,
        plan: nil
      }

      key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), row.id, row.epoch, :listing)
      :ok = Arca.Cache.put(key, listing, 600_000)

      {view, _html} = mount_athanor(conn, "/aqua")
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}, 5_000
      assert_receive {:session, "recv", %{"after" => 0}, _fields}, 5_000
      say(fake, row, hello(row))
      assert_receive {:session, "send", %{"lines" => [first]}, _fields}, 5_000
      assert %{"t" => "models", "id" => id} = Jason.decode!(first)

      view |> element("#aqua-new-member-open") |> render_click()

      view
      |> form("#aqua-new-member", %{"name" => "Opus", "brain" => "program:claude-code"})
      |> render_change()

      assert has_element?(
               view,
               ~s(#aqua-new-member select[name="model"] option[value="opus"]),
               "Opus (kept)"
             )

      say(fake, row, listed(id, listing(), row))

      settled(
        fn -> has_element?(view, ~s(#aqua-new-member option[value="haiku"])) end,
        "the load's list"
      )

      assert %{out: nil, waiting: []} = :sys.get_state(view.pid).socket.assigns
      refute_received {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}
      refute_received {:session, "send", _send, _fields}
      Cyfr.Test.Sandbox.end_views()
    end
  end

  describe "what Aqua may use" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
      {:ok, conn: conn, ctx: ctx}
    end

    # A turn runs execution.run as a launch (`Aqua.Launch`), not in a
    # running chain: the Execution group offers it, on as the soul ships
    # it, and switching it off takes it off the soul's list.
    test "the Execution group lists Run execution, on as the soul ships it, and switching it " <>
           "off is saved",
         %{conn: conn, ctx: ctx} do
      shipped_and_granted!(ctx)
      {:ok, %{"tools" => shipped} = before} = get_agent(ctx, "aqua")
      assert "execution.run" in shipped

      {view, _html} = mount_athanor(conn, "/aqua")
      group = "#aqua-group-family-execution"
      run = group <> ~s( [data-key="execution.run"])

      assert texts(view, run <> ~s( [data-test="aqua-entry-name"])) == ["Run execution"]
      assert {"execution.run", true} in entries(view, group)

      view |> element(entry_box(group, "execution.run")) |> render_click()
      assert {:ok, %{before | "tools" => shipped -- ["execution.run"]}} == get_agent(ctx, "aqua")

      settled(
        fn -> {"execution.run", false} in entries(view, group) end,
        "Run execution's switch off"
      )
    end

    # Each MCP server of the athanor is a group of its own: its tools, then
    # its resources and its prompts, off until the person switches them on
    # there, one entry or the whole group in one update; an entry that
    # cannot be handed says why, and a server that does not answer says so
    # once, its entries already on the list still there to switch off.
    test "each MCP server is a group of its own, its offerings off until switched on there",
         %{conn: conn, ctx: ctx} do
      # Aqua as setup leaves it: shipped, its grant given for the list it
      # ships with, which every switch here moves past.
      shipped_and_granted!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(
               view,
               ~s(#aqua-may-use [data-test="aqua-no-servers"] a[href$="/programs"]),
               "Programs"
             )

      Cyfr.Test.Sandbox.end_views()

      offering_server!(ctx, "docs", ~w(search fetch two__parts))
      offering_server!(ctx, "quiet", [], silent: true)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["quiet:ask"]
        })

      {:ok, %{"tools" => before}} = get_agent(ctx, "aqua")
      docs = "#aqua-group-server-docs"
      quiet = "#aqua-group-server-quiet"

      # Each server's name stands before it answers.
      {view, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, docs, "docs")
      assert has_element?(view, quiet, "quiet")
      render_async(view, 5_000)

      assert entries(view, docs) == [
               {"docs:fetch", false},
               {"docs:search", false},
               {"docs:two__parts", false},
               {"docs:@resources", false},
               {"docs:@prompts", false}
             ]

      assert has_element?(view, docs <> ~s( [data-key="docs:@resources"]), "Resources")
      assert has_element?(view, docs <> ~s( [data-key="docs:@prompts"]), "Prompts")
      assert has_element?(view, docs <> ~s(-switch[aria-checked="false"]))

      assert has_element?(view, quiet <> ~s([data-state="silent"]), "quiet did not answer")
      assert has_element?(view, quiet <> " button[phx-click=offerings_again]", "Ask again")
      assert entries(view, quiet) == [{"quiet:ask", true}]

      # One entry switched on writes the one list, and one whose name no
      # model can be given says why once the page has asked again.
      view |> element(entry_box(docs, "docs:two__parts")) |> render_click()
      assert {:ok, %{"tools" => with_one}} = get_agent(ctx, "aqua")
      assert with_one == Enum.sort(["docs:two__parts" | before])

      settled(
        fn ->
          render_async(view, 5_000)

          has_element?(
            view,
            docs <>
              ~s( [data-key="docs:two__parts"] [data-test="aqua-not-handed"][data-reason="name"])
          )
        end,
        "the reason a turn would give"
      )

      assert has_element?(view, docs <> ~s(-switch[aria-checked="mixed"]))

      # The group's switch adds the rest in one update, then takes them all
      # off in one more.
      everything = ~w(docs:@prompts docs:@resources docs:fetch docs:search docs:two__parts)
      updates = aqua_updates(ctx)
      view |> element(docs <> "-switch") |> render_click()
      assert {:ok, %{"tools" => all_on}} = get_agent(ctx, "aqua")
      assert all_on == Enum.sort(everything ++ before)
      settled(fn -> aqua_updates(ctx) == updates + 1 end, "one update")

      settled(
        fn -> has_element?(view, docs <> ~s(-switch[aria-checked="true"])) end,
        "the group on"
      )

      view |> element(docs <> "-switch") |> render_click()
      assert {:ok, %{"tools" => ^before}} = get_agent(ctx, "aqua")
      settled(fn -> aqua_updates(ctx) == updates + 2 end, "one more update")

      # The silent server's entry is still switched off from its group.
      view |> element(entry_box(quiet, "quiet:ask")) |> render_click()
      assert {:ok, %{"tools" => without}} = get_agent(ctx, "aqua")
      assert without == before -- ["quiet:ask"]
      Cyfr.Test.Sandbox.end_views()
    end

    # Aqua on a ready brain, its grant given: a switch moves what Aqua may
    # use past it, so the block says once that it is to give again, as
    # the next turn's start refuses until it is.
    test "a switch puts what Aqua may use past its grant, said once at the top of the block",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)

      {view, _html} = mount_athanor(conn, "/aqua")
      refute has_element?(view, ~s([data-test="aqua-grant"]))

      view |> element("#aqua-group-search-switch") |> render_click()

      settled(
        fn ->
          has_element?(
            view,
            ~s(#aqua-may-use [data-test="aqua-grant"][data-state="consent_stale"]),
            "What Aqua and its crew members may use changed since you granted it."
          )
        end,
        "the grant asked again"
      )

      assert has_element?(view, "#aqua-may-use button[phx-click=open_consent]", "Grant again")
      assert length(texts(view, ~s([data-test="aqua-grant"]))) == 1

      # What holds until then, beside it, held in view as the block scrolls.
      assert has_element?(
               view,
               ~s(#aqua-may-use [data-test="aqua-grant-held"] [data-test="aqua-grant-meanwhile"]),
               "Aqua and its crew members take no turn"
             )

      assert {:ok, :stale} =
               ctx
               |> Opus.authority_for(:default, Prima.AgentRef.soul_ref())
               |> elem(1)
               |> Aqua.ConsentStatus.classify_refusal()

      Cyfr.Test.Sandbox.end_views()
    end

    # The walk's path. A permission switched off and granted is refused, as
    # it should be. Switched on again, its switch says it is on and not in
    # the grant; the grant, opened again, opens its boxes unticked, as the
    # grant it replaces left them, and marks them not in the grant, with a
    # line saying that granting as it stands leaves them out. Granted as it
    # stands, the page names at once what the grant left out and how to add
    # it; given again with them ticked, the grant gives them back.
    test "a permission switched off and granted, then on, says it is not granted until it is " <>
           "ticked and granted",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)
      before = soul_authority!(ctx)
      schedule = schedule_actions(before)
      assert length(schedule) == 7
      assert Prima.Authority.Transition.tool_granted?(before, "schedule", "create")

      {view, _html} = mount_athanor(conn, "/aqua")
      group = "#aqua-group-family-schedule"

      view |> element(group <> "-switch") |> render_click()
      grant_as_it_opens!(view, ctx, "#aqua-may-use")
      refute Prima.Authority.Transition.tool_granted?(soul_authority!(ctx), "schedule", "create")

      view |> element(group <> "-switch") |> render_click()
      says_not_granted!(view, group, 7)

      open_grant!(view, "#aqua-may-use")
      assert Enum.sort(marked(view)) == unticked_on(schedule, "agent:local.aqua")

      assert texts(view, ~s(#system-layer-dialog [data-test="grant-leaves-out"])) == [
               "7 boxes marked not in your grant are still unticked: Grant as it stands " <>
                 "leaves them out."
             ]

      confirm_grant!(view, ctx)
      refute Prima.Authority.Transition.tool_granted?(soul_authority!(ctx), "schedule", "create")

      shown =
        schedule
        |> Enum.take(4)
        |> Enum.map_join(", ", &apply(Aqua, :action_title, String.split(&1, ".", parts: 2)))

      banner = ~s([id="aqua-consent-drift-agent:local.aqua"])

      settled(
        fn ->
          texts(view, banner <> " p") == [
            "Your grant for Aqua leaves out 7 actions it asks for (#{shown} and 3 more), " <>
              "so a call to one is refused. To allow them, press Grant again and tick the " <>
              "boxes marked not in your grant."
          ]
        end,
        "the banner naming what the grant left out"
      )

      refute render(view) =~ "consented to an older"
      says_not_granted!(view, group, 7)

      open_grant!(view, banner)
      assert Enum.sort(marked(view)) == unticked_on(schedule, "agent:local.aqua")
      tick_marked!(view)
      refute has_element?(view, ~s(#system-layer-dialog [data-test="grant-leaves-out"]))
      confirm_grant!(view, ctx)

      assert soul_authority!(ctx).resources == before.resources
      settled(fn -> not has_element?(view, banner) end, "nothing left out")
      settled(fn -> texts(view, group <> "-switch") == ["On"] end, "the switch on and granted")
      refute has_element?(view, group <> ~s( [data-test="aqua-not-granted"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # Files and Storage are hands: their actions run on the files
    # reagent, whose grant is their folders and actions. Both switches off
    # (Storage, partly on as Aqua ships, is pressed until it reads off)
    # take that reagent out of what Aqua uses. Both on again, they say
    # they are on and not all granted; the grant opens the reagent's
    # folders and actions unticked and marked; granted as it stands, the
    # page names the reagent; given again with every mark ticked, the
    # reagent holds what it held before.
    test "the Files switches off and granted, then on, name the reagent they run on until " <>
           "it is ticked and granted",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)
      before = soul_authority!(ctx)
      part = files_part!(ctx)
      storage = part.resources["storage"]
      assert storage["paths"] != [] and storage["actions"] != []

      {view, _html} = mount_athanor(conn, "/aqua")
      groups = ~w(#aqua-group-family-files #aqua-group-family-storage)

      for group <- groups, do: switch_to!(view, group, "Off")
      grant_as_it_opens!(view, ctx, "#aqua-may-use")
      assert files_part_held(ctx) == :none

      for group <- groups, do: switch_to!(view, group, "On")
      for group <- groups, do: says_part_not_granted!(view, group)

      open_grant!(view, "#aqua-may-use")
      part_values = storage["paths"] ++ storage["actions"]
      assert Enum.sort(marked(view)) == unticked_on(part_values, part.node)

      assert texts(view, ~s(#system-layer-dialog [data-test="grant-leaves-out"])) == [
               "#{length(part_values)} boxes marked not in your grant are still unticked: " <>
                 "Grant as it stands leaves them out."
             ]

      confirm_grant!(view, ctx)
      assert files_part!(ctx).resources["storage"] == %{"paths" => [], "actions" => []}
      banner = ~s([id="aqua-consent-drift-agent:local.aqua"])

      settled(
        fn ->
          texts(view, banner <> " p") == [
            "Your grant for Aqua leaves out part of what its reagent files asks for, so a " <>
              "call that needs it is refused. To allow it, press Grant again and tick the " <>
              "boxes marked not in your grant."
          ]
        end,
        "the banner naming the reagent"
      )

      for group <- groups, do: says_part_not_granted!(view, group)

      open_grant!(view, banner)
      tick_marked!(view)
      confirm_grant!(view, ctx)

      # What the reagent reaches, whole: its folders and actions, and its
      # limits. Its egress asks no domain and reaches nothing, and the
      # sheet shows it no egress to tick.
      again = files_part!(ctx)
      assert again.resources["storage"] == part.resources["storage"]
      assert again.limits == part.limits
      assert again.resources["egress"]["domains"] == []
      assert soul_authority!(ctx).resources == before.resources
      settled(fn -> not has_element?(view, banner) end, "nothing left out")

      for group <- groups do
        settled(fn -> texts(view, group <> "-switch") == ["On"] end, "#{group} on and granted")
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # A reagent's one grant, made under a name of its own and leaving an
    # action out: the banner names it, and its Grant again opens that
    # grant, the action marked and unticked, never a new grant beside it.
    test "the banner's Grant again opens the grant it compared, under its own name",
         %{conn: conn, ctx: ctx} do
      name = "named-grant-#{System.unique_integer([:positive])}"
      ref = "r:local." <> name
      label = "personal-grant"

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{
            name: name,
            version: "1.0.0",
            manifest: Jason.encode!(%{"caps" => %{"tools" => ["notes.keep"]}})
          },
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: ref, label: label})
      decisions = %{ref: ref, label: label, subset: %{ref => %{"tools" => []}}}
      {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

      {:ok, _} =
        Sanctum.Consent.Commit.commit(ctx, %{
          decisions: decisions,
          plan_token: plan.plan_token,
          proof: preview.proof,
          commit_digest: preview.commit_digest,
          expected_consent_revision: plan.expected_consent_revision
        })

      granted? = fn ->
        {:ok, authority} = Opus.authority_for(ctx, :default, ref)
        Prima.Authority.Transition.tool_granted?(authority, "notes", "keep")
      end

      refute granted?.()
      {view, _html} = mount_athanor(conn, "/aqua")
      banner = ~s([id="aqua-consent-drift-#{ref}"])
      settled(fn -> has_element?(view, banner, "one action it asks for") end, "the banner")

      open_grant!(view, banner)
      assert marked(view) == [{ref, "notes.keep", false}]
      tick_marked!(view)
      view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()
      settled(granted?, "the action granted")

      {:ok, profiles} = Sanctum.Consent.profiles(ctx, ref)
      assert Enum.map(profiles, & &1.label) == [label]
      Cyfr.Test.Sandbox.end_views()
    end

    # Aqua granted all it asks but Create schedule, beside a local reagent
    # whose stored manifest is damaged: the status cannot be read whole,
    # and the banner says so, but what is known of Aqua's own grant still
    # reaches its switch, which says on and not granted.
    test "a source that cannot be read leaves Aqua's switch saying what its grant leaves out",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)
      soul = Prima.AgentRef.soul_ref()
      tools = soul_authority!(ctx).resources.tools
      assert "schedule.create" in tools

      grant!(ctx, soul, %{subset: %{soul => %{"tools" => tools -- ["schedule.create"]}}})
      refute Prima.Authority.Transition.tool_granted?(soul_authority!(ctx), "schedule", "create")

      name = "unreadable-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:reagent),
          %{name: name, version: "1.0.0"},
          unit_files: Cyfr.Test.Guests.unit_files(:reagent)
        )

      require Ecto.Query

      {1, _} =
        Ecto.Query.from(c in Arca.Schemas.Entry,
          where: c.name == ^name and c.athanor_id == ^ctx.athanor_id
        )
        |> Arca.Repo.update_all(set: [manifest: "{"])

      # The read reports the damage, whatever else it carries.
      read = Aqua.stale_consent_refs(ctx)
      assert {elem(read, 0), elem(read, 1)} == {:error, :corrupt}

      {view, _html} = mount_athanor(conn, "/aqua")
      group = "#aqua-group-family-schedule"

      settled(
        fn -> has_element?(view, "#aqua-consent-status-unavailable") end,
        "the status said unread"
      )

      settled(
        fn -> texts(view, group <> "-switch") == ["On, not granted"] end,
        "the switch saying what Aqua's grant leaves out"
      )

      Cyfr.Test.Sandbox.end_views()
    end

    # Search switched off and granted, then on and granted as the sheet
    # opens: the provider's own search is left out, and a turn does not ask
    # the model for it, so the page says it is not used, never that a call
    # is refused; the sheet names its box Web search, marked.
    test "Search left out of the grant reads as not used, and its box is named Web search",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      search = "#aqua-group-search"

      switch_to!(view, search, "Off")
      grant_as_it_opens!(view, ctx, "#aqua-may-use")
      switch_to!(view, search, "On")
      grant_as_it_opens!(view, ctx, "#aqua-may-use")

      offered = %{"native_search" => "offered"}
      refute Aqua.Loop.Request.native_search?(offered, soul_authority!(ctx))
      banner = ~s([id="aqua-consent-drift-agent:local.aqua"])

      settled(
        fn ->
          texts(view, banner <> " p") == [
            "Your grant for Aqua leaves out Search, so Aqua does not use it. To allow it, " <>
              "press Grant again and tick the box marked not in your grant."
          ]
        end,
        "the banner saying Search is not used"
      )

      open_grant!(view, banner)
      assert marked(view) == [{"agent:local.aqua", "native_search", false}]
      assert has_element?(view, "#system-layer-dialog label.consent-sheet__value", "Web search")
      Cyfr.Test.Sandbox.end_views()
    end

    # A switch writes only a key this page lists for the athanor, and
    # means what the person chose: a press in a tab that still shows the
    # old state is the same choice, not its undoing.
    test "a switch writes only what the page lists, set to what the person chose",
         %{conn: conn, ctx: ctx} do
      {:ok, %{"tools" => before}} = get_agent(ctx, "aqua")
      {view, _html} = mount_athanor(conn, "/aqua")
      {other, _html} = mount_athanor(conn, "/aqua")

      view
      |> with_target("#aqua-agents")
      |> render_click("editor_toggle_capability", %{
        "name" => "aqua",
        "key" => "absent:read",
        "on" => "true"
      })

      assert {:ok, %{"tools" => ^before}} = get_agent(ctx, "aqua")

      search = "#aqua-group-search-switch"
      on? = "native_search" in before
      view |> element(search) |> render_click()
      other |> element(search) |> render_click()
      assert {:ok, %{"tools" => after_both}} = get_agent(ctx, "aqua")
      assert "native_search" in after_both == not on?
      Cyfr.Test.Sandbox.end_views()
    end

    # Aqua on a ready brain, its grant revoked by its person, as the
    # profile's revoke records it: the page says it was revoked, in the
    # sentence a turn refused for it says (`Prima.Refusal`), and offers to
    # grant it again, never that it was never granted.
    test "a grant its person revoked is said as revoked, and offered again",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)
      {:ok, %{profile_id: id}} = Opus.authority_for(ctx, :default, Prima.AgentRef.soul_ref())

      assert {:ok, %{status: "revoked"}} =
               Sanctum.Providers.Profile.handle(ctx, %{"action" => "revoke", "profile_id" => id})

      {view, _html} = mount_athanor(conn, "/aqua")
      line = ~s(#aqua-may-use [data-test="aqua-grant"][data-state="consent_revoked"])

      settled(
        fn ->
          has_element?(
            view,
            line,
            "You revoked your grant of what Aqua and its crew members may use."
          )
        end,
        "the grant said revoked"
      )

      assert has_element?(view, "#aqua-may-use button[phx-click=open_consent]", "Grant again")

      assert has_element?(
               view,
               ~s(#aqua-may-use [data-test="aqua-grant-held"] [data-test="aqua-grant-meanwhile"]),
               "Aqua and its crew members take no turn"
             )

      refute render(view) =~ "You have not granted yet"
      Cyfr.Test.Sandbox.end_views()
    end

    # The page tells why no grant stands now, never an older revocation:
    # a grant its person revoked, given again and then taken by a removal,
    # and two grants standing under two labels, an ambiguity, each read as
    # a grant to give, never as one the person revoked.
    for {scenario, made} <- [
          {"given again and then removed", :revoked_then_removed!},
          {"given again under two labels", :revoked_then_two_standing!}
        ] do
      test "a grant its person once revoked, #{scenario}, is never said as revoked",
           %{conn: conn, ctx: ctx} do
        soul_on_open!(ctx)
        :ok = apply(Cyfr.Test.AquaTool, unquote(made), [ctx])

        {view, _html} = mount_athanor(conn, "/aqua")
        line = ~s(#aqua-may-use [data-test="aqua-grant"][data-state="consent_absent"])

        settled(
          fn ->
            has_element?(
              view,
              line,
              "You have not granted yet what Aqua and its crew members may use."
            )
          end,
          "the grant said not granted"
        )

        refute render(view) =~ "You revoked"
        Cyfr.Test.Sandbox.end_views()
      end
    end

    # Why a revoked grant is absent read from a record the store cannot
    # answer: the page says the grant cannot be read, never that it was
    # not granted.
    test "a revoked grant whose record cannot be read is said as unreadable",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)
      :ok = Cyfr.Test.AquaTool.revoked_then_unreadable!(ctx)

      {view, _html} = mount_athanor(conn, "/aqua")
      line = ~s(#aqua-may-use [data-test="aqua-grant"][data-state="consent_unavailable"])

      settled(
        fn ->
          has_element?(
            view,
            line,
            "A consent this model runs under cannot be read right now — try again."
          )
        end,
        "the grant said unreadable"
      )

      refute render(view) =~ "You have not granted yet"
      refute render(view) =~ "You revoked"
      Cyfr.Test.Sandbox.end_views()
    end

    # A grant given while a server did not expose a listed tool still
    # loads once the server exposes it, and the next turn's start refuses
    # for it: the block says so, from the start's own comparison.
    test "a server exposing more than its grant covers asks for the grant again on the page",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)
      offering_server!(ctx, "gh", ["search"], config: %{"tool_patterns" => ["other"]})

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["gh:search"]
        })

      {:ok, _} = Compendium.AgentIndex.sync(ctx)
      grant!(ctx, Prima.AgentRef.soul_ref(), %{selections: []})
      line = ~s(#aqua-may-use [data-test="aqua-grant"][data-state="consent_stale"])

      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, "#aqua-group-server-gh[data-state=answered]") end, "gh")
      render_async(view, 5_000)
      refute has_element?(view, line)
      Cyfr.Test.Sandbox.end_views()

      {:ok, _} =
        Arca.McpServerStorage.update(Sanctum.Context.actor(ctx), "gh", %{
          config_json: Jason.encode!(%{"tool_patterns" => ["other", "search"]})
        })

      {view, _html} = mount_athanor(conn, "/aqua")

      settled(
        fn ->
          render_async(view, 5_000)
          has_element?(view, line, "changed since you granted it")
        end,
        "the grant asked again"
      )

      Cyfr.Test.Sandbox.end_views()
    end

    # Each server's group fills in as its own answer comes: one held server
    # keeps no answered one waiting, and a write meanwhile asks it no
    # second time.
    test "an answered server's group fills in while another is still asked",
         %{conn: conn, ctx: ctx} do
      {:ok, hold} = Agent.start_link(fn -> true end)
      offering_server!(ctx, "docs", ["search"])
      offering_server!(ctx, "held", ["read"], hold: hold)
      docs = "#aqua-group-server-docs"
      held = "#aqua-group-server-held"

      {view, _html} = mount_athanor(conn, "/aqua")
      assert_receive {:holding, "held", stub}, 5_000

      settled(
        fn ->
          has_element?(view, docs <> ~s([data-state="answered"] [data-key="docs:search"]))
        end,
        "docs answered while held is asked"
      )

      assert has_element?(view, held <> ~s([data-state="asking"]))

      view |> element(entry_box(docs, "docs:search")) |> render_click()
      settled(fn -> has_element?(view, entry_box(docs, "docs:search") <> "[checked]") end, "on")
      assert has_element?(view, held <> ~s([data-state="asking"]))
      refute_received {:holding, "held", _second}

      :ok = Agent.update(hold, fn _ -> false end)
      send(stub, :go)

      settled(
        fn -> has_element?(view, held <> ~s([data-state="answered"] [data-key="held:read"])) end,
        "held answered"
      )

      Cyfr.Test.Sandbox.end_views()
    end

    # A judgement asked while the one before still reads replaces it: the
    # page shows the newer one's answer and the older one runs to its end
    # unharmed. The older is held holding the connection, as in a read,
    # while the page takes the answer that asks the newer; the page's
    # context stays fresh, so it reads nothing on the way to asking.
    test "a judgement asked while the one before still reads shows its own answer, and the page stands",
         %{conn: conn, ctx: ctx} do
      Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 600_000)
      {:ok, hold} = Agent.start_link(fn -> true end)
      offering_server!(ctx, "docs", ["two__parts"])
      offering_server!(ctx, "held", ["two__parts"], hold: hold)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["docs:two__parts", "held:two__parts"]
        })

      reason = ~s( [data-test="aqua-not-handed"][data-reason="name"])
      docs = ~s(#aqua-group-server-docs [data-key="docs:two__parts"]) <> reason
      held = ~s(#aqua-group-server-held [data-key="held:two__parts"]) <> reason

      {view, _html} = mount_athanor(conn, "/aqua")
      assert_receive {:holding, "held", stub}, 5_000
      settled(fn -> has_element?(view, docs) end, "docs judged")

      {:ok, armed} = Agent.start_link(fn -> true end)
      pause_first_judgement(armed)
      view |> with_target("#aqua-agents") |> render_click("offerings_again", %{})
      assert_receive {:judging, first}, 5_000

      # The page is held while held's answer reaches it, and the first
      # judgement takes the connection before the page reads that answer.
      :ok = :sys.suspend(view.pid)
      :ok = Agent.update(hold, fn _ -> false end)
      send(stub, :go)
      settled(fn -> update_queued?(view.pid) end, "held's answer queued")
      send(first, :hold)
      assert_receive {:holding_connection, ^first}, 5_000
      :ok = :sys.resume(view.pid)
      render(view)
      send(first, :go)

      settled(fn -> has_element?(view, held) end, "the second judgement")
      assert Process.alive?(view.pid)
      assert has_element?(view, docs)
      Cyfr.Test.Sandbox.end_views()
    end

    # A switch pressed takes no other press while its write is under way,
    # and the answer to the press already shows the write: a second press
    # means what the person sees then, never the state before the first.
    test "a pressed switch shows its write in the answer to the press, and takes no press meanwhile",
         %{conn: conn, ctx: ctx} do
      offering_server!(ctx, "docs", ["search", "fetch"])
      switch = "#aqua-group-server-docs-switch"
      {view, _html} = mount_athanor(conn, "/aqua")

      settled(
        fn -> has_element?(view, "#aqua-group-server-docs[data-state=answered]") end,
        "docs"
      )

      assert has_element?(view, switch <> "[phx-disable-with]")

      assert has_element?(
               view,
               entry_box("#aqua-group-server-docs", "docs:search") <> "[phx-disable-with]"
             )

      answered =
        view
        |> element(switch)
        |> render_click()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(switch <> ~s([aria-checked="true"][phx-value-on="false"]))

      assert Enum.count(answered) == 1
      Cyfr.Test.Sandbox.end_views()
    end

    # A server turned off is asked nothing and offers nothing to switch on:
    # what the list names of it stays, to be switched off, while another
    # server is still being asked.
    test "a server turned off after it answered offers only what is on, to switch off",
         %{conn: conn, ctx: ctx} do
      {:ok, hold} = Agent.start_link(fn -> true end)
      offering_server!(ctx, "docs", ["search", "fetch"])
      offering_server!(ctx, "held", ["read"], hold: hold)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["docs:search"]
        })

      docs = "#aqua-group-server-docs"
      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, docs <> ~s([data-state="answered"])) end, "answered")

      {:ok, _} =
        Arca.McpServerStorage.update(Sanctum.Context.actor(ctx), "docs", %{enabled: false})

      send(view.pid, {:refresh, :agents})
      settled(fn -> has_element?(view, docs <> ~s([data-state="off"])) end, "turned off")
      assert entries(view, docs) == [{"docs:search", true}]

      assert has_element?(
               view,
               docs <> " summary",
               "turned off, 1 entry kept on for when it is back"
             )

      :ok = Agent.update(hold, fn _ -> false end)
      for {:holding, "held", stub} <- drain_holding(), do: send(stub, :go)
      Cyfr.Test.Sandbox.end_views()
    end

    # A group's switch sets what the list can hold; an entry the list
    # cannot name says why on its own line, and a name that holds what
    # reads as a thread's mark is each turn's to decide. Each server entry
    # carries its kind.
    test "a group's switch sets what the list can hold, and each entry that cannot says why",
         %{conn: conn, ctx: ctx} do
      marked = "cyfr-AAAAAAAAAAAAAAAA"
      offering_server!(ctx, "ns", ["read", "ns:read", marked])

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["ns:" <> marked]
        })

      {:ok, %{"tools" => before}} = get_agent(ctx, "aqua")
      group = "#aqua-group-server-ns"
      {view, _html} = mount_athanor(conn, "/aqua")

      settled(
        fn ->
          render_async(view, 5_000)
          has_element?(view, group <> ~s( [data-key="ns:#{marked}"] [data-reason="per_thread"]))
        end,
        "each turn decides"
      )

      unlistable = group <> ~s( [data-key="ns:ns:read"])
      assert has_element?(view, unlistable <> " input[disabled]")
      assert has_element?(view, unlistable <> ~s( [data-reason="unlistable"]))
      assert has_element?(view, group <> ~s( [data-key="ns:read"]), "Tool")
      assert has_element?(view, group <> ~s( [data-key="ns:@resources"]), "Resources")

      view |> element(group <> "-switch") |> render_click()
      assert {:ok, %{"tools" => after_switch}} = get_agent(ctx, "aqua")
      assert after_switch == Enum.sort(before ++ ~w(ns:@prompts ns:@resources ns:read))
      Cyfr.Test.Sandbox.end_views()
    end
  end

  # `name`, an MCP server of the athanor's over HTTP that declares tools,
  # resources and prompts and lists `tools` by name, its configuration
  # `:config`. Silent, it answers nothing, and its client gives up on it
  # after half a second. Held, while the Agent `:hold` holds true, each
  # request tells the test `{:holding, name, pid}` and waits for `:go`.
  defp offering_server!(ctx, name, tools, opts \\ []) do
    stub = Cyfr.Test.HTTPStub.open()
    silent? = Keyword.get(opts, :silent, false)
    hold = Keyword.get(opts, :hold)
    test = self()

    Cyfr.Test.HTTPStub.stub(stub, "POST", "/" <> name, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      if hold && Agent.get(hold, & &1) do
        send(test, {:holding, name, self()})
        receive do: (:go -> :ok)
      end

      if silent? do
        # Past the client's half second, so it never reads this.
        receive do: (:never -> :ok), after: (2_000 -> :ok)
        Plug.Conn.resp(conn, 503, "")
      else
        result =
          case body["method"] do
            "server/discover" ->
              %{"capabilities" => %{"tools" => %{}, "resources" => %{}, "prompts" => %{}}}

            "tools/list" ->
              %{
                "tools" =>
                  for(
                    tool <- tools,
                    do: %{
                      "name" => tool,
                      "description" => "The #{tool} of #{name}.",
                      "inputSchema" => %{"type" => "object"}
                    }
                  )
              }
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})
        )
      end
    end)

    {:ok, _} =
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        url: "http://127.0.0.1:#{stub.port}/#{name}",
        config_json:
          Jason.encode!(
            Map.merge(
              if(silent?, do: %{"timeout_ms" => 500}, else: %{}),
              Keyword.get(opts, :config, %{})
            )
          )
      })

    on_exit(fn ->
      Emissary.External.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        name,
        ctx.athanor_id
      )
    end)
  end

  # The first judgement task to read once `armed` holds true tells the
  # test, between two of its reads, and waits: `:hold` has it take the
  # connection and hold it until `:go`, as a read under way holds it.
  defp pause_first_judgement(armed) do
    test = self()
    handler = "aqua-judgement-pause-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measurements, _meta, _config ->
          if judging?() and not Arca.Repo.in_transaction?() and
               Agent.get_and_update(armed, &{&1, false}) do
            send(test, {:judging, self()})

            receive do
              :hold ->
                Arca.Repo.checkout(fn ->
                  send(test, {:holding_connection, self()})
                  receive do: (:go -> :ok)
                end)
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp judging? do
    {:current_stacktrace, frames} = Process.info(self(), :current_stacktrace)

    Enum.any?(frames, fn {module, fun, _arity, _location} ->
      module == PrismWeb.AquaLive.AgentsComponent and
        String.starts_with?(Atom.to_string(fun), "-judge/")
    end)
  end

  # Whether a component update waits in the page's mailbox.
  defp update_queued?(pid) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.any?(messages, &match?({:phoenix, :send_update, _}, &1))
  end

  # The held requests a scripted server has told the test of so far.
  defp drain_holding(held \\ []) do
    receive do
      {:holding, _name, _stub} = holding -> drain_holding([holding | held])
    after
      0 -> held
    end
  end

  # Each entry of a group, by its key, in the page's order, with whether
  # its switch is on.
  defp entries(view, group) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(group <> " [data-key]")
    |> Enum.map(fn entry ->
      [key] = LazyHTML.attribute(entry, "data-key")
      on = entry |> LazyHTML.query("input[type=checkbox][checked]") |> Enum.count()
      {key, on == 1}
    end)
  end

  defp entry_box(group, key),
    do: group <> ~s( [data-key="#{key}"] input[phx-click=editor_toggle_capability])

  # The person's writes of an agent file through the `aqua` tool so far.
  defp aqua_updates(ctx) do
    {:ok, decisions} = Arca.DecisionLog.list(Sanctum.Context.actor(ctx), limit: 500)
    Enum.count(decisions, &(&1.tool == "aqua" and &1.action == "update"))
  end

  # Aqua as it ships, its grant and every shipped source's given, as a
  # person's setup leaves them.
  defp shipped_and_granted!(ctx) do
    Cyfr.Test.SeedBundle.lay!(~w(files http))
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Compendium.AquaPath.soul_file())
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Compendium.AgentIndex.sync(ctx)
    {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)
  end

  # Aqua as it ships, seated on a crew member of its own on the brain
  # `openai`, with its one model, which needs nothing of the person, and the
  # crew's grant given.
  defp soul_on_open!(ctx) do
    shipped_and_granted!(ctx)
    open_brain!(ctx)

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{
        "action" => "create",
        "name" => "brain",
        "title" => "Brain",
        "brain_ref" => "r:local.openai",
        "model" => "open-1"
      })

    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => "brain"})

    grant!(ctx, Prima.AgentRef.soul_ref(), %{})
  end

  # A section re-reads itself on a message the write sends after it
  # answers, so a card's new state is awaited rather than read at once.
  defp settled(fun, label), do: Prima.Test.Wait.wait_until(fun, 2_000, label)

  # The terminal sessions opened in `home`'s folder so far, by their key,
  # each once.
  defp opened(home, keys \\ []) do
    kept = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), home)

    receive do
      {:session, "open", %{"home_id" => ^kept, "mode" => "terminal", "key" => key}, _fields} ->
        opened(home, keys ++ [key])
    after
      500 -> Enum.uniq(keys)
    end
  end

  # The terminal Set up's own terminal showed in its window, on this page.
  defp sign_in_terminal!(view) do
    screen = ~s(#set-up-window [id$="-screen"][data-session])
    settled(fn -> has_element?(view, screen) end, "the terminal in Set up's window")

    [session] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(screen)
      |> LazyHTML.attribute("data-session")

    assert "trm_" <> _ = session
    session
  end

  # The program or key `value` chosen in the editor of `member`, once
  # its field offers that one.
  defp harness!(view, member, value) do
    field = "#aqua-card-#{member}-harness"
    unless has_element?(view, field), do: edit!(view, member)

    settled(
      fn -> has_element?(view, field <> ~s( option[value="#{value}"])) end,
      "#{value} offered on the card"
    )

    view |> form(field, %{"harness" => value}) |> render_change()
  end

  # The model `value` chosen on the card of `member`, once its card lists it.
  defp model!(view, member, value) do
    field = "#aqua-card-#{member}-model"

    settled(
      fn -> has_element?(view, field <> ~s( option[value="#{value}"])) end,
      "#{value} listed on the card"
    )

    view |> form(field, %{"value" => value}) |> render_change()
  end

  # The editor of `member`, opened by its press.
  defp edit!(view, member) do
    edit = ~s(#aqua-card-#{member}-edit)
    settled(fn -> has_element?(view, edit) end, "#{member}'s Edit")
    view |> element(edit) |> render_click()
  end

  # The form that makes a crew member, opened by its press.
  defp new_member!(view, form) do
    settled(
      fn -> has_element?(view, form) or has_element?(view, form <> "-open") end,
      "New crew member"
    )

    unless has_element?(view, form), do: view |> element(form <> "-open") |> render_click()
  end

  # What the service was asked for the load's asks, dropped: their
  # sessions and the controller's syncs that started them.
  # Plays the driver of `row` alone for one listing, refused: its hello,
  # then the refusal of its `models`. Another row's messages stay.
  defp refused_listing!(fake, row) do
    server = row.id
    assert_receive {:session, "recv", %{"after" => 0}, %{server: ^server}}, 5_000

    say(fake, row, %{
      "t" => "hello",
      "v" => Opus.Brain.Wire.version(),
      "driver" => Arca.McpServerStorage.driver(row),
      "boot" => "b#{System.unique_integer([:positive])}"
    })

    refuse_models!(fake, row)
  end

  defp refuse_models!(fake, %{id: server} = row) do
    assert_receive {:session, "send", %{"lines" => [line]}, %{server: ^server}}, 5_000

    case Jason.decode!(line) do
      %{"t" => "models", "id" => id} -> say(fake, row, listed(id, {:refused, "Not now."}, row))
      _another -> refuse_models!(fake, row)
    end
  end

  defp flush_load do
    receive do
      {:session, _op, _message, _fields} -> flush_load()
      {:control, "sync", _message, _fields} -> flush_load()
    after
      0 -> :ok
    end
  end

  # What the service was asked so far, dropped.
  defp flush_sessions do
    receive do
      {:session, _op, _message, _fields} -> flush_sessions()
    after
      0 -> :ok
    end
  end

  # Each option `selector` finds, as its value and the words it shows.
  defp choices(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(fn option ->
      {option |> LazyHTML.attribute("value") |> List.first(),
       option |> LazyHTML.text() |> String.trim()}
    end)
  end

  # The form `form` with a name and a harness or key chosen, once the form
  # offers that one.
  defp choose!(view, form, name, brain) do
    new_member!(view, form)

    settled(
      fn -> has_element?(view, form <> ~s( select[name="brain"] option[value="#{brain}"])) end,
      "#{brain} offered"
    )

    view |> form(form, %{"name" => name, "brain" => brain}) |> render_change()
  end

  # A crew member made in `form`: its name, its harness or key and a model
  # that one lists; what the page then says.
  defp make!(view, form, name, brain, model) do
    choose!(view, form, name, brain)

    view
    |> form(form, %{"name" => name, "brain" => brain, "model" => model})
    |> render_submit()
  end

  # The brain `openai` installed and granted, as the card's read of a
  # brain's options lists it, with two models and the options its
  # `describe` declares for each.
  defp described_open!(ctx, options_by_model) do
    publish_brain!(ctx, "openai", %{})
    grant!(ctx, "r:local.openai", %{bindings: []})

    remember_catalogue!(%{"openai" => ["open-1", "open-2"]}, %{
      "openai" => "r:local.openai:0.1.0"
    })

    described!(ctx, "r:local.openai:0.1.0", options_by_model)
  end

  # The brain `openai`, which needs nothing of the person, granted, with the
  # one model the kept catalogue lists for it.
  defp open_brain!(ctx) do
    publish_brain!(ctx, "openai", %{})
    grant!(ctx, "r:local.openai", %{bindings: []})
    remember_catalogue!(%{"openai" => ["open-1"]}, %{"openai" => "r:local.openai:0.1.0"})
  end

  # The person's post to `member`, in its own thread off a room, answered
  # on the brain `openai`, a worker playing the brain's answer, under the
  # crew's grant as the fill mints it.
  # Aqua's request of the member of `thread` in `room`, as `crew.ask`
  # writes it, delivered into that thread: the member's turn there.
  defp handed!(ctx, room, thread, task) do
    {:ok, %{message: request}} =
      Aqua.Tape.accept(ctx, room.id, %{
        message: %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          addressee: thread.agent,
          status: "pending",
          content: task
        },
        request: %{
          member: thread.agent,
          task: task,
          options: %{},
          person_id: ctx.user_id,
          origin: :interactive
        }
      })

    assert {:ok, %{"applied" => 1}} =
             Aqua.Crew.drain(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)

    [%{turn_id: turn_id}] =
      Enum.filter(
        Arca.ThreadStorage.messages(Sanctum.Context.actor(ctx), thread.id),
        &(Aqua.Tape.payload(&1)["request_id"] == request.id)
      )

    turn_id
  end

  defp answered_on_open!(ctx, member) do
    ref = "r:local.openai"
    Cyfr.Test.SeedBundle.lay!(~w(files http))
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Compendium.AquaPath.soul_file())
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Compendium.AgentIndex.sync(ctx)
    {:ok, _} = Sanctum.Consent.Bootstrap.run(ctx)
    grant!(ctx, Prima.AgentRef.soul_ref(), %{})
    Cyfr.Test.ScriptedWorker.fresh_limits!(ctx, [ref])

    start_supervised!(
      {Cyfr.Test.ScriptedWorker,
       ref: [ref],
       script: [
         %{
           "content" => [%{"type" => "text", "text" => "Hello from open."}],
           "stop_reason" => "end_turn",
           "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
         }
       ]}
    )

    actor = Sanctum.Context.actor(ctx)
    {:ok, room} = Arca.Test.Days.thread(actor)
    {:ok, thread} = Aqua.Tape.crew_thread(ctx, room.id, member)

    turn_id = handed!(ctx, room, thread, "hello")

    Prima.Test.Wait.wait_until(
      fn ->
        {:ok, %{status: status}} = Aqua.Tape.turn(ctx, turn_id)
        status in Prima.TurnState.terminal_statuses()
      end,
      30_000,
      "the member's turn to end"
    )

    assert {:ok, %{status: "completed", error: nil}} = Aqua.Tape.turn(ctx, turn_id)

    assert ["Hello from open."] =
             for(
               %{turn_id: ^turn_id, sent_by: ^member, kind: "text", content: said} <-
                 Arca.ThreadStorage.messages(actor, thread.id),
               do: said
             )
  end

  # Each choice of a member's Model, as its value and the words it shows.
  defp model_choices(view, name) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(#aqua-card-#{name}-model select option))
    |> Enum.map(fn option ->
      {option |> LazyHTML.attribute("value") |> List.first(),
       option |> LazyHTML.text() |> String.trim()}
    end)
  end

  defp say(fake, row, event),
    do: ScriptedBackends.write(fake, row.id, Jason.encode!(event))

  # The models a program lists unless a test names its own.
  @listing [
    %{"id" => "default", "name" => "Default (recommended)", "efforts" => ["low", "high", "max"]},
    %{"id" => "opus", "name" => "Opus", "efforts" => ["low", "high", "max"]},
    %{"id" => "haiku", "name" => "Haiku", "efforts" => ["low", "high", "max"]}
  ]

  # Plays the driver of `row` for every listing a page asks of it, a new
  # driver process each, until `shown` holds: its hello, as the row's
  # driver, once the session stands, then the models `listing` names and
  # each one's efforts, signed in by the account member where the row's
  # driver names one (`listed/3`); or, for
  # `{:signed_out, sentence}`, the refusal a program with no sign-in
  # answers, that member signed out; or, for `{:refused, sentence}`, a
  # refusal that says nothing of the account.
  defp lists!(fake, row, shown, listing \\ @listing),
    do: lists!(fake, row, shown, listing, System.monotonic_time(:millisecond) + 10_000)

  defp lists!(fake, row, shown, listing, deadline) do
    home = row.id
    kept = Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), home)

    cond do
      shown.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the page did not show what its program's listing said")

      true ->
        receive do
          {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields} ->
            :ok

          {:session, "recv", %{"after" => 0, "session" => session}, _fields} ->
            # A hello lands in every running session of the row's, so a read
            # of one that has ended since gets none.
            if match?(
                 %{^session => %{running: true}},
                 ScriptedBackends.sessions(fake, home)
               ) do
              say(fake, row, %{
                "t" => "hello",
                "v" => Opus.Brain.Wire.version(),
                "driver" => Arca.McpServerStorage.driver(row),
                "boot" => "b#{System.unique_integer([:positive])}"
              })
            end

          {:session, "send", %{"lines" => [line]}, _fields} ->
            case Jason.decode!(line) do
              %{"t" => "models", "id" => id} ->
                say(fake, row, listed(id, listing, row))

              _another ->
                :ok
            end
        after
          100 -> :ok
        end

        lists!(fake, row, shown, listing, deadline)
    end
  end

  # Plays the driver of each of `rows` for every listing a page asks of
  # it, each answering for its own row, until `shown` holds.
  defp lists_each!(fake, rows, shown),
    do: lists_each!(fake, rows, shown, System.monotonic_time(:millisecond) + 10_000)

  defp lists_each!(fake, rows, shown, deadline) do
    by_id = Map.new(rows, &{&1.id, &1})

    cond do
      shown.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the page did not show what its programs' listings said")

      true ->
        receive do
          {:session, "recv", %{"after" => 0}, %{server: server}} when is_map_key(by_id, server) ->
            row = by_id[server]

            say(fake, row, %{
              "t" => "hello",
              "v" => Opus.Brain.Wire.version(),
              "driver" => Arca.McpServerStorage.driver(row),
              "boot" => "b#{System.unique_integer([:positive])}"
            })

          {:session, "send", %{"lines" => [line]}, %{server: server}}
          when is_map_key(by_id, server) ->
            case Jason.decode!(line) do
              %{"t" => "models", "id" => id} ->
                say(fake, by_id[server], listed(id, @listing, by_id[server]))

              _another ->
                :ok
            end
        after
          100 -> :ok
        end

        lists_each!(fake, rows, shown, deadline)
    end
  end

  # Plays the driver of each `{row, listing}`, as `lists!/4` takes its
  # listing, for what the page's load asks of it, until the page has
  # nothing out or waiting. A listing of `{:refused, sentence}` says
  # nothing of the account, so what is known stays as the test set it.
  defp loaded!(view, fake, answers),
    do: loaded!(view, fake, answers, System.monotonic_time(:millisecond) + 10_000)

  defp loaded!(view, fake, answers, deadline) do
    by_id = Map.new(answers, fn {row, listing} -> {row.id, {row, listing}} end)
    %{out: out, waiting: waiting} = :sys.get_state(view.pid).socket.assigns

    cond do
      out == nil and waiting == [] ->
        flush_load()

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the page's load did not end its asks")

      true ->
        receive do
          {:session, "recv", %{"after" => 0}, %{server: server}} when is_map_key(by_id, server) ->
            {row, _listing} = by_id[server]

            say(fake, row, %{
              "t" => "hello",
              "v" => Opus.Brain.Wire.version(),
              "driver" => Arca.McpServerStorage.driver(row),
              "boot" => "b#{System.unique_integer([:positive])}"
            })

          {:session, "send", %{"lines" => [line]}, %{server: server}}
          when is_map_key(by_id, server) ->
            {row, listing} = by_id[server]

            case Jason.decode!(line) do
              %{"t" => "models", "id" => id} -> say(fake, row, listed(id, listing, row))
              _another -> :ok
            end
        after
          100 -> :ok
        end

        loaded!(view, fake, answers, deadline)
    end
  end

  # Plays the driver of `row` for Aqua's turn on it until `done` holds: its
  # hello, the harness started, the turn's work and its post taken, `said`
  # said and the post answered; a listing asked meanwhile is answered.
  defp answers!(fake, row, said, done),
    do: answers!(fake, row, said, done, System.monotonic_time(:millisecond) + 30_000)

  defp answers!(fake, row, said, done, deadline) do
    cond do
      done.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("Aqua's turn on the program did not complete")

      true ->
        receive do
          {:session, "recv", %{"after" => 0}, _fields} ->
            say(fake, row, %{
              "t" => "hello",
              "v" => Opus.Brain.Wire.version(),
              "driver" => Arca.McpServerStorage.driver(row),
              "boot" => "b#{System.unique_integer([:positive])}"
            })

          {:session, "send", %{"lines" => [line]}, _fields} ->
            answer!(fake, row, said, Jason.decode!(line))
        after
          100 -> :ok
        end

        answers!(fake, row, said, done, deadline)
    end
  end

  # The driver's answer to one line the holder wrote it.
  defp answer!(fake, row, said, %{"t" => t} = line) do
    cond do
      t == "models" ->
        say(fake, row, listed(line["id"], @listing, row))

      t == "start" ->
        send(self(), {:driver_start, line})

        say(fake, row, %{
          "t" => "started",
          "session" => "4b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30",
          "fresh" => true,
          "held" => []
        })

      t == "work" ->
        say(fake, row, %{"t" => "accepted", "id" => line["id"]})

      t == "post" ->
        %{"id" => id, "work" => work} = line
        say(fake, row, %{"t" => "accepted", "id" => id})

        say(fake, row, %{
          "t" => "said",
          "gen" => 0,
          "work" => work,
          "message" => "msg_1",
          "text" => said
        })

        say(fake, row, %{
          "t" => "idle",
          "gen" => 0,
          "work" => work,
          "answered" => [id],
          "stop" => "end_turn"
        })

      true ->
        :ok
    end
  end

  # What the brain `resolved` declares in its `describe` of each model,
  # by the options of each, as the capabilities it was read for keep it
  # (`Aqua.Models.capabilities/5`), forgotten when the test ends.
  defp described!(ctx, resolved, options_by_model) do
    on_exit(fn ->
      Arca.Cache.delete_match({ctx.instance.id, {:model_caps, ctx.athanor_id, :_, :_, :_}})
    end)

    for {model, options} <- options_by_model,
        do:
          Arca.Cache.put(
            {ctx.instance.id, {:model_caps, ctx.athanor_id, resolved, model, nil}},
            %{options: options},
            600_000
          )

    :ok
  end

  # The authority a turn of Aqua's would pin now.
  defp soul_authority!(ctx) do
    {:ok, authority} = Opus.authority_for(ctx, :default, Prima.AgentRef.soul_ref())
    authority
  end

  defp schedule_actions(authority),
    do: Enum.filter(authority.resources.tools, &String.starts_with?(&1, "schedule."))

  # A group's switch and its line once the judgement read the grant: on,
  # and not in the grant, with the way to grant it; `count` of its entries
  # so, nil for any.
  defp says_not_granted!(view, group, count) do
    settled(
      fn -> texts(view, group <> "-switch") in [["On, not granted"], ["Some, not granted"]] end,
      "the switch on and not granted"
    )

    [line] = texts(view, group <> ~s( [data-test="aqua-not-granted"]))

    if count,
      do:
        assert(
          line ==
            "#{count} switched on are not in your grant: to allow them, press Grant again " <>
              "and tick the boxes marked not in your grant."
        ),
      else: assert(line =~ "switched on are not in your grant: to allow them, press Grant again")
  end

  # A group's switch pressed until it reads `words` ("Off" or "On"), as a
  # person presses it, at most twice: "Some" goes on first.
  defp switch_to!(view, group, words, presses \\ 2) do
    switch = group <> "-switch"

    cond do
      texts(view, switch) |> List.first("") |> String.starts_with?(words) ->
        :ok

      presses > 0 ->
        view |> element(switch) |> render_click()
        switch_to!(view, group, words, presses - 1)

      true ->
        flunk("#{switch} never read #{words}: #{inspect(texts(view, switch))}")
    end
  end

  # A group's switch and its line once the judgement read the grant: on,
  # and the reagent its entries run on not all granted, with the way to
  # grant it.
  defp says_part_not_granted!(view, group) do
    settled(
      fn -> texts(view, group <> "-switch") == ["On, not all granted"] end,
      "#{group} on and not all granted"
    )

    assert texts(view, group <> ~s( [data-test="aqua-not-granted"])) == [
             "Your grant leaves out part of what these run on, the reagent files: to allow " <>
               "it, press Grant again and tick the boxes marked not in your grant."
           ]
  end

  # The grant, opened by the Grant again inside `where` (the block's grant
  # line or the page's banner).
  defp open_grant!(view, where) do
    again = where <> " button[phx-click=open_consent]"
    settled(fn -> has_element?(view, again, "Grant again") end, "Grant again offered")
    view |> element(again, "Grant again") |> render_click()
    assert has_element?(view, ~s(#system-layer-dialog [data-kind="grant"]))
  end

  # Grant pressed on the open sheet, as it stands: the grant lands as a new
  # revision of Aqua's one profile.
  defp confirm_grant!(view, ctx) do
    [{_profile, %{revision: was}, _refs}] = aqua_grant!(Sanctum.Context.actor(ctx))
    view |> element(~s(#system-layer-dialog button[phx-click="confirm"])) |> render_click()

    settled(
      fn ->
        match?(
          [{_profile, %{revision: now}, _refs}] when now == was + 1,
          aqua_grant!(Sanctum.Context.actor(ctx))
        )
      end,
      "the grant given"
    )

    settled(
      fn -> not has_element?(view, ~s(#system-layer-dialog [data-kind="grant"])) end,
      "the sheet closed"
    )
  end

  defp grant_as_it_opens!(view, ctx, where) do
    open_grant!(view, where)
    confirm_grant!(view, ctx)
  end

  # Each of `values` on `node` as `marked/1` reads it unticked, sorted.
  defp unticked_on(values, node), do: values |> Enum.map(&{node, &1, false}) |> Enum.sort()

  # Each value the open sheet marks not in the grant, by its node, with
  # whether its box is ticked, in the sheet's order.
  defp marked(view) do
    for label <- sheet_values(view), label.marked?, do: {label.node, label.value, label.on?}
  end

  # Tick, one at a time, each box the sheet marks not in the grant and
  # holds unticked, each tick previewed before the next.
  defp tick_marked!(view) do
    case Enum.find(sheet_values(view), &(&1.marked? and not &1.on?)) do
      nil ->
        :ok

      box ->
        view |> element(box.selector) |> render_click()
        settled(fn -> has_element?(view, box.selector <> "[checked]") end, "#{box.value} ticked")
        tick_marked!(view)
    end
  end

  defp sheet_values(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#system-layer-dialog label.consent-sheet__value")
    |> Enum.flat_map(fn label ->
      case LazyHTML.query(label, "input[type=checkbox]") |> Enum.to_list() do
        [input] ->
          attr = fn name -> input |> LazyHTML.attribute(name) |> List.first() end

          selector =
            ~s(#system-layer-dialog input[phx-click="#{attr.("phx-click")}"]) <>
              ~s([phx-value-node="#{attr.("phx-value-node")}"]) <>
              ~s([phx-value-choice="#{attr.("phx-value-choice")}"]) <>
              if(attr.("phx-value-field"),
                do: ~s([phx-value-field="#{attr.("phx-value-field")}"]),
                else: ""
              )

          [
            %{
              node: attr.("phx-value-node"),
              value: attr.("phx-value-choice"),
              on?: attr.("checked") != nil,
              marked?: Enum.count(LazyHTML.query(label, ~s([data-test="grant-not-held"]))) == 1,
              selector: selector
            }
          ]

        [] ->
          []
      end
    end)
  end

  # What Aqua's grant holds for the files reagent, the part the Files and
  # Storage actions run on: its resources and limits, or :none once the
  # grant no longer reaches it.
  defp files_part_held(ctx) do
    [{_profile, head, _refs}] = aqua_grant!(Sanctum.Context.actor(ctx))
    %{"nodes" => nodes} = Jason.decode!(head.resolved_policy)
    soul = Prima.AgentRef.soul_ref()

    case Enum.filter(Map.keys(nodes), &String.starts_with?(&1, "r:local.files")) do
      [] ->
        :none

      [node] ->
        %{
          node: node,
          resources: Sanctum.Consent.BlobBuilder.node_resources(nodes, soul, node),
          limits: nodes[node]["limits"]
        }
    end
  end

  defp files_part!(ctx) do
    %{} = held = files_part_held(ctx)
    held
  end

  # Aqua's grant as it is stored: each of its profiles with the head
  # consent it holds, whole.
  defp aqua_grant!(actor) do
    {:ok, profiles} = Arca.ConsentStorage.profiles(actor, Prima.AgentRef.soul_ref())

    for profile <- profiles do
      {:ok, head, refs} = Arca.ConsentStorage.get_head(actor, profile.id)
      {profile, head, refs}
    end
  end

  defp listed(id, {:refused, sentence}, _row),
    do: %{"t" => "refused", "id" => id, "reason" => sentence}

  defp listed(id, {:signed_out, sentence}, _row),
    do: %{"t" => "refused", "id" => id, "reason" => sentence, "account" => "signed_out"}

  # The models `@listing` names, `default` the one the program takes when
  # a start names none.
  defp listed(id, {:default, default}, row),
    do: Map.put(listed(id, @listing, row), "default", default)

  # The models `@listing` names, with the access choices `access` in place
  # of the ones the row's driver lists.
  defp listed(id, {:access, access}, _row),
    do: %{
      "t" => "models",
      "id" => id,
      "models" => @listing,
      "access" => access,
      "account" => "signed_in"
    }

  # OpenCode's driver names no account, since OpenCode answers a session
  # with nothing signed in (apps/locus/keeper/cmd/cyfr-acp).
  defp listed(id, models, row) do
    driver = Arca.McpServerStorage.driver(row)
    answer = %{"t" => "models", "id" => id, "models" => models, "access" => driver_access(driver)}
    if driver == "cyfr-opencode", do: answer, else: Map.put(answer, "account", "signed_in")
  end

  # The one access choice each shipped driver lists, in its own words, as
  # the driver answers a listing (apps/locus/keeper/cmd).
  defp driver_access("cyfr-claude-code" <> _rest),
    do: [%{"id" => "default", "name" => "Default mode"}]

  defp driver_access("cyfr-codex" <> _rest),
    do: [%{"id" => "full-access", "name" => "Full access, no approvals"}]

  defp driver_access("cyfr-antigravity" <> _rest),
    do: [%{"id" => "full-access", "name" => "Full access, no approvals"}]

  defp driver_access("cyfr-opencode" <> _rest),
    do: [%{"id" => "full-access", "name" => "Full access, no approvals"}]

  defp driver_access("cyfr-cursor" <> _rest),
    do: [%{"id" => "full-access", "name" => "Full access, no approvals"}]

  # The text of each element `selector` finds, trimmed.
  defp texts(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  @backends_root :crypto.strong_rand_bytes(32)

  # The programs controller on a scripted backends service, put back
  # however the test ends; what the service is asked arrives here.
  defp backends! do
    Cyfr.Test.Lease.keep!()

    fake = ScriptedBackends.start(self(), @backends_root)

    ScriptedBackends.supervise_controller(
      url: fake.url,
      root: @backends_root,
      tick_ms: 3_600_000
    )

    assert_receive {:control, "reconcile", _reconcile, _fields}, 2_000
    fake
  end

  # The kept driven row of the program brain `name`, its command as the
  # brain's definition holds it (`Opus.Programs.Definition.brains/0`).
  defp brain_row!(ctx, name),
    do: program_row!(ctx, name, Opus.Programs.Definition.brain(name).command)

  # The athanor's kept driven program row `name`, as an install confirmed
  # on the Programs page leaves it.
  defp program_row!(ctx, name, command) do
    {:ok, row} =
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        transport: "program",
        mark: "driven",
        url: nil,
        home: "kept",
        config_json: Jason.encode!(%{"command" => command, "env" => %{}})
      })

    row
  end

  # A person's grant of `ref`, walked as their own page walks it.
  defp grant!(ctx, ref, over) do
    {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: ref})
    decisions = Map.merge(%{ref: ref}, over)
    {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

    {:ok, _} =
      Sanctum.Consent.Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })
  end

  # The tasks the page itself started on the console's supervisor since `before`
  # was read: a task names the process that started it first in its
  # `$callers`, which leaves out the tasks those tasks start in turn.
  defp page_tasks(%{pid: page}, before) do
    for pid <- Task.Supervisor.children(Prism.TaskSupervisor) -- before,
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        match?([^page | _], dictionary[:"$callers"]),
        do: pid
  end

  # The models a program lists unless a test names its own, for a test
  # above `@listing`.
  defp listing, do: @listing

  # The athanor's program rows of `name`.
  defp rows(ctx, name) do
    {:ok, rows} = Arca.McpServerStorage.list(Sanctum.Context.actor(ctx))
    Enum.filter(rows, &(&1.name == name))
  end

  # The one confirmation the page opened for `operation`, proven as the
  # person proves it, and used by the page's repeat of what waited on it.
  defp confirmed!(ctx, operation) do
    actor = Sanctum.Context.actor(ctx)
    open = fn -> Arca.PendingConfirmations.list_open(actor, ctx.user_id) end
    Prima.Test.Wait.wait_until(fn -> match?({:ok, [_ | _]}, open.()) end, 5_000, "the ask")
    assert {:ok, [%{ref: ref, operation: ^operation}]} = open.()

    Sanctum.TestContext.prove!(ctx, ref)

    Prima.Test.Wait.wait_until(
      fn -> match?({:ok, %{state: "consumed"}}, Arca.PendingConfirmations.get(actor, ref)) end,
      5_000,
      "the confirmation used"
    )
  end

  # What Restore shipped files asks before it restores.
  defp restore_shipped_ask,
    do: %{
      title: "Restore the shipped files?",
      sentence:
        "An edited copy of Aqua's own file or of the athanor's rules file, aqua/rules.md, " <>
          "goes back to what ships with the server. Crew members this athanor made and your " <>
          "packs of scrolls are kept.",
      label: "Restore shipped files"
    }

  # Whether the page holds no ask of a program, out or waiting.
  defp idle?(view), do: match?(%{out: nil, waiting: []}, :sys.get_state(view.pid).socket.assigns)
end
