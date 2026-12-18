# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SharedThreadsTest do
  @moduledoc """
  Shared threads: a thread of people made with its first seat, found by its
  id and through a reader's seat, listed by the people seated in it with
  its people and what is unread, renamed, archived by one of its people
  for themselves alone and brought back, and closed for everyone only by
  the store's close; and a pair
  of two people, made once and found by either of them, which two callers
  asking at once cannot both make (`Arca.SharedThreadsRaceTest`). The caps
  on threads and pairs are `Arca.SharedThreadsCapsTest`'s. Every function
  is the platform's and refuses an athanor's actor.
  """

  use ExUnit.Case, async: true

  import Ecto.Query, only: [from: 2]

  alias Arca.{SharedMessages, SharedThreadMembers, SharedThreads}
  alias Arca.Schemas.{FrameCredential, SharedThreadMember, Thread}
  alias Arca.Test.SharedThreads, as: Close

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  defp server, do: Arca.Test.Actor.platform()
  # A person admitted here: a pair is made only of two (`Arca.Users.admitted!/1`).
  # Admitted at the door, as a sign-in leaves them: what a pair asks.
  defp person, do: Arca.Test.Shares.person!().id |> Arca.Test.People.admit!()

  defp thread!(title \\ "Plans") do
    by = person()
    {:ok, thread} = SharedThreads.create(server(), %{title: title, created_by: by})
    {thread, by}
  end

  # A thread of people that `people` sit in together, made by someone else,
  # so their own counts are untouched: what a pair asks of its two.
  defp together!(people) do
    host = person()
    {:ok, thread} = SharedThreads.create(server(), %{title: "Shared", created_by: host})
    for who <- people, do: {:ok, _} = SharedThreadMembers.seat(server(), thread.id, who, host)
    thread
  end

  describe "create/2" do
    test "makes an open titled thread of no athanor and seats its maker" do
      by = person()

      assert {:ok, thread} = SharedThreads.create(server(), %{title: "Plans", created_by: by})

      assert %{
               kind: "shared",
               title: "Plans",
               pair_of: nil,
               athanor_id: nil,
               created_by: ^by,
               archived_at: nil,
               seat_archived_at: nil,
               last_message_at: nil
             } = thread

      assert "sth_" <> _ = thread.id
      assert {:ok, ^thread} = SharedThreads.get(server(), thread.id, by)

      assert {:ok, [%{user_id: ^by, status: "active", added_by: ^by}]} =
               SharedThreadMembers.list(server(), thread.id)
    end

    test "refuses a missing title or a maker who is not a person, writing nothing" do
      before = Arca.Repo.aggregate(Thread, :count)

      assert {:error, {:invalid, %{title: [_]}}} =
               SharedThreads.create(server(), %{title: "  ", created_by: person()})

      assert {:error, {:invalid, %{title: [_], created_by: [_]}}} =
               SharedThreads.create(server(), %{created_by: "webhook:x"})

      assert Arca.Repo.aggregate(Thread, :count) == before
    end
  end

  describe "get/2" do
    test "answers not_found for an id no thread holds" do
      assert {:error, :not_found} = SharedThreads.get(server(), "sth_nobody")
    end
  end

  describe "get/3" do
    test "answers the thread through the reader's seat, with their own archive, and not_found to anyone not seated" do
      {thread, by} = thread!()
      removed = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, removed, by)
      {:ok, _} = SharedThreadMembers.remove(server(), thread.id, removed, by)

      assert {:ok, ^thread} = SharedThreads.get(server(), thread.id, by)
      assert thread.seat_archived_at == nil

      for who <- [person(), removed] do
        assert {:error, :not_found} = SharedThreads.get(server(), thread.id, who)
      end

      assert {:error, :not_found} = SharedThreads.get(server(), "sth_nobody", by)
    end
  end

  describe "pair/3" do
    test "makes an untitled pair of the two people, seated, and either of them finds it again" do
      [a, b] = Enum.sort([person(), person()])
      together!([a, b])

      assert {:ok, {:made, pair}} = SharedThreads.pair(server(), b, a)

      assert %{kind: "pair", title: nil, archived_at: nil, created_by: ^b} = pair
      assert pair.pair_of == a <> ":" <> b

      {:ok, seats} = SharedThreadMembers.list(server(), pair.id)
      assert Enum.sort(Enum.map(seats, & &1.user_id)) == [a, b]
      assert Enum.all?(seats, &(&1.status == "active" and &1.added_by == b))

      assert {:ok, {:found, ^pair}} = SharedThreads.pair(server(), a, b)
      assert {:ok, {:found, ^pair}} = SharedThreads.pair(server(), b, a)
      assert active_pairs(pair.pair_of) == 1
    end

    # Two people have one pair for good: a removal closes it and takes the
    # removed one's seat; once both are admitted again, asking opens the
    # same pair, its lines as they were.
    test "opens the two's closed pair again once both are admitted, its lines as they were, " <>
           "the one who left seated anew with them read, and writes no second" do
      [a, b] = [person(), person()]
      {:ok, {:made, pair}} = SharedThreads.pair(server(), a, b)
      {:ok, _} = SharedMessages.append(server(), pair.id, %{author: a, content: "before"})
      {:ok, _} = SharedMessages.append(server(), pair.id, %{author: b, content: "and back"})

      {:ok, allow} = Arca.Doors.find(server(), "identifier", identifier(b))
      :ok = Arca.Doors.delete(server(), allow.id)
      {:ok, _} = Arca.SecurityTransitions.remove_user(server(), b, slot: :none)
      assert %{archived_at: %DateTime{}} = Arca.Repo.get!(Thread, pair.id)

      # While one of them is out it stays closed.
      assert {:error, :not_admitted} = SharedThreads.pair(server(), a, b)
      assert %{archived_at: %DateTime{}} = Arca.Repo.get!(Thread, pair.id)

      Arca.Test.People.admit!(b)
      assert {:ok, {:found, %{id: id, archived_at: nil}}} = SharedThreads.pair(server(), a, b)
      assert id == pair.id
      assert {:ok, {:found, %{id: ^id}}} = SharedThreads.pair(server(), b, a)
      assert pairs(pair.pair_of) == 1

      {:ok, seats} = SharedThreadMembers.list(server(), id)

      assert Enum.sort(for(%{status: "active", user_id: who} <- seats, do: who)) ==
               Enum.sort([a, b])

      last =
        Arca.Repo.one(
          from(m in Arca.Schemas.Message, where: m.thread_id == ^id, select: max(m.seq))
        )

      assert [%{read_seq: ^last}] = for(%{user_id: ^b} = seat <- seats, do: seat)

      assert ["before", "and back"] ==
               Arca.Repo.all(
                 from(m in Arca.Schemas.Message,
                   where: m.thread_id == ^id,
                   order_by: m.seq,
                   select: m.content
                 )
               )
    end

    test "of several closed pairs the two hold from before, opens the one spoken in last, " <>
           "both seated, and leaves the others closed" do
      [a, b] = [person(), person()]
      {:ok, {:made, spoken}} = SharedThreads.pair(server(), a, b)
      {:ok, _} = SharedMessages.append(server(), spoken.id, %{author: a, content: "hi"})
      Close.close!(spoken.id)
      %{last_message_at: at} = Arca.Repo.get!(Thread, spoken.id)

      [older, later, silent] =
        for last <- [DateTime.add(at, -3600), DateTime.add(at, 3600), nil] do
          closed_pair!(spoken.pair_of, a, last)
        end

      assert {:ok, {:found, %{id: ^later, archived_at: nil}}} = SharedThreads.pair(server(), b, a)

      {:ok, seats} = SharedThreadMembers.list(server(), later)

      assert Enum.sort(for(%{status: "active", user_id: who} <- seats, do: who)) ==
               Enum.sort([a, b])

      for closed <- [spoken.id, older, silent],
          do: assert(%{archived_at: %DateTime{}} = Arca.Repo.get!(Thread, closed))

      assert pairs(spoken.pair_of) == 4
    end

    # Who may start a pair with whom: two people admitted here, whether or
    # not they sit together anywhere; never an id no person holds or a
    # person denied here, whose standing is read in the pair's transaction.
    test "is found or made for two admitted people who share no thread, and for no one " <>
           "without a row or denied here" do
      [a, b, denied] = [person(), person(), person()]

      assert {:ok, {:made, pair}} = SharedThreads.pair(server(), a, b)
      assert active_pairs(pair.pair_of) == 1

      ghost = Prima.UUID7.generate_id(Prima.PersonId.prefix())
      assert {:error, :not_admitted} = SharedThreads.pair(server(), a, ghost)

      {1, _} =
        Arca.Repo.update_all(from(u in Arca.Schemas.User, where: u.id == ^denied),
          set: [status: "denied"]
        )

      assert {:error, :not_admitted} = SharedThreads.pair(server(), a, denied)
      assert {:error, :not_admitted} = SharedThreads.pair(server(), denied, a)
      assert active_pairs(Enum.join(Enum.sort([a, denied]), ":")) == 0
    end

    test "refuses one person twice or someone who is not a person" do
      a = person()

      assert {:error, {:invalid, %{people: [_]}}} = SharedThreads.pair(server(), a, a)
      assert {:error, {:invalid, %{people: [_]}}} = SharedThreads.pair(server(), a, "system")
    end
  end

  describe "list_for/2" do
    test "names the threads a person sits in, closed ones too, the latest message first" do
      {quiet, by} = thread!("Quiet")
      {:ok, busy} = SharedThreads.create(server(), %{title: "Busy", created_by: by})
      {:ok, ended} = SharedThreads.create(server(), %{title: "Ended", created_by: by})
      Close.close!(ended.id)
      {:ok, _} = SharedMessages.append(server(), busy.id, %{author: by, content: "hi"})

      {_other, _other_by} = thread!("Not theirs")

      assert {:ok, threads} = SharedThreads.list_for(server(), by)
      assert hd(threads).id == busy.id
      assert Enum.sort(Enum.map(threads, & &1.id)) == Enum.sort([quiet.id, busy.id, ended.id])

      {:ok, _} = SharedThreadMembers.remove(server(), quiet.id, by, quiet.created_by)
      {:ok, threads} = SharedThreads.list_for(server(), by)
      refute quiet.id in Enum.map(threads, & &1.id)
    end

    test "carries each thread's people, oldest first, and what someone else wrote past the reader's mark" do
      {thread, by} = thread!()
      {quiet, _} = thread!("Quiet")
      who = person()
      {:ok, seat} = SharedThreadMembers.seat(server(), thread.id, who, by)
      {:ok, _} = SharedThreadMembers.seat(server(), quiet.id, who, quiet.created_by)

      for {author, content} <- [{by, "a"}, {who, "b"}, {who, "c"}],
          do:
            {:ok, _} =
              SharedMessages.append(server(), thread.id, %{author: author, content: content})

      assert {:ok, [listed]} = SharedThreads.list_for(server(), by)
      assert %{id: thread_id, unread: 2, people: [%{user_id: ^by}, ^seat]} = listed
      assert thread_id == thread.id

      {:ok, threads} = SharedThreads.list_for(server(), who)
      assert [{thread.id, 1}, {quiet.id, 0}] == Enum.map(threads, &{&1.id, &1.unread})

      assert {:ok, []} = SharedThreads.list_for(server(), person())
    end
  end

  describe "rename/3" do
    test "gives a thread of people a new title" do
      {thread, _} = thread!()

      assert {:ok, %{title: "Trip"}} =
               SharedThreads.rename(server(), thread.id, thread.created_by, "Trip")

      assert {:ok, %{title: "Trip"}} = SharedThreads.get(server(), thread.id)
    end

    test "refuses a pair, an unknown thread and an empty title" do
      [a, b] = [person(), person()]
      together!([a, b])
      {:ok, {:made, pair}} = SharedThreads.pair(server(), a, b)
      {thread, _} = thread!()

      assert {:error, :pair} = SharedThreads.rename(server(), pair.id, pair.created_by, "Trip")
      assert {:error, :not_found} = SharedThreads.rename(server(), "sth_nobody", person(), "Trip")

      assert {:error, {:invalid, %{title: [_]}}} =
               SharedThreads.rename(server(), thread.id, thread.created_by, "")

      assert {:ok, %{title: nil}} = SharedThreads.get(server(), pair.id)
    end
  end

  describe "archive/3 and unarchive/3" do
    test "archive the thread for its archiver alone and bring it back, each once" do
      {thread, by} = thread!()
      other = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, other, by)

      assert {:ok, archived} = SharedThreads.archive(server(), thread.id, by)
      assert %{archived_at: nil, seat_archived_at: %DateTime{} = at} = archived

      # Archived again it keeps its time.
      assert {:ok, %{seat_archived_at: ^at}} = SharedThreads.archive(server(), thread.id, by)

      # The thread stays open for everyone, and only the archiver's seat
      # holds it, as each one's own read and list show.
      assert {:ok, %{archived_at: nil}} = SharedThreads.get(server(), thread.id)
      assert {:ok, %{seat_archived_at: ^at}} = SharedThreads.get(server(), thread.id, by)
      assert {:ok, %{seat_archived_at: nil}} = SharedThreads.get(server(), thread.id, other)
      assert {:ok, [%{seat_archived_at: ^at}]} = SharedThreads.list_for(server(), by)
      assert {:ok, [%{seat_archived_at: nil}]} = SharedThreads.list_for(server(), other)
      assert seat_archive(thread.id, by) == at
      assert seat_archive(thread.id, other) == nil

      assert {:ok, %{archived_at: nil, seat_archived_at: nil}} =
               SharedThreads.unarchive(server(), thread.id, by)

      assert {:ok, %{seat_archived_at: nil}} = SharedThreads.unarchive(server(), thread.id, by)
      assert seat_archive(thread.id, by) == nil
    end

    test "a member's archive of a pair leaves it open for the other, and an unknown thread is not found" do
      [a, b] = [person(), person()]
      together!([a, b])
      {:ok, {:made, pair}} = SharedThreads.pair(server(), a, b)

      assert {:ok, %{seat_archived_at: %DateTime{}}} = SharedThreads.archive(server(), pair.id, a)
      assert {:ok, %{archived_at: nil}} = SharedThreads.get(server(), pair.id)
      assert {:ok, %{seat_archived_at: nil}} = SharedThreads.get(server(), pair.id, b)
      assert {:ok, {:found, %{id: found}}} = SharedThreads.pair(server(), b, a)
      assert found == pair.id

      assert {:ok, %{seat_archived_at: nil}} = SharedThreads.unarchive(server(), pair.id, a)
      assert {:error, :not_found} = SharedThreads.archive(server(), "sth_nobody", person())
      assert {:error, :not_found} = SharedThreads.unarchive(server(), "sth_nobody", person())
    end

    test "a seat's archive is read by its own person alone, never through another's people or list" do
      {thread, by} = thread!()
      other = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, other, by)
      {:ok, %{seat_archived_at: at}} = SharedThreads.archive(server(), thread.id, by)

      {:ok, people} = SharedThreadMembers.people(server(), thread.id, other)
      {:ok, [%{people: listed}]} = SharedThreads.list_for(server(), other)

      for rows <- [people, listed] do
        assert [%{user_id: ^by, archived_at: nil}, %{user_id: ^other, archived_at: nil}] = rows
      end

      {:ok, people} = SharedThreadMembers.people(server(), thread.id, by)
      {:ok, [%{people: listed}]} = SharedThreads.list_for(server(), by)

      for rows <- [people, listed] do
        assert [%{user_id: ^by, archived_at: ^at}, %{user_id: ^other, archived_at: nil}] = rows
      end
    end
  end

  # A seat's own archive, as the store holds it.
  defp seat_archive(thread_id, user_id) do
    Arca.Repo.one(
      from(m in SharedThreadMember,
        where: m.thread_id == ^thread_id and m.user_id == ^user_id and m.status == "active",
        select: m.archived_at
      )
    )
  end

  test "an athanor's actor reaches no function" do
    {thread, by} = thread!()
    actor = Arca.Test.Actor.in_athanor("ath_sth_#{System.unique_integer([:positive])}")

    for call <- [
          fn -> SharedThreads.create(actor, %{title: "x", created_by: by}) end,
          fn -> SharedThreads.pair(actor, by, person()) end,
          fn -> SharedThreads.get(actor, thread.id) end,
          fn -> SharedThreads.get(actor, thread.id, by) end,
          fn -> SharedThreads.list_for(actor, by) end,
          fn -> SharedThreads.rename(actor, thread.id, thread.created_by, "x") end,
          fn -> SharedThreads.archive(actor, thread.id, thread.created_by) end,
          fn -> SharedThreads.unarchive(actor, thread.id, thread.created_by) end
        ] do
      assert {:error, :cross_tenant} = call.()
    end

    assert {:ok, ^thread} = SharedThreads.get(server(), thread.id, by)
  end

  describe "the one acting" do
    test "a rename, an archive and a bringing back by someone not seated in the thread change nothing" do
      {thread, by} = thread!()
      stranger = person()

      assert {:error, :not_member} = SharedThreads.rename(server(), thread.id, stranger, "Theirs")
      assert {:error, :not_member} = SharedThreads.archive(server(), thread.id, stranger)

      {:ok, _} = SharedThreads.archive(server(), thread.id, by)
      assert {:error, :not_member} = SharedThreads.unarchive(server(), thread.id, stranger)

      assert {:ok, %{title: "Plans", archived_at: nil}} = SharedThreads.get(server(), thread.id)
      assert seat_archive(thread.id, by) != nil
    end

    test "a member removed is refused as anyone not seated is" do
      {thread, by} = thread!()
      who = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, who, by)
      {:ok, _} = SharedThreadMembers.remove(server(), thread.id, who, by)

      assert {:error, :not_member} = SharedThreads.rename(server(), thread.id, who, "Mine")
      assert {:error, :not_member} = SharedThreads.archive(server(), thread.id, who)
      assert {:ok, %{title: "Plans", archived_at: nil}} = SharedThreads.get(server(), thread.id)
    end
  end

  defp pairs(pair_of),
    do: Arca.Repo.aggregate(from(t in Thread, where: t.pair_of == ^pair_of), :count)

  defp identifier(user_id) do
    {:ok, %{identifier: identifier}} = Arca.PersonIdentities.get(server(), user_id)
    identifier
  end

  # A closed pair of `pair_of` with no seats, as one closed before two
  # people had one pair for good may stand, last spoken in at `last`.
  defp closed_pair!(pair_of, by, last) do
    id = Prima.UUID7.generate_id("sth")
    now = DateTime.utc_now()

    {1, _} =
      Arca.Repo.insert_all(Thread, [
        %{
          id: id,
          kind: "pair",
          pair_of: pair_of,
          created_by: by,
          archived_at: now,
          last_message_at: last,
          inserted_at: now,
          updated_at: now
        }
      ])

    id
  end

  defp active_pairs(pair_of),
    do:
      Arca.Repo.aggregate(
        from(t in Thread, where: t.pair_of == ^pair_of and is_nil(t.archived_at)),
        :count
      )

  describe "the page and the ends of a frame's right" do
    @page_a "sha256:" <> String.duplicate("a", 64)
    @page_b "sha256:" <> String.duplicate("b", 64)

    # A frame of `user_id`'s, in an athanor of their own, bound to `thread`
    # at the page `digest`: the row a viewer's shell mints for a thread's
    # page, which stays the viewer's. A shared thread that names no page
    # is given `digest` first, since a frame is minted only for its page.
    defp frame!(user_id, thread, digest \\ @page_a) do
      athanor = "ath_g2_#{System.unique_integer([:positive])}"
      actor = %{Arca.Test.Actor.in_athanor(athanor) | user_id: user_id}

      Arca.Repo.update_all(
        from(t in Arca.Schemas.Thread,
          where: t.id == ^thread and is_nil(t.athanor_id) and is_nil(t.page_digest)
        ),
        set: [page_ref: "t:acme.board:1.0.0", page_digest: digest, page_by: user_id]
      )

      {:ok, row} =
        Arca.FrameCredentials.mint(actor, %{
          user_id: user_id,
          publisher: "acme",
          name: "board",
          version: "1.0.0",
          version_digest: digest,
          frame_id: "frm_#{System.unique_integer([:positive])}",
          source_kind: "session",
          source_id: "c2Vzc2lvbg",
          deadline: DateTime.add(DateTime.utc_now(), 600, :second),
          thread: thread
        })

      row
    end

    defp state_of(id),
      do: Arca.Repo.one!(from(f in FrameCredential, where: f.id == ^id, select: f.state))

    # `row` moved onto `thread` at `digest` by hand.
    defp standing!(row, thread, digest) do
      {1, _} =
        Arca.Repo.update_all(from(f in FrameCredential, where: f.id == ^row.id),
          set: [thread: thread, version_digest: digest]
        )

      %{row | thread: thread, version_digest: digest}
    end

    # A canvas version's files in the placer's athanor, and the page that
    # names them.
    defp page!(by, digest \\ @page_a, files \\ %{"index.html" => "<p>board</p>"}) do
      athanor = "ath_src_" <> by
      source = %{Arca.Test.Actor.in_athanor(athanor) | user_id: by}
      Arca.Test.Actor.ensure_athanor_row(athanor, owner_user_id: by)
      segments = ["data", "versions", String.slice(digest, -8, 8)]

      for {name, bytes} <- files,
          do: :ok = Arca.put(source, segments ++ String.split(name, "/"), bytes)

      %{
        reference: "t:acme.board:1.0.0",
        digest: digest,
        manifest: %{"tincture" => %{"canvas" => %{}, "entry" => "index.html"}},
        source: source,
        segments: segments
      }
    end

    # An Aqua's turn of `by`'s, accepted in their daily thread and
    # started under their athanor's standing: the one a placement is made
    # in.
    defp turn!(by) do
      athanor = "ath_src_" <> by
      Arca.Test.Actor.ensure_athanor_row(athanor, owner_user_id: by)
      actor = %{Arca.Test.Actor.in_athanor(athanor) | user_id: by}
      {:ok, day} = Arca.Test.Days.thread(actor)

      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(actor, day.id, %{
          message: %{author: by, sent_by: "person", content: "place the board"},
          turn: %{agent: "aqua", requested_by: by, origin: :interactive}
        })

      {:ok, turn} =
        Arca.TurnStorage.start(actor, turn.id, %{
          grant: Arca.Test.Actor.grant(actor.athanor_id),
          verify: &Arca.Test.Actor.admits/1,
          recovery_limit: 3,
          fence: turn.fence
        })

      %{actor: actor, id: turn.id, attrs: %{fence: turn.fence}, verify: fn _grant -> :ok end}
    end

    defp copies(thread_id) do
      case Arca.list(Prima.Actor.system(Arca.Test.SuiteBoot.instance()), [
             "shared",
             thread_id,
             "page"
           ]) do
        {:ok, names} -> Enum.sort(names)
        {:error, _} -> []
      end
    end

    defp system, do: Prima.Actor.system(Arca.Test.SuiteBoot.instance())

    test "an archive is its archiver's alone: the thread stays open, and every seat's marks, frame and visit stand" do
      {thread, by} = thread!()
      other = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, other, by)
      [here] = shares!(by, [thread.id])
      mine = frame!(by, thread.id)
      theirs = frame!(other, thread.id)
      by_visit = visit!(by, here)
      other_visit = visit!(other, here)

      Arca.Repo.update_all(from(m in SharedThreadMember, where: m.thread_id == ^thread.id),
        set: [told_seq: 3, told_revision: 4]
      )

      assert {:ok, %{archived_at: nil}} = SharedThreads.archive(server(), thread.id, by)

      for kept <- [mine, theirs, by_visit, other_visit], do: assert(state_of(kept.id) == "active")

      assert Arca.Repo.all(
               from(m in SharedThreadMember,
                 where: m.thread_id == ^thread.id,
                 select: {m.told_seq, m.told_revision}
               )
             ) == [{3, 4}, {3, 4}]

      # The others still post into it.
      assert {:ok, _} =
               SharedMessages.append(server(), thread.id, %{author: other, content: "on"})
    end

    test "a close revokes every frame bound to the thread, its members' each, and answers their owners" do
      {thread, by} = thread!()
      other = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, other, by)
      mine = frame!(by, thread.id)
      theirs = frame!(other, thread.id)
      {elsewhere, _} = thread!("Elsewhere")
      # A frame bound to a thread `by` holds no seat in, which no mint
      # makes now: the close's revocation is held to its own thread.
      apart = standing!(frame!(by, "daily"), elsewhere.id, @page_a)
      own = frame!(by, "daily")

      revoked = Close.close!(thread.id)

      assert Enum.sort_by(revoked, &elem(&1, 1)) ==
               Enum.sort_by([{by, mine.id}, {other, theirs.id}], &elem(&1, 1))

      assert {:ok, %{archived_at: %DateTime{} = at}} = SharedThreads.get(server(), thread.id)
      assert state_of(mine.id) == "revoked"
      assert state_of(theirs.id) == "revoked"
      assert state_of(apart.id) == "active"
      assert state_of(own.id) == "active"

      # Closed again it keeps its time and revokes nothing.
      assert Close.close!(thread.id) == []
      assert {:ok, %{archived_at: ^at}} = SharedThreads.get(server(), thread.id)
    end

    # A share of a tincture of `owner`'s own athanor, the one a page of
    # theirs is placed from, to the people of each thread of `threads`, as
    # the store holds one.
    defp shares!(owner, threads) do
      athanor = "ath_src_" <> owner
      Arca.Test.Actor.ensure_athanor_row(athanor, owner_user_id: owner)

      for thread <- threads do
        %{
          id: Prima.UUID7.generate_id("shr"),
          athanor_id: athanor,
          publisher: "local",
          name: "dash",
          audience: "thread",
          thread_id: thread,
          created_by: owner
        }
        |> Arca.Schemas.Share.changeset()
        |> Arca.Repo.insert!()
      end
    end

    # A visit of `share` by `visitor` at the release `digest`: a live frame
    # credential of theirs, in an athanor of their own, naming the share
    # and bound to no thread, as a visit's frame holds one.
    defp visit!(visitor, share, digest \\ @page_a) do
      now = DateTime.utc_now()

      Arca.Repo.insert!(%FrameCredential{
        id: Prima.UUID7.generate_id("frc"),
        athanor_id: "ath_v1e_#{System.unique_integer([:positive])}",
        user_id: visitor,
        publisher: "local",
        name: "dash",
        version: "1.0.0",
        version_digest: digest,
        frame_id: "frm_#{System.unique_integer([:positive])}",
        source_kind: "session",
        source_id: "c2Vzc2lvbg",
        share_id: share.id,
        deadline: DateTime.add(now, 600, :second),
        inserted_at: now,
        updated_at: now
      })
    end

    test "a close revokes every visit through a share to the thread with its frames and answers their owners, and none through a share to another thread" do
      {thread, by} = thread!()
      other = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, other, by)
      {elsewhere, _} = thread!("Elsewhere")
      [here, there] = shares!(by, [thread.id, elsewhere.id])
      mine = frame!(by, thread.id)
      by_visit = visit!(by, here)
      other_visit = visit!(other, here)
      apart = visit!(other, there)

      revoked = Close.close!(thread.id)

      assert Enum.sort_by(revoked, &elem(&1, 1)) ==
               Enum.sort_by(
                 [{by, mine.id}, {by, by_visit.id}, {other, other_visit.id}],
                 &elem(&1, 1)
               )

      for gone <- [mine, by_visit, other_visit], do: assert(state_of(gone.id) == "revoked")
      assert state_of(apart.id) == "active"
    end

    test "a page replaced revokes no visit through a share to the thread, even of the page before's release" do
      {thread, by} = thread!()

      assert {:ok, %{placed: true, revoked: []}} =
               SharedThreads.set_page(server(), thread.id, by, page!(by), turn!(by))

      [here] = shares!(by, [thread.id])
      visit = visit!(by, here, @page_a)
      before = frame!(by, thread.id, @page_a)

      assert {:ok, %{placed: true, revoked: [{^by, before_id}]}} =
               SharedThreads.set_page(server(), thread.id, by, page!(by, @page_b), turn!(by))

      assert before_id == before.id
      assert state_of(visit.id) == "active"
    end

    test "a placed page reads back fresh, copied whole, and a page replaced revokes every frame of the page before" do
      {thread, by} = thread!()
      other = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, other, by)

      assert {:ok, %{placed: true, revoked: []}} =
               SharedThreads.set_page(server(), thread.id, other, page!(other), turn!(other))

      assert {:ok, %{page_ref: "t:acme.board:1.0.0", page_digest: @page_a, page_by: ^other}} =
               SharedThreads.get(server(), thread.id, by)

      {:ok, dir} = SharedThreads.page_dir(thread.id, @page_a)
      assert {:ok, "<p>board</p>"} = Arca.get(system(), dir ++ ["files", "index.html"])
      assert {:ok, json} = Arca.get(system(), dir ++ ["manifest.json"])
      assert %{"tincture" => %{"canvas" => %{}}} = Jason.decode!(json)

      before = frame!(by, thread.id, @page_a)
      # A frame of another page than the one replaced, which no mint makes
      # now: the replacement's revocation is held to the page before.
      apart = standing!(frame!(by, "daily"), thread.id, "sha256:" <> String.duplicate("c", 64))

      assert {:ok, %{placed: true, revoked: [{^by, before_id}]}} =
               SharedThreads.set_page(server(), thread.id, by, page!(by, @page_b), turn!(by))

      assert before_id == before.id
      assert state_of(before.id) == "revoked"
      assert state_of(apart.id) == "active"
      assert copies(thread.id) == [String.slice(@page_b, 7, 64)]

      # The page already named copies nothing and changes nothing.
      assert {:ok, %{placed: false, revoked: []}} =
               SharedThreads.set_page(server(), thread.id, by, page!(by, @page_b), turn!(by))

      assert {:ok, %{page_by: ^by}} = SharedThreads.get(server(), thread.id, other)
    end

    test "a death mid-copy, and one after the row names the page and before the old is cleared, each leave the named page whole; the next placement leaves one copy" do
      {thread, by} = thread!()

      {:ok, %{placed: true}} =
        SharedThreads.set_page(server(), thread.id, by, page!(by), turn!(by))

      named = String.slice(@page_a, 7, 64)

      # What a death mid-copy leaves: a copy with files and no manifest.
      half = String.duplicate("d", 64)
      :ok = Arca.put(system(), ["shared", thread.id, "page", half, "files", "index.html"], "<p>")
      # What a death after the row moved and before the clearing leaves.
      old = String.duplicate("e", 64)
      :ok = Arca.put(system(), ["shared", thread.id, "page", old, "manifest.json"], "{}")

      assert copies(thread.id) == Enum.sort([named, half, old])
      {:ok, dir} = SharedThreads.page_dir(thread.id, @page_a)
      assert {:ok, "<p>board</p>"} = Arca.get(system(), dir ++ ["files", "index.html"])

      assert {:ok, %{placed: false}} =
               SharedThreads.set_page(server(), thread.id, by, page!(by), turn!(by))

      assert copies(thread.id) == [named]

      assert {:ok, %{placed: true}} =
               SharedThreads.set_page(server(), thread.id, by, page!(by, @page_b), turn!(by))

      assert copies(thread.id) == [String.slice(@page_b, 7, 64)]
    end

    test "a placement needs the placer's seat and an open thread, and an Aqua's needs its turn held; a refused one writes nothing" do
      {thread, by} = thread!()
      stranger = person()

      assert {:error, :not_member} =
               SharedThreads.set_page(
                 server(),
                 thread.id,
                 stranger,
                 page!(stranger),
                 turn!(stranger)
               )

      turn = %{
        actor: Arca.Test.Actor.in_athanor("ath_g2_turn"),
        id: "trn_none",
        attrs: %{fence: 1},
        verify: fn _grant -> :ok end
      }

      assert {:error, _not_held} =
               SharedThreads.set_page(server(), thread.id, by, page!(by), turn)

      Close.close!(thread.id)

      assert {:error, :archived} =
               SharedThreads.set_page(server(), thread.id, by, page!(by), turn!(by))

      assert {:error, :not_found} =
               SharedThreads.set_page(server(), "sth_nobody", by, page!(by), turn!(by))

      assert {:ok, %{page_ref: nil, page_digest: nil}} = SharedThreads.get(server(), thread.id)
      assert copies(thread.id) == []

      assert {:error, :cross_tenant} =
               SharedThreads.set_page(
                 Arca.Test.Actor.local(),
                 thread.id,
                 by,
                 page!(by),
                 turn!(by)
               )
    end

    test "a placement outside a turn places nothing: the making's is the one without one" do
      {thread, by} = thread!()

      assert {:error, :not_in_a_turn} =
               SharedThreads.set_page(server(), thread.id, by, page!(by), nil)

      assert {:ok, %{page_ref: nil, page_digest: nil}} = SharedThreads.get(server(), thread.id)
      assert copies(thread.id) == []
    end

    test "a placement whose source is gone or holds no entry file names nothing, and the thread keeps its page" do
      {thread, by} = thread!()

      assert {:error, {:storage, _}} =
               SharedThreads.set_page(server(), thread.id, by, page!(by, @page_a, %{}), turn!(by))

      assert {:ok, %{page_ref: nil, page_digest: nil}} = SharedThreads.get(server(), thread.id)

      {:ok, %{placed: true}} =
        SharedThreads.set_page(server(), thread.id, by, page!(by), turn!(by))

      no_entry = page!(by, @page_b, %{"app.js" => "go()"})

      assert {:error, {:storage, _}} =
               SharedThreads.set_page(server(), thread.id, by, no_entry, turn!(by))

      assert {:ok, %{page_digest: @page_a}} = SharedThreads.get(server(), thread.id)

      # The making's copy is held to the same.
      {fresh, maker} = thread!()

      assert {:error, {:storage, _}} =
               SharedThreads.place_starter_page(
                 server(),
                 fresh.id,
                 maker,
                 page!(maker, @page_a, %{})
               )

      assert {:ok, %{page_ref: nil}} = SharedThreads.get(server(), fresh.id)
    end

    test "the making's placement places its maker's first page in a thread that names none, and a pair's" do
      {thread, by} = thread!()

      assert {:ok, %{placed: true, revoked: [], thread: %{page_digest: @page_a, page_by: ^by}}} =
               SharedThreads.place_starter_page(server(), thread.id, by, page!(by))

      {:ok, dir} = SharedThreads.page_dir(thread.id, @page_a)
      assert {:ok, "<p>board</p>"} = Arca.get(system(), dir ++ ["files", "index.html"])
      assert {:ok, _manifest} = Arca.get(system(), dir ++ ["manifest.json"])

      [maker, other] = [person(), person()]
      together!([maker, other])
      {:ok, {:made, pair}} = SharedThreads.pair(server(), maker, other)

      assert {:ok, %{placed: true, thread: %{page_by: ^maker}}} =
               SharedThreads.place_starter_page(server(), pair.id, maker, page!(maker))
    end

    test "the making's placement refuses a thread that names a page, and anyone but its maker, writing nothing" do
      {thread, by} = thread!()
      other = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, other, by)

      # A member seated in the thread who did not make it.
      assert {:error, :not_starter} =
               SharedThreads.place_starter_page(server(), thread.id, other, page!(other))

      assert {:ok, %{page_ref: nil}} = SharedThreads.get(server(), thread.id)
      assert copies(thread.id) == []

      # A page a member placed after the making stands.
      {:ok, %{placed: true}} =
        SharedThreads.set_page(server(), thread.id, other, page!(other), turn!(other))

      assert {:error, :page_named} =
               SharedThreads.place_starter_page(server(), thread.id, by, page!(by, @page_b))

      assert {:ok, %{page_digest: @page_a, page_by: ^other}} =
               SharedThreads.get(server(), thread.id)

      assert copies(thread.id) == [String.slice(@page_a, 7, 64)]

      {closed, maker} = thread!()
      Close.close!(closed.id)

      assert {:error, :archived} =
               SharedThreads.place_starter_page(server(), closed.id, maker, page!(maker))

      assert {:error, :cross_tenant} =
               SharedThreads.place_starter_page(
                 Arca.Test.Actor.local(),
                 closed.id,
                 maker,
                 page!(maker)
               )
    end
  end
end

defmodule Arca.SharedThreadsCapsTest do
  @moduledoc """
  The caps a shared thread's making counts: `max_shared_threads_per_person`
  bounds the threads a person made that stand open, whether they still sit
  in them or not, and `max_pairs_per_person` the open pairs each of a new
  pair's two sits in, the caller's partner's too, while a pair found again
  is not counted. The suite's cap port admits
  everything (`Arca.Test.Caps`), so these cases install one of their own
  that holds the ceiling a case names; sync, because the port is one
  process-wide term, put back after each case.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.SharedThreads
  alias Arca.Schemas.Thread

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
  # A person admitted here: a pair is made only of two (`Arca.Users.admitted!/1`).
  # Admitted at the door, as a sign-in leaves them: what a pair asks.
  defp person, do: Arca.Test.Shares.person!().id |> Arca.Test.People.admit!()

  defp made_by(by),
    do: Arca.Repo.aggregate(from(t in Thread, where: t.created_by == ^by), :count)

  # A thread of people that `people` sit in together, made by someone else,
  # so their own counts are untouched: what a pair asks of its two.
  defp together!(people) do
    host = person()
    {:ok, thread} = SharedThreads.create(server(), %{title: "Shared", created_by: host})

    for who <- people,
        do: {:ok, _} = Arca.SharedThreadMembers.seat(server(), thread.id, who, host)

    thread
  end

  test "a person at max_shared_threads_per_person makes no more; their own archive frees no place, and a close does" do
    by = person()
    Ceilings.put(:max_shared_threads_per_person, 2)
    {:ok, first} = SharedThreads.create(server(), %{title: "One", created_by: by})
    {:ok, _} = SharedThreads.create(server(), %{title: "Two", created_by: by})

    assert {:error, {:limit_reached, :max_shared_threads_per_person, 2}} =
             SharedThreads.create(server(), %{title: "Three", created_by: by})

    assert made_by(by) == 2

    # Another person's threads are theirs to count, and a pair is no thread
    # of people.
    assert {:ok, _} = SharedThreads.create(server(), %{title: "Theirs", created_by: person()})
    other = person()
    together!([by, other])
    assert {:ok, _} = SharedThreads.pair(server(), by, other)

    {:ok, _} = SharedThreads.archive(server(), first.id, first.created_by)

    assert {:error, {:limit_reached, :max_shared_threads_per_person, 2}} =
             SharedThreads.create(server(), %{title: "Three", created_by: by})

    Arca.Test.SharedThreads.close!(first.id)

    assert {:ok, %{title: "Three"}} =
             SharedThreads.create(server(), %{title: "Three", created_by: by})
  end

  test "a creator who left their thread still counts it while it stands open" do
    by = person()
    other = person()
    Ceilings.put(:max_shared_threads_per_person, 1)
    {:ok, left} = SharedThreads.create(server(), %{title: "Left", created_by: by})
    {:ok, _} = Arca.SharedThreadMembers.seat(server(), left.id, other, by)
    {:ok, %{ended: false}} = Arca.Test.SharedThreads.leave(server(), left.id, by)

    assert {:error, {:limit_reached, :max_shared_threads_per_person, 1}} =
             SharedThreads.create(server(), %{title: "Two", created_by: by})

    assert made_by(by) == 1
    assert {:ok, %{archived_at: nil}} = SharedThreads.get(server(), left.id, other)
  end

  test "a new pair is refused when either of its two is at max_pairs_per_person, " <>
         "the partner's counted through pairs the caller never sat in, " <>
         "and a pair found again is not counted" do
    [a, b, c, d] = for _ <- 1..4, do: person()
    together!([a, b, c, d])
    Ceilings.put(:max_pairs_per_person, 1)
    {:ok, {:made, pair}} = SharedThreads.pair(server(), a, b)

    assert {:error, {:limit_reached, :max_pairs_per_person, 1}} =
             SharedThreads.pair(server(), a, c)

    # `c` sits in no pair: `a`'s count is the one that refuses it.
    assert {:error, {:limit_reached, :max_pairs_per_person, 1}} =
             SharedThreads.pair(server(), c, a)

    assert made_by(c) == 0

    assert Arca.Repo.aggregate(
             from(t in Thread, where: t.pair_of == ^Enum.join(Enum.sort([a, c]), ":")),
             :count
           ) == 0

    assert {:ok, {:found, ^pair}} = SharedThreads.pair(server(), b, a)
    assert {:ok, {:found, ^pair}} = SharedThreads.pair(server(), a, b)
    assert {:ok, {:made, %{kind: "pair"}}} = SharedThreads.pair(server(), c, d)
  end

  test "a closed pair opens again only under the cap a new pair takes" do
    [a, b, c] = for _ <- 1..3, do: person()
    {:ok, {:made, closed}} = SharedThreads.pair(server(), a, b)
    Arca.Test.SharedThreads.close!(closed.id)
    {:ok, {:made, _open}} = SharedThreads.pair(server(), a, c)
    Ceilings.put(:max_pairs_per_person, 1)

    assert {:error, {:limit_reached, :max_pairs_per_person, 1}} =
             SharedThreads.pair(server(), b, a)

    assert %{archived_at: %DateTime{}} = Arca.Repo.get!(Thread, closed.id)
  end
end

defmodule Arca.SharedThreadsRaceTest do
  @moduledoc """
  Two callers making one pair at once, on real connections outside the
  sandbox: one writes the pair and every other answers it. The second
  transaction waits at its entry and finds the pair.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.{ControlPlane, SharedThreads}
  alias Arca.Schemas.{Lease, SharedThreadMember, Thread}
  alias Ecto.Adapters.SQL.Sandbox

  defp server, do: Arca.Test.Actor.platform()
  # The person `id` admitted here, on a real connection: a pair is made
  # only of two (`Arca.Users.admitted!/1`).
  # A person made outside the sandbox and admitted at the door: their row,
  # account and allow, which the test's exit removes.
  defp admit!(id),
    do:
      unboxed(fn ->
        id |> then(&Arca.Test.Shares.person!(%{id: &1}).id) |> Arca.Test.People.admit!()
      end)

  # The suite's pool, bound for `fun`'s length: neither the case's process
  # nor its tasks are entered into a CYFR.
  defp unboxed(fun) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Sandbox.unboxed_run(pool, fun) end)
  end

  test "both answer the one pair, and one pair with two seats is written" do
    hold_slot!()
    [a, b] = for _ <- 1..2, do: Prima.UUID7.generate_id(Prima.PersonId.prefix())
    pair_of = Enum.join(Enum.sort([a, b]), ":")

    on_exit(fn ->
      unboxed(fn ->
        ids = from(t in Thread, where: t.pair_of == ^pair_of, select: t.id)
        Arca.Repo.delete_all(from(m in SharedThreadMember, where: m.thread_id in subquery(ids)))
        Arca.Repo.delete_all(from(t in Thread, where: t.pair_of == ^pair_of))

        identifiers =
          Arca.Repo.all(
            from(i in Arca.Schemas.PersonIdentity,
              where: i.user_id in ^[a, b],
              select: i.identifier
            )
          )

        Arca.Repo.delete_all(
          from(e in Arca.Schemas.ServerAllowlistEntry, where: e.value in ^identifiers)
        )

        Arca.Repo.delete_all(
          from(h in Arca.Schemas.DirectoryHead, where: h.identifier in ^identifiers)
        )

        Arca.Repo.delete_all(from(i in Arca.Schemas.PersonIdentity, where: i.user_id in ^[a, b]))
        Arca.Repo.delete_all(from(u in Arca.Schemas.User, where: u.id in ^[a, b]))
      end)
    end)

    for id <- [a, b], do: admit!(id)

    answers =
      [{a, b}, {b, a}, {a, b}, {b, a}]
      |> Enum.map(fn {by, other} ->
        Task.async(fn -> unboxed(fn -> SharedThreads.pair(server(), by, other) end) end)
      end)
      |> Task.await_many(30_000)

    assert [{:ok, {_made_or_found, %{id: id}}} | _] = answers
    assert Enum.all?(answers, &match?({:ok, {_, %{id: ^id}}}, &1))
    assert Enum.count(answers, &match?({:ok, {:made, _}}, &1)) == 1

    unboxed(fn ->
      assert [^id] =
               Arca.Repo.all(from(t in Thread, where: t.pair_of == ^pair_of, select: t.id))

      assert Arca.Repo.aggregate(from(m in SharedThreadMember, where: m.thread_id == ^id), :count) ==
               2
    end)
  end

  # This member's slot, taken on a real connection so every connection
  # reads the lease. Each process-wide value is restored after the case,
  # registered before it changes (`Arca.ControlPlane.restore_cached_state/2`,
  # `Prima.Test.Env`), and the lease row is deleted.
  defp hold_slot! do
    node = "node-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      unboxed(fn -> Arca.Repo.delete_all(from(l in Lease, where: l.node == ^node)) end)
    end)

    instance = Arca.Test.SuiteBoot.instance()
    cached = ControlPlane.cached_state(instance)
    on_exit(fn -> :ok = ControlPlane.restore_cached_state(instance, cached) end)
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)

    {:ok, slot} = unboxed(fn -> ControlPlane.take(instance, node, 60_000) end)

    slot
  end
end
