# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ThreadList do
  @moduledoc """
  One person's list of threads: as a view reads it (`threads/2`, Aqua's
  panel and the command palette), as a canvas reads it, the
  `threads.changes` stream (`Aqua.Providers.Thread.streams/0`), and the
  writers' announcements of its person's own threads on their
  `Cyfr.Bus.threads/2` topic (`Cyfr.Bus.ThreadListed`).

  The list is one query, which the view's list and the stream's refresh
  both read: the athanor's daily and workspace threads (`daily`,
  `workspace`; a crew member's child thread is the room's, never listed),
  each as `Cyfr.Providers.Threads` derives its item, an archived one
  among them, which a canvas shows behind its Archived filter, and the
  open shared threads the person sits in (`shared`, as
  `Sanctum.SharedThreads.listed/2` names them), one the person archived
  marked `archived` as their own archived thread is; a shared thread's
  `unread` counts the messages unread to the person. A title asked for
  is matched as `thread.search` folds text (`Arca.ThreadStorage.list/2`'s
  `:title`), over every thread of the athanor before the list's window,
  and a shared thread's name the same way; a tag asked for is matched
  whole by the store the same way (`:tag`), and the shared threads, which
  carry none, are not read for it.

  `changed/2` follows the writes that move a listed thread's row as the
  list shows it: its creation, a message accepted into it, a turn's start
  and its end, its being set down and taken up again,
  its read mark moved (`mark_read/3`); an archive
  is announced by the bridge (`Cyfr.TelemetryBridge`), whoever made it.
  `removed/2` follows a committed delete. Both are
  `Cyfr.Providers.Threads`'. A shared thread's change is announced by the
  bridge, since a shared thread is no athanor's.

  The threads a person moves between on screen are the daily thread and
  every workspace thread not archived (`workspace_threads/1`), read
  whole, in no pages: a page's edge would miss a thread whose activity
  moved it across between two reads. A thread the screen is asked to show
  by its id is looked up (`workspace_thread/2`), never searched for in a
  list, an archived one of the athanor's among them, which answers
  `archived`. Which canvas draws a thread has one rule (`canvas/2`), read by the
  shell, `card.read` and `workspace.open`'s answer: the layout's `daily`
  for the daily thread; for a workspace thread the canvas its own row
  names, else the layout's `workspace`; for a shared thread its page.
  The layout is the person's own,
  read under the caller's context.
  """

  alias Arca.ThreadStorage, as: Threads
  alias Cyfr.Bus.ThreadListed
  alias Cyfr.Providers.Threads, as: Listing
  alias Sanctum.Context
  alias Sanctum.Tenancy.Users

  @listed Listing.listed_kinds()

  @typedoc """
  A thread as a view lists it: its kind, its title, the one name every
  view shows (a daily thread's is its day in words, a shared thread's as
  `Sanctum.SharedThreads.listed/2` names it), a workspace thread's tags (none for the others) and its
  `state` (nil for the others), whether a turn is running in it now
  (`working`, `Arca.ThreadStorage.running/1`), its last
  activity, whether it waits on the person, how many of its posts they
  have not seen, whether it is archived and, for a pair, the other person
  (`with`, as `Sanctum.SharedThreads.listed/2` names them; nil for every
  other thread).
  """
  @type entry :: %{
          id: String.t(),
          kind: :daily | :workspace | :shared,
          title: String.t() | nil,
          tags: [String.t()],
          state: String.t() | nil,
          working: boolean(),
          last_activity: DateTime.t(),
          waits_on_you: boolean(),
          unread: non_neg_integer(),
          archived: boolean(),
          with: %{user_id: String.t(), name: String.t()} | nil
        }

  @typedoc """
  A workspace thread as the screen shows it: its id, its title, the
  canvas that draws it (`canvas/2`), a versionless tincture reference,
  and whether it is archived.
  """
  @type shown :: %{
          id: String.t(),
          title: String.t() | nil,
          canvas: Prima.Layout.ref(),
          archived: boolean()
        }

  # The most characters of a title asked for that a search reads; the
  # rest is dropped where the text enters.
  @title_max 100

  @doc """
  The caller's list of threads as a view reads it, the latest activity
  first. `title:` is text a thread's title holds, its first
  #{@title_max} characters, matched by the store over every thread of
  theirs, the oldest included, ASCII letters folded to lower case and
  every other character as itself (`Arca.ThreadStorage.list/2`'s
  `:title`); nil lists the windows the refresh reads. `tag:` is one tag
  a workspace thread carries, matched whole by the store over every
  thread of theirs before the window, archived ones among them, ASCII
  letters folded to lower case (`:tag`); nil asks for none. `kinds:` asks
  for those kinds alone, `archived:` true for the archived ones alone and
  false for those not archived, `counted:` true for those alone that hold
  something to count, a post unread, a turn running or work waiting on
  them, and
  `limit:` for the latest so many of the
  athanor's own threads asked for, the store choosing them after every
  other option, so a caller that asks for more reaches the oldest, and
  `:none` for every one. With no
  limit, the workspace threads not archived asked for without the daily
  ones are read whole, in no window, as the shared threads always are.
  These are the reads behind Aqua's panel, its strip's rows and its counts.
  """
  @spec threads(Context.t(), keyword()) :: {:ok, [entry()]} | {:error, term()}
  def threads(%Context{} = ctx, opts) when is_list(opts) do
    with {:ok, listed} <- read(ctx, opts) do
      {:ok, Enum.map(listed, &entry/1)}
    end
  end

  @doc """
  The refresh of `threads.changes`: the caller's athanor's daily and
  workspace threads, the latest of those not archived and the latest of
  those archived, as many of each as `Arca.ThreadStorage.list/2` reads by
  default (so an older one is found by its title, not here), and the
  open shared threads the caller sits in, those they archived marked so,
  the latest activity first,
  each as its live payload reads. The subject is the caller's own id,
  which the gate binds.
  """
  @spec listed(Context.t(), String.t()) :: {:ok, [ThreadListed.t()]} | {:error, term()}
  def listed(%Context{} = ctx, _subject) do
    with {:ok, listed} <- read(ctx, []) do
      {:ok, Enum.map(listed, fn {item, _state, _other} -> item end)}
    end
  end

  @doc """
  Every workspace thread of the caller's athanor not archived, the latest
  activity first, each with the canvas that draws it: one query scoped to
  its owner, with no limit, and one read of the person's layout.
  """
  @spec workspace_threads(Context.t()) :: {:ok, [shown()]} | {:error, term()}
  def workspace_threads(%Context{} = ctx) do
    with {:ok, layout} <- layout(ctx),
         threads when is_list(threads) <-
           Threads.list(Context.actor(ctx), kind: "workspace", archived: false, limit: :none) do
      {:ok, Enum.map(threads, &shown(&1, layout))}
    end
  end

  @doc """
  The workspace thread `thread_id` as `workspace_threads/1` lists it, read
  by its id under the caller's context, archived or not (`archived`).
  `{:error, :not_found}` for a thread of another kind, of another athanor
  or of another CYFR, or for no thread.
  """
  @spec workspace_thread(Context.t(), String.t()) ::
          {:ok, shown()} | {:error, :not_found | term()}
  def workspace_thread(%Context{} = ctx, thread_id) when is_binary(thread_id) do
    with {:ok, thread} <- workspace_row(ctx, thread_id),
         {:ok, layout} <- layout(ctx) do
      {:ok, shown(thread, layout)}
    end
  end

  @doc """
  The canvas that draws a thread, a versionless tincture reference: for
  `:daily` or a daily thread's id the layout's `daily`; for a workspace
  thread, archived or not, the canvas its row names, else the layout's
  `workspace`. `{:error, :not_found}` for a thread of another kind, of
  another athanor or of another CYFR, or for no thread. Whether the canvas
  is installed is not asked.

  A shared thread (`sth_…`) is drawn by its page, the version a member
  placed there, which every member reads through their seat whatever they
  installed: answered as `Sanctum.SharedThreads.page/3` answers it (its
  version, release digest, manifest and copy), which
  `Prism.Frames.page_card/1` makes a card of. A shared thread with no page
  answers `{:not_found, "Page", id}` and is drawn by no canvas; one the
  caller holds no seat in answers the thread's not-found.
  """
  @spec canvas(Context.t(), :daily | String.t()) ::
          {:ok, Prima.Layout.ref() | Sanctum.SharedThreads.page()}
          | {:error, :not_found | term()}
  def canvas(%Context{} = ctx, :daily) do
    with {:ok, layout} <- layout(ctx), do: {:ok, drawn(%{kind: "daily"}, layout)}
  end

  def canvas(%Context{user_id: user_id} = ctx, "sth_" <> _ = thread_id) when is_binary(user_id),
    do: Sanctum.SharedThreads.page(ctx.instance, user_id, thread_id)

  def canvas(%Context{} = ctx, thread_id) when is_binary(thread_id) do
    with {:ok, %{kind: kind} = thread} when kind in ["daily", "workspace"] <-
           Threads.get(Context.actor(ctx), thread_id),
         {:ok, layout} <- layout(ctx) do
      {:ok, drawn(thread, layout)}
    else
      {:ok, _other_kind} -> {:error, :not_found}
      {:error, _} = refused -> refused
    end
  end

  defp workspace_row(ctx, thread_id) do
    case Threads.get(Context.actor(ctx), thread_id) do
      {:ok, %{kind: "workspace"} = thread} -> {:ok, thread}
      {:ok, _other_kind} -> {:error, :not_found}
      {:error, _} = refused -> refused
    end
  end

  defp shown(thread, layout) do
    %{
      id: thread.id,
      title: thread.title,
      canvas: drawn(thread, layout),
      archived: Threads.archived?(thread)
    }
  end

  # The one rule of which canvas draws a thread.
  defp drawn(%{kind: "daily"}, %{daily: daily}), do: daily
  defp drawn(%{kind: "workspace", canvas: own}, %{workspace: default}), do: own || default

  # The person's layout document. Its posture's arrangement, which
  # `Compendium.layout/2` answers beside it, is not read here.
  defp layout(ctx) do
    with {:ok, %{document: document}} <- Compendium.layout(ctx, "desk"), do: {:ok, document}
  end

  # The one query: each thread as its live payload reads, with a
  # workspace thread's state, whether a turn runs in it and a pair's other
  # person beside it.
  defp read(%Context{athanor_id: athanor_id, user_id: user_id} = ctx, opts)
       when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) do
    actor = Context.actor(ctx)
    title = opts |> Keyword.get(:title) |> bounded()
    kinds = Keyword.get(opts, :kinds, ThreadListed.kinds() -- [:removed])
    own = kinds |> Enum.map(&Atom.to_string/1) |> Enum.filter(&(&1 in @listed))
    tag = Keyword.get(opts, :tag)
    windows = opts |> Keyword.get(:archived, [false, true]) |> List.wrap()
    limit = Keyword.take(opts, [:limit])
    limit = if limit == [], do: whole(own, windows), else: limit
    counted = Keyword.get(opts, :counted, false)
    query = [kind: own, title: title, tag: tag, counted: counted] ++ limit

    with {:ok, threads} <- windows(actor, windows, query),
         {:ok, person} <- Listing.person(actor),
         {:ok, shared} <- shared(ctx.instance, user_id, :shared in kinds, tag),
         {:ok, running} <- Threads.running(actor),
         {:ok, items} <- items(actor, Users.public_name(ctx.instance, person), threads) do
      items =
        for {item, state} <- items, do: {item, %{state: state, working: item.id in running}, nil}

      shared =
        for %{with: other} = listing <- shared,
            titled?(listing, title),
            listing.archived in windows,
            not counted or listing.unread > 0,
            do:
              {ThreadListed.new(actor, :shared, Map.delete(listing, :with)),
               %{state: nil, working: false}, other}

      {:ok, Enum.sort_by(items ++ shared, &elem(&1, 0).last_activity, {:desc, DateTime})}
    end
  end

  defp read(%Context{}, _opts), do: {:error, :no_athanor}

  defp windows(actor, windows, query) do
    Enum.reduce_while(windows, {:ok, []}, fn archived, {:ok, acc} ->
      case Threads.list(actor, [archived: archived] ++ query) do
        rows when is_list(rows) -> {:cont, {:ok, acc ++ rows}}
        {:error, _} = unread -> {:halt, unread}
      end
    end)
  end

  # The unarchived workspace threads are read whole; every other read is
  # the store's window.
  defp whole(["workspace"], [false]), do: [limit: :none]
  defp whole(_own, _windows), do: []

  # A shared thread carries no tags, so a search by one reads none.
  defp shared(instance, user_id, true, nil), do: Sanctum.SharedThreads.listed(instance, user_id)
  defp shared(_instance, _user_id, _asked, _tag), do: {:ok, []}

  defp bounded(nil), do: nil
  defp bounded(title) when is_binary(title), do: String.slice(title, 0, @title_max)

  # A shared thread by its name, folded as the store folds a title: ASCII
  # letters to lower case, every other character as itself.
  defp titled?(_listing, nil), do: true
  defp titled?(%{title: name}, asked), do: holds?(name, asked)

  defp holds?(text, asked),
    do: String.contains?(String.downcase(text, :ascii), String.downcase(asked, :ascii))

  defp entry({%ThreadListed{} = item, %{state: state, working: working}, other}) do
    %{
      id: item.id,
      kind: item.kind,
      title: item.title,
      tags: item.tags || [],
      state: state,
      working: working,
      last_activity: item.last_activity,
      waits_on_you: item.waits_on_you,
      unread: item.unread,
      archived: item.archived == true,
      with: other
    }
  end

  @doc """
  Move the person's read mark of `thread_id` to `seq`, forward only
  (`Arca.ThreadStorage.mark_read/3`), and announce the thread as it reads
  now, its count among it, so every view of the person's list sees it.
  """
  @spec mark_read(Context.t(), String.t(), non_neg_integer()) :: :ok | {:error, term()}
  def mark_read(%Context{} = ctx, thread_id, seq)
      when is_binary(thread_id) and is_integer(seq) and seq >= 0 do
    with {:ok, _mark} <- Threads.mark_read(Context.actor(ctx), thread_id, seq) do
      changed(ctx, thread_id)
    end
  end

  @doc "The listed thread `thread_id` as it reads now, announced to its person's list."
  @spec changed(Context.t() | Prima.Actor.t(), String.t()) :: :ok
  def changed(%Context{} = ctx, thread_id), do: changed(Context.actor(ctx), thread_id)
  def changed(%Prima.Actor{} = actor, thread_id), do: Listing.changed(actor, thread_id)

  @doc "The thread `thread_id`, which a committed delete removed, leaving its person's list."
  @spec removed(Context.t() | Prima.Actor.t(), String.t()) :: :ok
  def removed(%Context{} = ctx, thread_id), do: removed(Context.actor(ctx), thread_id)
  def removed(%Prima.Actor{} = actor, thread_id), do: Listing.removed(actor, thread_id)

  defp items(actor, name, threads) do
    Enum.reduce_while(threads, {:ok, []}, fn thread, {:ok, acc} ->
      case Listing.item(actor, name, thread) do
        {:ok, item} -> {:cont, {:ok, [{item, state(thread)} | acc]}}
        {:error, _} = unread -> {:halt, unread}
      end
    end)
  end

  defp state(%{kind: "workspace", workspace_state: state}), do: state
  defp state(_thread), do: nil
end
