# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SharedThreadMembersTest do
  @moduledoc """
  The people of a shared thread: a person seated once and an identifier
  invited once, each only into an open shared thread, never an athanor's
  own, by someone seated there; a new thread's and a new pair's first
  seats, written only in the transaction that made it;
  the invitations an identifier holds turned into that person's seats at
  their sign-in, except where they sit already or the thread is archived;
  an invitation withdrawn and a seat removed,
  whatever the thread's status, and neither once an activation or another
  removal changed the row first (`Arca.SharedThreadMembersRaceTest`); a
  person leaving, which ends a pair or a thread left empty; whether two
  people sit in one active thread, and whom a person sits with in one; a
  seat's read mark, which only rises, and what is unread past it, never a
  person's own message. The people cap is
  `Arca.SharedThreadMembersCapsTest`'s. Every function is the platform's
  and refuses an athanor's actor.
  """

  use ExUnit.Case, async: true

  import Ecto.Query, only: [from: 2]

  alias Arca.{SharedThreadMembers, SharedThreads}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    by = person()
    {:ok, thread} = SharedThreads.create(server(), %{title: "Plans", created_by: by})
    {:ok, by: by, thread: thread}
  end

  defp server, do: Arca.Test.Actor.platform()
  defp person, do: Prima.UUID7.generate_id(Prima.PersonId.prefix())
  defp identifier, do: "per_#{System.unique_integer([:positive])}"

  defp archived!(thread) do
    {:ok, _} = SharedThreads.archive(server(), thread.id, thread.created_by)
    :ok
  end

  defp people(thread) do
    {:ok, people} = SharedThreadMembers.list(server(), thread.id)
    people
  end

  defp posted!(thread, author) do
    {:ok, %{seq: seq}} =
      Arca.SharedMessages.append(server(), thread.id, %{author: author, content: "x"})

    seq
  end

  defp mark!(thread, who) do
    {:ok, people} = SharedThreadMembers.people(server(), thread.id, who)
    [%{read_seq: mark}] = for %{user_id: ^who} = seat <- people, do: seat
    mark
  end

  # An athanor's own thread: a daily thread of the suite's athanor.
  defp own_thread! do
    Arca.Test.Actor.athanor!()
    {:ok, own} = Arca.Test.Days.thread(Arca.Test.Actor.local())
    own
  end

  defp rows_of(thread_id),
    do:
      Arca.Repo.aggregate(
        from(m in Arca.Schemas.SharedThreadMember, where: m.thread_id == ^thread_id),
        :count
      )

  describe "seat/5" do
    test "seats no one a denial took from this CYFR, read under their lock",
         %{by: by, thread: thread} do
      user = Arca.Test.Shares.person!()

      {1, _} =
        Arca.Repo.update_all(from(u in Arca.Schemas.User, where: u.id == ^user.id),
          set: [status: "denied"]
        )

      assert {:error, :denied} = SharedThreadMembers.seat(server(), thread.id, user.id, by)
      assert {:error, :not_found} = SharedThreads.get(server(), thread.id, user.id)
    end

    test "seats a person once", %{by: by, thread: thread} do
      who = person()

      assert {:ok, seat} = SharedThreadMembers.seat(server(), thread.id, who, by)

      assert %{
               thread_id: thread_id,
               user_id: ^who,
               person_identifier: nil,
               status: "active",
               added_by: ^by
             } = seat

      assert thread_id == thread.id
      assert "stm_" <> _ = seat.id

      assert {:ok, [%{user_id: ^by}, ^seat]} =
               SharedThreadMembers.people(server(), thread.id, who)

      assert {:error, :conflict} = SharedThreadMembers.seat(server(), thread.id, who, by)
      assert {:ok, people} = SharedThreadMembers.list(server(), thread.id)
      assert Enum.count(people, &(&1.user_id == who)) == 1
    end

    test "refuses an archived or unknown thread and a seat for someone who is not a person",
         %{by: by, thread: thread} do
      assert {:error, :not_found} = SharedThreadMembers.seat(server(), "sth_nobody", person(), by)

      assert {:error, {:invalid, %{user_id: [_]}}} =
               SharedThreadMembers.seat(server(), thread.id, "system", by)

      :ok = archived!(thread)
      who = person()
      assert {:error, :archived} = SharedThreadMembers.seat(server(), thread.id, who, by)
      assert {:error, :not_found} = SharedThreads.get(server(), thread.id, who)
    end
  end

  describe "seat/5 and invite/4" do
    test "refuse someone adding who is not seated in the thread, writing nothing",
         %{by: by, thread: thread} do
      left = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, left, by)
      {:ok, _} = SharedThreadMembers.remove(server(), thread.id, left, thread.created_by)
      before = people(thread)

      for adder <- [person(), left] do
        assert {:error, :not_member} =
                 SharedThreadMembers.seat(server(), thread.id, person(), adder)

        assert {:error, :not_member} =
                 SharedThreadMembers.invite(server(), thread.id, identifier(), adder)
      end

      assert people(thread) == before
    end

    test "a refusal of the verify: option writes nothing and is answered",
         %{by: by, thread: thread} do
      who = person()
      before = people(thread)

      assert {:error, :issuer_gone} =
               SharedThreadMembers.seat(server(), thread.id, who, by,
                 verify: fn -> {:error, :issuer_gone} end
               )

      assert people(thread) == before
      assert {:error, :not_found} = SharedThreads.get(server(), thread.id, who)

      assert {:ok, %{user_id: ^who}} =
               SharedThreadMembers.seat(server(), thread.id, who, by, verify: fn -> :ok end)
    end

    test "refuse an athanor's own thread as one that is not there, writing nothing",
         %{by: by} do
      own = own_thread!()

      assert {:error, :not_found} = SharedThreadMembers.seat(server(), own.id, person(), by)
      assert {:error, :not_found} = SharedThreadMembers.invite(server(), own.id, identifier(), by)
      assert rows_of(own.id) == 0
    end
  end

  describe "seat!/4" do
    # The step inside a caller's transaction, as a making runs it.
    defp first_seats(thread_id, user_ids, added_by) do
      {:ok, answer} =
        Arca.Repo.transaction(fn ->
          SharedThreadMembers.seat!(thread_id, user_ids, added_by, DateTime.utc_now())
        end)

      answer
    end

    test "seats no one in an athanor's own thread, a thread made before, a closed one or none",
         %{by: by, thread: thread} do
      own = own_thread!()
      {:ok, closed} = SharedThreads.create(server(), %{title: "Closed", created_by: by})
      :ok = archived!(closed)
      before = Arca.Repo.aggregate(Arca.Schemas.SharedThreadMember, :count)

      assert {:error, :not_found} = first_seats(own.id, [person()], by)
      assert {:error, :conflict} = first_seats(thread.id, [person()], by)
      assert {:error, :archived} = first_seats(closed.id, [person()], by)
      assert {:error, :not_found} = first_seats("sth_nobody", [person()], by)

      assert Arca.Repo.aggregate(Arca.Schemas.SharedThreadMember, :count) == before
      assert rows_of(own.id) == 0
      assert [%{user_id: ^by}] = people(thread)
    end

    test "writes a new thread's one first seat and a new pair's two" do
      by = person()
      other = person()
      {:ok, thread} = SharedThreads.create(server(), %{title: "New", created_by: by})

      assert [%{user_id: ^by, status: "active", added_by: ^by}] = people(thread)

      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, other, by)
      {:ok, pair} = SharedThreads.pair(server(), other, by)

      assert Enum.sort([by, other]) ==
               pair |> people() |> Enum.map(& &1.user_id) |> Enum.sort()

      assert Enum.all?(people(pair), &(&1.status == "active" and &1.added_by == other))
    end
  end

  describe "invite/4" do
    test "invites an identifier once, as a row naming no person", %{by: by, thread: thread} do
      id = identifier()

      assert {:ok, invitation} = SharedThreadMembers.invite(server(), thread.id, id, by)

      assert %{person_identifier: ^id, user_id: nil, status: "invited", added_by: ^by} =
               invitation

      assert {:error, :conflict} = SharedThreadMembers.invite(server(), thread.id, id, by)
    end

    test "refuses an archived or unknown thread and an empty identifier",
         %{by: by, thread: thread} do
      assert {:error, :not_found} =
               SharedThreadMembers.invite(server(), "sth_nobody", identifier(), by)

      assert {:error, {:invalid, %{person_identifier: [_]}}} =
               SharedThreadMembers.invite(server(), thread.id, "", by)

      :ok = archived!(thread)

      assert {:error, :archived} =
               SharedThreadMembers.invite(server(), thread.id, identifier(), by)
    end
  end

  describe "activate/3" do
    test "turns an identifier's invitations into the person's seats and names their threads",
         %{by: by, thread: thread} do
      {:ok, other} = SharedThreads.create(server(), %{title: "Trip", created_by: by})
      id = identifier()
      who = person()
      {:ok, _} = SharedThreadMembers.invite(server(), thread.id, id, by)
      {:ok, _} = SharedThreadMembers.invite(server(), other.id, id, by)

      assert {:ok, threads} = SharedThreadMembers.activate(server(), who, id)
      assert threads == Enum.sort([thread.id, other.id])

      for t <- [thread, other] do
        {:ok, people} = SharedThreadMembers.people(server(), t.id, who)

        assert [%{status: "active", person_identifier: nil, added_by: ^by}] =
                 for(%{user_id: ^who} = seat <- people, do: seat)
      end

      assert {:ok, []} = SharedThreadMembers.activate(server(), who, id)

      assert {:error, :not_found} =
               SharedThreadMembers.withdraw(server(), thread.id, id, thread.created_by)

      assert {:ok, %{id: thread_id}} = SharedThreads.get(server(), thread.id, who)
      assert thread_id == thread.id
    end

    test "drops an invitation where the person sits already, and keeps one in an archived thread",
         %{by: by, thread: thread} do
      {:ok, ended} = SharedThreads.create(server(), %{title: "Ended", created_by: by})
      id = identifier()
      who = person()
      {:ok, seat} = SharedThreadMembers.seat(server(), thread.id, who, by)
      {:ok, _} = SharedThreadMembers.invite(server(), thread.id, id, by)
      {:ok, _} = SharedThreadMembers.invite(server(), ended.id, id, by)
      :ok = archived!(ended)

      assert {:ok, []} = SharedThreadMembers.activate(server(), who, id)

      {:ok, people} = SharedThreadMembers.list(server(), thread.id)
      assert Enum.filter(people, &(&1.user_id == who or &1.person_identifier == id)) == [seat]

      {:ok, ended_people} = SharedThreadMembers.list(server(), ended.id)

      assert [%{status: "invited", person_identifier: ^id}] =
               Enum.reject(ended_people, &(&1.user_id == by))
    end

    test "refuses someone who is not a person or an empty identifier" do
      assert {:error, {:invalid, %{user_id: [_]}}} =
               SharedThreadMembers.activate(server(), "system", identifier())

      assert {:error, {:invalid, %{person_identifier: [_]}}} =
               SharedThreadMembers.activate(server(), person(), "")
    end
  end

  describe "withdraw/3 and remove/3" do
    test "withdraw an invitation and remove a seat once each, in an archived thread too",
         %{by: by, thread: thread} do
      id = identifier()
      who = person()
      {:ok, invitation} = SharedThreadMembers.invite(server(), thread.id, id, by)
      {:ok, seat} = SharedThreadMembers.seat(server(), thread.id, who, by)
      :ok = archived!(thread)

      assert {:ok, ^invitation} =
               SharedThreadMembers.withdraw(server(), thread.id, id, thread.created_by)

      assert {:error, :not_found} =
               SharedThreadMembers.withdraw(server(), thread.id, id, thread.created_by)

      assert {:ok, ^seat} =
               SharedThreadMembers.remove(server(), thread.id, who, thread.created_by)

      assert {:error, :not_found} =
               SharedThreadMembers.remove(server(), thread.id, who, thread.created_by)

      assert {:error, :not_found} = SharedThreads.get(server(), thread.id, who)

      assert {:ok, [%{user_id: ^by}]} = SharedThreadMembers.list(server(), thread.id)
    end

    test "withdraw takes no seat and remove takes no invitation", %{by: by, thread: thread} do
      id = identifier()
      {:ok, invitation} = SharedThreadMembers.invite(server(), thread.id, id, by)

      assert {:error, :not_found} =
               SharedThreadMembers.remove(server(), thread.id, id, thread.created_by)

      assert {:error, :not_found} =
               SharedThreadMembers.withdraw(server(), thread.id, by, thread.created_by)

      {:ok, people} = SharedThreadMembers.list(server(), thread.id)
      assert invitation in people
      assert Enum.any?(people, &(&1.user_id == by))
    end
  end

  describe "leave/3" do
    test "removes the seat and leaves a thread others still sit in open",
         %{by: by, thread: thread} do
      who = person()
      {:ok, seat} = SharedThreadMembers.seat(server(), thread.id, who, by)

      assert {:ok, %{seat: ^seat, ended: false}} =
               SharedThreadMembers.leave(server(), thread.id, who)

      assert {:error, :not_found} = SharedThreads.get(server(), thread.id, who)
      assert {:ok, %{archived_at: nil}} = SharedThreads.get(server(), thread.id)
    end

    test "closes the thread its last seat leaves", %{by: by, thread: thread} do
      id = identifier()
      {:ok, invitation} = SharedThreadMembers.invite(server(), thread.id, id, by)

      assert {:ok, %{seat: %{user_id: ^by}, ended: true}} =
               SharedThreadMembers.leave(server(), thread.id, by)

      assert {:ok, %{archived_at: %DateTime{}}} = SharedThreads.get(server(), thread.id)

      # An invitation is no one seated: it stays, in an archived thread.
      assert people(thread) == [invitation]
    end

    test "ends a pair when either of its two leaves", %{by: by, thread: thread} do
      other = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, other, by)
      {:ok, pair} = SharedThreads.pair(server(), by, other)

      assert {:ok, %{seat: %{user_id: ^other}, ended: true}} =
               SharedThreadMembers.leave(server(), pair.id, other)

      assert {:ok, %{archived_at: %DateTime{}}} = SharedThreads.get(server(), pair.id)

      assert [%{user_id: ^by}] = people(pair)
    end

    test "leaves a closed thread closed as it was", %{by: by, thread: thread} do
      :ok = archived!(thread)
      {:ok, %{archived_at: %DateTime{} = closed}} = SharedThreads.get(server(), thread.id)

      assert {:ok, %{seat: %{user_id: ^by}, ended: false}} =
               SharedThreadMembers.leave(server(), thread.id, by)

      assert {:ok, %{archived_at: ^closed}} = SharedThreads.get(server(), thread.id)
      assert people(thread) == []
    end

    test "answers not_found for someone not seated there, writing nothing",
         %{by: by, thread: thread} do
      id = identifier()
      {:ok, _} = SharedThreadMembers.invite(server(), thread.id, id, by)
      before = people(thread)

      for who <- [person(), id] do
        assert {:error, :not_found} = SharedThreadMembers.leave(server(), thread.id, who)
      end

      assert {:error, :not_found} = SharedThreadMembers.leave(server(), "sth_nobody", by)
      assert people(thread) == before
      assert {:ok, %{archived_at: nil}} = SharedThreads.get(server(), thread.id)
    end
  end

  describe "together?/3" do
    test "is true only for two people seated in one active thread", %{by: by, thread: thread} do
      who = person()
      stranger = person()
      id = identifier()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, who, by)
      {:ok, _} = SharedThreadMembers.invite(server(), thread.id, id, by)

      assert {:ok, true} = SharedThreadMembers.together?(server(), by, who)
      assert {:ok, true} = SharedThreadMembers.together?(server(), who, by)
      assert {:ok, false} = SharedThreadMembers.together?(server(), by, stranger)
      assert {:ok, false} = SharedThreadMembers.together?(server(), by, id)

      {:ok, pair} = SharedThreads.pair(server(), by, who)
      :ok = archived!(thread)
      assert {:ok, true} = SharedThreadMembers.together?(server(), who, by)

      {:ok, _} = SharedThreads.archive(server(), pair.id, by)
      assert {:ok, false} = SharedThreadMembers.together?(server(), by, who)
    end
  end

  describe "people_with/2" do
    test "names each person seated with the person in an active thread once, never themself" do
      me = Arca.Test.Shares.person!()

      [alice, bob, gone, archived, elsewhere, left_behind] =
        for _ <- 1..6, do: Arca.Test.Shares.person!()

      {:ok, one} = SharedThreads.create(server(), %{title: "One", created_by: me.id})
      {:ok, two} = SharedThreads.create(server(), %{title: "Two", created_by: me.id})

      for who <- [alice, bob, gone],
          do: {:ok, _} = SharedThreadMembers.seat(server(), one.id, who.id, me.id)

      {:ok, _} = SharedThreadMembers.seat(server(), two.id, alice.id, me.id)
      {:ok, _} = SharedThreadMembers.invite(server(), one.id, identifier(), me.id)
      {:ok, _} = SharedThreadMembers.leave(server(), one.id, gone.id)

      # An archived thread is no place to share.
      {:ok, closed} = SharedThreads.create(server(), %{title: "Closed", created_by: me.id})
      {:ok, _} = SharedThreadMembers.seat(server(), closed.id, archived.id, me.id)
      :ok = archived!(closed)

      # A thread the person does not sit in, and one they left.
      {:ok, theirs} = SharedThreads.create(server(), %{title: "Theirs", created_by: elsewhere.id})
      {:ok, _} = SharedThreadMembers.seat(server(), theirs.id, left_behind.id, elsewhere.id)
      {:ok, _} = SharedThreadMembers.seat(server(), theirs.id, me.id, elsewhere.id)
      {:ok, _} = SharedThreadMembers.leave(server(), theirs.id, me.id)

      assert {:ok, people} = SharedThreadMembers.people_with(server(), me.id)

      assert Enum.sort_by(people, & &1.user_id) ==
               Enum.sort_by(
                 for(
                   who <- [alice, bob],
                   do: %{user_id: who.id, display_name: who.display_name, email: who.email}
                 ),
                 & &1.user_id
               )

      assert {:ok, [%{user_id: me_id}]} = SharedThreadMembers.people_with(server(), elsewhere.id)
      assert me_id == left_behind.id
      assert {:ok, []} = SharedThreadMembers.people_with(server(), person())
    end
  end

  describe "mark_read/4 and unread/2" do
    test "the mark only rises, and only at an active seat", %{by: by, thread: thread} do
      assert mark!(thread, by) == 0
      assert {:ok, :moved} = SharedThreadMembers.mark_read(server(), thread.id, by, 3)
      assert {:ok, :unchanged} = SharedThreadMembers.mark_read(server(), thread.id, by, 3)
      assert {:ok, :unchanged} = SharedThreadMembers.mark_read(server(), thread.id, by, 1)
      assert mark!(thread, by) == 3
      assert {:ok, :moved} = SharedThreadMembers.mark_read(server(), thread.id, by, 4)
      assert mark!(thread, by) == 4

      id = identifier()
      {:ok, _} = SharedThreadMembers.invite(server(), thread.id, id, by)

      for {thread_id, who} <- [{thread.id, person()}, {"sth_nobody", by}] do
        assert {:error, :not_found} =
                 SharedThreadMembers.mark_read(server(), thread_id, who, 1)
      end

      assert {:error, {:invalid, %{seq: _}}} =
               SharedThreadMembers.mark_read(server(), thread.id, by, -1)

      assert [%{status: "invited", read_seq: 0}] =
               for(%{status: "invited"} = row <- people(thread), do: row)
    end

    test "counts what someone else wrote past each seat's mark, never a person's own",
         %{by: by, thread: thread} do
      who = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, who, by)
      {:ok, other} = SharedThreads.create(server(), %{title: "Other", created_by: who})

      unread = fn seats ->
        {:ok, rows} = SharedThreadMembers.unread(server(), seats)
        rows |> Enum.map(&{&1.thread_id, &1.user_id, &1.unread}) |> Enum.sort()
      end

      assert unread.(thread_id: thread.id) == Enum.sort([{thread.id, by, 0}, {thread.id, who, 0}])
      assert unread.(thread_id: other.id) == [{other.id, who, 0}]

      posted!(thread, by)
      posted!(thread, who)
      seq = posted!(thread, by)
      posted!(other, who)

      assert unread.(thread_id: thread.id) == Enum.sort([{thread.id, by, 1}, {thread.id, who, 2}])
      assert unread.(thread_id: other.id) == [{other.id, who, 0}]

      {:ok, :moved} = SharedThreadMembers.mark_read(server(), thread.id, who, seq)
      posted!(thread, who)
      assert unread.(thread_id: thread.id) == Enum.sort([{thread.id, by, 2}, {thread.id, who, 0}])

      posted!(thread, by)
      assert unread.(thread_id: thread.id) == Enum.sort([{thread.id, by, 2}, {thread.id, who, 1}])

      # An invitation is no seat and has nothing unread; a thread that is
      # not there has no seat.
      {:ok, _} = SharedThreadMembers.invite(server(), thread.id, identifier(), by)
      assert length(unread.(thread_id: thread.id)) == 2
      assert unread.(thread_id: "sth_nobody") == []
    end
  end

  describe "list/2" do
    test "names the thread's seats and invitations, oldest first", %{by: by, thread: thread} do
      who = person()
      id = identifier()
      {:ok, seat} = SharedThreadMembers.seat(server(), thread.id, who, by)
      {:ok, invitation} = SharedThreadMembers.invite(server(), thread.id, id, by)

      assert {:ok, [%{user_id: ^by}, ^seat, ^invitation]} =
               SharedThreadMembers.list(server(), thread.id)

      assert {:ok, []} = SharedThreadMembers.list(server(), "sth_nobody")
    end
  end

  test "an athanor's actor reaches no function", %{by: by, thread: thread} do
    actor = Arca.Test.Actor.in_athanor("ath_stm_#{System.unique_integer([:positive])}")
    id = identifier()

    for call <- [
          fn -> SharedThreadMembers.seat(actor, thread.id, person(), by) end,
          fn -> SharedThreadMembers.invite(actor, thread.id, id, by) end,
          fn -> SharedThreadMembers.activate(actor, person(), id) end,
          fn -> SharedThreadMembers.withdraw(actor, thread.id, id, thread.created_by) end,
          fn -> SharedThreadMembers.remove(actor, thread.id, by, thread.created_by) end,
          fn -> SharedThreadMembers.leave(actor, thread.id, by) end,
          fn -> SharedThreadMembers.people(actor, thread.id, by) end,
          fn -> SharedThreadMembers.together?(actor, by, by) end,
          fn -> SharedThreadMembers.people_with(actor, by) end,
          fn -> SharedThreadMembers.list(actor, thread.id) end,
          fn -> SharedThreadMembers.mark_read(actor, thread.id, by, 1) end,
          fn -> SharedThreadMembers.unread(actor, thread_id: thread.id) end
        ] do
      assert {:error, :cross_tenant} = call.()
    end

    assert {:ok, [%{user_id: ^by, read_seq: 0}]} = SharedThreadMembers.list(server(), thread.id)
  end
end

defmodule Arca.SharedThreadMembersCapsTest do
  @moduledoc """
  The people cap of a shared thread, `max_people_per_thread`: its seats
  and its invitations both count, and a seat or an invitation past it is
  refused, writing nothing. The suite's cap port admits everything
  (`Arca.Test.Caps`), so these cases install one of their own that holds
  the ceiling a case names; sync, because the port is one process-wide
  term, put back after each case.
  """

  use ExUnit.Case, async: false

  alias Arca.{SharedThreadMembers, SharedThreads}

  defmodule Ceilings do
    @moduledoc false
    # The cap port these cases install: the ceiling the calling process
    # put for a key, counted as `Sanctum.Tenancy.Caps` counts it; no
    # ceiling otherwise.
    @behaviour Prima.Caps

    def put(key, cap), do: Process.put({__MODULE__, key}, cap)

    @impl Prima.Caps
    def check_counted(%Prima.Actor{}, key, count) do
      case Process.get({__MODULE__, key}) do
        nil ->
          :ok

        cap ->
          {:ok, held} = count.()
          if held < cap, do: :ok, else: {:error, {:limit_reached, key, cap}}
      end
    end

    @impl Prima.Caps
    def check_storage(%Prima.Actor{}, _incoming), do: :ok
  end

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    installed = Prima.Caps.impl!()
    on_exit(fn -> Prima.Caps.install!(installed) end)
    Prima.Caps.install!(Ceilings)
    :ok
  end

  defp server, do: Arca.Test.Actor.platform()
  defp person, do: Prima.UUID7.generate_id(Prima.PersonId.prefix())
  defp identifier, do: "per_#{System.unique_integer([:positive])}"

  test "counts a thread's seats and invitations, and refuses one more past the cap" do
    by = person()
    {:ok, thread} = SharedThreads.create(server(), %{title: "Plans", created_by: by})
    Ceilings.put(:max_people_per_thread, 3)

    {:ok, _} = SharedThreadMembers.seat(server(), thread.id, person(), by)
    id = identifier()
    {:ok, _} = SharedThreadMembers.invite(server(), thread.id, id, by)
    {:ok, before} = SharedThreadMembers.list(server(), thread.id)

    assert {:error, {:limit_reached, :max_people_per_thread, 3}} =
             SharedThreadMembers.seat(server(), thread.id, person(), by)

    assert {:error, {:limit_reached, :max_people_per_thread, 3}} =
             SharedThreadMembers.invite(server(), thread.id, identifier(), by)

    assert {:ok, ^before} = SharedThreadMembers.list(server(), thread.id)

    # A withdrawn invitation frees its place.
    {:ok, _} = SharedThreadMembers.withdraw(server(), thread.id, id, thread.created_by)
    assert {:ok, _} = SharedThreadMembers.seat(server(), thread.id, person(), by)
  end
end
