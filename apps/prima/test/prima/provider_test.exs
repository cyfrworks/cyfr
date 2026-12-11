# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.ProviderTest do
  @moduledoc """
  A provider's stream declarations: read through `Prima.Provider.streams/1`
  (none when it exports none), refused at the read when malformed, found
  by name among every provider's, and a subject admitted only by the
  stream's grammar whole. A canvas-readable stream's shape, refresh,
  filter, delivery contract and its one line of what it reads are held to
  their forms. Beside them, what
  a stream grant forwards.
  """

  use ExUnit.Case, async: true

  alias Prima.Provider
  alias Prima.Provider.Stream, as: ProviderStream

  @deltas %ProviderStream{
    name: "executions.deltas",
    topic: :execution_events,
    projection: ["seq", "delta"],
    subject: ~S"\Aexec_[A-Za-z0-9-]{1,64}\z",
    deadline_bound: 600
  }

  defmodule Streaming do
    @moduledoc false
    def streams do
      [
        %Prima.Provider.Stream{
          name: "executions.deltas",
          topic: :execution_events,
          projection: ["seq", "delta"],
          subject: ~S"\Aexec_[A-Za-z0-9-]{1,64}\z",
          deadline_bound: 600
        },
        %Prima.Provider.Stream{
          name: "builds.progress",
          topic: :builds,
          projection: ["build_id", "status"],
          deadline_bound: 300
        }
      ]
    end
  end

  defmodule Silent do
    @moduledoc false
    def service, do: "silent"
  end

  defmodule Twice do
    @moduledoc false
    def streams,
      do:
        List.duplicate(
          %Prima.Provider.Stream{name: "a.b", topic: :x, projection: ["f"], deadline_bound: 1},
          2
        )
  end

  # A value no report may carry.
  @canary "c4n4ry-provider-7d21"

  # Its tail is `@canary`, spelled again: a nested module cannot read the
  # attributes of the one around it.
  defmodule Improper do
    @moduledoc false
    def streams,
      do: [
        %Prima.Provider.Stream{name: "a.b", topic: :x, projection: ["f"], deadline_bound: 1}
        | "c4n4ry-provider-7d21"
      ]
  end

  defmodule Unanchored do
    @moduledoc false
    def streams,
      do: [
        %Prima.Provider.Stream{
          name: "a.b",
          topic: :x,
          projection: ["f"],
          subject: "exec_.*",
          deadline_bound: 1
        }
      ]
  end

  defmodule Readable do
    @moduledoc false
    def streams,
      do: [
        %Prima.Provider.Stream{
          name: "executions.deltas",
          topic: :execution_events,
          projection: ["seq", "delta", "revision", "at"],
          subject: ~S"\Aexec_[A-Za-z0-9-]{1,64}\z",
          deadline_bound: 600,
          shape: %{
            "type" => "object",
            "nullable" => false,
            "fields" => %{
              "seq" => %{"type" => "integer", "nullable" => false},
              "delta" => %{"type" => "json", "nullable" => false},
              "revision" => %{"type" => "integer", "nullable" => false},
              "at" => %{"type" => "time", "nullable" => false}
            },
            "required" => ["at", "revision"]
          },
          reads: "reads a run's output as it is written",
          refresh: {__MODULE__, :latest},
          filter: "seq",
          key: "seq",
          stale_after: 60
        }
      ]
  end

  defmodule Pictured do
    @moduledoc false
    # A frame's state: bound to the frame's scope, its refresh answering its
    # picture's revision, which an empty picture carries too.
    def streams,
      do: [
        %Prima.Provider.Stream{
          name: "frame.state",
          topic: :frame_state,
          projection: ~w(kind key value by by_kind revision at),
          subject: ~S"\A[a-z]+:[A-Za-z0-9_.:-]{1,200}\z",
          bind: :frame,
          deadline_bound: 86_400,
          shape: shape(),
          reads: "reads the values the canvas keeps for this thread",
          refresh: {__MODULE__, :picture},
          key: "key",
          removal: "removed",
          stale_after: 900
        }
      ]

    def picture(_ctx, _scope), do: {:ok, [], %{revision: 7}}

    defp shape do
      {:ok, shape} =
        Prima.Canvas.Shape.validate(%{
          "type" => "object",
          "fields" => %{
            "kind" => %{"type" => "enum", "values" => ["removed", "set"]},
            "key" => %{"type" => "string"},
            "value" => %{"type" => "json", "nullable" => true},
            "by" => %{"type" => "string"},
            "by_kind" => %{"type" => "enum", "values" => ["agent", "person"]}
          },
          "required" => ["by", "by_kind", "key", "kind"]
        })

      Prima.Provider.Stream.delivered(shape)
    end
  end

  defmodule Misshapen do
    @moduledoc false
    # A shape not yet normalized: a declaration promises the normalized one.
    def streams,
      do: [
        %Prima.Provider.Stream{
          name: "a.b",
          topic: :x,
          projection: ["f"],
          deadline_bound: 1,
          shape: %{"type" => "object", "fields" => %{"f" => %{"type" => "json"}}},
          reads: "reads f"
        }
      ]
  end

  test "a provider that exports no streams declares none" do
    assert Provider.streams(Silent) == []
  end

  test "a provider's declared streams are read whole" do
    assert [%ProviderStream{name: "executions.deltas"}, %ProviderStream{name: "builds.progress"}] =
             Provider.streams(Streaming)
  end

  # The report a raise leaves, its stacktrace included, as a crash log
  # would print it.
  defp raised(fun) do
    fun.()
  rescue
    e -> {:raised, Exception.format(:error, e, __STACKTRACE__)}
  else
    _answer -> :answered
  end

  test "a malformed declaration raises at the read, so the boot refuses it" do
    assert_raise ArgumentError, ~r/twice/, fn -> Provider.streams(Twice) end
    assert_raise ArgumentError, ~r/well-formed/, fn -> Provider.streams(Unanchored) end
  end

  test "a stream is well formed only with every field in its grammar" do
    assert ProviderStream.valid?(@deltas)
    refute ProviderStream.valid?(%{@deltas | name: "deltas"})
    refute ProviderStream.valid?(%{@deltas | topic: nil})
    refute ProviderStream.valid?(%{@deltas | topic: "execution_events"})
    refute ProviderStream.valid?(%{@deltas | projection: []})
    refute ProviderStream.valid?(%{@deltas | projection: ["seq", "seq"]})
    refute ProviderStream.valid?(%{@deltas | subject: ~S"\A(\z"})
    refute ProviderStream.valid?(%{@deltas | deadline_bound: 0})
    refute ProviderStream.valid?(%{name: "executions.deltas"})
  end

  test "a stream binds its subject to its holder, to the frame's thread, or to nothing, and only with a grammar" do
    refute ProviderStream.bound?(@deltas)
    held = %{@deltas | bind: :holder}
    assert ProviderStream.valid?(held)
    assert ProviderStream.bound?(held)
    threaded = %{@deltas | bind: :thread}
    assert ProviderStream.valid?(threaded)
    assert ProviderStream.bound?(threaded)

    # A holder's topic, and a thread's, is one of many, so a bound stream
    # has a subject grammar; any other binding is refused.
    refute ProviderStream.valid?(%{held | subject: nil})
    refute ProviderStream.valid?(%{threaded | subject: nil})
    refute ProviderStream.valid?(%{@deltas | bind: :anyone})
    refute ProviderStream.valid?(%{@deltas | bind: "holder"})
  end

  test "a stream binds its subject to its frame's scope, which the gate supplies, only with a grammar" do
    framed = %{@deltas | bind: :frame}
    assert ProviderStream.valid?(framed)
    assert ProviderStream.bound?(framed)
    refute ProviderStream.valid?(%{framed | subject: nil})
  end

  test "a malformed argument is refused, and the report never prints it" do
    for call <- [
          fn -> ProviderStream.bound?(%{bind: @canary}) end,
          fn -> ProviderStream.admits?(%{subject: @canary}, @canary) end
        ] do
      assert {:raised, report} = raised(call)
      refute report =~ @canary
      assert report =~ "expected a Prima.Provider.Stream"
    end

    assert {:raised, report} = raised(fn -> Provider.streams(Improper) end)
    refute report =~ @canary
    assert report =~ "well-formed"

    # An improper projection is refused before it is walked.
    refute ProviderStream.valid?(%{@deltas | projection: ["seq" | @canary]})
  end

  describe "a canvas-readable stream" do
    setup do
      {:ok, shape} =
        Prima.Canvas.Shape.validate(%{
          "type" => "object",
          "fields" => %{
            "kind" => %{"type" => "enum", "values" => ["changed", "removed", "moved"]},
            "seq" => %{"type" => "integer"},
            "delta" => %{"type" => "json"}
          }
        })

      shape = ProviderStream.delivered(shape)

      canvas = %{
        @deltas
        | projection: ["kind", "seq", "delta" | ProviderStream.delivery_fields()],
          shape: shape,
          reads: "reads a run's output as it is written",
          stale_after: 60
      }

      %{shape: shape, canvas: canvas}
    end

    test "carries none of shape, refresh, filter and the delivery contract by default" do
      assert %ProviderStream{
               shape: nil,
               refresh: nil,
               filter: nil,
               key: nil,
               removal: nil,
               reread: [],
               stale_after: nil
             } = @deltas
    end

    test "declares a normalized object shape whose fields are exactly its projection",
         %{shape: shape, canvas: canvas} do
      assert ProviderStream.valid?(canvas)
      canvas = %{canvas | projection: ["kind", "seq", "delta", "revision", "at"]}
      assert ProviderStream.valid?(canvas)

      refute ProviderStream.valid?(%{
               canvas
               | shape: %{"type" => "object", "fields" => shape["fields"]}
             })

      fewer = update_in(shape, ["fields"], &Map.delete(&1, "delta"))
      refute ProviderStream.valid?(%{canvas | shape: fewer})

      more =
        put_in(shape, ["fields", "credential"], %{
          "type" => "string",
          "nullable" => false,
          "max" => 256
        })

      refute ProviderStream.valid?(%{canvas | shape: more})

      {:ok, list} = Prima.Canvas.Shape.validate(%{"type" => "list", "of" => shape})
      refute ProviderStream.valid?(%{canvas | shape: list})

      refute ProviderStream.valid?(%{
               canvas
               | shape: %{"type" => "object", "fields" => %{"seq" => 1, "delta" => 2}}
             })

      refute ProviderStream.valid?(%{canvas | shape: "object"})
    end

    test "carries the delivery contract: a revision and a time, a key, a removal, rereads and a bound",
         %{shape: shape, canvas: canvas} do
      assert ProviderStream.valid?(%{canvas | key: "seq", removal: "removed", reread: ["moved"]})
      assert shape["required"] == ["at", "revision"]
      assert ProviderStream.delivered(shape) == shape

      # Each part held to its form: the two fields exactly as the contract
      # spells them and required, a projected key, kinds of the shape's own.
      for {why, bad} <- [
            {"no revision",
             %{canvas | shape: update_in(shape, ["fields"], &Map.delete(&1, "revision"))}},
            {"a nullable time",
             %{canvas | shape: put_in(shape, ["fields", "at", "nullable"], true)}},
            {"an optional revision", %{canvas | shape: %{shape | "required" => ["at"]}}},
            {"no bound", %{canvas | stale_after: nil}},
            {"a bound of zero", %{canvas | stale_after: 0}},
            {"an unprojected key", %{canvas | key: "credential"}},
            {"a removal no kind names", %{canvas | removal: "deleted"}},
            {"a reread no kind names", %{canvas | reread: ["deleted"]}},
            {"a reread twice", %{canvas | reread: ["moved", "moved"]}},
            {"a reread that is no list", %{canvas | reread: "moved"}}
          ] do
        refute ProviderStream.valid?(bad), why
      end

      # A stream without a shape declares none of it.
      refute ProviderStream.valid?(%{@deltas | stale_after: 60})
      refute ProviderStream.valid?(%{@deltas | key: "seq"})
      refute ProviderStream.valid?(%{@deltas | reread: ["moved"]})
    end

    test "declares its refresh as a {module, function} pair", %{canvas: canvas} do
      assert ProviderStream.valid?(%{canvas | refresh: {Streaming, :streams}})

      for refresh <- [
            Streaming,
            {Streaming},
            {Streaming, :streams, 2},
            {"Streaming", :streams},
            &Streaming.streams/0,
            {nil, :streams},
            {true, :streams},
            {false, :streams},
            {Streaming, nil},
            {Streaming, true},
            {Streaming, false}
          ] do
        refute ProviderStream.valid?(%{canvas | refresh: refresh}), inspect(refresh)
      end
    end

    test "says what it reads in one line; a stream with no shape needs none",
         %{canvas: canvas} do
      assert ProviderStream.valid?(canvas)

      for {why, reads} <- [
            {"no sentence", nil},
            {"an empty one", ""},
            {"a blank one", "  "},
            {"two lines", "reads a run's output\nas it is written"},
            {"a carriage return", "reads a run's output\ras it is written"},
            {"a vertical tab", "reads a run's output\vas it is written"},
            {"a form feed", "reads a run's output\fas it is written"},
            {"a next line", "reads a run's output\u0085as it is written"},
            {"a line separator", "reads one\u2028reads two"},
            {"a paragraph separator", "reads one\u2029reads two"},
            {"no text", :output},
            {"invalid UTF-8", <<0xFF>>}
          ] do
        refute ProviderStream.valid?(%{canvas | reads: reads}), why
      end

      assert @deltas.reads == nil
      assert ProviderStream.valid?(@deltas)
      assert ProviderStream.valid?(%{@deltas | reads: "reads a run's output as it is written"})
    end

    test "filters on a projected field, and only with a subject grammar" do
      assert ProviderStream.valid?(%{@deltas | filter: "seq"})
      refute ProviderStream.valid?(%{@deltas | filter: "feed"})
      refute ProviderStream.valid?(%{@deltas | filter: :seq})
      refute ProviderStream.valid?(%{@deltas | filter: "seq", subject: nil})
    end

    test "is not well formed missing any field, and the check reads none it lacks",
         %{canvas: canvas} do
      # Each field read from a struct that lacks it raised a KeyError whose
      # report printed the struct, this subject grammar included.
      readable = %{
        canvas
        | subject: ~S"\Ac4n4ry-stream-3b9f\z",
          refresh: {Streaming, :streams},
          filter: "seq",
          key: "seq",
          removal: "removed",
          reread: ["moved"]
      }

      assert ProviderStream.valid?(readable)

      for field <- readable |> Map.from_struct() |> Map.keys() do
        refute ProviderStream.valid?(Map.delete(readable, field)), "without #{field}"
      end
    end

    test "is read whole through the provider's declaration" do
      assert [
               %ProviderStream{
                 shape: %{"type" => "object"},
                 refresh: {Readable, :latest},
                 filter: "seq",
                 key: "seq",
                 stale_after: 60
               }
             ] = Provider.streams(Readable)

      assert_raise ArgumentError, ~r/well-formed/, fn -> Provider.streams(Misshapen) end
    end

    test "a frame-bound stream declares, and its refresh may answer its picture's revision" do
      assert [%ProviderStream{bind: :frame, refresh: {Pictured, :picture}} = stream] =
               Provider.streams(Pictured)

      assert ProviderStream.bound?(stream)

      # The second form: an empty picture that still carries its revision.
      {module, function} = stream.refresh
      assert {:ok, [], %{revision: 7}} = apply(module, function, [nil, "thread:sth_1"])
    end
  end

  test "a stream no provider declares is refused by name" do
    declared = Provider.streams(Streaming) ++ Provider.streams(Silent)

    assert {:ok, %ProviderStream{topic: :builds}} =
             Provider.fetch_stream(declared, "builds.progress")

    assert {:error, :undeclared_stream} = Provider.fetch_stream(declared, "vault.entries")
  end

  test "a subject is admitted only by the stream's grammar, whole" do
    assert ProviderStream.admits?(@deltas, "exec_01a09fee")
    refute ProviderStream.admits?(@deltas, "xexec_01a09fee")
    refute ProviderStream.admits?(@deltas, "exec_1 extra")
    refute ProviderStream.admits?(@deltas, nil)

    none = %{@deltas | subject: nil}
    assert ProviderStream.admits?(none, nil)
    refute ProviderStream.admits?(none, "exec_1")
  end

  test "a grant forwards its projection's fields and nothing else, and ends at its deadline" do
    now = ~U[2026-09-26 12:00:00Z]

    grant = %Prima.StreamGrant{
      topic: :execution_events,
      projection: ["seq", "delta"],
      subject: "exec_1",
      deadline: DateTime.add(now, 60, :second),
      grant_id: "sgr_1"
    }

    assert Prima.StreamGrant.project(grant, %{seq: 3, delta: "x", credential: "secret"}) ==
             %{"seq" => 3, "delta" => "x"}

    assert Prima.StreamGrant.project(grant, %{"seq" => 4}) == %{"seq" => 4}
    refute Prima.StreamGrant.expired?(grant, now)
    assert Prima.StreamGrant.expired?(grant, DateTime.add(now, 60, :second))
  end
end
