# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Avatar.SetTest do
  @moduledoc """
  A set's record (`Aqua.Avatar.Set`): what it reads, and that each value
  past what it may be is refused in one sentence that says what to write.
  """

  use ExUnit.Case, async: true

  alias Aqua.Avatar.Set

  @choice %{"name" => "grey", "title" => "Grey", "colours" => %{"coat" => "#888888"}}
  @slot %{"slot" => "head", "title" => "Character", "box" => [0, 0, 100, 100]}
  @record %{
    "canvas" => 100,
    "slots" => [@slot],
    "palette" => %{"title" => "Coat", "main" => "coat", "choices" => [@choice]},
    "arcane" => %{"title" => "Arcane", "by" => %{"default" => "#00FF00"}}
  }

  defp read(record), do: Set.read(Jason.encode!(record))
  defp with_slot(changes), do: %{@record | "slots" => [Map.merge(@slot, changes)]}
  defp with_palette(changes), do: Map.update!(@record, "palette", &Map.merge(&1, changes))
  defp with_arcane(changes), do: Map.update!(@record, "arcane", &Map.merge(&1, changes))

  defp with_choice(changes), do: with_palette(%{"choices" => [Map.merge(@choice, changes)]})

  test "a record reads whole, each thing it leaves out at its default" do
    assert {:ok, record} = read(@record)

    assert record.slots == [
             %{
               slot: "head",
               title: "Character",
               always: false,
               dressed: false,
               at: 64,
               box: {0, 0, 100, 100},
               view: {0, 0, 100, 100}
             }
           ]

    assert record.swatches == []
    assert record.arcane == %{title: "Arcane", swatches: [], by: %{"default" => "#00ff00"}}

    assert record.palette.choices == [
             %{name: "grey", title: "Grey", colours: %{"coat" => "#888888"}}
           ]
  end

  test "every value past what it may be is refused, in one sentence that says what to write" do
    slots = "Give each slot in set.json a slot, a title and a box on its canvas."
    palette = "Give each palette choice in set.json a name, a title and colours, main among them."
    choices = "Give set.json a palette with a title, a main and 1 to 48 choices."
    arcane = "Write arcane in set.json with a title, and each colour as #rrggbb."
    by = "Give set.json an arcane with a title, and by, a default and at most 48 colours."
    many = &Map.new(1..&1, fn n -> {"c#{n}", "#888888"} end)
    # One letter to the eye, with an accent for each byte pair.
    accents = "e" <> String.duplicate("\u0301", 40)

    for {record, says} <- [
          {[], "Write set.json as one JSON object."},
          {%{}, "Give set.json a canvas from 16 to 4096."},
          {%{@record | "canvas" => 15}, "Give set.json a canvas from 16 to 4096."},
          {%{@record | "canvas" => 4_097}, "Give set.json a canvas from 16 to 4096."},
          {%{@record | "canvas" => 99.5}, "Give set.json a canvas from 16 to 4096."},
          {%{@record | "slots" => []}, "Give set.json 1 to 12 slots."},
          {%{@record | "slots" => for(n <- 1..13, do: %{@slot | "slot" => "s#{n}"})},
           "Give set.json 1 to 12 slots."},
          {%{@record | "slots" => [@slot, @slot]}, "Name each slot once in set.json."},
          {%{@record | "slots" => ["head"]}, slots},
          {with_slot(%{"slot" => "Head"}), slots},
          {with_slot(%{"slot" => "a/b"}), slots},
          {with_slot(%{"slot" => String.duplicate("a", 33)}), slots},
          {with_slot(%{"slot" => "set"}), slots},
          {with_slot(%{"slot" => "palette"}), slots},
          {with_slot(%{"slot" => "arcane"}), slots},
          {with_slot(%{"title" => ""}), slots},
          {with_slot(%{"title" => 7}), slots},
          {with_slot(%{"title" => "a\u0001"}), slots},
          {with_slot(%{"title" => String.duplicate("a", 81)}), slots},
          {with_slot(%{"title" => accents}), slots},
          {with_slot(%{"box" => [0, 0, 100]}), slots},
          {with_slot(%{"box" => [0, 0, 100, "100"]}), slots},
          {with_slot(%{"box" => [0, 0, 0, 100]}), slots},
          {with_slot(%{"box" => [0, 0, 100, 0.5]}), slots},
          {with_slot(%{"box" => [0, 0, 201, 100]}), slots},
          {with_slot(%{"box" => [-201, 0, 100, 100]}), slots},
          {with_slot(%{"view" => [0, 0, 201, 100]}), slots},
          {with_slot(%{"at" => 0}), slots},
          {with_slot(%{"at" => 513}), slots},
          {with_slot(%{"at" => "64"}), slots},
          {with_palette(%{"choices" => []}), choices},
          {with_palette(%{"choices" => List.duplicate(@choice, 49)}), choices},
          {with_palette(%{"title" => accents}), palette},
          {with_palette(%{"main" => "line"}), palette},
          {with_choice(%{"name" => "a b"}), palette},
          {with_choice(%{"title" => accents}), palette},
          {with_choice(%{"colours" => %{"coat" => "red;background:url(x)"}}), palette},
          {with_choice(%{"colours" => %{"coat" => "#888888", "a\"b" => "#888888"}}), palette},
          {with_choice(%{"colours" => Map.put(many.(12), "coat", "#888888")}), palette},
          {with_choice(%{"colours" => %{}}), palette},
          {Map.put(@record, "swatches", ["#12345"]), "Write each swatch in set.json as #rrggbb."},
          {Map.put(@record, "swatches", ["#123456;x"]),
           "Write each swatch in set.json as #rrggbb."},
          {Map.put(@record, "swatches", List.duplicate("#123456", 49)),
           "Give set.json at most 48 swatches."},
          {Map.put(@record, "swatches", "#123456"), "Give set.json at most 48 swatches."},
          {with_arcane(%{"title" => accents}), arcane},
          {with_arcane(%{"by" => %{"default" => "teal"}}), arcane},
          {with_arcane(%{"by" => %{"default" => "#00ff00", "a b" => "#00ff00"}}), arcane},
          {with_arcane(%{"swatches" => ["teal"]}), "Write each swatch in set.json as #rrggbb."},
          {Map.delete(@record, "arcane"), by},
          {with_arcane(%{"by" => %{"other" => "#00ff00"}}), by},
          {with_arcane(%{"by" => Map.put(many.(48), "default", "#00ff00")}), by}
        ] do
      assert {record, read(record)} == {record, {:error, says}}
    end

    assert Set.read("{") == {:error, "Write set.json as one JSON object."}

    assert Set.read(Jason.encode!(@record) <> String.duplicate(" ", 16 * 1024)) ==
             {:error, "Make set.json smaller than 16 KB."}
  end

  test "each bound is one a record may stand at" do
    assert {:ok, _} = read(with_slot(%{"title" => String.duplicate("a", 80), "at" => 512}))

    assert {:ok, _} =
             read(with_slot(%{"slot" => String.duplicate("a", 32), "box" => [-200, 0, 200, 1]}))

    assert {:ok, _} =
             read(%{@record | "slots" => for(n <- 1..12, do: %{@slot | "slot" => "s#{n}"})})

    assert {:ok, _} = read(with_palette(%{"choices" => List.duplicate(@choice, 48)}))
    assert {:ok, _} = read(Map.put(@record, "swatches", List.duplicate("#123456", 48)))
  end
end
