# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SharedMessagesTest do
  @moduledoc """
  The messages of a shared thread: `text` rows a person sent, of no
  athanor, appended at the next `seq`, dense from 1, with their author,
  text and payload, each setting the thread's `last_message_at`, under the
  id the caller drew when it gave one; refused in an archived or unknown
  thread or an athanor's own, for an author who is not a person or not
  seated in the thread, and for an id that is not a message's; read
  through the reader's seat, oldest first, after a `seq` and by the page,
  or its newest by the page (`latest/4`), or a reader's mark with the
  newest and the count unread to them in one statement (`read_tail/4`),
  each of the thread's `text` rows alone, or the lines that hold some
  words, newest first, through the reader's open seat (`search/5`). The
  baseline holds one message
  per `seq` in a thread, and many appending at once each land on a `seq`
  of their own (`Arca.SharedMessagesRaceTest`). Every function is the
  platform's and refuses an athanor's actor.
  """

  # A full page of appends holds SQLite's write lock until the sandbox ends.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.{SharedMessages, SharedThreadMembers, SharedThreads}
  alias Arca.Schemas.{Message, Thread}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    by = Prima.UUID7.generate_id(Prima.PersonId.prefix())
    {:ok, thread} = SharedThreads.create(server(), %{title: "Plans", created_by: by})
    {:ok, by: by, thread: thread}
  end

  defp server, do: Arca.Test.Actor.platform()
  defp person, do: Prima.UUID7.generate_id(Prima.PersonId.prefix())

  describe "append/3" do
    test "writes each message at the next seq and moves the thread's last message",
         %{by: by, thread: thread} do
      payload = %{"attachments" => [%{"name" => "a.txt", "size" => 3}]}

      assert {:ok, first} =
               SharedMessages.append(server(), thread.id, %{
                 author: by,
                 content: "hello",
                 payload: payload
               })

      assert %{thread_id: thread_id, seq: 1, author: ^by, content: "hello", payload: ^payload} =
               first

      assert thread_id == thread.id
      assert "shm_" <> _ = first.id

      assert {:ok, second} = SharedMessages.append(server(), thread.id, %{author: by})
      assert %{seq: 2, content: "", payload: %{}} = second

      assert {:ok, %{last_message_at: last}} = SharedThreads.get(server(), thread.id)
      assert last == second.inserted_at
    end

    test "writes a line as a text row a person sent, which no athanor holds",
         %{by: by, thread: thread} do
      payload = %{"aloud" => true}

      {:ok, line} =
        SharedMessages.append(server(), thread.id, %{author: by, content: "hi", payload: payload})

      assert %Message{
               kind: "text",
               sent_by: "person",
               author: ^by,
               athanor_id: nil,
               client_id: nil,
               thread_id: thread_id,
               payload: json
             } = Arca.Repo.get!(Message, line.id)

      assert thread_id == thread.id
      assert Jason.decode!(json) == payload
    end

    test "refuses an archived or unknown thread, writing nothing", %{by: by, thread: thread} do
      assert {:error, :not_found} =
               SharedMessages.append(server(), "sth_nobody", %{author: by, content: "x"})

      Arca.Test.SharedThreads.close!(thread.id)

      assert {:error, :archived} =
               SharedMessages.append(server(), thread.id, %{author: by, content: "x"})

      assert {:ok, []} = SharedMessages.list(server(), thread.id, by)
      assert {:ok, %{last_message_at: nil}} = SharedThreads.get(server(), thread.id)
    end

    test "refuses an author who is not a person, text that is not text and a payload that is not a map",
         %{by: by, thread: thread} do
      assert {:error, {:invalid, %{author: [_]}}} =
               SharedMessages.append(server(), thread.id, %{author: "system", content: "x"})

      assert {:error, {:invalid, %{content: [_], payload: [_]}}} =
               SharedMessages.append(server(), thread.id, %{
                 author: by,
                 content: 7,
                 payload: ["x"]
               })

      assert {:ok, []} = SharedMessages.list(server(), thread.id, by)
    end
  end

  describe "append/3, its author and its id" do
    test "refuses an author not seated in the thread, writing nothing", %{by: by, thread: thread} do
      left = Prima.UUID7.generate_id(Prima.PersonId.prefix())
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, Arca.Test.People.admit!(left), by)
      {:ok, _} = SharedThreadMembers.remove(server(), thread.id, left, thread.created_by)

      for author <- [Prima.UUID7.generate_id(Prima.PersonId.prefix()), left] do
        assert {:error, :not_member} =
                 SharedMessages.append(server(), thread.id, %{author: author, content: "x"})
      end

      assert {:ok, []} = SharedMessages.list(server(), thread.id, by)
      assert {:ok, %{last_message_at: nil}} = SharedThreads.get(server(), thread.id)
    end

    test "writes the message under the id the caller gives", %{by: by, thread: thread} do
      id = Prima.UUID7.generate_id("shm")

      assert {:ok, %{id: ^id, seq: 1, content: "drawn"}} =
               SharedMessages.append(server(), thread.id, %{id: id, author: by, content: "drawn"})

      assert {:ok, [%{id: ^id}]} = SharedMessages.list(server(), thread.id, by)
    end

    test "refuses an id that is not a message's, writing nothing", %{by: by, thread: thread} do
      for id <- ["msg_x", Prima.UUID7.generate_id("sth"), 7] do
        assert {:error, {:invalid, %{id: [_]}}} =
                 SharedMessages.append(server(), thread.id, %{id: id, author: by})
      end

      assert {:ok, []} = SharedMessages.list(server(), thread.id, by)
    end
  end

  describe "insert!/3" do
    test "writes nothing into an athanor's own thread or one that is not there", %{by: by} do
      Arca.Test.Actor.athanor!()
      {:ok, own} = Arca.Test.Days.thread(Arca.Test.Actor.local())
      own_row = Arca.Repo.get!(Thread, own.id)
      before = Arca.Repo.aggregate(Message, :count)
      fields = %{author: by, content: "x", kind: "text", sent_by: "person"}

      for thread_id <- [own.id, "sth_nobody"] do
        assert {:ok, {:error, :not_found}} =
                 Arca.Repo.transaction(fn ->
                   SharedMessages.insert!(thread_id, fields, DateTime.utc_now())
                 end)
      end

      assert Arca.Repo.aggregate(Message, :count) == before
      assert Arca.Repo.get!(Thread, own.id) == own_row
    end
  end

  describe "list/4" do
    test "reads oldest first, after a seq and by the page", %{by: by, thread: thread} do
      for n <- 1..5,
          do:
            {:ok, _} = SharedMessages.append(server(), thread.id, %{author: by, content: "#{n}"})

      assert {:ok, all} = SharedMessages.list(server(), thread.id, by)
      assert Enum.map(all, & &1.seq) == [1, 2, 3, 4, 5]
      assert Enum.map(all, & &1.content) == ~w(1 2 3 4 5)

      assert {:ok, page} = SharedMessages.list(server(), thread.id, by, after_seq: 2, limit: 2)
      assert Enum.map(page, & &1.seq) == [3, 4]

      assert {:ok, [%{seq: 5}]} = SharedMessages.list(server(), thread.id, by, after_seq: 4)
      assert {:ok, []} = SharedMessages.list(server(), "sth_nobody", by)
    end
  end

  describe "latest/4" do
    test "reads the newest messages, oldest first, however long the thread", %{
      by: by,
      thread: thread
    } do
      for n <- 1..5,
          do:
            {:ok, _} = SharedMessages.append(server(), thread.id, %{author: by, content: "#{n}"})

      assert {:ok, tail} = SharedMessages.latest(server(), thread.id, by, 3)
      assert Enum.map(tail, & &1.seq) == [3, 4, 5]
      assert Enum.map(tail, & &1.content) == ~w(3 4 5)

      assert {:ok, all} = SharedMessages.latest(server(), thread.id, by, 10)
      assert Enum.map(all, & &1.seq) == [1, 2, 3, 4, 5]

      assert {:ok, []} = SharedMessages.latest(server(), "sth_nobody", by, 3)
    end

    test "reads at most a page, the newest of it", %{by: by, thread: thread} do
      max = SharedMessages.max_page()

      for n <- 1..(max + 1),
          do:
            {:ok, _} = SharedMessages.append(server(), thread.id, %{author: by, content: "#{n}"})

      assert {:ok, tail} = SharedMessages.latest(server(), thread.id, by, max + 1)
      assert length(tail) == max
      assert Enum.map(tail, & &1.seq) == Enum.to_list(2..(max + 1))
    end
  end

  describe "list/4, latest/4 and get/4" do
    test "read through the reader's seat, and nothing to someone not seated or removed",
         %{by: by, thread: thread} do
      removed = person()

      {:ok, _} =
        SharedThreadMembers.seat(server(), thread.id, Arca.Test.People.admit!(removed), by)

      {:ok, line} = SharedMessages.append(server(), thread.id, %{author: removed, content: "x"})
      {:ok, _} = SharedThreadMembers.remove(server(), thread.id, removed, by)

      assert {:ok, ^line} = SharedMessages.get(server(), thread.id, by, line.id)
      assert {:ok, [^line]} = SharedMessages.latest(server(), thread.id, by, 3)

      for who <- [person(), removed] do
        assert {:ok, []} = SharedMessages.list(server(), thread.id, who)
        assert {:ok, []} = SharedMessages.latest(server(), thread.id, who, 3)
        assert {:error, :not_found} = SharedMessages.get(server(), thread.id, who, line.id)
      end
    end

    test "read a thread's text rows alone, and count no other row unread",
         %{by: by, thread: thread} do
      other = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, Arca.Test.People.admit!(other), by)

      for content <- ~w(a b),
          do:
            {:ok, _} =
              SharedMessages.append(server(), thread.id, %{author: other, content: content})

      {:ok, {:ok, card}} =
        Arca.Repo.transaction(fn ->
          SharedMessages.insert!(
            thread.id,
            %{author: other, sent_by: "person", kind: "card", card_rev: 1, content: "card"},
            DateTime.utc_now()
          )
        end)

      {:ok, _} = SharedMessages.append(server(), thread.id, %{author: other, content: "c"})

      assert {:ok, lines} = SharedMessages.list(server(), thread.id, by)
      assert Enum.map(lines, & &1.content) == ~w(a b c)
      assert {:ok, tail} = SharedMessages.latest(server(), thread.id, by, 2)
      assert Enum.map(tail, & &1.content) == ~w(b c)
      assert {:error, :not_found} = SharedMessages.get(server(), thread.id, by, card.id)

      assert {:ok, %{unread: 3, messages: tail}} =
               SharedMessages.read_tail(server(), thread.id, by, 2)

      assert Enum.map(tail, & &1.content) == ~w(b c)
      assert {:ok, [%{unread: 3}]} = SharedThreads.list_for(server(), by)
      assert {:ok, seats} = SharedThreadMembers.unread(server(), thread_id: thread.id)

      assert Enum.sort(Enum.map(seats, &{&1.user_id, &1.unread})) ==
               Enum.sort([{by, 3}, {other, 0}])
    end
  end

  describe "with a thread's cards between its lines" do
    test "two lines with forty card rows between are the tail of two, a page after a cursor its lines, and a card's move counts nothing unread",
         %{by: by, thread: thread} do
      other = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, Arca.Test.People.admit!(other), by)
      {:ok, one} = SharedMessages.append(server(), thread.id, %{author: other, content: "one"})
      card = card_row!(thread, nil, 1)
      for rev <- 2..40, do: card_row!(thread, card.id, rev)
      {:ok, two} = SharedMessages.append(server(), thread.id, %{author: other, content: "two"})
      assert two.seq == one.seq + 41

      assert {:ok, tail} = SharedMessages.latest(server(), thread.id, by, 2)
      assert Enum.map(tail, & &1.content) == ~w(one two)

      assert {:ok, %{unread: 2, messages: read}} =
               SharedMessages.read_tail(server(), thread.id, by, 2)

      assert Enum.map(read, & &1.content) == ~w(one two)

      {:ok, three} =
        SharedMessages.append(server(), thread.id, %{author: other, content: "three"})

      assert {:ok, page} =
               SharedMessages.list(server(), thread.id, by, after_seq: one.seq, limit: 2)

      assert Enum.map(page, & &1.seq) == [two.seq, three.seq]

      # A card's move writes a card row and no line: the count stands.
      card_row!(thread, card.id, 41)
      assert {:ok, %{unread: 3}} = SharedMessages.read_tail(server(), thread.id, by, 2)
      assert {:ok, [%{unread: 3}]} = SharedThreads.list_for(server(), by)
    end
  end

  # A card row of the thread through its one insert, as Aqua writes one.
  defp card_row!(thread, card_id, rev) do
    {:ok, {:ok, row}} =
      Arca.Repo.transaction(fn ->
        SharedMessages.insert!(
          thread.id,
          %{
            author: "aqua",
            sent_by: "aqua",
            kind: "card",
            card_id: card_id,
            card_rev: rev,
            content: "",
            payload: Jason.encode!(%{"set" => %{"params" => %{"n" => rev}}})
          },
          DateTime.utc_now()
        )
      end)

    row
  end

  describe "read_tail/4" do
    # Lines written straight into the table, `seq` dense from the next
    # one: as many as a case needs without a page of appends.
    defp written!(thread, author, contents) do
      last = from(m in Message, where: m.thread_id == ^thread.id, select: max(m.seq))
      next = (Arca.Repo.one(last) || 0) + 1

      rows =
        contents
        |> Enum.with_index(next)
        |> Enum.map(fn {content, seq} ->
          %{
            id: Prima.UUID7.generate_id("shm"),
            thread_id: thread.id,
            seq: seq,
            author: author,
            kind: "text",
            sent_by: "person",
            content: content,
            inserted_at: DateTime.utc_now()
          }
        end)

      {_, _} = Arca.Repo.insert_all("messages", rows)
      :ok
    end

    test "reads the reader's mark, the newest messages and every unread one someone else wrote, in one count",
         %{by: by, thread: thread} do
      other = Prima.UUID7.generate_id(Prima.PersonId.prefix())
      :ok = written!(thread, other, ~w(a b))
      :ok = written!(thread, by, ~w(mine))
      {:ok, :moved} = SharedThreadMembers.mark_read(server(), thread.id, by, 3)

      # Past the mark: one of the reader's own and more than a page by
      # someone else, so the count has no page's ceiling.
      :ok = written!(thread, by, ~w(again))
      max = SharedMessages.max_page()
      :ok = written!(thread, other, Enum.map(1..(max + 41), &"n#{&1}"))

      assert {:ok, %{archived_at: nil, read_seq: 3, unread: unread, messages: tail}} =
               SharedMessages.read_tail(server(), thread.id, by, 3)

      assert unread == max + 41
      last = 4 + max + 41
      assert Enum.map(tail, & &1.seq) == Enum.to_list((last - 2)..last)
      assert List.last(tail).content == "n#{max + 41}"
    end

    test "reads a thread with nothing said, and nothing for a person with no seat",
         %{by: by, thread: thread} do
      assert {:ok, %{archived_at: nil, read_seq: 0, unread: 0, messages: []}} =
               SharedMessages.read_tail(server(), thread.id, by, 3)

      stranger = Prima.UUID7.generate_id(Prima.PersonId.prefix())
      :ok = written!(thread, by, ~w(hello))

      assert {:error, :not_found} = SharedMessages.read_tail(server(), thread.id, stranger, 3)
      assert {:error, :not_found} = SharedMessages.read_tail(server(), "sth_nobody", by, 3)
    end
  end

  describe "search/5" do
    test "answers the lines that hold the words, case folded, newest first, at most the limit, across pages",
         %{by: by, thread: thread} do
      other = person()
      {:ok, _} = SharedThreadMembers.seat(server(), thread.id, Arca.Test.People.admit!(other), by)

      for n <- 1..230 do
        author = if rem(n, 2) == 0, do: other, else: by
        content = if rem(n, 10) == 0, do: "The VENUE, take #{n}", else: "noise #{n}"
        {:ok, _} = SharedMessages.append(server(), thread.id, %{author: author, content: content})
      end

      assert {:ok, found} = SharedMessages.search(server(), thread.id, by, "venue", 20)
      assert Enum.map(found, & &1.content) == for(n <- 230..40//-10, do: "The VENUE, take #{n}")

      assert {:ok, [newest, next]} = SharedMessages.search(server(), thread.id, other, "venue", 2)
      assert {newest.seq, next.seq} == {230, 220}

      # The words are matched as written, no character a pattern.
      assert {:ok, []} = SharedMessages.search(server(), thread.id, by, "%", 20)
      assert {:ok, []} = SharedMessages.search(server(), thread.id, by, "ven_e", 20)

      # A line far behind the newest page is found: the search reads on
      # past its first page.
      assert {:ok, [%{seq: 100}, %{seq: 10}]} =
               SharedMessages.search(server(), thread.id, by, "take 10", 20)
    end

    test "reads through an open seat: a stranger, a removed seat, a seat put away and a closed thread find nothing",
         %{by: by, thread: thread} do
      removed = person()
      away = person()

      for who <- [removed, away],
          do:
            {:ok, _} =
              SharedThreadMembers.seat(server(), thread.id, Arca.Test.People.admit!(who), by)

      {:ok, _} = SharedMessages.append(server(), thread.id, %{author: by, content: "the venue"})
      {:ok, _} = SharedThreadMembers.remove(server(), thread.id, removed, by)

      {1, _} =
        Arca.Repo.update_all(
          from(m in Arca.Schemas.SharedThreadMember,
            where: m.thread_id == ^thread.id and m.user_id == ^away
          ),
          set: [archived_at: DateTime.utc_now()]
        )

      assert {:ok, [%{content: "the venue"}]} =
               SharedMessages.search(server(), thread.id, by, "venue", 20)

      for who <- [person(), removed, away] do
        assert SharedMessages.search(server(), thread.id, who, "venue", 20) ==
                 {:error, :not_found}
      end

      assert {:ok, []} = SharedMessages.search(server(), thread.id, by, "absent", 20)
      {:ok, _} = SharedThreads.archive(server(), thread.id, by)
      assert SharedMessages.search(server(), thread.id, by, "venue", 20) == {:error, :not_found}
    end
  end

  test "the baseline holds one message per seq in a thread", %{by: by, thread: thread} do
    {:ok, _} = SharedMessages.append(server(), thread.id, %{author: by, content: "first"})

    duplicate = %{
      id: Prima.UUID7.generate_id("shm"),
      thread_id: thread.id,
      seq: 1,
      author: by,
      kind: "text",
      sent_by: "person",
      content: "again",
      inserted_at: DateTime.utc_now()
    }

    message =
      try do
        Arca.Repo.transaction(fn -> Arca.Repo.insert_all("messages", [duplicate]) end)
        nil
      rescue
        error -> Exception.message(error)
      end

    # The unique index's columns.
    assert message =~ ~r/messages\.thread_id, messages\.seq/

    assert {:ok, [%{content: "first"}]} = SharedMessages.list(server(), thread.id, by)
  end

  test "an athanor's actor reaches no function", %{by: by, thread: thread} do
    actor = Arca.Test.Actor.in_athanor("ath_shm_#{System.unique_integer([:positive])}")

    assert {:error, :cross_tenant} =
             SharedMessages.append(actor, thread.id, %{author: by, content: "x"})

    assert {:error, :cross_tenant} = SharedMessages.list(actor, thread.id, by)
    assert {:error, :cross_tenant} = SharedMessages.latest(actor, thread.id, by, 3)
    assert {:error, :cross_tenant} = SharedMessages.get(actor, thread.id, by, "shm_x")
    assert {:error, :cross_tenant} = SharedMessages.read_tail(actor, thread.id, by, 3)
    assert {:error, :cross_tenant} = SharedMessages.search(actor, thread.id, by, "x", 3)
    assert {:ok, []} = SharedMessages.list(server(), thread.id, by)
  end
end

defmodule Arca.SharedMessagesRaceTest do
  @moduledoc """
  Many people posting into one thread at once, on real connections
  outside the sandbox: every append lands, each on a `seq` of its own, and
  the thread's messages are dense from 1. Each appender waits for the one
  before it at its transaction's entry.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.{ControlPlane, SharedMessages, SharedThreads}
  alias Arca.Schemas.{Lease, Message, SharedThreadMember, Thread}
  alias Ecto.Adapters.SQL.Sandbox

  @appenders 8

  defp server, do: Arca.Test.Actor.platform()
  # The suite's pool, bound for `fun`'s length: neither the case's process
  # nor its tasks are entered into a CYFR.
  defp unboxed(fun) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Sandbox.unboxed_run(pool, fun) end)
  end

  test "every append lands on a seq of its own" do
    hold_slot!()
    by = Prima.UUID7.generate_id(Prima.PersonId.prefix())

    on_exit(fn ->
      unboxed(fn ->
        ids = from(t in Thread, where: t.created_by == ^by, select: t.id)
        Arca.Repo.delete_all(from(m in Message, where: m.thread_id in subquery(ids)))
        Arca.Repo.delete_all(from(m in SharedThreadMember, where: m.thread_id in subquery(ids)))
        Arca.Repo.delete_all(from(t in Thread, where: t.created_by == ^by))
      end)
    end)

    {:ok, thread} =
      unboxed(fn -> SharedThreads.create(server(), %{title: "Race", created_by: by}) end)

    answers =
      1..@appenders
      |> Enum.map(fn n ->
        Task.async(fn ->
          unboxed(fn ->
            SharedMessages.append(server(), thread.id, %{author: by, content: "#{n}"})
          end)
        end)
      end)
      |> Task.await_many(60_000)

    assert Enum.all?(answers, &match?({:ok, _}, &1)), inspect(answers)
    seqs = for {:ok, message} <- answers, do: message.seq
    assert Enum.sort(seqs) == Enum.to_list(1..@appenders)

    {:ok, messages} = unboxed(fn -> SharedMessages.list(server(), thread.id, by) end)
    assert Enum.map(messages, & &1.seq) == Enum.to_list(1..@appenders)

    assert Enum.sort(Enum.map(messages, & &1.content)) ==
             Enum.sort(Enum.map(1..@appenders, &to_string/1))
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
