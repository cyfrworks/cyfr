# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism.ArrangementTest do
  @moduledoc """
  The person's gestures on one thread's apps, made on the layout for the
  daily thread or on a workspace thread's arrangement: each makes exactly
  its own change to the apps in one posture, keeps every bound the
  document holds, renumbers the stacking order without growing it, and
  gives the same document made twice as made once; a gesture on an app
  the document does not place, a placement in the hand or a document its
  grammar refuses changes nothing.
  """

  use ExUnit.Case, async: true

  alias Prism.Arrangement
  alias Prima.Layout

  @window %{x: 1000, y: 1000, w: 3000, h: 5000}

  defp window(ref, order, minimised \\ false),
    do: %{
      "tincture" => ref,
      "placement" => "window",
      "order" => order,
      "geometry" => %{"x" => 1000, "y" => 1000, "w" => 3000, "h" => 5000},
      "minimised" => minimised
    }

  defp tile(ref, order),
    do: %{
      "tincture" => ref,
      "placement" => "tile",
      "order" => order,
      "side" => "right",
      "share" => 2500,
      "minimised" => false
    }

  defp layout(desk \\ [], hand \\ []) do
    {:ok, layout} =
      Layout.validate(%{
        "version" => 4,
        "daily" => "t:local.canvas",
        "workspace" => "t:local.work",
        "postures" => %{"desk" => %{"tinctures" => desk}, "hand" => %{"tinctures" => hand}}
      })

    layout
  end

  # The document written in its JSON form and read again, as the layout
  # tool and Arca keep it.
  defp reread(%Layout{} = layout) do
    {:ok, layout} = layout |> Layout.to_json() |> Layout.validate()
    layout
  end

  defp reread(arrangement) do
    {:ok, arrangement} =
      arrangement |> Layout.thread_arrangement_to_json() |> Layout.validate_thread_arrangement()

    arrangement
  end

  defp apps(document, posture \\ "desk"),
    do: get_in(document.postures, [posture, :apps]) || []

  defp app(layout, ref, posture \\ "desk"),
    do: Enum.find(apps(layout, posture), &(&1.tincture == ref))

  @a "t:local.a"
  @b "t:local.b"
  @c "t:local.c"

  describe "each gesture" do
    setup do
      {:ok, layout: layout([window(@a, 0), tile(@b, 1), window(@c, 2)])}
    end

    test "a move stands the app as a window at the geometry, raised above every other",
         %{layout: layout} do
      geometry = %{x: 0, y: 2000, w: 5000, h: 8000}
      assert {:ok, moved} = Arrangement.apply(layout, "desk", {:move, @b, geometry})

      assert app(moved, @b) == %{
               tincture: @b,
               placement: :window,
               order: 2,
               geometry: geometry,
               side: nil,
               share: nil,
               minimised: false
             }

      assert Enum.map(apps(moved), &{&1.tincture, &1.order}) == [{@a, 0}, {@c, 1}, {@b, 2}]
    end

    test "a resize and a tile raise the app too; a minimise and a close raise nothing",
         %{layout: layout} do
      order = fn layout -> Enum.map(apps(layout), &{&1.tincture, &1.order}) end
      geometry = %{x: 100, y: 100, w: 9000, h: 9000}

      assert {:ok, resized} = Arrangement.apply(layout, "desk", {:resize, @a, geometry})
      assert order.(resized) == [{@b, 0}, {@c, 1}, {@a, 2}]

      assert {:ok, resized} = Arrangement.apply(layout, "desk", {:resize, @b, 4000})
      assert order.(resized) == [{@a, 0}, {@c, 1}, {@b, 2}]

      assert {:ok, tiled} = Arrangement.apply(layout, "desk", {:tile, @a, :left, 2000})
      assert order.(tiled) == [{@b, 0}, {@c, 1}, {@a, 2}]

      assert {:ok, minimised} = Arrangement.apply(layout, "desk", {:minimise, @a})
      assert order.(minimised) == order.(layout)

      assert {:ok, closed} = Arrangement.apply(layout, "desk", {:close, @a})
      assert order.(closed) == [{@b, 0}, {@c, 1}]
    end

    test "a resize takes a window's geometry or a tile's share, and nothing of another kind",
         %{layout: layout} do
      geometry = %{x: 100, y: 100, w: 9000, h: 9000}
      assert {:ok, resized} = Arrangement.apply(layout, "desk", {:resize, @a, geometry})
      assert app(resized, @a).geometry == geometry

      assert {:ok, resized} = Arrangement.apply(layout, "desk", {:resize, @b, 4000})
      assert %{placement: :tile, side: :right, share: 4000} = app(resized, @b)

      assert {:ok, ^layout} = Arrangement.apply(layout, "desk", {:resize, @a, 4000})
    end

    test "a tile, a full, a minimise and a restore stand the app so", %{layout: layout} do
      assert {:ok, tiled} = Arrangement.apply(layout, "desk", {:tile, @a, :left, 2000})
      assert %{placement: :tile, side: :left, share: 2000, geometry: nil} = app(tiled, @a)

      assert {:ok, full} = Arrangement.apply(layout, "desk", {:full, @b})
      assert %{placement: :full, side: nil, share: nil} = app(full, @b)

      assert {:ok, minimised} = Arrangement.apply(layout, "desk", {:minimise, @c})
      assert %{placement: :window, geometry: @window, minimised: true} = app(minimised, @c)

      assert {:ok, restored} = Arrangement.apply(minimised, "desk", {:restore, @c})
      assert %{minimised: false, order: 2} = app(restored, @c)
    end

    test "a raise puts the app last in a stacking order renumbered from 0", %{layout: layout} do
      assert {:ok, raised} = Arrangement.apply(layout, "desk", {:raise, @a})
      assert Enum.map(apps(raised), &{&1.tincture, &1.order}) == [{@b, 0}, {@c, 1}, {@a, 2}]

      # Raised again it stays where it is.
      assert {:ok, ^raised} = Arrangement.apply(raised, "desk", {:raise, @a})
    end

    test "a close takes the app off the canvas, and the rest close up", %{layout: layout} do
      assert {:ok, closed} = Arrangement.apply(layout, "desk", {:close, @b})
      assert Enum.map(apps(closed), &{&1.tincture, &1.order}) == [{@a, 0}, {@c, 1}]
    end

    test "an open places an app not placed above the rest, restores a minimised one and raises a shown one",
         %{layout: layout} do
      d = "t:local.d"
      new = Arrangement.open(d, nil, "desk", 3)
      assert {:ok, opened} = Arrangement.apply(layout, "desk", {:open, d, new})
      assert %{placement: :window, order: 3, minimised: false} = app(opened, d)

      {:ok, minimised} = Arrangement.apply(layout, "desk", {:minimise, @a})
      assert {:ok, reopened} = Arrangement.apply(minimised, "desk", {:open, @a, new})

      assert %{placement: :window, geometry: @window, minimised: false, order: 2} =
               app(reopened, @a)
    end

    test "made twice, each gesture gives the document made once", %{layout: layout} do
      for gesture <- [
            {:move, @a, %{x: 0, y: 0, w: 100, h: 100}},
            {:resize, @b, 3000},
            {:tile, @c, :left, 1500},
            {:full, @a},
            {:minimise, @b},
            {:restore, @b},
            {:raise, @a},
            {:open, "t:local.d", Arrangement.open("t:local.d", nil, "desk", 3)}
          ] do
        {:ok, once} = Arrangement.apply(layout, "desk", gesture)
        assert {:ok, ^once} = Arrangement.apply(once, "desk", gesture), inspect(gesture)
      end

      # Closed once, the app is gone: closing it again is refused, and the
      # document stays the one closing it once made.
      {:ok, closed} = Arrangement.apply(layout, "desk", {:close, @c})
      assert {:error, :not_placed} = Arrangement.apply(closed, "desk", {:close, @c})
    end

    test "the other posture and the canvases the layout names are left as they are",
         %{layout: layout} do
      {:ok, moved} = Arrangement.apply(layout, "desk", {:raise, @a})
      assert apps(moved, "hand") == apps(layout, "hand")
      assert {moved.daily, moved.workspace} == {layout.daily, layout.workspace}
    end
  end

  describe "a workspace thread's arrangement" do
    test "takes a gesture as the layout does, its browser view kept, and is held to its own grammar" do
      {:ok, arrangement} =
        Layout.validate_thread_arrangement(%{
          "postures" => %{"desk" => %{"tinctures" => [window(@a, 0), tile(@b, 1)]}},
          "browser" => Map.delete(window(@c, 2), "tincture")
        })

      assert {:ok, moved} = Arrangement.apply(arrangement, "desk", {:raise, @a})
      assert Enum.map(apps(moved), &{&1.tincture, &1.order}) == [{@b, 0}, {@a, 1}]
      assert moved.browser == arrangement.browser
      refute Map.has_key?(moved, :daily)

      assert {:error, {:invalid, sentence}} =
               Arrangement.apply(arrangement, "desk", {:tile, @a, :left, 0})

      assert sentence =~ "share"
    end
  end

  describe "Aqua's browser view on a workspace thread's arrangement" do
    setup do
      {:ok, arrangement} =
        Layout.validate_thread_arrangement(%{
          "postures" => %{"desk" => %{"tinctures" => [window(@a, 0)]}}
        })

      {:ok, arrangement: arrangement}
    end

    test "stands at its default window until a gesture places it, and the apps are left as they are",
         %{arrangement: arrangement} do
      assert arrangement.browser == nil

      assert %{placement: :window, minimised: false, geometry: default} =
               Arrangement.browser(arrangement)

      assert {:ok, moved} = Arrangement.apply(arrangement, "desk", {:move, :browser, @window})
      assert %{placement: :window, geometry: @window, minimised: false} = moved.browser
      assert Arrangement.browser(moved) == moved.browser
      assert moved.postures == arrangement.postures

      assert {:ok, minimised} = Arrangement.apply(arrangement, "desk", {:minimise, :browser})
      assert %{geometry: ^default, minimised: true} = minimised.browser

      assert {:ok, restored} = Arrangement.apply(minimised, "desk", {:restore, :browser})
      assert %{geometry: ^default, minimised: false} = restored.browser

      # A resize keeps it minimised as it stood.
      assert {:ok, resized} = Arrangement.apply(minimised, "desk", {:resize, :browser, @window})
      assert %{geometry: @window, minimised: true} = resized.browser
    end

    test "is a window alone, refused in the hand, held to the layout's bounds and absent from the layout",
         %{arrangement: arrangement} do
      for gesture <- [
            {:tile, :browser, :left, 2000},
            {:full, :browser},
            {:close, :browser},
            {:raise, :browser}
          ] do
        assert {:error, :window} = Arrangement.apply(arrangement, "desk", gesture)
      end

      assert {:error, :hand} = Arrangement.apply(arrangement, "hand", {:move, :browser, @window})

      assert {:error, {:invalid, _sentence}} =
               Arrangement.apply(
                 arrangement,
                 "desk",
                 {:move, :browser, %{x: 0, y: 0, w: 0, h: 100}}
               )

      assert {:error, :not_placed} =
               Arrangement.apply(layout(), "desk", {:move, :browser, @window})
    end
  end

  describe "a thread's playground window" do
    @declared %{x: 6000, y: 500, w: 3500, h: 6000}

    test "stands where the canvas declares until a gesture places it, then where it was put, " <>
           "on a workspace thread and on the daily thread alike" do
      {:ok, arrangement} =
        Layout.validate_thread_arrangement(%{
          "postures" => %{"desk" => %{"tinctures" => [window(@a, 0)]}}
        })

      for document <- [arrangement, layout([window(@a, 0)])] do
        assert document.playground == nil

        assert %{placement: :window, geometry: @declared, minimised: false} =
                 Arrangement.playground(document, @declared)

        assert {:ok, moved} = Arrangement.apply(document, "desk", {:move, :playground, @window})
        assert %{placement: :window, geometry: @window, minimised: false} = moved.playground
        assert Arrangement.playground(moved, @declared) == moved.playground
        assert moved.postures == document.postures

        resized_to = %{@window | w: 4500, h: 3000}

        assert {:ok, resized} =
                 Arrangement.apply(moved, "desk", {:resize, :playground, resized_to})

        assert resized.playground.geometry == resized_to

        assert {:ok, minimised} = Arrangement.apply(resized, "desk", {:minimise, :playground})
        assert %{geometry: ^resized_to, minimised: true} = minimised.playground
        assert {:ok, restored} = Arrangement.apply(minimised, "desk", {:restore, :playground})
        assert %{geometry: ^resized_to, minimised: false} = restored.playground

        # Kept: the document written and read again holds where it was put.
        assert reread(restored) == restored
      end
    end

    test "is a window alone, refused in the hand and held to the layout's bounds; " <>
           "one not placed is not minimised" do
      for document <- [
            layout(),
            elem(Layout.validate_thread_arrangement(%{"postures" => %{}}), 1)
          ] do
        for gesture <- [
              {:tile, :playground, :left, 2000},
              {:full, :playground},
              {:close, :playground},
              {:raise, :playground}
            ] do
          assert {:error, :window} = Arrangement.apply(document, "desk", gesture)
        end

        assert {:error, :hand} =
                 Arrangement.apply(document, "hand", {:move, :playground, @window})

        assert {:error, {:invalid, _sentence}} =
                 Arrangement.apply(document, "desk", {:move, :playground, %{@window | w: 10_001}})

        assert {:error, :not_placed} =
                 Arrangement.apply(document, "desk", {:minimise, :playground})

        assert {:error, :not_placed} =
                 Arrangement.apply(document, "desk", {:restore, :playground})
      end
    end
  end

  describe "a refusal changes nothing" do
    setup do
      {:ok, layout: layout([window(@a, 0), tile(@b, 1)], [window(@a, 0)])}
    end

    test "for an app the document does not place", %{layout: layout} do
      assert {:error, :not_placed} = Arrangement.apply(layout, "desk", {:raise, @c})
      assert {:error, :not_placed} = Arrangement.apply(layout(), "desk", {:close, @a})
    end

    test "for a placement in the hand, where every app is full; the stacking gestures stand",
         %{layout: layout} do
      for gesture <- [
            {:move, @a, @window},
            {:resize, @a, @window},
            {:tile, @a, :left, 2000},
            {:full, @a}
          ] do
        assert {:error, :hand} = Arrangement.apply(layout, "hand", gesture)
      end

      assert {:ok, _} = Arrangement.apply(layout, "hand", {:minimise, @a})
      assert {:ok, _} = Arrangement.apply(layout, "hand", {:close, @a})
    end

    test "for a geometry or a share outside the layout's bounds, with the layout's sentence",
         %{layout: layout} do
      for geometry <- [
            %{x: 10_001, y: 0, w: 100, h: 100},
            %{x: -1, y: 0, w: 100, h: 100},
            %{x: 0, y: 0, w: 0, h: 100},
            %{x: 0, y: 0, w: 100, h: 10_001}
          ] do
        assert {:error, {:invalid, sentence}} =
                 Arrangement.apply(layout, "desk", {:move, @a, geometry})

        assert sentence =~ "w and h"
      end

      for share <- [0, 10_001] do
        assert {:error, {:invalid, _}} =
                 Arrangement.apply(layout, "desk", {:tile, @a, :left, share})

        assert {:error, {:invalid, _}} =
                 Arrangement.apply(layout, "desk", {:resize, @b, share})
      end
    end
  end

  describe "an app opened that the layout does not place" do
    test "is full in the hand, a tile where its hint asks, and otherwise a window cascaded" do
      assert %{placement: :full} = Arrangement.open(@a, nil, "hand", 0)

      assert %{placement: :tile, side: :left, share: 3000} =
               Arrangement.open(@a, %Prima.Manifest.Tincture.Size{tile: "left"}, "desk", 0)

      assert %{placement: :window, geometry: first} = Arrangement.open(@a, nil, "desk", 0)
      assert %{placement: :window, geometry: second} = Arrangement.open(@a, nil, "desk", 1)
      assert second.x > first.x and second.y > first.y
      # Half the canvas's width and most of its height, so its words and its
      # name in the title bar are not cut.
      assert first.w >= 5000 and first.h >= 6800

      for placed <- 0..40 do
        layout = layout([])
        app = Arrangement.open(@a, nil, "desk", placed)
        assert {:ok, _} = Arrangement.apply(layout, "desk", {:open, @a, app})
      end
    end

    # The dock floats over the area's foot, fixed in pixels: no window opens
    # with any part under it, in every place of the cascade, on an 800 px
    # high desk and on one 400 px high.
    test "no window of the cascade opens under the dock" do
      css = File.read!(Path.expand("../../assets/css/canvas_chrome.css", __DIR__))
      [_, height] = Regex.run(~r/--canvas-dock-height: (\d+)px;/, css)

      [_, margin] =
        Regex.run(~r/--canvas-dock-top: calc\((\d+)px \+ var\(--canvas-dock-height\)\);/, css)

      dock = String.to_integer(height) + String.to_integer(margin)

      for area <- [800, 400], placed <- 0..9 do
        %{geometry: g} = Arrangement.open(@a, nil, "desk", placed)
        bottom = (g.y + g.h) * area / 10_000

        assert bottom <= area - dock,
               "window #{placed} ends at #{bottom} px of #{area}, under the dock from #{area - dock} px"
      end
    end
  end
end
