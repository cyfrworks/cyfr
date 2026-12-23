# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Schedules.Asks do
  @moduledoc """
  What the runs of a schedule would ask its person, read before any run
  asks: each line the reagent's manifest reaches
  (`Prima.Question.Line.reached_by/1`) and each action it declares, how it
  stands for this schedule already and, for one that uses a key, the keys
  its card would offer. The answers themselves are `question.set`'s.
  """

  alias Prima.Manifest.Asks
  alias Prima.Question.{Caller, Line}
  alias Sanctum.Context

  @typedoc """
  One line: its `key`, short enough to name a form's field; its text, its
  words, the digest an answer is given under, the entries an answer may
  use (nil for a line that uses none) and how it stands: `:always`,
  `:once` (allowed until a time) or `:never` for this schedule, `:in_run`
  for one only a run can ask, nil for one with no answer.
  """
  @type row :: %{
          key: String.t(),
          line: String.t(),
          words: String.t(),
          digest: String.t(),
          entries: [map()] | nil,
          stands: :always | :once | :never | :in_run | nil
        }

  @doc """
  The lines of the reagent whose manifest is `manifest` for the schedule
  `schedule_id`, nil for one not made yet; `answers` are the person's for
  that reagent (`question.answers`).
  """
  @spec lines(Context.t(), map(), [map()], String.t() | nil) :: {:ok, [row()]} | {:error, term()}
  def lines(%Context{} = ctx, manifest, answers, schedule_id) do
    asks =
      for ask <- Asks.from_manifest(manifest) do
        %{line: Line.encode({:ask, ask.name}), words: ask.title, digest: Asks.digest(ask)}
      end

    with {:ok, reached} <- with_entries(ctx, Line.reached_by(manifest), []) do
      {:ok,
       for row <- reached ++ asks do
         row
         |> Map.put_new(:entries, nil)
         |> Map.put(:key, String.slice(row.digest, 0, 16))
         |> Map.put(:stands, stands(row, answers, schedule_id))
       end}
    end
  end

  defp with_entries(_ctx, [], done), do: {:ok, Enum.reverse(done)}

  defp with_entries(ctx, [%{line: line, need: need} | rest], done) do
    {:ok, {kind, _subject} = read} = Line.decode(line)
    row = %{line: line, words: Line.wants(read), digest: Line.digest(line)}

    if need == nil or Line.pattern?(read) do
      with_entries(ctx, rest, [row | done])
    else
      with {:ok, entries} <- Sanctum.Questions.offered_entries(ctx, need, kind),
           do: with_entries(ctx, rest, [Map.put(row, :entries, entries) | done])
    end
  end

  # How a line stands for this schedule's runs, as the host would decide it
  # (`Sanctum.Questions`): its own answer, or for a declared action one for
  # every caller.
  defp stands(%{line: line, digest: digest}, answers, schedule_id) do
    {:ok, read} = Line.decode(line)
    caller = schedule_id && Caller.encode({:schedule, schedule_id})
    callers = if match?({:ask, _action}, read), do: [caller, Caller.any()], else: [caller]

    standing =
      for answer <- answers,
          answer.line == line and answer.caller in callers and live?(answer),
          answer.effect == "deny" or answer.declaration_digest == digest,
          do: answer

    cond do
      Line.pattern?(read) -> :in_run
      standing == [] -> nil
      Enum.any?(standing, &(&1.effect == "deny")) -> :never
      Enum.any?(standing, &is_nil(&1.until)) -> :always
      true -> :once
    end
  end

  defp live?(%{until: nil}), do: true
  defp live?(%{until: until}), do: DateTime.compare(until, DateTime.utc_now()) == :gt
end
