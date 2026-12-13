# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.RoomExcerpt do
  @moduledoc """
  What a shared thread says, read for the person's own Aqua by its tool.

  The person's assistant is not in the shared thread — nothing runs
  there — so a thread's lines are read here, under the person's own seat
  in it, when a question needs them: `threads.read` (`read_marked/2`)
  gives its newest lines and `threads.search` (`find/3`) the lines that
  hold some words (`Aqua.Providers.Thread`, which decides first which
  thread a turn may name). Nothing is handed to a turn unasked. Shared
  to private is the only direction; nothing here writes.

  `read_marked/2` marks each message the person has not seen, names a
  message of files alone as one, and counts them. The mark, the count
  and the lines come from one read (`Sanctum.SharedThreads.tail/3`):
  what someone else wrote past the person's read mark is unread, and
  their own messages never are. `find/3` reads up to
  `Sanctum.SharedThreads.search/4`'s lines, newest first, by the same
  seat and the same rule. Reading moves no read mark. Either answer is
  the call's result, kept as a row of the person's own thread as every
  call's result is (`Arca.TurnStorage.close_step/4`).

  Bounded: the lines that fit `max_bytes/0`, headed by one line naming
  the thread.
  """

  alias Sanctum.Context
  alias Sanctum.SharedThreads

  @max_bytes 16 * 1024
  @rows 40

  @typedoc "Which shared thread, and how the person sees it named."
  @type room :: %{
          required(:shared_thread_id) => String.t(),
          optional(:title) => String.t() | nil
        }

  @doc "The most bytes an answer's lines take, its heading aside."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  The thread's newest lines with those the person has not seen marked
  `(unread)`, and how many of the thread's messages are unread to them,
  those older than the lines included: `%{text, unread}`, the text empty
  when nobody has said anything there. `{:error, reason}` when the person
  holds no seat in the thread.
  """
  @spec read_marked(Context.t(), room()) ::
          {:ok, %{text: String.t(), unread: non_neg_integer()}} | {:error, term()}
  def read_marked(
        %Context{instance: instance, user_id: user_id},
        %{shared_thread_id: thread_id} = room
      )
      when is_binary(user_id) and is_binary(thread_id) do
    with {:ok, thread} <- SharedThreads.get(instance, user_id, thread_id),
         {:ok, %{read_seq: mark, unread: unread, messages: messages}} <-
           SharedThreads.tail(instance, user_id, thread_id, @rows) do
      case lines(instance, messages, user_id, mark) do
        [] ->
          {:ok, %{text: "", unread: unread}}

        lines ->
          {:ok, %{text: header(room, thread, unread) <> "\n" <> fit(lines), unread: unread}}
      end
    end
  end

  def read_marked(%Context{}, _room), do: {:error, :no_seat}

  @doc """
  The thread's lines that hold `q`, newest first, as one bounded text,
  and how many were found: `%{text, count}`, the text empty when no line
  holds it. `{:error, reason}` when the person's list of threads does not
  name the thread.
  """
  @spec find(Context.t(), room(), String.t()) ::
          {:ok, %{text: String.t(), count: non_neg_integer()}} | {:error, term()}
  def find(
        %Context{instance: instance, user_id: user_id},
        %{shared_thread_id: thread_id} = room,
        q
      )
      when is_binary(user_id) and is_binary(thread_id) and is_binary(q) do
    with {:ok, thread} <- SharedThreads.get(instance, user_id, thread_id),
         {:ok, messages} <- SharedThreads.search(instance, user_id, thread_id, q) do
      case lines(instance, messages, user_id, nil) do
        [] ->
          {:ok, %{text: "", count: 0}}

        lines ->
          heading = found(room, thread, q)
          lines = Enum.map(lines, &around(&1, q))
          {:ok, %{text: heading <> "\n" <> fit_newest_first(lines), count: length(lines)}}
      end
    end
  end

  def find(%Context{}, _room, _q), do: {:error, :no_seat}

  defp header(room, thread, unread) do
    title = present(room[:title]) || present(thread.title) || pair_name(thread) || "a thread"

    said =
      ~s(Read from the shared thread "#{title}" — for context only; nobody in this thread said it)

    if unread > 0,
      do: said <> "; the lines marked (unread) the person has not seen yet:",
      else: said <> ":"
  end

  defp found(room, thread, q) do
    title = present(room[:title]) || present(thread.title) || pair_name(thread) || "a thread"

    ~s(Read from the shared thread "#{title}" — for context only; nobody in this thread said it; ) <>
      ~s(its lines that hold "#{q}", newest first:)
  end

  defp present(text) when is_binary(text) and text != "", do: text
  defp present(_text), do: nil

  defp pair_name(%{with: %{name: name}}), do: present(name)
  defp pair_name(_thread), do: nil

  defp unread?(%{author: author, seq: seq}, user_id, mark),
    do: is_integer(mark) and seq > mark and author != user_id

  # What people said, each named once per author. With a read mark (`mark`
  # an integer) each message past it that someone else wrote is marked
  # unread, and a message of files alone is named as one; without, a
  # message with no words says nothing to read.
  defp lines(instance, messages, user_id, mark) do
    {lines, _names} =
      Enum.flat_map_reduce(messages, %{}, fn
        %{author: author} = message, names when is_binary(author) ->
          case said(message, mark) do
            nil ->
              {[], names}

            said ->
              {name, names} = name_of(instance, names, author)
              {[mark(message, user_id, mark) <> name <> ": " <> said], names}
          end

        _message, names ->
          {[], names}
      end)

    lines
  end

  defp said(%{content: content}, mark) when content in [nil, ""],
    do: if(is_integer(mark), do: "(sent files, with no words)")

  defp said(%{content: content}, _mark), do: String.trim(content)

  defp mark(message, user_id, mark),
    do: if(unread?(message, user_id, mark), do: "(unread) ", else: "")

  defp name_of(instance, names, user_id) do
    case names do
      %{^user_id => name} ->
        {name, names}

      _ ->
        name = Sanctum.Tenancy.Users.display_name(instance, user_id)
        {name, Map.put(names, user_id, name)}
    end
  end

  # A found line past the bound, cut around its first match as the
  # search found it (`Prima.TextMatch.match/2`), so the words it was found
  # for arrive whatever stands before them; a match within the bound's
  # head is left to the plain cut.
  defp around(line, _q) when byte_size(line) < @max_bytes, do: line

  defp around(line, q) do
    room = @max_bytes - 7

    case Prima.TextMatch.match(line, q) do
      {start, stop} when stop > @max_bytes - 3 ->
        from = max(start - div(max(room - (stop - start), 0), 2), 0)
        piece = line |> binary_part(from, min(room, byte_size(line) - from)) |> whole()
        "…" <> piece <> "…"

      _head_or_none ->
        line
    end
  end

  # A cut without the bytes of a character it split, at either end.
  defp whole(<<0b10::2, _::6, rest::binary>>), do: whole(rest)

  defp whole(piece) do
    if String.valid?(piece),
      do: piece,
      else: piece |> binary_part(0, byte_size(piece) - 1) |> whole()
  end

  # The newest lines that fit, oldest first. A single line past the bound
  # is cut rather than dropped, so the newest thing said always arrives.
  defp fit(lines), do: lines |> Enum.reverse() |> newest_fitting() |> Enum.join("\n")

  # Lines given newest first: those that fit, newest first.
  defp fit_newest_first(lines),
    do: lines |> newest_fitting() |> Enum.reverse() |> Enum.join("\n")

  # From lines newest first, the ones that fit, oldest first.
  defp newest_fitting(lines) do
    lines
    |> Enum.reduce_while({[], 0}, fn line, {acc, bytes} ->
      size = byte_size(line) + 1

      cond do
        bytes + size <= @max_bytes -> {:cont, {[line | acc], bytes + size}}
        acc == [] -> {:halt, {[Aqua.Text.cut(line, @max_bytes - 3)], @max_bytes}}
        true -> {:halt, {acc, bytes}}
      end
    end)
    |> elem(0)
  end
end
