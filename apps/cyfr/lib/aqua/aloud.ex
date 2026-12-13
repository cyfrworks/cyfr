# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Aloud do
  @moduledoc """
  Saying part of a private exchange out loud.

  Talking to your own agent happens in your own athanor: your files, your
  credentials, nobody else in the room. Nothing you say there reaches a
  shared thread by inference, by plumbing, or because an agent was
  "summoned" — it reaches one because you said so.

  **This is the first deliberate copy in the system**, and it is the only
  one. Everywhere else, sharing is a grant that can be withdrawn; here the
  bytes genuinely move, because a transcript is not a capability. That
  asymmetry is the point rather than an oversight: you cannot un-say
  something, and pretending otherwise by "revoking" a line somebody has
  already read would be a worse lie than copying it honestly.

  ## What it refuses, and why

    * A source you cannot read, or a target you do not sit in. The source
      is a thread of your own athanor; the target is a
      shared thread you hold a seat in (`Sanctum.SharedThreads`, which
      answers a thread you do not sit in as a missing one). There is **no
      operator bypass**: a platform administrator holds no seat by the
      capability, and a copy belongs to the people of the thread alone.
    * A line that is not YOURS. You say aloud what you said — every
      selected message must be authored by the caller, or the verb would
      let one person speak another's words under their own name. One
      extension: a line your own assistant said to you, in your own
      athanor, is yours to share — it was said to nobody else. The copy
      says so (`shared_agent: true` in its payload) and is attributed to
      you, never to the assistant. Any other athanor's assistant's lines
      stay refused.
    * A copy into the SAME thread. Nothing to say aloud; the line is
      already there.

  Attachments are copied as **bytes** into the shared thread's own root
  (`shared/{thread}/…`). A reference left pointing at the source would be
  a link into your private storage handed to everyone in the thread —
  the read would fail for them if the boundary held, and leak if it did
  not. Copying is the only version of this that is both honest and
  reachable; a shared thread's files are bounded per file alone.
  """

  alias Arca.ThreadStorage, as: Threads
  alias Aqua.Attachments
  alias Sanctum.Context
  alias Sanctum.SharedThreads
  alias Sanctum.Tenancy.Users

  @agent_author Prima.Author.agent()

  @type error ::
          :not_a_member
          | :not_the_author
          | :same_thread
          | :not_found
          | :nothing_to_say
          | :attachment_missing
          | {:partly_posted, [map()], term()}
          | term()

  @typedoc """
  A selection as the person is shown it before it is said: each line in
  the order it was said, by its author's name (the person's public name,
  or Aqua for their assistant's line), an excerpt of its words and its
  files' names and sizes; and the shared thread's one name
  (`Sanctum.SharedThreads.get/3`'s `name`).
  """
  @type selection :: %{
          lines: [
            %{
              author: String.t(),
              excerpt: String.t(),
              files: [%{name: String.t(), size: non_neg_integer()}]
            }
          ],
          chat: String.t()
        }

  # How much of a line's words its excerpt carries, in characters.
  @excerpt_max 160

  @doc """
  What saying `message_ids` from the thread `source_id` onto the shared
  thread `target_id` says, read by the one resolve `post/5` makes and
  refused as it refuses, every line's files and its size included: the lines, their authors and files, and the
  chat (`t:selection/0`). Every id must be a line of the source: one that
  is not refuses the whole selection (`:not_found`), never a smaller one.
  For the person's eyes alone, on CYFR's card: it carries their private
  words.
  """
  @spec selection(Context.t(), String.t(), [String.t()], String.t()) ::
          {:ok, selection()} | {:error, error()}
  def selection(%Context{} = ctx, source_id, message_ids, target_id)
      when is_binary(source_id) and is_list(message_ids) and is_binary(target_id) do
    with {:ok, %{name: chat}, lines} <- resolved(ctx, source_id, message_ids, target_id),
         do: {:ok, %{lines: Enum.map(lines, fn {row, _files} -> line(ctx, row) end), chat: chat}}
  end

  @doc """
  Copy `message_ids` from the thread the caller is in onto the shared
  thread `target_id`, attributed to the caller.

  The source is read under `ctx` as it stands — the athanor you are already
  focused on, tenant-keyed like every other read. The target is read and
  written under your own seat in it. Everything a line can be refused for
  is asked of every line before the first is posted: every id must be a
  line of the source (`:not_found`), every file must still be there
  (`:attachment_missing`) and every line postable
  (`Sanctum.SharedThreads.postable/2`, whose refusal it answers).

  `client_id` is the caller's one identity for the paste: each line posts
  under it and its place in the selection, so the same paste sent again
  answers the lines that landed as they landed and posts the rest once.

  Returns the messages posted, a line that was already there marked
  `replayed: true` (`Sanctum.SharedThreads.post/7`). Each line is its own post: one that fails
  after others landed answers `{:partly_posted, posted, reason}`, the
  posts that landed and why the next did not, and posts nothing more.
  The originals are untouched — saying something aloud does not move it
  out of your own thread.
  """
  @spec post(Context.t(), String.t(), [String.t()], String.t(), String.t()) ::
          {:ok, [map()]} | {:error, error()}
  def post(%Context{} = ctx, source_id, message_ids, target_id, client_id)
      when is_binary(source_id) and is_list(message_ids) and is_binary(target_id) and
             is_binary(client_id) and client_id != "" do
    with {:ok, _thread, lines} <- resolved(ctx, source_id, message_ids, target_id),
         do: copy(ctx, source_id, target_id, lines, client_id)
  end

  # The one resolve of a paste, which its card (`selection/4`) and its act
  # (`post/5`) both make, refusing in this order: the source is not the
  # chat, the paste names a line, the source is the caller's own athanor,
  # the caller sits in the chat and it is open, every id is a line of the
  # source and the caller's to say, every file is still there, and every
  # line is one the chat takes (`Sanctum.SharedThreads.postable/2`).
  defp resolved(ctx, source_id, message_ids, target_id) do
    with {:ok, thread, rows} <- checked(ctx, source_id, message_ids, target_id),
         {:ok, lines} <- prepared(ctx, source_id, rows),
         do: {:ok, thread, lines}
  end

  # Every line's files read and every line asked whether it may be posted,
  # before the first is.
  defp prepared(ctx, source_id, rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      with {:ok, files} <- carry(ctx, source_id, row),
           :ok <- SharedThreads.postable(row.content || "", files) do
        {:cont, {:ok, [{row, files} | acc]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, lines} -> {:ok, Enum.reverse(lines)}
      refused -> refused
    end
  end

  # The checks a selection and its post share, in the order they refuse.
  defp checked(ctx, source_id, message_ids, target_id) do
    cond do
      source_id == target_id ->
        {:error, :same_thread}

      message_ids == [] ->
        {:error, :nothing_to_say}

      true ->
        with :ok <- owns(ctx, ctx.athanor_id),
             {:ok, thread} <- seated(ctx, target_id),
             {:ok, rows} <- take(ctx, source_id, message_ids),
             do: {:ok, thread, rows}
    end
  end

  defp line(%Context{} = ctx, row) do
    %{
      author: author_name(ctx, row),
      excerpt: excerpt(row.content || ""),
      files:
        Enum.map(Attachments.refs_of(row), &%{name: &1["filename"] || "", size: &1["size"] || 0})
    }
  end

  defp author_name(_ctx, %{author: @agent_author}), do: "Aqua"

  defp author_name(%Context{instance: instance}, %{author: id}),
    do: Users.public_name(instance, id)

  defp excerpt(text) do
    text = String.trim(text)

    if String.length(text) > @excerpt_max,
      do: String.slice(text, 0, @excerpt_max - 1) <> "…",
      else: text
  end

  # ---------------------------------------------------------------------------
  # Internal
  # ---------------------------------------------------------------------------

  # The source's athanor checked rather than trusting the focus: a context
  # is a struct, and this is the one verb that carries words out of an
  # athanor. The tenant-keyed reads would refuse a foreign thread anyway;
  # this refuses it by name instead of as a confusing miss.
  #
  # Deliberately NO `platform_admin` arm, here or on the target. The
  # capability is over the instance: letting it bypass the owner would
  # make the copy an export verb out of an athanor or into a thread. An
  # operator who is not the athanor's person is refused like anyone else.
  defp owns(%Context{instance: instance, user_id: user_id}, athanor_id)
       when is_binary(user_id) and is_binary(athanor_id) do
    if Users.own_athanor?(instance, user_id, athanor_id),
      do: :ok,
      else: {:error, :not_a_member}
  end

  defp owns(_ctx, _athanor_id), do: {:error, :not_a_member}

  # In the order they were said, whatever order the caller listed them.
  # Fetched by id rather than by walking the thread: a person may say aloud
  # something from far up a long thread.
  #
  # Author-only, enforced HERE and not in a client: every selected row must
  # be the caller's own, or — when the source is the caller's own athanor —
  # their assistant's answer to them. The copy is attributed to the caller,
  # so a foreign line would be one person speaking another's words under
  # their own name — refused whole, not filtered, so the person is told
  # rather than quietly published less than they picked (the same posture
  # as a missing attachment).
  #
  # Every id must be found: one that is not refuses the whole selection,
  # never a smaller one the person did not pick.
  defp take(ctx, thread_id, message_ids) do
    ids = Enum.uniq(message_ids)

    found =
      Enum.flat_map(ids, fn id ->
        case Threads.get_message(Sanctum.Context.actor(ctx), id) do
          {:ok, %{thread_id: ^thread_id} = row} -> [row]
          _ -> []
        end
      end)

    cond do
      length(found) != length(ids) -> {:error, :not_found}
      Enum.any?(found, &(not sayable?(&1, ctx))) -> {:error, :not_the_author}
      true -> {:ok, Enum.sort_by(found, & &1.seq)}
    end
  end

  defp sayable?(%{author: author}, %Context{user_id: author}), do: true

  # An assistant's line is the caller's to share only when the source
  # athanor is their own athanor — the one place it was said to them alone.
  defp sayable?(%{author: @agent_author, kind: "text"}, %Context{} = ctx),
    do: Users.own_athanor?(ctx.instance, ctx.user_id, ctx.athanor_id)

  defp sayable?(_row, _ctx), do: false

  # The shared thread, under the caller's own seat; a thread they do not
  # sit in answers as a missing one, and an archived one says nothing is
  # said there any more.
  defp seated(%Context{instance: instance, user_id: user_id}, target_id) do
    case SharedThreads.get(instance, user_id, target_id) do
      {:ok, %{status: "active"} = thread} -> {:ok, thread}
      {:ok, _archived} -> {:error, {:shared_thread, :archived}}
      {:error, _} = refused -> refused
    end
  end

  # Line by line, each under the paste's identity and its place; one that
  # fails after others landed says what landed.
  defp copy(ctx, source_id, target_id, lines, client_id) do
    lines
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {{row, files}, place}, {:ok, acc} ->
      case say(ctx, source_id, target_id, row, files, "aloud:#{client_id}:#{place}") do
        {:ok, posted} -> {:cont, {:ok, [posted | acc]}}
        {:error, reason} -> {:halt, {:error, reason, Enum.reverse(acc)}}
      end
    end)
    |> case do
      {:ok, posted} -> {:ok, Enum.reverse(posted)}
      {:error, reason, []} -> {:error, reason}
      {:error, reason, posted} -> {:error, {:partly_posted, posted, reason}}
    end
  end

  # Posted under the caller's seat, files and all: the thread stores the
  # bytes under the message's own id before the message lands, and keeps
  # none of them when it does not or when the line's identity landed
  # already (`Sanctum.SharedThreads.post/7`).
  defp say(ctx, source_id, target_id, row, files, identity) do
    aloud =
      %{"aloud_from" => %{"thread_id" => source_id, "message_id" => row.id}}
      |> put_shared_agent(row)

    SharedThreads.post(ctx.instance, ctx.user_id, target_id, row.content || "", files, aloud,
      client_id: identity
    )
  end

  # The copy is the person's, attributed to them; the mark says the words
  # were their assistant's, so a thread can render "shared from Aqua".
  defp put_shared_agent(payload, %{author: @agent_author}),
    do: Map.put(payload, "shared_agent", true)

  defp put_shared_agent(payload, _row), do: payload

  # A message's blobs as files, read out of the source athanor so the
  # shared thread can store them in its own root.
  defp carry(source_ctx, source_id, row) do
    case Attachments.refs_of(row) do
      [] ->
        {:ok, []}

      refs ->
        loaded =
          Attachments.load(
            source_ctx,
            source_id,
            Enum.map(refs, &%{message_id: row.id, ref: &1})
          )

        if length(loaded) == length(refs) do
          {:ok, Enum.map(loaded, &to_file/1)}
        else
          # Some blob is gone. Appending the text without its attachment
          # would quietly say less than the person chose to say.
          {:error, :attachment_missing}
        end
    end
  end

  defp to_file(%{"filename" => name, "media_type" => type, "data" => data}) do
    %{filename: name, media_type: type, bytes: Base.decode64!(data)}
  end
end
