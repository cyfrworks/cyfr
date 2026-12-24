# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Schedules.Answer do
  @moduledoc """
  What a schedule's run came to, as whoever set its schedule reads it. The
  runner reads one thing of an answer, whether there is one (`none?/1`);
  what it says, and in which words it is handed over, is the reader's
  (`Aqua.ScheduleTurns`, `PrismWeb.SystemLayer`).
  """

  @typedoc """
  A run's end: its answer, its function's own error, why it gave neither,
  an answer retention has let go, or, to a reader that says so rather than
  wait, one that cannot be read just now.
  """
  @type t ::
          {:answer, term()} | {:error_answer, term()} | {:failed, String.t()} | :gone | :unread

  @doc """
  Whether a run answered nothing: null, no result at all or a blank text, a
  result's `ok` read as its value. Asked of the answer in its JSON form, or
  of an end already read (`of/2`).
  """
  @spec none?(term() | t()) :: boolean()
  def none?({:answer, nil}), do: true
  def none?({:answer, text}) when is_binary(text), do: blank?(text)
  def none?(ended) when is_tuple(ended) or ended in [:gone, :unread], do: false
  def none?(answer), do: answer |> read() |> none?()

  @doc """
  What the waiting end `ended` came to (its `execution_id` and `said`,
  `Arca.ScheduleOccurrences`), its answer read from the run that gave it.
  An error is a read that may answer later.
  """
  @spec of(Prima.Actor.t(), %{
          required(:execution_id) => String.t() | nil,
          required(:said) => String.t() | nil,
          optional(atom()) => term()
        }) :: {:ok, t()} | {:error, term()}
  def of(%Prima.Actor{}, %{said: said}) when is_binary(said), do: {:ok, {:failed, said}}

  def of(%Prima.Actor{} = actor, %{execution_id: run}) when is_binary(run) do
    with {:ok, _row, bytes} <- Arca.ExecutionPayloads.get(actor, run, "result"),
         {:ok, answer} <- Prima.Json.decode(bytes) do
      {:ok, read(answer)}
    else
      {:error, gone} when gone in [:not_found, :payload_corrupt, :invalid_json] -> {:ok, :gone}
      {:error, _unread} = unread -> unread
    end
  end

  @doc """
  The end `row` as the person, or the app that asked for its schedule, is
  handed it: which schedule's (`schedule_id`, `name`), when it `ran_at`, how
  it `ended` (`answer`, `error`, `failed`, `gone` or `unread`), the answer or
  the error's `value`, and its words, `text` (`text/1`). One that cannot be
  read just now says so, and hides none of the others.
  """
  @spec item(Prima.Actor.t(), %{
          required(:execution_id) => String.t() | nil,
          required(:said) => String.t() | nil,
          required(:schedule_id) => String.t(),
          required(:name) => String.t(),
          required(:ended_at) => DateTime.t(),
          optional(atom()) => term()
        }) :: map()
  def item(%Prima.Actor{} = actor, row) do
    came_to = with({:ok, ended} <- of(actor, row), do: ended, else: (_ -> :unread))

    {ended, value} =
      case came_to do
        {:answer, value} -> {"answer", value}
        {:error_answer, error} -> {"error", error}
        {:failed, _said} -> {"failed", nil}
        none when none in [:gone, :unread] -> {Atom.to_string(none), nil}
      end

    %{
      schedule_id: row.schedule_id,
      name: row.name,
      ran_at: DateTime.to_iso8601(row.ended_at),
      ended: ended,
      value: value,
      text: text(came_to)
    }
  end

  defp read(answer) do
    case {Prima.JsonForm.answer_case(answer), answer} do
      {:err, %{"err" => error}} -> {:error_answer, error}
      {:ok, %{"ok" => value}} when map_size(answer) == 1 -> {:answer, value}
      {:ok, value} -> {:answer, value}
    end
  end

  @doc """
  A value as text: a text as it is, anything else as its JSON, a member to
  a line, for a person reads it as Aqua does. An error's
  own sentence where its type holds one: the text itself, a record's
  `message`, or the one case of a variant; a blank one gave no reason.
  """
  @spec text(t()) :: String.t()
  def text({:answer, value}) when is_binary(value), do: value
  def text({:answer, value}), do: json(value)
  def text({:error_answer, error}), do: words(error)
  def text({:failed, said}), do: said
  def text(:gone), do: "The answer is no longer kept."
  def text(:unread), do: "The answer cannot be read just now."

  defp words(text) when is_binary(text) or is_nil(text),
    do: if(blank?(text || ""), do: "It gave no reason.", else: text)

  defp words(%{} = error) when map_size(error) == 1,
    do: error |> Map.values() |> hd() |> words()

  defp words(%{"message" => text} = error) when is_binary(text),
    do: if(blank?(text), do: Prima.Json.safe_encode(error), else: text)

  defp words(error), do: json(error)

  defp json(value), do: Jason.encode!(value, pretty: true)

  defp blank?(text), do: String.trim(text) == ""
end
