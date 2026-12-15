# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SharedThreadMembers do
  @moduledoc """
  The people of a shared thread or a pair, rows of `thread_members`
  (`Arca.Schemas.SharedThreadMember`): a person's seat (`active`, naming
  `user_id`), or an invitation held for a person identifier (`invited`,
  naming `person_identifier`) until that person signs in here and
  `activate/3` turns it into their seat. Only a shared thread or a pair
  has them: an athanor's own thread is its athanor's, and no seat or
  invitation is written into one. A thread holds one seat per person and
  one invitation per identifier, which the baseline's partial unique
  indexes keep. Who may seat, invite, withdraw or remove someone is
  `Sanctum.SharedThreads`'.

  ## The first argument

  Every function matches `scope: :platform` and refuses any other actor
  with `{:error, :cross_tenant}`: a shared thread is no athanor's.

  ## Writes

  A seat or an invitation widens who reads a thread, so every write runs
  under this server's slot (`Arca.Repo.owned/3`; `:not_owner` once a
  successor holds it). A write that seats a person locks that person's row
  first and the thread after it, the order a person's standing
  transitions take (`Arca.SecurityTransitions`), so a seat never lands
  beside a transition holding the person. A seat or an invitation is
  written only into an open shared thread, by someone seated there, and while
  the thread's people, its invitations included, stay under
  `max_people_per_thread` (`Prima.Caps.check_counted/3`), each read under
  the thread's lock. Every write to a thread's people takes the
  thread's lock before anything else of the thread is read, so a
  removal that commits first is read by the seat, the invitation or the
  message waiting on it. Withdrawing and removing are a person's act:
  they take the one acting and read their seat under the lock, and are
  admitted whether the thread is open or closed, each one delete under the
  predicate that names its row, whose row count is its answer: a
  withdrawal finds no invitation an activation already made a seat, and of
  two removals of one seat one answers it and the other `:not_found`. A
  pair gains and loses no one: its two seats are written at its birth, it
  has no leave (`:pair`), and only a denial of one of its two ends it.

  A seat carries its person's read mark (`read_seq`), which `mark_read/4`
  only raises, and `unread/2` counts the lines past it.

  A seat also carries its person's switch (`tell_aqua`, `tell_aqua/4`)
  and the marks a send leaves on each seat whose switch is on
  (`told_seq`, `told_revision`, `mark!/2`), which the crew's nudge takes
  (`take_marks!/2`) and a seat's end deletes with its row, and its
  person's own archive of the thread (`archived_at`,
  `Arca.SharedThreads.archive/3`). Every end of a seat revokes its
  person's frames bound to the thread, and their visits through a share
  to it, in its own transaction (`Arca.SharedThreads.revoke_frames!/2`),
  and a thread the last leave closes drops every seat's marks and revokes
  every frame bound to it and every visit through a share to it
  (`Arca.SharedThreads.closed!/1`).

  ## Reads before a seat

  A read by a caller reads through their active seat in the same
  statement (`people/3`), or under the thread's lock after reading it
  (`Arca.SharedThreads.lock!/1`). These hold no caller's seat, each
  within its bound (the seat rule's listed exceptions), and each over
  `threads` holds `athanor_id IS NULL`:

    * The making's first seats: `seat!/4`, called by
      `Arca.SharedThreads.create/2` and `pair/3` alone, writes the
      making's people, one for a thread and two for a pair, in one insert,
      only into a thread its making inserted in the same transaction: the
      thread, read under its lock, must be a shared thread or a pair, open
      and holding no row here. Only that transaction sees such a thread.
    * A leave's cleanup: the one thread the leave locked, read for any
      seat left, and closed when none is.
    * A withdrawal's cleanup: whether any thread still holds an
      invitation for the withdrawn identifier (`invited?/2`), a yes or no
      that decides whether the door's request it raised goes with it
      (`Sanctum.Door.Store.take_back/3`) and reaches no caller.
    * The announcements' reads, after a change already committed under
      its caller's seat: `list/2` (who is seated, to tell them) and
      `unread/2` by `thread_id:`. Nothing they read reaches a caller.
    * A person's invitations at sign-in, by their own identifier:
      activated (`activate/3`) or withdrawn from every thread
      (`withdraw_identifier/2`).
    * The crew's read of marked seats (`marked_athanors/1`): the
      athanors whose owner holds a marked active seat, bound to those
      seats; and an athanor's own owner's seats (`marked/1`,
      `take_marks!/2`), read by the athanor it owns.

  A row crosses as a plain map (`Arca.Data`). A refusal is `:not_found`,
  `:archived` (the thread is closed), `:conflict` (the person is seated
  already, or the identifier invited already), `:not_member` (the one
  acting sits nowhere in the thread), `:denied` (the person a seat names
  no longer stands here), `:pair`, a cap's
  `{:limit_reached, key, cap}` or `{:cap_unverifiable, key}` (a row the
  thread already holds is `:conflict` first, since it takes no place), the
  `verify:` option's own refusal,
  `{:invalid, %{field => [message]}}`, `:cross_tenant`, `:not_owner`,
  `:database_error` or `:instance_closed`.
  """

  import Ecto.Query

  alias Arca.Schemas.{Athanor, Message, SharedThreadMember, Thread, User}
  alias Arca.SharedThreads

  @typedoc "A seat or an invitation, as a plain map."
  @type row :: map()

  @type refusal :: {:error, :cross_tenant | :not_owner | :database_error | :instance_closed}

  @seated "(thread_id, user_id) WHERE status = 'active'"
  @invited "(thread_id, person_identifier) WHERE status = 'invited'"

  @doc """
  Seat the person `user_id` in the thread, added by `added_by`, who sits
  there. `verify:` is a zero-arity closure run under the thread's lock,
  after every check the module doc names and before the row: `:ok`, or
  `{:error, reason}`, which writes nothing and is answered (an
  invitation's redemption reads its issuer's standing there).
  """
  @spec seat(Prima.Actor.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, row()}
          | {:error, :not_found | :archived | :conflict | {:invalid, map()} | term()}
          | refusal()
  def seat(actor, thread_id, user_id, added_by, opts \\ [])

  def seat(%Prima.Actor{scope: :platform} = actor, thread_id, user_id, added_by, opts)
      when is_binary(thread_id) and is_list(opts) do
    verify = Keyword.get(Keyword.validate!(opts, [:verify]), :verify, fn -> :ok end)

    with :ok <- valid(user_id: person?(user_id), added_by: person?(added_by)) do
      Arca.Repo.owned(actor.instance, "Arca.SharedThreadMembers.seat", fn ->
        hold_people!([user_id])

        with :ok <- not_denied(user_id) do
          add(actor, thread_id, @seated, verify, %{
            user_id: user_id,
            status: "active",
            added_by: added_by
          })
        end
      end)
    end
  end

  def seat(%Prima.Actor{}, _thread_id, _user_id, _added_by, _opts), do: {:error, :cross_tenant}

  @doc """
  Invite the person `identifier` names (`per_…`) into the thread, added by
  `added_by`: an invitation no person holds until they sign in here.
  """
  @spec invite(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          {:ok, row()}
          | {:error, :not_found | :archived | :conflict | {:invalid, map()}}
          | refusal()
  def invite(%Prima.Actor{scope: :platform} = actor, thread_id, identifier, added_by)
      when is_binary(thread_id) do
    with :ok <- valid(person_identifier: present?(identifier), added_by: person?(added_by)) do
      Arca.Repo.owned(actor.instance, "Arca.SharedThreadMembers.invite", fn ->
        add(actor, thread_id, @invited, fn -> :ok end, %{
          person_identifier: identifier,
          status: "invited",
          added_by: added_by
        })
      end)
    end
  end

  def invite(%Prima.Actor{}, _thread_id, _identifier, _added_by), do: {:error, :cross_tenant}

  # The row, written into the thread under its lock while the module
  # doc's checks hold, each read under that lock; a row the index already
  # holds leaves the insert a no-op. Only an open shared thread takes one:
  # an athanor's own thread answers as a missing one does.
  # arca:unscoped-ok a shared thread is no athanor's; its row is written by its thread.
  defp add(actor, thread_id, target, verify, fields) do
    with {:ok, %Thread{}} <- open_thread(thread_id),
         :ok <- seated(thread_id, fields.added_by),
         :ok <- not_held(thread_id, fields),
         :ok <- people_cap(actor, thread_id),
         :ok <- verify.() do
      row =
        Map.merge(fields, %{
          id: Prima.UUID7.generate_id("stm"),
          thread_id: thread_id,
          created_at: Arca.ServerMetaStorage.now!()
        })

      case Arca.Repo.insert_all(SharedThreadMember, [row],
             on_conflict: :nothing,
             conflict_target: {:unsafe_fragment, target}
           ) do
        {1, _} -> {:ok, Arca.Repo.get!(SharedThreadMember, row.id)}
        {0, _} -> {:error, :conflict}
      end
    end
  end

  defp open_thread(thread_id) do
    case SharedThreads.lock!(thread_id) do
      nil -> {:error, :not_found}
      %Thread{archived_at: %DateTime{}} -> {:error, :archived}
      %Thread{kind: "pair"} -> {:error, :pair}
      %Thread{kind: "shared"} = thread -> {:ok, thread}
    end
  end

  # A seat or an invitation the thread already holds is answered
  # `:conflict` before anything is counted, read under its lock: it takes
  # no new place, so the cap does not refuse it.
  # arca:unscoped-ok a shared thread is no athanor's; its row is read by its thread and key.
  defp not_held(thread_id, %{status: "active", user_id: user_id}),
    do: if(Arca.Repo.exists?(seat_of(thread_id, user_id)), do: {:error, :conflict}, else: :ok)

  defp not_held(thread_id, %{status: "invited", person_identifier: identifier}) do
    held =
      from(m in SharedThreadMember,
        where:
          m.thread_id == ^thread_id and m.person_identifier == ^identifier and
            m.status == "invited"
      )

    if Arca.Repo.exists?(held), do: {:error, :conflict}, else: :ok
  end

  # The person a seat names stands here, read under their lock, which a
  # denial takes first: a denial that committed first refuses the seat.
  # arca:unscoped-ok a person is no athanor's; their standing is read by their id.
  defp not_denied(user_id) do
    denied = from(u in User, where: u.id == ^user_id and u.status != "active")
    if Arca.Repo.exists?(denied), do: {:error, :denied}, else: :ok
  end

  # The one adding or removing sits in the thread, read under its lock.
  defp seated(thread_id, user_id),
    do: if(seated?(thread_id, user_id), do: :ok, else: {:error, :not_member})

  @doc false
  # Whether `user_id` sits in the thread, read inside the caller's
  # transaction after it locked the thread: the seat a write by them
  # stands on (`Arca.SharedThreads`).
  @spec seated?(String.t(), String.t()) :: boolean()
  # arca:unscoped-ok a shared thread is no athanor's; a seat is read by its thread and person.
  # arca:db-raise-ok a step inside the caller's transaction.
  def seated?(thread_id, user_id) when is_binary(thread_id) and is_binary(user_id) do
    Arca.Repo.Errors.bound!()

    Arca.Repo.exists?(seat_of(thread_id, user_id))
  end

  def seated?(_thread_id, _user_id), do: false

  # Every row the thread has handed out, its invitations included, since
  # an invitation is a seat someone will take: counted under the thread's
  # lock, so two writes cannot both take its last place.
  # arca:unscoped-ok a shared thread is no athanor's; its rows are counted by its id.
  defp people_cap(actor, thread_id) do
    Prima.Caps.check_counted(actor, :max_people_per_thread, fn ->
      {:ok,
       Arca.Repo.one(
         from(m in SharedThreadMember, where: m.thread_id == ^thread_id, select: count(m.id))
       )}
    end)
  end

  @doc """
  Turn every invitation held for `identifier` in an open thread into the
  person `user_id`'s seat, and answer those threads' ids, sorted. An
  invitation to a thread the person already sits in is dropped; one to a
  closed thread stays an invitation. The person is locked first and the
  invitations' threads after, in id order.
  """
  @spec activate(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, {:invalid, map()}} | refusal()
  # arca:unscoped-ok invitations are keyed by identifier, activated in every thread that holds one.
  def activate(%Prima.Actor{scope: :platform} = actor, user_id, identifier) do
    with :ok <- valid(user_id: person?(user_id), person_identifier: present?(identifier)) do
      invited =
        from(m in SharedThreadMember,
          where: m.person_identifier == ^identifier and m.status == "invited"
        )

      Arca.Repo.owned(actor.instance, "Arca.SharedThreadMembers.activate", fn ->
        hold_people!([user_id])
        open = lock_open_threads(invited)

        seated =
          from(m in SharedThreadMember,
            where: m.user_id == ^user_id and m.status == "active",
            select: m.thread_id
          )

        Arca.Repo.delete_all(where(invited, [m], m.thread_id in subquery(seated)))

        {_count, ids} =
          Arca.Repo.update_all(
            from(m in invited, where: m.thread_id in ^open, select: m.thread_id),
            set: [user_id: user_id, person_identifier: nil, status: "active"]
          )

        {:ok, Enum.sort(ids || [])}
      end)
    end
  end

  def activate(%Prima.Actor{}, _user_id, _identifier), do: {:error, :cross_tenant}

  # The open threads the invitations name, locked in id order.
  # arca:unscoped-ok a sign-in's invitations: these are locked by the invitations naming them.
  defp lock_open_threads(invited) do
    from(t in Thread,
      where:
        t.id in subquery(select(invited, [m], m.thread_id)) and is_nil(t.archived_at) and
          is_nil(t.athanor_id),
      order_by: [asc: t.id],
      select: t.id
    )
    |> Arca.Repo.all()
  end

  @doc """
  Withdraw the invitation `identifier` holds in the thread, as `by`, who
  sits there, and answer it.
  """
  @spec withdraw(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :not_member | :pair} | refusal()
  def withdraw(%Prima.Actor{scope: :platform} = actor, thread_id, identifier, by)
      when is_binary(thread_id) and is_binary(identifier) and is_binary(by) do
    Arca.Repo.owned(actor.instance, "Arca.SharedThreadMembers.withdraw", fn ->
      with :ok <- held_by(thread_id, by) do
        drop(
          from(m in SharedThreadMember,
            where:
              m.thread_id == ^thread_id and m.person_identifier == ^identifier and
                m.status == "invited"
          )
        )
      end
    end)
  end

  def withdraw(%Prima.Actor{}, _thread_id, _identifier, _by), do: {:error, :cross_tenant}

  @doc "Whether any thread holds an invitation for `identifier`."
  @spec invited?(Prima.Actor.t(), String.t()) :: {:ok, boolean()} | refusal()
  # arca:unscoped-ok invitations are keyed by identifier: whether one stands in any thread.
  def invited?(%Prima.Actor{scope: :platform} = actor, identifier) when is_binary(identifier) do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedThreadMembers.invited?", fn ->
      {:ok,
       Arca.Repo.exists?(
         from(m in SharedThreadMember,
           where: m.person_identifier == ^identifier and m.status == "invited"
         )
       )}
    end)
  end

  def invited?(%Prima.Actor{}, _identifier), do: {:error, :cross_tenant}

  @doc """
  Withdraw every invitation `identifier` holds, in every thread, and
  answer the threads that held one, sorted: what the door's deny of that
  identifier owes them, since a seat must not outlive the eject. The
  threads are locked in id order first, as every write to a thread's
  people takes its thread's lock, so an activation racing it is read or
  waits. Narrowing who reads a thread, it needs no slot.
  """
  @spec withdraw_identifier(Prima.Actor.t(), String.t()) :: {:ok, [String.t()]} | refusal()
  # arca:unscoped-ok invitations are keyed by identifier, withdrawn from every thread that holds one.
  def withdraw_identifier(%Prima.Actor{scope: :platform} = actor, identifier)
      when is_binary(identifier) and identifier != "" do
    invited =
      from(m in SharedThreadMember,
        where: m.person_identifier == ^identifier and m.status == "invited"
      )

    Arca.Repo.Errors.on_file(actor, "Arca.SharedThreadMembers.withdraw_identifier", fn ->
      Arca.Repo.locking_transaction(fn ->
        from(t in Thread,
          where: t.id in subquery(select(invited, [m], m.thread_id)) and is_nil(t.athanor_id),
          order_by: [asc: t.id],
          select: t.id
        )
        |> Arca.Repo.all()

        {_count, ids} = Arca.Repo.delete_all(select(invited, [m], m.thread_id))
        ids |> Enum.uniq() |> Enum.sort()
      end)
    end)
  end

  def withdraw_identifier(%Prima.Actor{}, _identifier), do: {:error, :cross_tenant}

  # The thread locked, then `by`'s seat in it read under that lock: the
  # first step of every write that removes someone from a thread, so it
  # and a removal of `by` decide in one order. A pair loses no one but by
  # its end.
  defp held_by(thread_id, by) do
    case SharedThreads.lock!(thread_id) do
      nil -> {:error, :not_found}
      %Thread{kind: "pair"} -> {:error, :pair}
      %Thread{} -> seated(thread_id, by)
    end
  end

  @doc """
  What the person `user_id` leaving the thread would take, read before
  they are asked: whether they are its last seat, so leaving closes it
  (`last`), and how many open windows of theirs bound to it, frames and
  visits through a share, it ends (`windows`). `:not_found` when they sit
  there no longer, `:pair` for a pair, which has no leave.
  """
  @spec leaving(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, %{last: boolean(), windows: non_neg_integer()}}
          | {:error, :not_found | :pair}
          | refusal()
  def leaving(%Prima.Actor{scope: :platform} = actor, thread_id, user_id)
      when is_binary(thread_id) and is_binary(user_id) do
    Arca.Repo.owned(actor.instance, "Arca.SharedThreadMembers.leaving", fn ->
      case SharedThreads.lock!(thread_id) do
        nil ->
          {:error, :not_found}

        %Thread{kind: "pair"} ->
          if seated?(thread_id, user_id), do: {:error, :pair}, else: {:error, :not_found}

        %Thread{} = thread ->
          if seated?(thread_id, user_id),
            do:
              {:ok,
               %{
                 last: last?(thread, user_id),
                 windows: length(SharedThreads.frames!(thread_id, user_id: user_id))
               }},
            else: {:error, :not_found}
      end
    end)
  end

  def leaving(%Prima.Actor{}, _thread_id, _user_id), do: {:error, :cross_tenant}

  @doc """
  The person `user_id` leaves the thread: their seat removed under the
  thread's lock, with their frames bound to the thread revoked, then the
  thread closed when no one is left seated in it (`Arca.SharedThreads.closed!/1`).
  `last` is what they were shown (`leaving/3`): whether they were its
  last seat. Read again under the lock, a thread where that moved since
  is `{:error, :moved}`, so a leave never closes a thread the person was
  told goes on, nor the reverse. Answers the seat, whether the thread
  ended and the frames it revoked, `{user_id, id}` each, read before the
  revocation (`Arca.FrameCredentials.owners/1`); `:not_found` when they
  sit there no longer, and `:pair` for a pair, which has no leave: one of
  its two puts it away by their own archive. Each refusal writes nothing.
  """
  @spec leave(Prima.Actor.t(), String.t(), String.t(), boolean()) ::
          {:ok, %{seat: row(), ended: boolean(), revoked: [{String.t(), String.t()}]}}
          | {:error, :not_found | :pair | :moved}
          | refusal()
  def leave(%Prima.Actor{scope: :platform} = actor, thread_id, user_id, last)
      when is_binary(thread_id) and is_binary(user_id) and is_boolean(last) do
    Arca.Repo.owned(actor.instance, "Arca.SharedThreadMembers.leave", fn ->
      case SharedThreads.lock!(thread_id) do
        nil ->
          {:error, :not_found}

        %Thread{kind: "pair"} ->
          if seated?(thread_id, user_id), do: {:error, :pair}, else: {:error, :not_found}

        %Thread{} = thread ->
          cond do
            not seated?(thread_id, user_id) ->
              {:error, :not_found}

            last?(thread, user_id) != last ->
              {:error, :moved}

            true ->
              # The last seat's leave ends the thread: `last` was read
              # under this lock, and nothing seats anyone while it holds.
              with {:ok, seat} <- drop(seat_of(thread_id, user_id)) do
                theirs = SharedThreads.revoke_frames!(thread_id, user_id: user_id)
                all = if last, do: SharedThreads.closed!(thread_id), else: []
                {:ok, %{seat: seat, ended: last, revoked: Enum.sort(theirs ++ all)}}
              end
          end
      end
    end)
  end

  def leave(%Prima.Actor{}, _thread_id, _user_id, _last), do: {:error, :cross_tenant}

  # Whether `user_id`, seated in the open thread, is the last seated
  # there, so their leave ends it, read under the lock the leave and its
  # read take.
  # arca:unscoped-ok a leave's own read: the one thread it locked, read by its id.
  defp last?(%Thread{archived_at: nil, id: id}, user_id) do
    not Arca.Repo.exists?(
      from(m in SharedThreadMember,
        where: m.thread_id == ^id and m.status == "active" and m.user_id != ^user_id
      )
    )
  end

  defp last?(%Thread{}, _user_id), do: false

  @doc """
  Remove the person `user_id`'s seat from the thread, as `by`, who sits
  there, with that person's frames bound to the thread revoked in the same
  transaction, and answer the seat as `by` reads it (`as_read_by/2`) and
  those frames, `{user_id, id}` each: the thread locked first, so a seat,
  an invitation or a message waiting on the lock reads the removal.
  """
  @spec remove(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          {:ok, %{seat: row(), revoked: [{String.t(), String.t()}]}}
          | {:error, :not_found | :not_member | :pair}
          | refusal()
  def remove(%Prima.Actor{scope: :platform} = actor, thread_id, user_id, by)
      when is_binary(thread_id) and is_binary(user_id) and is_binary(by) do
    Arca.Repo.owned(actor.instance, "Arca.SharedThreadMembers.remove", fn ->
      with :ok <- held_by(thread_id, by),
           {:ok, seat} <- drop(seat_of(thread_id, user_id)) do
        {:ok,
         %{
           seat: as_read_by(seat, by),
           revoked: SharedThreads.revoke_frames!(thread_id, user_id: user_id)
         }}
      end
    end)
  end

  def remove(%Prima.Actor{}, _thread_id, _user_id, _by), do: {:error, :cross_tenant}

  # One delete of the row `query` names, under the predicate that names
  # it: its row count is the answer. A row an activation or another
  # removal changed or deleted first no longer matches, so it is answered
  # `:not_found` and left as it stands. The thread's indexes let at most
  # one row match.
  # arca:unscoped-ok a shared thread is no athanor's; the row is deleted by its thread and key.
  defp drop(query) do
    case Arca.Repo.delete_all(select(query, [m], m)) do
      {1, [row]} -> {:ok, row}
      {0, _} -> {:error, :not_found}
    end
  end

  @doc """
  Whether the people `user_a` and `user_b` are both seated in one open
  thread: what a file offer asks of two people (`Arca.FileOffers`), here
  for the sentence it answers, and again inside the offer's transaction
  (`together!/2`), where it decides.
  """
  @spec together?(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, boolean()} | {:error, :cross_tenant | :database_error | :instance_closed}
  def together?(%Prima.Actor{scope: :platform} = actor, user_a, user_b)
      when is_binary(user_a) and is_binary(user_b) do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedThreadMembers.together?", fn ->
      {:ok, together!(user_a, user_b)}
    end)
  end

  def together?(%Prima.Actor{}, _user_a, _user_b), do: {:error, :cross_tenant}

  @doc """
  The people `user_id` sits with in an open thread: everyone holding an
  active seat in an open thread where `user_id` holds one too, as
  `%{user_id, display_name, email}` from their users row, each once and
  never `user_id` themself, in no particular order. An invitation is no
  seat and a closed thread is no place to share, on either side.
  `together?/3` asks the same rule of one pair.
  """
  @spec people_with(Prima.Actor.t(), String.t()) ::
          {:ok, [%{user_id: String.t(), display_name: String.t() | nil, email: String.t() | nil}]}
          | {:error, :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok a shared thread is no athanor's; every row is reached through the
  # person's own active seat, so nothing of a thread they do not sit in is read.
  def people_with(%Prima.Actor{scope: :platform} = actor, user_id) when is_binary(user_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedThreadMembers.people_with", fn ->
      {:ok,
       Arca.Repo.all(
         from(u in User,
           where:
             u.id != ^user_id and
               u.id in subquery(
                 from(mine in SharedThreadMember,
                   join: t in Thread,
                   on: t.id == mine.thread_id,
                   join: m in SharedThreadMember,
                   on: m.thread_id == t.id,
                   where:
                     mine.user_id == ^user_id and mine.status == "active" and
                       is_nil(t.archived_at) and m.status == "active",
                   select: m.user_id
                 )
               ),
           select: %{user_id: u.id, display_name: u.display_name, email: u.email}
         )
       )}
    end)
  end

  def people_with(%Prima.Actor{}, _user_id), do: {:error, :cross_tenant}

  @doc false
  # Every open thread `user_a` and `user_b` both sit in, locked in id
  # order inside the caller's transaction, after it locked the two people:
  # a file offer's (`Arca.FileOffers`), before their seats are read again,
  # so a removal, a leave or a denial of either seat, each of which takes
  # the thread's lock, waits for the offer or is read by it.
  @spec lock_shared!(String.t(), String.t()) :: [String.t()]
  # arca:unscoped-ok a shared thread is no athanor's; two people's threads are locked by their seats.
  # arca:db-raise-ok a step inside the caller's transaction.
  def lock_shared!(user_a, user_b) when is_binary(user_a) and is_binary(user_b) do
    Arca.Repo.Errors.bound!()

    seated = fn user_id ->
      from(m in SharedThreadMember,
        where: m.user_id == ^user_id and m.status == "active",
        select: m.thread_id
      )
    end

    from(t in Thread,
      where:
        is_nil(t.archived_at) and t.id in subquery(seated.(user_a)) and
          t.id in subquery(seated.(user_b)),
      order_by: [asc: t.id],
      select: t.id
    )
    |> Arca.Repo.all()
  end

  @doc false
  # `together?/3` inside the caller's transaction: a file offer's, after
  # it locked the two people and the threads they share (`lock_shared!/2`).
  @spec together!(String.t(), String.t()) :: boolean()
  # arca:unscoped-ok a shared thread is no athanor's; two people's seats are read by their ids.
  # arca:db-raise-ok a step inside the caller's transaction.
  def together!(user_a, user_b) when is_binary(user_a) and is_binary(user_b) do
    Arca.Repo.Errors.bound!()

    Arca.Repo.exists?(
      from(a in SharedThreadMember,
        join: b in SharedThreadMember,
        on: b.thread_id == a.thread_id,
        join: t in Thread,
        on: t.id == a.thread_id,
        where:
          a.user_id == ^user_a and a.status == "active" and b.user_id == ^user_b and
            b.status == "active" and is_nil(t.archived_at)
      )
    )
  end

  @doc """
  Raise the person `user_id`'s read mark in the thread to `seq`: one
  update of their active seat under `read_seq < seq`, so the mark only
  rises and of two marks the higher stands. `{:ok, :moved}` when it rose,
  `{:ok, :unchanged}` when it stood at `seq` or past it, and `:not_found`
  with no active seat. It moves no one's place in the thread, so it takes
  no lock of it.
  """
  @spec mark_read(Prima.Actor.t(), String.t(), String.t(), non_neg_integer()) ::
          {:ok, :moved | :unchanged} | {:error, :not_found | {:invalid, map()}} | refusal()
  # arca:unscoped-ok a shared thread is no athanor's; a seat's mark is written by its thread and person.
  def mark_read(%Prima.Actor{scope: :platform} = actor, thread_id, user_id, seq)
      when is_binary(thread_id) and is_binary(user_id) do
    with :ok <- valid(seq: is_integer(seq) and seq >= 0) do
      Arca.Repo.owned(actor.instance, "Arca.SharedThreadMembers.mark_read", fn ->
        seat = seat_of(thread_id, user_id)

        case Arca.Repo.update_all(where(seat, [m], m.read_seq < ^seq), set: [read_seq: seq]) do
          {1, _} -> {:ok, :moved}
          {0, _} -> if Arca.Repo.exists?(seat), do: {:ok, :unchanged}, else: {:error, :not_found}
        end
      end)
    end
  end

  def mark_read(%Prima.Actor{}, _thread_id, _user_id, _seq), do: {:error, :cross_tenant}

  @doc """
  What is unread at each active seat of the thread `thread_id:` names, in
  one query, as `%{thread_id, user_id, unread}`: the number of the
  thread's lines past the seat's read mark that someone else wrote, a
  person's own line never unread to them. An announcement's read, after a
  change already committed under its caller's seat (the moduledoc).
  """
  @spec unread(Prima.Actor.t(), thread_id: String.t()) ::
          {:ok, [%{thread_id: String.t(), user_id: String.t(), unread: non_neg_integer()}]}
          | {:error, :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok an announcement's read: a shared thread's seats are read by its id.
  def unread(%Prima.Actor{scope: :platform} = actor, thread_id: thread_id)
      when is_binary(thread_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedThreadMembers.unread", fn ->
      {:ok,
       Arca.Repo.all(
         from(m in SharedThreadMember,
           left_join: s in Message,
           on:
             s.thread_id == m.thread_id and s.kind == "text" and s.seq > m.read_seq and
               s.author != m.user_id,
           where: m.thread_id == ^thread_id and m.status == "active",
           group_by: [m.thread_id, m.user_id],
           select: %{thread_id: m.thread_id, user_id: m.user_id, unread: count(s.id)}
         )
       )}
    end)
  end

  def unread(%Prima.Actor{}, _thread), do: {:error, :cross_tenant}

  @doc """
  The thread's seats and invitations, oldest first, read through
  `user_id`'s active seat in it in the same statement: `{:ok, []}` when
  they hold none, so a removal that committed first shows them no one.
  A seat's archive, switch and marks are its own person's: every other
  row answers them unset (`archived_at: nil`, `tell_aqua: false`,
  `told_seq: nil`, `told_revision: nil`).
  """
  @spec people(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, [row()]} | {:error, :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok a shared thread is no athanor's; its people are read through the reader's own seat.
  def people(%Prima.Actor{scope: :platform} = actor, thread_id, user_id)
      when is_binary(thread_id) and is_binary(user_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedThreadMembers.people", fn ->
      {:ok,
       Arca.Repo.all(
         from(m in SharedThreadMember,
           join: mine in SharedThreadMember,
           on:
             mine.thread_id == m.thread_id and mine.user_id == ^user_id and
               mine.status == "active",
           where: m.thread_id == ^thread_id,
           order_by: [asc: m.created_at, asc: m.id]
         )
       )
       |> Enum.map(&as_read_by(&1, user_id))}
    end)
    |> Arca.Data.project()
  end

  def people(%Prima.Actor{}, _thread_id, _user_id), do: {:error, :cross_tenant}

  @doc false
  # A seat as `reader` reads it (`people/3`, `remove/4`,
  # `Arca.SharedThreads.list_for/2`): its archive, its switch and its
  # Aqua's marks are its own person's alone, so another's answers them
  # unset. The platform's reads of another seat's switch and marks keep
  # paths of their own: `mark!/2`, `marked/1`, `marked_athanors/1` and
  # `take_marks!/2`.
  @spec as_read_by(SharedThreadMember.t(), String.t()) :: SharedThreadMember.t()
  def as_read_by(%SharedThreadMember{user_id: reader} = seat, reader), do: seat

  def as_read_by(%SharedThreadMember{} = seat, _reader),
    do: %{seat | archived_at: nil, tell_aqua: false, told_seq: nil, told_revision: nil}

  @doc """
  The thread's seats and invitations, oldest first, by its id alone: an
  announcement's read of who is seated, after a change already committed
  under its caller's seat (the moduledoc). A caller's read is `people/3`.
  """
  @spec list(Prima.Actor.t(), String.t()) ::
          {:ok, [row()]} | {:error, :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok an announcement's read: a shared thread's people are read by its id.
  def list(%Prima.Actor{scope: :platform} = actor, thread_id) when is_binary(thread_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedThreadMembers.list", fn ->
      {:ok,
       Arca.Repo.all(
         from(m in SharedThreadMember,
           where: m.thread_id == ^thread_id,
           order_by: [asc: m.created_at, asc: m.id]
         )
       )}
    end)
    |> Arca.Data.project()
  end

  def list(%Prima.Actor{}, _thread_id), do: {:error, :cross_tenant}

  @doc false
  # The making's first seats, `user_ids` added by `added_by`, in one
  # insert inside the caller's transaction, which locked the people and
  # inserted the thread: `Arca.SharedThreads.create/2`'s one and
  # `pair/3`'s two. Refused, writing nothing, unless the thread, read
  # under its lock, is an open shared thread or pair holding no row here
  # (`:not_found` for an athanor's own thread or none, `:archived` for a
  # closed one, `:conflict` for one already peopled): only the transaction
  # that inserted a thread sees it so, since a thread commits with its
  # first seats and one whose seats all end closes in that ending's own
  # transaction.
  @spec seat!(String.t(), [String.t(), ...], String.t(), DateTime.t()) ::
          :ok | {:error, :not_found | :archived | :conflict}
  # arca:unscoped-ok the making: a thread's first seats, written by its id into the thread it made.
  # arca:db-raise-ok a step inside the caller's transaction.
  def seat!(thread_id, [_ | _] = user_ids, added_by, %DateTime{} = now)
      when is_binary(thread_id) do
    Arca.Repo.Errors.bound!()

    case SharedThreads.lock!(thread_id) do
      %Thread{kind: kind, archived_at: nil} when kind in ["shared", "pair"] ->
        if Arca.Repo.exists?(from(m in SharedThreadMember, where: m.thread_id == ^thread_id)),
          do: {:error, :conflict},
          else: first_seats(thread_id, user_ids, added_by, now)

      %Thread{} ->
        {:error, :archived}

      nil ->
        {:error, :not_found}
    end
  end

  defp first_seats(thread_id, user_ids, added_by, now) do
    rows =
      for user_id <- user_ids do
        %{
          id: Prima.UUID7.generate_id("stm"),
          thread_id: thread_id,
          user_id: user_id,
          status: "active",
          added_by: added_by,
          created_at: now
        }
      end

    {count, _} = Arca.Repo.insert_all(SharedThreadMember, rows)
    ^count = length(rows)
    :ok
  end

  @doc false
  # The people a write seats, locked in id order inside the caller's
  # transaction: the first lock of the standing order. A person with no
  # row has nothing to hold.
  @spec hold_people!([String.t()]) :: :ok
  # arca:unscoped-ok a person is no athanor's; people are locked by their own ids.
  # arca:db-raise-ok a step inside the caller's transaction.
  def hold_people!(user_ids) when is_list(user_ids) do
    Arca.Repo.Errors.bound!()

    from(u in User, where: u.id in ^user_ids, order_by: [asc: u.id], select: u.id)
    |> Arca.Repo.all()

    :ok
  end

  @doc """
  Set the person `user_id`'s own switch in the thread, under its lock and
  through their active seat: whether their Aqua is told of a change to
  the thread's state, whoever made it, their own among them
  (`tell_aqua`). Turning it off clears the seat's marks. Answers the
  seat; `:not_found` with no seat there, writing nothing.
  """
  @spec tell_aqua(Prima.Actor.t(), String.t(), String.t(), boolean()) ::
          {:ok, row()} | {:error, :not_found | {:invalid, map()}} | refusal()
  # arca:unscoped-ok a shared thread is no athanor's; a seat's switch is written through its own seat.
  def tell_aqua(%Prima.Actor{scope: :platform} = actor, thread_id, user_id, on)
      when is_binary(thread_id) and is_binary(user_id) do
    with :ok <- valid(on: is_boolean(on)) do
      Arca.Repo.owned(actor.instance, "Arca.SharedThreadMembers.tell_aqua", fn ->
        SharedThreads.lock!(thread_id)
        marks = if on, do: [], else: [told_seq: nil, told_revision: nil]

        case Arca.Repo.update_all(select(seat_of(thread_id, user_id), [m], m),
               set: [tell_aqua: on] ++ marks
             ) do
          {1, [seat]} -> {:ok, seat}
          {0, _} -> {:error, :not_found}
        end
      end)
    end
  end

  def tell_aqua(%Prima.Actor{}, _thread_id, _user_id, _on), do: {:error, :cross_tenant}

  @doc false
  # A send's marks (decisions.md §20), inside the caller's transaction
  # under the thread's lock: each active seat whose `tell_aqua` is on and
  # whose marks are null takes `seq` and `revision`, whoever sent, the
  # sender's own seat among them. A seat marked already keeps the marks
  # its pending nudge opened at.
  @spec mark!(String.t(), %{seq: non_neg_integer(), revision: non_neg_integer()}) :: :ok
  # arca:unscoped-ok a send's marks: the seats of the one thread the caller locked.
  # arca:db-raise-ok a step inside the caller's transaction.
  def mark!(thread_id, %{seq: seq, revision: revision})
      when is_binary(thread_id) and is_integer(seq) and seq >= 0 and
             is_integer(revision) and revision >= 0 do
    Arca.Repo.Errors.bound!()

    from(m in SharedThreadMember,
      where:
        m.thread_id == ^thread_id and m.status == "active" and is_nil(m.told_seq) and
          m.tell_aqua
    )
    |> Arca.Repo.update_all(set: [told_seq: seq, told_revision: revision])

    :ok
  end

  @doc false
  # A close's marks, inside the closing transaction under the thread's
  # lock: every seat's go, so a closed thread holds no pending nudge for
  # the crew to find, and a reopened one begins with none.
  @spec unmark!(String.t()) :: :ok
  # arca:unscoped-ok a close's marks: the seats of the one thread the caller locked.
  # arca:db-raise-ok a step inside the caller's transaction.
  def unmark!(thread_id) when is_binary(thread_id) do
    Arca.Repo.Errors.bound!()

    from(m in SharedThreadMember, where: m.thread_id == ^thread_id and not is_nil(m.told_seq))
    |> Arca.Repo.update_all(set: [told_seq: nil, told_revision: nil])

    :ok
  end

  @doc """
  The athanors whose owner holds a marked seat, in id order: one read
  across `instance`'s CYFR, which the crew's tick asks beside its pending
  records (`Aqua.Crew`). Bound: marked active seats alone, each joined to
  the athanor its person owns.
  """
  @spec marked_athanors(Prima.Instance.t()) ::
          {:ok, [String.t()]} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok the crew's read spans every athanor; each one is then
  # read and acted on under its own actor.
  def marked_athanors(%Prima.Instance{} = instance) do
    Arca.Repo.Errors.on_file(instance, "Arca.SharedThreadMembers.marked_athanors", fn ->
      {:ok,
       Arca.Repo.all(
         from(a in Athanor,
           join: m in SharedThreadMember,
           on: m.user_id == a.owner_user_id,
           where: m.status == "active" and not is_nil(m.told_seq),
           distinct: true,
           select: a.id,
           order_by: a.id
         )
       )}
    end)
  end

  @doc """
  The marked seats of the person who owns the actor's athanor, each as
  `%{thread_id, told_seq, told_revision}`, in thread order: what the
  crew's drain of that athanor lands (`Aqua.Crew`).
  """
  @spec marked(Prima.Actor.t()) ::
          {:ok,
           [
             %{
               thread_id: String.t(),
               told_seq: non_neg_integer(),
               told_revision: non_neg_integer()
             }
           ]}
          | {:error, :no_athanor | :database_error | :instance_closed}
  # arca:unscoped-ok a shared thread is no athanor's; the athanor's owner's own seats are read.
  def marked(%Prima.Actor{athanor_id: athanor_id} = actor)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.SharedThreadMembers.marked", fn ->
      {:ok,
       Arca.Repo.all(
         from(m in SharedThreadMember,
           join: a in Athanor,
           on: a.owner_user_id == m.user_id,
           where: a.id == ^athanor_id and m.status == "active" and not is_nil(m.told_seq),
           order_by: m.thread_id,
           select: %{thread_id: m.thread_id, told_seq: m.told_seq, told_revision: m.told_revision}
         )
       )}
    end)
  end

  def marked(%Prima.Actor{}), do: {:error, :no_athanor}

  @doc false
  # The marks of the seat the actor's athanor's owner holds in the thread,
  # taken inside the caller's transaction under the thread's lock: its
  # switch and marks answered and the marks cleared, or `:none` when no
  # active seat stands, writing nothing.
  @spec take_marks!(Prima.Actor.t(), String.t()) ::
          %{
            tell_aqua: boolean(),
            told_seq: non_neg_integer() | nil,
            told_revision: non_neg_integer() | nil
          }
          | :none
  # arca:unscoped-ok a shared thread is no athanor's; the athanor's owner's own seat is read and cleared.
  # arca:db-raise-ok a step inside the caller's transaction.
  def take_marks!(%Prima.Actor{athanor_id: athanor_id}, thread_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(thread_id) do
    Arca.Repo.Errors.bound!()
    SharedThreads.lock!(thread_id)

    owned =
      from(m in SharedThreadMember,
        join: a in Athanor,
        on: a.owner_user_id == m.user_id,
        where: a.id == ^athanor_id and m.thread_id == ^thread_id and m.status == "active"
      )

    case Arca.Repo.one(owned) do
      nil ->
        :none

      %SharedThreadMember{id: id} = seat ->
        from(m in SharedThreadMember, where: m.id == ^id)
        |> Arca.Repo.update_all(set: [told_seq: nil, told_revision: nil])

        Map.take(seat, [:tell_aqua, :told_seq, :told_revision])
    end
  end

  defp seat_of(thread_id, user_id) do
    from(m in SharedThreadMember,
      where: m.thread_id == ^thread_id and m.user_id == ^user_id and m.status == "active"
    )
  end

  defp person?(id), do: Prima.PersonId.person?(id)
  defp present?(value), do: is_binary(value) and value != ""

  defp valid(checks) do
    errors = for {field, false} <- checks, into: %{}, do: {field, ["is required or malformed"]}
    if map_size(errors) == 0, do: :ok, else: {:error, {:invalid, errors}}
  end
end
