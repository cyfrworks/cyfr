# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.SharedThreadsTest do
  @moduledoc """
  The rules of shared threads (`Sanctum.SharedThreads`): who makes a
  thread or a pair, who reads one, who adds, removes, withdraws and
  leaves, what a message and
  its files are, what is unread to each person past their read mark, and
  whom each change is told to. A thread answers anyone not seated in it
  as a missing one, the platform administrator too.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Sanctum.SharedThreads
  alias Sanctum.Tenancy.Users
  alias Sanctum.Test.Settings

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    n = System.unique_integer([:positive])
    [alice, bob, carol, dave] = for name <- ~w(alice bob carol dave), do: person!("#{name}-#{n}")
    {:ok, alice: alice, bob: bob, carol: carol, dave: dave}
  end

  defp person!(name) do
    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|st-#{name}",
        provider: "github",
        email: "#{name}@example.com",
        verified: true,
        name: name
      })

    # Admitted as a sign-in leaves them: the door's allow of their account.
    Sanctum.Test.People.admit!(user)
    user.id
  end

  # A person whose keys another CYFR holds, admitted here under `identifier`.
  defp remote!(identifier) do
    {:ok, user} =
      Sanctum.Test.People.remote(
        %{
          id: "cyfr|https://dir.example|" <> identifier,
          provider: "cyfr"
        },
        %{
          identifier: identifier,
          directory_url: "https://dir.example",
          head_hash: Prima.Digest.sha256("head-" <> identifier)
        }
      )

    user
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp identifier, do: "per_" <> Prima.Digest.sha256_hex("st-#{System.unique_integer()}")

  defp thread!(by, title \\ "Plans") do
    {:ok, thread} = SharedThreads.create(instance(), by, title)
    thread
  end

  defp seated!(thread, by, people) do
    for who <- people do
      {:ok, :added} = SharedThreads.add(instance(), by, thread.id, user_id: who)
    end

    thread
  end

  defp at_door(identifier) do
    {:ok, requests} = Sanctum.Door.Store.requests(instance())
    Enum.filter(requests, &(&1.value == identifier))
  end

  defp people!(by, thread) do
    {:ok, people} = SharedThreads.people(instance(), by, thread.id)
    people
  end

  defp seated_ids(by, thread),
    do: for(%{status: "active", user_id: id} <- people!(by, thread), do: id)

  # Closed for everyone through the store's close, as the last leave and a
  # denial close one: no person's act closes a thread others still sit in.
  defp close!(thread_id), do: Arca.Test.SharedThreads.close!(thread_id, instance())

  defp status!(thread_id) do
    {:ok, %{archived_at: archived_at}} =
      Arca.SharedThreads.get(Prima.Actor.system(instance()), thread_id)

    if archived_at, do: "archived", else: "active"
  end

  defp stored(thread_id) do
    {:ok, paths} = Arca.list_recursive(Prima.Actor.system(instance()), ["shared", thread_id])
    paths
  end

  # A person's own threads, their athanor's: a day and a workspace opened
  # from it, each with a line of theirs. Answers each thread's id with its
  # line's.
  defp own_threads!(user_id) do
    actor = %{
      Prima.Actor.in_athanor(instance(), Sanctum.Test.People.athanor!(user_id).id)
      | user_id: user_id,
        authenticated: true
    }

    {:ok, daily} = Arca.Test.Days.thread(actor)

    {:ok, %{workspace: workspace}} =
      Arca.TurnStorage.open_workspace(actor, %{
        daily_id: daily.id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Own work",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: user_id,
          sent_by: "person",
          content: "own work",
          payload: %{}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: "Own work", payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: user_id,
        origin: :interactive
      })

    for thread <- [daily, workspace] do
      {:ok, line} =
        Arca.ThreadStorage.append(actor, thread.id, %{
          author: user_id,
          sent_by: "person",
          content: "OWN-LINE"
        })

      {thread.id, line.id}
    end
  end

  # What the store holds of a thread: its row, its messages, its people
  # and its shared files.
  defp held(thread_id) do
    {Arca.Repo.get(Arca.Schemas.Thread, thread_id),
     Arca.Repo.all(
       from(m in Arca.Schemas.Message, where: m.thread_id == ^thread_id, order_by: m.seq)
     ),
     Arca.Repo.all(from(m in Arca.Schemas.SharedThreadMember, where: m.thread_id == ^thread_id)),
     stored(thread_id)}
  end

  # The people the next announcement of `kind` for the thread names.
  defp told(kind, thread_id) do
    assert_receive {^kind, %{thread_id: ^thread_id, user_ids: user_ids}}
    Enum.sort(user_ids)
  end

  describe "create/3" do
    test "makes a thread whose first member is its creator", %{alice: alice, bob: bob} do
      assert {:ok, thread} = SharedThreads.create(instance(), alice, "  Trip  ")
      assert %{kind: "shared", title: "Trip", status: "active", created_by: ^alice} = thread
      assert "sth_" <> _ = thread.id
      assert seated_ids(alice, thread) == [alice]
      assert {:error, {:not_found, "Thread", _}} = SharedThreads.get(instance(), bob, thread.id)
    end

    test "a blank title is refused", %{alice: alice} do
      for title <- ["", "   ", nil] do
        assert {:error, {:invalid_argument, "A thread needs a title"}} =
                 SharedThreads.create(instance(), alice, title)
      end

      assert {:ok, []} = SharedThreads.list(instance(), alice)
    end

    test "max_shared_threads_per_person refuses past its cap; the maker's own archive frees no place, and a close does",
         %{alice: alice, bob: bob} do
      Settings.put("max_shared_threads_per_person", 2)
      first = thread!(alice, "One")
      _second = thread!(alice, "Two")

      assert {:error, {:limit_reached, :max_shared_threads_per_person, 2}} =
               SharedThreads.create(instance(), alice, "Three")

      # The cap is the creator's: someone else still makes one.
      assert {:ok, _} = SharedThreads.create(instance(), bob, "Bob's")

      {:ok, _} = SharedThreads.archive(instance(), alice, first.id)

      assert {:error, {:limit_reached, :max_shared_threads_per_person, 2}} =
               SharedThreads.create(instance(), alice, "Three")

      close!(first.id)
      assert {:ok, %{title: "Three"}} = SharedThreads.create(instance(), alice, "Three")
    end

    test "a person past a lowered max_shared_threads_per_person is told a thread they archived counts, and no count it is not",
         %{alice: alice} do
      one = thread!(alice, "One")
      _two = thread!(alice, "Two")
      {:ok, _} = SharedThreads.archive(instance(), alice, one.id)
      Settings.put("max_shared_threads_per_person", 1)

      assert {:error, {:limit_reached, :max_shared_threads_per_person, 1} = reason} =
               SharedThreads.create(instance(), alice, "Three")

      assert Prima.Refusal.classify(reason).message ==
               "You have made as many open threads as this CYFR allows — " <>
                 "one you archived still counts while anyone sits in it"
    end

    test "with the cap absent, a person makes as many as they like", %{alice: alice} do
      for n <- 1..5, do: assert({:ok, _} = SharedThreads.create(instance(), alice, "T#{n}"))
      assert {:ok, threads} = SharedThreads.list(instance(), alice)
      assert length(threads) == 5
    end
  end

  describe "pair/3" do
    test "is made for two who share an active thread, and found again from either side",
         %{alice: alice, bob: bob} do
      thread!(alice) |> seated!(alice, [bob])

      assert {:ok, pair} = SharedThreads.pair(instance(), alice, bob)
      assert %{kind: "pair", title: nil, status: "active", with: %{user_id: ^bob}} = pair
      assert Enum.sort(seated_ids(alice, pair)) == Enum.sort([alice, bob])

      assert {:ok, %{id: same, with: %{user_id: ^alice}}} =
               SharedThreads.pair(instance(), bob, alice)

      assert same == pair.id
      assert {:ok, %{id: ^same}} = SharedThreads.pair(instance(), alice, bob)
    end

    test "found again, it answers each one's own archive as get/3 does", %{alice: alice, bob: bob} do
      thread!(alice) |> seated!(alice, [bob])
      {:ok, %{id: id}} = SharedThreads.pair(instance(), alice, bob)
      {:ok, %{archived_by_you: true}} = SharedThreads.archive(instance(), alice, id)

      assert {:ok, %{id: ^id, archived_by_you: true}} = SharedThreads.pair(instance(), alice, bob)

      assert {:ok, %{id: ^id, archived_by_you: false}} =
               SharedThreads.pair(instance(), bob, alice)

      assert {:ok, %{archived_by_you: true}} = SharedThreads.get(instance(), alice, id)
    end

    # Who may start a pair with whom: any two people admitted to this
    # CYFR, whether or not they sit together anywhere; never oneself, an
    # id no one holds or a person denied here.
    test "is made for two admitted people who share no thread, and refused for oneself, an " <>
           "id no one holds and a person denied here",
         %{alice: alice, carol: carol, dave: dave} do
      assert {:ok, %{kind: "pair", with: %{user_id: ^carol}} = pair} =
               SharedThreads.pair(instance(), alice, carol)

      assert Enum.sort(seated_ids(alice, pair)) == Enum.sort([alice, carol])

      assert {:error, {:shared_thread, :self}} = SharedThreads.pair(instance(), alice, alice)

      # An id no one holds answers as a person not admitted does.
      assert {:error, {:shared_thread, :not_admitted}} =
               SharedThreads.pair(
                 instance(),
                 alice,
                 Prima.UUID7.generate_id(Prima.PersonId.prefix())
               )

      {:ok, denied} = Sanctum.Tenancy.Users.get(instance(), dave)
      {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), denied)

      assert {:error, {:shared_thread, :not_admitted}} =
               SharedThreads.pair(instance(), alice, dave)

      assert {:error, {:shared_thread, :not_admitted}} =
               SharedThreads.pair(instance(), dave, alice)
    end

    test "max_pairs_per_person refuses a new pair when either person is at the cap",
         %{alice: alice, bob: bob, carol: carol} do
      Settings.put("max_pairs_per_person", 1)
      thread!(alice) |> seated!(alice, [bob, carol])
      {:ok, pair} = SharedThreads.pair(instance(), alice, bob)

      # Alice is at the cap, whoever asks.
      assert {:error, {:limit_reached, :max_pairs_per_person, 1}} =
               SharedThreads.pair(instance(), alice, carol)

      assert {:error, {:limit_reached, :max_pairs_per_person, 1}} =
               SharedThreads.pair(instance(), carol, alice)

      # A pair found is not counted.
      assert {:ok, %{id: same}} = SharedThreads.pair(instance(), bob, alice)
      assert same == pair.id

      # A closed pair frees its place.
      close!(pair.id)
      assert {:ok, %{kind: "pair"}} = SharedThreads.pair(instance(), alice, carol)
    end

    test "at max_pairs_per_person, with no pair to leave, the refusal says what a person can do",
         %{alice: alice, bob: bob, carol: carol} do
      Settings.put("max_pairs_per_person", 1)
      thread!(alice) |> seated!(alice, [bob, carol])
      {:ok, pair} = SharedThreads.pair(instance(), alice, bob)

      for who <- [alice, bob] do
        {:ok, _} = SharedThreads.archive(instance(), who, pair.id)

        assert {:error, {:shared_thread, :pair}} =
                 SharedThreads.leave(instance(), who, pair.id, false)
      end

      assert {:error, {:limit_reached, :max_pairs_per_person, 1} = reason} =
               SharedThreads.pair(instance(), alice, carol)

      assert Prima.Refusal.classify(reason).message ==
               "One of you holds as many pairs as this CYFR allows — talk in a pair you " <>
                 "already have, or ask whoever runs this CYFR to raise the limit"
    end

    test "takes no add or remove, no rename and no leave",
         %{alice: alice, bob: bob, carol: carol} do
      thread!(alice) |> seated!(alice, [bob, carol])
      {:ok, pair} = SharedThreads.pair(instance(), alice, bob)

      assert {:error, {:shared_thread, :pair}} =
               SharedThreads.add(instance(), alice, pair.id, user_id: carol)

      assert {:error, {:shared_thread, :pair}} =
               SharedThreads.add(instance(), alice, pair.id, identifier: identifier())

      assert {:error, {:shared_thread, :pair}} =
               SharedThreads.remove(instance(), alice, pair.id, user_id: bob)

      assert {:error, {:shared_thread, :pair}} =
               SharedThreads.rename(instance(), alice, pair.id, "Us")

      assert {:ok, %{title: nil}} = SharedThreads.get(instance(), alice, pair.id)
      assert Enum.sort(seated_ids(alice, pair)) == Enum.sort([alice, bob])

      assert {:error, {:shared_thread, :pair}} =
               SharedThreads.leave(instance(), alice, pair.id, false)

      assert {:error, {:shared_thread, :pair}} =
               SharedThreads.leave(instance(), bob, pair.id, false)

      assert status!(pair.id) == "active"
      assert Enum.sort(seated_ids(alice, pair)) == Enum.sort([alice, bob])
    end

    test "one of its two archives a pair for themselves alone; the other keeps it, and either finds it again",
         %{alice: alice, bob: bob} do
      thread!(alice) |> seated!(alice, [bob])
      {:ok, pair} = SharedThreads.pair(instance(), alice, bob)

      assert {:ok, %{status: "active", archived_by_you: true}} =
               SharedThreads.archive(instance(), alice, pair.id)

      assert {:ok, %{status: "active", archived_by_you: false}} =
               SharedThreads.get(instance(), bob, pair.id)

      id = pair.id
      assert {:ok, listed} = SharedThreads.listed(instance(), bob)
      assert %{archived: false} = Enum.find(listed, &(&1.id == id))
      assert {:ok, %{id: ^id}} = SharedThreads.pair(instance(), bob, alice)
      assert {:ok, %{id: ^id}} = SharedThreads.pair(instance(), alice, bob)

      assert {:ok, %{archived_by_you: false}} =
               SharedThreads.unarchive(instance(), alice, pair.id)
    end
  end

  describe "reading" do
    test "get, people and messages answer only a seated person; to anyone else, the administrator too, the thread is missing",
         %{alice: alice, bob: bob, carol: carol} do
      {:ok, _} = Sanctum.TestContext.ensure_platform(carol)
      thread = thread!(alice) |> seated!(alice, [bob])
      {:ok, _} = SharedThreads.post(instance(), alice, thread.id, "hello")
      id = thread.id

      assert {:ok, %{id: ^id, title: "Plans"}} = SharedThreads.get(instance(), bob, id)
      assert [%{user_id: ^alice}, %{user_id: ^bob}] = people!(bob, thread)

      assert {:ok, [%{content: "hello", author: ^alice}]} =
               SharedThreads.messages(instance(), bob, id)

      stranger = person!("stranger-#{System.unique_integer([:positive])}")

      for who <- [carol, stranger] do
        assert {:error, {:not_found, "Thread", ^id}} = SharedThreads.get(instance(), who, id)
        assert {:error, {:not_found, "Thread", ^id}} = SharedThreads.people(instance(), who, id)
        assert {:error, {:not_found, "Thread", ^id}} = SharedThreads.messages(instance(), who, id)
        assert {:ok, []} = SharedThreads.list(instance(), who)
      end

      # Closed, it answers the same to them, and its members still read it.
      close!(id)
      assert {:error, {:not_found, "Thread", ^id}} = SharedThreads.get(instance(), carol, id)
      assert {:ok, %{status: "archived"}} = SharedThreads.get(instance(), bob, id)

      missing = "sth_" <> Ecto.UUID.generate()

      assert {:error, {:not_found, "Thread", ^missing}} =
               SharedThreads.get(instance(), alice, missing)
    end

    test "list answers the person's threads, active and closed, and a pair names the other person",
         %{alice: alice, bob: bob} do
      plans = thread!(alice, "Plans") |> seated!(alice, [bob])
      old = thread!(alice, "Old")
      close!(old.id)
      {:ok, pair} = SharedThreads.pair(instance(), alice, bob)

      assert {:ok, threads} = SharedThreads.list(instance(), alice)
      assert Enum.sort(Enum.map(threads, & &1.id)) == Enum.sort([plans.id, old.id, pair.id])

      assert %{kind: "pair", with: %{user_id: ^bob, name: bob_name}} =
               Enum.find(threads, &(&1.id == pair.id))

      assert bob_name == Users.public_name(instance(), bob)
      refute Map.has_key?(Enum.find(threads, &(&1.id == plans.id)), :with)

      assert {:ok, bobs} = SharedThreads.list(instance(), bob)
      assert Enum.sort(Enum.map(bobs, & &1.id)) == Enum.sort([plans.id, pair.id])
      assert %{with: %{user_id: ^alice}} = Enum.find(bobs, &(&1.id == pair.id))
    end

    test "an athanor's daily and workspace thread, the caller's own or another person's, answer every operation as a missing thread and take nothing",
         %{alice: alice, bob: bob, carol: carol} do
      owned = own_threads!(alice) ++ own_threads!(bob)
      before = for {id, _line} <- owned, do: held(id)
      alice_athanor = Sanctum.Test.People.athanor!(alice).id
      file = [%{filename: "x.txt", media_type: "text/plain", bytes: "x"}]
      invited = identifier()

      for {id, line} <- owned do
        missing = {:error, {:not_found, "Thread", id}}

        assert SharedThreads.get(instance(), alice, id) == missing
        assert SharedThreads.people(instance(), alice, id) == missing
        assert SharedThreads.messages(instance(), alice, id) == missing
        assert SharedThreads.tail(instance(), alice, id, 10) == missing
        assert SharedThreads.attachment(instance(), alice, id, line, "0-x.txt") == missing
        assert SharedThreads.rename(instance(), alice, id, "Mine") == missing
        assert SharedThreads.archive(instance(), alice, id) == missing
        assert SharedThreads.unarchive(instance(), alice, id) == missing
        assert SharedThreads.leave(instance(), alice, id, false) == missing
        assert SharedThreads.add(instance(), alice, id, user_id: carol) == missing
        assert SharedThreads.add(instance(), alice, id, identifier: invited) == missing
        assert SharedThreads.remove(instance(), alice, id, user_id: bob) == missing
        assert SharedThreads.remove(instance(), alice, id, user_id: alice) == missing
        assert SharedThreads.withdraw(instance(), alice, id, invited) == missing
        assert SharedThreads.post(instance(), alice, id, "words", file) == missing
        assert SharedThreads.mark_read(instance(), alice, id) == missing

        assert SharedThreads.seat_invited(instance(), id, carol, alice, fn -> :ok end) ==
                 {:error, :not_found}

        assert SharedThreads.listings(instance(), id, [alice]) ==
                 [{alice, alice_athanor, :removed}]
      end

      assert for({id, _line} <- owned, do: held(id)) == before
    end
  end

  describe "listed/2 and listings/3" do
    test "listed names the open threads by what their people are called, never an address, " <>
           "and a pair's other person as list does",
         %{alice: alice, bob: bob} do
      plans = thread!(alice, "Plans") |> seated!(alice, [bob])
      old = thread!(alice, "Old")
      close!(old.id)
      {:ok, pair} = SharedThreads.pair(instance(), alice, bob)

      # A person with no display name is never called by their address.
      {:ok, nameless} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|st-nameless-#{System.unique_integer([:positive])}",
          provider: "github",
          email: "nameless@example.com",
          verified: true
        })

      {:ok, :added} = SharedThreads.add(instance(), alice, plans.id, user_id: nameless.id)
      {:ok, _} = SharedThreads.post(instance(), bob, plans.id, "SAID-IN-PLANS")

      assert {:ok, listed} = SharedThreads.listed(instance(), alice)
      assert Enum.map(listed, & &1.id) == [plans.id, pair.id]

      assert [
               %{
                 title: "Plans",
                 people: [alice_name, bob_name, "someone"],
                 waits_on_you: false,
                 last_activity: %DateTime{},
                 unread: 1
               },
               %{title: pair_name, people: [_, _], unread: 0}
             ] = listed

      assert {alice_name, bob_name} ==
               {Users.public_name(instance(), alice), Users.public_name(instance(), bob)}

      # A pair's name is its other person's.
      assert pair_name == bob_name

      # A pair names the other person as `list/2` does; a thread with people
      # names no one.
      {:ok, threads} = SharedThreads.list(instance(), alice)
      assert [%{with: nil}, %{with: %{user_id: ^bob} = other}] = listed
      assert other == Enum.find(threads, &(&1.id == pair.id)).with

      assert {:ok, %{email: "nameless@example.com"}} = Users.get(instance(), nameless.id)
      refute inspect(listed) =~ "@example.com"
      refute inspect(listed) =~ "SAID-IN-PLANS"
    end

    # The one name: a place by its title, and by its title, its other
    # people and its day where another place its reader sits in holds the
    # same title; a pair by its other person. A list, a listing and a read
    # of the thread give the same name.
    test "a thread's name is its title, with its people and day where the reader sits in " <>
           "another place of that title, and a pair's is its other person",
         %{alice: alice, bob: bob, carol: carol} do
      by_bob = thread!(alice, "Studio") |> seated!(alice, [bob])
      by_carol = thread!(alice, "Studio") |> seated!(alice, [carol])
      other = thread!(alice, "Other") |> seated!(alice, [bob])
      {:ok, pair} = SharedThreads.pair(instance(), alice, carol)
      day = Calendar.strftime(by_bob.created_at, "%-d %B")
      [bob_name, carol_name] = for id <- [bob, carol], do: Users.public_name(instance(), id)

      named = %{
        by_bob.id => "Studio, with #{bob_name}, made #{day}",
        by_carol.id => "Studio, with #{carol_name}, made #{day}",
        other.id => "Other",
        pair.id => carol_name
      }

      assert {:ok, listed} = SharedThreads.listed(instance(), alice)
      assert Map.new(listed, &{&1.id, &1.title}) == named

      for id <- Map.keys(named) do
        assert [{^alice, _, %{title: title}}] = SharedThreads.listings(instance(), id, [alice])
        assert title == named[id]
        assert {:ok, %{name: ^title}} = SharedThreads.get(instance(), alice, id)
      end

      # Bob sits in one Studio alone: his reads it by its title.
      assert {:ok, %{name: "Studio"}} = SharedThreads.get(instance(), bob, by_bob.id)

      assert [{^bob, _, %{title: "Studio"}}] =
               SharedThreads.listings(instance(), by_bob.id, [bob])
    end

    # Who sees whom on a CYFR: a person reads the names of everyone
    # admitted to it, never their own, an address or a handle, and never a
    # person denied here.
    test "people_here names everyone admitted to this CYFR but the reader, by name alone, and " <>
           "no one denied here",
         %{alice: alice, bob: bob, carol: carol, dave: dave} do
      {:ok, denied} = Users.get(instance(), dave)
      {:ok, _denied} = Users.deny(instance(), denied)

      assert {:ok, %{people: people, more: 0}} = SharedThreads.people_here(instance(), alice)
      ids = Enum.map(people, & &1.user_id)
      assert bob in ids and carol in ids
      refute alice in ids
      refute dave in ids

      for person <- people, do: assert(Enum.sort(Map.keys(person)) == [:name, :user_id])
      assert %{name: name} = Enum.find(people, &(&1.user_id == bob))
      assert name == Users.public_name(instance(), bob)
      refute inspect(people) =~ "@example.com"
    end

    # Admitted is the door's word, read from the door: a person whose last
    # allow was removed, whom the door calls no longer admitted, is neither
    # listed nor paired with, whatever their row's standing says.
    test "people_here and pair ask the door's own admission: a person whose last allow was " <>
           "removed is neither listed nor paired with",
         %{alice: alice, bob: bob} do
      allow = Sanctum.Test.People.admit!(bob)
      {:ok, _removed} = Sanctum.Door.Store.remove(instance(), allow.id, "allow")
      {:ok, row} = Users.get(instance(), bob)
      assert row.status == "active"
      assert {:error, :not_allowed} = Sanctum.Door.admit_person(instance(), row)

      assert {:ok, %{people: people}} = SharedThreads.people_here(instance(), alice)
      refute Enum.any?(people, &(&1.user_id == bob))

      assert {:error, {:shared_thread, :not_admitted}} =
               SharedThreads.pair(instance(), alice, bob)

      assert {:error, {:shared_thread, :not_admitted}} =
               SharedThreads.pair(instance(), bob, alice)
    end

    # A cut list says it is cut: past one page of people the read counts
    # the rest, so no one the door admits is left unsaid.
    @tag timeout: 300_000
    test "people_here past one page names a page and counts everyone beyond it",
         %{alice: alice} do
      {:ok, _} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", "ops")
      n = System.unique_integer([:positive])
      for k <- 1..Arca.Users.max_page(), do: person!("member-#{n}-#{k}")

      {:ok, admitted} =
        Arca.Users.admitted(Prima.Actor.system(instance()), alice)

      assert length(admitted.people) == Arca.Users.max_page()

      assert {:ok, %{people: people, more: more}} = SharedThreads.people_here(instance(), alice)
      assert length(people) == Arca.Users.max_page()
      # The page and the count together are everyone here but the reader:
      # the setup's three others and the page's worth made here.
      assert more == 3
    end

    # No one past the cut is out of reach: the name typed finds the
    # people the door admits whose name holds it, past the page too, by
    # the same rule and bound as the list.
    @tag timeout: 300_000
    test "people_here with a name finds anyone admitted past the page whose name holds it",
         %{alice: alice} do
      n = System.unique_integer([:positive])
      for k <- 1..Arca.Users.max_page(), do: person!("member-#{n}-#{k}")
      last = person!("member-#{n}-last")

      assert {:ok, %{people: page, more: 4}} = SharedThreads.people_here(instance(), alice)
      refute Enum.any?(page, &(&1.user_id == last))

      assert {:ok, %{people: [%{user_id: ^last, name: "member-" <> _}], more: 0}} =
               SharedThreads.people_here(instance(), alice, "MEMBER-#{n}-LAST")

      # Bounded and counted as the list is.
      assert {:ok, %{people: found, more: 1}} =
               SharedThreads.people_here(instance(), alice, "member-#{n}-")

      assert length(found) == Arca.Users.max_page()
    end

    # The name matched is the one a person is shown by, and the door's
    # admission still decides who is found.
    test "people_here with a name matches the name a person is shown by, admitted people alone",
         %{alice: alice, bob: bob, dave: dave} do
      n = System.unique_integer([:positive])

      {:ok, handled} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|st-handled-#{n}",
          provider: "github",
          email: "hidden-#{n}@example.com",
          verified: true
        })

      Sanctum.Test.People.admit!(handled)
      {:ok, _} = Users.set_namespace(instance(), handled, "found-#{n}")
      {:ok, named} = Users.get(instance(), bob)
      {:ok, _} = Users.set_namespace(instance(), named, "unshown-#{n}")
      {:ok, denied} = Users.get(instance(), dave)
      {:ok, _denied} = Users.deny(instance(), denied)

      found = fn text ->
        {:ok, %{people: people}} = SharedThreads.people_here(instance(), alice, text)
        Enum.map(people, & &1.user_id)
      end

      assert found.("@found-#{n}") == [handled.id]
      assert found.("hidden-#{n}") == []
      assert found.("unshown-#{n}") == []
      assert found.("dave-") == []
      assert found.("%") == []
      assert bob in found.("BOB-")
      assert length(found.("  ")) == length(found.(nil))
    end

    # A publication names the chat's people once for the publication: its
    # reads of people grow with the chat's people, never with its people
    # times the other chats each of them sits in.
    test "listings names the chat's people once: another chat of the same people reads no one more",
         %{alice: alice} do
      n = System.unique_integer([:positive])
      others = for k <- 1..8, do: person!("pub-#{n}-#{k}")
      everyone = [alice | others]
      chat = thread!(alice, "Team") |> seated!(alice, others)

      reads = fn ->
        {rows, %{by_source: by}} =
          Arca.Test.QueryCounter.count(fn ->
            SharedThreads.listings(instance(), chat.id, everyone)
          end)

        assert length(rows) == length(everyone)
        Map.get(by, "users", 0)
      end

      first = reads.()
      assert first <= length(everyone)

      thread!(alice, "Elsewhere") |> seated!(alice, others)
      assert reads.() == first
    end

    # One name, one place: list, listed and get give a thread the one
    # name, a pair its other person's and two chats of one title apart.
    test "list, listed and get give one name: a pair its other person's, two chats of one title apart",
         %{alice: alice, bob: bob, carol: carol} do
      {:ok, pair} = SharedThreads.pair(instance(), alice, bob)
      one = thread!(alice, "Studio") |> seated!(alice, [bob])
      two = thread!(alice, "Studio") |> seated!(alice, [carol])
      {:ok, listed} = SharedThreads.listed(instance(), alice)
      {:ok, list} = SharedThreads.list(instance(), alice)

      names =
        for id <- [pair.id, one.id, two.id] do
          {:ok, %{name: name}} = SharedThreads.get(instance(), alice, id)
          assert Enum.find(listed, &(&1.id == id)).title == name
          assert Enum.find(list, &(&1.id == id)).name == name
          name
        end

      assert [pair_name, one_name, two_name] = names
      assert pair_name == Users.public_name(instance(), bob)
      refute one_name == two_name
    end

    # A person is one name wherever a chat names them: the pair's name and
    # its people read the same, and an address never.
    test "a pair's people name its other person as the pair does, never by an address",
         %{alice: alice} do
      n = System.unique_integer([:positive])

      {:ok, peer} =
        Sanctum.Test.People.linked(%{
          id: "github|https://github.com|st-peer-#{n}",
          provider: "github",
          email: "peer-#{n}@example.com",
          verified: true
        })

      Sanctum.Test.People.admit!(peer)
      {:ok, peer} = Users.set_namespace(instance(), peer, "peer-#{n}")
      {:ok, pair} = SharedThreads.pair(instance(), alice, peer.id)

      assert {:ok, %{name: "@peer-" <> _ = name}} = SharedThreads.get(instance(), alice, pair.id)
      assert %{name: ^name} = Enum.find(people!(alice, pair), &(&1[:user_id] == peer.id))
      refute inspect(people!(alice, pair)) =~ "@example.com"
    end

    test "listings tells each person, in their own athanor, what they list of the thread now",
         %{alice: alice, bob: bob} do
      thread = thread!(alice, "Plans") |> seated!(alice, [bob])
      outsider = remote!(identifier())
      alice_athanor = Sanctum.Test.People.athanor!(alice).id
      bob_athanor = Sanctum.Test.People.athanor!(bob).id
      {:ok, _} = SharedThreads.post(instance(), bob, thread.id, "hello")

      # A person with no athanor of their own keeps no list, and each
      # person's listing counts what is unread to them alone.
      assert [
               {^alice, ^alice_athanor, %{id: id, people: [_, _], unread: 1}},
               {^bob, ^bob_athanor, %{unread: 0}}
             ] = SharedThreads.listings(instance(), thread.id, [alice, bob, outsider.id])

      assert id == thread.id

      # The announcement's listing holds what the stream of a reader CYFR
      # does not run declares, a pair's too, and names no one beside it.
      {:ok, pair} = SharedThreads.pair(instance(), alice, bob)

      for {_, _, listing} <-
            SharedThreads.listings(instance(), thread.id, [alice]) ++
              SharedThreads.listings(instance(), pair.id, [alice, bob]) do
        assert Enum.sort(Map.keys(listing)) ==
                 Enum.sort(~w(id title tags people last_activity waits_on_you unread archived)a)
      end

      {:ok, _} = SharedThreads.leave(instance(), bob, thread.id, false)

      assert [{^alice, _, %{people: [_]}}, {^bob, _, :removed}] =
               SharedThreads.listings(instance(), thread.id, [alice, bob])

      close!(thread.id)
      assert [{^alice, _, :removed}] = SharedThreads.listings(instance(), thread.id, [alice])
      assert [{^alice, _, :removed}] = SharedThreads.listings(instance(), "sth_gone", [alice])
    end

    test "a chat one person archived leaves their list for its Archived filter and their lines, " <>
           "and stays in the others' lists",
         %{alice: alice, bob: bob} do
      thread = thread!(alice, "Plans") |> seated!(alice, [bob])
      id = thread.id
      {:ok, _} = SharedThreads.post(instance(), alice, id, "said")

      assert {:ok, %{archived_by_you: true, status: "active"}} =
               SharedThreads.archive(instance(), bob, id)

      assert {:ok, [%{id: ^id, archived: true, unread: 1}]} =
               SharedThreads.listed(instance(), bob)

      assert {:ok, [%{id: ^id, archived: false}]} = SharedThreads.listed(instance(), alice)

      assert [{^alice, _, %{archived: false}}, {^bob, _, %{archived: true}}] =
               SharedThreads.listings(instance(), id, [alice, bob])

      assert {:error, {:not_found, "Thread", ^id}} = SharedThreads.tail(instance(), bob, id, 2)
      assert {:ok, %{messages: [_]}} = SharedThreads.tail(instance(), alice, id, 2)

      # It goes on for the others, and stays archived for its archiver.
      assert {:ok, _} = SharedThreads.post(instance(), alice, id, "still here")
      assert {:ok, [%{archived: true, unread: 2}]} = SharedThreads.listed(instance(), bob)

      assert {:ok, %{archived_by_you: false}} = SharedThreads.unarchive(instance(), bob, id)
      assert {:ok, [%{archived: false}]} = SharedThreads.listed(instance(), bob)
      assert {:ok, %{messages: [_, _]}} = SharedThreads.tail(instance(), bob, id, 2)
    end
  end

  describe "mark_read/3" do
    test "another person's post is unread to the person until they mark the thread, and their own never is",
         %{alice: alice, bob: bob} do
      thread = thread!(alice) |> seated!(alice, [bob])

      unread = fn ->
        for who <- [alice, bob] do
          {:ok, listed} = SharedThreads.listed(instance(), who)
          Enum.find_value(listed, &(&1.id == thread.id and &1.unread))
        end
      end

      assert unread.() == [0, 0]

      {:ok, _} = SharedThreads.post(instance(), bob, thread.id, "one")
      assert unread.() == [1, 0]

      {:ok, _} = SharedThreads.post(instance(), bob, thread.id, "two")
      assert unread.() == [2, 0]

      assert :ok = SharedThreads.mark_read(instance(), alice, thread.id)
      assert unread.() == [0, 0]

      {:ok, _} = SharedThreads.post(instance(), alice, thread.id, "three")
      assert unread.() == [0, 1]

      # A mark already at the newest message stands, and answers alike.
      assert :ok = SharedThreads.mark_read(instance(), alice, thread.id)
      assert unread.() == [0, 1]

      assert {:ok, %{read_seq: 3}} = SharedThreads.tail(instance(), alice, thread.id, 1)
    end

    test "a person not seated marks nothing, and hears the thread missing",
         %{alice: alice, bob: bob, carol: carol} do
      thread = thread!(alice) |> seated!(alice, [bob])
      {:ok, _} = SharedThreads.post(instance(), alice, thread.id, "hello")
      {:ok, _} = SharedThreads.leave(instance(), bob, thread.id, false)
      id = thread.id

      for who <- [bob, carol] do
        assert {:error, {:not_found, "Thread", ^id}} =
                 SharedThreads.mark_read(instance(), who, id)
      end

      assert {:error, {:not_found, "Thread", "sth_gone"}} =
               SharedThreads.mark_read(instance(), alice, "sth_gone")
    end
  end

  describe "tail/4 and people_in_threads_with/2" do
    test "tail reads the reader's mark, what is unread to them and the newest messages, of a thread their list names alone",
         %{alice: alice, bob: bob, carol: carol} do
      thread = thread!(alice) |> seated!(alice, [bob])
      id = thread.id
      for n <- 1..2, do: {:ok, _} = SharedThreads.post(instance(), alice, id, "line #{n}")
      :ok = SharedThreads.mark_read(instance(), bob, id)
      for n <- 3..4, do: {:ok, _} = SharedThreads.post(instance(), alice, id, "line #{n}")
      {:ok, _} = SharedThreads.post(instance(), bob, id, "mine")

      assert {:ok, %{read_seq: 2, unread: 2, messages: tail}} =
               SharedThreads.tail(instance(), bob, id, 2)

      assert Enum.map(tail, & &1.content) == ["line 4", "mine"]
      assert [%{seq: 4, author: ^alice}, %{seq: 5, author: ^bob}] = tail

      assert {:error, {:not_found, "Thread", ^id}} = SharedThreads.tail(instance(), carol, id, 2)

      # A closed thread is not on the list, so not read either.
      close!(id)
      assert {:ok, []} = SharedThreads.listed(instance(), bob)
      assert {:error, {:not_found, "Thread", ^id}} = SharedThreads.tail(instance(), bob, id, 2)
    end

    test "people_in_threads_with names everyone seated with the person in an active thread, by name",
         %{alice: alice, bob: bob, carol: carol, dave: dave} do
      # Made last, named first: the order is the name's, not the row's.
      aaron = person!("aaron-#{System.unique_integer([:positive])}")
      one = thread!(alice) |> seated!(alice, [dave, aaron])
      thread!(alice, "Again") |> seated!(alice, [dave])
      # An invitation is no seat, and a closed thread no place to share.
      {:ok, :added} = SharedThreads.add(instance(), alice, one.id, identifier: identifier())
      closed = thread!(alice, "Closed") |> seated!(alice, [carol])
      close!(closed.id)
      thread!(bob, "Theirs") |> seated!(bob, [carol])

      assert {:ok, people} = SharedThreads.people_in_threads_with(instance(), alice)
      assert Enum.map(people, & &1.user_id) == [aaron, dave]

      assert [%{name: "aaron-" <> _, email: "aaron-" <> _} | _] = people
      assert {:ok, [%{user_id: ^carol}]} = SharedThreads.people_in_threads_with(instance(), bob)
    end
  end

  describe "add/4" do
    test "by user id seats the person, and again answers added with one seat",
         %{alice: alice, bob: bob} do
      thread = thread!(alice)

      assert {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, user_id: bob)
      assert {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, user_id: bob)
      assert seated_ids(bob, thread) == [alice, bob]

      nobody = Prima.UUID7.generate_id(Prima.PersonId.prefix())

      assert {:error, {:not_found, "Person", ^nobody}} =
               SharedThreads.add(instance(), alice, thread.id, user_id: nobody)
    end

    test "a person not seated adds no one", %{alice: alice, bob: bob, carol: carol} do
      thread = thread!(alice)
      id = thread.id

      assert {:error, {:not_found, "Thread", ^id}} =
               SharedThreads.add(instance(), bob, id, user_id: carol)

      assert seated_ids(alice, thread) == [alice]
    end

    test "by the identifier a person here holds seats them", %{alice: alice} do
      thread = thread!(alice)
      held = identifier()
      user = remote!(held)

      assert {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, identifier: held)
      assert seated_ids(alice, thread) == [alice, user.id]
      refute Enum.any?(people!(alice, thread), &(&1.status == "invited"))

      refute Enum.any?(
               elem({:ok, _} = Sanctum.Door.Store.requests(instance()), 1),
               &(&1.value == held)
             )
    end

    test "by an identifier no one here holds leaves an invitation and the door's request",
         %{alice: alice} do
      thread = thread!(alice)
      unknown = identifier()

      assert {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, identifier: unknown)
      assert {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, identifier: unknown)

      assert [%{identifier: ^unknown, status: "invited"}] =
               Enum.filter(people!(alice, thread), &(&1.status == "invited"))

      assert [%{kind: "identifier", status: "requested"}] =
               Enum.filter(
                 elem({:ok, _} = Sanctum.Door.Store.requests(instance()), 1),
                 &(&1.value == unknown)
               )

      # An identifier the door admits already queues nothing.
      admitted = identifier()
      {:ok, _} = Sanctum.Door.Store.allow(instance(), "identifier", admitted, "ops")
      assert {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, identifier: admitted)

      refute Enum.any?(
               elem({:ok, _} = Sanctum.Door.Store.requests(instance()), 1),
               &(&1.value == admitted)
             )

      assert Enum.any?(people!(alice, thread), &(&1[:identifier] == admitted))
    end

    test "a malformed identifier is refused and writes nothing", %{alice: alice} do
      thread = thread!(alice)

      for bad <- ["per_not-an-identifier", "someone", "per_" <> String.duplicate("a", 63)] do
        assert {:error, {:invalid_argument, _}} =
                 SharedThreads.add(instance(), alice, thread.id, identifier: bad)
      end

      assert people!(alice, thread) |> length() == 1
      assert elem({:ok, _} = Sanctum.Door.Store.requests(instance()), 1) == []
    end

    test "max_people_per_thread counts invitations and refuses past its cap",
         %{alice: alice, bob: bob, carol: carol} do
      Settings.put("max_people_per_thread", 3)
      thread = thread!(alice) |> seated!(alice, [bob])
      invited = identifier()
      {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, identifier: invited)

      assert {:error, {:limit_reached, :max_people_per_thread, 3}} =
               SharedThreads.add(instance(), alice, thread.id, user_id: carol)

      assert {:error, {:limit_reached, :max_people_per_thread, 3}} =
               SharedThreads.add(instance(), bob, thread.id, identifier: identifier())

      assert length(people!(alice, thread)) == 3

      # A withdrawn invitation frees its place.
      :ok = SharedThreads.withdraw(instance(), alice, thread.id, invited)
      assert {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, user_id: carol)
    end

    # Lib defect: `Arca.SharedThreadMembers.add/5` counts the cap before
    # the insert's conflict, so at the cap a seat or an invitation already
    # held is refused instead of answered `:added`, as `add/4` promises.
    test "at max_people_per_thread, a seat or an invitation already held is answered added",
         %{alice: alice, bob: bob} do
      Settings.put("max_people_per_thread", 3)
      thread = thread!(alice) |> seated!(alice, [bob])
      invited = identifier()
      {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, identifier: invited)

      assert {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, user_id: bob)
      assert {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, identifier: invited)
      assert length(people!(alice, thread)) == 3
    end

    test "a closed thread takes no one", %{alice: alice, bob: bob} do
      thread = thread!(alice)
      close!(thread.id)

      assert {:error, {:shared_thread, :archived}} =
               SharedThreads.add(instance(), alice, thread.id, user_id: bob)

      assert {:error, {:shared_thread, :archived}} =
               SharedThreads.add(instance(), alice, thread.id, identifier: identifier())
    end
  end

  describe "remove, withdraw, leave and unarchive" do
    test "a member removes another member", %{alice: alice, bob: bob, carol: carol} do
      thread = thread!(alice) |> seated!(alice, [bob, carol])
      id = thread.id

      assert :ok = SharedThreads.remove(instance(), bob, id, user_id: carol)
      assert seated_ids(alice, thread) == [alice, bob]
      assert {:error, {:not_found, "Thread", ^id}} = SharedThreads.get(instance(), carol, id)

      assert {:error, {:not_found, "Member", ^carol}} =
               SharedThreads.remove(instance(), bob, id, user_id: carol)
    end

    test "withdraw takes back the door's request the invitation raised, once no other " <>
           "invitation holds it, and never one it did not raise",
         %{alice: alice, bob: bob} do
      [one, two] = for _ <- 1..2, do: thread!(alice) |> seated!(alice, [bob])
      invited = identifier()
      {:ok, :added} = SharedThreads.add(instance(), alice, one.id, identifier: invited)
      {:ok, :added} = SharedThreads.add(instance(), alice, two.id, identifier: invited)

      # The other thread's invitation still needs it; whoever withdraws the
      # last one, it goes.
      :ok = SharedThreads.withdraw(instance(), alice, one.id, invited)
      assert [%{status: "requested"}] = at_door(invited)
      :ok = SharedThreads.withdraw(instance(), bob, two.id, invited)
      assert at_door(invited) == []

      # A request the account's own sign-in left is its own.
      asked = identifier()
      {:ok, :created, _} = Sanctum.Door.Store.request(instance(), "identifier", asked, asked)
      {:ok, :added} = SharedThreads.add(instance(), alice, one.id, identifier: asked)
      :ok = SharedThreads.withdraw(instance(), alice, one.id, asked)
      assert [%{status: "requested"}] = at_door(asked)

      # One the administrator answered stands as they answered it.
      admitted = identifier()
      {:ok, :added} = SharedThreads.add(instance(), alice, one.id, identifier: admitted)
      {:ok, _} = Sanctum.Door.Store.allow(instance(), "identifier", admitted, "ops")
      :ok = SharedThreads.withdraw(instance(), alice, one.id, admitted)
      {:ok, entries} = Sanctum.Door.Store.list(instance())
      assert [%{status: "allowed"}] = Enum.filter(entries, &(&1.value == admitted))
    end

    test "withdraw removes an invitation, and finds none once its sign-in seated it",
         %{alice: alice} do
      thread = thread!(alice)
      pending = identifier()
      {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, identifier: pending)

      assert :ok = SharedThreads.withdraw(instance(), alice, thread.id, pending)
      assert people!(alice, thread) |> Enum.all?(&(&1.status == "active"))

      assert {:error, {:not_found, "Invitation", ^pending}} =
               SharedThreads.withdraw(instance(), alice, thread.id, pending)

      claimed = identifier()
      {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, identifier: claimed)
      user = remote!(claimed)
      assert {:ok, 1} = SharedThreads.activate_invited(instance(), user)

      assert {:error, {:not_found, "Invitation", ^claimed}} =
               SharedThreads.withdraw(instance(), alice, thread.id, claimed)

      assert user.id in seated_ids(alice, thread)
    end

    test "a person leaves rather than removes themselves; the last leave's read says it " <>
           "closes the thread, and it does",
         %{alice: alice, bob: bob} do
      thread = thread!(alice) |> seated!(alice, [bob])

      assert {:error, {:invalid_argument, _}} =
               SharedThreads.remove(instance(), alice, thread.id, user_id: alice)

      assert Enum.sort(seated_ids(bob, thread)) == Enum.sort([alice, bob])

      assert {:ok, %{last: false, windows: 0}} =
               SharedThreads.leave_effect(instance(), alice, thread.id)

      assert {:ok, %{ended: false, visits_revoked: 0}} =
               SharedThreads.leave(instance(), alice, thread.id, false)

      assert {:ok, %{last: true}} = SharedThreads.leave_effect(instance(), bob, thread.id)

      # Told it closes the thread, someone added meanwhile: refused.
      _thread = seated!(thread, bob, [alice])
      assert {:error, {:conflict, _}} = SharedThreads.leave(instance(), bob, thread.id, true)
      {:ok, %{ended: false}} = SharedThreads.leave(instance(), alice, thread.id, false)

      assert {:ok, %{ended: true}} = SharedThreads.leave(instance(), bob, thread.id, true)
      assert status!(thread.id) == "archived"

      assert {:error, {:not_found, "Thread", _}} =
               SharedThreads.leave(instance(), bob, thread.id, false)
    end

    test "an archive is its archiver's alone: the thread goes on for the others, and only they bring it back",
         %{alice: alice, bob: bob} do
      thread = thread!(alice) |> seated!(alice, [bob])

      assert {:ok, %{status: "active", archived_by_you: true}} =
               SharedThreads.archive(instance(), alice, thread.id)

      assert status!(thread.id) == "active"
      assert {:ok, %{archived_by_you: false}} = SharedThreads.get(instance(), bob, thread.id)
      assert {:ok, %{title: "Again"}} = SharedThreads.rename(instance(), bob, thread.id, "Again")
      assert {:ok, _} = SharedThreads.post(instance(), bob, thread.id, "on")

      # Bob's bringing back is Bob's alone: Alice's archive stands.
      assert {:ok, %{archived_by_you: false}} =
               SharedThreads.unarchive(instance(), bob, thread.id)

      assert {:ok, %{archived_by_you: true}} = SharedThreads.get(instance(), alice, thread.id)

      assert {:ok, %{archived_by_you: false}} =
               SharedThreads.unarchive(instance(), alice, thread.id)
    end
  end

  describe "what is said" do
    test "a member posts words, and the people read them in order", %{alice: alice, bob: bob} do
      thread = thread!(alice) |> seated!(alice, [bob])

      assert {:ok, %{seq: 1, author: ^alice, content: "hi", attachments: []}} =
               SharedThreads.post(instance(), alice, thread.id, "hi")

      assert {:ok, %{seq: 2}} = SharedThreads.post(instance(), bob, thread.id, "hello")

      assert {:ok, [%{content: "hi"}, %{content: "hello", author: ^bob}]} =
               SharedThreads.messages(instance(), alice, thread.id)

      assert {:ok, [%{seq: 2}]} =
               SharedThreads.messages(instance(), alice, thread.id, after_seq: 1)

      assert {:error, {:invalid_argument, _}} =
               SharedThreads.post(instance(), alice, thread.id, "")
    end

    test "a line said aloud keeps its provenance and nothing else of what it was given; a post keeps none",
         %{alice: alice, bob: bob} do
      thread = thread!(alice) |> seated!(alice, [bob])
      from = %{"thread_id" => "thread_own", "message_id" => "msg_own"}

      aloud = %{
        "aloud_from" => from,
        "shared_agent" => true,
        "attachments" => [%{"stored_name" => "0-forged"}],
        "author" => bob
      }

      assert {:ok, said} = SharedThreads.post(instance(), alice, thread.id, "my line", [], aloud)
      assert said.attachments == []

      assert {:ok, %{author: ^alice, payload: payload}} =
               Arca.SharedMessages.get(Prima.Actor.system(instance()), thread.id, alice, said.id)

      assert payload == %{"aloud_from" => from, "shared_agent" => true}

      file = %{filename: "a.txt", media_type: "text/plain", bytes: "a"}
      assert {:ok, posted} = SharedThreads.post(instance(), alice, thread.id, "plain", [file])

      assert {:ok, %{payload: payload}} =
               Arca.SharedMessages.get(
                 Prima.Actor.system(instance()),
                 thread.id,
                 alice,
                 posted.id
               )

      assert Map.keys(payload) == ["attachments"]

      assert {:ok, words} = SharedThreads.post(instance(), alice, thread.id, "words")

      assert {:ok, %{payload: payload}} =
               Arca.SharedMessages.get(Prima.Actor.system(instance()), thread.id, alice, words.id)

      assert payload == %{}
    end

    test "a message's files are stored under it and read back by a member alone",
         %{alice: alice, bob: bob, carol: carol} do
      thread = thread!(alice) |> seated!(alice, [bob])
      id = thread.id

      files = [
        %{filename: "notes.txt", media_type: "text/plain", bytes: "the notes"},
        %{filename: "../a b.csv", media_type: nil, bytes: "1,2"}
      ]

      assert {:ok, message} = SharedThreads.post(instance(), alice, id, "see these", files)

      assert [
               %{
                 "filename" => "notes.txt",
                 "stored_name" => first,
                 "media_type" => "text/plain",
                 "size" => 9
               },
               %{"filename" => ".._a b.csv", "stored_name" => second, "size" => 3}
             ] = message.attachments

      assert {:ok, "the notes"} =
               Arca.get(Prima.Actor.system(instance()), ["shared", id, message.id, first])

      assert {:ok, %{filename: "notes.txt", media_type: "text/plain", bytes: "the notes"}} =
               SharedThreads.attachment(instance(), bob, id, message.id, first)

      assert {:ok, %{bytes: "1,2"}} =
               SharedThreads.attachment(instance(), alice, id, message.id, second)

      assert {:error, {:not_found, "Thread", ^id}} =
               SharedThreads.attachment(instance(), carol, id, message.id, first)

      assert {:error, {:not_found, "Attachment", "9-none"}} =
               SharedThreads.attachment(instance(), bob, id, message.id, "9-none")
    end

    test "a file over the per-file bound is refused with nothing stored, and that is the one bound",
         %{alice: alice} do
      thread = thread!(alice)
      assert %{max_file_bytes: max_bytes} = SharedThreads.limits()

      small = %{filename: "small.txt", media_type: "text/plain", bytes: "x"}
      big = %{filename: "big.bin", media_type: nil, bytes: :binary.copy(<<0>>, max_bytes + 1)}

      assert {:error, {:invalid_argument, _}} =
               SharedThreads.post(instance(), alice, thread.id, "big", [small, big])

      assert stored(thread.id) == []
      assert {:ok, []} = SharedThreads.messages(instance(), alice, thread.id)

      many = for n <- 1..11, do: %{small | filename: "#{n}.txt"}

      assert {:ok, %{attachments: refs}} =
               SharedThreads.post(instance(), alice, thread.id, "many", many)

      assert length(refs) == 11
    end

    test "a line over 32 KiB is refused before its files are stored, and one of 32 KiB lands",
         %{alice: alice} do
      thread = thread!(alice)
      assert SharedThreads.max_line_bytes() == 32 * 1024
      over = String.duplicate("a", 32 * 1024 + 1)
      file = %{filename: "with.txt", media_type: "text/plain", bytes: "with"}

      for files <- [[], [file]] do
        assert {:error,
                {:invalid_argument,
                 "This message is 33 KiB, and a message's words are at most 32 KiB. Send the text as a file instead."}} =
                 SharedThreads.post(instance(), alice, thread.id, over, files)
      end

      assert {%{last_message_at: nil}, [], [_seat], []} = held(thread.id)

      at = String.duplicate("a", 32 * 1024)
      assert {:ok, %{seq: 1, content: ^at}} = SharedThreads.post(instance(), alice, thread.id, at)
      assert {:ok, [%{content: ^at}]} = SharedThreads.messages(instance(), alice, thread.id)
    end

    test "a post to a closed thread is refused and leaves no file", %{alice: alice} do
      thread = thread!(alice)
      close!(thread.id)
      file = [%{filename: "late.txt", media_type: "text/plain", bytes: "late"}]

      assert {:error, {:shared_thread, :archived}} =
               SharedThreads.post(instance(), alice, thread.id, "late", file)

      assert {:error, {:shared_thread, :archived}} =
               SharedThreads.post(instance(), alice, thread.id, "late")

      assert stored(thread.id) == []
      assert {:ok, []} = SharedThreads.messages(instance(), alice, thread.id)
    end

    test "a person not seated posts nothing", %{alice: alice, bob: bob} do
      thread = thread!(alice)
      id = thread.id
      file = [%{filename: "x.txt", media_type: "text/plain", bytes: "x"}]

      assert {:error, {:not_found, "Thread", ^id}} =
               SharedThreads.post(instance(), bob, id, "hi", file)

      assert stored(id) == []
    end
  end

  describe "announcements" do
    setup do
      test = self()
      handler = "shared-thread-#{System.unique_integer([:positive])}"

      # A handler runs in the emitting process: an announcement a call made
      # here emits is in the mailbox when the call returns.
      :telemetry.attach_many(
        handler,
        [
          [:cyfr, :sanctum, :shared_thread, :changed],
          [:cyfr, :sanctum, :shared_thread, :posted],
          [:cyfr, :sanctum, :shared_thread, :read]
        ],
        fn [_, _, _, kind], _measurements, meta, _config -> send(test, {kind, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    test "a change is told to the thread's people and to anyone it took from it, a post to its people",
         %{alice: alice, bob: bob, carol: carol} do
      {:ok, thread} = SharedThreads.create(instance(), alice, "Plans")
      id = thread.id
      assert told(:changed, id) == [alice]

      {:ok, :added} = SharedThreads.add(instance(), alice, id, user_id: bob)
      assert told(:changed, id) == Enum.sort([alice, bob])

      {:ok, :added} = SharedThreads.add(instance(), alice, id, user_id: carol)
      assert told(:changed, id) == Enum.sort([alice, bob, carol])

      {:ok, _} = SharedThreads.post(instance(), bob, id, "hello")
      assert told(:posted, id) == Enum.sort([alice, bob, carol])

      {:ok, _} = SharedThreads.rename(instance(), alice, id, "Trip")
      assert told(:changed, id) == Enum.sort([alice, bob, carol])

      :ok = SharedThreads.remove(instance(), alice, id, user_id: carol)
      assert told(:changed, id) == Enum.sort([alice, bob, carol])

      {:ok, %{ended: false}} = SharedThreads.leave(instance(), bob, id, false)
      assert told(:changed, id) == Enum.sort([alice, bob])

      refute_received {_kind, %{thread_id: ^id}}
    end

    test "a read mark that moved is told to its person alone, and one that stood to no one",
         %{alice: alice, bob: bob} do
      {:ok, thread} = SharedThreads.create(instance(), alice, "Plans")
      id = thread.id
      assert told(:changed, id) == [alice]

      # Nothing posted yet: the mark stands at the start.
      assert :ok = SharedThreads.mark_read(instance(), alice, id)
      refute_received {:read, %{thread_id: ^id}}

      {:ok, :added} = SharedThreads.add(instance(), alice, id, user_id: bob)
      assert told(:changed, id) == Enum.sort([alice, bob])
      {:ok, _} = SharedThreads.post(instance(), bob, id, "hello")
      assert told(:posted, id) == Enum.sort([alice, bob])

      assert :ok = SharedThreads.mark_read(instance(), alice, id)
      assert told(:read, id) == [alice]

      assert :ok = SharedThreads.mark_read(instance(), alice, id)
      refute_received {_kind, %{thread_id: ^id}}
    end

    test "a person's own archive and its bringing back are told to that person alone",
         %{alice: alice, bob: bob} do
      {:ok, thread} = SharedThreads.create(instance(), alice, "Plans")
      id = thread.id
      {:ok, :added} = SharedThreads.add(instance(), alice, id, user_id: bob)
      told(:changed, id)
      told(:changed, id)

      {:ok, _} = SharedThreads.archive(instance(), bob, id)
      assert told(:changed, id) == [bob]

      {:ok, _} = SharedThreads.unarchive(instance(), bob, id)
      assert told(:changed, id) == [bob]

      refute_received {_kind, %{thread_id: ^id}}
    end
  end

  describe "the page and the seat's switch" do
    @digest "sha256:" <> String.duplicate("f", 64)

    defp ctx!(user_id) do
      Sanctum.Context.build(
        instance: instance(),
        user_id: user_id,
        athanor_id: Sanctum.Test.People.athanor!(user_id).id,
        scope: :athanor,
        authenticated: true,
        auth_method: :session,
        via: :screen
      )
    end

    defp canvas,
      do: %Prima.Manifest.Tincture{desktop: %Prima.Manifest.Tincture.Desktop{}}

    # A canvas version of `user_id`'s own: its files in their athanor and
    # the version as its resolver reads it.
    defp version!(user_id, declaration \\ canvas()) do
      ctx = ctx!(user_id)
      dir = Prima.EntryPath.version_dir("t", "acme", "board", "1.0.0")

      {:ok, _} =
        Arca.Overlay.commit_unit(
          Sanctum.Context.actor(ctx),
          dir,
          {:files,
           [
             {["index.html"], "<p>board</p>"},
             {["cyfr-manifest.json"], ~s({"name":"board","tincture":{"canvas":{}}})}
           ]},
          cap: :exempt
        )

      %{
        reference: %{publisher: "acme", name: "board", version: "1.0.0"},
        version_digest: @digest,
        manifest: %{"tincture" => %{"canvas" => %{}, "entry" => "index.html"}},
        declaration: declaration
      }
    end

    # An Aqua's turn of `user_id`'s, accepted in their daily thread and
    # started under their athanor's standing: the one a placement is made
    # in (`threads.page`).
    defp turn!(user_id) do
      actor = Sanctum.Context.actor(ctx!(user_id))
      {:ok, day} = Arca.Test.Days.thread(actor)

      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(actor, day.id, %{
          message: %{author: user_id, sent_by: "person", content: "place the board"},
          turn: %{agent: "aqua", requested_by: user_id, origin: :interactive}
        })

      {:ok, turn} =
        Arca.TurnStorage.start(actor, turn.id, %{
          grant: Arca.Test.Actor.grant(actor.athanor_id),
          verify: &Arca.Test.Actor.admits/1,
          recovery_limit: 3,
          fence: turn.fence
        })

      %{turn_id: turn.id, fence: turn.fence}
    end

    defp frame!(user_id, thread_id, digest \\ @digest) do
      actor = %{Sanctum.Context.actor(ctx!(user_id)) | user_id: user_id}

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
          thread: thread_id
        })

      row.id
    end

    # Every frame revocation told, as `{user_id, credential_id}`.
    defp told_revocations do
      test = self()
      handler = "g2-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:cyfr, :sanctum, :frame_credential, :changed],
        fn _event, _measure, %{user_id: user, credential_id: id, change: :revoked}, _ ->
          send(test, {:revoked, user, id})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    test "a member's Aqua places a canvas of theirs; every seat reads it whatever they installed, and it stays after the placer leaves",
         %{alice: alice, bob: bob, carol: carol} do
      thread = thread!(alice) |> seated!(alice, [bob, carol])
      id = thread.id
      missing = {:error, {:not_found, "Page", id}}
      assert SharedThreads.page(instance(), carol, id) == missing

      assert {:ok, %{id: ^id}} = SharedThreads.set_page(id, ctx!(bob), version!(bob), turn!(bob))

      for who <- [alice, carol] do
        assert {:ok,
                %{
                  reference: %{publisher: "acme", name: "board", version: "1.0.0"},
                  version_digest: @digest,
                  manifest: %{"tincture" => %{"canvas" => %{}}},
                  segments: ["shared", ^id, "page", _hex, "files"] = segments
                }} = SharedThreads.page(instance(), who, id)

        assert {:ok, "<p>board</p>"} =
                 Arca.get(Prima.Actor.system(instance()), segments ++ ["index.html"])
      end

      {:ok, _} = SharedThreads.leave(instance(), bob, id, false)
      assert {:ok, %{version_digest: @digest}} = SharedThreads.page(instance(), carol, id)

      assert {:error, {:not_found, "Thread", ^id}} = SharedThreads.page(instance(), bob, id)
    end

    test "a placement answers the placer's own archive as get/3 does", %{alice: alice, bob: bob} do
      %{id: id} = thread!(alice) |> seated!(alice, [bob])
      {:ok, _} = SharedThreads.archive(instance(), alice, id)

      assert {:ok, %{id: ^id, archived_by_you: true}} =
               SharedThreads.set_page(id, ctx!(alice), version!(alice), turn!(alice))

      assert {:ok, %{id: ^id, archived_by_you: false}} =
               SharedThreads.set_page(id, ctx!(bob), version!(bob), turn!(bob))

      assert {:ok, %{archived_by_you: true}} = SharedThreads.get(instance(), alice, id)
    end

    test "a placement is refused outside a turn, in a closed thread, to someone not seated and for a version that is no canvas, writing nothing",
         %{alice: alice, bob: bob} do
      thread = thread!(alice)
      id = thread.id

      assert {:error, {:not_found, "Thread", ^id}} =
               SharedThreads.set_page(id, ctx!(bob), version!(bob), turn!(bob))

      # A seated person's own act places no page: only an Aqua's turn does,
      # and the making's copy.
      assert {:error, :not_in_a_turn} =
               SharedThreads.set_page(id, ctx!(alice), version!(alice), nil)

      assert {:error, {:invalid_argument, _}} =
               SharedThreads.set_page(
                 id,
                 ctx!(alice),
                 version!(alice, %Prima.Manifest.Tincture{}),
                 turn!(alice)
               )

      close!(id)

      assert {:error, {:shared_thread, :archived}} =
               SharedThreads.set_page(id, ctx!(alice), version!(alice), turn!(alice))

      assert {:ok, %{page_ref: nil}} = Arca.SharedThreads.get(Prima.Actor.system(instance()), id)
      assert stored(id) == []
    end

    test "a close by the last leave, a removal and a page replaced each tell every revoked frame's owner",
         %{alice: alice, bob: bob, carol: carol} do
      told_revocations()
      thread = thread!(alice) |> seated!(alice, [bob, carol])
      {:ok, _} = SharedThreads.set_page(thread.id, ctx!(alice), version!(alice), turn!(alice))

      carols = frame!(carol, thread.id)
      :ok = SharedThreads.remove(instance(), alice, thread.id, user_id: carol)
      assert_received {:revoked, ^carol, ^carols}

      bobs = frame!(bob, thread.id)
      other = %{version!(alice) | version_digest: "sha256:" <> String.duplicate("e", 64)}
      {:ok, _} = SharedThreads.set_page(thread.id, ctx!(alice), other, turn!(alice))
      assert_received {:revoked, ^bob, ^bobs}

      alices = frame!(alice, thread.id, other.version_digest)
      {:ok, %{ended: false}} = SharedThreads.leave(instance(), bob, thread.id, false)
      {:ok, %{ended: true}} = SharedThreads.leave(instance(), alice, thread.id, true)
      assert_received {:revoked, ^alice, ^alices}
      refute_received {:revoked, _, _}
    end

    test "tell_aqua/4 sets the person's own switch, which their own entry among the people carries alone",
         %{alice: alice, bob: bob, carol: carol} do
      thread = thread!(alice) |> seated!(alice, [bob])

      assert {:ok, %{tell_aqua: true}} = SharedThreads.tell_aqua(instance(), bob, thread.id, true)

      people = people!(bob, thread)
      assert [%{tell_aqua: true}] = for(%{user_id: ^bob} = p <- people, do: p)
      refute Enum.any?(people, &match?(%{user_id: ^alice, tell_aqua: _}, &1))

      assert [%{tell_aqua: false}] = for(%{user_id: ^alice} = p <- people!(alice, thread), do: p)

      id = thread.id

      assert {:error, {:not_found, "Thread", ^id}} =
               SharedThreads.tell_aqua(instance(), carol, id, true)

      assert {:error, {:invalid_argument, _}} =
               SharedThreads.tell_aqua(instance(), bob, id, "yes")
    end
  end

  describe "the making's copy of its maker's default canvas" do
    @other "sha256:" <> String.duplicate("e", 64)

    # The port is one process-wide term, and an umbrella's run installs the
    # host's: these cases install the stand-in that answers each case's
    # default canvas, the previous port put back first on exit.
    setup do
      previous = Sanctum.Consent.Entries.impl!()
      on_exit(fn -> Sanctum.Consent.Entries.install!(previous) end)
      Sanctum.Consent.Entries.install!(Sanctum.Test.Entries)
      :ok
    end

    # The maker's default canvas as the entry-facts port answers it, for
    # their own athanor alone: anyone else's context reads none.
    defp default_canvas!(maker, version) do
      athanor = Sanctum.Test.People.athanor!(maker).id

      Sanctum.Test.Entries.put_default_canvas(fn
        %Sanctum.Context{user_id: ^maker, athanor_id: ^athanor} -> {:ok, version}
        _someone_else -> {:error, {:not_found, "canvas", "default"}}
      end)
    end

    defp page_files!(user_id, thread_id) do
      {:ok, %{segments: segments} = page} = SharedThreads.page(instance(), user_id, thread_id)
      {:ok, html} = Arca.get(Prima.Actor.system(instance()), segments ++ ["index.html"])
      {page.version_digest, html}
    end

    defp no_page?(user_id, thread_id),
      do:
        SharedThreads.page(instance(), user_id, thread_id) ==
          {:error, {:not_found, "Page", thread_id}}

    test "a thread made holds its maker's default canvas whole, served to a member with nothing installed",
         %{alice: alice, bob: bob} do
      default_canvas!(alice, version!(alice))
      thread = thread!(alice) |> seated!(alice, [bob])

      assert page_files!(bob, thread.id) == {@digest, "<p>board</p>"}

      assert {:ok, %{page_ref: "t:acme.board:1.0.0", page_by: ^alice}} =
               Arca.SharedThreads.get(Prima.Actor.system(instance()), thread.id)
    end

    test "a pair made holds its maker's default canvas; a pair found copies nothing",
         %{alice: alice, bob: bob} do
      thread!(alice) |> seated!(alice, [bob])
      default_canvas!(bob, version!(bob))
      {:ok, pair} = SharedThreads.pair(instance(), bob, alice)

      assert page_files!(alice, pair.id) == {@digest, "<p>board</p>"}

      test = self()

      Sanctum.Test.Entries.put_default_canvas(fn _ctx ->
        send(test, :asked)
        {:ok, %{version!(alice) | version_digest: @other}}
      end)

      assert {:ok, %{id: found}} = SharedThreads.pair(instance(), alice, bob)
      assert found == pair.id
      refute_received :asked
      assert {@digest, _html} = page_files!(bob, pair.id)
    end

    test "a default not installed, one that is no canvas, one unreadable or a copy that fails leaves the thread made with no page, its chat working",
         %{alice: alice} do
      answers = [
        {:error, {:not_found, "canvas", "default"}},
        {:ok, version!(alice, %Prima.Manifest.Tincture{})},
        {:error, :entry_facts_unavailable},
        # A digest no copy can be filed under: the placement refuses it.
        {:ok, %{version!(alice) | version_digest: "sha256:not-a-digest"}},
        # A version whose files are gone from the maker's athanor.
        {:ok,
         %{version!(alice) | reference: %{publisher: "acme", name: "gone", version: "1.0.0"}}}
      ]

      for answer <- answers do
        Sanctum.Test.Entries.put_default_canvas(answer)
        assert {:ok, %{id: id}} = SharedThreads.create(instance(), alice, "Plans")
        assert no_page?(alice, id), "a page was placed for #{inspect(answer)}"
        assert stored(id) == []
        assert {:ok, _line} = SharedThreads.post(instance(), alice, id, "still here")
      end
    end

    test "a page a member placed after the making committed and before its copy stands",
         %{alice: alice, bob: bob} do
      test = self()
      placed = version!(bob)
      maker = version!(alice)
      athanor = Sanctum.Test.People.athanor!(alice).id

      {pid, ref} =
        spawn_monitor(fn ->
          Sanctum.Test.Entries.put_default_canvas(fn %{athanor_id: ^athanor} ->
            send(test, {:asked, self()})

            receive do
              :go -> {:ok, %{maker | version_digest: @other}}
            end
          end)

          send(test, {:made, SharedThreads.create(instance(), alice, "Plans")})
        end)

      assert_receive {:asked, ^pid}, 5_000
      {:ok, [%{id: id}]} = SharedThreads.list(instance(), alice)
      {:ok, :added} = SharedThreads.add(instance(), alice, id, user_id: bob)
      {:ok, _} = SharedThreads.set_page(id, ctx!(bob), placed, turn!(bob))

      send(pid, :go)
      assert_receive {:made, {:ok, %{id: ^id}}}, 5_000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

      assert {@digest, "<p>board</p>"} = page_files!(alice, id)

      assert {:ok, %{page_by: ^bob}} =
               Arca.SharedThreads.get(Prima.Actor.system(instance()), id)

      assert {:ok, [_one_copy]} =
               Arca.list(Prima.Actor.system(instance()), ["shared", id, "page"])
    end

    test "a maker that dies before the copy leaves the thread made, its chat working, with no page; a half copy is never served",
         %{alice: alice, bob: bob} do
      test = self()

      {pid, ref} =
        spawn_monitor(fn ->
          Sanctum.Test.Entries.put_default_canvas(fn _ctx ->
            send(test, {:asked, self()})

            receive do
              :never -> :ok
            end
          end)

          SharedThreads.create(instance(), alice, "Plans")
        end)

      assert_receive {:asked, ^pid}, 5_000
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      {:ok, [%{id: id}]} = SharedThreads.list(instance(), alice)
      assert no_page?(alice, id)
      {:ok, :added} = SharedThreads.add(instance(), alice, id, user_id: bob)
      assert {:ok, _line} = SharedThreads.post(instance(), bob, id, "still here")

      # What a death in the middle of the copy leaves: files and no
      # manifest, under a folder the row does not name.
      half = ["shared", id, "page", String.duplicate("d", 64)]
      :ok = Arca.put(Prima.Actor.system(instance()), half ++ ["files", "index.html"], "<p>")
      assert no_page?(bob, id)

      {:ok, _} = SharedThreads.set_page(id, ctx!(bob), version!(bob), turn!(bob))
      assert page_files!(alice, id) == {@digest, "<p>board</p>"}

      assert {:ok, [_one_copy]} =
               Arca.list(Prima.Actor.system(instance()), ["shared", id, "page"])
    end

    test "the copy is the thread's: it holds after its maker changes their default, removes that version and leaves",
         %{alice: alice, bob: bob} do
      default_canvas!(alice, version!(alice))
      thread = thread!(alice) |> seated!(alice, [bob])

      default_canvas!(alice, %{version!(alice) | version_digest: @other})
      assert page_files!(bob, thread.id) == {@digest, "<p>board</p>"}

      :ok =
        Arca.delete_tree(
          Sanctum.Context.actor(ctx!(alice)),
          Prima.EntryPath.version_dir("t", "acme", "board", "1.0.0")
        )

      assert page_files!(bob, thread.id) == {@digest, "<p>board</p>"}

      {:ok, _} = SharedThreads.leave(instance(), alice, thread.id, false)
      assert page_files!(bob, thread.id) == {@digest, "<p>board</p>"}
    end
  end
end

defmodule Sanctum.SharedThreadsReadThenWriteTest do
  @moduledoc """
  What a first read cannot decide. Each case reads as the rules module
  does, then pauses right after its first read of a thread's people,
  outside any transaction; the case changes the thread meanwhile, and the
  write that follows answers what the store reads under its lock, in its
  own transaction: a person removed meanwhile changes nothing, and a pair
  is made only while its two still share a thread. A read reads through
  the reader's seat in the statement it reads with, so a person removed
  meanwhile is shown nothing posted after it. Also: a message's file is
  found by its message, however many came before it.
  """

  use ExUnit.Case, async: false

  alias Sanctum.SharedThreads

  @pause {__MODULE__, :pause}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    n = System.unique_integer([:positive])
    [alice, bob, carol] = for name <- ~w(alice bob carol), do: person!("#{name}-#{n}")
    {:ok, thread} = SharedThreads.create(instance(), alice, "Review")
    {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, user_id: bob)
    {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, user_id: carol)

    handler = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(handler) end)
    :ok = :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.pause/4, nil)

    {:ok, alice: alice, bob: bob, carol: carol, thread: thread}
  end

  defp person!(name) do
    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|rtw-#{name}",
        provider: "github",
        email: "#{name}@example.com",
        verified: true,
        name: name
      })

    user.id
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  test "a member removed after the first read renames, removes and withdraws nothing",
       %{alice: alice, bob: bob, carol: carol, thread: thread} do
    {:ok, :added} =
      SharedThreads.add(instance(), alice, thread.id,
        identifier: "per_" <> String.duplicate("a", 64)
      )

    acts = [
      fn -> SharedThreads.rename(instance(), bob, thread.id, "Theirs") end,
      fn -> SharedThreads.remove(instance(), bob, thread.id, user_id: carol) end,
      fn ->
        SharedThreads.withdraw(instance(), bob, thread.id, "per_" <> String.duplicate("a", 64))
      end
    ]

    for act <- acts do
      {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, user_id: bob)
      assert {:error, {:not_found, "Thread", _}} = removed_meanwhile(act, alice, thread, bob)
    end

    {:ok, people} = SharedThreads.people(instance(), alice, thread.id)
    assert Enum.sort(for %{user_id: id} <- people, do: id) == Enum.sort([alice, carol])
    assert Enum.any?(people, &(&1.status == "invited"))

    assert {:ok, %{title: "Review", status: "active"}} =
             SharedThreads.get(instance(), alice, thread.id)
  end

  test "a member removed between the seat's read and the read is shown nothing posted after it",
       %{alice: alice, bob: bob, carol: carol, thread: thread} do
    file = %{filename: "early.txt", media_type: "text/plain", bytes: "early"}
    {:ok, early} = SharedThreads.post(instance(), alice, thread.id, "EARLY", [file])
    [%{"stored_name" => early_file}] = early.attachments

    # Each read starts while bob sits there; meanwhile he is removed and
    # carol posts a line with a file under the id `late`.
    read = fn act ->
      late = Prima.UUID7.generate_id("shm")
      {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, user_id: bob)
      posted = fn -> late!(thread.id, carol, late) end
      {removed_meanwhile(fn -> act.(late) end, alice, thread, bob, posted), late}
    end

    assert {{:ok, []}, late} =
             read.(fn _ -> SharedThreads.messages(instance(), bob, thread.id) end)

    assert {:ok, lines} = SharedThreads.messages(instance(), carol, thread.id)
    assert late in Enum.map(lines, & &1.id)

    assert {{:ok, []}, _} = read.(fn _ -> SharedThreads.people(instance(), bob, thread.id) end)

    assert {{:error, {:not_found, "Attachment", "0-late.txt"}}, late} =
             read.(&SharedThreads.attachment(instance(), bob, thread.id, &1, "0-late.txt"))

    assert {:ok, %{bytes: "late"}} =
             SharedThreads.attachment(instance(), carol, thread.id, late, "0-late.txt")

    assert {{:error, {:not_found, "Attachment", ^early_file}}, _} =
             read.(fn _ ->
               SharedThreads.attachment(instance(), bob, thread.id, early.id, early_file)
             end)

    assert {{:error, {:not_found, "Thread", _}}, _} =
             read.(fn _ -> SharedThreads.mark_read(instance(), bob, thread.id) end)

    # One statement: its pause follows its only read, so it answers the
    # thread as it stood before the removal.
    assert {{:ok, %{messages: tail}}, late} =
             read.(fn _ -> SharedThreads.tail(instance(), bob, thread.id, 50) end)

    assert "EARLY" in Enum.map(tail, & &1.content)
    refute late in Enum.map(tail, & &1.id)
  end

  test "a tail paused after its read and archived meanwhile shows no line posted after",
       %{bob: bob, carol: carol, thread: thread} do
    test = self()

    task =
      Task.async(fn ->
        Process.put(@pause, test)
        SharedThreads.tail(instance(), bob, thread.id, 20)
      end)

    assert_receive {:paused, reader}, 5_000
    {:ok, _} = SharedThreads.archive(instance(), bob, thread.id)
    {:ok, _} = SharedThreads.post(instance(), carol, thread.id, "AFTER ARCHIVE")
    send(reader, :continue)

    # One statement: its pause follows its only read, so it answers the
    # thread as it stood before the archive, never a line posted after it.
    assert {:ok, %{messages: []}} = Task.await(task, 10_000)

    assert {:error, {:not_found, "Thread", _}} =
             SharedThreads.tail(instance(), bob, thread.id, 20)
  end

  test "listed, paused after its one read, shows neither a newcomer nor a later count",
       %{alice: alice, bob: bob, thread: thread} do
    dave = person!("dave-#{System.unique_integer([:positive])}")
    {:ok, _} = SharedThreads.post(instance(), alice, thread.id, "one")
    {:ok, [before]} = SharedThreads.listed(instance(), bob)
    assert before.unread == 1

    meanwhile = fn ->
      {:ok, :added} = SharedThreads.add(instance(), alice, thread.id, user_id: dave)
      {:ok, _} = SharedThreads.post(instance(), alice, thread.id, "two")
    end

    listing = fn -> SharedThreads.listed(instance(), bob) end
    assert {:ok, [^before]} = removed_meanwhile(listing, alice, thread, bob, meanwhile)

    newcomer = Sanctum.Tenancy.Users.public_name(instance(), dave)
    refute newcomer in before.people
    assert {:ok, [%{people: people}]} = SharedThreads.listed(instance(), alice)
    assert newcomer in people
  end

  test "a file on the 501st message is read back by its message", %{alice: alice, thread: thread} do
    for _ <- 1..500, do: {:ok, _} = SharedThreads.post(instance(), alice, thread.id, "words")
    file = %{filename: "proof.txt", media_type: "text/plain", bytes: "proof"}
    {:ok, message} = SharedThreads.post(instance(), alice, thread.id, "", [file])
    assert message.seq == 501

    [ref] = message.attachments

    assert {:ok, %{bytes: "proof", filename: "proof.txt"}} =
             SharedThreads.attachment(
               instance(),
               alice,
               thread.id,
               message.id,
               ref["stored_name"]
             )
  end

  # A line with one file, stored as `post/6` stores them, the file first
  # under the message's id, which the case drew so that a read started
  # before the line lands can name it.
  defp late!(thread_id, author, id) do
    server = Prima.Actor.system(instance())
    :ok = Arca.put_if_none_match(server, ["shared", thread_id, id, "0-late.txt"], "late")

    ref = %{
      "filename" => "late.txt",
      "stored_name" => "0-late.txt",
      "media_type" => "text/plain",
      "size" => 4
    }

    {:ok, _line} =
      Arca.SharedMessages.append(server, thread_id, %{
        id: id,
        author: author,
        content: "LATE",
        payload: %{"attachments" => [ref]}
      })
  end

  # `act` runs in a task that pauses right after its first read naming
  # the thread's people; `by` removes `member` meanwhile, then `meanwhile`
  # runs; then `act` goes on and its answer is returned. The task shares
  # the case's sandboxed connection, so the removal runs between its
  # statements.
  defp removed_meanwhile(act, by, thread, member, meanwhile \\ fn -> :ok end) do
    test = self()

    task =
      Task.async(fn ->
        Process.put(@pause, test)
        act.()
      end)

    assert_receive {:paused, actor}, 5_000

    assert :ok = SharedThreads.remove(instance(), by, thread.id, user_id: member)
    meanwhile.()

    send(actor, :continue)
    Task.await(task, 10_000)
  end

  @doc false
  def pause(_event, _measurements, %{query: query}, _config) do
    with test when is_pid(test) <- Process.get(@pause),
         true <- String.starts_with?(query, "SELECT"),
         true <- String.contains?(query, ~s("thread_members")) do
      Process.delete(@pause)
      send(test, {:paused, self()})

      receive do
        :continue -> :ok
      after
        15_000 -> raise "paused past the case"
      end
    end

    :ok
  end
end
