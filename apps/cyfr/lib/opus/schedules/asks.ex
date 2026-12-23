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
  One line: its `key`, short enough to name a form's field and the
  reagent's own, so what is chosen for one reagent is never read for
  another; its text, its words, the digest an answer is given under, the
  need it answers (nil for a line that uses no key), the entries an answer
  may use (nil as well) and how it `stands` for the schedule's next run:
  the answer the host would decide it by (`Sanctum.Questions.standing/4`),
  `:in_run` for one only a run can ask, nil for one with no answer.
  """
  @type row :: %{
          key: String.t(),
          line: String.t(),
          words: String.t(),
          digest: String.t(),
          need: map() | nil,
          entries: [map()] | nil,
          stands:
            %{effect: String.t(), until: DateTime.t() | nil, one_run: boolean()} | :in_run | nil
        }

  @doc """
  The lines of the release `ref`, whose manifest is `manifest`, for the
  schedule `schedule_id`, nil for one not made yet.
  """
  @spec lines(Context.t(), String.t(), map(), String.t() | nil) ::
          {:ok, [row()]} | {:error, term()}
  def lines(%Context{} = ctx, ref, manifest, schedule_id) do
    caller = Caller.encode(if schedule_id, do: {:schedule, schedule_id}, else: :unknown)
    {:ok, %{namespace: publisher, name: name}} = Prima.EntryRef.parse(ref)

    asks =
      for ask <- Asks.from_manifest(manifest) do
        %{line: Line.encode({:ask, ask.name}), words: ask.title, digest: Asks.digest(ask)}
      end

    with {:ok, reached} <- with_entries(ctx, Line.reached_by(manifest), []) do
      Enum.reduce_while(reached ++ asks, {:ok, []}, fn row, {:ok, done} ->
        case stands(ctx, ref, caller, row.line) do
          {:ok, stands} ->
            row =
              Map.merge(%{need: nil, entries: nil}, row)
              |> Map.put(:key, key(publisher, name, row))
              |> Map.put(:stands, stands)

            {:cont, {:ok, done ++ [row]}}

          {:error, _unread} = refused ->
            {:halt, refused}
        end
      end)
    end
  end

  defp key(publisher, name, row),
    do: "#{publisher}.#{name} #{row.digest}" |> Line.digest() |> String.slice(0, 16)

  defp with_entries(_ctx, [], done), do: {:ok, Enum.reverse(done)}

  defp with_entries(ctx, [%{line: line, need: need} | rest], done) do
    {:ok, {kind, _subject} = read} = Line.decode(line)
    row = %{line: line, words: Line.wants(read), digest: Line.digest(line)}

    if need == nil or Line.pattern?(read) do
      with_entries(ctx, rest, [row | done])
    else
      with {:ok, entries} <- Sanctum.Questions.offered_entries(ctx, need, kind),
           do: with_entries(ctx, rest, [Map.merge(row, %{need: need, entries: entries}) | done])
    end
  end

  defp stands(ctx, ref, caller, line) do
    {:ok, read} = Line.decode(line)

    if Line.pattern?(read) do
      {:ok, :in_run}
    else
      with {:ok, %{} = answer} <- Sanctum.Questions.standing(ctx, ref, caller, read) do
        one_run? = String.starts_with?(answer.caller, caller <> "/")
        {:ok, answer |> Map.take([:effect, :until]) |> Map.put(:one_run, one_run?)}
      end
    end
  end
end
