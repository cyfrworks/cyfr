# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.ManifestTinctureTest do
  @moduledoc """
  The frame, streams, actions and canvas blocks: their shapes, read into
  `Prima.Manifest.Tincture` and refused at every manifest write when
  wrong; the frame's size hint, held to its bounds; the canvas block's
  bounds; what a canvas reads of a card's params, kept with the block,
  and the acts on a card it sends; and an app's subjects.
  """

  use ExUnit.Case, async: true

  alias Prima.Manifest
  alias Prima.Manifest.Tincture
  alias Prima.Manifest.Tincture.Frame
  alias Prima.Manifest.Tincture.Size

  @size %{
    "min" => %{"w" => 320, "h" => 480},
    "preferred" => %{"w" => 400, "h" => 640},
    "aspect" => %{"w" => 9, "h" => 16},
    "tile" => "right"
  }

  @declared %{
    "frame" => %{"capabilities" => ["pointer_lock", "fullscreen"]},
    "actions" => ["execution.list", "records.get"],
    "streams" => [%{"name" => "executions.deltas", "subject" => "*"}]
  }

  defp manifest(tincture), do: %{"tincture" => tincture}

  defp refused(tincture) do
    assert {:error, {:invalid_tincture, sentence}} = Tincture.from_manifest(manifest(tincture))
    assert is_binary(sentence)

    assert {:error, {:invalid_manifest, [{:invalid_tincture, ^sentence}]}} =
             Manifest.validate(manifest(tincture), fn _ -> true end)

    sentence
  end

  test "a declaration reads into the struct" do
    assert {:ok, %Tincture{} = decl} = Tincture.from_manifest(manifest(@declared))

    assert decl.frame == %Frame{
             capabilities: ["pointer_lock", "fullscreen"],
             background: false,
             size: nil
           }

    assert decl.desktop == nil
    refute Tincture.canvas?(decl)
    assert decl.subjects == []

    assert decl.actions == ["execution.list", "records.get"]
    assert [%Tincture.Stream{name: "executions.deltas", subject: "*"}] = decl.streams

    assert Manifest.validate(manifest(@declared), fn _ -> true end) == :ok
  end

  test "a manifest that declares none of the blocks reads as the empty declaration" do
    assert {:ok, %Tincture{frame: %Frame{capabilities: []}, streams: [], actions: []}} =
             Tincture.from_manifest(manifest(%{"entry" => "index.html"}))

    assert {:ok, %Tincture{}} = Tincture.from_manifest(%{"name" => "db"})
  end

  # The seed's immutable versions still declare `window` hints, which
  # nothing reads: an extra of any shape, never a refusal.
  test "a declared window is an ignored extra, whatever its shape" do
    for window <- [%{"width" => 800, "height" => 600}, "800x600", 800, ["w"], true] do
      tincture = Map.put(@declared, "window", window)

      assert Manifest.validate(manifest(tincture), fn _ -> true end) == :ok, inspect(window)

      assert Tincture.from_manifest(manifest(tincture)) ==
               Tincture.from_manifest(manifest(@declared)),
             inspect(window)
    end
  end

  test "each malformed block is refused at every manifest write, with a sentence" do
    refused(%{"frame" => "yes"})
    refused(%{"frame" => %{"capabilities" => "pointer_lock"}})
    refused(%{"frame" => %{"capabilities" => ["Pointer Lock"]}})
    refused(%{"frame" => %{"background" => "yes"}})
    refused(%{"frame" => %{"sandbox" => "allow-same-origin"}})
    refused(%{"actions" => ["list"]})
    refused(%{"actions" => "execution.list"})
    refused(%{"streams" => [%{"name" => "deltas"}]})
    refused(%{"streams" => [%{"name" => "executions.deltas", "subject" => "a b"}]})
    refused(%{"streams" => [%{"name" => "executions.deltas", "topic" => "x"}]})
    refused(%{"canvas" => "yes"})
    refused(%{"canvas" => %{"wallpaper" => "x.png"}})
    refused(%{"subjects" => "run"})
  end

  test "a page talks to CYFR alone: a manifest that declares connect is refused at every write" do
    for connect <- [["api.example.com"], [], "api.example.com"] do
      assert {:error, {:invalid_manifest, [{:invalid_tincture, sentence}]}} =
               Manifest.validate(manifest(%{"connect" => connect}), fn _path -> true end)

      assert sentence =~ "tincture.connect is not a key a tincture declares"
    end

    assert :ok = Manifest.validate(manifest(%{"entry" => "index.html"}), fn _path -> true end)
  end

  test "frame.placement is no part of the grammar: a declaration naming it is refused" do
    for placement <- ["canvas", "desktop", nil] do
      assert refused(%{"frame" => %{"placement" => placement}}) ==
               "tincture.frame declares unknown key(s): placement"
    end
  end

  describe "the size hint" do
    test "reads into the struct, every part optional" do
      sized = put_in(@declared, ["frame", "size"], @size)
      assert {:ok, %Tincture{frame: %Frame{size: size}}} = Tincture.from_manifest(manifest(sized))

      assert size == %Size{
               min: %{w: 320, h: 480},
               preferred: %{w: 400, h: 640},
               aspect: %{w: 9, h: 16},
               tile: "right"
             }

      assert Manifest.validate(manifest(sized), fn _ -> true end) == :ok

      for {part, expected} <- [
            {%{}, %Size{}},
            {%{"tile" => "left"}, %Size{tile: "left"}},
            {%{"preferred" => %{"w" => 100, "h" => 4000}}, %Size{preferred: %{w: 100, h: 4000}}},
            {%{"aspect" => %{"w" => 1, "h" => 100}}, %Size{aspect: %{w: 1, h: 100}}}
          ] do
        assert {:ok, %Tincture{frame: %Frame{size: ^expected}}} =
                 Tincture.from_manifest(manifest(%{"frame" => %{"size" => part}})),
               inspect(part)
      end
    end

    test "is refused at every manifest write outside its bounds or its shape, with a sentence" do
      size = fn part -> %{"frame" => %{"size" => part}} end

      assert refused(size.(%{"min" => %{"w" => 99, "h" => 480}})) =~ "100 to 4000"
      assert refused(size.(%{"preferred" => %{"w" => 400, "h" => 4001}})) =~ "100 to 4000"
      assert refused(size.(%{"aspect" => %{"w" => 0, "h" => 16}})) =~ "1 to 100"
      assert refused(size.(%{"aspect" => %{"w" => 9, "h" => 101}})) =~ "1 to 100"
      assert refused(size.(%{"tile" => "top"})) =~ "left or right"

      assert refused(
               size.(%{
                 "min" => %{"w" => 400, "h" => 640},
                 "preferred" => %{"w" => 400, "h" => 639}
               })
             ) =~
               "at least its min"

      refused(size.("400x640"))
      refused(size.(%{"max" => %{"w" => 800, "h" => 600}}))
      refused(size.(%{"min" => %{"w" => 400}}))
      refused(size.(%{"min" => %{"w" => 400, "h" => 640, "d" => 1}}))
      refused(size.(%{"min" => %{"w" => 400.5, "h" => 640}}))
      refused(size.(%{"min" => %{"w" => "400", "h" => 640}}))
    end
  end

  describe "the blocks" do
    test "the blocks are frame, streams, actions and canvas" do
      assert Tincture.blocks() == ~w(frame streams actions canvas)
      assert Tincture.desktop_keys() == ~w(data feeds prefs chrome params acts playground)
    end

    # A canvas runs no operation: a block that names controls, an
    # installed version's among them, is refused as any unknown key is,
    # and no path reads it.
    test "a canvas block that names controls is refused" do
      control = %{"id" => "pause", "label" => "Pause", "operation" => "schedule.pause"}

      assert refused(%{"canvas" => %{"controls" => [control]}}) ==
               "tincture.canvas declares unknown key(s): controls"

      assert refused(%{"canvas" => %{"controls" => []}}) ==
               "tincture.canvas declares unknown key(s): controls"
    end
  end

  describe "the canvas block" do
    @desktop %{
      "data" => ["runs.changes", "schedules.changes", "attention.changes"],
      "feeds" => ["weather", "vpn"],
      "prefs" => %{
        "widgets" => %{
          "weather" => %{"fields" => %{"units" => %{"type" => "enum", "values" => ["c", "f"]}}}
        },
        "canvas" => %{"fields" => %{"compact" => %{"type" => "boolean"}}}
      },
      "chrome" => "chrome.css"
    }

    defp desktop(block), do: %{"canvas" => block}

    test "reads into the struct, its data and feeds becoming its streams" do
      assert {:ok, %Tincture{} = decl} = Tincture.from_manifest(manifest(desktop(@desktop)))
      assert Tincture.canvas?(decl)
      assert Manifest.validate(manifest(desktop(@desktop)), fn _ -> true end) == :ok

      assert %Tincture.Desktop{data: data, feeds: ["weather", "vpn"], chrome: "chrome.css"} =
               decl.desktop

      assert data == ["runs.changes", "schedules.changes", "attention.changes"]

      assert decl.streams == [
               %Tincture.Stream{name: "runs.changes"},
               %Tincture.Stream{name: "schedules.changes"},
               %Tincture.Stream{name: "attention.changes"},
               %Tincture.Stream{name: "feed.results", subject: "weather"},
               %Tincture.Stream{name: "feed.results", subject: "vpn"}
             ]

      assert decl.desktop.prefs == %{
               widgets: %{"weather" => %{"units" => %{"type" => "enum", "values" => ["c", "f"]}}},
               desktop: %{"compact" => %{"type" => "boolean"}}
             }
    end

    test "the block is spelled canvas: desktop is an unknown key, which validates and declares no canvas" do
      for key <- ["desktop", "wallpaper"] do
        unknown = manifest(%{"entry" => "index.html", key => @desktop})
        assert Manifest.validate(unknown, fn _ -> true end) == :ok, key
        assert {:ok, decl} = Tincture.from_manifest(unknown)
        refute Tincture.canvas?(decl), key
        assert decl.streams == [], key
      end

      assert {:ok, decl} = Tincture.from_manifest(manifest(desktop(@desktop)))
      assert Tincture.canvas?(decl)
    end

    test "the preferences schema's own section is spelled canvas: one spelled desktop is refused" do
      prefs = %{"desktop" => %{"fields" => %{"compact" => %{"type" => "boolean"}}}}

      assert refused(desktop(%{"prefs" => prefs})) ==
               "tincture.canvas.prefs declares unknown key(s): desktop"
    end

    test "every key is optional: a bare block is a desktop that reads nothing and offers nothing" do
      assert {:ok, decl} = Tincture.from_manifest(manifest(desktop(%{})))
      assert Tincture.canvas?(decl)
      assert decl.streams == []
      assert decl.desktop == %Tincture.Desktop{}

      # Each key alone.
      for key <- Tincture.desktop_keys() do
        assert {:ok, _} = Tincture.from_manifest(manifest(desktop(Map.take(@desktop, [key])))),
               key
      end
    end

    test "a desktop lists no streams of its own" do
      for streams <- [[], [%{"name" => "runs.changes"}]] do
        assert refused(%{"canvas" => %{}, "streams" => streams}) ==
                 "a tincture.canvas lists no tincture.streams: its data and feeds are the streams it reads"
      end
    end

    # A tracker's reading and its unit: what a canvas reads of a card's params.
    @tracker %{
      "type" => "object",
      "fields" => %{
        "reading" => %{"type" => "number"},
        "unit" => %{
          "type" => "enum",
          "values" => ["c", "f"],
          "labels" => %{"c" => "Degrees Celsius", "f" => "Degrees Fahrenheit"}
        }
      }
    }

    test "params is a shape of any type, kept normalized with the block; one that is no shape " <>
           "is refused with the shape's own path and reason; a block without it reads none" do
      for shape <- [
            @tracker,
            %{"type" => "list", "of" => %{"type" => "string"}},
            %{"type" => "number"}
          ] do
        block = Map.put(@desktop, "params", shape)
        assert Manifest.validate(manifest(desktop(block)), fn _ -> true end) == :ok
        assert {:ok, decl} = Tincture.from_manifest(manifest(desktop(block)))
        assert {:ok, normalized} = Prima.Canvas.Shape.validate(shape)
        assert decl.desktop.params == normalized, inspect(shape)
      end

      assert {:ok, decl} = Tincture.from_manifest(manifest(desktop(@desktop)))
      assert decl.desktop.params == nil

      for {shape, sentence} <- [
            {%{"type" => "colour"},
             "tincture.canvas.params: the shape at /type is refused for a shape whose type " <>
               "is none of the types"},
            {"number",
             "tincture.canvas.params: the shape at its root is refused for a value of " <>
               "another JSON type than its position takes"},
            {put_in(@tracker, ["fields", "reading", "max"], 3),
             "tincture.canvas.params: the shape at /fields/reading/max is refused for a key its " <>
               "object does not take"},
            {put_in(@tracker, ["fields", "unit", "labels"], %{"c" => "Degrees Celsius"}),
             "tincture.canvas.params: the shape at /fields/unit/labels/f is refused for a " <>
               "required field or key absent"}
          ] do
        assert refused(desktop(Map.put(@desktop, "params", shape))) == sentence, inspect(shape)
      end
    end

    @playground %{"x" => 6000, "y" => 500, "w" => 3500, "h" => 6000}

    test "playground is where the playground's window opens: a rectangle in hundredths, " <>
           "bounded as a layout window is" do
      {:ok, decl} =
        Tincture.from_manifest(manifest(desktop(Map.put(@desktop, "playground", @playground))))

      assert decl.desktop.playground == %{x: 6000, y: 500, w: 3500, h: 6000}

      {:ok, bare} = Tincture.from_manifest(manifest(desktop(@desktop)))
      assert bare.desktop.playground == nil

      edge = %{"x" => 0, "y" => 0, "w" => 10_000, "h" => 10_000}
      {:ok, whole} = Tincture.from_manifest(manifest(desktop(%{"playground" => edge})))
      assert whole.desktop.playground == %{x: 0, y: 0, w: 10_000, h: 10_000}

      sentence =
        "tincture.canvas.playground must be exactly x, y, w and h in hundredths of a " <>
          "percent: x and y whole numbers from 0, w and h from 1, each to 10000"

      for rect <- [
            Map.put(@playground, "w", 10_001),
            Map.put(@playground, "x", -1),
            Map.put(@playground, "h", 0),
            Map.put(@playground, "y", 5.5),
            Map.put(@playground, "x", "60"),
            Map.delete(@playground, "h"),
            Map.put(@playground, "z", 1),
            Map.put(@playground, "x", nil),
            [6000, 500, 3500, 6000],
            "right",
            true
          ] do
        assert refused(desktop(Map.put(@desktop, "playground", rect))) == sentence, inspect(rect)
      end
    end

    test "acts are the four acts on a card, each once, kept in the order declared" do
      for acts <- [
            ["answer.words", "dismiss", "change.words", "change.params"],
            ["change.params", "answer.words"],
            ["dismiss"],
            []
          ] do
        block = Map.put(@desktop, "acts", acts)
        assert Manifest.validate(manifest(desktop(block)), fn _ -> true end) == :ok
        assert {:ok, decl} = Tincture.from_manifest(manifest(desktop(block)))
        assert decl.desktop.acts == acts
      end

      assert Tincture.card_acts() == ["answer.words", "dismiss", "change.words", "change.params"]
      assert {:ok, decl} = Tincture.from_manifest(manifest(desktop(@desktop)))
      assert decl.desktop.acts == []

      for {acts, sentence} <- [
            {["answer.words", "change"],
             "tincture.canvas.acts names acts of answer.words, dismiss, change.words, " <>
               "change.params, got \"change\""},
            {["answer.words", nil],
             "tincture.canvas.acts names acts of answer.words, dismiss, change.words, " <>
               "change.params, got nothing"},
            # The act a canvas answered by a press is no act now: a canvas
            # that answers declares answer.words.
            {["answer", "dismiss"],
             "tincture.canvas.acts names acts of answer.words, dismiss, change.words, " <>
               "change.params, got \"answer\""},
            {["dismiss", "answer.words", "dismiss"], "tincture.canvas.acts names each act once"},
            {"answer", "tincture.canvas.acts must be a list of acts"},
            {%{"answer" => true}, "tincture.canvas.acts must be a list of acts"}
          ] do
        assert refused(desktop(Map.put(@desktop, "acts", acts))) == sentence, inspect(acts)
      end
    end

    # Review of A1, finding 1: a refused entry that is itself falsy was
    # taken for no refusal, and raised later in the stream rules.
    test "null and false desktop names refuse without raising" do
      for {key, valid} <- [{"data", "ok.changes"}, {"feeds", "ok"}], value <- [nil, false] do
        sentence = refused(desktop(%{key => [valid, value]}))
        assert sentence =~ "tincture.canvas.#{key} entries are each", inspect({key, value})
        assert sentence =~ "got #{if value == nil, do: "nothing", else: "false"}"
      end

      for value <- [nil, false] do
        assert refused(%{"actions" => [value]}) =~
                 "tincture.actions entries must be operation names"

        assert refused(%{"subjects" => [value]}) =~ "tincture.subjects names kinds of"
      end
    end

    # Review of A1, finding 5: a combining mark is a code point of its own.
    test "enum bounds count Unicode code points" do
      composed = fn count -> String.duplicate("e\u0301", count) end

      enum = fn value ->
        %{
          "prefs" => %{
            "canvas" => %{"fields" => %{"u" => %{"type" => "enum", "values" => [value]}}}
          }
        }
      end

      assert {:ok, _} = Tincture.from_manifest(manifest(desktop(enum.(composed.(128)))))
      assert refused(desktop(enum.(composed.(128) <> "e"))) =~ "1 to 256 code points"
    end

    test "data and feeds are each at most 32 names in their grammars, each once" do
      names = for i <- 1..32, do: "s#{i}.changes"
      feeds = for i <- 1..32, do: "f#{i}"

      assert {:ok, _} =
               Tincture.from_manifest(manifest(desktop(%{"data" => names, "feeds" => feeds})))

      assert refused(desktop(%{"data" => ["s0.changes" | names]})) ==
               "tincture.canvas.data names at most 32"

      assert refused(desktop(%{"feeds" => ["f0" | feeds]})) ==
               "tincture.canvas.feeds names at most 32"

      assert refused(desktop(%{"data" => ["runs"]})) =~ "each a dotted stream name"
      assert refused(desktop(%{"feeds" => ["Weather"]})) =~ "each a feed's name"
      assert refused(desktop(%{"data" => ["runs.changes", "runs.changes"]})) =~ "names each once"
      assert refused(desktop(%{"feeds" => ["vpn", "vpn"]})) =~ "names each once"
      assert refused(desktop(%{"data" => "runs.changes"})) =~ "must be a list of names"
    end

    test "prefs are at most 32 widgets of at most 16 typed fields, and a canvas section" do
      widgets = Map.new(1..32, &{"w#{&1}", %{}})
      fields = Map.new(1..16, &{"f#{&1}", %{"type" => "boolean"}})

      assert {:ok, decl} =
               Tincture.from_manifest(
                 manifest(
                   desktop(%{
                     "prefs" => %{"widgets" => Map.put(widgets, "w1", %{"fields" => fields})}
                   })
                 )
               )

      assert decl.desktop.prefs.widgets["w1"] == fields
      assert decl.desktop.prefs.widgets["w2"] == %{}

      prefs = fn prefs -> desktop(%{"prefs" => prefs}) end
      widget = fn fields -> prefs.(%{"widgets" => %{"weather" => %{"fields" => fields}}}) end

      assert refused(prefs.(%{"widgets" => Map.put(widgets, "w0", %{})})) =~ "at most 32 widgets"

      assert refused(widget.(Map.put(fields, "f0", %{"type" => "boolean"}))) =~
               "at most 16 fields"

      assert refused(prefs.(%{"widgets" => %{"Weather" => %{}}})) =~
               "a widget id is an identifier"

      assert refused(prefs.(%{"layout" => %{}})) =~ "unknown key(s): layout"

      assert refused(prefs.(%{"widgets" => %{"weather" => %{"fields" => %{}, "x" => 1}}})) =~
               "unknown key(s): x"

      for fixed <- Tincture.widget_fixed_fields() do
        assert refused(widget.(%{fixed => %{"type" => "boolean"}})) =~
                 "which every widget carries already"
      end

      # The canvas section has no fixed fields.
      assert {:ok, _} =
               Tincture.from_manifest(
                 manifest(prefs.(%{"canvas" => %{"fields" => %{"on" => %{"type" => "boolean"}}}}))
               )

      assert {:ok, typed} =
               Tincture.from_manifest(
                 manifest(
                   widget.(%{
                     "a" => %{"type" => "integer"},
                     "c" => %{"type" => "string"},
                     "d" => %{"type" => "string", "max" => 1},
                     "e" => %{"type" => "enum", "values" => Enum.map(1..64, &"v#{&1}")}
                   })
                 )
               )

      assert typed.desktop.prefs.widgets["weather"]["c"] == %{"type" => "string", "max" => 256}

      assert refused(widget.(%{"c" => %{"type" => "string", "max" => 257}})) =~
               "max is a whole number 1 to 256"

      assert refused(widget.(%{"c" => %{"type" => "string", "max" => 0}})) =~
               "max is a whole number 1 to 256"

      assert refused(widget.(%{"e" => %{"type" => "enum", "values" => []}})) =~ "1 to 64 strings"

      assert refused(
               widget.(%{"e" => %{"type" => "enum", "values" => Enum.map(0..64, &"v#{&1}")}})
             ) =~ "1 to 64 strings"

      assert refused(widget.(%{"e" => %{"type" => "enum", "values" => ["c", "c"]}})) =~
               "are distinct"

      assert refused(widget.(%{"e" => %{"type" => "enum", "values" => [""]}})) =~
               "1 to 256 code points"

      assert refused(widget.(%{"e" => %{"type" => "enum"}})) =~ "1 to 64 strings"

      assert refused(widget.(%{"t" => %{"type" => "time"}})) =~
               "type is one of boolean, integer, string, enum"

      # The canonical JSON encoder refuses floats, so the document has no
      # number field: a whole number is an integer.
      assert refused(widget.(%{"b" => %{"type" => "number"}})) ==
               "tincture.canvas.prefs.widgets.weather.fields.b must be an object whose type " <>
                 "is one of boolean, integer, string, enum"

      assert refused(widget.(%{"b" => %{"type" => "boolean", "max" => 1}})) =~
               "unknown key(s): max"
    end

    test "chrome is the relative path of a .css file in the version" do
      for path <- ["chrome.css", "themes/night.css"] do
        assert {:ok, %{desktop: %{chrome: ^path}}} =
                 Tincture.from_manifest(manifest(desktop(%{"chrome" => path})))
      end

      for path <- [
            "../chrome.css",
            "/chrome.css",
            "chrome.CSS",
            "chrome.txt",
            "a//b.css",
            "https://x.test/a.css",
            1
          ] do
        assert refused(desktop(%{"chrome" => path})) =~ "tincture.canvas.chrome must be",
               inspect(path)
      end
    end
  end

  describe "a tincture's subjects" do
    test "are kinds of run, thread, schedule, entry and file, each once" do
      assert Tincture.subject_kinds() == ~w(run thread schedule entry file)
      app = %{"subjects" => ["run", "file"]}

      assert {:ok, %Tincture{subjects: ["run", "file"]} = decl} =
               Tincture.from_manifest(manifest(app))

      assert Manifest.validate(manifest(app), fn _ -> true end) == :ok
      assert decl.desktop == nil

      assert refused(%{"subjects" => ["note"]}) =~
               "kinds of run, thread, schedule, entry, file"

      assert refused(%{"subjects" => ["run", "run"]}) == "tincture.subjects names each kind once"

      assert refused(%{"subjects" => %{"run" => true}}) ==
               "tincture.subjects must be a list of kinds"
    end
  end

  test "the name grammars the wire and the provider declarations share" do
    assert Tincture.stream_name?("executions.deltas")
    refute Tincture.stream_name?("executions")
    assert Tincture.operation_name?("execution.list")
    refute Tincture.operation_name?("execution.list.all")
    assert Tincture.literal_subject?("exec_1:2")
    refute Tincture.literal_subject?(Tincture.any_subject())
  end
end
