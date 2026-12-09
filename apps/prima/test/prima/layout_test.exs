# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.LayoutTest do
  @moduledoc """
  The layout document against `tests/fixtures/layout.json`: the valid
  document reads, writes back to itself and hashes to the fixture's
  canonical bytes and digest; every refused document is refused; a
  document of another version is refused by `validate/1` and decodes as
  `:unsupported_version`; and the shape's own rules — each placement's
  keys, canonical app order, a posture the document does not name read as
  empty, the two canvases it names, the bounds, a tincture nobody
  installed kept.
  """

  use ExUnit.Case, async: true

  alias Prima.Layout

  @vectors Path.expand("../../../../tests/fixtures/layout.json", __DIR__)

  defp vectors, do: @vectors |> File.read!() |> Jason.decode!()

  defp document(postures, daily \\ "t:local.canvas", workspace \\ "t:local.canvas"),
    do: %{"version" => 4, "daily" => daily, "workspace" => workspace, "postures" => postures}

  defp window(tincture, order \\ 0),
    do: %{
      "tincture" => tincture,
      "placement" => "window",
      "order" => order,
      "geometry" => %{"x" => 0, "y" => 0, "w" => 3000, "h" => 5000},
      "minimised" => false
    }

  defp full(tincture, order),
    do: %{"tincture" => tincture, "placement" => "full", "order" => order, "minimised" => false}

  defp desk(apps), do: document(%{"desk" => %{"tinctures" => apps}})

  describe "the fixture" do
    test "the valid document reads, writes back and hashes as the fixture says" do
      v = vectors()

      assert {:ok,
              %Layout{
                version: 4,
                daily: "t:local.canvas",
                workspace: "t:local.markets",
                playground: %{placement: :window}
              } = layout} =
               Layout.validate(v["valid"])

      assert Layout.to_json(layout) == v["valid"]
      assert Layout.encode(layout) == v["canonical"]
      assert Layout.digest(layout) == v["digest"]
      assert {:ok, ^layout} = Layout.decode(v["canonical"])
    end

    test "each placement reads as the struct with exactly its own fields set" do
      {:ok, layout} = Layout.validate(vectors()["valid"])

      assert {:ok, apps} = Layout.arrangement(layout, "desk")

      assert apps == [
               %{
                 tincture: "t:local.weather-look",
                 placement: :tile,
                 order: 0,
                 geometry: nil,
                 side: :right,
                 share: 2500,
                 minimised: false
               },
               %{
                 tincture: "t:example.com.not-installed",
                 placement: :tile,
                 order: 1,
                 geometry: nil,
                 side: :left,
                 share: 2000,
                 minimised: true
               },
               %{
                 tincture: "t:local.weather-lookup",
                 placement: :window,
                 order: 2,
                 geometry: %{x: 4700, y: 4400, w: 2300, h: 5000},
                 side: nil,
                 share: nil,
                 minimised: false
               },
               %{
                 tincture: "t:local.vault",
                 placement: :full,
                 order: 3,
                 geometry: nil,
                 side: nil,
                 share: nil,
                 minimised: true
               }
             ]
    end

    test "a tincture nobody installed is kept" do
      {:ok, layout} = Layout.validate(vectors()["valid"])
      assert "t:example.com.not-installed" in Layout.tinctures(layout)
    end

    test "every refused document is refused, with a sentence" do
      invalid = vectors()["invalid"]
      assert length(invalid) >= 30

      for %{"why" => why, "document" => document} <- invalid do
        assert {:error, {:invalid_layout, sentence}} = Layout.validate(document), why
        assert is_binary(sentence) and sentence != ""
      end
    end

    test "a document never carries an operation or a stream" do
      [operation, stream | _] = vectors()["invalid"]

      assert {:error, {:invalid_layout, sentence}} = Layout.validate(operation["document"])
      assert sentence =~ "action"
      assert {:error, {:invalid_layout, sentence}} = Layout.validate(stream["document"])
      assert sentence =~ "stream"
    end

    test "a document of another version is refused, and its stored bytes decode as unsupported" do
      unsupported = vectors()["unsupported"]
      assert length(unsupported) >= 2

      for %{"why" => why, "document" => document} <- unsupported do
        assert {:error, {:invalid_layout, sentence}} = Layout.validate(document), why
        assert sentence =~ "version must be 4", why
        assert {:error, :unsupported_version} = Layout.decode(Jason.encode!(document)), why
      end
    end
  end

  describe "the shape" do
    test "apps are held in {order, tincture} order, so the digest ignores the list's order" do
      apps = [
        window("t:local.vault", 1),
        full("t:local.timer", 0),
        window("t:local.clock", 1)
      ]

      {:ok, forward} = Layout.validate(desk(apps))
      {:ok, reversed} = Layout.validate(desk(Enum.reverse(apps)))

      {:ok, held} = Layout.arrangement(forward, "desk")

      assert Enum.map(held, & &1.tincture) ==
               ~w(t:local.timer t:local.clock t:local.vault)

      assert Layout.digest(forward) == Layout.digest(reversed)
    end

    test "a posture answers the daily thread's apps, and a posture the document does not name is empty" do
      {:ok, layout} =
        Layout.validate(document(%{"desk" => %{"tinctures" => [full("t:local.vault", 0)]}}))

      assert {:ok, [%{tincture: "t:local.vault", placement: :full, order: 0}]} =
               Layout.arrangement(layout, "desk")

      assert {:ok, []} = Layout.arrangement(layout, "hand")
      assert :error = Layout.arrangement(layout, "wall")
    end

    test "the daily thread's canvas and the default for workspace threads are each required, of any publisher" do
      assert {:ok, %Layout{daily: "t:alice.example.garden", workspace: "t:local.board"} = layout} =
               Layout.validate(document(%{}, "t:alice.example.garden", "t:local.board"))

      assert Layout.tinctures(layout) == ["t:alice.example.garden", "t:local.board"]

      for key <- ~w(daily workspace postures) do
        assert {:error, {:invalid_layout, sentence}} =
                 Layout.validate(Map.delete(document(%{}), key)),
               key

        assert sentence =~ "lacks #{key}"
      end

      assert {:error, {:invalid_layout, sentence}} =
               Layout.validate(Map.put(document(%{}), "canvases", []))

      assert sentence =~ "canvases"
    end

    test "the default names the shipped canvas for both threads, places nothing, and is itself valid" do
      default = Layout.default()

      assert default == %Layout{
               version: 4,
               daily: "t:local.canvas",
               workspace: "t:local.canvas",
               postures: %{}
             }

      assert Layout.tinctures(default) == ["t:local.canvas"]

      for name <- Layout.postures() do
        assert {:ok, []} = Layout.arrangement(default, name)
      end

      assert {:ok, ^default} = Layout.validate(Layout.to_json(default))
    end

    test "32 apps are held, and one more is not" do
      apps = fn n -> desk(for i <- 1..n//1, do: window("t:local.app-#{i}", i)) end

      assert {:ok, _} = Layout.validate(apps.(32))
      assert {:error, {:invalid_layout, sentence}} = Layout.validate(apps.(33))
      assert sentence =~ "at most 32 tinctures"
    end

    test "a window's geometry and a tile's share hold their bounds at both ends" do
      geometry = fn x, y, w, h ->
        desk([
          Map.put(window("t:local.vault"), "geometry", %{
            "x" => x,
            "y" => y,
            "w" => w,
            "h" => h
          })
        ])
      end

      tile = fn share ->
        desk([
          %{
            "tincture" => "t:local.vault",
            "placement" => "tile",
            "order" => 0,
            "side" => "left",
            "share" => share,
            "minimised" => false
          }
        ])
      end

      assert {:ok, _} = Layout.validate(geometry.(0, 0, 1, 1))
      assert {:ok, _} = Layout.validate(geometry.(10_000, 10_000, 10_000, 10_000))
      assert {:error, {:invalid_layout, _}} = Layout.validate(geometry.(0, 10_001, 1, 1))
      assert {:error, {:invalid_layout, _}} = Layout.validate(geometry.(0, 0, 1, 0))
      assert {:error, {:invalid_layout, _}} = Layout.validate(geometry.(0.5, 0, 1, 1))
      assert {:ok, _} = Layout.validate(tile.(1))
      assert {:ok, _} = Layout.validate(tile.(10_000))
      assert {:error, {:invalid_layout, sentence}} = Layout.validate(tile.(0))
      assert sentence =~ "share"
    end

    test "a refusal names the placement whose keys an app breaks" do
      assert {:error, {:invalid_layout, sentence}} =
               Layout.validate(desk([Map.put(window("t:local.vault"), "side", "left")]))

      assert sentence =~ "placed as a window"
      assert sentence =~ "side"
    end

    test "a version-3 document is refused for its version, and its stored bytes decode as unsupported" do
      document = %{
        "version" => 3,
        "canvases" => [%{"id" => "main", "tincture" => "t:local.canvas", "postures" => %{}}]
      }

      assert {:error, {:invalid_layout, sentence}} = Layout.validate(document)
      assert sentence =~ "version must be 4"
      assert {:error, :unsupported_version} = Layout.decode(Jason.encode!(document))
    end

    test "stored bytes of this version that do not read, or name no whole-number version, are refused" do
      broken = Jason.encode!(desk([Map.delete(window("t:local.vault"), "geometry")]))

      assert {:error, {:invalid_layout, _}} = Layout.decode(broken)
      assert {:error, {:invalid_layout, _}} = Layout.decode(~s({"version":"3","canvases":[]}))
      assert {:error, {:invalid_layout, _}} = Layout.decode(~s({"daily":"t:local.canvas"}))
      assert {:error, {:invalid_layout, _}} = Layout.decode("[2]")
    end

    test "a reference is spelt canonically" do
      # A reference that reads with space around it is one spelling too many.
      assert {:error, {:invalid_layout, sentence}} =
               Layout.validate(document(%{}, " t:local.canvas"))

      assert sentence =~ "must be spelt t:local.canvas"
    end

    test "what is not an object, or not JSON, is refused" do
      assert {:error, {:invalid_layout, _}} = Layout.validate([])
      assert {:error, {:invalid_layout, _}} = Layout.validate(nil)
      assert {:error, {:invalid_layout, _}} = Layout.decode("{")
    end
  end

  describe "the playground window" do
    @playground %{
      "placement" => "window",
      "order" => 0,
      "geometry" => %{"x" => 6000, "y" => 500, "w" => 3500, "h" => 6000},
      "minimised" => false
    }

    test "the daily thread's is the layout's own key, read and written back as a view" do
      {:ok, layout} = Layout.validate(vectors()["valid"])

      assert layout.playground == %{
               placement: :window,
               order: 0,
               geometry: %{x: 6000, y: 500, w: 3500, h: 6000},
               side: nil,
               share: nil,
               minimised: false
             }

      assert Layout.to_json(layout)["playground"] == @playground
    end

    # A layout with no playground is the document a CYFR before the key
    # stored: it reads, writes back without the key and keeps the digest
    # the fixture held before the key existed, so no stored layout moves.
    test "a layout with none reads as before, with no new version" do
      without = Map.delete(vectors()["valid"], "playground")
      {:ok, layout} = Layout.validate(without)

      assert layout.playground == nil
      assert Layout.version() == 4
      assert Layout.to_json(layout) == without

      assert Layout.digest(layout) ==
               "sha256:f84a4f4ae0988fd632873483b0c00702e325684c47a5f5d72561dd5f947d1def"
    end

    test "a workspace thread's stands beside its browser view, each kept apart" do
      browser = %{@playground | "order" => 2, "minimised" => true}
      json = %{"postures" => %{}, "browser" => browser, "playground" => @playground}

      assert {:ok,
              %{browser: %{placement: :window, order: 2}, playground: playground} = arrangement} =
               Layout.validate_thread_arrangement(json)

      assert playground.geometry == %{x: 6000, y: 500, w: 3500, h: 6000}
      assert Layout.thread_arrangement_to_json(arrangement) == json

      assert {:ok, %{browser: nil, playground: nil} = bare} =
               Layout.validate_thread_arrangement(%{"postures" => %{}})

      assert Layout.thread_arrangement_to_json(bare) == %{"postures" => %{}}

      for {playground, says} <- [
            {Map.put(@playground, "tincture", "t:local.vault"), "unknown key(s): \"tincture\""},
            {"right", "the arrangement's playground must be an object of its placement"},
            {Map.delete(@playground, "geometry"),
             "the arrangement's playground placed as a window"}
          ] do
        assert {:error, {:invalid_layout, sentence}} =
                 Layout.validate_thread_arrangement(%{
                   "postures" => %{},
                   "playground" => playground
                 })

        assert sentence =~ says, inspect(playground)
      end
    end

    # A view is a window: the shell draws a view only in a window's box, so
    # a view placed full or as a tile is refused for either key.
    test "a view placed full or as a tile is refused for either key" do
      full = %{"placement" => "full", "order" => 0, "minimised" => false}

      tile = %{
        "placement" => "tile",
        "order" => 0,
        "side" => "right",
        "share" => 5000,
        "minimised" => false
      }

      for key <- ["browser", "playground"], {placed, name} <- [{full, "full"}, {tile, "tile"}] do
        assert {:error, {:invalid_layout, sentence}} =
                 Layout.validate_thread_arrangement(%{"postures" => %{}, key => placed})

        assert sentence ==
                 "the arrangement's #{key}: the placement must be window, got \"#{name}\""
      end

      assert {:error, {:invalid_layout, sentence}} =
               Layout.validate(Map.put(vectors()["valid"], "playground", full))

      assert sentence == "the layout's playground: the placement must be window, got \"full\""
    end
  end
end
