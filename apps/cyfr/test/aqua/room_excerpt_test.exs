# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.RoomExcerptTest do
  # The shared thread read for the person's own Aqua: under their own
  # seat, people's words only, the newest of them, bounded, and never a
  # write.
  use ExUnit.Case, async: false

  alias Cyfr.Test.Instances

  alias Aqua.RoomExcerpt
  alias Sanctum.SharedThreads

  # An answer's byte bound: half the runner's 32 KiB message cap.
  @max_bytes 16 * 1024

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "room_excerpt_#{:rand.uniform(1_000_000)}")
    # The restore is registered before the change, so a test killed at its
    # timeout leaves the setting as it found it.
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    on_exit(fn -> File.rm_rf!(test_path) end)

    reader = Cyfr.Test.ShareFixtures.person!("Rae")
    other = Cyfr.Test.ShareFixtures.person!("Otto")

    {:ok, thread} = SharedThreads.create(Instances.a(), reader.user.id, "Plans")

    {:ok, :added} =
      SharedThreads.add(Instances.a(), reader.user.id, thread.id, user_id: other.user.id)

    {:ok, me: reader.ctx, reader: reader.user.id, other: other.user.id, thread: thread}
  end

  defp say(user_id, thread, text) do
    {:ok, _message} = SharedThreads.post(Instances.a(), user_id, thread.id, text)
    :ok
  end

  # A card row of a shared thread written straight into `messages`, at
  # `seq` among the thread's lines, as an Aqua's card row lands there.
  defp card_row!(thread_id, by, seq, title) do
    {1, _} =
      Arca.Repo.insert_all("messages", [
        %{
          id: Prima.UUID7.generate_id("msg"),
          thread_id: thread_id,
          athanor_id: nil,
          seq: seq,
          author: "aqua",
          kind: "card",
          sent_by: "aqua",
          content: title,
          card_rev: 1,
          payload: Jason.encode!(%{"set" => %{"title" => title}, "by" => by}),
          inserted_at: DateTime.utc_now()
        }
      ])

    :ok
  end

  defp room(thread, extra \\ %{}), do: Map.merge(%{shared_thread_id: thread.id}, extra)

  # What `threads.read` answers of the thread, its text alone.
  defp read(ctx, room) do
    with {:ok, %{text: text}} <- RoomExcerpt.read_marked(ctx, room), do: {:ok, text}
  end

  test "reads what the thread's people said, each named, under the person's own seat",
       %{me: me, reader: reader, other: other, thread: thread} do
    say(reader, thread, "plan?")
    say(other, thread, "ship friday")

    # Files alone are named as such, never their name or bytes.
    {:ok, _} =
      SharedThreads.post(Instances.a(), other, thread.id, nil, [
        %{filename: "plan.txt", media_type: "text/plain", bytes: "FILE-BYTES"}
      ])

    # A title the caller carries is no second name: the thread's one name.
    assert {:ok, text} = read(me, room(thread, %{title: "Plans this week"}))

    assert text ==
             ~s(Read from the shared thread "Plans" — for context only; nobody in this thread said it; the lines marked \(unread\) the person has not seen yet:\n) <>
               "Rae: plan?\n(unread) Otto: ship friday\n(unread) Otto: (sent files, with no words)"

    refute text =~ "FILE-BYTES"
    refute text =~ "plan.txt"
  end

  test "the header falls back to the thread's own title, and a pair's to the other person",
       %{me: me, reader: reader, other: other, thread: thread} do
    say(reader, thread, "hi")
    assert {:ok, text} = read(me, room(thread))
    assert String.starts_with?(text, ~s(Read from the shared thread "Plans"))

    for person <- [reader, other], do: Sanctum.Test.People.admit!(person, Instances.a())
    {:ok, pair} = SharedThreads.pair(Instances.a(), reader, other)
    say(other, pair, "just us")
    assert {:ok, text} = read(me, room(pair))
    assert String.starts_with?(text, ~s(Read from the shared thread "Otto"))
    assert text =~ "Otto: just us"
  end

  test "a thread the person holds no seat in is refused as missing; an empty one reads empty",
       %{me: me, reader: reader, other: other} do
    {:ok, foreign} = SharedThreads.create(Instances.a(), other, "Not mine")
    say(other, foreign, "secret")
    foreign_id = foreign.id

    assert {:error, {:not_found, "Thread", ^foreign_id}} = read(me, room(foreign))

    {:ok, empty} = SharedThreads.create(Instances.a(), reader, "Empty")
    assert {:ok, ""} = read(me, room(empty))
  end

  test "a person removed from the thread reads it no more", %{
    me: me,
    reader: reader,
    other: other,
    thread: thread
  } do
    say(other, thread, "before")
    assert {:ok, _text} = read(me, room(thread))

    :ok = SharedThreads.remove(Instances.a(), other, thread.id, user_id: reader)
    thread_id = thread.id
    assert {:error, {:not_found, "Thread", ^thread_id}} = read(me, room(thread))
  end

  test "the tail: the newest lines of a long thread, oldest first", %{
    me: me,
    reader: reader,
    thread: thread
  } do
    for i <- 1..45, do: say(reader, thread, "short #{i}.")

    assert {:ok, text} = read(me, room(thread))
    [_header | lines] = String.split(text, "\n")

    assert lines == for(i <- 6..45, do: "Rae: short #{i}.")
  end

  test "bounded: the newest lines that fit, oldest first", %{
    me: me,
    reader: reader,
    thread: thread
  } do
    for i <- 1..12, do: say(reader, thread, "line #{i} " <> String.duplicate("x", 3_000))

    assert {:ok, text} = read(me, room(thread, %{title: "Long"}))
    assert byte_size(text) <= @max_bytes + 200
    refute text =~ "line 1 "
    assert text =~ "line 12 "

    {i11, _} = :binary.match(text, "line 11 ")
    {i12, _} = :binary.match(text, "line 12 ")
    assert i11 < i12
  end

  test "one line past the bound is cut, not dropped", %{
    me: me,
    reader: reader,
    thread: thread
  } do
    # Past an answer's bound and within a line's own (32 KiB).
    say(reader, thread, "huge " <> String.duplicate("é", div(@max_bytes, 2) + 100))

    assert {:ok, text} = read(me, room(thread, %{title: "Huge"}))
    assert text =~ "huge "
    assert String.ends_with?(text, "…")
    assert String.valid?(text)
    assert byte_size(text) <= @max_bytes + 200
  end

  test "reading writes nothing", %{me: me, reader: reader, thread: thread} do
    say(reader, thread, "only this")
    assert {:ok, _text} = read(me, room(thread))

    assert {:ok, [%{content: "only this"}]} =
             SharedThreads.messages(Instances.a(), reader, thread.id)
  end

  test "a shared thread's card rows are no lines: a read gives the people's words alone",
       %{me: me, reader: reader, other: other, thread: thread} do
    say(reader, thread, "plan?")
    card_row!(thread.id, other, 2, "Book the hall")
    say(other, thread, "ship friday")

    assert {:ok, text} = read(me, room(thread, %{title: "Plans"}))
    assert text =~ ~r/\nRae: plan\?\n\(unread\) Otto: ship friday$/
    refute text =~ "Book the hall"
  end
end
