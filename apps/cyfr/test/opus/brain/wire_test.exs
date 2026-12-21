# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Brain.WireTest do
  @moduledoc """
  The brain wire, the holder's side (`Opus.Brain.Wire`), against the
  vectors every driver reads too (`tests/fixtures/brain_wire.json`):
  every message's members and their types, the bounds and vocabularies,
  each example and `read` line read as it says, each `refuse` line
  refused for its reason, and each tool and list of `tools` measured and
  carried, or not, as it says.
  """
  use ExUnit.Case, async: true

  alias Opus.Brain.Wire

  @vectors Path.expand("../../../../../tests/fixtures/brain_wire.json", __DIR__)
  @external_resource @vectors

  setup_all do
    {:ok, vectors: @vectors |> File.read!() |> Jason.decode!()}
  end

  test "the version, bounds and vocabularies are the vectors'", %{vectors: v} do
    assert v["version"] == Wire.version()
    assert v["max_line_bytes"] == Wire.max_line_bytes()
    assert v["max_id_bytes"] == Wire.max_id_bytes()
    assert v["max_list"] == Wire.max_list()
    assert v["max_detail_bytes"] == Wire.max_detail_bytes()
    assert v["version_wait_ms"] == Wire.version_wait_ms()
    assert v["update_wait_ms"] == Wire.update_wait_ms()
    assert v["link_wait_ms"] == Wire.link_wait_ms()
    assert v["sign_in_wait_ms"] == Wire.sign_in_wait_ms()
    assert v["code_wait_ms"] == Wire.code_wait_ms()
    assert v["check_wait_ms"] == Wire.check_wait_ms()
    assert v["status_wait_ms"] == Wire.status_wait_ms()
    assert v["ways"] == Wire.ways()
    assert v["sign_in_word"] == Opus.Programs.Definition.sign_in_word()

    assert v["config"] ==
             Map.new(Wire.config(), fn {key, type} -> {key, Atom.to_string(type)} end)

    assert v["counts"] == Wire.counts()
    assert v["accountings"] == Wire.accountings()
    assert v["stops"] == Wire.stops()
    assert v["phases"] == Wire.phases()
    assert v["kinds"] == Wire.kinds()
    assert v["accounts"] == Wire.accounts()
    assert v["programs"] == Wire.programs()
    assert v["offers"] == Wire.offers()
    assert v["changes"] == Wire.changes()
    assert v["error_types"] == Wire.error_types()
    assert v["media_types"] == Wire.media_types()
    assert v["native"] == Wire.native()
    assert v["endings"] == Wire.endings()
  end

  test "every message is the vectors', and its example reads", %{vectors: v} do
    for {direction, key, vectors, read} <- [
          {:commands, "commands", v["commands"], &Wire.read_command/1},
          {:events, "events", v["events"], &Wire.decode/1}
        ] do
      ours = Wire.messages(direction)
      assert Enum.sort(Map.keys(ours)) == Enum.sort(Map.keys(vectors))

      for {name, {fields, optional, types}} <- ours do
        theirs = vectors[name]
        assert fields == theirs["fields"], "#{key} #{name}"
        assert Enum.sort(optional) == Enum.sort(theirs["optional"]), "#{key} #{name}"

        assert Map.new(types, fn {field, type} -> {field, Atom.to_string(type)} end) ==
                 theirs["types"],
               "#{key} #{name}"

        assert {:ok, read_back} = read.(Jason.encode!(theirs["example"])), "#{key} #{name}"
        assert read_back == theirs["example"]
      end
    end
  end

  test "each line the vectors read reads as they say", %{vectors: v} do
    for %{"name" => name, "from" => from, "line" => line, "reads" => reads} <- v["read"] do
      reader = if from == "holder", do: &Wire.read_command/1, else: &Wire.decode/1
      assert reader.(line) == {:ok, reads}, name
    end
  end

  test "each line the vectors refuse is refused for its reason", %{vectors: v} do
    for %{"name" => name, "from" => from, "reason" => reason} = refused <- v["refuse"] do
      line =
        case refused do
          %{"line" => line} ->
            line

          %{"line_bytes" => bytes} ->
            prefix = ~s({"t":"said","gen":0,"message":"m","text":")
            line = prefix <> String.duplicate("x", bytes - byte_size(prefix) - 2) <> ~s("})
            assert byte_size(line) == bytes
            line
        end

      reader = if from == "holder", do: &Wire.read_command/1, else: &Wire.decode/1
      assert reader.(line) == {:error, String.to_existing_atom(reason)}, name
    end
  end

  test "a command is written only as one the driver reads", %{vectors: v} do
    assert {:ok, line} = Wire.encode(v["commands"]["post"]["example"])
    assert Wire.read_command(line) == {:ok, v["commands"]["post"]["example"]}

    for refused <- [
          %{"t" => "start", "gen" => 0, "config" => %{"dangerously_skip_permissions" => true}},
          %{"t" => "post", "id" => "", "work" => "w", "content" => []},
          %{"t" => "hello", "v" => 1, "driver" => "d", "boot" => "b"},
          %{"t" => "answer", "id" => "a", "ask" => "k", "content" => "c"}
        ] do
      assert {:error, _not_a_command} = Wire.encode(refused), inspect(refused)
    end

    big = String.duplicate("x", Wire.max_line_bytes())

    assert Wire.encode(%{
             "t" => "post",
             "id" => "p",
             "work" => "w",
             "content" => [%{"type" => "text", "text" => big}]
           }) == {:error, :too_large}
  end

  test "each tool and list the vectors measure takes their bytes and is carried as they say",
       %{vectors: v} do
    tools = v["tools"]
    assert tools["max_description"] == Wire.max_description()
    assert tools["max_stub_argument"] == Wire.max_stub_argument()
    assert tools["max_tools_bytes"] == Wire.max_tools_bytes()
    assert tools["uncarried"] == Wire.uncarried()

    for %{"name" => name} = vector <- tools["cases"] do
      tool = built(vector)
      assert byte_size(Wire.stub_argument(tool)) == vector["stub_argument_bytes"], name
      assert Wire.tools_bytes([tool]) == vector["tools_bytes"], name
      assert Wire.carried?(tool) == vector["carried"], name

      if names = vector["names"],
        do: assert(Enum.sort(Wire.named_properties(tool["parameters"])) == Enum.sort(names), name)
    end

    for %{"name" => name, "pads" => pads} = list <- tools["lists"] do
      listed = Enum.map(pads, &built(%{"tool" => bare(), "pad" => &1}))
      assert Enum.all?(listed, &Wire.carried?/1), name
      assert Wire.tools_bytes(listed) == list["tools_bytes"], name
      assert list["tools_bytes"] <= Wire.max_tools_bytes() == list["fits"], name
    end
  end

  defp bare, do: %{"name" => "t", "description" => "", "parameters" => %{}}

  # A vector's tool: its `tool`, its description `[text, times]` that text
  # so many times, and `pad` letters y as its parameters' description.
  defp built(vector) do
    tool =
      case vector do
        %{"description" => [text, times]} ->
          Map.put(vector["tool"], "description", String.duplicate(text, times))

        _ ->
          vector["tool"]
      end

    case vector do
      %{"pad" => pad} when pad > 0 ->
        put_in(tool, ["parameters", "description"], String.duplicate("y", pad))

      _ ->
        tool
    end
  end

  test "the program's own lines are the native events", %{vectors: v} do
    for {name, %{"example" => example}} <- v["events"] do
      assert Wire.native?(example) == name in v["native"], name
    end
  end

  test "no reason the driver cuts keeps a credential's value past the holder's mask, and the " <>
         "holder masks before its own cut",
       %{vectors: v} do
    max = Wire.max_detail_bytes()

    for %{"kind" => kind, "words" => words, "reason" => reason} <- v["reason_cut"]["examples"] do
      passed = Opus.Brain.detail(reason)
      kept = pieces(words)
      assert String.starts_with?(passed, kind), reason
      refute String.contains?(passed, kept), passed
      if kept == [], do: assert(passed == reason)

      # The holder's own cut standing on each byte of the words, which
      # follow a line of their own.
      for at <- 1..byte_size(words) do
        passed = Opus.Brain.detail(String.duplicate("x", max - at - 1) <> "\n" <> words)
        refute kept != [] and String.contains?(passed, kept), passed
      end
    end
  end

  test "a program's version is the vectors' grammar within their bound, or no version, and " <>
         "the masking leaves a version as it is",
       %{vectors: v} do
    grammar = v["program_version"]
    assert grammar["pattern"] == Wire.version_pattern()
    assert grammar["max_bytes"] == Wire.max_version_bytes()

    for word <- grammar["valid"] do
      assert Wire.program_version(word) == word
      assert Opus.Brain.detail(word) == word
    end

    for word <- grammar["invalid"], do: assert(Wire.program_version(word) == nil, inspect(word))
    assert Wire.program_version(nil) == nil
  end

  # Every four bytes of each stand-in credential a vector's words carry
  # (`SAMPLE-ONLY-` and what follows): what a cut that keeps any of one
  # leaves of it.
  defp pieces(words) do
    for [value] <- Regex.scan(~r/SAMPLE-ONLY-[0-9]+/, words),
        at <- 0..(byte_size(value) - 4),
        do: binary_part(value, at, 4)
  end
end
