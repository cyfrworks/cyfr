# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Avatar.Set do
  @moduledoc """
  The record of a set of avatar parts, its folder's `set.json`: how the
  parts fit together, and the colours they are offered in.

      {
        "canvas": 512,
        "slots": [{"slot": "head", "title": "Character", "always": true,
                   "box": [0, 0, 512, 512]}],
        "palette": {"title": "Fur", "main": "fur",
                    "choices": [{"name": "grey", "title": "Grey",
                                 "colours": {"fur": "#a7a6a3"}}]},
        "swatches": ["#82384c"],
        "arcane": {"title": "Arcane", "swatches": ["#38d9c0"],
                   "by": {"default": "#38d9c0"}}
      }

    * `canvas` is the side of the square the parts are drawn on;
    * `slots` are in the order they are drawn, the first at the back. A
      slot is the folder of its parts. `box` is where a drawing that was
      not made for the canvas is fitted; `view` is the part of the canvas
      a picture of one part shows, the `box` when it is absent, with the
      character under it when `dressed`, drawn as at `at` pixels, 64 when
      absent. The first slot is the character's. An `always` slot is never
      empty;
    * `palette` holds the character's own colours, each choice naming
      every colour its drawings use, `main` among them. A colour of the
      person's own takes `main`'s place, and the first choice's others
      stand around it as they do around its `main`;
    * `swatches` are the colours offered for a part;
    * `arcane` is the one light of a whole face, the colour every drawing
      names `glow`: the colours offered for it, and the one it has until a
      person chooses, `by` the program or key a crew member runs on,
      `default` for any other.

  A record is read into text, numbers and colours alone, each within a
  bound, and refused in one sentence that says what to write in it.
  """

  alias Aqua.Avatar.Colour
  alias Aqua.Files.Path, as: AquaPath

  @max_bytes 16 * 1024
  @max_slots 12
  @max_choices 48
  @max_colours 12
  @max_side 4_096
  @max_title 80
  @own_keys ~w(set palette arcane)

  @type box :: {number(), number(), number(), number()}
  @type slot :: %{
          slot: String.t(),
          title: String.t(),
          always: boolean(),
          dressed: boolean(),
          at: pos_integer(),
          box: box(),
          view: box()
        }
  @type choice :: %{
          name: String.t(),
          title: String.t(),
          colours: %{String.t() => Colour.t()}
        }
  @type t :: %{
          canvas: pos_integer(),
          slots: [slot()],
          palette: %{title: String.t(), main: String.t(), choices: [choice()]},
          swatches: [Colour.t()],
          arcane: %{
            title: String.t(),
            swatches: [Colour.t()],
            by: %{String.t() => Colour.t()}
          }
        }

  @doc "The most bytes a record holds."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "A record from its bytes, or the sentence that says what to write in it."
  @spec read(binary()) :: {:ok, t()} | {:error, String.t()}
  def read(bytes) when byte_size(bytes) > @max_bytes,
    do: {:error, "Make set.json smaller than #{div(@max_bytes, 1024)} KB."}

  def read(bytes) when is_binary(bytes) do
    with {:ok, map} <- decoded(bytes),
         {:ok, canvas} <- canvas(map["canvas"]),
         {:ok, slots} <- slots(map["slots"], canvas),
         {:ok, palette} <- palette(map["palette"]),
         {:ok, swatches} <- swatches(map["swatches"] || []),
         {:ok, arcane} <- arcane(map["arcane"]) do
      {:ok, %{canvas: canvas, slots: slots, palette: palette, swatches: swatches, arcane: arcane}}
    end
  end

  # The names stay text: nothing in the file becomes an atom.
  defp decoded(bytes) do
    case Jason.decode(bytes) do
      {:ok, %{} = map} -> {:ok, map}
      _other -> {:error, "Write set.json as one JSON object."}
    end
  end

  defp canvas(side) when is_integer(side) and side in 16..@max_side, do: {:ok, side}
  defp canvas(_other), do: {:error, "Give set.json a canvas from 16 to #{@max_side}."}

  defp slots([_ | _] = slots, canvas) when length(slots) <= @max_slots do
    case each(slots, &slot(&1, canvas)) do
      {:ok, read} ->
        if Enum.uniq_by(read, & &1.slot) == read,
          do: {:ok, read},
          else: {:error, "Name each slot once in set.json."}

      :error ->
        {:error, "Give each slot in set.json a slot, a title and a box on its canvas."}
    end
  end

  defp slots(_other, _canvas), do: {:error, "Give set.json 1 to #{@max_slots} slots."}

  defp slot(%{"slot" => slot, "title" => title, "box" => box} = map, canvas) do
    with true <- slot_name?(slot) and slot not in @own_keys and title?(title),
         {:ok, box} <- box(box, canvas),
         {:ok, view} <- box(map["view"] || Tuple.to_list(box), canvas),
         at when is_integer(at) and at in 1..512 <- map["at"] || 64 do
      {:ok,
       %{
         slot: slot,
         title: title,
         always: map["always"] == true,
         dressed: map["dressed"] == true,
         at: at,
         box: box,
         view: view
       }}
    else
      _other -> :error
    end
  end

  defp slot(_other, _canvas), do: :error

  defp box([x, y, width, height] = box, canvas) do
    if Enum.all?(box, &(is_number(&1) and abs(&1) <= 2 * canvas)) and width >= 1 and height >= 1,
      do: {:ok, {x, y, width, height}},
      else: :error
  end

  defp box(_other, _canvas), do: :error

  defp palette(%{"title" => title, "main" => main, "choices" => [_ | _] = choices})
       when length(choices) <= @max_choices do
    with true <- title?(title),
         {:ok, choices} <- each(choices, &choice/1),
         true <- Enum.all?(choices, &is_map_key(&1.colours, main)) do
      {:ok, %{title: title, main: main, choices: choices}}
    else
      _other ->
        {:error,
         "Give each palette choice in set.json a name, a title and colours, main among them."}
    end
  end

  defp palette(_other),
    do: {:error, "Give set.json a palette with a title, a main and 1 to #{@max_choices} choices."}

  defp choice(%{"name" => name, "title" => title, "colours" => %{} = colours})
       when map_size(colours) <= @max_colours do
    with true <- AquaPath.valid_name?(name) and title?(title),
         {:ok, colours} <- named(colours) do
      {:ok, %{name: name, title: title, colours: Map.new(colours)}}
    else
      _other -> :error
    end
  end

  defp choice(_other), do: :error

  defp swatches(list) when is_list(list) and length(list) <= @max_choices do
    with :error <- each(list, &Colour.parse/1),
         do: {:error, "Write each swatch in set.json as #rrggbb."}
  end

  defp swatches(_other), do: {:error, "Give set.json at most #{@max_choices} swatches."}

  defp arcane(%{"title" => title, "by" => %{"default" => _} = by} = map)
       when map_size(by) <= @max_choices do
    with true <- title?(title),
         {:ok, swatches} <- swatches(map["swatches"] || []),
         {:ok, by} <- named(by) do
      {:ok, %{title: title, swatches: swatches, by: Map.new(by)}}
    else
      {:error, _sentence} = refused -> refused
      _other -> {:error, "Write arcane in set.json with a title, and each colour as #rrggbb."}
    end
  end

  defp arcane(_other),
    do:
      {:error,
       "Give set.json an arcane with a title, and by, a default and at most #{@max_choices} colours."}

  defp named(map) do
    each(Enum.sort(map), fn {name, value} ->
      with true <- AquaPath.valid_name?(name),
           {:ok, colour} <- Colour.parse(value) do
        {:ok, {name, colour}}
      else
        _other -> :error
      end
    end)
  end

  # Each of a list as `read` answers it, or `:error` at the first it refuses.
  defp each(list, read) do
    list
    |> Enum.reduce_while([], fn item, done ->
      case read.(item) do
        {:ok, value} -> {:cont, [value | done]}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      :error -> :error
      done -> {:ok, Enum.reverse(done)}
    end
  end

  @doc "Whether `name` can be a slot's: a short lower-case word, as a crew file names it."
  @spec slot_name?(term()) :: boolean()
  def slot_name?(name), do: is_binary(name) and name =~ ~r/\A[a-z][a-z0-9-]{0,31}\z/

  # Bounded by its bytes: one letter may carry any number of accents.
  defp title?(title),
    do: is_binary(title) and byte_size(title) in 1..@max_title and String.printable?(title)
end
