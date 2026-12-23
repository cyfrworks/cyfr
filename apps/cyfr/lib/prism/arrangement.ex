# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism.Arrangement do
  @moduledoc """
  The person's gestures on their screen, as data, and what each makes of
  the document that places one thread's apps: the person's layout
  (`Prima.Layout`) for the daily thread, or a workspace thread's own
  arrangement (`Prima.Layout.thread_arrangement/0`). One thread's apps in
  one posture are moved, resized, tiled, made full, minimised, restored,
  raised, closed or opened. A plain function of a document; it reads and
  writes no store.

  A gesture names an app by its versionless reference:

    * `{:move, ref, geometry}` — the app stands as a window at `geometry`,
      raised above every other, so a window dragged lands on top;
    * `{:resize, ref, geometry}` — a window takes `geometry`, and
      `{:resize, ref, share}` a tile takes `share` of the width, raised; a
      size of the other kind changes nothing;
    * `{:tile, ref, side, share}` — the app stands as a tile, raised;
    * `{:full, ref}` — the app takes the whole area, raised above every
      other, so it shows;
    * `{:minimise, ref}`, `{:restore, ref}` — the app leaves the screen
      keeping its placement, and comes back raised;
    * `{:raise, ref}` — the app goes above every other;
    * `{:close, ref}` — the app leaves the canvas;
    * `{:open, ref, app}` — an app not placed is placed as `app` (`open/4`
      names a default), above every other; one placed and minimised is
      restored, and one shown is raised.

  A gesture naming `:browser` is made on a workspace thread's browser
  view (the arrangement's `browser`), and one naming `:playground` on a
  thread's playground window (the `playground` of a workspace thread's
  arrangement, or of the layout for the daily thread). Each view stands
  as a window above the apps' windows and nowhere else: a move or a
  resize places it at the geometry, a minimise and a restore hide it and
  bring it back. A browser view not placed yet stands where `browser/1`
  says; a playground not placed yet stands where `playground/2` says,
  and a minimise or a restore of one the document does not place is
  `:not_placed`. A view's tile, full, close, open and raise are refused
  (`:window`), and so is any gesture on the browser view in the layout,
  which has none (`:not_placed`).

  `apply/3` answers the document with the gesture made, or a refusal: an
  app the thread does not place (`:not_placed`), a placement gesture in
  the hand, where every app is full (`:hand`), a view's placement
  other than a window (`:window`), or a document its own grammar refuses
  (`{:invalid, sentence}`) — every bound is `Prima.Layout`'s, so a
  geometry, a share or a side outside it is refused there. A gesture
  renumbers the posture's apps `0..n-1` in stacking order, the app it
  raises or opens last (every gesture but a minimise and a close raises
  its app), so `order` never grows past the apps placed.
  Each gesture states where the app ends up, so making one twice gives
  the document making it once does; a close made again is refused, its
  app already gone.
  """

  alias Prima.Layout

  @default_tile_share 3000
  # A window opens at half the canvas's width and most of its height, room
  # for a tincture's words and its name in the title bar beside the
  # controls. Its ten cascaded places step down little, so that the last
  # still ends above the dock (canvas_chrome.css, 56 px from the area's
  # foot) on an area 400 px high: a share cannot keep clear of a dock of
  # fixed pixels on an area of every height.
  @window %{w: 5000, h: 6800}
  @cascade %{x: 300, y: 100}
  # Wide, for the whole of a screen to be read in it.
  @browser_window %{x: 3600, y: 600, w: 6200, h: 7000}

  @views [:browser, :playground]

  @typedoc "What a gesture names: an app by its reference, or a view."
  @type target :: Layout.ref() | :browser | :playground

  @typedoc "A gesture on one app, or on a view."
  @type t ::
          {:move, target(), Layout.geometry()}
          | {:resize, target(), Layout.geometry() | pos_integer()}
          | {:tile, target(), Layout.side(), pos_integer()}
          | {:full, target()}
          | {:minimise, target()}
          | {:restore, target()}
          | {:raise, target()}
          | {:close, target()}
          | {:open, target(), Layout.app()}

  @typedoc """
  The document a gesture is made on: the layout, whose `postures` hold the
  daily thread's apps, or a workspace thread's arrangement.
  """
  @type document :: Layout.t() | Layout.thread_arrangement()

  @typedoc "Why a gesture was refused."
  @type refusal :: :not_placed | :hand | :window | {:invalid, String.t()}

  @doc "The app, or the view, a gesture names."
  @spec ref(t()) :: target()
  def ref(gesture), do: elem(gesture, 1)

  @doc """
  The document with `gesture` made on its apps in `posture`, or why not.
  The document a refusal leaves is the one given.
  """
  @spec apply(document(), Layout.posture_name(), t()) :: {:ok, document()} | {:error, refusal()}
  def apply(document, posture, gesture) when elem(gesture, 1) in @views do
    view = elem(gesture, 1)

    with :ok <- posture_allows(posture, gesture),
         {:ok, placed} <- Map.fetch(document, view),
         {:ok, placed} <- view_made(view, placed, gesture) do
      checked(Map.put(document, view, placed))
    else
      :error -> {:error, :not_placed}
      {:error, _refused} = refused -> refused
    end
  end

  def apply(%{postures: postures} = document, posture, gesture) do
    with :ok <- posture_allows(posture, gesture),
         apps = get_in(postures, [posture, :apps]) || [],
         {:ok, apps} <- made(apps, gesture) do
      checked(%{
        document
        | postures: Map.put(postures, posture, %{apps: renumber(apps, gesture)})
      })
    end
  end

  @doc """
  The app a canvas opens `ref` as when the layout does not place it yet:
  full in the hand; on the desk a tile at the edge the tincture's size
  hint prefers (`frame.size.tile`), or else a window cascaded from the
  apps already there. `placed` is how many apps the posture places.
  """
  @spec open(
          Layout.ref(),
          Prima.Manifest.Tincture.Size.t() | nil,
          Layout.posture_name(),
          non_neg_integer()
        ) ::
          Layout.app()
  def open(ref, _size, "hand", _placed), do: app(ref, :full, %{})

  def open(ref, %{tile: tile}, _desk, _placed) when tile in ["left", "right"],
    do: app(ref, :tile, %{side: String.to_existing_atom(tile), share: @default_tile_share})

  def open(ref, _size, _desk, placed) do
    step = rem(placed, 10)

    app(ref, :window, %{
      geometry: Map.merge(@window, %{x: 1000 + step * @cascade.x, y: 800 + step * @cascade.y})
    })
  end

  @doc """
  Where a workspace thread's browser view stands: the placement its
  arrangement keeps, or a window at the right of the canvas when it keeps
  none.
  """
  @spec browser(Layout.thread_arrangement()) :: Layout.view()
  def browser(%{browser: %{} = placed}), do: placed
  def browser(%{browser: nil}), do: view_window(@browser_window, false)

  @doc """
  Where a thread's playground window stands: the placement its document
  keeps, or a window at `declared`, the rectangle the thread's canvas
  declares, when it keeps none.
  """
  @spec playground(document(), Layout.geometry()) :: Layout.view()
  def playground(%{playground: %{} = placed}, _declared), do: placed
  def playground(%{playground: nil}, declared), do: view_window(declared, false)

  # ---- the gestures ----------------------------------------------------------

  # A view's placement with a gesture made: a window only.
  defp view_made(view, placed, {kind, view, %{} = geometry}) when kind in [:move, :resize],
    do: {:ok, view_window(geometry, minimised?(placed))}

  defp view_made(view, placed, {:minimise, view}), do: view_shown(view, placed, true)
  defp view_made(view, placed, {:restore, view}), do: view_shown(view, placed, false)
  defp view_made(_view, _placed, _gesture), do: {:error, :window}

  defp view_shown(:browser, nil, minimised), do: {:ok, view_window(@browser_window, minimised)}
  defp view_shown(_view, nil, _minimised), do: {:error, :not_placed}
  defp view_shown(_view, placed, minimised), do: {:ok, %{placed | minimised: minimised}}

  defp view_window(geometry, minimised),
    do: %{
      placement: :window,
      order: 0,
      geometry: geometry,
      side: nil,
      share: nil,
      minimised: minimised
    }

  defp minimised?(%{minimised: minimised}), do: minimised
  defp minimised?(nil), do: false

  defp made(apps, {:open, ref, app}) do
    case find(apps, ref) do
      nil -> {:ok, apps ++ [app]}
      _placed -> {:ok, update(apps, ref, &%{&1 | minimised: false})}
    end
  end

  defp made(apps, gesture) do
    ref = ref(gesture)

    case find(apps, ref) do
      nil -> {:error, :not_placed}
      _placed -> {:ok, gestured(apps, ref, gesture)}
    end
  end

  defp gestured(apps, ref, {:close, _}), do: Enum.reject(apps, &(&1.tincture == ref))

  defp gestured(apps, ref, gesture), do: update(apps, ref, &stand(&1, gesture))

  defp stand(app, {:move, _, geometry}), do: placed(app, :window, %{geometry: geometry})

  defp stand(%{placement: :window} = app, {:resize, _, %{} = geometry}),
    do: placed(app, :window, %{geometry: geometry})

  defp stand(%{placement: :tile} = app, {:resize, _, share}) when is_integer(share),
    do: placed(app, :tile, %{side: app.side, share: share})

  defp stand(app, {:resize, _, _size}), do: app
  defp stand(app, {:tile, _, side, share}), do: placed(app, :tile, %{side: side, share: share})
  defp stand(app, {:full, _}), do: placed(app, :full, %{})
  defp stand(app, {:minimise, _}), do: %{app | minimised: true}
  defp stand(app, {:restore, _}), do: %{app | minimised: false}
  defp stand(app, {:raise, _}), do: app

  defp placed(app, placement, fields),
    do:
      Map.merge(app(app.tincture, placement, fields), %{
        order: app.order,
        minimised: app.minimised
      })

  defp app(ref, placement, fields) do
    Map.merge(
      %{
        tincture: ref,
        placement: placement,
        order: 0,
        geometry: nil,
        side: nil,
        share: nil,
        minimised: false
      },
      fields
    )
  end

  # The posture's apps in stacking order, `0..n-1`: an app moved, resized,
  # tiled, made full, raised, restored or opened goes last; a minimise or a
  # close keeps the order of the rest.
  defp renumber(apps, gesture) do
    {top, rest} =
      apps
      |> Enum.sort_by(&{&1.order, &1.tincture})
      |> Enum.split_with(&(&1.tincture == ref(gesture) and raises?(gesture, &1)))

    (rest ++ top)
    |> Enum.with_index()
    |> Enum.map(fn {app, index} -> %{app | order: index} end)
  end

  defp raises?({kind, _}, _app) when kind in [:raise, :restore, :full], do: true
  defp raises?({kind, _, _}, _app) when kind in [:move, :open], do: true
  defp raises?({:tile, _, _, _}, _app), do: true
  defp raises?({:resize, _, %{}}, %{placement: :window}), do: true
  defp raises?({:resize, _, share}, %{placement: :tile}) when is_integer(share), do: true
  defp raises?(_gesture, _app), do: false

  # In the hand every app is full: there is nothing to move, size or tile.
  defp posture_allows("hand", {kind, _, _}) when kind in [:move, :resize], do: {:error, :hand}
  defp posture_allows("hand", {:tile, _, _, _}), do: {:error, :hand}
  defp posture_allows("hand", {:full, _}), do: {:error, :hand}
  defp posture_allows(_posture, _gesture), do: :ok

  # The document held to its own shape and bounds, as the layout tool will
  # hold it.
  defp checked(%Layout{} = layout),
    do: layout |> Layout.to_json() |> Layout.validate() |> held()

  defp checked(arrangement),
    do:
      arrangement
      |> Layout.thread_arrangement_to_json()
      |> Layout.validate_thread_arrangement()
      |> held()

  defp held({:ok, document}), do: {:ok, document}
  defp held({:error, {:invalid_layout, sentence}}), do: {:error, {:invalid, sentence}}

  defp find(apps, ref), do: Enum.find(apps, &(&1.tincture == ref))

  defp update(apps, ref, fun),
    do: Enum.map(apps, &if(&1.tincture == ref, do: fun.(&1), else: &1))
end
