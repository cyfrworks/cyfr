# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SharedThreads do
  @moduledoc """
  Shared threads: places people talk in, which no athanor holds, rows of
  the one store every thread uses (`Arca.Schemas.Thread`) with no
  `athanor_id`. A `shared` thread has a title and the people seated in it
  (`Arca.SharedThreadMembers`); a `pair` is two people, made once for them
  and named by `pair_of`, the two user ids sorted and joined with `:`,
  which no other open pair holds. A thread is closed while its
  `archived_at` is set: it takes no line and no seat. Only the last leave,
  a denial and a removal close one (`closed!/1`,
  `Arca.SecurityTransitions`); a person's archive is their seat's alone
  (`archive/3`). Two people have one pair for good: `pair/3` opens their
  closed one again rather than make a second. Who may make, rename or archive one is
  `Sanctum.SharedThreads`'.

  ## The first argument

  Every function matches `scope: :platform` and refuses any other actor
  with `{:error, :cross_tenant}`: a shared thread is no athanor's, so no
  athanor-scoped actor can name one, and its people are read across
  athanors.

  ## Reads through a seat

  Every statement that has a caller reads through that caller's active
  seat: in the same statement (`get/3`, `list_for/2`), or in a
  transaction that read the seat under the thread's lock (`lock!/1`),
  which every change of a seat takes first. Every other statement here
  over `threads` holds `athanor_id IS NULL`, so an athanor's own thread
  answers as a missing one does. These hold no caller's seat, each within
  its bound (the seat rule's listed exceptions):

    * The making: `create/2` and `pair/3` insert the thread's row and read
      it back, and `pair/3` finds the open pair, or else the closed one it
      opens again, by `pair_of` after both
      people's admission was read under their locks (the door's own rule), in the one transaction
      that makes or finds the thread, whose first seats it writes
      (`Arca.SharedThreadMembers.seat!/4`). Bound: the one thread that
      transaction makes or finds.
    * The two quota counts, each answering a count alone under the
      people's locks: a creator's open threads by `created_by`, whether
      they still sit in them or not, and each of a pair's two people's
      open pairs by that person's own seats, which may be pairs the caller
      never joined.
    * `get/2`, the thread by its id alone, for the announcements made
      after a change already committed under its caller's seat
      (`Sanctum.SharedThreads`); nothing it reads reaches a caller.

  ## Writes

  A thread and its seats widen who reads what is said in it, so every
  write runs under this server's slot (`Arca.Repo.owned/3`; `:not_owner`
  once a successor holds it). The people a write seats are locked first
  and the thread after them, the order a person's standing transitions
  take (`Arca.SecurityTransitions`). A rename, an archive and a bringing
  back take the caller and read their seat after the thread's lock, in
  the transaction that writes, so a removal that committed first refuses
  them. A creation counts the threads its creator made that stand open
  against `max_shared_threads_per_person`, whether they still sit in them
  or not, and a new pair the open pairs each of its two sits in against
  `max_pairs_per_person`, under those people's locks
  (`Prima.Caps.check_counted/3`); a pair found is not counted. A rename
  locks the thread, then makes one write conditional on its kind, whose
  row count is its answer; an archive and a bringing back write the
  caller's own seat alone.

  ## The page

  A thread's page is one canvas version copied whole under its page
  folder in global storage (`page_dir/2`) and named by the row's
  `page_ref`, `page_digest` and `page_by` (`set_page/5`); at its making,
  its maker's first page is placed only while it names none
  (`place_starter_page/4`). A page is replaced, never removed. Each transition that ends a frame's right to
  the thread revokes those frames in its own transaction and answers
  their owners (`revoke_frames!/2`): a close every frame bound to the
  thread, with every seat's marks (`closed!/1`), a page replaced every
  frame of the page before. Every end but a page replaced also revokes
  the visits through a share to the thread's people (`Arca.Shares`), a
  seat's end its person's.

  A row crosses as a plain map (`Arca.Data`). A refusal is `:not_found`,
  `:archived` (a placement in a closed thread),
  `:pair` (a pair has no title),
  `:not_starter` and `:page_named` (a first page placed by anyone but the
  thread's maker, or once it names one),
  `:not_member` (the caller sits nowhere in the thread), `:not_admitted`,
  `{:invalid, %{field => [message]}}`, a cap's `{:limit_reached, key, cap}`
  or `{:cap_unverifiable, key}`, `:cross_tenant`, `:not_owner`,
  `:database_error` or `:instance_closed`.
  """

  import Ecto.Query

  alias Arca.Schemas.{FrameCredential, Share, SharedThreadMember, Thread}
  alias Arca.SharedThreadMembers

  @typedoc "A shared thread row, as a plain map."
  @type row :: map()

  @typedoc """
  A thread as `list_for/2` answers it: its row, with its seats and
  invitations, oldest first (`people`), and how many of its lines someone
  else wrote past the reader's mark (`unread`).
  """
  @type listed_row :: %{
          required(:people) => [map()],
          required(:unread) => non_neg_integer(),
          optional(atom()) => term()
        }

  @type refusal :: {:error, :cross_tenant | :not_owner | :database_error | :instance_closed}

  @doc """
  Make a thread of people: `attrs` names its `:title` and the person it is
  `:created_by`, who is seated in it in the same transaction. Answers the
  thread as `get/3` reads it for its maker.
  """
  @spec create(Prima.Actor.t(), map()) :: {:ok, row()} | {:error, {:invalid, map()}} | refusal()
  # arca:unscoped-ok the making: a shared thread is no athanor's; it is written with its first seat.
  def create(%Prima.Actor{scope: :platform} = actor, attrs) when is_map(attrs) do
    title = attrs[:title]
    by = attrs[:created_by]

    with :ok <- valid([{:title, title?(title)}, {:created_by, Prima.PersonId.person?(by)}]) do
      Arca.Repo.owned(actor.instance, "Arca.SharedThreads.create", fn ->
        SharedThreadMembers.hold_people!([by])

        with :ok <- Prima.Caps.check_counted(actor, :max_shared_threads_per_person, created(by)) do
          now = Arca.ServerMetaStorage.now!()
          id = Prima.UUID7.generate_id("sth")

          {1, _} =
            Arca.Repo.insert_all(Thread, [
              %{
                id: id,
                kind: "shared",
                title: title,
                created_by: by,
                inserted_at: now,
                updated_at: now
              }
            ])

          with :ok <- SharedThreadMembers.seat!(id, [by], by, now),
               do: {:ok, as_seen(Arca.Repo.one!(by_id(id)), nil)}
        end
      end)
    end
  end

  def create(%Prima.Actor{}, _attrs), do: {:error, :cross_tenant}

  @doc """
  The open pair of `by` and `other`, made for them by `by` when there is
  none: the thread and both seats in one transaction, found or made only
  while both are admitted to this CYFR (`Arca.Users.admitted!/1`;
  `:not_admitted` otherwise, an id no person holds among them): the two
  people locked, then whether the door admits each (its own rule,
  `Arca.Doors.admitted_people/0`) read in that transaction, so a denial
  of either waits for the pair or is read by it. Of two callers
  asking at once, one writes the pair and the other answers it, because
  the baseline lets one open pair hold its `pair_of`. Two people have one
  pair for good: with no open pair, their closed one, the one spoken in
  last where there are several, is opened again with its lines as they
  were, whichever of the two holds no seat seated again
  (`Arca.SharedThreadMembers.reseat!/4`), under the same locks, the door's
  rule of both and the cap a new pair takes; a second pair is written
  only for two who never had one. Answers `{:made, row}` for the call
  that wrote the pair and `{:found, row}` for one that found it or opened
  it again, each the thread as `get/3` reads it for `by`.
  """
  @spec pair(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, {:made | :found, row()}} | {:error, :not_admitted | {:invalid, map()}} | refusal()
  def pair(%Prima.Actor{scope: :platform} = actor, by, other) do
    two? = Prima.PersonId.person?(by) and Prima.PersonId.person?(other) and by != other

    with :ok <- valid([{:people, two?}]) do
      pair_of = [by, other] |> Enum.sort() |> Enum.join(":")

      Arca.Repo.owned(actor.instance, "Arca.SharedThreads.pair", fn ->
        SharedThreadMembers.hold_people!([by, other])

        if Arca.Users.admitted!([by, other]),
          do: found_or_made(actor, pair_of, by, other),
          else: {:error, :not_admitted}
      end)
    end
  end

  def pair(%Prima.Actor{}, _by, _other), do: {:error, :cross_tenant}

  defp found_or_made(actor, pair_of, by, other) do
    case open_pair(pair_of) do
      %Thread{} = found ->
        found_pair(found, by)

      nil ->
        with :ok <- pairs_cap(actor, by),
             :ok <- pairs_cap(actor, other) do
          case last_closed_pair(pair_of) do
            %Thread{} = closed -> reopened(closed, by, other)
            nil -> make_pair(pair_of, by, other)
          end
        end
    end
  end

  @doc """
  The people `user_id` has a closed pair with and no open one: whom their
  return opens a private chat with again (`pair/3`). Answers their ids,
  sorted.
  """
  @spec closed_partners(Prima.Actor.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok the making: a person's pairs, found by their own pair_of, before any is opened.
  def closed_partners(%Prima.Actor{scope: :platform} = actor, user_id) when is_binary(user_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedThreads.closed_partners", fn ->
      theirs = [user_id <> ":%", "%:" <> user_id]

      pairs =
        from(t in by_kind("pair"),
          where: like(t.pair_of, ^hd(theirs)) or like(t.pair_of, ^List.last(theirs)),
          select: {t.pair_of, is_nil(t.archived_at)}
        )
        |> Arca.Repo.all()

      # LIKE's `_` matches any one character: only a pair_of that names
      # the person exactly is theirs.
      pairs = Enum.filter(pairs, fn {pair_of, _open} -> user_id in String.split(pair_of, ":") end)
      open = for {pair_of, true} <- pairs, into: MapSet.new(), do: pair_of

      partners =
        for {pair_of, false} <- pairs,
            not MapSet.member?(open, pair_of),
            other <- String.split(pair_of, ":"),
            other != user_id,
            uniq: true,
            do: other

      {:ok, Enum.sort(partners)}
    end)
  end

  def closed_partners(%Prima.Actor{}, _user_id), do: {:error, :cross_tenant}

  # Two people have one pair for good: a closed one of theirs is opened
  # again, the one spoken in last where several closed before this rule
  # was kept, its lines as they were.
  # arca:unscoped-ok the making: a pair is no athanor's; the closed one is found by its two people.
  defp last_closed_pair(pair_of) do
    from(t in by_kind("pair"),
      where: t.pair_of == ^pair_of and not is_nil(t.archived_at),
      order_by: [desc_nulls_last: t.last_message_at, desc: t.archived_at, desc: t.id],
      limit: 1
    )
    |> Arca.Repo.one()
  end

  # The closed pair opened under its lock, after the people's: whichever of
  # the two holds no seat in it is seated again (`Arca.SharedThreadMembers.reseat!/4`).
  # arca:unscoped-ok the making: the one pair the caller locked, opened by its id.
  defp reopened(%Thread{id: id}, by, other) do
    %Thread{} = lock!(id)
    now = Arca.ServerMetaStorage.now!()

    {1, _} =
      Arca.Repo.update_all(where(by_id(id), [t], not is_nil(t.archived_at)),
        set: [archived_at: nil, updated_at: now]
      )

    :ok = SharedThreadMembers.reseat!(id, [by, other], by, now)
    found_pair(Arca.Repo.one!(by_id(id)), by)
  end

  # The open threads `by` made, counted under their lock: a quota count,
  # whether they still sit in them or not.
  # arca:unscoped-ok a quota count: a person's open shared threads by their creator, no athanor's.
  defp created(by) do
    fn ->
      {:ok,
       Arca.Repo.one(
         from(t in Thread,
           where:
             t.created_by == ^by and t.kind == "shared" and is_nil(t.archived_at) and
               is_nil(t.athanor_id),
           select: count(t.id)
         )
       )}
    end
  end

  # The open pairs `user_id` sits in, counted under their lock: a quota
  # count by that person's own seats, which may be pairs the caller never
  # joined.
  # arca:unscoped-ok a quota count: a person's open pairs by their own seats, no athanor's.
  defp pairs_cap(actor, user_id) do
    Prima.Caps.check_counted(actor, :max_pairs_per_person, fn ->
      {:ok,
       Arca.Repo.one(
         from(t in Thread,
           join: m in SharedThreadMember,
           on: m.thread_id == t.id,
           where:
             t.kind == "pair" and is_nil(t.archived_at) and is_nil(t.athanor_id) and
               m.user_id == ^user_id and m.status == "active",
           select: count(t.id)
         )
       )}
    end)
  end

  # The pair is written only when no open pair holds `pair_of`; a pair
  # another transaction committed first leaves this insert a no-op, and the
  # read after it answers that pair.
  # arca:unscoped-ok the making: a pair is no athanor's; it is written by its two people.
  defp make_pair(pair_of, by, other) do
    now = Arca.ServerMetaStorage.now!()
    id = Prima.UUID7.generate_id("sth")

    row = %{
      id: id,
      kind: "pair",
      pair_of: pair_of,
      created_by: by,
      inserted_at: now,
      updated_at: now
    }

    case Arca.Repo.insert_all(Thread, [row],
           on_conflict: :nothing,
           conflict_target:
             {:unsafe_fragment, "(pair_of) WHERE kind = 'pair' AND archived_at IS NULL"}
         ) do
      {1, _} ->
        with :ok <- SharedThreadMembers.seat!(id, [by, other], by, now),
             do: {:ok, {:made, as_seen(Arca.Repo.one!(by_id(id)), nil)}}

      {0, _} ->
        # The pair another transaction committed first, unless it was
        # closed since: then this one is made after all.
        case open_pair(pair_of) do
          %Thread{} = found -> found_pair(found, by)
          nil -> make_pair(pair_of, by, other)
        end
    end
  end

  # A pair found, as `by` sees it through their seat, read under the
  # people's locks.
  defp found_pair(%Thread{id: id} = pair, by) do
    case own_seat(id, by) do
      {archived_at} -> {:ok, {:found, as_seen(pair, archived_at)}}
      nil -> {:error, :not_admitted}
    end
  end

  # arca:unscoped-ok the making: a pair is no athanor's; the open one is found by its two people.
  defp open_pair(pair_of) do
    from(t in by_kind("pair"), where: t.pair_of == ^pair_of and is_nil(t.archived_at))
    |> Arca.Repo.one()
  end

  @doc """
  The thread `id` names, by its id alone: what the announcements read
  after a change already committed under its caller's seat
  (`Sanctum.SharedThreads`), and nothing they read reaches a caller. A
  caller's read is `get/3`.
  """
  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok an announcement's read: a shared thread is no athanor's; it is read by its id.
  def get(%Prima.Actor{scope: :platform} = actor, id) when is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedThreads.get", fn ->
      found(Arca.Repo.one(by_id(id)))
    end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{}, _id), do: {:error, :cross_tenant}

  @doc """
  The thread `id` names, for `user_id`, through their active seat in it,
  in one statement, with that seat's own archive (`seat_archived_at`, nil
  while the thread is in their list): `:not_found` when they hold none,
  so an athanor's own thread, a thread they left and one that is gone
  answer alike.
  """
  @spec get(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok a shared thread is no athanor's; it is read through the reader's own seat.
  def get(%Prima.Actor{scope: :platform} = actor, id, user_id)
      when is_binary(id) and is_binary(user_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedThreads.get", fn ->
      from(m in SharedThreadMember,
        join: t in Thread,
        on: t.id == m.thread_id,
        where: m.thread_id == ^id and m.user_id == ^user_id and m.status == "active",
        select: {t, m.archived_at}
      )
      |> Arca.Repo.one()
      |> seen()
    end)
  end

  def get(%Prima.Actor{}, _id, _user_id), do: {:error, :cross_tenant}

  @doc """
  The threads `user_id` is seated in, open and closed, the latest message
  or birth first, each read in the same statement as the reader's seat
  with its seats and invitations, oldest first (`people`), how many of
  its lines someone else wrote past the reader's mark (`unread`) and the
  reader's own archive (`seat_archived_at`), each seat as the reader
  reads it (`Arca.SharedThreadMembers.as_read_by/2`):
  one snapshot, so a seat
  removed or added meanwhile is in all of it or none.
  """
  @spec list_for(Prima.Actor.t(), String.t()) ::
          {:ok, [listed_row()]} | {:error, :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok a shared thread is no athanor's; a person's are read through their own seats.
  def list_for(%Prima.Actor{scope: :platform} = actor, user_id) when is_binary(user_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedThreads.list_for", fn ->
      from(t in Thread,
        join: mine in SharedThreadMember,
        on: mine.thread_id == t.id and mine.user_id == ^user_id and mine.status == "active",
        join: m in SharedThreadMember,
        on: m.thread_id == t.id,
        order_by: [
          desc: coalesce(t.last_message_at, t.inserted_at),
          desc: t.id,
          asc: m.created_at,
          asc: m.id
        ],
        select: {
          t,
          m,
          mine.archived_at,
          fragment(
            "(SELECT count(*) FROM messages AS u WHERE u.thread_id = ? AND u.kind = 'text' AND u.seq > ? AND u.author <> ?)",
            t.id,
            mine.read_seq,
            mine.user_id
          )
        }
      )
      |> Arca.Repo.all()
      |> Enum.chunk_by(fn {thread, _member, _archived_at, _unread} -> thread.id end)
      |> Enum.map(fn [{thread, _, archived_at, unread} | _] = rows ->
        thread
        |> Arca.Data.project()
        |> Map.merge(%{
          people:
            Enum.map(rows, fn {_, member, _, _} ->
              member |> SharedThreadMembers.as_read_by(user_id) |> Arca.Data.project()
            end),
          unread: unread,
          seat_archived_at: archived_at
        })
      end)
      |> then(&{:ok, &1})
    end)
  end

  def list_for(%Prima.Actor{}, _user_id), do: {:error, :cross_tenant}

  @doc """
  Give the thread `id` a new `title`, as `by`, who sits in it; a pair has
  none to give.
  """
  @spec rename(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          {:ok, row()}
          | {:error, :not_found | :not_member | :pair | {:invalid, map()}}
          | refusal()
  def rename(%Prima.Actor{scope: :platform} = actor, id, by, title) when is_binary(id) do
    with :ok <- valid([{:title, title?(title)}, {:by, Prima.PersonId.person?(by)}]) do
      Arca.Repo.owned(actor.instance, "Arca.SharedThreads.rename", fn ->
        transition(id, by, dynamic([t], t.kind == "shared"), [set: [title: title]], fn
          %Thread{kind: "pair"} -> {:error, :pair}
        end)
      end)
    end
  end

  def rename(%Prima.Actor{}, _id, _by, _title), do: {:error, :cross_tenant}

  @doc """
  Archive the thread `id` for `by` alone: their own seat's `archived_at`,
  written through that active seat under the thread's lock. The thread
  goes on for everyone else, open or closed as it stands, and nothing of
  theirs changes: no mark, frame or visit. One archived already keeps the
  time it was archived at. Answers the thread as `get/3` reads it for
  `by`.
  """
  @spec archive(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :not_member} | refusal()
  def archive(%Prima.Actor{scope: :platform} = actor, id, by) when is_binary(id) do
    own_archive(actor, "Arca.SharedThreads.archive", id, by, true)
  end

  def archive(%Prima.Actor{}, _id, _by), do: {:error, :cross_tenant}

  @doc """
  Bring the thread `id` back into `by`'s list: their own seat's
  `archived_at` cleared, as `archive/3` set it. One in their list already
  answers as it stands.
  """
  @spec unarchive(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :not_member} | refusal()
  def unarchive(%Prima.Actor{scope: :platform} = actor, id, by) when is_binary(id) do
    own_archive(actor, "Arca.SharedThreads.unarchive", id, by, false)
  end

  def unarchive(%Prima.Actor{}, _id, _by), do: {:error, :cross_tenant}

  # The caller's own seat archived or brought back, under the thread's
  # lock, in one update of that active seat whose row count is the answer:
  # a removal that committed first leaves none, `:not_member`.
  # arca:unscoped-ok a shared thread is no athanor's; a person's own archive is written through their own seat.
  defp own_archive(actor, name, id, by, archive?) do
    with :ok <- valid([{:by, Prima.PersonId.person?(by)}]) do
      Arca.Repo.owned(actor.instance, name, fn ->
        with %Thread{} = thread <- lock!(id) || {:error, :not_found} do
          seat =
            from(m in SharedThreadMember,
              where: m.thread_id == ^id and m.user_id == ^by and m.status == "active"
            )

          stands =
            if archive?, do: where(seat, [m], is_nil(m.archived_at)), else: seat

          at = if archive?, do: Arca.ServerMetaStorage.now!()

          case Arca.Repo.update_all(stands, set: [archived_at: at]) do
            {1, _} -> {:ok, as_seen(thread, at)}
            {0, _} -> standing(thread, seat)
          end
        end
      end)
    end
  end

  # The seat archived already, read under the same lock: the thread as it
  # stands for them; no seat at all, `:not_member`.
  defp standing(thread, seat) do
    case Arca.Repo.one(select(seat, [m], m.archived_at)) do
      %DateTime{} = at -> {:ok, as_seen(thread, at)}
      nil -> {:error, :not_member}
    end
  end

  @typedoc """
  A canvas version to place as a thread's page: its reference
  (`t:<publisher>/<name>@<version>`), its release `digest`, its stored
  `manifest`, and where its files lie, `segments` read by `source`, the
  placer's athanor actor.
  """
  @type page :: %{
          reference: String.t(),
          digest: String.t(),
          manifest: map(),
          source: Prima.Actor.t(),
          segments: [String.t()]
        }

  @typedoc """
  The turn an Aqua's placement is checked against at its commit: `actor`
  in the person's athanor, the turn `id`, the fence in `attrs`
  (`Arca.TurnStorage.held!/3`) and `verify`, the identity domain's check
  of the turn's stamp (`Sanctum.ExecutionStanding.verify/2`).
  """
  @type turn :: %{
          actor: Prima.Actor.t(),
          id: String.t(),
          attrs: map(),
          verify: (Prima.ExecutionGrant.t() -> :ok | {:error, term()})
        }

  @doc """
  Place `page` as the thread `id`'s page, as `by`, who sits in it, in an
  Aqua's `turn`. In one transaction: the turn is held at its fence with
  its stamp standing; then the thread is locked, `by`'s seat
  read under the lock and the thread held open (`:archived` otherwise);
  the version is copied whole under the thread's page folder
  (`page_dir/2`), its files and then its manifest, before the row names
  it; the row names it (`page_ref`, `page_digest`, `page_by`); and every
  frame of the page before is revoked. A page already named copies
  nothing and changes nothing. Once that commits, whatever else lies under
  the page folder is removed, under the lock again (`clear_pages/2`), so
  a copy a death left half-written, or a page no longer named, goes at
  the next placement and no sweeper runs.

  Answers the thread, the frames revoked as `{user_id, id}` each, and
  whether the row changed (`placed`). A placement with no turn is
  `:not_in_a_turn`: the making's copy is the one without one
  (`place_starter_page/4`).
  """
  @spec set_page(Prima.Actor.t(), String.t(), String.t(), page(), turn() | nil) ::
          {:ok, %{thread: row(), revoked: [{String.t(), String.t()}], placed: boolean()}}
          | {:error,
             :not_found
             | :not_member
             | :archived
             | :superseded
             | :not_open
             | :not_standing
             | :missing_grant
             | :not_in_a_turn
             | {:storage, term()}}
          | refusal()
  def set_page(%Prima.Actor{scope: :platform}, _id, _by, _page, nil),
    do: {:error, :not_in_a_turn}

  def set_page(
        %Prima.Actor{scope: :platform} = actor,
        id,
        by,
        %{reference: reference, digest: digest, manifest: manifest} = page,
        %{} = turn
      )
      when is_binary(id) and is_binary(by) and is_binary(reference) and is_binary(digest) and
             is_map(manifest) do
    place(actor, "Arca.SharedThreads.set_page", id, by, page, fn ->
      turn_stands!(turn)
      placeable(id, by)
    end)
  end

  def set_page(%Prima.Actor{}, _id, _by, _page, _turn), do: {:error, :cross_tenant}

  @doc """
  Place `page` as the thread `id`'s first page at its making, as `by`,
  who made it (`created_by`) and sits in it: the placement of
  `set_page/5` with no turn, held to a thread that names no page under
  its lock, so a page a member placed after the making committed stands
  and this one is refused with `:page_named`. `:not_starter` for anyone
  but the thread's maker. Only the making calls it
  (`Sanctum.SharedThreads.create/3` and `pair/3`), in a transaction of
  its own after the one that made the thread.
  """
  @spec place_starter_page(Prima.Actor.t(), String.t(), String.t(), page()) ::
          {:ok, %{thread: row(), revoked: [{String.t(), String.t()}], placed: boolean()}}
          | {:error,
             :not_found
             | :not_member
             | :not_starter
             | :page_named
             | :archived
             | {:storage, term()}}
          | refusal()
  def place_starter_page(
        %Prima.Actor{scope: :platform} = actor,
        id,
        by,
        %{reference: reference, digest: digest, manifest: manifest} = page
      )
      when is_binary(id) and is_binary(by) and is_binary(reference) and is_binary(digest) and
             is_map(manifest) do
    place(actor, "Arca.SharedThreads.place_starter_page", id, by, page, fn ->
      with {:ok, thread} <- placeable(id, by) do
        cond do
          thread.created_by != by -> {:error, :not_starter}
          not is_nil(thread.page_ref) -> {:error, :page_named}
          true -> {:ok, thread}
        end
      end
    end)
  end

  def place_starter_page(%Prima.Actor{}, _id, _by, _page), do: {:error, :cross_tenant}

  # One placement, in one transaction under the thread's lock: `held`
  # locks the thread and answers it, or the refusal; then the copy, the
  # row and the revocations, and once that committed the clearing.
  # arca:unscoped-ok a shared thread is no athanor's; its page is written under its lock and the placer's seat.
  defp place(actor, name, id, by, %{reference: reference, digest: digest} = page, held) do
    with {:ok, dir} <- digest_dir(digest),
         {:ok, placed} <-
           Arca.Repo.owned(actor.instance, name, fn ->
             with {:ok, thread} <- held.() do
               if thread.page_ref == reference and thread.page_digest == digest do
                 {:ok, %{thread: thread, revoked: [], placed: false}}
               else
                 copy!(actor, page, id, dir)

                 {1, _} =
                   Arca.Repo.update_all(by_id(id),
                     set: [page_ref: reference, page_digest: digest, page_by: by]
                   )

                 revoked =
                   if thread.page_digest,
                     do: revoke_frames!(id, digest: thread.page_digest),
                     else: []

                 {:ok,
                  %{
                    thread: as_seen(Arca.Repo.one!(by_id(id)), thread.seat_archived_at),
                    revoked: revoked,
                    placed: true
                  }}
               end
             end
           end) do
      # The copies no longer named go once the placement committed: a
      # failure here leaves them for the next placement, which clears them.
      _cleared = clear_pages(actor, id)
      {:ok, placed}
    end
  end

  @doc """
  Remove everything under the thread `id`'s page folder but the copy its
  row names, under the thread's lock: a placement's last step
  (`set_page/5`). Answers how many entries it removed.
  """
  @spec clear_pages(Prima.Actor.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, term()} | refusal()
  def clear_pages(%Prima.Actor{scope: :platform} = actor, id) when is_binary(id) do
    Arca.Repo.owned(actor.instance, "Arca.SharedThreads.clear_pages", fn ->
      named =
        case lock!(id) do
          %Thread{page_digest: digest} when is_binary(digest) -> elem(digest_dir(digest), 1)
          _none -> nil
        end

      case Arca.list(actor, page_root(id)) do
        {:ok, entries} ->
          gone = Enum.reject(entries, &(&1 == named))
          {:ok, Enum.count(gone, &(Arca.delete_tree(actor, page_root(id) ++ [&1]) == :ok))}

        {:error, reason} ->
          {:error, {:storage, reason}}
      end
    end)
  end

  def clear_pages(%Prima.Actor{}, _id), do: {:error, :cross_tenant}

  @doc """
  Where the thread's copy of the page whose release digest is `digest`
  lies in global storage: `shared/<thread>/page/<digest's hex>`, holding
  `files/` (the version's files, as its own folder holds them) and
  `manifest.json` (its stored manifest, written last, so a copy without
  it is not whole). `:error` for a digest that is not one.
  """
  @spec page_dir(String.t(), String.t()) :: {:ok, [String.t()]} | :error
  def page_dir(thread_id, digest) when is_binary(thread_id) do
    case digest_dir(digest) do
      {:ok, dir} -> {:ok, page_root(thread_id) ++ [dir]}
      {:error, _} -> :error
    end
  end

  defp page_root(thread_id), do: ["shared", thread_id, "page"]

  defp digest_dir("sha256:" <> hex) when byte_size(hex) == 64 do
    if hex =~ ~r/\A[0-9a-f]{64}\z/,
      do: {:ok, hex},
      else: {:error, {:invalid, %{digest: ["is malformed"]}}}
  end

  defp digest_dir(_digest), do: {:error, {:invalid, %{digest: ["is malformed"]}}}

  # The thread a placement writes: locked, the placer seated in it under
  # that lock, and open.
  defp placeable(id, by) do
    case lock!(id) do
      nil -> {:error, :not_found}
      %Thread{} = thread -> placeable(thread, id, by)
    end
  end

  # The thread as the placer sees it, their own archive read through
  # their seat under the thread's lock.
  defp placeable(thread, id, by) do
    case own_seat(id, by) do
      nil -> {:error, :not_member}
      {_archived_at} when not is_nil(thread.archived_at) -> {:error, :archived}
      {archived_at} -> {:ok, as_seen(thread, archived_at)}
    end
  end

  # An Aqua's placement: its turn held at its fence, the first write of
  # the transaction, and the turn's stamp standing under the identity
  # domain's check, so a turn that ended or whose athanor's standing moved
  # places nothing.
  # arca:db-raise-ok a step inside the caller's transaction.
  defp turn_stands!(%{actor: turn_actor, id: turn_id, attrs: attrs, verify: verify}) do
    _turn =
      Arca.TurnStorage.standing_held!(
        turn_actor,
        turn_id,
        Map.merge(attrs, %{grant: :stored, verify: verify})
      )

    :ok
  end

  # The version copied whole under its page folder, one file at a time,
  # its manifest last, only once its source holds the entry file its
  # manifest names: a source gone, which lists empty, or one without its
  # entry copies nothing. A copy that fails rolls the placement back and
  # leaves what it wrote for the next placement to clear.
  # arca:db-raise-ok a step inside the caller's transaction.
  defp copy!(actor, %{source: source, segments: segments, manifest: manifest}, id, dir) do
    target = page_root(id) ++ [dir]

    with {:ok, leaves} <- Arca.list_recursive(source, segments),
         :ok <- entry_held(manifest, segments, leaves),
         :ok <- copy_each(actor, source, segments, leaves, target ++ ["files"]),
         :ok <- Arca.put(actor, target ++ ["manifest.json"], Jason.encode!(manifest)) do
      :ok
    else
      {:error, reason} -> Arca.Repo.rollback({:storage, reason})
    end
  end

  defp entry_held(%{"tincture" => %{"entry" => entry}}, segments, leaves)
       when is_binary(entry) do
    if (segments ++ String.split(entry, "/")) in leaves,
      do: :ok,
      else: {:error, :no_entry}
  end

  defp entry_held(_manifest, _segments, _leaves), do: {:error, :no_entry}

  defp copy_each(actor, source, segments, leaves, target) do
    Enum.reduce_while(leaves, :ok, fn leaf, :ok ->
      relative = Enum.drop(leaf, length(segments))

      with {:ok, bytes} <- Arca.get(source, leaf),
           :ok <- Arca.put(actor, target ++ relative, bytes) do
        {:cont, :ok}
      else
        {:error, _} = refused -> {:halt, refused}
      end
    end)
  end

  @doc false
  # The close of the thread `thread_id` for everyone in it, inside the
  # caller's transaction under the thread's lock: its `archived_at` set,
  # unless a close set it first; every seat's marks gone, so a closed
  # thread is no pending work for the crew; its open invitations revoked, as
  # is every frame bound to it, and every visit through a share to it, revoked. Answers the frames'
  # owners. The last leave and a denial close a thread; a person's archive
  # never does.
  @spec closed!(String.t()) :: [{String.t(), String.t()}]
  # arca:unscoped-ok a close: the one thread the caller locked, closed by its id.
  # arca:db-raise-ok a step inside the caller's transaction.
  def closed!(thread_id) when is_binary(thread_id) do
    Arca.Repo.update_all(
      where(by_id(thread_id), [t], is_nil(t.archived_at)),
      set: [archived_at: Arca.ServerMetaStorage.now!()]
    )

    :ok = SharedThreadMembers.unmark!(thread_id)
    owners = revoke_frames!(thread_id, [])
    :ok = Arca.Invitations.closed!(thread_id)
    owners
  end

  @doc false
  # Revoke every frame bound to the thread `thread_id`, and every visit
  # through a share to its people, that `filters` name (`user_id:` a
  # person's, `digest:` a page's), inside the caller's transaction under
  # the thread's lock, and answer their owners, read first
  # (`Arca.FrameCredentials.owners/1`). A frame's row is its viewer's, in
  # their own athanor; the thread binds it, or the share it names does. A
  # page replaced ends no visit's right, so `digest:` takes no visit.
  @spec revoke_frames!(String.t(), keyword()) :: [{String.t(), String.t()}]
  # arca:db-raise-ok a step inside the caller's transaction.
  def revoke_frames!(thread_id, filters) when is_binary(thread_id) and is_list(filters) do
    Arca.Repo.Errors.bound!()

    query = framed_by(thread_id, filters)
    owners = Arca.FrameCredentials.owners(query)
    Arca.FrameCredentials.revoke_all(query)
    owners
  end

  @doc false
  # The frames `revoke_frames!/2` would revoke for the same `filters` that
  # are open windows (`Arca.FrameCredentials.open/1`), read and left as
  # they stand: their owners, `{user_id, id}` each.
  @spec frames!(String.t(), keyword()) :: [{String.t(), String.t()}]
  # arca:db-raise-ok a step inside the caller's transaction.
  def frames!(thread_id, filters) when is_binary(thread_id) and is_list(filters) do
    Arca.Repo.Errors.bound!()

    thread_id
    |> framed_by(filters)
    |> Arca.FrameCredentials.open()
    |> Arca.FrameCredentials.owners()
  end

  defp framed_by(thread_id, filters),
    do:
      Enum.reduce(filters, framed(thread_id, Keyword.has_key?(filters, :digest)), fn
        {:user_id, user_id}, query -> where(query, [f], f.user_id == ^user_id)
        {:digest, digest}, query -> where(query, [f], f.version_digest == ^digest)
      end)

  # The frames bound to the thread, and unless a page alone is replaced,
  # the visits through a share to its people: each names the share, a
  # row of the sharer's athanor read by the thread across athanors.
  defp framed(thread_id, true = _page?),
    do: from(f in FrameCredential, where: f.thread == ^thread_id)

  defp framed(thread_id, false = _page?) do
    shares =
      from(s in Share,
        where: s.audience == "thread" and s.thread_id == ^thread_id,
        select: s.id
      )

    from(f in FrameCredential, where: f.thread == ^thread_id or f.share_id in subquery(shares))
  end

  # The thread locked, `by`'s seat in it read under that lock, then one
  # write conditional on `condition`, whose row count is the answer: the
  # row it changed, or, when the locked row did not match, `unchanged`'s
  # answer for that row. No row is `:not_found`; `by` seated nowhere in
  # it is `:not_member`. The lock holds the row as it was read until the
  # transaction ends, so the reads and the write agree on it, and a
  # removal of `by` that committed first is read here.
  # arca:unscoped-ok a shared thread is no athanor's; it is changed by its id.
  defp transition(id, by, condition, changes, unchanged) do
    with %Thread{} = thread <- lock!(id) || {:error, :not_found},
         {archived_at} <- own_seat(id, by) || {:error, :not_member} do
      case Arca.Repo.update_all(from(t in by_id(id), where: ^condition), changes) do
        {1, _} -> {:ok, as_seen(Arca.Repo.one!(by_id(id)), archived_at)}
        {0, _} -> unchanged.(thread)
      end
    end
  end

  # `by`'s active seat in the thread, as its own archive, or nil.
  # arca:unscoped-ok a shared thread is no athanor's; a person's own seat is read by its thread and person.
  defp own_seat(id, by) do
    Arca.Repo.one(
      from(m in SharedThreadMember,
        where: m.thread_id == ^id and m.user_id == ^by and m.status == "active",
        select: {m.archived_at}
      )
    )
  end

  @doc false
  # The thread row, locked against every other writer of it until the
  # caller's transaction ends, or nil: a step inside the transactions of
  # this module, `Arca.SharedThreadMembers` and `Arca.SharedMessages` that
  # change a thread or write a seat, an invitation or a line into it. An
  # athanor's own thread is nil, as a missing one is.
  @spec lock!(String.t()) :: Thread.t() | nil
  # arca:unscoped-ok a shared thread is no athanor's; it is locked by its id.
  # arca:db-raise-ok a step inside the caller's transaction.
  def lock!(id) when is_binary(id) do
    Arca.Repo.Errors.bound!()

    by_id(id) |> Arca.Repo.one()
  end

  # A shared thread or a pair by its id: never an athanor's own thread.
  defp by_id(id), do: from(t in Thread, where: t.id == ^id and is_nil(t.athanor_id))

  defp by_kind(kind), do: from(t in Thread, where: t.kind == ^kind and is_nil(t.athanor_id))

  defp title?(title), do: is_binary(title) and String.trim(title) != ""

  defp valid(checks) do
    errors = for {field, false} <- checks, into: %{}, do: {field, ["is required or malformed"]}
    if map_size(errors) == 0, do: :ok, else: {:error, {:invalid, errors}}
  end

  defp found(nil), do: {:error, :not_found}
  defp found(%Thread{} = thread), do: {:ok, thread}

  defp seen(nil), do: {:error, :not_found}
  defp seen({%Thread{} = thread, archived_at}), do: {:ok, as_seen(thread, archived_at)}

  # A thread as one of its people sees it: its row, with their own
  # archive.
  defp as_seen(%Thread{} = thread, archived_at),
    do: thread |> Arca.Data.project() |> Map.put(:seat_archived_at, archived_at)
end
