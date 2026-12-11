# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ShellLiveVisibilityTest do
  @moduledoc """
  A tincture opens only for a person signed in to this CYFR (Q7): the
  picker's card names no visibility, offers no public address to copy and
  nothing to publish, and its Launch opens the tincture with nothing to
  grant. What a person reads of it says tincture, and its report goes to
  the registry's moderators.
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  alias Prism.Frames

  @tincture "visibility-dash"

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | athanor_id: athanor.id}

    base = Path.join(System.tmp_dir!(), "shell_visibility_#{System.unique_integer([:positive])}")
    original_path = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, base})

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", @tincture, "1.0.0",
      manifest: %{
        "name" => @tincture,
        "version" => "1.0.0",
        "publisher" => "local",
        "tincture" => %{"entry" => "index.html"}
      },
      files: [{"index.html", "<html><body>visibility</body></html>"}]
    )

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), athanor.id)

    on_exit(fn ->
      Application.put_env(:arca, :test_storage, original_path)
      File.rm_rf(base)
      reload_registry(athanor.id)
    end)

    {:ok, conn: conn, ctx: ctx, user: user}
  end

  defp assigns(%Phoenix.LiveViewTest.View{pid: pid}), do: :sys.get_state(pid).socket.assigns

  # No page makes an app public, so the picker offers no step toward one.
  defp offers_publishing?(html), do: html =~ ~r/Make Public|Make Private|toggle_visibility/

  test "a tincture's card names no visibility, and offers no address to copy and nothing to publish",
       %{conn: conn} do
    {_view, html} = mount_desktop(conn)

    assert html =~ @tincture
    refute html =~ "data-tincture-visibility"
    refute html =~ "Copy URL"
    refute offers_publishing?(html)
  end

  # What a person reads of a tincture on the desktop says tincture, in lite
  # as in dev, with the word's plain sentence where they first meet it: the
  # picker.
  test "in lite the desktop's picker and its notices say tincture, with its sentence, and a Launch asks nothing",
       %{conn: conn, ctx: ctx, user: user} do
    {:ok, row} = Sanctum.Tenancy.Users.get(Arca.Test.SuiteBoot.instance(), user.user_id)

    {:ok, _} =
      Sanctum.Tenancy.Users.put_prefs(Arca.Test.SuiteBoot.instance(), row, %{"mode" => "lite"})

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "visibility-two", "1.0.0",
      manifest: %{
        "name" => "visibility-two",
        "version" => "1.0.0",
        "publisher" => "local",
        "tincture" => %{"entry" => "index.html"}
      },
      files: [{"index.html", "<html><body>two</body></html>"}]
    )

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)

    {view, html} = mount_desktop(conn)

    assert html =~ ~s(title="Refresh tinctures")
    assert html =~ ~s(aria-label="Refresh tinctures")
    assert html =~ "Previous tincture (←)"
    assert html =~ "Next tincture (→)"
    assert html =~ ~s(aria-label="Tincture 1 of 2")

    assert has_element?(
             view,
             ~s(#shell-picker [data-glossary="tincture"]),
             Prima.Glossary.sentence(:tincture)
           )

    refute html =~
             ~r/[Aa]pp( \d| not|s installed|s registered)|this app|Refresh apps|(Previous|Next) app/

    flash = render_click(view, "open_report", %{"tincture" => "t:local.none"})
    assert flash =~ "Tincture not found; refresh and try again."

    # The refresh reads the tinctures again and calls no entry operation:
    # registering them is gone, so the gate is asked nothing of `entry`.
    test = self()
    handler = "refresh-entry-calls-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler,
        [
          [:cyfr, :sanctum, :decision, :admitted],
          [:cyfr, :sanctum, :decision, :refused],
          [:cyfr, :sanctum, :decision, :lost]
        ],
        fn event, _measurements, meta, _config ->
          if meta[:tool] == "entry",
            do: send(test, {:entry_call, List.last(event), meta[:action]})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert render_click(view, "refresh_tinctures", %{}) =~ "Refreshing tinctures…"

    wait_until(fn -> render(view) =~ "Tinctures refreshed" end, 10_000, "the refresh")
    refute render(view) =~ "registered"
    refute_received {:entry_call, _decision, _action}

    # A tincture's Launch opens it at once: it holds no grant and asks for
    # none.
    render_click(view, "select_tincture", %{"tincture" => "t:local.#{@tincture}"})

    assert %{state: :live} =
             Frames.get(assigns(view).frames, {:full, "t:local.#{@tincture}"})

    refute has_element?(view, "#system-layer-desktop-dialog .consent-sheet")

    refute render(view) =~ ~r/[Tt]his app\b/
  end

  # `config/test.exs` configures a registry that is not cyfr.run.
  test "a tincture's report goes to the registry's moderators, never cyfr.run's", %{conn: conn} do
    {view, html} = mount_desktop(conn)
    assert html =~ "Report this tincture to the registry&#39;s moderators"

    render_click(view, "open_report", %{"tincture" => "t:local.#{@tincture}"})
    html = render(view)
    assert html =~ "Your report goes to the registry&#39;s moderators."
    refute html =~ "cyfr.run"
  end
end
