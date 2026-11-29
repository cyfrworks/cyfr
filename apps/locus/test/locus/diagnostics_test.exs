# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.DiagnosticsTest do
  @moduledoc """
  Whatever a build writes, the lines kept of it encode on the wire: valid
  UTF-8, each within the line bound with its `stage: ` prefix as a client
  keeps it, all within the log bound, each charged as its whole encoded
  progress line; the build's own lines stop at a budget behind one line
  saying so, and the builder's keep a reserve past it.
  """

  use ExUnit.Case, async: true

  alias Prima.BuilderProtocol
  alias Locus.Diagnostics

  @log Path.expand("../../../../tests/fixtures/locus_builds.json", __DIR__)
       |> File.read!()
       |> Jason.decode!()
       |> Map.fetch!("log")

  # What each admitted line spells, read back from its progress line.
  defp read!(admitted) do
    for progress <- admitted do
      assert {:ok, {:progress, stage, message}} = BuilderProtocol.read_line(progress)
      {stage, message}
    end
  end

  # The log a client keeps of the admitted lines: each as a person reads it.
  defp encodes!(admitted) do
    for {stage, message} <- read!(admitted), do: BuilderProtocol.diagnostic(stage, message)
  end

  # The bytes the admitted lines cost on the wire, each with its newline.
  defp charged(admitted), do: Enum.reduce(admitted, 0, &(byte_size(&1) + 1 + &2))

  defp cost(stage, message) do
    {:ok, line} = BuilderProtocol.encode_progress(stage, message)
    byte_size(line) + 1
  end

  test "a line is its stage and its message, and an empty message is no line" do
    budget = Diagnostics.budget()

    assert [progress] = Diagnostics.admit(budget, :output, "Compiling vector v0.1.0")
    assert {:ok, ^progress} = BuilderProtocol.encode_progress(:output, "Compiling vector v0.1.0")
    assert encodes!([progress]) == ["output: Compiling vector v0.1.0"]

    assert Diagnostics.admit(budget, :output, "") == []
  end

  test "bytes that are not UTF-8 are replaced, so the line encodes" do
    admitted = Diagnostics.admit(Diagnostics.budget(), :output, <<"ok ", 0xFF, 0xFE, " still">>)
    assert [{:output, message}] = read!(admitted)
    assert String.valid?(message)
    assert message =~ "ok " and message =~ " still"
    encodes!(admitted)
  end

  test "a line longer than the wire's bound goes out in pieces cut between characters" do
    max = BuilderProtocol.max_line_bytes()
    long = String.duplicate("é", max)

    admitted = Diagnostics.admit(Diagnostics.budget(), :validating, long)
    pieces = read!(admitted)
    assert length(pieces) == 3
    assert Enum.map_join(pieces, fn {_stage, message} -> message end) == long

    for line <- encodes!(admitted) do
      assert byte_size(line) <= max
      assert String.valid?(line)
    end
  end

  test "a build's log stops at its budget behind one line saying so, and stays stopped" do
    budget = Diagnostics.budget()
    line = String.duplicate("x", 1_000)

    admitted = Enum.flat_map(1..3_000, fn _ -> Diagnostics.admit(budget, :output, line) end)
    pieces = read!(admitted)
    lines = encodes!(admitted)

    assert charged(admitted) <= BuilderProtocol.max_log_bytes()
    assert length(pieces) < 3_000

    assert {:output, "the build's log passed" <> _} = List.last(pieces)
    assert Enum.count(pieces, fn {_stage, message} -> message =~ "is not kept" end) == 1

    # A short line that would fit never follows the line saying the rest is gone.
    assert Diagnostics.admit(budget, :output, "short") == []

    # The builder's own lines keep a reserve, so a refusal is still explained.
    explained = Diagnostics.admit(budget, :compiling, "the build produced more than 500 files")
    assert [{:compiling, "the build produced more than 500 files"}] = read!(explained)
    assert charged(admitted ++ explained) <= BuilderProtocol.max_log_bytes()

    assert encodes!(admitted ++ explained) ==
             lines ++ ["compiling: the build produced more than 500 files"]
  end

  test "a line is charged at its encoded size, escapes and multi-byte characters included" do
    # Six bytes of text: a quote and a backslash escape to two bytes each,
    # a control character to six, and `é` is two bytes as it is.
    message = ~s(a"\\) <> <<1>> <> "é"
    assert byte_size(message) == 6
    cost = cost(:output, message)
    assert cost == cost(:output, "") + byte_size(~s(a\\"\\\\\\u0001é))

    budget = Diagnostics.budget()
    admitted = Stream.repeatedly(fn -> Diagnostics.admit(budget, :output, message) end)

    kept =
      admitted
      |> Enum.take_while(fn [one] -> not cut?(one) end)
      |> length()

    # Every line the budget kept cost its encoded bytes: exactly as many fit
    # as the build's share of the log holds at that cost.
    share = BuilderProtocol.max_log_bytes() - reserve()
    assert kept == div(share, cost)
  end

  test "a one-byte message costs its whole envelope" do
    cost = cost(:output, "a")
    assert cost > 50

    budget = Diagnostics.budget()

    kept =
      Stream.repeatedly(fn -> Diagnostics.admit(budget, :output, "a") end)
      |> Enum.take_while(fn [one] -> not cut?(one) end)
      |> length()

    share = BuilderProtocol.max_log_bytes() - reserve()
    assert kept == div(share, cost)
  end

  test "a budget spent at the encoded bound admits nothing further, not even the cut line" do
    budget = Diagnostics.budget()
    max = BuilderProtocol.max_log_bytes()
    unit = cost(:compiling, "")
    long = String.duplicate("x", 60_000)

    # The builder's own lines fill the log to its last byte.
    full = div(max, unit + 60_000)
    admitted = Enum.flat_map(1..full, fn _ -> Diagnostics.admit(budget, :compiling, long) end)
    rest = max - charged(admitted)
    last = Diagnostics.admit(budget, :compiling, String.duplicate("y", rest - unit))
    assert charged(admitted ++ last) == max

    assert Diagnostics.admit(budget, :compiling, "a") == []
    assert Diagnostics.admit(budget, :output, "a") == []
    assert Diagnostics.admit(budget, :output, "b") == []
    encodes!(admitted ++ last)
  end

  test "a sentence is cut to the wire's bound between characters, and is never empty" do
    max = BuilderProtocol.max_line_bytes()

    assert Diagnostics.sentence("a reagent is not built from javascript") ==
             "a reagent is not built from javascript"

    cut = Diagnostics.sentence(String.duplicate("é", max))
    assert byte_size(cut) == max and String.valid?(cut)
    assert {:ok, _} = BuilderProtocol.encode_refusal({:malformed, cut})

    assert {:ok, _} = BuilderProtocol.encode_refusal({:unavailable, Diagnostics.sentence("")})
    assert String.valid?(Diagnostics.sentence(<<0xFF, 0xFE>>))
  end

  defp cut?(progress), do: progress =~ "the rest of it is not kept"

  # The build's share of the log ends where the cut line says it did.
  defp reserve do
    budget = Diagnostics.budget()
    long = String.duplicate("x", 60_000)

    [progress] =
      Stream.repeatedly(fn -> Diagnostics.admit(budget, :output, long) end)
      |> Enum.find(fn [one] -> cut?(one) end)

    [_, share] = Regex.run(~r/passed (\d+) bytes/, progress)
    BuilderProtocol.max_log_bytes() - String.to_integer(share)
  end

  describe "the vectors' log" do
    test "its bounds are the service's" do
      assert @log["piece_bytes"] == BuilderProtocol.max_line_bytes() - byte_size("validating: ")
      assert reserve() == @log["reserve_bytes"]

      share = BuilderProtocol.max_log_bytes() - @log["reserve_bytes"]

      assert @log["cut_message"] ==
               "the build's log passed #{share} bytes; the rest of it is not kept"
    end

    test "every case's lines are admitted to one budget as it says" do
      for %{"name" => name, "lines" => lines} = c <- @log["cases"] do
        budget = Diagnostics.budget()

        admitted =
          Enum.flat_map(lines, fn %{"stage" => stage, "message" => message} ->
            Diagnostics.admit(budget, String.to_existing_atom(stage), text(message))
          end)

        assert length(admitted) == c["admitted_lines"], name
        assert Enum.sum_by(admitted, &(byte_size(&1) + 1)) == c["charged"], name

        case c do
          %{"admitted" => expected} ->
            assert admitted == expected, name

          %{"admitted_sha256" => sha256} ->
            joined = Enum.join(admitted, "\n")
            assert Base.encode16(:crypto.hash(:sha256, joined), case: :lower) == sha256, name
        end
      end
    end

    test "every sentence is cut as it says" do
      for %{"name" => name, "text" => text} = c <- @log["sentences"] do
        sentence = Diagnostics.sentence(text(text))

        case c do
          %{"sentence" => expected} ->
            assert sentence == expected, name

          %{"sentence_bytes" => bytes, "sentence_sha256" => sha256} ->
            assert byte_size(sentence) == bytes, name
            assert Base.encode16(:crypto.hash(:sha256, sentence), case: :lower) == sha256, name
        end
      end
    end
  end

  # The vector's one grammar for a large text (its comment), held to its
  # sha256 before it is used.
  defp synthesize(%{"sha256" => sha256} = s) do
    text = synthesized(s)
    assert Base.encode16(:crypto.hash(:sha256, text), case: :lower) == sha256
    text
  end

  defp synthesized(%{"template" => template, "fills" => fills}) do
    parts = String.split(template, "@@")
    assert length(parts) == length(fills) + 1

    parts
    |> Enum.zip(fills ++ [nil])
    |> Enum.map(fn
      {part, nil} ->
        part

      {part, %{"item" => item, "times" => times, "joiner" => joiner}} ->
        item = if is_map(item), do: synthesized(item), else: item

        [
          part,
          1..times//1
          |> Enum.map(&String.replace(item, "{n}", Integer.to_string(&1)))
          |> Enum.intersperse(joiner)
        ]
    end)
    |> IO.iodata_to_binary()
  end

  # A case's text: as written, {"base64": b} for bytes that are no UTF-8,
  # or {"synthesize": s} for a large one.
  defp text(%{"base64" => b64}), do: Base.decode64!(b64)
  defp text(%{"synthesize" => s}), do: synthesize(s)
  defp text(text) when is_binary(text), do: text
end
