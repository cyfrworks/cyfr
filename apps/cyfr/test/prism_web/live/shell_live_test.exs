# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellLiveTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Tests for ShellLive's picker navigation logic. The frames it creates,
  their attributes, credentials and shell verbs are
  `PrismWeb.ShellFrameTest`'s.
  """

  describe "tincture selection" do
    test "initial state has no active tincture" do
      state = initial_state()

      assert state.active_tincture == nil
      assert state.opened_tinctures == []
    end

    test "selecting a tincture sets it as active and tracks it as opened" do
      state =
        initial_state()
        |> select_tincture("t:local.stock-dashboard")

      assert state.active_tincture == "t:local.stock-dashboard"
      assert state.opened_tinctures == ["t:local.stock-dashboard"]
    end

    test "selecting the same tincture twice does not duplicate in opened list" do
      state =
        initial_state()
        |> select_tincture("t:local.stock-dashboard")
        |> select_tincture("t:local.stock-dashboard")

      assert state.active_tincture == "t:local.stock-dashboard"
      assert state.opened_tinctures == ["t:local.stock-dashboard"]
    end

    test "selecting multiple tinctures tracks all as opened" do
      state =
        initial_state()
        |> select_tincture("t:local.stock-dashboard")
        |> select_tincture("t:local.weather")

      assert state.active_tincture == "t:local.weather"
      assert state.opened_tinctures == ["t:local.stock-dashboard", "t:local.weather"]
    end

    test "selecting an unknown tincture is ignored" do
      state =
        initial_state()
        |> select_tincture("t:local.nonexistent")

      assert state.active_tincture == nil
      assert state.opened_tinctures == []
    end
  end

  describe "tincture iframe URLs" do
    test "entry URL uses the canonical athanor-scoped route" do
      url = Prima.TinctureUrl.path("home", "local", "stock-dashboard")

      # Must use the index route (not asset route) for CSP headers
      assert url == "/t/home/local/stock-dashboard"
      refute String.contains?(url, "index.html")
    end
  end

  # -- Test helpers that mirror ShellLive logic --

  defp initial_state do
    %{
      active_tincture: nil,
      opened_tinctures: [],
      tinctures: [
        %{
          id: "t:local.stock-dashboard",
          name: "stock-dashboard",
          publisher: "local",
          title: "Stock Dashboard",
          icon: "chart-line",
          url: "/t/home/local/stock-dashboard"
        },
        %{
          id: "t:local.weather",
          name: "weather",
          publisher: "local",
          title: "Weather",
          icon: "cloud",
          url: "/t/home/local/weather"
        }
      ]
    }
  end

  defp select_tincture(state, tincture_id) do
    if Enum.any?(state.tinctures, &(&1.id == tincture_id)) do
      state
      |> Map.put(:active_tincture, tincture_id)
      |> maybe_track_tincture(tincture_id)
    else
      state
    end
  end

  defp maybe_track_tincture(state, tincture_id) do
    if tincture_id in state.opened_tinctures do
      state
    else
      Map.put(state, :opened_tinctures, state.opened_tinctures ++ [tincture_id])
    end
  end
end

defmodule PrismWeb.ShellLiveTest.GrantTest do
  @moduledoc """
  A frame refused for want of a grant is offered the grant prompt
  (`offer_grant`), which opens on the plan's suggestion for each required
  need: the entry is bound before the person does anything, and that is
  what the grant commits.
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | athanor_id: athanor.id}

    base = Path.join(System.tmp_dir!(), "shell_grant_#{System.unique_integer([:positive])}")
    original_path = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, base})

    on_exit(fn ->
      Application.put_env(:arca, :test_storage, original_path)
      File.rm_rf(base)
      reload_registry(athanor.id)
    end)

    {:ok, conn: conn, ctx: ctx, user: user}
  end

  test "a desktop with no tincture installed says so, with the word's sentence", %{conn: conn} do
    {_view, html} = mount_desktop(conn)
    assert html =~ "No tinctures installed"
    assert html =~ Prima.Glossary.sentence(:tincture)
    refute html =~ "No apps installed"
  end

  # A tincture version in the athanor's tree and its entry row,
  # declaring `needs` and `caps`.
  defp tincture!(ctx, name, needs, caps) do
    manifest = %{
      "name" => name,
      "version" => "1.0.0",
      "publisher" => "local",
      "tincture" => %{"entry" => "index.html"},
      "needs" => needs,
      "caps" => caps
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, "1.0.0",
      manifest: manifest,
      files: [{"index.html", "<html><head></head><body>#{name}</body></html>"}]
    )

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)
    {:ok, release_digest} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(Sanctum.Context.actor(ctx), %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: "1.0.0",
        kind: "t",
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release_digest,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|#{ctx.namespace}",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    acknowledged!(ctx)
    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)
  end

  # The rows these fixtures write are the registry's, as a commit would
  # have written them: the root's projection is told it holds them after a
  # row is written and after a unit is laid, so a read derives nothing
  # over them from the units the fixtures commit.
  defp acknowledged!(ctx) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    :ok
  end

  # The tincture's one owner profile waits for the person to consent again.
  defp blocked!(ctx, name) do
    :ok =
      Sanctum.Test.ConsentFixtures.seed_head!(
        ctx,
        %{
          id: "prof_#{name}",
          kind: :owner,
          source_ref: "t:local.#{name}",
          label: "owner",
          status: :needs_consent
        },
        %{
          id: "cons_#{name}",
          revision: 1,
          scope: :versionless,
          pinned_version: "",
          invoke_mode: :open_inert,
          shape_digest: "sha256:shape",
          commit_digest: "sha256:commit",
          blob_digest: Prima.Digest.sha256("{}"),
          resolved_policy: "{}",
          activation: %{}
        }
      )
  end

  defp assigns(%Phoenix.LiveViewTest.View{pid: pid}), do: :sys.get_state(pid).socket.assigns

  # The shell, once the canvas has read the layout and the shell has
  # decided what it shows.
  defp shell!(conn) do
    {view, _html} = mount_desktop(conn)
    wait_until(fn -> render(view) && assigns(view).showing != :pending end, 2_000, "the canvas")
    view
  end

  test "the grant a refused frame is offered opens on the plan's suggestion, bound, and " <>
         "commits it",
       %{conn: conn, ctx: ctx} do
    name = "keyed-dash"

    tincture!(
      ctx,
      name,
      %{
        "api_key" => %{
          "type" => "api_key:dash.test",
          "reason" => "to read the dashboard's feed with your key",
          "fields" => ["DASH_KEY"],
          "hosts" => ["api.dash.example"]
        }
      },
      %{"egress" => %{"domains" => ["api.dash.example"]}}
    )

    blocked!(ctx, name)

    # The reagent reads its key itself, so the entry is disclosed.
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "dash key #{System.unique_integer([:positive])}",
        kind: "api_key",
        provider_hint: "dash.test",
        fields: %{"DASH_KEY" => "sk-dash"},
        destination: %{"hosts" => ["api.dash.example"]},
        disclose: true
      })

    view = shell!(conn)
    render_click(view, "select_tincture", %{"tincture" => "t:local.#{name}"})
    html = render(view)

    assert html =~ ~s(data-kind="grant")

    assert has_element?(
             view,
             ~s(#system-layer-desktop-dialog [data-test="grant-pick"][aria-pressed="true"]),
             entry.name
           )

    view
    |> element(~s(#system-layer-desktop-dialog button[phx-click="confirm"]))
    |> render_click()

    wait_until(fn -> assigns(view).grant_prompts == %{} end, 5_000, "the grant")

    {:ok, [%{id: profile_id} | _]} = Sanctum.Consent.profiles(ctx, "t:local.#{name}")
    {:ok, head} = Sanctum.Consent.head_consent(ctx, profile_id)
    assert Enum.any?(head.vault_refs, &(&1.vault_entry_id == entry.id))
  end

  # The desktop's two overlays, each once it has reported in to the shell.
  defp overlays!(view) do
    panel = find_live_child(view, "aqua-panel")
    chat = find_live_child(view, "chat-overlay")
    render(panel)
    render(chat)
    _ = render(view)
    {panel, chat}
  end

  describe "the shell's key threads" do
    test "without a ref opens Aqua's panel on the whole list of the person's threads",
         %{conn: conn} do
      view = shell!(conn)
      {panel, chat} = overlays!(view)
      refute has_element?(panel, "#aqua-panel-threads")

      render_hook(view, "shell_key", %{"key" => "threads"})

      wait_until(fn -> has_element?(panel, "#aqua-panel-threads") end, 5_000, "All threads")
      refute has_element?(chat, "#chat-sheet")
    end

    test "with a ref opens a shared thread the person sits in in Chat, and any other in the " <>
           "panel, which reads it under the person's own athanor",
         %{conn: conn, ctx: ctx, user: user} do
      {:ok, plans} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))

      {:ok, team} =
        Sanctum.SharedThreads.create(Arca.Test.SuiteBoot.instance(), user.user_id, "Team")

      stranger = test_user()

      {:ok, theirs} =
        Sanctum.SharedThreads.create(
          Arca.Test.SuiteBoot.instance(),
          stranger.user_id,
          "Not the person's"
        )

      view = shell!(conn)
      {panel, chat} = overlays!(view)

      render_hook(view, "shell_key", %{"key" => "threads", "ref" => team.id})

      wait_until(
        fn -> find_live_child(chat, "chat-thread-" <> team.id) != nil end,
        5_000,
        "the shared thread in Chat"
      )

      refute has_element?(panel, "#aqua-panel-sheet")

      render_hook(view, "shell_key", %{"key" => "threads", "ref" => plans.id})

      wait_until(
        fn -> match?(%{id: id} when id == plans.id, panel_thread(panel)) end,
        5_000,
        "the athanor's thread in the panel"
      )

      # A shared thread the person does not sit in is no seat of theirs:
      # it is not opened in Chat, and the panel finds nothing of theirs by it.
      render_hook(view, "shell_key", %{"key" => "threads", "ref" => theirs.id})
      _ = render(panel)
      refute find_live_child(chat, "chat-thread-" <> theirs.id)
      refute match?(%{id: id} when id == theirs.id, panel_thread(panel))
    end
  end

  defp panel_thread(panel), do: :sys.get_state(panel.pid).socket.assigns.thread
end
