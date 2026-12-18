# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# A store that cannot give the Aqua crew listing; every other read is the
# local adapter's.
defmodule PrismWeb.AquaLiveTest.UnreadableCrew do
  @moduledoc false
  use Arca.Storage.TestDouble

  @crew Aqua.Files.Path.crew_root()

  def list_typed(_actor, @crew), do: {:error, :eacces}
  def list_typed(actor, path), do: Arca.Adapters.Local.list_typed(actor, path)
end

# A model provider on loopback for a key's List its models: it answers the
# shipped OpenAI brain's `models` call as the test's mode says, and tells
# the test each call it took with the key it carried.
defmodule PrismWeb.AquaLiveTest.KeyProvider do
  @moduledoc false
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, {test, mode}) do
    ["Bearer " <> key] = get_req_header(conn, "authorization")
    send(test, {:upstream, conn.request_path, key})

    {status, body} =
      case mode do
        # A provider that names the key's last four characters as it refuses it.
        :hint ->
          {401, %{error: %{message: "Invalid key ending in " <> String.slice(key, -4, 4)}}}

        # A provider that echoes words of its own, and the key's end, as it refuses it.
        :echo ->
          {401, %{error: %{message: "echo-marker " <> String.slice(key, -4, 4)}}}

        # A provider that answers each call when the test says, and how.
        :reply ->
          send(test, {:respond, self()})

          receive do
            {:list, ids} -> {200, %{data: Enum.map(ids, &%{id: &1})}}
            :decline -> {401, %{error: %{message: "model listing declined"}}}
          after
            12_000 -> {503, %{error: %{message: "test timed out"}}}
          end

        # A provider that answers after a while, or when the test says.
        :slow ->
          receive do
            :done -> listed()
          after
            3_000 -> listed()
          end

        _listed ->
          listed()
      end

    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end

  defp listed, do: {200, %{data: [%{id: "m-test"}]}}
end

defmodule PrismWeb.AquaLiveTest do
  # The Aqua page shows the tree of the person's own athanor, and every
  # write lands there through the `aqua` and `notes` tools. These drive the LiveView
  # itself: a test of the tool alone cannot catch a handler that reads
  # the wrong context or a card that offers a verb the tool refuses.
  use PrismWeb.ConnCase, async: false

  @key_state ~s(#aqua-key-openai [data-test="key-state"])
  @models_unread ~s([data-test="models-unread"])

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

    refute Arca.exists?(Sanctum.Context.actor(their_ctx), Aqua.Files.Path.agent_file("tom"))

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
    refute Arca.exists?(Sanctum.Context.actor(their_ctx), Aqua.Files.Path.agent_file("tom"))
  end

  test "the person's browser setting stands beside the soul's capabilities, which leave the browser's actions to it",
       %{conn: conn} do
    user = test_user()
    mine = Sanctum.Test.People.athanor!(user.user_id)
    conn = log_in_user(conn, user)
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: mine.id}

    {view, _html} = mount_athanor(conn, "/aqua", mine)
    switch = ~s([data-test="aqua-browser-switch"])

    # Not added, the header offers the one thing to do, Add it, and no
    # switch reads On beside it.
    refute has_element?(view, switch)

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

    # N19: ticked, turning it off reads as what Aqua may do, never as Aqua
    # already stopped.
    assert texts(
             view,
             browser <> ~s( [data-key="browser.turn_off"] [data-test="aqua-entry-name"])
           ) == ["Turn the browser setting off"]

    assert has_element?(view, browser <> " summary", "not added yet")

    assert has_element?(
             view,
             browser <> ~s( a[href*="programs?add=browser&"]),
             "Add it"
           )

    # Added, the switch stands for the setting, which is on.
    {:ok, _row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: Opus.Programs.Definition.browser_name(),
        talk: "browser",
        home: "kept",
        command: "cyfr-browser",
        env: %{}
      })

    {view, _html} = mount_athanor(conn, "/aqua", mine)
    assert has_element?(view, switch <> ~s([aria-checked="true"]), "On")
    refute has_element?(view, browser <> " summary", "not added yet")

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

      # What the pull pulled is said below the offers, as its owner
      # answered it, once its row has gone.
      assert has_element?(
               view,
               ~s(#aqua-canvases [data-test="pull-receipt"]),
               "Pulled kanban 1.0.0."
             )

      for key <- ["daily", "workspace"],
          do: assert({"t:local.kanban", "kanban"} in canvas_choices(view, key), key)

      # Install switches no canvas: picking it is the person's own act.
      assert layout_keys(ctx) == picks
    end

    test "a canvas installed older than CYFR ships has Update to the shipped version, and one of the athanor's own newer than it has none",
         %{conn: conn, athanor: athanor, ctx: ctx} do
      installed!(ctx, "local", "canvas", %{"canvas" => %{}}, "0.10.0")
      shipped!([{"canvas", "0.10.1", %{"canvas" => %{}}}])
      {view, _html} = mount_athanor(conn, "/aqua", athanor)

      offer = "#aqua-canvas-offer-canvas"

      assert has_element?(
               view,
               offer <> ~s( [data-test="aqua-canvas-offer-version"]),
               "0.10.0 → 0.10.1"
             )

      assert has_element?(view, offer <> ~s( button[data-test="update"]), "Update")

      view |> element(offer <> " button") |> render_click()
      render_async(view, 10_000)

      assert "0.10.1" in versions_held(ctx, "canvas")
      refute has_element?(view, offer)

      # A version of the athanor's own above the shipped one sorts as the
      # newest held: nothing offers to bring the shipped one over it.
      installed!(ctx, "local", "canvas", %{"canvas" => %{}}, "0.10.2")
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
        PrismWeb.Ops.call_tool(ctx, "entry.pull", %{"reference" => "t:local.kanban:1.0.0"})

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
  # The worker service refuses every request while `fun` runs.
  defp with_refused_worker(fun) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    refused = %{Cyfr.Test.ScriptedWorker.endpoint() | url: "http://127.0.0.1:#{port}"}
    Prima.Test.Env.with_app_env(:cyfr, :locus_runtime_workers, [refused], fun)
  end

  # A worker service of the test's own: it takes each status request and
  # answers it only when the test says, with `refuse_status/1`.
  defp with_held_worker(fun) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, backlog: 32])

    {:ok, port} = :inet.port(listener)
    held = %{Cyfr.Test.ScriptedWorker.endpoint() | url: "http://127.0.0.1:#{port}"}
    Prima.Test.Env.with_app_env(:cyfr, :locus_runtime_workers, [held], fn -> fun.(listener) end)
  end

  defp status_request!(listener, limit \\ 2_000) do
    {:ok, socket} = :gen_tcp.accept(listener, limit)
    {:ok, request} = :gen_tcp.recv(socket, 0, 1_000)
    assert String.starts_with?(request, "POST " <> Prima.WorkerWire.worker_route(:status) <> " ")
    socket
  end

  defp refuse_status(socket) do
    body = Jason.encode!(Prima.WorkerWire.error(:malformed, %{"message" => "refused"}))

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <>
          body
      )

    :ok = :gen_tcp.close(socket)
  end

  # The listing runs a page has out: each is linked to the page that
  # asked (`PrismWeb.ModelCatalog.load/2`).
  defp listing_runs(view) do
    for run <- Task.Supervisor.children(Prism.TaskSupervisor),
        {:dictionary, dict} <- [Process.info(run, :dictionary)],
        [caller | _] <- [dict[:"$callers"]],
        caller == view.pid,
        {:links, links} <- [Process.info(run, :links)],
        view.pid in links,
        do: run
  end

  defp catalogue!(ctx, own, models) do
    :ok =
      PrismWeb.ModelCatalog.remember(ctx.instance, own.id, %{
        "models" => models,
        "refs" => %{"openai" => "r:local.openai"}
      })
  end

  defp remember_catalogue!(models, refs) do
    athanor = seated_athanor()

    :ok =
      PrismWeb.ModelCatalog.remember(Cyfr.Test.Instances.a(), athanor.id, %{
        "models" => models,
        "refs" => refs
      })

    on_exit(fn -> PrismWeb.ModelCatalog.forget(Cyfr.Test.Instances.a(), athanor.id) end)
  end

  # The runs of the brain `ref` in the person's athanor, oldest first.
  defp runs(ctx, ref) do
    Sanctum.Context.actor(ctx)
    |> Arca.Execution.list(status: :all)
    |> Enum.filter(&String.starts_with?(&1.reference, ref))
  end

  # What the page's picker offers, and the reference each provider names.
  defp picker(view) do
    assigns = :sys.get_state(view.pid).socket.assigns
    {assigns.models_by_provider, assigns.brain_refs}
  end

  # What a program with no sign-in answers its listing with.
  @signed_out "Claude Code is not signed in: sign it in on its terminal."

  @check_all ~s([data-test="check-all"])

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
          checking_all: nil,
          athanor: "home",
          model_errors: %{},
          model_refused: %{},
          models_loaded: true,
          models_unread: false,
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
          "driver" => Arca.ProgramStorage.driver(row),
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

  describe "a model list that cannot be read" do
    # An athanor of the test's own, still filling when the test says so:
    # its fill's end loads the catalogue again, with no press.
    setup %{conn: conn} = tags do
      user = test_user()
      own = Sanctum.Test.People.athanor!(user.user_id)
      conn = log_in_user(conn, user, athanor_id: own.id)
      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: own.id}

      if tags[:filling] do
        {:ok, _} =
          Arca.ProvisioningClaims.claim(
            Sanctum.Context.actor(ctx),
            "boot_elsewhere/own_held",
            "first_need",
            60_000,
            :none
          )
      else
        {:ok, _} = Sanctum.TestContext.mark_provisioned(own)
      end

      {:ok, _} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(:chat_fixture),
          %{
            name: "openai",
            version: "0.1.0",
            description: "A model reagent",
            manifest:
              Jason.encode!(%{"needs" => %{}, "caps" => %{"egress" => %{"domains" => []}}})
          },
          unit_files: Cyfr.Test.Guests.unit_files(:chat_fixture)
        )

      on_exit(fn -> PrismWeb.ModelCatalog.forget(ctx.instance, own.id) end)
      {:ok, conn: conn, ctx: ctx, own: own}
    end

    # Only the latest ask's answer speaks: the mount's ask, held, fails
    # after the fill's own ask has read the list, and changes nothing.
    @tag filling: true
    test "an earlier ask that fails after a later one read the list changes nothing",
         %{conn: conn, ctx: ctx, own: own} do
      with_held_worker(fn listener ->
        {view, _html} = mount_athanor(conn, "/aqua")
        first = status_request!(listener)
        [run] = listing_runs(view)
        watch = Process.monitor(run)
        catalogue!(ctx, own, %{"openai" => ["recovered"]})
        {:ok, _} = Sanctum.TestContext.mark_provisioned(own)
        settled(fn -> words(view, @key_state) == ["one model listed"] end, "the fill's list")

        refuse_status(first)
        assert_receive {:DOWN, ^watch, :process, ^run, _}, 2_000
        assert words(view, @key_state) == ["one model listed"]
        refute has_element?(view, @models_unread)
      end)
    end

    # A list read at the next load clears the sentence, with no press.
    @tag filling: true
    test "a list read at the next load clears the sentence without a press",
         %{conn: conn, ctx: ctx, own: own} do
      with_held_worker(fn listener ->
        {view, _html} = mount_athanor(conn, "/aqua")
        refuse_status(status_request!(listener))
        settled(fn -> has_element?(view, @models_unread) end, "the unread list")
        catalogue!(ctx, own, %{"openai" => ["recovered"]})
        {:ok, _} = Sanctum.TestContext.mark_provisioned(own)
        settled(fn -> words(view, @key_state) == ["one model listed"] end, "the fill's list")
        refute has_element?(view, @models_unread)
      end)
    end

    # A deadline is its ask's: the first load's, arriving while Try
    # again's ask is out, says nothing, and that ask's own speaks.
    test "the first load's deadline does not speak for Try again's ask", %{conn: conn} do
      with_held_worker(fn listener ->
        {view, _html} = mount_athanor(conn, "/aqua")
        refuse_status(status_request!(listener))
        settled(fn -> has_element?(view, @models_unread) end, "the unread list")

        view |> element(@models_unread <> " button") |> render_click()
        status_request!(listener)
        asks = :sys.get_state(view.pid).socket.assigns.asks

        send(view.pid, {:task_timeout, :models, asks - 1})
        assert words(view, @key_state) == ["Asking…"]

        send(view.pid, {:task_timeout, :models, asks})
        assert words(view, @key_state) == ["Ready"]
      end)
    end
  end

  describe "the athanor's page" do
    setup %{conn: conn} do
      user = test_user()
      conn = log_in_user(conn, user)
      athanor = seated_athanor()
      ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
      {:ok, conn: conn, ctx: ctx, athanor: athanor}
    end

    # A member on a key says what the page read of its key: a brain that
    # declares no need needs none, and nothing is called saved in an empty
    # Vault.
    test "a member on a brain that needs no key says so, never that a key is saved",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)
      assert {:ok, []} = Sanctum.Vault.list(ctx)
      assert {:ok, [%{need: nil}]} = Aqua.providers(ctx)

      {view, _html} = mount_athanor(conn, "/aqua")
      member = ~s(#aqua-card-brain [data-test="member-state"])
      header = ~s(#aqua-header [data-test="aqua-state"])
      settled(fn -> words(view, member) == ["No key needed"] end, "the member's word")
      assert words(view, header) == ["No key needed"]
    end

    # The Vault announces each change of an entry: a page already open reads
    # the key again, and says what a page opened now says.
    test "a key revoked or deleted in another view is read again on the open page",
         %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)
      entry = keyed_brain!(ctx)

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "Scout",
          "title" => "Scout",
          "brain_ref" => "r:local.openai",
          "model" => "open-1"
        })

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "member" => "Scout"
        })

      member = ~s(#aqua-card-Scout [data-test="member-state"])
      header = ~s(#aqua-header [data-test="aqua-state"])
      read = fn view -> {words(view, @key_state), words(view, member), words(view, header)} end
      auth = %{ctx | origin: :interactive}

      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> words(view, member) == ["Key saved"] end, "the key saved")
      assert {:ok, _} = Sanctum.Vault.revoke(auth, entry.id)

      {fresh, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> words(fresh, @key_state) == ["No key"] end, "a fresh page")
      gone = read.(fresh)
      assert gone == {["No key"], ["Not ready"], ["Not ready"]}
      settled(fn -> read.(view) == gone end, "the open page read again")

      assert {:ok, _took} = Sanctum.Vault.delete(auth, entry.id)
      assert {:ok, []} = Sanctum.Vault.list(ctx)
      settled(fn -> read.(view) == gone end, "after the delete")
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
            {%{"member" => "ghost"}, {:aqua_runs_on, :missing, "ghost"}, []},
            {%{"member" => "explorer"}, nil, ["Runs on Explorer · gemini · gemini-pro-latest"]}
          ] do
        {:ok, _} =
          Cyfr.Test.AquaTool.call(ctx, Map.merge(%{"action" => "update", "name" => "aqua"}, edit))

        send_update_agents(view, load: true)

        if reason,
          do: assert(said.(view) == Prima.Refusal.message(reason)),
          else: refute(has_element?(view, ~s(#aqua-card-aqua [data-test="aqua-runs-on-refused"])))

        # Runs on names a member the crew holds, never one it lacks.
        assert words(view, runs_on) == shown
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

    test "with its only crew member deleted, Aqua's page says neither that it runs on one " <>
           "nor to choose another",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "explorer")

      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      for call <- [
            %{"action" => "update", "name" => "aqua", "member" => "explorer"},
            %{"action" => "delete", "name" => "explorer"}
          ],
          do: assert({:ok, _} = Cyfr.Test.AquaTool.call(ctx, call))

      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, ~s([data-test="aqua-state"]), "Not ready") end, "Aqua")
      refute has_element?(view, ~s([data-test="crew-row"]))
      header = view |> element("#aqua-header") |> render()
      refute header =~ "Runs on"
      refute header =~ "another"
      refute header =~ "choose"
      assert header =~ "say which crew member Aqua runs on, making one if there is none"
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

    # A load asks each program whose row stands, and once that ask
    # answered the member's row and the program's row say what it was
    # answered, whatever the account cache holds: Not checked, with Try
    # again, when it was refused; Checking… while a press's ask runs;
    # signed out or signed in as the program said, the program's row
    # saying a signed-out program's own sentence under it.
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
      assert texts(view, brain <> ~s( [data-test="row-said"])) == [@signed_out]
      Cyfr.Test.Sandbox.end_views()

      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, state, "Ready") end)
      assert has_element?(view, brain <> ~s([data-state="signed_in"]), "Ready")
      Cyfr.Test.Sandbox.end_views()
    end

    # I6: a visit shows at once what was known of a program, the account
    # its driver last said, or neither where it listed before, and the
    # load's ask checks behind it; its answer then stands.
    test "a load shows what was known of a program at once while its ask checks behind it",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      :ok = member!(ctx, "claude-code")
      state = ~s(#aqua-card-claude-code [data-test="member-state"])
      brain = "#aqua-program-claude-code"
      kept = Prima.Instance.Wire.encode_home(ctx.instance, row.id)
      actor = Sanctum.Context.actor(ctx)
      account = Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, :account)
      :ok = Arca.Cache.put(account, :signed_in, 600_000)

      {view, _html} = mount_athanor(conn, "/aqua")
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}, 5_000
      settled(fn -> has_element?(view, state, "Ready") end, "what was known")
      assert has_element?(view, brain <> ~s([data-state="signed_in"]))
      refute has_element?(view, state, "Checking…")

      lists!(
        fake,
        row,
        fn -> has_element?(view, state, "Needs sign-in") end,
        {:signed_out, @signed_out}
      )

      Cyfr.Test.Sandbox.end_views()

      # Listed before without a word of its account: neither, at once.
      :ok = Opus.Brain.forget_known(ctx.instance, ctx.athanor_id, row.id)
      listing = Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, :listing)
      :ok = Arca.Cache.put(listing, %{models: [], access: [], default: nil, plan: nil}, 600_000)
      {view, _html} = mount_athanor(conn, "/aqua")
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => ^kept}, _fields}, 5_000
      settled(fn -> has_element?(view, brain <> ~s([data-state="installed"])) end, "neither")
      refute has_element?(view, state, "Checking…")
      loaded!(view, fake, [{row, {:refused, "Not now."}}])
      Cyfr.Test.Sandbox.end_views()
    end

    # A program whose driver speaks an older brain wire than this CYFR
    # did not list for that reason alone, and its row says so and what
    # brings it to this CYFR's release.
    test "a load whose program's driver speaks an older brain wire says so on its row",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      said = ~s(#aqua-program-claude-code [data-test="row-said"])

      sentence =
        "The program's driver speaks an older brain wire than this CYFR. Run `cyfr update` " <>
          "on the machine CYFR runs on, which brings the part that runs programs to this " <>
          "CYFR's release."

      {view, _html} = mount_athanor(conn, "/aqua")
      assert_receive {:session, "recv", %{"after" => 0}, _fields}, 5_000

      say(fake, row, %{
        "t" => "hello",
        "v" => Opus.Brain.Wire.version() - 1,
        "driver" => Arca.ProgramStorage.driver(row),
        "boot" => "b-old"
      })

      settled(fn -> texts(view, said) == [sentence] end, "the older wire's sentence")
      Cyfr.Test.Sandbox.end_views()
    end

    # Check again's checks run off the page and are watched: their task
    # lost before it answered ends Checking…, says so on each program's
    # row, offers Check again, and leaves the page standing. The task is
    # lost while its check waits on the program's driver: a kill inside
    # one of its queries would take the test's shared connection with it
    # (`Cyfr.Test.Sandbox`), and the page's next read would find no owner.
    test "a Check again whose task is lost ends Checking… and says no answer on its rows",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      brain = "#aqua-program-claude-code"
      check_all = ~s([data-test="check-all"])

      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, check_all, "Check again") and idle?(view) end)

      view |> element(check_all) |> render_click()
      assert has_element?(view, check_all, "Checking…")
      [task] = watched_tasks(view)
      hello!(fake, row)
      sent!("check")
      Process.exit(task, :kill)

      Prima.Test.Wait.wait_until(
        fn -> not Process.alive?(task) end,
        5_000,
        "the lost check"
      )

      assert Process.alive?(view.pid)

      Prima.Test.Wait.wait_until(
        fn -> has_element?(view, check_all, "Check again") end,
        5_000,
        "Check again offered"
      )

      assert has_element?(view, check_all <> ":not([disabled])")
      assert has_element?(view, brain <> ~s( [data-test="row-said"]), "No answer")
      Cyfr.Test.Sandbox.end_views()
    end

    # A Check again lost while its check's holder is still being started:
    # the holder watches its caller from its first moment, so it ends with
    # the lost task and leaves the row free for the next Check again.
    test "a Check again lost as its check starts leaves the next Check again free to check",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      said = ~s(#aqua-program-claude-code [data-test="row-said"])
      holders = Process.whereis(Opus.Brain.Holders)

      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, @check_all, "Check again") and idle?(view) end)

      :ok = :sys.suspend(holders)

      try do
        check_all!(view)
        [task] = watched_tasks(view)

        Prima.Test.Wait.wait_until(
          fn -> starting?(holders, task) end,
          5_000,
          "the check's holder asked for"
        )

        watch = Process.monitor(task)
        Process.exit(task, :kill)
        assert_receive {:DOWN, ^watch, :process, ^task, :killed}, 5_000
      after
        :ok = :sys.resume(holders)
      end

      Prima.Test.Wait.wait_until(fn -> texts(view, said) == ["No answer"] end, 5_000, "No answer")

      Prima.Test.Wait.wait_until(
        fn -> is_nil(Opus.Brain.whereis(ctx.instance, ctx.athanor_id, "check:" <> row.id)) end,
        5_000,
        "the lost check's holder ended"
      )

      check_all!(view)
      checked!(view, fake, row, %{"t" => "ready"})
      assert texts(view, said) == []
      Cyfr.Test.Sandbox.end_views()
    end

    # A second Check again while one is out starts no other check, and the
    # program's row says what its check refused with, as the program said
    # it, until a later check answers ready.
    test "a Check again while one is out starts nothing, and a ready answer takes back a refusal",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      said = ~s(#aqua-program-claude-code [data-test="row-said"])
      refusal = "The driver turned the check down."

      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, @check_all, "Check again") and idle?(view) end)

      check_all!(view)
      [task] = watched_tasks(view)
      render_click(view, "check_all", %{})
      assert watched_tasks(view) == [task]
      checked!(view, fake, row, %{"t" => "refused", "reason" => refusal})
      assert texts(view, said) == [refusal]

      check_all!(view)
      checked!(view, fake, row, %{"t" => "ready"})
      assert texts(view, said) == []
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

      # Its own terminal asks for no sign-in it does not need, and, once
      # its terminal runs, its Close says what it leaves running.
      own_terminal!(view)
      sign_in_terminal!(view)
      pane = ~s(#set-up-window [data-test="set-up-own-terminal"])
      assert has_element?(view, pane <> " h3", "Its own terminal")
      refute has_element?(view, pane, "Sign in to OpenCode")
      refute has_element?(view, pane, "Not signed in yet")

      assert has_element?(
               view,
               pane <> ~s( [data-test="set-up-terminal-state"]),
               "No sign-in needed"
             )

      assert has_element?(
               view,
               pane <> ~s( [data-test="set-up-terminal-close"]),
               "Close; its terminal keeps running, under Programs"
             )

      Cyfr.Test.Sandbox.end_views()
    end

    # The member's badge and the program's row say one thing of a program
    # whose last check failed, never that all is well with it.
    test "a member whose program failed its last check says so, not that it needs no sign-in",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "opencode")
      :ok = member!(ctx, "opencode")
      state = ~s(#aqua-card-opencode [data-test="member-state"])
      key = Arca.Cache.Keys.brain_known(Sanctum.Context.actor(ctx), row.id, row.epoch, :checked)
      :ok = Arca.Cache.put(key, %{at: DateTime.utc_now(), ready: false}, 600_000)

      {view, _html} = mount_athanor(conn, "/aqua")
      lists!(fake, row, fn -> has_element?(view, state, "Check failed") end)
      assert has_element?(view, "#aqua-program-opencode", "Check failed")
      refute has_element?(view, state, "No sign-in needed")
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
          "driver" => Arca.ProgramStorage.driver(row),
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

      # Nothing runs now, and Close says nothing of it.
      close = ~s(#set-up-window [data-test="set-up-terminal-close"])
      assert words(view, close) == ["Close"]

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

      {:ok, decisions} = Arca.DecisionLog.list(Sanctum.Context.actor(ctx), tool: "programs")
      refute Enum.any?(decisions, &(&1.action == "open"))

      # No terminal opened, so Close promises none.
      assert words(view, ~s(#set-up-window [data-test="set-up-terminal-close"])) == ["Close"]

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
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "idle-claude",
          talk: "brain",
          home: "kept",
          enabled: false,
          command: "cyfr-claude-code claude",
          env: %{}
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

    # The page wrote its own question; the owner's sentence is the one a
    # person reads, and what went is what the owner answers it removed.
    test "deleting a crew member asks in the owner's sentence and says what the owner removed",
         %{conn: conn, ctx: ctx} do
      :ok = member!(ctx, "explorer")
      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "explorer")

      view
      |> element("#aqua-card-explorer button[phx-click=ask_removal]", "Delete")
      |> render_click()

      assert ask_card(view) == %{
               title: "Delete the crew member explorer?",
               sentence:
                 "Its file is deleted and Aqua no longer hands it work. It cannot be brought back.",
               label: "Delete crew member"
             }

      assert {:ok, _} = get_agent(ctx, "explorer")
      answer_ask(view)

      settled(fn -> not has_element?(view, "#aqua-card-explorer") end, "the card to go")
      assert {:error, _} = get_agent(ctx, "explorer")
      assert render(view) =~ "Deleted the crew member &#39;explorer&#39;."
    end

    test "restoring the shipped files reverts an edited soul and keeps what the athanor made",
         %{conn: conn, ctx: ctx} do
      {:ok, %{"content" => shipped_prompt, "content_digest" => digest}} = get_agent(ctx, "aqua")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "content" => "Answer in French.",
          "expected_digest" => digest
        })

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "create",
          "name" => "scout"
        })

      {view, html} = mount_athanor(conn, "/aqua")
      assert html =~ "Restore shipped files"

      view |> element("#aqua-restore button[phx-click=ask_restore_shipped]") |> render_click()

      assert ask_card(view) ==
               restore_ask(
                 "What goes: aqua/aqua.md goes back to what ships. Kept: aqua/crew/scout.md.",
                 "Restore shipped files"
               )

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

      assert ask_card(view) ==
               restore_ask(
                 "What goes: aqua/rules.md goes back to what ships.",
                 "Restore shipped files"
               )

      assert {:ok, %{content: "Answer in French.\n"}} = Arca.Files.read(actor, "aqua/rules.md")
      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result")

      assert {:ok, %{content: ^shipped}} = Arca.Files.read(actor, "aqua/rules.md")
      assert has_element?(view, "#aqua-restore-result", "aqua/rules.md")
    end

    test "S25 full reset after editing the prompt tells the truth about switched-off tools",
         %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)
      {view, _} = mount_athanor(conn, "/aqua")

      view
      |> element(entry_box("#aqua-group-family-execution", "execution.run"))
      |> render_click()

      view
      |> with_target("#aqua-agents")
      |> render_click("editor_edit_prompt", %{"name" => "aqua"})

      view |> form("#prompt-editor form", %{"content" => "# Mine"}) |> render_submit()
      assert {:ok, %{"tools" => before, "content" => "# Mine"}} = get_agent(ctx, "aqua")
      refute "execution.run" in before

      view |> element("#aqua-restore button[phx-click=ask_restore_all]") |> render_click()
      promise = ask_card(view).sentence
      assert promise =~ "aqua/aqua.md goes back to what ships"
      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result")
      assert {:ok, %{"tools" => restored}} = get_agent(ctx, "aqua")

      refute "execution.run" in restored and promise =~ "what Aqua may use, are kept",
             "Run execution came back on after the card said " <> promise
    end

    test "S32 with just the second browser added the person can turn it off",
         %{conn: conn, ctx: ctx} do
      {:ok, _} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: Opus.Programs.Definition.browser_name(:apart),
          talk: "browser",
          home: "kept",
          command: "cyfr-browser",
          env: %{}
        })

      assert {:ok, true} = Aqua.BrowserSetting.allowed?(ctx)
      assert {:ok, _} = Opus.Browser.row(ctx.instance, ctx.athanor_id, :apart)
      {view, _} = mount_athanor(conn, "/aqua")

      assert has_element?(
               view,
               ~s(#aqua-group-family-browser a[href*="programs?add=browser&"]),
               "Add it"
             )

      assert has_element?(view, ~s([phx-click="browser_set"]))
      view |> element(~s([phx-click="browser_set"])) |> render_click()
      assert {:ok, false} = Aqua.BrowserSetting.allowed?(ctx)
    end

    test "S25 the reset promise when only the crew member and tool choice have changed",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)
      :ok = Cyfr.Test.AquaTool.switch!(ctx, "execution.run")
      assert {:ok, %{"tools" => before}} = get_agent(ctx, "aqua")
      refute "execution.run" in before
      {view, _} = mount_athanor(conn, "/aqua")
      view |> element("#aqua-restore button[phx-click=ask_restore_all]") |> render_click()
      promise = ask_card(view).sentence
      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result")
      assert {:ok, %{"tools" => restored}} = get_agent(ctx, "aqua")

      refute "execution.run" in restored and promise =~ "what Aqua may use, are kept",
             "Run execution came back on after the card said " <> promise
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

      # The crew it deletes stands on the card before the press.
      assert ask_card(view) ==
               restore_ask("What goes: aqua/crew/scout.md is deleted.", "Remove everything")

      assert {:ok, _} = get_agent(ctx, "scout")
      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result")

      assert {:error, _} = get_agent(ctx, "scout")
      settled(fn -> not has_element?(view, "#aqua-card-scout") end, "the scout card to go")
      refute has_element?(view, "#aqua-card-scout")
      assert has_element?(view, "#aqua-restore-result", "aqua/crew/scout.md")
    end

    # The card said "What goes: Nothing", and its press restored a rules
    # edit made in another tab after it: a reset takes no more than its
    # card showed, and anything changed since refuses it whole.
    test "a restore whose card said Nothing keeps a rules edit made after the card",
         %{conn: conn, ctx: ctx} do
      actor = Sanctum.Context.actor(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      view |> element("#aqua-restore button[phx-click=ask_restore_shipped]") |> render_click()
      assert ask_card(view).sentence =~ "What goes: Nothing."

      {:ok, _} = Arca.Files.write(actor, "aqua/rules.md", "A change after the card.\n")
      answer_ask(view)

      assert render(view) =~ "changed since you were shown it"

      assert {:ok, %{content: "A change after the card.\n"}} =
               Arca.Files.read(actor, "aqua/rules.md")

      refute has_element?(view, "#aqua-restore-result")
    end

    # Remove everything drew what it reverted and not what it kept, and a
    # named reset said only what it restored.
    test "a full and a named reset each draw what they reverted and what they kept",
         %{conn: conn, ctx: ctx} do
      {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "create", "name" => "scout"})
      {view, _html} = mount_athanor(conn, "/aqua")
      view |> element("#aqua-restore button[phx-click=ask_restore_all]") |> render_click()
      assert ask_card(view).sentence =~ "scout.md is deleted"
      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result", "scout.md")
      assert has_element?(view, "#aqua-restore-result", "Kept (0)")

      # A crew member of a seed of the test's own, held and then edited:
      # its card offers Revert to shipped, a reset by its name.
      seed = Cyfr.Test.SeedBundle.isolate_from!(Application.fetch_env!(:arca, :seed_path))
      File.mkdir_p!(Path.join(seed, "aqua/crew"))
      File.write!(Path.join(seed, "aqua/crew/guide.md"), "---\ntitle: Guide\n---\n")

      {:ok, %{takes: %{"shown" => shown}}} =
        Sanctum.Catalog.describe(ctx, "aqua.reset", %{"name" => "guide"})

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "reset", "name" => "guide", "shown" => shown})

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "guide", "title" => "Mine"})

      {view, _html} = mount_athanor(conn, "/aqua")
      edit!(view, "guide")

      view
      |> element("#aqua-card-guide button[phx-click=ask_removal]", "Revert to shipped")
      |> render_click()

      answer_ask(view)

      settled(
        fn -> render(view) =~ "Restored to what ships: aqua/crew/guide.md. Kept: nothing." end,
        "the named reset's receipt"
      )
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
        Arca.get(Sanctum.Context.actor(ctx), Aqua.Files.Path.crew_file("scout"))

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

      # The page read the page nothing has written yet, and the call log
      # holds that read as answered, never as a failed one.
      {:ok, reads} = Sanctum.CallLog.list(ctx, tool: "notes")
      assert [%{status: "success"} | _] = Enum.filter(reads, &(&1.action == "read"))
      assert Enum.reject(reads, &(&1.status == "success")) == []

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

      {:ok, _} = Arca.Test.Deletion.delete(actor, learned.id)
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

    # A refused list read as "Nothing kept yet", and a refused page as an
    # empty one with an editor to write over it.
    test "notes and a pinned page the store cannot give say so, and offer no editor",
         %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.keep(ctx, "plan", "Ship Friday.")
      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "We plan a trip.", [], revision: 0)
      Arca.Repo.query!("DROP TABLE fenced_documents")

      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(view, "#aqua-notes-unread", "The notes could not be read")
      refute has_element?(view, "#aqua-notes", "Nothing kept yet.")
      assert has_element?(view, "#aqua-about-unread", "The page could not be read")
      refute has_element?(view, "#aqua-about button[phx-click=about_edit]")
      refute has_element?(view, "#aqua-about", "Nothing pinned yet.")
    end

    # The list was its first page alone: note 101 was never reachable.
    test "the notes list reads on past its first page", %{conn: conn, ctx: ctx} do
      for n <- 1..101,
          do: {:ok, _} = Aqua.Notes.keep(ctx, "n" <> String.pad_leading("#{n}", 3, "0"), "x")

      {view, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, "#aqua-notes button[phx-value-name=n100]")
      refute has_element?(view, "#aqua-notes button[phx-value-name=n101]")

      view |> element("#aqua-notes-more") |> render_click()

      assert has_element?(view, "#aqua-notes button[phx-value-name=n101]")
      assert has_element?(view, "#aqua-notes button[phx-value-name=n001]")
      refute has_element?(view, "#aqua-notes-more")
    end

    # A refresh after an unrelated forget moved the open editor's
    # revision, so a blank save erased a page pinned elsewhere since.
    test "an open page editor saves against the page it opened with, whatever refreshes under it",
         %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.keep(ctx, "plan", "Dinner.")
      {view, _html} = mount_athanor(conn, "/aqua")
      view |> with_target("#aqua-notes-section") |> render_click("about_edit", %{})

      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Newer text.", [], revision: 0)
      view |> element("#aqua-notes button[phx-click=ask_note_forget]") |> render_click()
      answer_ask(view)
      assert {:error, _} = Aqua.Notes.read(ctx, "plan")

      assert has_element?(view, "#aqua-about-form")
      view |> form("#aqua-about-form", %{"content" => ""}) |> render_submit()
      assert {:ok, %{content: "Newer text."}} = Aqua.Notes.pinned(ctx)
    end

    # An Edit event queued behind the refused read opened a blank editor
    # over a page that was never read.
    test "an Edit that arrives after a refused read opens no editor", %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.pin(ctx, "about-you", "Read me.", [], revision: 0)
      Arca.Repo.query!("DROP TABLE fenced_documents")
      {view, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, "#aqua-about-unread")
      view |> with_target("#aqua-notes-section") |> render_click("about_edit", %{})
      refute has_element?(view, "#aqua-about-form")
    end

    # A second Show more read page one again and appended it.
    test "Show more pressed twice appends the next page once", %{conn: conn, ctx: ctx} do
      for n <- 1..101, do: {:ok, _} = Aqua.Notes.keep(ctx, "n#{n}", "x")
      {view, _html} = mount_athanor(conn, "/aqua")

      for _ <- 1..2,
          do: view |> with_target("#aqua-notes-section") |> render_click("notes_more", %{})

      assert view |> element("#aqua-notes summary") |> render() =~ "(101)"
      refute has_element?(view, "#aqua-notes-more")
    end

    # The page's question is the owner's sentence, word for word.
    test "forgetting a note asks in notes.forget's own sentence", %{conn: conn, ctx: ctx} do
      {:ok, _} = Aqua.Notes.keep(ctx, "plan", "Dinner.")
      {view, _html} = mount_athanor(conn, "/aqua")
      view |> element("#aqua-notes button[phx-click=ask_note_forget]") |> render_click()
      assert ask_card(view).sentence == Sanctum.Catalog.words("notes.forget").sentence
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

      # Another attempt holds the athanor's claim, so a read of its agents
      # seeds no Aqua again (`Aqua.Files.Seed`): the store answers as the
      # delete left it.
      {:ok, _held} =
        Arca.ProvisioningClaims.claim(
          Sanctum.Context.actor(ctx),
          "boot_elsewhere/seed_held",
          "first_need",
          60_000,
          :none
        )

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

      # Another attempt holds the athanor's claim, so a read of its agents
      # seeds no Aqua again (`Aqua.Files.Seed`): the crew member the person
      # made is no unit that ships.
      {:ok, _held} =
        Arca.ProvisioningClaims.claim(
          Sanctum.Context.actor(ctx),
          "boot_elsewhere/seed_held",
          "first_need",
          60_000,
          :none
        )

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
      # need and no key saved for it yet.
      publish_brain!(ctx, "openai", %{
        "api_key" => %{
          "type" => "api_key:newmodel.test",
          "reason" => "to call the model with your key",
          "fields" => ["NEWMODEL_API_KEY"],
          "required" => true,
          "hosts" => ["api.newmodel.example"]
        }
      })

      # The install task answers under the focus it started with, with the
      # owner's receipt: the version it resolved and a dependency it could
      # not pull, which the page says as a warning.
      tag = CyfrWeb.ContextGuard.capture(:sys.get_state(view.pid).socket)

      send(
        view.pid,
        {:brain_installed, tag, ref,
         {:ok, %{entry_ref: "r:local.openai:1.0.0", failed_pulls: ["r:local.tokenizer:2.0.0"]}}}
      )

      html = settled_render(view)
      assert html =~ "Pulled openai 1.0.0."

      assert has_element?(
               view,
               ~s(#aqua-card-aqua [data-test="pull-receipt-failed"][role="alert"]),
               "Could not pull its dependency tokenizer 2.0.0"
             )

      refute has_element?(view, "#aqua-card-aqua", "not installed here yet")
      assert has_element?(view, "#aqua-card-aqua", "the model has no key yet")
      refute has_element?(view, "#aqua-card-aqua button[phx-click=install_brain]")

      # And the way on is live: Connect leads to the key rows, which list
      # the release that landed with what it needs, and its row's Add key
      # leads to the Vault page, where the key is made.
      assert has_element?(view, ~s(#aqua-card-aqua a[data-test="connect"][href="#aqua-keys"]))
      assert has_element?(view, "#aqua-key-openai", "to call the model with your key")
      route = Sanctum.Tenancy.Athanors.route_slug(seated_athanor())

      assert has_element?(
               view,
               ~s(#aqua-key-openai a[data-test="add-key"][href="/a/#{route}/vault?need=r%3Alocal.openai"]),
               "Add key"
             )
    end

    # The row of a brain whose key is saved, in each state the page can
    # hold for it (`PrismWeb.AquaLive.programs_panel/1`): only a provider
    # that listed models says how many, and only a refused key of the
    # person's own is theirs to replace.
    test "a saved key reads one state at a time: asked, not listed yet, models listed, no models, " <>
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

      # The page's first listing is still out.
      assert row.(%{models_loaded: false}) == %{state: ["Asking…"], replace: []}

      # The listing came back with nothing for it: no answer of the
      # person's covers its line yet.
      assert row.(%{}) == %{state: ["Not listed yet"], replace: []}

      assert row.(%{models_by_provider: %{"openai" => ["m-1", "m-2"]}}) ==
               %{state: ["2 models listed"], replace: []}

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
      assert %{state: ["Not listed yet"]} = row.(%{providers: {:ok, [shared]}})

      # A brain that takes no key has none saved and none to replace.
      keyless = %{brain | need: nil}
      assert %{state: ["Ready"]} = row.(%{providers: {:ok, [keyless]}})

      assert row.(Map.put(refused, :providers, {:ok, [keyless]})) ==
               %{state: ["Not connected"], replace: []}

      # Beside a refused or unanswered row's words, what its provider said,
      # as text, the Rotate line kept; no other row says one.
      said = fn assigns ->
        %{providers: {:ok, [brain]}}
        |> Map.merge(assigns)
        |> panel_html()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#aqua-key-openai [data-test="key-answer"]))
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
      end

      assert said.(refused) == ["invalid x-api-key"]
      assert said.(Map.put(refused, :providers, {:ok, [shared]})) == ["invalid x-api-key"]

      assert said.(%{model_errors: %{"openai" => "500 <i>Internal</i> Server Error"}}) ==
               ["500 <i>Internal</i> Server Error"]

      assert said.(%{}) == []
      assert said.(%{models_by_provider: %{"openai" => ["m-1"]}}) == []
    end

    # OpenRouter lists its models to any key, a made-up one included, so a
    # listing proves nothing of the key: the row says what was shown and
    # never that the key works. Add key and Change key carry the brain's
    # reference to the Vault's form, which reads its declared need there,
    # and the row's line about the key is shown whole.
    test "a key's row says how many models were listed, never connected, and its way to the " <>
           "Vault carries the brain's need" do
      need = %{
        qualifier: "openrouter.ai",
        reason: "to call the OpenRouter API with your key (openrouter.ai/settings/keys)"
      }

      brain = %{
        provider: "openrouter",
        ref: "r:local.openrouter",
        need: need,
        state: :ready,
        shared: nil
      }

      listed = for n <- 1..466, do: "vendor/model-#{n}"

      html =
        panel_html(%{providers: {:ok, [brain]}, models_by_provider: %{"openrouter" => listed}})

      text = fn tree, selector ->
        tree
        |> LazyHTML.query(selector)
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
      end

      state = ~s(#aqua-key-openrouter [data-test="key-state"])
      listed_tree = LazyHTML.from_fragment(html)

      assert text.(listed_tree, state) == ["466 models listed"]
      refute html =~ "Connected"

      vault = "/a/home/vault?" <> URI.encode_query(%{"need" => "r:local.openrouter"})

      assert listed_tree
             |> LazyHTML.query(~s(#aqua-key-openrouter a[data-test="change-key"]))
             |> LazyHTML.attribute("href") == [vault]

      # A key never listed in this view says so, not that it was never asked.
      unlisted = %{providers: {:ok, [brain]}} |> panel_html() |> LazyHTML.from_fragment()
      assert text.(unlisted, state) == ["Not listed yet"]

      missing =
        %{providers: {:ok, [%{brain | state: :needs_key}]}}
        |> panel_html()
        |> LazyHTML.from_fragment()

      assert missing
             |> LazyHTML.query(~s(#aqua-key-openrouter a[data-test="add-key"]))
             |> LazyHTML.attribute("href") == [vault]

      # The line about the key, whole, cut by nothing and hidden at no width.
      line = ~s(#aqua-key-openrouter [data-test="key-need"])
      assert text.(missing, line) == ["a key: " <> need.reason]
      [class] = missing |> LazyHTML.query(line) |> LazyHTML.attribute("class")
      classes = String.split(class)
      refute "truncate" in classes
      refute Enum.any?(classes, &(&1 == "hidden" or String.ends_with?(&1, ":hidden")))

      # The words a person reads of OpenRouter's listing, as 2.0.4 ships them:
      # it needs no key, and nothing says it lists what a key reaches.
      seed = Path.expand("../../../../../seed/entries/local/r/openrouter/2.0.4", __DIR__)
      manifest = seed |> Path.join("cyfr-manifest.json") |> File.read!() |> Jason.decode!()
      readme = File.read!(Path.join(seed, "README.md"))
      [models] = manifest["examples"]["model:chat/chat@1.0.0#models"]
      [_, described] = manifest["examples"]["model:chat/chat@1.0.0#describe"]

      for said <- [manifest["description"], models["description"], described["description"]] do
        assert said =~ "needs no key"
        refute said =~ ~r/key reaches|takes the key/
      end

      assert readme =~ "`models` lists OpenRouter's models"
      refute readme =~ ~r/key reaches|takes the key/
    end

    # A key's List its models (`PrismWeb.AquaLive.programs_panel/1`): offered
    # where no answer of the person's covers the key yet, gone while it is
    # out and disabled on every other key, and offered again beside the
    # answer's own sentence when its run listed nothing, the person's no
    # among them; the catalogue's refused row is the catalogue's alone, with
    # no press.
    test "a key's List its models: offered never asked, out while asking, and again beside " <>
           "the sentence its run answered" do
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
          buttons:
            words.(
              ~s(#aqua-key-openai [data-test="list-models"], #aqua-key-openai [data-test="change-key"])
            ),
          replace: words.(~s(#aqua-key-openai [data-test="replace-key"]))
        }
      end

      assert row.(%{}) ==
               %{
                 state: ["Not listed yet"],
                 buttons: ["List its models", "Change key"],
                 replace: []
               }

      assert row.(%{key_asks: %{"openai" => {:asking, make_ref(), 1}}}) ==
               %{state: ["Asking…"], buttons: ["Change key"], replace: []}

      no = "The person answered no to this call"

      assert row.(%{key_asks: %{"openai" => {:failed, no}}}) ==
               %{state: [no], buttons: ["List its models", "Change key"], replace: []}

      assert row.(%{key_asks: %{"openai" => {:failed, "invalid x-api-key"}}}) ==
               %{
                 state: ["invalid x-api-key"],
                 buttons: ["List its models", "Change key"],
                 replace: []
               }

      # A sentence is text, never markup.
      assert row.(%{key_asks: %{"openai" => {:failed, "<b>500</b> Internal Server Error"}}}) ==
               %{
                 state: ["<b>500</b> Internal Server Error"],
                 buttons: ["List its models", "Change key"],
                 replace: []
               }

      # A shared key has no Change key; its press is the same.
      shared = %{brain | shared: %{owner: "Mira", person_daily: nil}}

      assert row.(%{providers: {:ok, [shared]}, key_asks: %{"openai" => {:failed, no}}}) ==
               %{state: [no], buttons: ["List its models"], replace: []}

      # Another key's press out: this one's is shown, disabled.
      other = %{brain | provider: "openrouter", ref: "r:local.openrouter"}

      disabled =
        %{providers: {:ok, [brain, other]}, key_asks: %{"openrouter" => {:asking, make_ref(), 1}}}
        |> panel_html()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#aqua-key-openai [data-test="list-models"][disabled]))

      assert Enum.count(disabled) == 1

      # The catalogue's own refused row offers no press.
      assert %{state: ["Not connected"], buttons: ["Change key"]} =
               row.(%{model_refused: %{"openai" => "invalid x-api-key"}})

      # A brain that takes no key is never asked by a press.
      assert %{state: ["Ready"], buttons: []} = row.(%{providers: {:ok, [%{brain | need: nil}]}})
    end

    # A member's row reads its key as the key's row reads it, and Aqua on
    # it reads the same.
    test "a crew member on a key whose provider is not connected is not ready, and says why in " <>
           "the key row's words",
         %{conn: conn, ctx: ctx} do
      # Aqua as it ships.
      aqua_shipped!(ctx)
      ref = "r:local.openai"
      publish_brain!(ctx, "openai", %{})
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
        fn -> has_element?(view, row <> ~s( [data-test="member-state"]), "No key needed") end,
        "ready"
      )

      assert has_element?(view, aqua, "No key needed")
      assert has_element?(view, row <> ~s( [data-test="aqua-runs-here"]))
      socket = :sys.get_state(view.pid).socket
      tag = CyfrWeb.ContextGuard.capture(socket.assigns.context)
      refs = %{"refs" => %{"openai" => ref}}

      # Each answer is a catalogue asked after the one before it.
      for {{answer, down}, later} <-
            Enum.with_index(
              [
                {%{"refused" => %{"openai" => "invalid x-api-key"}}, "openai is not connected."},
                {%{"models" => %{"openai" => []}}, "openai answered with no models."},
                {%{"errors" => %{"openai" => "the listing did not answer"}},
                 "openai gave no answer."},
                {%{"models" => %{"openai" => ["m-1"]}}, nil}
              ],
              1
            ) do
        send(
          view.pid,
          {:list_models_result, tag, socket.assigns.asks + later, {:ok, Map.merge(refs, answer)}}
        )

        if down do
          settled(fn -> words(view, row <> ~s( [data-test="member-down"])) == [down] end, down)
          assert has_element?(view, row <> ~s( [data-test="member-state"]), "Not ready")
          assert has_element?(view, aqua, "Not ready")
          assert has_element?(view, run_on <> "[disabled]")
        else
          settled(fn -> not has_element?(view, row <> ~s( [data-test="member-down"])) end, "up")
          assert has_element?(view, row <> ~s( [data-test="member-state"]), "No key needed")
          assert has_element?(view, aqua, "No key needed")
          assert has_element?(view, run_on <> ":not([disabled])")
        end
      end

      Cyfr.Test.Sandbox.end_views()
    end

    test "a provider that lists no models is not connected, and its row says no models",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      publish_brain!(ctx, "openai", %{})
      remember_catalogue!(%{"openai" => []}, %{"openai" => ref})

      {view, _html} = mount_athanor(conn, "/aqua")
      state = ~s(#aqua-key-openai [data-test="key-state"])
      settled(fn -> words(view, state) == ["No models"] end, "the empty list")
      assert has_element?(view, ~s([data-test="new-member-waits"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # A key saved and never asked: the page's listing runs nothing for it
    # (no answer of the person's covers its line), and its row's List its
    # models runs the brain once as Aqua in the person's own watched
    # context, where a line no answer covers asks them on their card. Its
    # models fill the row, and the crew form offers the key.
    test "a key never listed reads not listed yet, and its List its models runs the brain as " <>
           "Aqua on the press, says a failure in its answer's own words with the press again, " <>
           "and offers the key to the crew form once listed",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"

      publish_brain!(ctx, "openai", %{
        "api_key" => %{
          "type" => "api_key:keyed.test",
          "reason" => "to call the model with your key",
          "fields" => ["KEYED_API_KEY"],
          "required" => true,
          "hosts" => ["api.keyed.example"]
        }
      })

      {:ok, _entry} =
        Sanctum.TestContext.create_vault(ctx, %{
          name: "keyed key",
          kind: "api_key",
          provider_hint: "keyed.test",
          fields: %{"KEYED_API_KEY" => "sk-made-up"},
          destination: %{"hosts" => ["api.keyed.example"]},
          disclose: true
        })

      {view, _html} = mount_athanor(conn, "/aqua")
      key = "#aqua-key-openai"
      state = key <> ~s( [data-test="key-state"])
      settled(fn -> words(view, state) == ["Not listed yet"] end, "the listing's answer")
      assert has_element?(view, ~s([data-test="new-member-waits"]))
      assert runs(ctx, ref) == []

      # A press whose run lists nothing reads what the host answered, with
      # the press again, and is never the catalogue's refused row.
      failed =
        with_refused_worker(fn ->
          view |> element(key <> ~s( [data-test="list-models"])) |> render_click()

          Prima.Test.Wait.wait_until(
            fn -> words(view, state) not in [["Not listed yet"], ["Asking…"]] end,
            10_000,
            "the press's failure"
          )

          words(view, state)
        end)

      assert failed == ["The execution engine is unavailable — retry shortly"]
      assert has_element?(view, key <> ~s( [data-test="list-models"]))
      refute has_element?(view, key <> ~s( [data-test="replace-key"]))

      view |> element(key <> ~s( [data-test="list-models"])) |> render_click()

      Prima.Test.Wait.wait_until(
        fn -> words(view, state) == ["one model listed"] end,
        10_000,
        "the press's listing"
      )

      assert [_ | _] = listed = runs(ctx, ref)
      assert Enum.all?(listed, &match?(%{caller: "agent:aqua", origin: "interactive"}, &1))
      refute has_element?(view, key <> ~s( [data-test="list-models"]))
      refute has_element?(view, ~s([data-test="new-member-waits"]))
      assert has_element?(view, "#aqua-new-member-open")
      Cyfr.Test.Sandbox.end_views()
    end

    # The worker cannot be reached, so the listing answers its error: the
    # page says the models cannot be read where they would be, and calls
    # no brain ready; Try again asks again, and a list read stands.
    test "a model list that cannot be read is said so, and Try again reads it again",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      publish_brain!(ctx, "openai", %{})
      state = ~s(#aqua-key-openai [data-test="key-state"])

      view =
        with_refused_worker(fn ->
          {view, _html} = mount_athanor(conn, "/aqua")
          settled(fn -> words(view, state) != ["Asking…"] end, "the listing's answer")
          view
        end)

      assert words(view, state) == ["Not read"]

      assert words(view, ~s([data-test="models-unread"])) == [
               "The models these keys list cannot be read right now. Try again"
             ]

      remember_catalogue!(%{"openai" => ["m-1"]}, %{"openai" => ref})
      view |> element(~s([data-test="models-unread"] button)) |> render_click()
      settled(fn -> words(view, state) == ["one model listed"] end, "the list read again")
      refute has_element?(view, ~s([data-test="models-unread"]))
      Cyfr.Test.Sandbox.end_views()
    end

    # Each ask carries its number and its answer comes back with it, so
    # of two answers the one asked last stands, whichever arrives last.
    test "an answer asked before the page's latest ask does not replace what that ask said, " <>
           "whichever arrives last, and one asked after does",
         %{conn: conn, ctx: ctx} do
      ref = "r:local.openai"
      publish_brain!(ctx, "openai", %{})
      remember_catalogue!(%{"openai" => ["previous-model"]}, %{"openai" => ref})
      {view, _html} = mount_athanor(conn, "/aqua")
      standing = fn -> words(view, ~s(#aqua-key-openai [data-test="key-state"])) end
      settled(fn -> standing.() == ["one model listed"] end, "the first catalogue")
      socket = :sys.get_state(view.pid).socket
      tag = CyfrWeb.ContextGuard.capture(socket.assigns.context)
      latest = socket.assigns.asks

      listed = %{"models" => %{"openai" => ["previous-model"]}, "refs" => %{"openai" => ref}}

      refused = %{
        "refs" => %{"openai" => ref},
        "refused" => %{"openai" => "invalid x-api-key"}
      }

      catalogue = &send(view.pid, {:list_models_result, tag, &1, {:ok, &2}})

      # Two catalogues out at once: A asked under the working key, the key
      # rotated, B asked; B's refusal arrives first and A's list after it.
      catalogue.(latest, refused)
      assert standing.() == ["Not connected"]
      catalogue.(latest - 1, listed)
      assert standing.() == ["Not connected"]
      assert elem(picker(view), 0) == %{}

      # The page's next ask replaces what it holds.
      render_click(view, "read_models")
      assert standing.() == ["one model listed"]
      assert elem(picker(view), 0) == %{"openai" => ["previous-model"]}

      Cyfr.Test.Sandbox.end_views()
    end

    # Only Aqua's own brains are brains: another publisher's reagent of a
    # brain's name is never offered.
    test "another publisher's reagent of a brain's name is not offered",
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

      publish_brain!(ctx, "openai", %{})

      {view, _html} = mount_athanor(conn, "/aqua")
      assert row_ids(view, "#aqua-keys > div") == ["aqua-key-openai"]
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

      # No own or shared entry fits its need: Add key leads to the Vault
      # page, where the key is made.
      route = Sanctum.Tenancy.Athanors.route_slug(seated_athanor())

      assert has_element?(
               view,
               ~s(#aqua-key-openai a[data-test="add-key"][href="/a/#{route}/vault?need=r%3Alocal.openai"]),
               "Add key"
             )

      # A brain installed afterwards is offered with no change to the page.
      publish_brain!(ctx, "openrouter", %{})

      {view, _html} = mount_athanor(conn, "/aqua")
      assert row_ids(view, "#aqua-keys > div") == ["aqua-key-openai", "aqua-key-openrouter"]
      assert has_element?(view, "#aqua-key-openrouter", "needs nothing to connect")
      assert has_element?(view, ~s(#aqua-key-openai [data-test="add-key"]), "Add key")
      refute has_element?(view, ~s(#aqua-key-openrouter [data-test="add-key"]))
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

    # A brain that needs nothing of the person is ready as it is installed:
    # no press connects it, and the page's listing asks for its models.
    test "a brain that needs nothing is ready with no press, and connected once it answers",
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

      assert has_element?(view, key <> ~s([data-state="ready"]))
      assert has_element?(view, key, "needs nothing to connect")
      refute has_element?(view, key <> ~s( [data-test="add-key"]))

      Prima.Test.Wait.wait_until(
        fn -> words(view, state) == ["one model listed"] end,
        10_000,
        "the brain connected"
      )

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
    # writes nothing. Chosen for Aqua, the member asks nothing, and Aqua
    # answers on the program.
    test "a program brain signs in from its row, Make writes the member the person names, " <>
           "and Aqua answers on it",
         %{conn: conn, ctx: ctx} do
      on_exit(fn ->
        Cyfr.Test.AquaTool.call(ctx, %{"action" => "update", "name" => "aqua", "member" => nil})
      end)

      # The fill over a seed whose hands Aqua's tools need are installed;
      # the seed's own member stands on a brain not installed here.
      Cyfr.Test.SeedBundle.lay!(~w(files http))
      :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)

      :ok =
        Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())

      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Aqua.Files.Index.sync(ctx)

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

      # Chosen for Aqua: nothing is asked.
      actor = Sanctum.Context.actor(ctx)

      view
      |> element(card <> ~s( [data-test="run-aqua-on"]), "Run Aqua on #{member}")
      |> render_click()

      runs_on = "Runs on #{member} · #{title} · Opus"

      settled(
        fn -> words(view, ~s(#aqua-header [data-test="aqua-runs-on"])) == [runs_on] end,
        "Aqua on #{member}"
      )

      settled(
        fn -> has_element?(view, ~s(#aqua-header [data-test="aqua-state"]), "Ready") end,
        "Aqua seated"
      )

      assert has_element?(
               view,
               card <> ~s( [data-test="aqua-runs-here"]),
               "Aqua runs on #{member}"
             )

      # Aqua answers, its turn on the program the member names.
      person = %{ctx | origin: :interactive}
      {:ok, thread} = Arca.Test.Days.thread(actor)

      assert {:ok, %{accepted: true, admitted: :turn, turn_id: turn_id}} =
               Aqua.Runner.send_message(person, thread.id, "@aqua hello", :no_chat, [])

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
      :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Aqua.Files.Index.sync(ctx)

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

      settled(fn -> has_element?(view, state, "No key needed") end, "ready again")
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
      entry = keyed_brain!(ctx)
      form = "#aqua-new-member"
      on_exit(fn -> Cyfr.Test.AquaTool.call(ctx, %{"action" => "delete", "name" => "Late"}) end)

      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, form, "Late", "reagent:openai")
      {:ok, _} = Arca.VaultStorage.set_status(Sanctum.Context.actor(ctx), entry.id, "revoked")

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
      entry = keyed_brain!(ctx)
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

      {:ok, _} = Arca.VaultStorage.set_status(Sanctum.Context.actor(ctx), entry.id, "revoked")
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
      {:ok, bytes} = Arca.get(actor, Aqua.Files.Path.crew_file("Opus"))

      view |> element("#aqua-restore button[phx-click=ask_restore_shipped]") |> render_click()

      assert ask_card(view) ==
               restore_ask(
                 "What goes: Nothing. Kept: aqua/crew/Opus.md.",
                 "Restore shipped files"
               )

      answer_ask(view)
      assert has_element?(view, "#aqua-restore-result", "Kept (1)")
      assert render(view) =~ "aqua/crew/Opus.md"
      assert {:ok, ^bytes} = Arca.get(actor, Aqua.Files.Path.crew_file("Opus"))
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
      {:ok, _} = Aqua.Files.Index.sync(ctx)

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
    # nothing. Its access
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
      :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Aqua.Files.Index.sync(ctx)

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
      :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
      {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
      {:ok, _} = Aqua.Files.Index.sync(ctx)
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
        # The fill over a seed whose hands Aqua's tools need are installed.
        Cyfr.Test.SeedBundle.lay!(~w(files http))
        :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)

        :ok =
          Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())

        {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
        {:ok, _} = Aqua.Files.Index.sync(ctx)

        fake = backends!()
        from_row = brain_row!(ctx, from)
        to_row = brain_row!(ctx, to)
        [from_access] = driver_access(Arca.ProgramStorage.driver(from_row))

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
    # runs on: choosing one asks nothing.
    test "choosing the crew member Aqua runs on asks nothing",
         %{conn: conn, ctx: ctx} do
      publish_brain!(ctx, "openai", %{})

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

    test "the prompt editor is a dialog with a sibling backdrop and an Escape of its own",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/aqua")
      refute has_element?(view, "#prompt-editor")

      view
      |> with_target("#aqua-agents")
      |> render_click("editor_edit_prompt", %{"name" => "aqua"})

      assert has_element?(view, "#prompt-editor textarea[name=content]")

      # A click into the textarea must not cancel: no cancel binding sits on
      # an ancestor of the content — the backdrop is a sibling. Escape is
      # the dialog's own cancel, which its hook answers with the editor's
      # cancel (`data-cancel`), so the editor closes as its Cancel closes it.
      refute has_element?(view, "#prompt-editor[phx-click]")
      refute has_element?(view, "#prompt-editor [phx-click-away]")
      assert has_element?(view, ~s(#prompt-editor[phx-hook="Sheet"]))

      [cancel] =
        view
        |> element("#prompt-editor")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-cancel")

      assert [["push", %{"event" => "editor_cancel_prompt"}]] = Jason.decode!(cancel)

      view |> with_target("#aqua-agents") |> render_click("editor_cancel_prompt", %{})
      refute has_element?(view, "#prompt-editor")
    end

    # N19: "Prompt saved." speaks of its own save: opened again, the
    # editor says nothing of the last one, and a save lost to a change
    # made elsewhere leaves no success behind.
    test "no stale success after an edit loses a conflict", %{conn: conn, ctx: ctx} do
      {view, _} = mount_athanor(conn, "/aqua")
      agents = with_target(view, "#aqua-agents")
      render_click(agents, "editor_edit_prompt", %{"name" => "aqua"})
      view |> form("#prompt-editor form", %{"content" => "# Mine"}) |> render_submit()
      assert has_element?(view, "#aqua-header", "Prompt saved.")
      render_click(agents, "editor_edit_prompt", %{"name" => "aqua"})
      {:ok, %{"content_digest" => read}} = get_agent(ctx, "aqua")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "content" => "# Theirs",
          "expected_digest" => read
        })

      html = view |> form("#prompt-editor form", %{"content" => "# Again"}) |> render_submit()
      assert html =~ "The prompt changed since you opened it"
      render_click(agents, "editor_cancel_prompt", %{})
      refute has_element?(view, "#aqua-header", "Prompt saved.")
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

      {:ok, %{"content_digest" => read}} = get_agent(ctx, "aqua")

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "content" => "# Theirs",
          "expected_digest" => read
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
          Aqua.Files.Path.agent_file("explorer"),
          "---\ntitle: Explorer\n---\n\nYou are the explorer.\n"
        )

      {view, _html} = mount_athanor(conn, "/aqua")

      settled(fn -> has_element?(view, "#aqua-refused-explorer") end, "the explorer's sentence")

      assert has_element?(
               view,
               "#aqua-refused-explorer[data-test=crew-refused]",
               Aqua.Files.Agent.prompt_refused("explorer")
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
          Aqua.Files.Path.soul_file(),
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
          Aqua.Files.Path.soul_file(),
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

    # Chosen again, a program shows the models it listed last while it is
    # asked: what the form shows is not yet what Make takes, so Make waits
    # for this ask's list and the form says so.
    test "while a program is asked again the form says so and Make waits for its list",
         %{conn: conn, ctx: ctx} do
      fake = backends!()
      row = brain_row!(ctx, "claude-code")
      brain = "program:claude-code"
      new = "#aqua-new-member"
      listed = new <> ~s( option[value="opus"])
      waits = new <> ~s( [data-test="make-waits"])
      make = new <> ~s( button[type="submit"])

      {view, _html} = mount_athanor(conn, "/aqua")
      choose!(view, new, "Maker", brain)
      lists!(fake, row, fn -> has_element?(view, make <> ":not([disabled])") end)
      refute has_element?(view, waits)

      view |> form(new, %{"name" => "Maker", "brain" => ""}) |> render_change()
      view |> form(new, %{"name" => "Maker", "brain" => brain}) |> render_change()
      settled(fn -> has_element?(view, waits) end, "the program asked again")
      assert has_element?(view, listed)
      assert has_element?(view, waits, "You can make the crew member once it is here.")
      assert has_element?(view, make <> "[disabled]")

      # A press already on its way writes nothing and says nothing failed.
      pick = %{"name" => "Maker", "brain" => brain, "model" => "opus"}
      html = view |> with_target("#aqua-agents") |> render_submit("make_member", pick)
      refute html =~ "nothing was changed"
      assert {:error, _} = get_agent(ctx, "Maker")

      lists!(fake, row, fn -> has_element?(view, make <> ":not([disabled])") end)
      refute has_element?(view, waits)
      assert view |> form(new, pick) |> render_submit() =~ "Made Maker."
      assert {:ok, %{"model" => "opus"}} = get_agent(ctx, "Maker")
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
      confirmed!(ctx, "programs.create")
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
      assert has_element?(view, "#set-up-sign-in", "Waiting for the code")

      # While the code's call runs, the step says so, and the field is the
      # browser's, so what was pasted stays in it.
      view |> form("#set-up-code", %{"code" => "code-canary-9e2c"}) |> render_submit()
      assert has_element?(view, ~s(#set-up-code [data-test="set-up-finish"][disabled]))

      assert has_element?(
               view,
               ~s(#set-up-sign-in [data-test="set-up-state"]),
               "Checking the code…"
             )

      refute has_element?(view, "#set-up-sign-in", "Waiting for the code")

      assert has_element?(
               view,
               ~s(#set-up-code input#set-up-code-field[name="code"][phx-update="ignore"])
             )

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
               "Check failed"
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

      {:ok, records} = Sanctum.CallLog.list(ctx, tool: "programs")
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
      aqua_shipped!(ctx)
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

    # N19: Edit prompt's Save closes the editor and says the prompt was
    # saved, beside the button that opened it.
    test "Edit prompt's Save says the prompt was saved", %{conn: conn, ctx: ctx} do
      aqua_shipped!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")
      view |> element("#aqua-header [phx-click=editor_edit_prompt]") |> render_click()

      view
      |> form(~s(form[phx-submit="editor_save_prompt"]))
      |> render_submit(%{"content" => "Keep it warm."})

      refute has_element?(view, ~s(form[phx-submit="editor_save_prompt"]))

      assert has_element?(
               view,
               ~s(#aqua-header [data-test="notice"][role="status"]),
               "Prompt saved."
             )
    end

    # Each MCP server of the athanor is a group of its own: its tools, then
    # its resources and its prompts, off until the person switches them on
    # there, one entry or the whole group in one update; an entry that
    # cannot be handed says why, and a server that does not answer says so
    # once, its entries already on the list still there to switch off.
    test "each MCP server is a group of its own, its offerings off until switched on there",
         %{conn: conn, ctx: ctx} do
      # Aqua as setup leaves it: shipped, with the list it ships with,
      # which every switch here moves past.
      aqua_shipped!(ctx)
      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(
               view,
               ~s(#aqua-may-use [data-test="aqua-no-servers"] a[href$="/mcp-servers"]),
               "MCP servers"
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

    # Aqua stands on no grant of its own. On a ready brain, what Aqua may
    # use draws no grant line and no Grant for Aqua, and a switch moved off
    # and on again says on, nothing of a grant; a model key's Add key
    # leads to the Vault page.
    test "the page draws no grant for Aqua, and a model key's Add key leads to the Vault page",
         %{conn: conn, ctx: ctx} do
      soul_on_open!(ctx)

      publish_brain!(ctx, "openrouter", %{
        "api_key" => %{
          "type" => "api_key:keyed.test",
          "reason" => "to call the model with your key",
          "fields" => ["KEYED_API_KEY"],
          "required" => true,
          "hosts" => ["api.keyed.example"]
        }
      })

      {view, _html} = mount_athanor(conn, "/aqua")
      group = "#aqua-group-family-schedule"

      settled(
        fn -> has_element?(view, ~s(#aqua-header [data-test="aqua-state"]), "No key needed") end,
        "Aqua ready with no grant of its own"
      )

      switch_to!(view, group, "Off")
      switch_to!(view, group, "On")
      render_async(view, 5_000)
      settled(fn -> texts(view, group <> "-switch") == ["On"] end, "the switch on")

      refute has_element?(view, ~s(#aqua-may-use [data-test="aqua-grant-held"]))
      refute has_element?(view, ~s([data-test="aqua-grant"]))
      refute render(view) =~ "not in your grant"
      refute render(view) =~ "not granted"

      route = Sanctum.Tenancy.Athanors.route_slug(seated_athanor())

      assert has_element?(
               view,
               ~s(#aqua-key-openrouter a[data-test="add-key"][href="/a/#{route}/vault?need=r%3Alocal.openrouter"]),
               "Add key"
             )

      assert has_element?(view, "#aqua-key-openrouter", "to call the model with your key")
      Cyfr.Test.Sandbox.end_views()
    end

    # The soul's tools mode heads what Aqua may use: automatic while the
    # soul's file sets none, and a press writes manual into it, which a
    # page opened afterwards reads. No crew member's card carries one.
    test "the tools mode heads what Aqua may use, reads automatic when none is set, " <>
           "and a press writes manual",
         %{conn: conn} do
      {view, html} = mount_athanor(conn, "/aqua")
      mode = "#aqua-may-use #aqua-tools-mode"

      assert has_element?(view, mode <> ~s([data-mode="automatic"]))
      assert has_element?(view, mode <> ~s( [role="switch"][aria-checked="false"]), "Automatic")

      # At the head of the list, before every group of it, and nowhere else.
      {at, _} = :binary.match(html, ~s(id="aqua-tools-mode"))
      {group, _} = :binary.match(html, ~s(id="aqua-group-))
      assert at < group
      refute has_element?(view, ~s([id^="aqua-card-"] #aqua-tools-mode))

      view |> element("#aqua-tools-mode-switch") |> render_click()
      assert has_element?(view, mode <> ~s([data-mode="manual"]))

      # Written into the soul's file: a page opened now reads it.
      {fresh, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(fresh, mode <> ~s([data-mode="manual"]))
      assert has_element?(fresh, mode <> ~s( [role="switch"][aria-checked="true"]), "Manual")
    end

    # The switches bind what reaches a brain through CYFR: a program
    # brain's own tools and setup are its program's, which its driver
    # allows, so the header does not claim them. Manual's line says what
    # `Aqua.Loop.Policy` does: an offered call asks first unless a standing
    # answer covers it, and a `ui` call, which only shows something, never
    # asks.
    test "what Aqua may use says its switches bind CYFR's tools and servers, " <>
           "and Manual says which calls it asks before",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(
               view,
               "#aqua-may-use p",
               "Offered to Aqua and every crew member. These switches bind CYFR's tools " <>
                 "and your MCP servers, not a program's own tools or setup."
             )

      view |> element("#aqua-tools-mode-switch") |> render_click()

      assert has_element?(
               view,
               "#aqua-tools-mode p",
               "Manual: Aqua asks you before each tool call, unless your answer for that " <>
                 "tool stands or the call only shows you something."
             )
    end

    # A no on a card binds the reagent that asked, never the program a
    # member runs on: said once, with the place that does limit it.
    test "what Aqua may use says a program can still reach a host a card refused, and " <>
           "where its hosts are set",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/aqua")

      assert has_element?(
               view,
               "#aqua-may-use p",
               "A program can still reach a host you said no to on a card. To limit that, set " <>
                 "its Hosts in Programs, under Settings."
             )
    end

    # An Always given on a card for one of Aqua's own tools stands for every
    # later turn: the person sees it where the tools are turned on and off,
    # and removes it there.
    test "an answer that stands for one of Aqua's tools is listed under the tools mode and " <>
           "removed there",
         %{conn: conn} do
      {view, _html} = mount_athanor(conn, "/aqua")
      refute has_element?(view, ~s([data-test="aqua-answers"]))

      ctx = :sys.get_state(view.pid).socket.assigns.context

      step = %{
        turn_id: "trn_aqua_answers",
        step_id: "stp_1",
        deadline: DateTime.add(DateTime.utc_now(), 600, :second)
      }

      request = %{
        line: {:tool, "notes.pin"},
        summary: "Aqua asks to call notes.pin",
        operation: "notes.pin",
        masked: false,
        request_digest: String.duplicate("a", 64)
      }

      {:pending, ref} = Sanctum.Questions.ask_step(%{ctx | origin: :interactive}, step, request)

      {:ok, always} =
        Prima.Question.Answer.decode(%{
          "effect" => "allow",
          "lasts" => "always",
          "covers" => "this_caller"
        })

      {:ok, _} = Sanctum.Questions.answer(ctx, ref, always)

      {fresh, _html} = mount_athanor(conn, "/aqua")
      row = ~s(#aqua-tools-mode [data-test="aqua-answer"][data-line="tool notes.pin"])
      assert has_element?(fresh, row, "notes.pin")
      assert has_element?(fresh, row, "Always allowed")

      fresh |> element(row <> " button", "Remove") |> render_click()
      refute has_element?(fresh, row)
      assert {:ok, %{answers: []}} = Sanctum.Questions.answers(ctx)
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
        Arca.ConnectionStorage.update(Sanctum.Context.actor(ctx), "docs", %{enabled: false})

      send(view.pid, {:refresh, :agents})
      settled(fn -> has_element?(view, docs <> ~s([data-state="off"])) end, "turned off")
      assert entries(view, docs) == [{"docs:search", true}]

      # A connection is turned on in its own row, on the MCP servers page.
      assert has_element?(
               view,
               docs <> ~s( [data-test="aqua-group-state"] a[href$="/mcp-servers?name=docs"]),
               "MCP servers"
             )

      assert has_element?(
               view,
               docs <> " summary",
               "turned off, 1 entry kept on for when it is back"
             )

      :ok = Agent.update(hold, fn _ -> false end)
      for {:holding, "held", stub} <- drain_holding(), do: send(stub, :go)
      Cyfr.Test.Sandbox.end_views()
    end

    test "a single refresh on each kind of server notice", %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/aqua")
      assert has_element?(view, "#aqua-header")
      pid = view.pid

      session = :trace.session_create(:review_counts, self(), [])
      on_exit(fn -> :trace.session_destroy(session) end)
      :trace.process(session, pid, true, [:call])
      :trace.function(session, {PrismWeb.Ops, :call_tool, 3}, true, [])
      :trace.function(session, {Aqua, :model_status, 2}, true, [])
      agent = Sanctum.Context.actor(ctx)

      for {topic, notice, expected} <- [
            {Cyfr.Bus.connections(agent), Cyfr.Bus.Connections.new(agent, :changed),
             ["connections.list", "programs.list"]},
            {Cyfr.Bus.program_rows(agent), Cyfr.Bus.ProgramRows.new(agent, :changed),
             ["connections.list", "programs.list"]}
          ] do
        :ok = Cyfr.Bus.broadcast(agent, topic, notice)
        render(view)
        render(view)
        marker = :trace.delivered(session, pid)
        assert_receive {:trace_delivered, ^pid, ^marker}, 2_000

        calls =
          for {:trace, ^pid, :call, {mod, fun, [context, op | _]}} <-
                elem(Process.info(self(), :messages), 1) do
            assert context.athanor_id == ctx.athanor_id
            assert context.user_id == ctx.user_id
            assert context.instance.id == ctx.instance.id
            if {mod, fun} == {Aqua, :model_status}, do: :model_status, else: op
          end

        assert calls == expected

        for _ <- calls do
          assert_receive {:trace, ^pid, :call, _}, 1_000
        end
      end

      Cyfr.Test.Sandbox.end_views()
    end

    # N3: a page left open hears a server removed, on the topics that
    # announce it, a connection's and a program row's, and says the
    # server's entries still on the list are no longer here, without a
    # reload.
    test "a page left open says a removed server's tools are no longer here",
         %{conn: conn, ctx: ctx} do
      offering_server!(ctx, "docs", ["search", "fetch"])
      offering_server!(ctx, "more", ["read"])

      {:ok, _} =
        Cyfr.Test.AquaTool.call(ctx, %{
          "action" => "update",
          "name" => "aqua",
          "tools_add" => ["docs:search", "more:read"]
        })

      docs = "#aqua-group-server-docs"
      more = "#aqua-group-server-more"
      {view, _html} = mount_athanor(conn, "/aqua")
      settled(fn -> has_element?(view, docs <> ~s([data-state="answered"])) end, "answered")
      settled(fn -> has_element?(view, more <> ~s([data-state="answered"])) end, "answered")

      # Removed through its operation, which says so on the connections'
      # topic.
      assert {:ok, %{deleted: "docs"}} =
               Opus.ToolServers.Provider.handle("connections", ctx, %{
                 "action" => "delete",
                 "name" => "docs"
               })

      settled(fn -> has_element?(view, docs <> ~s([data-state="gone"])) end, "docs gone")
      assert has_element?(view, docs <> " summary", "no longer here")
      assert entries(view, docs) == [{"docs:search", true}]

      # A program row's notice is heard the same way.
      actor = Sanctum.Context.actor(ctx)
      {:ok, _} = Arca.ConnectionStorage.delete(actor, "more")

      Cyfr.Bus.broadcast(
        actor,
        Cyfr.Bus.program_rows(actor),
        Cyfr.Bus.ProgramRows.new(actor, :changed)
      )

      settled(fn -> has_element?(view, more <> ~s([data-state="gone"])) end, "more gone")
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
  # resources and prompts and lists `tools` by name: a connection. Silent,
  # it answers nothing, and its client gives up on it after half a second.
  # Held, while the Agent `:hold` holds true, each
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
      Arca.ConnectionStorage.insert(
        Sanctum.Context.actor(ctx),
        Map.merge(
          %{cap: 0, name: name, url: "http://127.0.0.1:#{stub.port}/#{name}"},
          if(silent?, do: %{timeout_ms: 500}, else: %{})
        )
      )

    on_exit(fn ->
      Opus.ToolServers.ServerSupervisor.stop(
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

  # Aqua as it ships, as a person's setup leaves it.
  defp aqua_shipped!(ctx) do
    Cyfr.Test.SeedBundle.lay!(~w(files http))
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)
  end

  # Aqua as it ships, seated on a crew member of its own on the brain
  # `openai`, with its one model, which needs nothing of the person.
  defp soul_on_open!(ctx) do
    aqua_shipped!(ctx)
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
      "driver" => Arca.ProgramStorage.driver(row),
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

  # The brain `openai` installed, as the card's read of a
  # brain's options lists it, with two models and the options its
  # `describe` declares for each.
  defp described_open!(ctx, options_by_model) do
    publish_brain!(ctx, "openai", %{})

    remember_catalogue!(%{"openai" => ["open-1", "open-2"]}, %{
      "openai" => "r:local.openai:0.1.0"
    })

    described!(ctx, "r:local.openai:0.1.0", options_by_model)
  end

  # The brain `openai`, which needs nothing of the person, with the one
  # model the kept catalogue lists for it.
  defp open_brain!(ctx) do
    publish_brain!(ctx, "openai", %{})
    remember_catalogue!(%{"openai" => ["open-1"]}, %{"openai" => "r:local.openai:0.1.0"})
  end

  # The brain `openai`, which needs a key, with the person's own entry
  # fitting it and the one model the kept catalogue lists for it: the
  # entry.
  defp keyed_brain!(ctx) do
    publish_brain!(ctx, "openai", %{
      "api_key" => %{
        "type" => "api_key:keyed.test",
        "reason" => "to call the model with your key",
        "fields" => ["KEYED_API_KEY"],
        "required" => true,
        "hosts" => ["api.keyed.example"]
      }
    })

    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "keyed key",
        kind: "api_key",
        provider_hint: "keyed.test",
        fields: %{"KEYED_API_KEY" => "sk-keyed"},
        destination: %{"hosts" => ["api.keyed.example"]},
        disclose: true
      })

    remember_catalogue!(%{"openai" => ["open-1"]}, %{"openai" => "r:local.openai:0.1.0"})
    entry
  end

  # The person's post to `member`, in its own thread off a room, answered
  # on the brain `openai`, a worker playing the brain's answer.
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
          content: task,
          payload: %{"from_turn" => Cyfr.Test.Asking.turn!(ctx)}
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
    :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), Aqua.Files.Path.soul_file())
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)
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
                "driver" => Arca.ProgramStorage.driver(row),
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
              "driver" => Arca.ProgramStorage.driver(row),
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
              "driver" => Arca.ProgramStorage.driver(row),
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
              "driver" => Arca.ProgramStorage.driver(row),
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
  # (`Aqua.Models.capabilities/5`), a whole description as the scripted
  # brain's describe answers it (its window, streaming), since a turn on
  # that model reads the same entry, forgotten when the test ends.
  defp described!(ctx, resolved, options_by_model) do
    on_exit(fn ->
      Arca.Cache.delete_match({ctx.instance.id, {:model_caps, ctx.athanor_id, :_, :_, :_}})
    end)

    for {model, options} <- options_by_model,
        do:
          Arca.Cache.put(
            {ctx.instance.id, {:model_caps, ctx.athanor_id, resolved, model, nil}},
            %{Aqua.Models.none() | context_window: 200_000, streaming: true, options: options},
            600_000
          )

    :ok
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
    driver = Arca.ProgramStorage.driver(row)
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

  # The kept brain row of the program brain `name`, its command as the
  # brain's definition holds it (`Opus.Programs.Definition.brains/0`).
  defp brain_row!(ctx, name),
    do: program_row!(ctx, name, Opus.Programs.Definition.brain(name).command)

  # The athanor's kept brain program row `name`, as an install confirmed
  # on the Programs page leaves it.
  defp program_row!(ctx, name, command) do
    {:ok, row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        talk: "brain",
        home: "kept",
        command: command,
        env: %{}
      })

    row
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
    {:ok, rows} = Arca.ProgramStorage.list(Sanctum.Context.actor(ctx))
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

  # What a restore asks before it restores: `aqua.reset`'s words, then
  # what its owner reads the reset would take.
  defp restore_ask(facts, label),
    do: %{
      title: "Restore what ships?",
      sentence:
        "What goes is lost: an edited copy goes back to what ships with the server, and a " <>
          "crew member listed as deleted cannot be brought back. Packs of scrolls, and what Aqua " <>
          "may use, are kept. " <>
          facts,
      label: label
    }

  # Whether `task`'s request to start a holder waits in the suspended
  # holders' supervisor's mailbox.
  defp starting?(holders, task) do
    {:messages, messages} = Process.info(holders, :messages)
    Enum.any?(messages, &match?({:"$gen_call", {^task, _}, {:start_child, _}}, &1))
  end

  # Whether the page holds no ask of a program, out or waiting.
  defp idle?(view), do: match?(%{out: nil, waiting: []}, :sys.get_state(view.pid).socket.assigns)

  # Check again pressed: it reads Checking… and takes no press meanwhile.
  defp check_all!(view) do
    view |> element(@check_all) |> render_click()
    assert has_element?(view, @check_all <> "[disabled]", "Checking…")
  end

  # Check again's check answered as the program's driver answers it,
  # with `said`, until Check again is offered again.
  defp checked!(view, fake, row, said) do
    drives!(
      fake,
      row,
      fn -> has_element?(view, @check_all <> ":not([disabled])", "Check again") end,
      %{"check" => &Map.put(said, "id", &1["id"])}
    )
  end

  @loopback_key "sk-loopback-key-7n4GjQn4WbA9"
  @list_models ~s(#aqua-key-openai [data-test="list-models"])
  @other_list_models ~s(#aqua-key-openrouter [data-test="list-models"])
  @one_model "one model listed"
  @answered_no "The person answered no to this call"

  describe "a key's List its models, against its provider" do
    # The shipped OpenAI brain, its calls sent to a provider of the test's
    # own on loopback (`KeyProvider`), and a key the person's own or shared
    # with them by the administrator, one the person has never been asked
    # about. A second brain on the same key with `two`; the catalogue read
    # before any brain is installed with `before_install`.
    setup tags do
      Cyfr.Test.Sandbox.stop_work_on_exit()

      server =
        start_supervised!(
          {Bandit,
           plug: {PrismWeb.AquaLiveTest.KeyProvider, {self(), tags[:mode]}},
           scheme: :http,
           ip: {127, 0, 0, 1},
           port: 0,
           startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      admin = ChatFixture.administrator!()
      user = test_user()
      conn = log_in_user(tags.conn, user)
      own = seated_athanor()
      ctx = %{Sanctum.TestContext.local(:prism) | user_id: user.user_id, athanor_id: own.id}
      on_exit(fn -> PrismWeb.ModelCatalog.forget(ctx.instance, own.id) end)

      if tags[:before_install] do
        :ok = PrismWeb.ModelCatalog.load(ctx, 1)
        assert_receive {:list_models_result, _tag, 1, {:ok, %{"refs" => refs}}}, 5_000
        refute Map.has_key?(refs, "openai")
      end

      loopback_brain!(ctx, port, "openai", tags[:deadline] || "3m")
      if tags[:two], do: loopback_brain!(ctx, port, "openrouter", "3m")
      owner = if tags[:shared], do: admin, else: ctx

      {:ok, entry} =
        Sanctum.TestContext.create_vault(owner, %{
          name: "test key",
          kind: "api_key",
          provider_hint: "openai.com",
          fields: %{"OPENAI_API_KEY" => @loopback_key},
          destination: %{
            "hosts" => ["127.0.0.1"],
            "scheme" => "http",
            "port" => port,
            "methods" => ["GET"],
            "paths" => ["/v1/"]
          }
        })

      if tags[:shared] do
        {:ok, _share} =
          Sanctum.TestContext.confirming(
            admin,
            &Sanctum.Shares.create(&1, %{entry_id: entry.id, audience: "everyone"})
          )
      end

      %{conn: conn, ctx: ctx}
    end

    # A shared key's provider that refuses it in words of its own, which
    # name the key's last four characters: the row says the provider's
    # sentence as it gave it, with the press again.
    @tag mode: :hint, shared: true
    test "a press its provider refused reads the provider's own sentence, a shared key's too",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_once")
      assert_receive {:upstream, "/v1/models", @loopback_key}, 10_000
      assert key_answered(view) == "Invalid key ending in " <> String.slice(@loopback_key, -4, 4)
      assert has_element?(view, @list_models)
      Cyfr.Test.Sandbox.end_views()
    end

    # The person's own no reads as the host answered it, with the press
    # again.
    test "the person's no reads the host's own words for it, with the press again",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      view |> element(~s([data-test="prompt-dismiss"])) |> render_click()
      assert key_answered(view) == @answered_no
      refute_received {:upstream, _path, _key}
      assert has_element?(view, @list_models)
      Cyfr.Test.Sandbox.end_views()
    end

    # Only the page's latest ask speaks: a press answered after a later
    # listing was asked changes nothing the listing set, and its row reads
    # what that listing says.
    @tag mode: :reply
    test "a press answered after a later listing keeps the listing's newer models",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_always_this_caller")
      assert_receive {:respond, press}, 8_000
      Sanctum.Notify.broadcast(ctx.instance, ctx.athanor_id, :athanor_changed, %{})
      assert_receive {:respond, listing}, 8_000
      send(listing, {:list, ["new-one", "new-two"]})

      Prima.Test.Wait.wait_until(
        fn -> elem(picker(view), 0)["openai"] == ["new-one", "new-two"] end,
        5_000,
        "the later listing"
      )

      newer = picker(view)
      assert key_words_of(view) == "2 models listed"
      send(press, {:list, ["old"]})

      Prima.Test.Wait.wait_until(
        fn -> :sys.get_state(view.pid).socket.assigns.key_asks == %{} end,
        5_000,
        "the press's answer"
      )

      assert {picker(view), key_words_of(view)} == {newer, "2 models listed"}
      Cyfr.Test.Sandbox.end_views()
    end

    @tag mode: :reply
    test "a press answered after a later listing refused the key leaves the refusal",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_always_this_caller")
      assert_receive {:respond, press}, 8_000
      Sanctum.Notify.broadcast(ctx.instance, ctx.athanor_id, :athanor_changed, %{})
      assert_receive {:respond, listing}, 8_000
      send(listing, :decline)

      Prima.Test.Wait.wait_until(
        fn -> key_words_of(view) == "Not connected" end,
        5_000,
        "the later refusal"
      )

      send(press, {:list, ["old"]})

      Prima.Test.Wait.wait_until(
        fn -> :sys.get_state(view.pid).socket.assigns.key_asks == %{} end,
        5_000,
        "the press's answer"
      )

      assert {key_words_of(view), elem(picker(view), 0)} == {"Not connected", %{}}
      Cyfr.Test.Sandbox.end_views()
    end

    # Any other press that lists nothing reads what its run answered: here
    # the brain's own deadline, its card left open, so the sentence a run
    # left at its question closes with, as the run's own record holds it.
    @tag deadline: "3s"
    test "a press that runs out its deadline reads the host's words for it, with the press again",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      words = key_answered(view)
      [run] = runs(ctx, "r:local.openai")

      assert words == Opus.Close.unanswered_sentence(false)
      assert run.error_message == words
      refute_received {:upstream, _path, _key}
      assert has_element?(view, @list_models)
      Cyfr.Test.Sandbox.end_views()
    end

    # The catalogue was kept before the brain was installed, so it names no
    # reference for it: the press's models reach the crew form with their
    # brain, as the catalogue's would.
    @tag before_install: true
    test "a key listed by its press is offered to the crew form", %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_once")
      assert key_answered(view) == @one_model
      assert picker(view) == {%{"openai" => ["m-test"]}, %{"openai" => "r:local.openai"}}
      assert has_element?(view, "#aqua-new-member-open")
      Cyfr.Test.Sandbox.end_views()
    end

    # An Always given on the press's card, the page closed while the
    # provider answers: no catalogue kept from before the press outlives it.
    @tag mode: :slow
    test "a page closed after Always, while its provider answers, reloads listed",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_always_this_caller")
      assert_receive {:upstream, "/v1/models", @loopback_key}, 10_000
      close_page(view)

      Prima.Test.Wait.wait_until(
        fn -> Enum.all?(runs(ctx, "r:local.openai"), &terminal?/1) end,
        10_000,
        "closed"
      )

      key_page(conn, @one_model)
      Cyfr.Test.Sandbox.end_views()
    end

    # Another page read the catalogue while the press's card was open, and
    # kept it: the press's answer drops it, so the Always given there lists.
    test "a catalogue read while the press's card is open does not outlive its Always",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      _other = key_page(conn)
      key_choose(view, "allow_always_this_caller")
      assert key_answered(view) == @one_model
      key_page(conn, @one_model)
      Cyfr.Test.Sandbox.end_views()
    end

    # One press out at a time: every other key's press is shown disabled
    # while it is, and a second press of the same key runs nothing.
    @tag two: true, mode: :slow
    test "while one key's press is out, no other press is live", %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_once")
      assert_receive {:upstream, "/v1/models", @loopback_key}, 10_000
      assert has_element?(view, @other_list_models <> "[disabled]")
      render_click(view, "list_models", %{"provider" => "openrouter"})
      assert key_answered(view) == @one_model
      assert length(runs(ctx, "r:local.open")) == 1

      assert has_element?(
               view,
               ~s(#aqua-key-openrouter [data-test="key-state"]),
               "Not listed yet"
             )

      assert has_element?(view, @other_list_models <> ":not([disabled])")
      Cyfr.Test.Sandbox.end_views()
    end

    # The press's run lost before it answered: its row reads as a listing
    # that gave no answer, and every key's press is offered again.
    @tag two: true, mode: :slow
    test "a press whose run is lost ends Asking, and every key may be pressed again",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_once")
      assert_receive {:upstream, "/v1/models", @loopback_key}, 10_000
      [press] = watched_tasks(view)
      Process.exit(press, :kill)

      Prima.Test.Wait.wait_until(
        fn -> key_words_of(view) == "No answer" end,
        5_000,
        "the lost press"
      )

      assert has_element?(view, @list_models)
      view |> element(@other_list_models) |> render_click()
      other = ~s(#aqua-key-openrouter [data-test="key-state"])
      assert has_element?(view, other, "Asking…")

      # Its card answered, so no run is left waiting on it.
      Prima.Test.Wait.wait_until(
        fn -> has_element?(view, ~s([data-test="prompt-dismiss"])) end,
        10_000,
        "the second key's card"
      )

      view |> element(~s([data-test="prompt-dismiss"])) |> render_click()

      Prima.Test.Wait.wait_until(
        fn -> not has_element?(view, other, "Asking…") end,
        10_000,
        "the second key's answer"
      )

      assert texts(view, other) == [@answered_no]
      Cyfr.Test.Sandbox.end_views()
    end

    # Only the page's latest ask speaks, its loss too: a press lost after a
    # later catalogue that named the key but listed nothing for it leaves
    # the row as that catalogue left it.
    @tag mode: :reply
    test "a press lost after a later catalogue passed over its key leaves the catalogue's word",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_once")
      assert_receive {:respond, provider}, 8_000
      [press] = watched_tasks(view)

      later =
        catalogue_after!(view, fn ->
          Sanctum.Notify.broadcast(ctx.instance, ctx.athanor_id, :athanor_changed, %{})
        end)

      assert later["refs"]["openai"]
      refute later["models"]["openai"] || later["errors"]["openai"] || later["refused"]["openai"]
      assert key_words_of(view) == "Asking…"

      Process.exit(press, :kill)
      Prima.Test.Wait.wait_until(fn -> has_element?(view, @list_models) end, 5_000, "the press")
      send(provider, {:list, ["old"]})
      assert key_words_of(view) == "Not listed yet"
      Cyfr.Test.Sandbox.end_views()
    end

    # The page closed while the press's card waits on the person: the
    # press ends with the page, and its provider is never called.
    @tag mode: :reply
    test "a page closed while its press's card is open ends the press, which calls nothing",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      close_with_press!(view)

      Prima.Test.Wait.wait_until(
        fn -> Enum.all?(runs(ctx, "r:local.openai"), &terminal?/1) end,
        10_000,
        "the press's run"
      )

      refute_received {:upstream, _path, _key}
      Cyfr.Test.Sandbox.end_views()
    end

    # The page closed while its provider holds the press's answer: the
    # press ends with the page, not with the provider's answer.
    @tag mode: :reply
    test "a page closed while its provider answers the press ends the press with it",
         %{conn: conn, ctx: ctx} do
      view = key_page(conn)
      key_press!(view, ctx)
      key_choose(view, "allow_once")
      assert_receive {:respond, provider}, 8_000
      close_with_press!(view)
      send(provider, {:list, ["late"]})

      Prima.Test.Wait.wait_until(
        fn -> Enum.all?(runs(ctx, "r:local.openai"), &terminal?/1) end,
        10_000,
        "the press's run"
      )

      Cyfr.Test.Sandbox.end_views()
    end
  end

  # The shipped OpenAI brain published as `name`, its calls sent to the
  # test's provider on loopback: the base address is swapped in place, so
  # the release is the shipped one but for where it calls.
  defp loopback_brain!(ctx, port, name, deadline) do
    seed = Path.expand("../../../../../seed/entries/local/r/openai/2.0.3", __DIR__)
    base = "http://127.0.0.1:#{port}"
    assert byte_size(base) == byte_size("https://api.openai.com")

    wasm =
      :binary.replace(File.read!(Path.join(seed, "reagent.wasm")), "https://api.openai.com", base)

    files =
      for path <- Path.wildcard(Path.join(seed, "wit/**/*.wit")),
          do: {Path.split(Path.relative_to(path, seed)), File.read!(path)}

    manifest =
      Path.join(seed, "cyfr-manifest.json")
      |> File.read!()
      |> Jason.decode!()
      |> Map.merge(%{"name" => name, "version" => "0.1.7"})
      |> put_in(["needs", "api_key", "hosts"], ["127.0.0.1"])
      |> put_in(["defaults", "base_url"], base)
      |> put_in(["caps", "limits", "timeout"], deadline)
      |> put_in(["caps", "egress"], %{
        "domains" => ["127.0.0.1"],
        "private_ips" => ["127.0.0.1"],
        "methods" => ["GET"],
        "schemes" => ["http"]
      })

    {:ok, _} =
      Compendium.Registry.publish_bytes(
        ctx,
        wasm,
        %{
          name: name,
          version: "0.1.7",
          description: "A loopback model",
          manifest: Jason.encode!(manifest)
        },
        unit_files: files
      )

    :ok
  end

  # The Aqua page once its first listing has answered, its openai key's row
  # reading `expected`.
  defp key_page(conn, expected \\ "Not listed yet") do
    {view, _html} = mount_athanor(conn, "/aqua")

    Prima.Test.Wait.wait_until(
      fn -> key_words_of(view) != "Asking…" end,
      8_000,
      "the first listing"
    )

    assert key_words_of(view) == expected
    view
  end

  defp key_words_of(view) do
    view
    |> element(@key_state)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.trim()
  end

  # The openai key's List its models pressed: its run asks the person, as
  # Aqua, on their ordinary credential card.
  defp key_press!(view, ctx) do
    view |> element(@list_models) |> render_click()
    card = ~s([data-test="question"][data-line="credential"])
    Prima.Test.Wait.wait_until(fn -> has_element?(view, card) end, 10_000, "the credential card")
    assert key_words_of(view) == "Asking…"
    assert {:ok, [%{preview: %{caller: "agent:aqua"}}]} = Sanctum.Questions.pending(ctx)
  end

  defp key_choose(view, choice),
    do:
      view
      |> element(~s([data-test="question-choice"][data-choice="#{choice}"]))
      |> render_click()

  defp key_answered(view) do
    Prima.Test.Wait.wait_until(
      fn -> key_words_of(view) != "Asking…" end,
      12_000,
      "the press's answer"
    )

    key_words_of(view)
  end

  # The page gone as a closed tab goes, its tasks not awaited.
  defp close_page(view) do
    {_ref, _topic, proxy} = view.proxy
    Process.unlink(proxy)
    :sys.replace_state(view.pid, &%{&1 | await_asyncs_on_graceful_shutdown: false})
    GenServer.stop(view.pid, {:shutdown, :closed}, 9_000)
  end

  # The tasks the page started and watches.
  defp watched_tasks(view) do
    {:monitors, monitors} = Process.info(view.pid, :monitors)

    for {:process, task} <- monitors,
        {:dictionary, dict} <- [Process.info(task, :dictionary)],
        [caller | _] <- [dict[:"$callers"]],
        caller == view.pid,
        do: task
  end

  # The page closed with its one press out: the press's task ends with it,
  # its provider's answer not awaited.
  defp close_with_press!(view) do
    [press] = watched_tasks(view)
    watch = Process.monitor(press)
    close_page(view)
    assert_receive {:DOWN, ^watch, :process, ^press, _reason}, 5_000
  end

  # The catalogue the page's next load answered once `ask` asked it, taken
  # as the page received it: a read of the page after reads what it left.
  defp catalogue_after!(view, ask) do
    1 = :erlang.trace(view.pid, true, [:receive])
    ask.()

    assert_receive {:trace, _page, :receive, {:list_models_result, _tag, _ask, {:ok, catalogue}}},
                   8_000

    1 = :erlang.trace(view.pid, false, [:receive])
    catalogue
  end

  defp terminal?(run), do: Prima.ExecutionState.terminal?(run.status)
end
