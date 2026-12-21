# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Avatar.Set do
  @moduledoc """
  The record of a set of avatar parts, its folder's `set.json`: how the
  parts fit together, and the colours they are offered in.

      {
        "canvas": 512,
        "slots": [{"slot": "hat", "title": "Hat", "always": false,
                   "box": [96, 6, 320, 190], "view": [18, 0, 476, 330]}],
        "palette": {"title": "Fur", "main": "fur",
                    "choices": [{"name": "plum", "title": "Plum",
                                 "colours": {"fur": "#a18ab7"}}]},
        "swatches": ["#82384c"],
        "glow": {"default": "#38d9c0", "openrouter": "#bb99f5"}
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
    * `glow` is the light's colour by the program or key a crew member
      runs on, `default` for any other.

  A record is read into text, numbers and colours alone, each within a
  bound.
  """

  alias Aqua.Avatar.Colour
  alias Aqua.Files.Path, as: AquaPath

  @max_bytes 32 * 1024
  @max_slots 12
  @max_choices 48
  @max_colours 12
  @max_side 4_096
  @own_keys ~w(set palette)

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
          glow: %{String.t() => Colour.t()}
        }

  @doc "A record from its bytes, or what is wrong with it, as the words after its name."
  @spec read(binary()) :: {:ok, t()} | {:error, String.t()}
  def read(bytes) when byte_size(bytes) > @max_bytes,
    do: {:error, "is larger than #{div(@max_bytes, 1024)} KB"}

  def read(bytes) when is_binary(bytes) do
    with {:ok, %{} = map} <- decoded(bytes),
         {:ok, canvas} <- canvas(map["canvas"]),
         {:ok, slots} <- slots(map["slots"], canvas),
         {:ok, palette} <- palette(map["palette"]),
         {:ok, swatches} <- colours(map["swatches"] || []),
         {:ok, glow} <- glow(map["glow"]) do
      {:ok, %{canvas: canvas, slots: slots, palette: palette, swatches: swatches, glow: glow}}
    else
      {:error, words} -> {:error, words}
      _other -> {:error, "is not a set's record CYFR can read"}
    end
  end

  # The names stay text: nothing in the file becomes an atom.
  defp decoded(bytes) do
    case Jason.decode(bytes) do
      {:ok, %{} = map} -> {:ok, map}
      _other -> {:error, "is not a set's record CYFR can read"}
    end
  end

  defp canvas(side) when is_integer(side) and side in 16..@max_side, do: {:ok, side}
  defp canvas(_other), do: {:error, "names no `canvas` from 16 to #{@max_side}"}

  defp slots([_ | _] = slots, canvas) when length(slots) <= @max_slots do
    with {:ok, read} <- each(slots, &slot(&1, canvas)) do
      if length(Enum.uniq_by(read, & &1.slot)) == length(read),
        do: {:ok, read},
        else: {:error, "names a slot twice"}
    end
  end

  defp slots(_other, _canvas), do: {:error, "names no `slots`, or more than #{@max_slots}"}

  defp slot(%{"slot" => slot, "title" => title, "box" => box} = map, canvas) do
    with true <- slot_name?(slot) and slot not in @own_keys and title?(title),
         {:ok, box} <- box(box, canvas),
         {:ok, view} <- box(map["view"] || Tuple.to_list(box), canvas),
         at when at in 1..512 <- map["at"] || 64 do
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
      _other -> {:error, "holds a slot CYFR cannot read"}
    end
  end

  defp slot(_other, _canvas), do: {:error, "holds a slot CYFR cannot read"}

  defp box([x, y, width, height] = box, canvas) do
    if Enum.all?(box, &is_number/1) and Enum.all?(box, &(abs(&1) <= 2 * canvas)) and
         width >= 1 and height >= 1,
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
      _other -> {:error, "holds a `palette` CYFR cannot read"}
    end
  end

  defp palette(_other),
    do: {:error, "names no `palette`, or more than #{@max_choices} choices in it"}

  defp choice(%{"name" => name, "title" => title, "colours" => %{} = colours})
       when map_size(colours) in 1..@max_colours do
    with true <- AquaPath.valid_name?(name) and title?(title),
         {:ok, colours} <- named(colours) do
      {:ok, %{name: name, title: title, colours: Map.new(colours)}}
    end
  end

  defp choice(_other), do: :error

  defp colours(list) when is_list(list) and length(list) <= @max_choices do
    with :error <- each(list, &Colour.parse/1),
         do: {:error, "holds a colour that is no `#rrggbb`"}
  end

  defp colours(_other), do: {:error, "holds more than #{@max_choices} swatches"}

  defp glow(%{"default" => _} = glow) when map_size(glow) <= @max_choices do
    case named(glow) do
      {:ok, glow} -> {:ok, Map.new(glow)}
      :error -> {:error, "holds a `glow` that is no `#rrggbb`"}
    end
  end

  defp glow(_other), do: {:error, "names no `glow` with a `default`"}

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

  defp each(list, read) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, done} ->
      case read.(item) do
        {:ok, value} -> {:cont, {:ok, [value | done]}}
        {:error, words} -> {:halt, {:error, words}}
        _other -> {:halt, :error}
      end
    end)
    |> then(fn
      {:ok, done} -> {:ok, Enum.reverse(done)}
      other -> other
    end)
  end

  @doc "Whether `name` can be a slot's: a short lower-case word, as a crew file names it."
  @spec slot_name?(term()) :: boolean()
  def slot_name?(name), do: is_binary(name) and name =~ ~r/\A[a-z][a-z0-9-]{0,31}\z/

  defp title?(title),
    do: is_binary(title) and String.length(title) in 1..40 and String.printable?(title)
end
