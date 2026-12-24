# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.AloudTest do
  # Saying part of a private exchange out loud: the one deliberate copy in
  # the system, from a thread of the person's own athanor into a shared
  # thread they sit in, and the checks that keep it from being a way out
  # of an athanor or into a thread the person is not in.
  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  alias Arca.ThreadStorage, as: Threads
  alias Aqua.Aloud
  alias Sanctum.SharedThreads

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "aloud_#{:rand.uniform(1_000_000)}")
    original = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original,
        do: Application.put_env(:arca, :test_storage, original),
        else: Application.delete_env(:arca, :test_storage)
    end)

    alice = Cyfr.Test.ShareFixtures.person!("Alice")
    bob = Cyfr.Test.ShareFixtures.person!("Bob")

    {:ok, private} = Arca.Test.Days.thread(Sanctum.Context.actor(alice.ctx))
    {:ok, trip} = SharedThreads.create(Instances.a(), alice.user.id, "Trip")
    {:ok, :added} = SharedThreads.add(Instances.a(), alice.user.id, trip.id, user_id: bob.user.id)
    {:ok, theirs} = SharedThreads.create(Instances.a(), bob.user.id, "Theirs")

    {:ok, ctx: alice.ctx, alice: alice, bob: bob, private: private, trip: trip, theirs: theirs}
  end

  defp said(ctx, thread, text) do
    {:ok, msg} =
      Threads.append(Sanctum.Context.actor(ctx), thread.id, %{
        author: ctx.user_id,
        sent_by: "person",
        kind: "text",
        content: text
      })

    msg
  end

  # What the thread holds, as its people read it.
  defp contents(user_id, thread) do
    {:ok, messages} = SharedThreads.messages(Instances.a(), user_id, thread.id)
    Enum.map(messages, & &1.content)
  end

  # The stored payload of a message the thread holds, read through the
  # seat of `user_id`.
  defp payload(user_id, thread, message_id) do
    {:ok, row} =
      Arca.SharedMessages.get(Prima.Actor.system(Instances.a()), thread.id, user_id, message_id)

    row.payload
  end

  # The private originals' bytes gone from storage, where the thread's
  # attachment paths put them (`Aqua.Attachments.blob_path/3`).
  defp remove_blobs!(ctx, thread_id, message_id, refs) do
    for ref <- refs do
      {:ok, blob} = Aqua.Attachments.blob_path(thread_id, message_id, ref)
      :ok = Arca.delete(Sanctum.Context.actor(ctx), blob)
    end
  end

  test "a private line reaches the shared thread only when it is said aloud", %{
    ctx: ctx,
    bob: bob,
    private: private,
    trip: trip
  } do
    a = said(ctx, private, "tom, what's the flight number?")
    b = said(ctx, private, "BA117, apparently")

    # Nothing crosses on its own.
    assert contents(ctx.user_id, trip) == []

    assert {:ok, [posted]} = Aloud.post(ctx, private.id, [b.id], trip.id, "pst_1")
    assert posted.content == "BA117, apparently"
    assert posted.author == ctx.user_id

    # Only what was chosen — the question stayed private — and the other
    # person in the thread reads it.
    assert contents(bob.user.id, trip) == ["BA117, apparently"]

    # And the original is untouched: saying something aloud is a copy, not
    # a move out of your own thread.
    assert length(Threads.messages(Sanctum.Context.actor(ctx), private.id)) == 2
    assert a.id != posted.id
  end

  test "it records where the line came from", %{ctx: ctx, private: private, trip: trip} do
    m = said(ctx, private, "here it is")
    {:ok, [posted]} = Aloud.post(ctx, private.id, [m.id], trip.id, "pst_2")

    assert payload(ctx.user_id, trip, posted.id) == %{
             "aloud_from" => %{"thread_id" => private.id, "message_id" => m.id}
           }
  end

  test "several lines keep the order they were said in", %{
    ctx: ctx,
    private: private,
    trip: trip
  } do
    one = said(ctx, private, "first")
    two = said(ctx, private, "second")

    # Listed backwards on purpose.
    {:ok, posted} = Aloud.post(ctx, private.id, [two.id, one.id], trip.id, "pst_3")
    assert Enum.map(posted, & &1.content) == ["first", "second"]
    assert contents(ctx.user_id, trip) == ["first", "second"]
  end

  test "a shared thread you do not sit in answers as a missing one", %{
    ctx: ctx,
    bob: bob,
    private: private,
    theirs: theirs
  } do
    mine = said(ctx, private, "mine")
    theirs_id = theirs.id

    assert {:error, {:not_found, "Thread", ^theirs_id}} =
             Aloud.post(ctx, private.id, [mine.id], theirs.id, "pst_4")

    assert contents(bob.user.id, theirs) == []
  end

  test "a thread of an athanor you are not in is not a source", %{
    ctx: ctx,
    bob: bob,
    trip: trip
  } do
    {:ok, bobs} = Arca.Test.Days.thread(Sanctum.Context.actor(bob.ctx))
    line = said(bob.ctx, bobs, "bob's own")

    assert {:error, :not_a_member} =
             Aloud.post(%{ctx | athanor_id: bob.athanor.id}, bobs.id, [line.id], trip.id, "pst_5")

    assert contents(ctx.user_id, trip) == []
  end

  test "your own assistant's line, from your own athanor, is yours to share — attributed to you",
       %{ctx: ctx, private: private, trip: trip} do
    {:ok, answer} =
      Threads.append(Sanctum.Context.actor(ctx), private.id, %{
        author: "aqua",
        sent_by: "aqua",
        kind: "text",
        content: "Try BA117."
      })

    assert {:ok, [copy]} = Aloud.post(ctx, private.id, [answer.id], trip.id, "pst_6")

    # Attributed to the person, marked as the assistant's words.
    assert copy.author == ctx.user_id
    assert copy.content == "Try BA117."

    assert payload(ctx.user_id, trip, copy.id) == %{
             "aloud_from" => %{"thread_id" => private.id, "message_id" => answer.id},
             "shared_agent" => true
           }

    # A system line is nobody's to say aloud.
    {:ok, note} =
      Threads.append(Sanctum.Context.actor(ctx), private.id, %{
        author: "system",
        sent_by: "aqua",
        kind: "system",
        content: "📝"
      })

    assert {:error, :not_the_author} = Aloud.post(ctx, private.id, [note.id], trip.id, "pst_7")
  end

  test "no line of an athanor not the caller's own is theirs to say", %{
    alice: alice,
    trip: trip
  } do
    # Another person's athanor, which Alice's context names: its assistant
    # spoke to its person, not to her, and a line under her name there is
    # still not carried out of an athanor that is not hers.
    %{athanor: other, actor: owner} = Arca.Test.Shares.owner!()
    {:ok, thread} = Arca.Test.Days.thread(owner)

    {:ok, answer} =
      Threads.append(owner, thread.id, %{
        author: "aqua",
        sent_by: "aqua",
        kind: "text",
        content: "Sure."
      })

    {:ok, hers} =
      Threads.append(owner, thread.id, %{
        author: alice.user.id,
        sent_by: "person",
        kind: "text",
        content: "Mine."
      })

    in_other = %{alice.ctx | athanor_id: other.id}

    assert {:error, :not_a_member} =
             Aloud.post(in_other, thread.id, [answer.id], trip.id, "pst_8")

    assert {:error, :not_a_member} = Aloud.post(in_other, thread.id, [hers.id], trip.id, "pst_9")
    assert contents(alice.user.id, trip) == []
  end

  test "only your own lines can be said aloud", %{ctx: ctx, private: private, trip: trip} do
    mine = said(ctx, private, "my line")

    {:ok, other} =
      Threads.append(Sanctum.Context.actor(ctx), private.id, %{
        author: "local|idp|somebody-else",
        sent_by: "person",
        kind: "text",
        content: "their line"
      })

    # Refused whole, not filtered: publishing less than the person picked
    # would quietly say less than they chose to say — and publishing the
    # other line would speak someone else's words under their name.
    assert {:error, :not_the_author} =
             Aloud.post(ctx, private.id, [mine.id, other.id], trip.id, "pst_10")

    assert contents(ctx.user_id, trip) == []
  end

  test "an operator who sits in no thread is refused like anyone else", %{
    ctx: ctx,
    private: private,
    trip: trip,
    theirs: theirs
  } do
    row = said(ctx, private, "for the thread")
    admin = %{ctx | platform_admin: true}

    # The capability is no seat: the thread they sit in takes the copy, the
    # one they do not answers as missing.
    theirs_id = theirs.id

    assert {:error, {:not_found, "Thread", ^theirs_id}} =
             Aloud.post(admin, private.id, [row.id], theirs.id, "pst_11")

    assert {:ok, [_]} = Aloud.post(admin, private.id, [row.id], trip.id, "pst_12")
  end

  test "a closed shared thread refuses the copy", %{
    ctx: ctx,
    private: private,
    trip: trip
  } do
    m = said(ctx, private, "too late")
    Arca.Test.SharedThreads.close!(trip.id, Instances.a())

    assert {:error, {:shared_thread, :archived}} =
             Aloud.post(ctx, private.id, [m.id], trip.id, "pst_13")

    assert contents(ctx.user_id, trip) == []
  end

  test "a line longer than a shared thread's line is refused whole", %{
    ctx: ctx,
    bob: bob,
    private: private,
    trip: trip
  } do
    long = said(ctx, private, String.duplicate("a", 32 * 1024 + 1))

    assert {:error,
            {:invalid_argument,
             "This message is 33 KiB, and a message's words are at most 32 KiB. Send the text as a file instead."}} =
             Aloud.post(ctx, private.id, [long.id], trip.id, "pst_14")

    assert contents(ctx.user_id, trip) == []
    assert contents(bob.user.id, trip) == []
  end

  test "attachments are copied as bytes into the shared thread's own root", %{
    ctx: ctx,
    bob: bob,
    private: private,
    trip: trip
  } do
    message_id = Prima.UUID7.generate_id("msg")

    {:ok, refs} =
      Aqua.Attachments.store(ctx, private.id, message_id, [
        %{"filename" => "flight.txt", "media_type" => "text/plain", "bytes" => "BA117"}
      ])

    {:ok, m} =
      Threads.append(Sanctum.Context.actor(ctx), private.id, %{
        id: message_id,
        author: ctx.user_id,
        sent_by: "person",
        kind: "text",
        content: "see attached",
        payload: %{"attachments" => refs}
      })

    {:ok, [posted]} = Aloud.post(ctx, private.id, [m.id], trip.id, "pst_15")
    assert [%{"filename" => "flight.txt", "stored_name" => stored} = ref] = posted.attachments
    assert ref["media_type"] == "text/plain"
    assert ref["size"] == 5

    # The thread's other person reads the bytes from the thread itself.
    assert {:ok, %{filename: "flight.txt", media_type: "text/plain", bytes: "BA117"}} =
             SharedThreads.attachment(Instances.a(), bob.user.id, trip.id, posted.id, stored)

    # And they are the thread's own copy: the person deleting the private
    # thread's files from Files leaves them where they were said.
    assert {:ok, _} = Arca.Files.delete(Sanctum.Context.actor(ctx), "threads/#{private.id}")
    {:ok, blob} = Aqua.Attachments.blob_path(private.id, message_id, hd(refs))
    refute Arca.exists?(Sanctum.Context.actor(ctx), blob)

    assert {:ok, %{bytes: "BA117"}} =
             SharedThreads.attachment(Instances.a(), bob.user.id, trip.id, posted.id, stored)
  end

  test "a missing blob refuses the copy rather than saying less than was chosen", %{
    ctx: ctx,
    private: private,
    trip: trip
  } do
    message_id = Prima.UUID7.generate_id("msg")

    {:ok, refs} =
      Aqua.Attachments.store(ctx, private.id, message_id, [
        %{"filename" => "gone.txt", "media_type" => "text/plain", "bytes" => "poof"}
      ])

    {:ok, m} =
      Threads.append(Sanctum.Context.actor(ctx), private.id, %{
        id: message_id,
        author: ctx.user_id,
        sent_by: "person",
        kind: "text",
        content: "see attached",
        payload: %{"attachments" => refs}
      })

    remove_blobs!(ctx, private.id, message_id, refs)

    assert {:error, :attachment_missing} = Aloud.post(ctx, private.id, [m.id], trip.id, "pst_16")
    assert contents(ctx.user_id, trip) == []
  end

  test "refuses a copy into the same thread, an empty selection and an unknown line", %{
    ctx: ctx,
    private: private,
    trip: trip
  } do
    m = said(ctx, private, "x")

    assert {:error, :same_thread} = Aloud.post(ctx, private.id, [m.id], private.id, "pst_17")
    assert {:error, :nothing_to_say} = Aloud.post(ctx, private.id, [], trip.id, "pst_18")
    assert {:error, :not_found} = Aloud.post(ctx, private.id, ["msg_nope"], trip.id, "pst_19")
    assert contents(ctx.user_id, trip) == []
  end

  test "a selection with any line not found is refused whole, before the first post", %{
    ctx: ctx,
    private: private,
    trip: trip
  } do
    m = said(ctx, private, "found")
    elsewhere = said(ctx, trip_source!(ctx), "another thread's")

    for ids <- [[m.id, "msg_nope"], ["msg_nope", m.id], [m.id, elsewhere.id]] do
      assert {:error, :not_found} = Aloud.selection(ctx, private.id, ids, trip.id)
      assert {:error, :not_found} = Aloud.post(ctx, private.id, ids, trip.id, "pst_20")
    end

    assert contents(ctx.user_id, trip) == []
  end

  test "the selection names each line by its author, its words and its files, and the chat",
       %{ctx: ctx, private: private, trip: trip} do
    message_id = Prima.UUID7.generate_id("msg")

    {:ok, refs} =
      Aqua.Attachments.store(ctx, private.id, message_id, [
        %{"filename" => "flight.txt", "media_type" => "text/plain", "bytes" => "BA117"}
      ])

    {:ok, with_file} =
      Threads.append(Sanctum.Context.actor(ctx), private.id, %{
        id: message_id,
        author: ctx.user_id,
        sent_by: "person",
        kind: "text",
        content: "see attached",
        payload: %{"attachments" => refs}
      })

    {:ok, aqua} =
      Threads.append(Sanctum.Context.actor(ctx), private.id, %{
        author: Prima.Author.agent(),
        sent_by: "aqua",
        kind: "text",
        content: "\n  " <> String.duplicate("long ", 100) <> "\n"
      })

    name = Sanctum.Tenancy.Users.public_name(Instances.a(), ctx.user_id)

    assert {:ok, %{chat: chat, lines: [first, second]}} =
             Aloud.selection(ctx, private.id, [aqua.id, with_file.id], trip.id)

    # The chat by its one name (`SharedThreads.get/3`).
    assert chat =~ "Trip"

    assert first == %{
             author: name,
             words: "see attached",
             files: [%{name: "flight.txt", size: 5}]
           }

    # A long line is shown whole, its white space too: all of it is posted.
    assert second == %{author: "Aqua", files: [], words: aqua.content}
    assert contents(ctx.user_id, trip) == []
  end

  test "a line the chat cannot take refuses the selection whole, before the first post", %{
    ctx: ctx,
    private: private,
    trip: trip
  } do
    first = said(ctx, private, "first")
    long = said(ctx, private, String.duplicate("a", 32 * 1024 + 1))
    third = said(ctx, private, "third")

    assert {:error,
            {:invalid_argument,
             "This message is 33 KiB, and a message's words are at most 32 KiB. Send the text as a file instead."}} =
             Aloud.post(ctx, private.id, [first.id, long.id, third.id], trip.id, "pst_long")

    assert contents(ctx.user_id, trip) == []
  end

  defp trip_source!(ctx) do
    {:ok, other} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    other
  end
end
