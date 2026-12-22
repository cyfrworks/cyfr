# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.FlashDismissTest do
  @moduledoc """
  A flash is dismissed by naming the message it shows, and the server
  clears it only while that message is still the one shown: a dismissal
  of a message replaced meanwhile, as an old info message's fade sends it,
  leaves the newer one standing, and a message cleared shows again when it
  is put again. An error names its kind to the fade hook, which leaves it
  standing until the person dismisses it.
  """

  use PrismWeb.ConnCase, async: true

  defmodule BothView do
    @moduledoc false
    use PrismWeb, :live_view

    @impl true
    def mount(_params, _session, socket),
      do: {:ok, Phoenix.LiveView.put_flash(socket, :error, "A failed"), layout: false}

    # The desktop's group and a page's, as one document shows them both.
    @impl true
    def render(assigns),
      do: ~H"""
      <.flash_group flash={@flash} updated?={@updated?} place={:desk} />
      <.flash_group flash={@flash} updated?={@updated?} />
      """
  end

  defmodule FlashView do
    @moduledoc false
    use PrismWeb, :live_view

    @impl true
    def mount(_params, _session, socket), do: {:ok, socket, layout: false}

    @impl true
    def render(assigns), do: ~H"<.flash_group flash={@flash} updated?={@updated?} />"

    @impl true
    def handle_event("put", %{"message" => message} = params, socket),
      do:
        {:noreply,
         Phoenix.LiveView.put_flash(
           socket,
           String.to_existing_atom(params["kind"] || "error"),
           message
         )}
  end

  defp shown(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#flash-error span:first-child")
    |> Enum.map(&LazyHTML.text/1)
  end

  defp dismiss(view, message),
    do:
      render_click(view, "flash:dismiss", %{
        "key" => "error",
        "shown" => PrismWeb.CoreComponents.flash_token(message)
      })

  test "a dismissal names its message: a replaced one leaves the newer standing", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, FlashView)

    render_click(view, "put", %{"message" => "A failed"})
    assert shown(view) == ["A failed"]

    render_click(view, "put", %{"message" => "B failed"})
    dismiss(view, "A failed")
    assert shown(view) == ["B failed"]

    dismiss(view, "B failed")
    assert shown(view) == []

    # Cleared on the server, the same message put again shows again.
    render_click(view, "put", %{"message" => "B failed"})
    assert shown(view) == ["B failed"]
  end

  test "each flash names its kind to the fade hook, which keeps an error until it is dismissed",
       %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, FlashView)
    render_click(view, "put", %{"message" => "A failed"})
    render_click(view, "put", %{"message" => "Saved", "kind" => "info"})

    assert has_element?(view, ~s(#flash-error[phx-hook="FlashAutoHide"][data-kind="error"]))
    assert has_element?(view, ~s(#flash-info[phx-hook="FlashAutoHide"][data-kind="info"]))
  end

  test "the flash's click sends the dismissal of the message it shows", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, FlashView)
    render_click(view, "put", %{"message" => "A failed"})

    view |> element("#flash-error") |> render_click()
    assert shown(view) == []
  end

  test "an error is dismissed by a button the keyboard reaches", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, FlashView)
    render_click(view, "put", %{"message" => "A failed"})

    assert has_element?(view, ~s(#flash-error button[type="button"][aria-label="Dismiss"]))
    view |> element("#flash-error button") |> render_click()
    assert shown(view) == []
  end

  test "the desktop's error and a page's have their own ids and places, clear of Settings' header",
       %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, BothView)
    doc = view |> render() |> LazyHTML.from_fragment()

    assert doc |> LazyHTML.query("#desk-flash-error") |> Enum.count() == 1
    assert doc |> LazyHTML.query("#flash-error") |> Enum.count() == 1

    [desk] = doc |> LazyHTML.query("#desk-flashes") |> LazyHTML.attribute("class")
    [page] = doc |> LazyHTML.query("#page-flashes") |> LazyHTML.attribute("class")
    # The page's under the bar (3rem), the desktop's above the dock: one
    # beneath the other, never on each other, neither over the bar's Search.
    assert page =~ "top-14"
    assert desk =~ "bottom-[calc(var(--canvas-dock-top)+1rem)]"
    refute desk =~ "top-"
  end

  # A receipt of many shares is longer than a phone's screen: the group
  # keeps to the screen below its place and scrolls inside itself.
  test "each group of flashes keeps to the screen's height and scrolls inside itself",
       %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, BothView)
    doc = view |> render() |> LazyHTML.from_fragment()

    for group <- ["#page-flashes", "#desk-flashes"] do
      [class] = doc |> LazyHTML.query(group) |> LazyHTML.attribute("class")
      assert class =~ "max-h-["
      assert class =~ "overflow-y-auto"
    end
  end

  test "a dismissal of an unknown kind or with no message clears nothing", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, FlashView)
    render_click(view, "put", %{"message" => "A failed"})

    render_click(view, "flash:dismiss", %{"key" => "nope", "shown" => "x"})
    render_click(view, "flash:dismiss", %{"key" => "error"})
    assert shown(view) == ["A failed"]
  end
end
