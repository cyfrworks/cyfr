# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.SharedThreads do
  @moduledoc """
  The rules of shared threads: places people talk in, which no athanor
  holds (`Arca.SharedThreads`, `Arca.SharedThreadMembers`,
  `Arca.SharedMessages`). A thread has a title and its people, every one
  of them equal; a pair is a thread of two with no title, made once for
  them.

  ## Names

  A thread's one name is made here and every list, title and search
  reads it: a pair's is its other person's (`Sanctum.Tenancy.Users.public_name/2`),
  and a thread with people's is its title, and where its reader sits in
  another open thread of that title (`listed/2`'s one read), its
  title, its other people, the latest seated first, and the day it was
  made, "Studio, with Mira and Pell, made 11 December". `listed/2` and
  `listings/3` give it as a listing's `title`, `get/3` as `name`. A
  share's card and the sharing sheet name a thread with its people and
  day always (`described/3`).

  ## Who may do what

  A person makes a thread with a title and is its first member. A pair is
  found or made for any two people admitted to this CYFR (`pair/3`,
  `people_here/2` names them), so a user id no person here holds, or a
  person denied here, reaches no one; its two people are written at its
  birth and it never gains or
  loses one before it ends. Any member renames a thread, adds someone by
  user id, person identifier or handle, removes a member, withdraws an
  invitation, or leaves it; the last leave closes the thread. A pair has
  no leave: only a denial of one of its two ends it. Any person in a
  thread or a pair archives it for themselves alone (`archive/3`): it
  leaves their own list, goes on for everyone else, tells no one, and
  stays archived until they bring it back (`unarchive/3`). Nothing a
  person does closes a thread for the others. Adding an identifier no
  person here holds leaves an invitation that becomes their seat at
  their sign-in here (`activate_invited/2`) and, when the door would not
  admit that identifier, a request for the platform administrator; a
  stranger's identifier and a known one answer alike. The platform
  administrator holds no seat by their capability and reads a thread
  only where they sit.

  The caps `max_shared_threads_per_person`,
  `max_people_per_thread` and `max_pairs_per_person` (each absent for no
  limit), the acting person's own seat for every change of a thread, and
  a pair's two people still admitted are decided by the store, in
  the transaction that writes, under the thread's lock or the two
  people's, so no read here can be raced past them: the seat this module
  reads first only picks the sentence a caller with none hears.

  ## What is said

  A member posts and reads; nothing runs in a thread, so nothing claims
  one. A message's words are at most `max_line_bytes/0`. Its files are
  stored under `shared/{thread}/{message}/{n}-{name}` in the server's
  `:global` class before its row lands, and removed again if it does
  not; every read and write of one goes through here, through the
  caller's seat, and that seat is the whole policy for a shared blob. A
  file is bounded by `max_file_bytes` alone, and a message carries any
  number of them.

  Every read by a caller reads through their seat in the same statement
  as what it reads (`Arca.SharedThreads.get/3`,
  `Arca.SharedMessages.list/4`), so a removal that commits between the
  seat's read and the read shows the removed person nothing posted after
  it: a list answers empty and one message not found.

  Each seat keeps its person's read mark: the newest message of the
  thread they have had open (`mark_read/3`), which only rises. What
  someone else wrote past it is unread to them (`listed/2`); their own
  messages never are.

  ## The page and the seat's switch

  A thread's page is one canvas version of a member's, copied whole into
  the thread (`set_page/4`), the thread's own whatever its placer later
  installs, removes or leaves; every member reads it through their seat
  (`page/3`), whatever they installed. A page is replaced, never removed.
  A new thread starts with its maker's default canvas: the call that made
  it, once its row and seats committed, copies that canvas as its first
  page while the thread names none (`create/3`, and `pair/3` when it
  makes the pair); a default that is not installed, is no canvas, or
  whose copy fails leaves the thread made with no page.
  Every end of a frame's right to the thread (a seat's end, a close, a
  page replaced, a denial) revokes those frames in its own transaction,
  and each is told to its owner once it committed. Each person's switch
  (`tell_aqua/4`) is their seat's, set by them alone.

  ## Answers

  To anyone not seated in it a thread answers as a missing one does,
  `{:not_found, "Thread", id}`, archived or not. Every other refusal is a
  reason `Prima.Refusal` reads as a sentence: `{:shared_thread, reason}`
  for the rules above, `{:invalid_argument, sentence}`, a cap's
  `{:limit_reached, key, cap}` or `{:cap_unverifiable, key}`, the
  registry's refusals of a handle, `:not_owner` and
  `{:unavailable, "Storage"}`.

  Every change is told to each person it names, its people and anyone it
  took from the thread, and a person's own archive, its bringing back and
  a read mark that moved to that person alone
  (`Sanctum.Telemetry.shared_thread/4`).
  """

  require Logger

  alias Sanctum.Door
  alias Sanctum.Tenancy.{Athanors, Users}

  @max_file_bytes 20_000_000
  @max_line_bytes 32 * 1024
  @name_max 120
  # The most lines a search of a thread answers (`search/4`).
  @search_lines 20
  # The most people a name with people names, and the bytes of each: with
  # a title's 200 bytes the name stays under 900, within a confirmation
  # preview's bound (`described/3`).
  @named_people 8
  @name_bytes 80

  @typedoc "A thread as a person seated in it reads it."
  @type thread :: %{
          required(:id) => String.t(),
          required(:kind) => String.t(),
          required(:title) => String.t() | nil,
          required(:status) => String.t(),
          optional(atom()) => term()
        }

  @typedoc """
  A thread as a person's list of threads names it, by its one name
  (`title`), its people by what they are called, never an address or an
  id. `listed/2`'s carries
  `with` too, a pair's other person as `list/2` names them (nil for every
  other thread); `listings/3`'s, which a reader CYFR does not run is
  handed, carries none.
  """
  @type listing :: %{
          optional(:with) => %{user_id: String.t(), name: String.t()} | nil,
          id: String.t(),
          title: String.t() | nil,
          tags: [],
          people: [String.t()],
          last_activity: DateTime.t(),
          waits_on_you: false,
          unread: non_neg_integer(),
          archived: boolean()
        }

  @typedoc "Who a person adds, removes or withdraws."
  @type target :: [user_id: String.t()] | [identifier: String.t()] | [handle: String.t()]

  @typedoc "A file a message carries, as a poster gives it."
  @type file :: %{filename: String.t(), media_type: String.t() | nil, bytes: binary()}

  @doc "Per-message bounds: files and bytes per file."
  @spec limits() :: %{max_file_bytes: pos_integer()}
  def limits, do: %{max_file_bytes: @max_file_bytes}

  @doc """
  One line's words, in bytes, at most: the one bound every sender's line
  passes, in a shared thread and in a person's own (`Aqua.Runner.Admission`).
  """
  @spec max_line_bytes() :: pos_integer()
  def max_line_bytes, do: @max_line_bytes

  # ---- reading ---------------------------------------------------------------

  @doc """
  The threads `user_id` sits in, active and closed, the latest message
  first, each with whether they archived it (`archived_by_you`) and its
  one name (`name`, the moduledoc's Names; `title` is what a rename
  writes); a pair names the other person (`with`).
  """
  @spec list(Prima.Instance.t(), String.t()) :: {:ok, [thread()]} | {:error, term()}
  def list(instance, user_id) when is_binary(user_id) do
    case Arca.SharedThreads.list_for(server(instance), user_id) do
      {:ok, rows} ->
        names = names(instance, rows)

        {:ok,
         for thread <- rows do
           name = name(names, thread, thread.people, user_id, thread.title in alike_titles(rows))
           names |> view(thread, user_id) |> Map.put(:name, name)
         end}

      {:error, reason} ->
        unavailable(reason)
    end
  end

  @doc "The thread `thread_id`, for a person seated in it, with its one name (`name`)."
  @spec get(Prima.Instance.t(), String.t(), String.t()) :: {:ok, thread()} | {:error, term()}
  def get(instance, user_id, thread_id) when is_binary(user_id) and is_binary(thread_id) do
    with {:ok, thread} <- seated(instance, user_id, thread_id),
         {:ok, name} <- read_name(instance, thread, user_id),
         do: {:ok, instance |> view(thread, user_id) |> Map.put(:name, name)}
  end

  @doc """
  A thread's one name `name` (as `get/3` answers it) parted at what tells
  it from another thread of its title `title`: `{head, tells}`, `head <>
  tells` the name whole, `tells` its people and day (`""` when the title
  alone names it, and for a pair, whose title is nil). A header too narrow
  for the whole name cuts the head and keeps `tells` read.
  """
  @spec name_parts(String.t() | nil, String.t()) :: {String.t(), String.t()}
  def name_parts(title, name) when is_binary(title) and is_binary(name) do
    case String.split_at(name, String.length(title) + 1) do
      {head, tells} when head == title <> "," and tells != "" -> {head, tells}
      _whole -> {name, ""}
    end
  end

  def name_parts(_title, name) when is_binary(name), do: {name, ""}

  @doc """
  The name a share's card and the sharing sheet give `thread` (as `get/3`
  or `list/2` answer it) for `user_id`, who sits in it: a pair's other
  person, and a thread with people by its title, its other people and its
  day always, since the card is what its owner agrees to and a seat taken
  while it is open changes what it reads. At most #{@named_people} people
  are named, each cut to #{@name_bytes} bytes, and the rest counted ("and
  14 more"), so no one is dropped unsaid, within the preview's bound.
  """
  @spec described(Prima.Instance.t(), String.t(), thread()) ::
          {:ok, String.t()} | {:error, term()}
  def described(_instance, _user_id, %{kind: "pair", with: %{name: name}}),
    do: {:ok, fitted(name, Prima.Confirmation.Preview.max_text())}

  def described(instance, user_id, %{id: id, title: title, created_at: made}) do
    with {:ok, people} <- people(instance, user_id, id),
         do: {:ok, distinguished(instance, title, made, people, user_id)}
  end

  @doc """
  The thread's people and invitations, oldest first, for a person seated
  in it: `%{user_id, name, handle, status: "active", since}` for a person
  and `%{identifier, status: "invited", since}` for an invitation, with
  the `name` it was made by where the door keeps it. The
  reader's own entry carries their switch too (`tell_aqua`,
  `tell_aqua/4`), which no one else reads.
  """
  @spec people(Prima.Instance.t(), String.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def people(instance, user_id, thread_id) when is_binary(user_id) and is_binary(thread_id) do
    with {:ok, _thread} <- seated(instance, user_id, thread_id) do
      case Arca.SharedThreadMembers.people(server(instance), thread_id, user_id) do
        {:ok, rows} -> {:ok, Enum.map(rows, &own_switch(person(instance, &1), &1, user_id))}
        {:error, reason} -> unavailable(reason)
      end
    end
  end

  @doc """
  The open threads `user_id` sits in as their list of threads names
  them, the latest first: each one's id, its title (a pair has none),
  what its people are called (`Sanctum.Tenancy.Users.public_name/2`,
  never an address or an id), oldest seat first, when it last moved,
  that it waits on no one, since nothing in a shared thread asks one
  person to decide, how many of its messages are unread to the person
  (`unread`), whether the person archived it (`archived`: their list
  shows it behind its Archived filter and nowhere else), and, for a
  pair, the other person as `list/2` names them (`with`, nil for every
  other thread), which a reader CYFR does not run is never handed
  (`listings/3` carries none). The threads, their people and the counts
  are one read of the store, so a seat removed or added meanwhile shows
  in all of it or none.
  """
  @spec listed(Prima.Instance.t(), String.t()) :: {:ok, [listing()]} | {:error, term()}
  def listed(instance, user_id) when is_binary(user_id) do
    case Arca.SharedThreads.list_for(server(instance), user_id) do
      {:ok, rows} ->
        names = names(instance, rows)

        {:ok,
         for(%{archived_at: nil} = thread <- rows, do: listed_one(names, rows, thread, user_id))}

      {:error, reason} ->
        unavailable(reason)
    end
  end

  @doc """
  What each of `user_ids` now lists of `thread_id`, and the athanor whose
  person they are, where that list lives: `{user_id, athanor_id,
  listing}`, the thread as their own `listed/2` lists it, `archived` and
  its one name among it, for a person seated in the thread while it is
  open, and `{user_id, athanor_id, :removed}` for anyone else, so a person
  who left or was removed, and everyone once it is closed or gone, drops
  it. A person with no active athanor of their own keeps no list and is
  left out, and so is one whose list the store does not answer.
  """
  @spec listings(Prima.Instance.t(), String.t(), [String.t()]) ::
          [{String.t(), String.t(), listing() | :removed}]
  def listings(instance, thread_id, user_ids) when is_binary(thread_id) and is_list(user_ids) do
    readers =
      for user_id <- Enum.uniq(user_ids),
          {:ok, %{id: athanor_id, status: "active"}} <- [Athanors.get_by_owner(instance, user_id)],
          {:ok, rows} <- [Arca.SharedThreads.list_for(server(instance), user_id)],
          do: {user_id, athanor_id, rows}

    # The chat's people named once for the publication, not once for each
    # reader and each of their chats: only this thread's listing is made.
    names =
      names(
        instance,
        for({_, _, rows} <- readers, %{id: ^thread_id} = thread <- rows, do: thread)
        |> Enum.take(1)
      )

    for {user_id, athanor_id, rows} <- readers do
      case Enum.find(rows, &match?(%{id: ^thread_id, archived_at: nil}, &1)) do
        nil ->
          {user_id, athanor_id, :removed}

        thread ->
          {user_id, athanor_id, Map.delete(listed_one(names, rows, thread, user_id), :with)}
      end
    end
  end

  @doc """
  The thread's messages, oldest first, for a person seated in it: those
  after `after_seq:` (default 0), at most `limit:` (default and ceiling
  `Arca.SharedMessages.max_page/0`).
  """
  @spec messages(Prima.Instance.t(), String.t(), String.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def messages(%Prima.Instance{} = instance, user_id, thread_id, opts \\ [])
      when is_binary(user_id) and is_binary(thread_id) do
    with {:ok, _thread} <- seated(instance, user_id, thread_id) do
      case Arca.SharedMessages.list(server(instance), thread_id, user_id, opts) do
        {:ok, rows} -> {:ok, Enum.map(rows, &message/1)}
        {:error, reason} -> unavailable(reason)
      end
    end
  end

  @doc """
  What a person's own Aqua reads of a thread their list of threads names
  (`listed/2`'s, by the same rule: an open thread they hold an active
  seat in and have not archived): their read mark (`read_seq`), how many of the thread's
  messages someone else wrote past it (`unread`), and its newest `count`
  messages, oldest first (`Aqua.RoomExcerpt`); the person's closed panel
  reads the newest lines it floats here too (`PrismWeb.AquaPanelLive`).
  All of it, whether the thread is closed and whether they archived it
  included, comes from one read of the store
  (`Arca.SharedMessages.read_tail/4`), so it agrees however the thread
  moves meanwhile: an archive just before is never read past. Any other
  thread answers as a missing one.
  """
  @spec tail(Prima.Instance.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, %{read_seq: non_neg_integer(), unread: non_neg_integer(), messages: [map()]}}
          | {:error, term()}
  def tail(instance, user_id, thread_id, count)
      when is_binary(user_id) and is_binary(thread_id) and is_integer(count) and count > 0 do
    case Arca.SharedMessages.read_tail(server(instance), thread_id, user_id, count) do
      {:ok, %{archived_at: nil, seat_archived_at: nil} = tail} ->
        {:ok,
         %{
           read_seq: tail.read_seq,
           unread: tail.unread,
           messages: Enum.map(tail.messages, &message/1)
         }}

      {:ok, %{}} ->
        missing(thread_id)

      {:error, :not_found} ->
        missing(thread_id)

      {:error, reason} ->
        unavailable(reason)
    end
  end

  @doc """
  The lines of a thread `user_id`'s list of threads names (by `tail/4`'s
  rule: open, their seat active and not archived) whose text holds `q`,
  newest first, at most #{@search_lines}, as `messages/4` shapes them
  (`Arca.SharedMessages.search/5`, which reads the seat with each page of
  lines). Any other thread answers as a missing one.
  """
  @spec search(Prima.Instance.t(), String.t(), String.t(), String.t()) ::
          {:ok, [map()]} | {:error, term()}
  def search(%Prima.Instance{} = instance, user_id, thread_id, q)
      when is_binary(user_id) and is_binary(thread_id) and is_binary(q) and q != "" do
    case Arca.SharedMessages.search(server(instance), thread_id, user_id, q, @search_lines) do
      {:ok, rows} -> {:ok, Enum.map(rows, &message/1)}
      {:error, :not_found} -> missing(thread_id)
      {:error, reason} -> unavailable(reason)
    end
  end

  @doc """
  The people the door admits to this CYFR but `user_id` (its own rule,
  `Arca.Doors.admitted_people/0`), each `%{user_id, name}` by the name
  every list gives a person (`Sanctum.Tenancy.Users.public_name/2`),
  ordered by name, and how many more the door admits beyond them
  (`more`, past `Arca.Users.max_page/0`): whom a person may start a pair
  with (`pair/3`). A name, never an address or a handle; the id stays in
  the process that asked, which resolves a press on a name to it (the
  `shared_thread.people_here` operation answers names alone). With
  `name`, text the person typed, only the people whose name holds it,
  letters in either case, bounded and counted alike
  (`Arca.Users.admitted/3`): how a person beyond the page is reached. A
  read the store cannot answer is refused, never a shorter list.
  """
  @spec people_here(Prima.Instance.t(), String.t(), String.t() | nil) ::
          {:ok, %{people: [%{user_id: String.t(), name: String.t()}], more: non_neg_integer()}}
          | {:error, term()}
  def people_here(instance, user_id, name \\ nil)
      when is_binary(user_id) and user_id != "" do
    case Arca.Users.admitted(server(instance), user_id, name) do
      {:ok, %{people: rows, more: more}} ->
        {:ok,
         %{
           people:
             rows
             |> Enum.map(&%{user_id: &1.id, name: Users.public_name(instance, &1)})
             |> Enum.sort_by(&{String.downcase(&1.name), &1.user_id}),
           more: more
         }}

      {:error, reason} ->
        unavailable(reason)
    end
  end

  @doc """
  The people `user_id` sits with in an active thread, as `%{user_id,
  name, email}`, each once and never `user_id` themself, named
  (`Sanctum.Tenancy.Users.public_name/2`) and ordered by that name: whom
  a person may pair with or offer a copy of a file to. An invitation is
  no seat and an archived thread is no place to share. A read the store
  cannot answer is `{:error, :database_error}`, never a shorter list.
  """
  @spec people_in_threads_with(Prima.Instance.t(), String.t()) ::
          {:ok, [%{user_id: String.t(), name: String.t(), email: String.t() | nil}]}
          | {:error, :database_error}
  def people_in_threads_with(instance, user_id) when is_binary(user_id) and user_id != "" do
    case Arca.SharedThreadMembers.people_with(server(instance), user_id) do
      {:ok, people} ->
        {:ok,
         people
         |> Enum.map(
           &%{user_id: &1.user_id, name: Users.public_name(instance, &1.user_id), email: &1.email}
         )
         |> Enum.sort_by(&{String.downcase(&1.name), &1.user_id})}

      {:error, reason} ->
        Logger.error("[Sanctum.SharedThreads] the store did not answer: #{inspect(reason)}")
        {:error, :database_error}
    end
  end

  @doc """
  The bytes of the file `stored_name` that message `message_id` of the
  thread carries, with its name and type, for a person seated in the
  thread: what a download serves.
  """
  @spec attachment(Prima.Instance.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, %{filename: String.t(), media_type: String.t(), bytes: binary()}}
          | {:error, term()}
  def attachment(instance, user_id, thread_id, message_id, stored_name)
      when is_binary(user_id) and is_binary(thread_id) and is_binary(message_id) and
             is_binary(stored_name) do
    missing = {:error, {:not_found, "Attachment", stored_name}}

    with {:ok, _thread} <- seated(instance, user_id, thread_id),
         {:ok, message} <- message(instance, thread_id, user_id, message_id, missing),
         %{} = ref <- carried(message, stored_name) || missing,
         {:ok, bytes} <- read_blob(instance, thread_id, message_id, stored_name, missing) do
      {:ok, %{filename: ref["filename"], media_type: ref["media_type"], bytes: bytes}}
    end
  end

  # ---- making and changing ----------------------------------------------------

  @doc "Make a thread titled `title`, with `user_id` its first member."
  @spec create(Prima.Instance.t(), String.t(), String.t()) :: {:ok, thread()} | {:error, term()}
  def create(instance, user_id, title) when is_binary(user_id) do
    with {:ok, title} <- title(title) do
      case Arca.SharedThreads.create(server(instance), %{title: title, created_by: user_id}) do
        {:ok, thread} ->
          announce(instance, :changed, thread.id)
          :ok = starter_page(instance, user_id, thread.id)
          {:ok, view(instance, thread, user_id)}

        {:error, reason} ->
          refused(reason, nil)
      end
    end
  end

  def create(_instance, _user_id, _title),
    do: {:error, {:invalid_argument, "A thread needs a title"}}

  @doc """
  The active pair of `user_id` and `other`, made when there is none, for
  two people the door admits to this CYFR, whether or not they sit
  together anywhere; the store asks the door's own rule of both in the
  transaction that makes or finds it. An id no person here holds, or a person denied
  here, is refused alike (`{:shared_thread, :not_admitted}`).
  """
  @spec pair(Prima.Instance.t(), String.t(), String.t()) :: {:ok, thread()} | {:error, term()}
  def pair(_instance, user_id, user_id) when is_binary(user_id),
    do: {:error, {:shared_thread, :self}}

  def pair(instance, user_id, other) when is_binary(user_id) and is_binary(other) do
    case Arca.SharedThreads.pair(server(instance), user_id, other) do
      {:ok, {made_or_found, thread}} ->
        announce(instance, :changed, thread.id)
        if made_or_found == :made, do: :ok = starter_page(instance, user_id, thread.id)
        {:ok, view(instance, thread, user_id)}

      {:error, reason} ->
        refused(reason, nil)
    end
  end

  @doc "Give the thread a new title; a pair has none."
  @spec rename(Prima.Instance.t(), String.t(), String.t(), String.t()) ::
          {:ok, thread()} | {:error, term()}
  def rename(instance, user_id, thread_id, title)
      when is_binary(user_id) and is_binary(thread_id) do
    with {:ok, _thread} <- seated(instance, user_id, thread_id),
         {:ok, title} <- title(title) do
      changed(
        instance,
        Arca.SharedThreads.rename(server(instance), thread_id, user_id, title),
        user_id,
        thread_id
      )
    end
  end

  @doc """
  Archive the thread, or the pair, for `user_id` alone
  (`Arca.SharedThreads.archive/3`): it leaves their own list and their
  floating lines, goes on for everyone else, and stays archived until
  they bring it back. Only their own list is told.
  """
  @spec archive(Prima.Instance.t(), String.t(), String.t()) :: {:ok, thread()} | {:error, term()}
  def archive(instance, user_id, thread_id) when is_binary(user_id) and is_binary(thread_id) do
    own(
      instance,
      Arca.SharedThreads.archive(server(instance), thread_id, user_id),
      user_id,
      thread_id
    )
  end

  @doc "Bring back a thread `user_id` archived, into their own list alone."
  @spec unarchive(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, thread()} | {:error, term()}
  def unarchive(instance, user_id, thread_id) when is_binary(user_id) and is_binary(thread_id) do
    own(
      instance,
      Arca.SharedThreads.unarchive(server(instance), thread_id, user_id),
      user_id,
      thread_id
    )
  end

  # A person's own archive, or its undoing, told to that person alone.
  defp own(instance, {:ok, thread}, user_id, thread_id) do
    Sanctum.Telemetry.shared_thread(instance, :changed, thread_id, [user_id])
    {:ok, view(instance, thread, user_id)}
  end

  defp own(_instance, {:error, reason}, _user_id, thread_id), do: refused(reason, thread_id)

  @doc """
  What `user_id` leaving the thread would take, read before they are
  asked (`Arca.SharedThreadMembers.leaving/3`): whether they are its last
  seat, so leaving closes it for everyone (`last`), and how many open
  windows of theirs bound to it the leave ends (`windows`). Nothing is
  erased: their messages stay. A pair has no leave (`:pair`).
  """
  @spec leave_effect(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, %{last: boolean(), windows: non_neg_integer()}} | {:error, term()}
  def leave_effect(instance, user_id, thread_id)
      when is_binary(user_id) and is_binary(thread_id) do
    case Arca.SharedThreadMembers.leaving(server(instance), thread_id, user_id) do
      {:ok, effect} -> {:ok, effect}
      {:error, :not_found} -> missing(thread_id)
      {:error, reason} -> refused(reason, thread_id)
    end
  end

  @doc """
  `user_id` leaves the thread: their seat and their open windows bound to
  it, nothing else. The last leave closes the thread for everyone. `last`
  is what they were shown of that (`leave_effect/3`): a leave where it
  moved since is refused, nothing written. A pair has no leave (`:pair`):
  one of its two archives it. Answers whether the thread ended and how
  many open windows of theirs it ended (`visits_revoked`).
  """
  @spec leave(Prima.Instance.t(), String.t(), String.t(), boolean()) ::
          {:ok, %{ended: boolean(), visits_revoked: non_neg_integer()}} | {:error, term()}
  def leave(instance, user_id, thread_id, last)
      when is_binary(user_id) and is_binary(thread_id) and is_boolean(last) do
    case Arca.SharedThreadMembers.leave(server(instance), thread_id, user_id, last) do
      {:ok, %{ended: ended, revoked: revoked}} ->
        frames_revoked(instance, revoked)
        announce(instance, :changed, thread_id, [user_id])
        {:ok, %{ended: ended, visits_revoked: Enum.count(revoked, &(elem(&1, 0) == user_id))}}

      {:error, :not_found} ->
        missing(thread_id)

      {:error, :moved} ->
        {:error,
         {:conflict,
          if(last,
            do: "Someone else is in this thread now, so leaving no longer closes it. Ask again.",
            else: "You are the last person in this thread now, so leaving closes it. Ask again."
          )}}

      {:error, reason} ->
        refused(reason, thread_id)
    end
  end

  @doc """
  Add someone to the thread: a person here (`user_id:`) is seated; an
  `identifier:` (`per_…`) seats the person here who holds it, else leaves
  an invitation, with the door's request when the door would not admit
  it; a `handle:` is asked of the registry first and its identifier added,
  the request carrying the handle.
  Answers `:added` either way, so an identifier tells the caller nothing
  of who is here. A person seated already, or an identifier invited
  already, is answered `:added` too.
  """
  @spec add(Prima.Instance.t(), String.t(), String.t(), target()) ::
          {:ok, :added} | {:error, term()}
  def add(instance, user_id, thread_id, target)
      when is_binary(user_id) and is_binary(thread_id) do
    with {:ok, thread} <- seated(instance, user_id, thread_id),
         :ok <- not_pair(thread) do
      added(instance, user_id, thread, target)
    end
  end

  defp added(instance, by, thread, user_id: user_id) when is_binary(user_id) do
    with {:ok, %{status: "active", id: person_id}} <- find_person(instance, user_id) do
      case Arca.SharedThreadMembers.seat(server(instance), thread.id, person_id, by) do
        {:ok, _seat} ->
          announce(instance, :changed, thread.id)
          {:ok, :added}

        {:error, :conflict} ->
          {:ok, :added}

        {:error, :denied} ->
          {:error, {:not_found, "Person", user_id}}

        {:error, reason} ->
          refused(reason, thread.id)
      end
    else
      {:ok, %{}} -> {:error, {:not_found, "Person", user_id}}
      {:error, :not_found} -> {:error, {:not_found, "Person", user_id}}
      {:error, reason} -> unavailable(reason)
    end
  end

  defp added(instance, by, thread, identifier: identifier) when is_binary(identifier) do
    if Prima.Identity.Encoding.identifier?(identifier) do
      identified(instance, by, thread, identifier, nil)
    else
      {:error, {:invalid_argument, "That is not a person identifier (per_ and 64 hex digits)"}}
    end
  end

  # The registry is asked only once the thread would take a seat, and
  # nothing is written until it has answered.
  defp added(instance, by, thread, handle: handle) when is_binary(handle) do
    with {:ok, identifier} <- Sanctum.Handle.identifier(instance, handle),
         do: identified(instance, by, thread, identifier, handle)
  end

  defp added(_instance, _by, _thread, _target),
    do: {:error, {:invalid_argument, "Name one of user_id, identifier or handle"}}

  defp identified(instance, by, thread, identifier, handle) do
    case Users.get_by_identifier(instance, identifier) do
      {:ok, %{status: "active", id: user_id}} -> added(instance, by, thread, user_id: user_id)
      {:ok, %{}} -> invited(instance, by, thread, identifier, handle)
      {:error, :not_found} -> invited(instance, by, thread, identifier, handle)
      {:error, reason} -> unavailable(reason)
    end
  end

  # The invitation an identifier holds, and the administrator's request
  # when the door would not admit it, by the handle it was made from: only
  # a request actually written puts someone at the door.
  defp invited(instance, by, thread, identifier, handle) do
    case Arca.SharedThreadMembers.invite(server(instance), thread.id, identifier, by) do
      {:ok, _invitation} -> at_the_door(instance, by, thread, identifier, handle)
      {:error, :conflict} -> at_the_door(instance, by, thread, identifier, handle)
      {:error, reason} -> refused(reason, thread.id)
    end
  end

  defp at_the_door(instance, by, thread, identifier, handle) do
    unless Door.identifier_admitted?(instance, identifier) do
      case Door.Store.request(instance, "identifier", identifier, by, label: handle) do
        {:ok, :created, _} -> Sanctum.Notify.allowlist_request(instance, identifier)
        _ -> :ok
      end
    end

    announce(instance, :changed, thread.id)
    {:ok, :added}
  end

  @doc """
  Remove the member `user_id:` from the thread, as `by`, who sits in it:
  their seat and their frames bound to it. A person leaves a thread by
  their own leave (`leave/4`), never by removing themselves; an
  invitation goes by its withdrawal (`withdraw/4`). A pair loses no one.
  """
  @spec remove(Prima.Instance.t(), String.t(), String.t(), user_id: String.t()) ::
          :ok | {:error, term()}
  def remove(instance, by, thread_id, user_id: member)
      when is_binary(by) and is_binary(thread_id) and is_binary(member) do
    with {:ok, thread} <- seated(instance, by, thread_id),
         :ok <- not_pair(thread),
         :ok <- someone_else(by, member) do
      case Arca.SharedThreadMembers.remove(server(instance), thread.id, member, by) do
        {:ok, %{revoked: revoked}} ->
          frames_revoked(instance, revoked)
          announce(instance, :changed, thread.id, [member])
          :ok

        {:error, :not_found} ->
          {:error, {:not_found, "Member", member}}

        {:error, reason} ->
          refused(reason, thread.id)
      end
    end
  end

  defp someone_else(by, by),
    do:
      {:error,
       {:invalid_argument, "You leave a thread by leaving it; remove takes out someone else."}}

  defp someone_else(_by, _member), do: :ok

  @doc """
  Withdraw the invitation `identifier` holds in the thread, and the
  door's request it raised once no other invitation needs it
  (`Sanctum.Door.Store.take_back/3`): `{:not_found, "Invitation",
  identifier}` once a sign-in made it a seat, even between the read and
  the delete. The withdrawal stands whether or not the request could be
  taken back; the administrator can still reject one that stayed.
  """
  @spec withdraw(Prima.Instance.t(), String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def withdraw(instance, user_id, thread_id, identifier)
      when is_binary(user_id) and is_binary(thread_id) and is_binary(identifier) do
    with {:ok, thread} <- seated(instance, user_id, thread_id),
         do: withdrawn(instance, user_id, thread, identifier)
  end

  @doc """
  Withdraw every invitation a person identifier holds, in every thread —
  what the door's deny of that identifier owes the threads holding a seat
  for it, since a seat must not outlive the eject — and answer how many
  threads held one. Each thread's people are told.
  """
  @spec withdraw_identifier(Prima.Instance.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def withdraw_identifier(instance, identifier) when is_binary(identifier) and identifier != "" do
    with {:ok, thread_ids} <-
           Arca.SharedThreadMembers.withdraw_identifier(server(instance), identifier) do
      Enum.each(thread_ids, &announce(instance, :changed, &1))
      {:ok, length(thread_ids)}
    end
  end

  defp withdrawn(instance, by, thread, identifier) do
    case Arca.SharedThreadMembers.withdraw(server(instance), thread.id, identifier, by) do
      {:ok, %{added_by: asker}} ->
        take_back(instance, identifier, asker)
        announce(instance, :changed, thread.id)
        :ok

      {:error, :not_found} ->
        {:error, {:not_found, "Invitation", identifier}}

      {:error, reason} ->
        refused(reason, thread.id)
    end
  end

  defp take_back(instance, identifier, asker) do
    case Door.Store.take_back(instance, identifier, asker) do
      {:ok, true} ->
        Sanctum.Notify.allowlist_changed(instance)

      {:ok, false} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Sanctum.SharedThreads] a withdrawn invitation's request stays at the door: " <>
            inspect(reason)
        )
    end
  end

  # ---- what is said -------------------------------------------------------------

  @doc """
  Post `content` with `files` in the thread as `user_id`, a member: the
  files are stored first, under the message's own id, and the message
  lands after them; a message that does not land leaves none of its files.
  `aloud`, given by `Aqua.Aloud` alone, is the provenance of a line said
  aloud from the person's own thread (`"aloud_from"`, and `"shared_agent"`
  when the words were their assistant's), kept in the message's payload.
  What `postable/2` refuses is refused before any file is stored. A
  `client_id:` is the poster's own identity for the line: a line of theirs
  under it that landed already is answered as it landed, marked
  `replayed: true`, and the files stored for the repeat are not kept;
  one that landed with other words or
  from another line is `:identity_used`, and nothing is posted.
  """
  @spec post(
          Prima.Instance.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          [file()],
          map(),
          keyword()
        ) ::
          {:ok, map()} | {:error, term()}
  def post(
        %Prima.Instance{} = instance,
        user_id,
        thread_id,
        content,
        files \\ [],
        aloud \\ %{},
        opts \\ []
      )
      when is_binary(user_id) and is_binary(thread_id) and is_list(files) and is_map(aloud) and
             is_list(opts) do
    message_id = Prima.UUID7.generate_id("shm")

    with :ok <- postable(content, files),
         {:ok, _thread} <- seated(instance, user_id, thread_id),
         {:ok, refs} <- store(instance, thread_id, message_id, files) do
      payload =
        aloud
        |> Map.take(["aloud_from", "shared_agent"])
        |> then(&if(refs == [], do: &1, else: Map.put(&1, "attachments", refs)))
        |> then(&if(&1 == %{}, do: nil, else: &1))

      case Arca.SharedMessages.append(server(instance), thread_id, %{
             id: message_id,
             author: user_id,
             content: content || "",
             payload: payload,
             client_id: opts[:client_id]
           }) do
        {:ok, %{id: ^message_id} = row} ->
          posted(instance, thread_id)
          {:ok, message(row)}

        {:ok, landed} ->
          discard(instance, thread_id, message_id, refs)
          {:ok, Map.put(message(landed), :replayed, true)}

        {:error, reason} ->
          discard(instance, thread_id, message_id, refs)
          refused(reason, thread_id)
      end
    end
  end

  @doc """
  Whether a line of `content` with `files` may be posted (`post/7`): it
  says words or carries a file, its words are text within
  `max_line_bytes/0`, and each file is within its bound. What a paste
  aloud asks of every line before its first is posted (`Aqua.Aloud`).
  """
  @spec postable(String.t() | nil, [file()]) :: :ok | {:error, term()}
  def postable(content, files) when is_list(files) do
    with :ok <- said(content, files),
         :ok <- short(content),
         do: bounded(files)
  end

  defp said(content, []) when not is_binary(content) or content == "",
    do: {:error, {:invalid_argument, "A message needs words or a file"}}

  defp said(content, _files) when is_nil(content) or is_binary(content), do: :ok
  defp said(_content, _files), do: {:error, {:invalid_argument, "A message's words are text"}}

  # The refusal names the post's size, in whole KiB rounded up so it
  # always reads over the bound, and the way that takes text that long: a
  # file.
  defp short(content) when is_binary(content) and byte_size(content) > @max_line_bytes do
    kib = div(byte_size(content) + 1023, 1024)

    {:error,
     {:invalid_argument,
      "This message is #{kib} KiB, and a message's words are at most " <>
        "#{div(@max_line_bytes, 1024)} KiB. Send the text as a file instead."}}
  end

  defp short(_content), do: :ok

  defp bounded(files) do
    cond do
      Enum.any?(files, &(not is_binary(&1[:bytes]))) ->
        {:error, {:invalid_argument, "A file's content is its bytes"}}

      Enum.any?(files, &(byte_size(&1.bytes) > @max_file_bytes)) ->
        {:error, {:invalid_argument, "A file is at most #{div(@max_file_bytes, 1_000_000)} MB"}}

      true ->
        :ok
    end
  end

  # Each file created only where nothing is, under the message's own id;
  # a write that fails removes the files already written.
  defp store(instance, thread_id, message_id, files) do
    files
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {file, index}, {:ok, refs} ->
      filename = display_name(file[:filename])
      stored = "#{index}-#{stored_name(filename)}"

      case Arca.put_if_none_match(
             server(instance),
             blob(thread_id, message_id, stored),
             file.bytes
           ) do
        :ok ->
          ref = %{
            "filename" => filename,
            "stored_name" => stored,
            "media_type" => file[:media_type] || Prima.MediaType.binary(),
            "size" => byte_size(file.bytes)
          }

          {:cont, {:ok, [ref | refs]}}

        {:error, reason} ->
          Logger.warning("[Sanctum.SharedThreads] storing a file failed: #{inspect(reason)}")
          discard(instance, thread_id, message_id, refs)
          {:halt, {:error, {:unavailable, "Storage"}}}
      end
    end)
    |> case do
      {:ok, refs} -> {:ok, Enum.reverse(refs)}
      error -> error
    end
  end

  defp discard(instance, thread_id, message_id, refs) do
    for %{"stored_name" => stored} <- refs,
        do: Arca.delete(server(instance), blob(thread_id, message_id, stored))

    :ok
  end

  defp read_blob(instance, thread_id, message_id, stored, missing) do
    case Arca.get(server(instance), blob(thread_id, message_id, stored)) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, :not_found} -> missing
      {:error, _unread} -> {:error, {:unavailable, "Storage"}}
    end
  end

  # A shared blob's path, rebuilt from the message's identity: no path is
  # ever stored, so a ref cannot point outside its message's files.
  defp blob(thread_id, message_id, stored), do: ["shared", thread_id, message_id, stored]

  # The name a person reads: theirs, without a path, controls or excess.
  defp display_name(name) when is_binary(name) do
    name
    |> String.normalize(:nfc)
    |> String.replace(~r/[\/\\[:cntrl:]]/u, "_")
    |> String.trim()
    |> String.slice(0, @name_max)
    |> case do
      "" -> "file"
      name -> name
    end
  end

  defp display_name(_name), do: "file"

  # The name the blob is stored under: the display name in plain
  # characters, never Arca's in-flight `<name>.tmp.<n>` marker.
  defp stored_name(name) do
    {base, ext} =
      case Path.extname(name) do
        "" -> {name, ""}
        ext -> {Path.rootname(name), ext}
      end

    plain = fn text -> String.replace(text, ~r/[^A-Za-z0-9_-]/, "_") end

    case plain.(base) <> String.replace(plain.(ext), ~r/\A_/, ".") do
      "" -> "file"
      stored -> stored
    end
  end

  # The message by its own id, never by a page of the thread's, through
  # the reader's seat.
  defp message(instance, thread_id, user_id, message_id, missing) do
    case Arca.SharedMessages.get(server(instance), thread_id, user_id, message_id) do
      {:ok, message} -> {:ok, message}
      {:error, :not_found} -> missing
      {:error, reason} -> unavailable(reason)
    end
  end

  defp carried(%{payload: %{"attachments" => refs}}, stored) when is_list(refs),
    do: Enum.find(refs, &match?(%{"stored_name" => ^stored}, &1))

  defp carried(_message, _stored), do: nil

  # ---- sign-in, invitations and the denial ------------------------------------

  @doc """
  Turn every invitation held for the person's identifier into their seat,
  at each admitted sign-in: an invitation to a thread they sit in already
  is dropped, and one a thread's archive keeps stays for a later
  sign-in. Answers how many seats it made.
  """
  @spec activate_invited(Prima.Instance.t(), map()) ::
          {:ok, non_neg_integer()} | {:error, :database_error | :not_owner}
  def activate_invited(instance, %{id: user_id}) when is_binary(user_id) do
    case Users.identifier(instance, user_id) do
      {:ok, identifier} when is_binary(identifier) ->
        case Arca.SharedThreadMembers.activate(server(instance), user_id, identifier) do
          {:ok, thread_ids} ->
            Enum.each(thread_ids, &announce(instance, :changed, &1))
            {:ok, length(thread_ids)}

          {:error, :not_owner} ->
            {:error, :not_owner}

          {:error, _unanswered} ->
            {:error, :database_error}
        end

      {:ok, nil} ->
        {:ok, 0}

      {:error, :not_found} ->
        {:ok, 0}

      {:error, _unanswered} ->
        {:error, :database_error}
    end
  end

  def activate_invited(_instance, _user), do: {:ok, 0}

  @doc """
  Seat `user_id` in the thread an invitation names, added by its issuer,
  who must still sit there, under the thread's lock; `verify` is asked
  there too (`Arca.SharedThreadMembers.seat/5`). A person seated already
  keeps the seat they hold.
  """
  @spec seat_invited(Prima.Instance.t(), String.t(), String.t(), String.t(), (-> :ok
                                                                                 | {:error,
                                                                                    term()})) ::
          :ok | {:error, term()}
  def seat_invited(instance, thread_id, user_id, issuer, verify) when is_function(verify, 0) do
    case Arca.SharedThreadMembers.seat(server(instance), thread_id, user_id, issuer,
           verify: verify
         ) do
      {:ok, _seat} -> :ok
      {:error, :conflict} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Move `user_id`'s read mark in the thread to its newest message: the
  thread they have had open, under their own seat. The mark only rises;
  one that moved is told to that person alone (`:read`), with the thread
  as their list now reads it, and one that stood is told to no one.
  """
  @spec mark_read(Prima.Instance.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def mark_read(instance, user_id, thread_id) when is_binary(user_id) and is_binary(thread_id) do
    with {:ok, _thread} <- seated(instance, user_id, thread_id),
         {:ok, seq} <- newest(instance, thread_id, user_id) do
      case Arca.SharedThreadMembers.mark_read(server(instance), thread_id, user_id, seq) do
        {:ok, :moved} -> Sanctum.Telemetry.shared_thread(instance, :read, thread_id, [user_id])
        {:ok, :unchanged} -> :ok
        {:error, reason} -> refused(reason, thread_id)
      end
    end
  end

  # The `seq` of the thread's newest line, 0 before any, read through the
  # reader's seat: 0 once they no longer sit there.
  defp newest(instance, thread_id, user_id) do
    case Arca.SharedMessages.latest(server(instance), thread_id, user_id, 1) do
      {:ok, [%{seq: seq}]} -> {:ok, seq}
      {:ok, []} -> {:ok, 0}
      {:error, reason} -> unavailable(reason)
    end
  end

  @doc "Tell a thread's people, once an invitation's seat in it committed."
  @spec joined(Prima.Instance.t(), String.t()) :: :ok
  def joined(instance, thread_id) when is_binary(thread_id),
    do: announce(instance, :changed, thread_id)

  @doc """
  Tell everyone a committed denial changed a thread for, from what it
  returned (`Arca.SecurityTransitions.deny_user/3`): the denied person
  and the people of each thread they left, and the owner of each frame
  the denial revoked as `revoked_thread_frames` names it (a frame bound
  to a thread the denial closed, a visit through a share to such a
  thread, and a visit through a share of the denied person's that the
  denial revoked), whose revocation is announced to them.
  """
  @spec announce_denied(Prima.Instance.t(), String.t(), map()) :: :ok
  def announce_denied(
        instance,
        user_id,
        %{left_shared_thread_ids: thread_ids, revoked_thread_frames: revoked}
      ) do
    frames_revoked(instance, revoked)
    Enum.each(thread_ids, &announce(instance, :changed, &1, [user_id]))
  end

  # ---- the page -----------------------------------------------------------------

  @typedoc """
  A canvas version of the caller's athanor, as its resolver read it from
  the caller's registry: its reference, its release digest, its stored
  manifest and its declaration, which must be a canvas's
  (`Prima.Manifest.Tincture.canvas?/1`).
  """
  @type page_version :: %{
          reference: %{publisher: String.t(), name: String.t(), version: String.t()},
          version_digest: String.t(),
          manifest: map(),
          declaration: Prima.Manifest.Tincture.t()
        }

  @typedoc "The turn an Aqua's placement is made in, at its fence."
  @type turn :: %{turn_id: String.t(), fence: integer()}

  @typedoc "A thread's page as a seat reads it: its version and where its copy's files lie."
  @type page :: %{
          reference: %{publisher: String.t(), name: String.t(), version: String.t()},
          version_digest: String.t(),
          manifest: map(),
          segments: [String.t()]
        }

  @doc """
  Place `version`, a canvas version of the caller's athanor, as the
  thread's page, as the context's person, who sits in it
  (`Arca.SharedThreads.set_page/5`): under the thread's lock and the
  caller's seat, in an open thread, the version copied whole under the
  thread's page folder before the row names it, the frames of the page
  before revoked, and their owners told once it committed. Only a canvas
  is placed, which names no reagent and no outside reach (a canvas's
  declaration refuses `caps.egress`, a dependency and a frame
  capability). `turn` is an Aqua's, its turn in the person's own thread,
  held at its fence with its stamp standing at the commit: no person
  places a page by their own act, and a placement with no turn is
  `:not_in_a_turn`; the making's copy is the one placement without one
  (`create/3`, `pair/3`). A page is replaced, never removed, and the
  cards stay. The thread's people are told it changed.
  """
  @spec set_page(String.t(), Sanctum.Context.t(), page_version(), turn() | nil) ::
          {:ok, thread()} | {:error, term()}
  def set_page(_thread_id, %Sanctum.Context{}, _version, nil), do: {:error, :not_in_a_turn}

  def set_page(
        thread_id,
        %Sanctum.Context{user_id: user_id, athanor_id: athanor_id} = ctx,
        %{reference: %{}, version_digest: _digest, manifest: manifest} = version,
        turn
      )
      when is_binary(thread_id) and is_binary(user_id) and is_binary(athanor_id) and
             is_map(manifest) do
    with :ok <- a_canvas(version),
         {:ok, _thread} <- seated(ctx.instance, user_id, thread_id) do
      case Arca.SharedThreads.set_page(
             server(ctx.instance),
             thread_id,
             user_id,
             placed_page(ctx, version),
             placing_turn(ctx, turn)
           ) do
        {:ok, %{thread: thread, revoked: revoked}} ->
          frames_revoked(ctx.instance, revoked)
          changed(ctx.instance, {:ok, thread}, user_id, thread_id)

        {:error, reason} ->
          refused(reason, thread_id)
      end
    end
  end

  def set_page(_thread_id, _ctx, _version, _turn),
    do: {:error, {:invalid_argument, "A page is a canvas version of your own"}}

  # The version as Arca places it: its files read from the placer's own
  # athanor, where their registry keeps them.
  defp placed_page(ctx, %{reference: reference, version_digest: digest, manifest: manifest}) do
    %{publisher: publisher, name: name, version: number} = reference

    %{
      reference: Prima.EntryRef.build("t", publisher, name, number),
      digest: digest,
      manifest: manifest,
      source: Sanctum.Context.actor(ctx),
      segments: Prima.EntryPath.version_dir("t", publisher, name, number)
    }
  end

  # The making's copy (decisions §23), after the transaction that made
  # the thread committed: the maker's default canvas, read from their own
  # athanor through the entry-facts port, placed as the thread's first
  # page in a transaction of its own, under the thread's lock and only
  # while it names no page (`Arca.SharedThreads.place_starter_page/4`), so
  # a page a member placed meanwhile stands. Every check of `set_page/4`
  # holds but the turn's: the maker's own act, the seat the making wrote,
  # a canvas of their own athanor. A default not installed, not a canvas,
  # or a copy that fails leaves the thread made with no page.
  defp starter_page(instance, user_id, thread_id) do
    with {:ok, %{id: athanor_id, status: "active"}} <- Athanors.get_by_owner(instance, user_id),
         maker = maker(instance, user_id, athanor_id),
         {:ok, version} <- Sanctum.Consent.Entries.default_canvas(maker),
         :ok <- a_canvas(version),
         {:ok, %{placed: true}} <-
           Arca.SharedThreads.place_starter_page(
             server(instance),
             thread_id,
             user_id,
             placed_page(maker, version)
           ) do
      announce(instance, :changed, thread_id)
    end

    :ok
  end

  # The maker in their own athanor, holding no permission and no
  # authentication (no credential stands behind it: only
  # `Sanctum.Caller.establish/3` makes an authenticated context of one):
  # a reader of what it holds for the making's copy, and nothing else.
  defp maker(instance, user_id, athanor_id),
    do:
      Sanctum.Context.build(
        instance: instance,
        user_id: user_id,
        athanor_id: athanor_id,
        scope: :athanor,
        via: :system
      )

  defp a_canvas(%{declaration: %Prima.Manifest.Tincture{} = declaration}) do
    if Prima.Manifest.Tincture.canvas?(declaration),
      do: :ok,
      else: {:error, {:invalid_argument, "Only a canvas is a thread's page"}}
  end

  defp a_canvas(_version), do: {:error, {:invalid_argument, "Only a canvas is a thread's page"}}

  defp placing_turn(ctx, %{turn_id: turn_id, fence: fence})
       when is_binary(turn_id) and is_integer(fence) do
    %{
      actor: Sanctum.Context.actor(ctx),
      id: turn_id,
      attrs: %{fence: fence},
      verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
    }
  end

  @doc """
  The thread's page as `user_id`, who sits in it, reads it: the version
  its row names and where the thread's copy of its files lies, read
  through their seat in the same statement as the row, and the copy's
  manifest, which is written last, so only a whole copy reads.
  `{:not_found, "Page", thread_id}` for a thread with no page and for a
  closed one, whose page no one is served, and the thread's not-found to
  anyone not seated there.
  """
  @spec page(Prima.Instance.t(), String.t(), String.t()) :: {:ok, page()} | {:error, term()}
  def page(instance, user_id, thread_id) when is_binary(user_id) and is_binary(thread_id) do
    no_page = {:error, {:not_found, "Page", thread_id}}

    with {:ok, %{page_ref: ref, page_digest: digest, archived_at: nil}} when is_binary(ref) <-
           seated(instance, user_id, thread_id),
         {:ok, %Prima.EntryRef{namespace: publisher, name: name, version: version}}
         when is_binary(version) <- Prima.EntryRef.parse(ref),
         {:ok, dir} <- Arca.SharedThreads.page_dir(thread_id, digest),
         {:ok, manifest} <- copied_manifest(instance, dir, no_page) do
      {:ok,
       %{
         reference: %{publisher: publisher, name: name, version: version},
         version_digest: digest,
         manifest: manifest,
         segments: dir ++ ["files"]
       }}
    else
      {:ok, %{}} -> no_page
      {:error, {:not_found, "Thread", _id}} = missing -> missing
      {:error, {:unavailable, _}} = unavailable -> unavailable
      _unreadable -> no_page
    end
  end

  defp copied_manifest(instance, dir, no_page) do
    case Arca.get(server(instance), dir ++ ["manifest.json"]) do
      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, %{} = manifest} -> {:ok, manifest}
          _unreadable -> no_page
        end

      {:error, :not_found} ->
        no_page

      {:error, _unread} ->
        {:error, {:unavailable, "Storage"}}
    end
  end

  @doc """
  Set the person's own switch in the thread, whether their Aqua is told
  of a change to the thread's state, whoever made it, their own among
  them (`tell_aqua`), under the thread's lock and through their seat.
  Turning it off clears the seat's marks. Answers the switch as it
  stands.
  """
  @spec tell_aqua(Prima.Instance.t(), String.t(), String.t(), boolean()) ::
          {:ok, %{tell_aqua: boolean()}} | {:error, term()}
  def tell_aqua(instance, user_id, thread_id, on)
      when is_binary(user_id) and is_binary(thread_id) and is_boolean(on) do
    case Arca.SharedThreadMembers.tell_aqua(server(instance), thread_id, user_id, on) do
      {:ok, seat} -> {:ok, Map.take(seat, [:tell_aqua])}
      {:error, reason} -> refused(reason, thread_id)
    end
  end

  def tell_aqua(_instance, _user_id, _thread_id, _on),
    do: {:error, {:invalid_argument, "Give on, true or false"}}

  @doc """
  The athanors of `instance`'s CYFR whose owner holds a marked seat, in
  id order (`Arca.SharedThreadMembers.marked_athanors/1`), handed on as
  it answers. The crew (`Aqua.Crew`) is its one caller: it reads the
  marks of its own CYFR to land each person's own message in their own
  athanor, so no seat is checked here; nothing it answers reaches anyone
  but the athanor it names.
  """
  @spec marked_athanors(Prima.Instance.t()) ::
          {:ok, [String.t()]} | {:error, :database_error | :instance_closed}
  def marked_athanors(%Prima.Instance{} = instance),
    do: Arca.SharedThreadMembers.marked_athanors(instance)

  @doc """
  The marked seats of the person who owns the athanor `athanor_id` in
  `instance`'s CYFR, each as `%{thread_id, told_seq, told_revision}`
  (`Arca.SharedThreadMembers.marked/1`), handed on as it answers. The
  crew (`Aqua.Crew`) is its one caller, draining that athanor: the seats
  are the athanor's own owner's, so no other seat is checked.
  """
  @spec marked(Prima.Instance.t(), String.t()) ::
          {:ok,
           [
             %{
               thread_id: String.t(),
               told_seq: non_neg_integer(),
               told_revision: non_neg_integer()
             }
           ]}
          | {:error, :no_athanor | :database_error | :instance_closed}
  def marked(%Prima.Instance{} = instance, athanor_id)
      when is_binary(athanor_id) and athanor_id != "",
      do: Arca.SharedThreadMembers.marked(Prima.Actor.in_athanor(instance, athanor_id))

  @doc """
  Tell each person seated in the thread `thread_id` that a line landed
  there, once its transaction committed: the one posted-line
  announcement, a person's own post's and a tincture share's line's
  (`Sanctum.Shares`).
  """
  @spec posted(Prima.Instance.t(), String.t()) :: :ok
  def posted(%Prima.Instance{} = instance, thread_id) when is_binary(thread_id),
    do: announce(instance, :posted, thread_id)

  # Each frame a committed transition revoked, told to its owner, as a
  # frame's own revocation is (`Sanctum.TinctureAuth.revoke_frame/2`), so
  # its socket ends the frame's subscriptions at once.
  defp frames_revoked(instance, revoked) do
    Enum.each(revoked, fn {owner, id} ->
      Sanctum.Telemetry.frame_credential_changed(instance, owner, id, :revoked)
    end)
  end

  # ---- internals --------------------------------------------------------------

  # The thread, for a person seated in it, read through their seat; to
  # anyone else, an athanor's own thread among them, a missing one.
  defp seated(instance, user_id, thread_id) do
    case Arca.SharedThreads.get(server(instance), thread_id, user_id) do
      {:ok, thread} -> {:ok, thread}
      {:error, :not_found} -> missing(thread_id)
      {:error, reason} -> unavailable(reason)
    end
  end

  # The people seated in a thread, oldest seat first; an invitation is no seat.
  defp seated(rows), do: for(%{status: "active", user_id: id} <- rows, do: id)

  defp listing(instance, thread, name, seated, unread, archived_at) do
    %{
      id: thread.id,
      title: name,
      tags: [],
      people: Enum.map(seated, &called(instance, &1)),
      last_activity: thread.last_message_at || thread.inserted_at,
      waits_on_you: false,
      unread: unread,
      archived: not is_nil(archived_at)
    }
  end

  # One thread of a reader's `rows` as their list lists it, by its one
  # name, its people called by `names` (`names/2`).
  defp listed_one(names, rows, thread, reader) do
    name = name(names, thread, thread.people, reader, thread.title in alike_titles(rows))

    names
    |> listing(thread, name, seated(thread.people), thread.unread, thread.seat_archived_at)
    |> Map.put(:with, pair_with(names, thread, reader))
  end

  # What each person seated or invited in `threads` is called
  # (`Sanctum.Tenancy.Users.public_name/2`), read once each: a pair's
  # other person is among its seats. `called/2` reads it.
  defp names(instance, threads) do
    ids =
      for(%{people: people} <- threads, %{user_id: id} <- people, is_binary(id), do: id)
      |> Enum.uniq()

    {:names, Map.new(ids, &{&1, Users.public_name(instance, &1)}), instance}
  end

  defp called({:names, names, instance}, id),
    do: Map.get_lazy(names, id, fn -> Users.public_name(instance, id) end)

  defp called(instance, id), do: Users.public_name(instance, id)

  # The titles two or more of the open threads with people in `rows` hold:
  # the reader's list names each of those with its people and day.
  defp alike_titles(rows) do
    for {title, n} <-
          Enum.frequencies_by(
            for(%{kind: "shared", archived_at: nil} = t <- rows, do: t),
            & &1.title
          ),
        n > 1,
        do: title
  end

  # A thread's one name as `reader` reads it (the moduledoc's Names), from
  # its seats and invitations `people`, oldest first, and whether the
  # reader sits in another open thread of its title.
  defp name(instance, %{kind: "pair"} = thread, _people, reader, _alike?),
    do: pair_with(instance, thread, reader).name

  defp name(_instance, %{title: title}, _people, _reader, false), do: title

  defp name(instance, thread, people, reader, true),
    do: distinguished(instance, thread.title, thread.inserted_at, people, reader)

  # `get/3`'s name of the thread it read through the reader's seat, from
  # the threads they sit in as `listed/2` reads them, by its rule.
  defp read_name(instance, %{id: id} = thread, reader) do
    case Arca.SharedThreads.list_for(server(instance), reader) do
      {:ok, rows} ->
        people = Enum.find_value(rows, [], &(&1.id == id && &1.people))
        {:ok, name(instance, thread, people, reader, thread.title in alike_titles(rows))}

      {:error, reason} ->
        unavailable(reason)
    end
  end

  # A thread with people by its title, its other people, the latest seated
  # first, and the day it was made (UTC): at most @named_people named, each
  # cut to @name_bytes, the rest counted.
  defp distinguished(instance, title, made, people, reader) do
    others =
      for %{status: "active", user_id: id} <- Enum.reverse(people),
          id != reader,
          do: fitted(called(instance, id), @name_bytes)

    {named, rest} = Enum.split(others, @named_people)
    shown = if rest == [], do: named, else: named ++ ["#{length(rest)} more"]
    with_them = if shown == [], do: "", else: ", with " <> and_list(shown)
    "#{title}#{with_them}, made #{Calendar.strftime(made, "%-d %B")}"
  end

  defp and_list([one]), do: one
  defp and_list(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  # A name a bound cannot hold whole, cut to it at a character's edge
  # (`String.byte_slice/3` never tears one) and marked.
  defp fitted(name, max) when byte_size(name) <= max, do: name
  defp fitted(name, max), do: String.byte_slice(name, 0, max - byte_size("…")) <> "…"

  defp not_pair(%{kind: "pair"}), do: {:error, {:shared_thread, :pair}}
  defp not_pair(_thread), do: :ok

  defp title(title) when is_binary(title) do
    case String.trim(title) do
      "" ->
        {:error, {:invalid_argument, "A thread needs a title"}}

      trimmed when byte_size(trimmed) > 200 ->
        {:error, {:invalid_argument, "A title is at most 200 bytes"}}

      trimmed ->
        {:ok, trimmed}
    end
  end

  defp title(_title), do: {:error, {:invalid_argument, "A thread needs a title"}}

  # A person named by their account's identifier (`per_…`) or by their id
  # here (`usr_…`): the two are distinct types and never compared.
  defp find_person(instance, id) do
    if Prima.Identity.Encoding.identifier?(id),
      do: Users.get_by_identifier(instance, id),
      else: Users.get(instance, id)
  end

  defp changed(instance, {:ok, thread}, user_id, thread_id) do
    announce(instance, :changed, thread_id)
    {:ok, view(instance, thread, user_id)}
  end

  defp changed(_instance, {:error, reason}, _user_id, thread_id), do: refused(reason, thread_id)

  # Each person the thread names now, and `also`, told the change once it
  # committed. An unanswered read tells only `also`.
  defp announce(instance, kind, thread_id, also \\ []) do
    people =
      case Arca.SharedThreadMembers.list(server(instance), thread_id) do
        {:ok, rows} -> for %{status: "active", user_id: id} <- rows, do: id
        {:error, _unanswered} -> []
      end

    # A thread's change can end or restore the private invitations its
    # people issued for it (`Sanctum.Invitations`), whose installations the
    # link reads again.
    if kind == :changed, do: :ok = Sanctum.Link.changed_all(instance)
    Sanctum.Telemetry.shared_thread(instance, kind, thread_id, people ++ also)
  end

  # A thread as every operation answers it: closed (`archived_at` set) is
  # its `"archived"` status, open its `"active"`; whether the reader
  # archived it for themselves is `archived_by_you`, their own seat's mark
  # as the store read it with the thread (`seat_archived_at`), which every
  # answer of the store's to a seated person carries.
  defp view(instance, %{seat_archived_at: seat_archived_at} = thread, user_id) do
    base = %{
      id: thread.id,
      kind: thread.kind,
      title: thread.title,
      status: if(is_nil(thread.archived_at), do: "active", else: "archived"),
      created_by: thread.created_by,
      created_at: thread.inserted_at,
      archived_at: thread.archived_at,
      archived_by_you: not is_nil(seat_archived_at),
      last_message_at: thread.last_message_at
    }

    case pair_with(instance, thread, user_id) do
      nil -> base
      other -> Map.put(base, :with, other)
    end
  end

  # A pair's other person, as `user_id` reads the pair; nil for a thread
  # with people.
  defp pair_with(instance, %{kind: "pair", pair_of: pair_of}, user_id) when is_binary(pair_of) do
    other = pair_of |> String.split(":") |> Enum.find(&(&1 != user_id))
    %{user_id: other, name: called(instance, other)}
  end

  defp pair_with(_instance, _thread, _user_id), do: nil

  defp person(instance, %{status: "active", user_id: user_id} = row) do
    user =
      case Users.get(instance, user_id) do
        {:ok, user} -> user
        _unread -> nil
      end

    handle =
      case user do
        %{namespace: handle} when is_binary(handle) and handle != "" -> handle
        _none -> nil
      end

    %{
      user_id: user_id,
      name: Users.public_name(instance, user),
      handle: handle,
      status: "active",
      since: row.created_at
    }
  end

  defp person(instance, %{status: "invited", person_identifier: identifier} = row) do
    invitation = %{identifier: identifier, status: "invited", since: row.created_at}

    case Door.Store.label(instance, identifier) do
      nil -> invitation
      handle -> Map.put(invitation, :name, "@" <> handle)
    end
  end

  # The reader's own seat answers its switch; another's is its person's.
  defp own_switch(person, %{status: "active", user_id: reader} = row, reader),
    do: Map.put(person, :tell_aqua, row.tell_aqua)

  defp own_switch(person, _row, _reader), do: person

  defp message(row) do
    %{
      id: row.id,
      seq: row.seq,
      author: row.author,
      content: row.content,
      attachments: Map.get(row.payload || %{}, "attachments", []),
      # A copy of the poster's assistant's line (`Aqua.Aloud`), drawn so.
      shared_agent: Map.get(row.payload || %{}, "shared_agent") == true,
      inserted_at: row.inserted_at
    }
  end

  defp missing(thread_id), do: {:error, {:not_found, "Thread", thread_id}}

  # The store's refusals as the reasons `Prima.Refusal` reads.
  defp refused(:not_found, thread_id) when is_binary(thread_id), do: missing(thread_id)
  defp refused(:not_member, thread_id) when is_binary(thread_id), do: missing(thread_id)

  defp refused(reason, _thread_id)
       when reason in [:archived, :pair, :not_admitted],
       do: {:error, {:shared_thread, reason}}

  # An Aqua's placement whose turn no longer stands at its commit: it
  # ended, a takeover moved its fence, or its athanor's standing moved.
  defp refused(reason, _thread_id)
       when reason in [:superseded, :not_open, :not_standing, :missing_grant],
       do: {:error, :not_in_a_turn}

  defp refused({:limit_reached, _key, _cap} = reason, _thread_id), do: {:error, reason}
  defp refused({:cap_unverifiable, _key} = reason, _thread_id), do: {:error, reason}
  defp refused(:not_owner, _thread_id), do: {:error, :not_owner}
  defp refused(:identity_used, _thread_id), do: {:error, :identity_used}

  defp refused({:invalid, _errors}, _thread_id),
    do: {:error, {:invalid_argument, "That is not a thread or a person"}}

  defp refused(reason, _thread_id), do: unavailable(reason)

  defp unavailable(reason) do
    Logger.error("[Sanctum.SharedThreads] the store did not answer: #{inspect(reason)}")
    {:error, {:unavailable, "Storage"}}
  end

  defp server(instance), do: Prima.Actor.system(instance)
end
