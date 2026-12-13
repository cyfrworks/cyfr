# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.FrameStateTest do
  @moduledoc """
  A frame's state at every thread's scope (`Arca.FrameState`): puts over
  a base, one revision counter a scope that only rises, the head and its
  bounds, the shelf across days, each scope's life, and the rule at
  commit: a put writes only while its writer's exact authority stands,
  read in its own transaction. Two puts "at once" race on connections of
  their own, outside the sandbox and in an athanor of the case's own,
  released together once both are ready: the database's one write lock
  decides their order.
  """

  # Races on connections of its own outside the sandbox.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.FrameState
  alias Arca.Schemas.{FrameCredential, Thread}
  alias Arca.Schemas.FrameState, as: Row
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage

  @grant %{grant: :stored, verify: &Arca.Test.Actor.admits/1}
  @digest "sha256:" <> String.duplicate("a", 64)
  @other_digest "sha256:" <> String.duplicate("b", 64)
  @consumer "crew_delivery"

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    if tags[:own_connections] do
      :ok
    else
      %{actor: actor} = Arca.Test.Shares.owner!()
      {:ok, actor: actor}
    end
  end

  # ---- fixtures ------------------------------------------------------------

  defp shelf(actor), do: "daily:" <> actor.athanor_id

  defp day!(actor) do
    {:ok, daily} = Arca.Test.Days.thread(actor)
    daily
  end

  # A workspace thread whose opening's turn ended.
  defp workspace!(actor) do
    {:ok, %{workspace: workspace}} =
      TurnStorage.open_workspace(actor, %{
        daily_id: day!(actor).id,
        id: Prima.UUID7.generate_id("thread"),
        title: "Moon report",
        opened_from: "msg_ask",
        opening: %{
          id: Prima.UUID7.generate_id("msg"),
          author: actor.user_id,
          sent_by: "person",
          content: "write the moon report",
          payload: %{"ask" => "write the moon report"}
        },
        pointer: %{author: "aqua", sent_by: "aqua", content: "Moon report", payload: %{}},
        files: fn _thread, _message -> {:ok, []} end,
        person_id: actor.user_id,
        origin: :interactive
      })

    [opening] = Threads.messages(actor, workspace.id)

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    end!(actor, turn)
    workspace
  end

  # A turn of Aqua's accepted on a person's post in `thread`, open.
  defp turn!(actor, thread) do
    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "go"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end

  # An accepted turn started under its athanor's standing, as the loop
  # starts one.
  defp started!(actor, thread) do
    turn = turn!(actor, thread)

    {:ok, started} =
      TurnStorage.start(actor, turn.id, %{
        grant: Arca.Test.Actor.grant(actor.athanor_id),
        verify: &Arca.Test.Actor.admits/1,
        recovery_limit: 3,
        fence: turn.fence
      })

    started
  end

  # The athanor's standing moved: a transition raised its generation.
  defp moved!(athanor_id) do
    {1, _} =
      Arca.Repo.update_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor_id),
        inc: [security_generation: 1]
      )
  end

  # Aqua's writer: its turn under its standing, the fence and the stamp's
  # check (the identity domain's rule, as the gate's check spells it).
  defp aqua(turn, fence \\ nil),
    do:
      {:turn, turn.id,
       %{fence: fence || turn.fence, grant: :stored, verify: &Arca.Test.Actor.verify/1}}

  defp end!(actor, turn) do
    {:ok, _} =
      TurnStorage.finish(actor, turn.id, "cancelled", Map.merge(@grant, %{fence: turn.fence}))
  end

  # A live frame credential of the actor's person, bound to `thread`
  # (`"daily"`, a workspace thread's id or a shared thread's), for the
  # canvas `publisher.name`.
  defp frame!(actor, thread, overrides \\ %{}) do
    now = DateTime.utc_now()

    Arca.Repo.insert!(
      struct(
        %FrameCredential{
          id: Prima.UUID7.generate_id("frc"),
          athanor_id: actor.athanor_id,
          user_id: actor.user_id,
          publisher: "alice",
          name: "board",
          version: "1.2.0",
          version_digest: @digest,
          frame_id: "frm_#{System.unique_integer([:positive])}",
          source_kind: "session",
          source_id: "c2Vzc2lvbg",
          state: "active",
          purpose: "live",
          thread: thread,
          deadline: DateTime.add(now, 600, :second),
          inserted_at: now,
          updated_at: now
        },
        overrides
      )
    )
  end

  defp revoke!(actor, frame), do: {:ok, _} = Arca.FrameCredentials.revoke(actor, frame.id)

  # A shared thread of `owners` (each `Arca.Test.Shares.owner!/0`'s), its
  # page the canvas `@digest` names.
  defp group!(owners) do
    thread = Arca.Test.Shares.thread!(Enum.map(owners, & &1.user.id))
    page!(thread, @digest)
    thread
  end

  defp page!(thread, digest) do
    {1, _} =
      Arca.Repo.update_all(from(t in Thread, where: t.id == ^thread.id),
        set: [page_ref: "t:alice.board:1.2.0", page_digest: digest, page_by: "someone"]
      )
  end

  defp server, do: Arca.Test.Actor.platform()

  # A canvas version in `source`'s own athanor (an owner's actor) to place
  # as a shared thread's page, its files staged where a placement copies
  # them from.
  defp placed!(source, digest \\ @other_digest) do
    segments = ["data", "versions", String.slice(digest, -8, 8)]
    :ok = Arca.put(source, segments ++ ["index.html"], "<p>board</p>")

    %{
      reference: "t:alice.board:1.3.0",
      digest: digest,
      manifest: %{"tincture" => %{"canvas" => %{}, "entry" => "index.html"}},
      source: source,
      segments: segments
    }
  end

  defp put(actor, writer, scope, key, value, base, send \\ false),
    do: FrameState.put(actor, writer, scope, %{key: key, value: value, base: base, send: send})

  defp frame_put(actor, frame, scope, key, value, base, send \\ false),
    do: put(actor, {:frame, frame.id}, scope, key, value, base, send)

  defp rows(scope), do: Arca.Repo.all(from(s in Row, where: s.scope == ^scope))

  defp keys(scope),
    do: Arca.Repo.all(from(s in Row, where: s.scope == ^scope and s.key != "", select: s.key))

  defp read!(actor, reader, scope, selection \\ :all) do
    {:ok, read} = FrameState.read(actor, reader, scope, selection)
    read
  end

  # Two puts released together, each on a connection of its own.
  defp race(one, two) do
    parent = self()

    tasks =
      for fun <- [one, two] do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> unboxed(fun)
          end
        end)
      end

    for %Task{pid: pid} <- tasks, do: assert_receive({:ready, ^pid}, 5_000)
    Enum.each(tasks, &send(&1.pid, :go))
    List.to_tuple(Task.await_many(tasks, 30_000))
  end

  defp unboxed(fun) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Ecto.Adapters.SQL.Sandbox.unboxed_run(pool, fun) end)
  end

  # An athanor no other case names, committed, with a live frame on its
  # shelf; its rows go with it when the case ends.
  defp unboxed_shelf! do
    athanor_id = "ath_fst_race_#{System.unique_integer([:positive])}"
    actor = Arca.Test.Actor.local(athanor_id: athanor_id, user_id: "usr_fst_race")

    on_exit(fn ->
      unboxed(fn ->
        {:ok, _} = Arca.Test.TenantTables.delete_all_for(actor)
        Arca.Repo.delete_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor_id))
      end)
    end)

    frame =
      unboxed(fn ->
        Arca.Test.Actor.ensure_athanor_row(athanor_id)
        frame!(actor, "daily")
      end)

    {actor, frame}
  end

  # ---- puts over a base ----------------------------------------------------

  describe "puts over a base" do
    @describetag :own_connections

    test "two puts of one key on one base at once: one lands, the other is stale with the winner's" do
      {actor, frame} = unboxed_shelf!()
      scope = shelf(actor)

      {one, two} =
        race(
          fn -> frame_put(actor, frame, scope, "k", "one", 0) end,
          fn -> frame_put(actor, frame, scope, "k", "two", 0) end
        )

      [{:ok, %{revision: won}}, {:error, {:stale, stood, winner}}] =
        Enum.sort_by([one, two], &match?({:error, _}, &1))

      assert stood == won
      assert winner in ["one", "two"]

      # The stale put took no revision: the next is the winner's plus one.
      assert {:ok, %{revision: next}} =
               unboxed(fn -> frame_put(actor, frame, scope, "k", "three", won) end)

      assert next == won + 1
    end

    test "puts on two keys at once both land, each with its own revision" do
      {actor, frame} = unboxed_shelf!()
      scope = shelf(actor)

      {{:ok, %{revision: a}}, {:ok, %{revision: b}}} =
        race(
          fn -> frame_put(actor, frame, scope, "a", 1, 0) end,
          fn -> frame_put(actor, frame, scope, "b", 2, 0) end
        )

      assert Enum.sort([a, b]) == [1, 2]
    end
  end

  describe "revisions" do
    test "a key removed and written again never repeats a revision", %{actor: actor} do
      frame = frame!(actor, "daily")
      scope = shelf(actor)

      assert {:ok, %{revision: 1}} = frame_put(actor, frame, scope, "k", "v", 0)
      assert {:ok, %{revision: 2}} = frame_put(actor, frame, scope, "k", nil, 1)
      assert keys(scope) == []
      assert {:ok, %{revision: 3}} = frame_put(actor, frame, scope, "k", "w", 0)
      assert [%{key: "k", value: "w", revision: 3}] = read!(actor, :athanor, scope).items
    end

    test "a put on base 0 after a create and a removal it never saw lands", %{actor: actor} do
      frame = frame!(actor, "daily")
      scope = shelf(actor)

      {:ok, %{revision: 1}} = frame_put(actor, frame, scope, "k", "first", 0)
      {:ok, %{revision: 2}} = frame_put(actor, frame, scope, "k", nil, 1)
      assert {:ok, %{revision: 3}} = frame_put(actor, frame, scope, "k", "late", 0)
    end

    test "a stale put answers the key's revision and value, and 0 for a key absent", %{
      actor: actor
    } do
      frame = frame!(actor, "daily")
      scope = shelf(actor)

      assert {:error, {:stale, 0, nil}} = frame_put(actor, frame, scope, "k", "v", 4)
      {:ok, %{revision: 1}} = frame_put(actor, frame, scope, "k", %{"n" => 1}, 0)

      assert {:error, {:stale, 1, %{"n" => 1}}} =
               frame_put(actor, frame, scope, "k", "v", 0)

      # Neither stale put took a revision.
      assert read!(actor, :athanor, scope, :head).revision == 1
    end
  end

  # ---- the head and the bounds ---------------------------------------------

  describe "the head" do
    test "a put naming the head's key is a malformed key", %{actor: actor} do
      frame = frame!(actor, "daily")

      assert {:error, {:invalid_argument, _}} = frame_put(actor, frame, shelf(actor), "", 1, 0)
      assert rows(shelf(actor)) == []
    end

    test "256 keys a scope: the 257th is refused full whatever the head holds; a removal frees one",
         %{actor: actor} do
      frame = frame!(actor, "daily")
      scope = shelf(actor)

      for n <- 1..256, do: {:ok, _} = frame_put(actor, frame, scope, "k#{n}", n, 0)

      assert {:error, :full} = frame_put(actor, frame, scope, "k257", 257, 0)
      # A key it holds is still written.
      assert {:ok, %{revision: 257}} = frame_put(actor, frame, scope, "k1", "again", 1)
      assert {:ok, _} = frame_put(actor, frame, scope, "k2", nil, 2)
      assert {:ok, _} = frame_put(actor, frame, scope, "k257", 257, 0)
      assert length(keys(scope)) == 256
    end

    test "a read answers no head, newest first; {:key, k} that key alone", %{actor: actor} do
      frame = frame!(actor, "daily")
      scope = shelf(actor)

      {:ok, _} = frame_put(actor, frame, scope, "a", 1, 0)
      {:ok, _} = frame_put(actor, frame, scope, "b", 2, 0)

      assert %{revision: 2, sent_at: nil, items: [%{key: "b"}, %{key: "a"}]} =
               read!(actor, :athanor, scope)

      assert %{items: [%{key: "a", value: 1, revision: 1, by_kind: "person"}]} =
               read!(actor, :athanor, scope, {:key, "a"})

      assert {:error, :not_found} = FrameState.read(actor, :athanor, scope, {:key, ""})
    end

    test "on a full scope of the largest values, :head answers its revision and sent_at alone, " <>
           "its one statement fetching no value",
         %{actor: actor} do
      frame = frame!(actor, "daily")
      scope = shelf(actor)
      value = String.duplicate("x", 3_070)
      assert byte_size(Jason.encode!(value)) == 3_072

      for n <- 1..256, do: {:ok, _} = frame_put(actor, frame, scope, "k#{n}", value, 0)
      {:ok, _} = frame_put(actor, frame, scope, "k1", value, 1, true)

      handler = "frame-state-head-#{System.unique_integer([:positive])}"
      parent = self()

      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if self() == parent, do: send(parent, {:queried, meta[:source], meta[:query]})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert %{revision: 257, sent_at: %DateTime{}, items: []} =
               read!(actor, :athanor, scope, :head)

      :telemetry.detach(handler)

      statements = for {:queried, "frame_state", sql} <- drain(), do: sql
      assert [sql] = statements
      refute sql =~ ~r/\bvalue\b/
    end

    test "a value past 3,072 bytes is too big; a key past 128 bytes or outside its grammar is " <>
           "malformed",
         %{actor: actor} do
      frame = frame!(actor, "daily")
      scope = shelf(actor)

      assert {:error, :too_big} =
               frame_put(actor, frame, scope, "k", String.duplicate("x", 3_071), 0)

      assert {:error, {:invalid_argument, _}} =
               frame_put(actor, frame, scope, String.duplicate("k", 129), 1, 0)

      assert {:error, {:invalid_argument, _}} = frame_put(actor, frame, scope, "a key", 1, 0)
      assert {:ok, _} = frame_put(actor, frame, scope, String.duplicate("k", 128), 1, 0)
      assert {:ok, _} = frame_put(actor, frame, scope, "a_b.c:d/e-F9", 1, 0)
      assert length(keys(scope)) == 2
    end
  end

  defp drain(acc \\ []) do
    receive do
      {:queried, _source, _sql} = message -> drain([message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # ---- the shelf and each scope's life --------------------------------------

  describe "the shelf" do
    test "a put on Monday's daily canvas reads back on Tuesday's and after Monday's thread is " <>
           "deleted, its revisions rising from where they stood",
         %{actor: actor} do
      monday = day!(actor)
      frame = frame!(actor, "daily")
      scope = shelf(actor)

      {:ok, %{revision: 1}} = frame_put(actor, frame, scope, "plan", "run", 0)
      _tuesday = day!(actor)
      assert [%{key: "plan", value: "run"}] = read!(actor, {:frame, frame.id}, scope).items

      {:ok, _} = Arca.Test.Deletion.delete(actor, monday.id)

      assert [%{key: "plan", value: "run"}] = read!(actor, {:frame, frame.id}, scope).items
      assert {:ok, %{revision: 2}} = frame_put(actor, frame, scope, "plan", "rest", 1)
    end
  end

  describe "a scope's life" do
    test "a workspace thread's delete removes its scope", %{actor: actor} do
      workspace = workspace!(actor)
      kept = workspace!(actor)
      frame = frame!(actor, workspace.id)
      other = frame!(actor, kept.id)

      {:ok, _} = frame_put(actor, frame, workspace.id, "k", 1, 0)
      {:ok, _} = frame_put(actor, other, kept.id, "k", 1, 0)

      {:ok, _} = Arca.Test.Deletion.delete(actor, workspace.id)

      assert rows(workspace.id) == []
      assert [_head, _key] = rows(kept.id)
    end

    test "a shared thread's close keeps its state, which no one reads; one person's archive reads on" do
      [a, b] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      thread = group!([a, b])
      frame = frame!(a.actor, thread.id)

      {:ok, _} = frame_put(a.actor, frame, thread.id, "k", "v", 0)
      {:ok, _} = Arca.SharedThreads.archive(server(), thread.id, a.user.id)

      assert [%{key: "k", value: "v"}] =
               read!(b.actor, {:seat, b.user.id}, thread.id).items

      Arca.Test.SharedThreads.close!(thread.id)

      assert [_head, %{key: "k", athanor_id: nil}] = Enum.sort_by(rows(thread.id), & &1.key)
      assert {:error, :not_found} = FrameState.read(b.actor, {:seat, b.user.id}, thread.id, :all)
    end

    test "an athanor's erase removes its scopes and leaves a shared thread's" do
      [a, b] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      thread = group!([a, b])
      workspace = workspace!(a.actor)

      {:ok, _} = frame_put(a.actor, frame!(a.actor, "daily"), shelf(a.actor), "k", 1, 0)
      {:ok, _} = frame_put(a.actor, frame!(a.actor, workspace.id), workspace.id, "k", 1, 0)
      {:ok, _} = frame_put(a.actor, frame!(a.actor, thread.id), thread.id, "k", 1, 0)

      {:ok, _} = Arca.Test.TenantTables.delete_all_for(a.actor)

      assert rows(shelf(a.actor)) == []
      assert rows(workspace.id) == []
      assert [_head, _key] = rows(thread.id)
    end
  end

  # ---- the rule at commit: a frame's put -------------------------------------

  describe "a frame's put" do
    test "one workspace thread's frame puts nothing in another of the same owner's", %{
      actor: actor
    } do
      one = workspace!(actor)
      two = workspace!(actor)
      frame = frame!(actor, one.id)

      assert {:error, :not_found} = frame_put(actor, frame, two.id, "k", 1, 0)
      assert {:error, :not_found} = frame_put(actor, frame, shelf(actor), "k", 1, 0)
      assert {:error, :not_found} = FrameState.read(actor, {:frame, frame.id}, two.id, :all)
      assert rows(two.id) == [] and rows(shelf(actor)) == []
    end

    test "another person's frame, an expired, suspended or validation credential puts nothing",
         %{actor: actor} do
      scope = shelf(actor)
      past = DateTime.add(DateTime.utc_now(), -1, :second)
      someone = %{actor | user_id: "usr_someone_else"}

      for frame <- [
            frame!(actor, "daily", %{user_id: "usr_someone_else"}),
            frame!(actor, "daily", %{deadline: past}),
            frame!(actor, "daily", %{state: "suspended"}),
            frame!(actor, "daily", %{purpose: "validation"})
          ] do
        assert {:error, :not_found} = frame_put(actor, frame, scope, "k", 1, 0)
      end

      assert {:error, :not_found} = frame_put(someone, frame!(actor, "daily"), scope, "k", 1, 0)
      assert rows(scope) == []
    end

    test "after its workspace thread is deleted, its credential revoked, or its canvas " <>
           "replaced, a put takes no revision, writes nothing and makes no head",
         %{actor: actor} do
      deleted = workspace!(actor)
      frame = frame!(actor, deleted.id)
      {:ok, _} = Arca.Test.Deletion.delete(actor, deleted.id)
      assert {:error, :not_found} = frame_put(actor, frame, deleted.id, "k", 1, 0)
      assert rows(deleted.id) == []

      revoked = workspace!(actor)
      frame = frame!(actor, revoked.id)
      revoke!(actor, frame)
      assert {:error, :not_found} = frame_put(actor, frame, revoked.id, "k", 1, 0)
      assert rows(revoked.id) == []

      # The thread's own canvas named anew.
      named = workspace!(actor)
      frame = frame!(actor, named.id)
      kept = frame!(actor, named.id, %{publisher: "bob", name: "kanban"})
      name!(actor, named, "t:bob.kanban")
      assert {:error, :not_found} = frame_put(actor, frame, named.id, "k", 1, 0)
      assert rows(named.id) == []
      assert {:ok, _} = frame_put(actor, kept, named.id, "k", 1, 0)

      # Its canvas cleared: every frame bound to it.
      name!(actor, named, nil)
      assert {:error, :not_found} = frame_put(actor, kept, named.id, "k", 2, 1)
    end

    test "a layout published anew revokes the shelf's frames of another daily canvas and " <>
           "those of workspace threads naming none of another workspace canvas",
         %{actor: actor} do
      user = actor.user_id
      defaulted = workspace!(actor)
      own = workspace!(actor)
      name!(actor, own, "t:alice.board")

      daily = frame!(actor, "daily")
      daily_kept = frame!(actor, "daily", %{publisher: "bob", name: "day"})
      ws = frame!(actor, defaulted.id)
      ws_kept = frame!(actor, defaulted.id, %{publisher: "bob", name: "work"})
      named = frame!(actor, own.id)
      elsewhere = frame!(actor, "daily", %{user_id: "usr_other_person"})

      {:ok, _} = Arca.Layouts.publish(actor, user, layout("t:bob.day", "t:bob.work"), 0)

      assert {:error, :not_found} = frame_put(actor, daily, shelf(actor), "k", 1, 0)
      assert {:error, :not_found} = frame_put(actor, ws, defaulted.id, "k", 1, 0)
      assert rows(shelf(actor)) == [] and rows(defaulted.id) == []

      assert {:ok, _} = frame_put(actor, daily_kept, shelf(actor), "k", 1, 0)
      assert {:ok, _} = frame_put(actor, ws_kept, defaulted.id, "k", 1, 0)
      # A thread naming its own canvas is not the layout's to draw.
      assert {:ok, _} = frame_put(actor, named, own.id, "k", 1, 0)
      # Another person's frame is not the publisher's.
      assert %FrameCredential{state: "active"} = Arca.Repo.get!(FrameCredential, elsewhere.id)
    end
  end

  defp name!(actor, workspace, canvas) do
    turn = turn!(actor, workspace)

    {:ok, _} =
      Threads.name_workspace(actor, turn.id, workspace.id, %{fence: turn.fence, canvas: canvas})

    end!(actor, turn)
  end

  defp layout(daily, workspace),
    do: %Prima.Layout{Prima.Layout.default() | daily: daily, workspace: workspace}

  # ---- the rule at commit: a shared thread -----------------------------------

  describe "a shared thread's put" do
    test "a member's frame writes its rows with no athanor, by the person" do
      [a, b] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      thread = group!([a, b])

      assert {:ok, %{revision: 1}} =
               frame_put(a.actor, frame!(a.actor, thread.id), thread.id, "k", "v", 0)

      assert [%{key: "k", value: "v", by: by, by_kind: "person"}] =
               read!(b.actor, {:frame, frame!(b.actor, thread.id).id}, thread.id).items

      assert by == a.user.id
      assert Enum.all?(rows(thread.id), &is_nil(&1.athanor_id))
    end

    test "the store's own checks: a revoked credential, another page, a closed thread" do
      [a, b] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      thread = group!([a, b])

      revoked = frame!(a.actor, thread.id)
      revoke!(a.actor, revoked)
      assert {:error, :not_found} = frame_put(a.actor, revoked, thread.id, "k", 1, 0)

      other_page = frame!(a.actor, thread.id, %{version_digest: @other_digest})
      assert {:error, :not_found} = frame_put(a.actor, other_page, thread.id, "k", 1, 0)

      Arca.Test.SharedThreads.close!(thread.id)
      # A credential minted after the close still finds the thread closed.
      late = frame!(a.actor, thread.id)
      assert {:error, :archived} = frame_put(a.actor, late, thread.id, "k", 1, 0)

      assert rows(thread.id) == []
    end

    test "a removed member's, a replaced page's and a closed thread's frames are refused by " <>
           "their revoked credentials, and a send admitted before each writes, marks and " <>
           "stamps nothing" do
      [a, b, c] = [
        Arca.Test.Shares.owner!(),
        Arca.Test.Shares.owner!(),
        Arca.Test.Shares.owner!()
      ]

      thread = group!([a, b, c])

      {3, _} =
        Arca.Repo.update_all(
          from(m in Arca.Schemas.SharedThreadMember, where: m.thread_id == ^thread.id),
          set: [tell_aqua: true]
        )

      # A seat's end.
      removed = frame!(b.actor, thread.id)
      {:ok, _} = Arca.SharedThreadMembers.remove(server(), thread.id, b.user.id, a.user.id)
      assert {:error, :not_found} = frame_put(b.actor, removed, thread.id, "k", 1, 0, true)

      # The page replaced.
      replaced = frame!(a.actor, thread.id)
      # A started turn of the placer's: a page is placed in an Aqua's turn.
      {:ok, day} = Arca.Test.Days.thread(a.actor)

      {:ok, %{turn: accepted}} =
        Arca.TurnStorage.accept_message(a.actor, day.id, %{
          message: %{author: a.actor.user_id, sent_by: "person", content: "place the board"},
          turn: %{agent: "aqua", requested_by: a.actor.user_id, origin: :interactive}
        })

      {:ok, turn} =
        Arca.TurnStorage.start(a.actor, accepted.id, %{
          grant: Arca.Test.Actor.grant(a.actor.athanor_id),
          verify: &Arca.Test.Actor.admits/1,
          recovery_limit: 3,
          fence: accepted.fence
        })

      placing = %{
        actor: a.actor,
        id: turn.id,
        attrs: %{fence: turn.fence},
        verify: &Arca.Test.Actor.admits/1
      }

      {:ok, %{revoked: revoked}} =
        Arca.SharedThreads.set_page(server(), thread.id, a.user.id, placed!(a.actor), placing)

      assert {a.user.id, replaced.id} in revoked
      assert {:error, :not_found} = frame_put(a.actor, replaced, thread.id, "k", 1, 0, true)

      # The close, of a frame of the new page.
      closed = frame!(c.actor, thread.id, %{version_digest: @other_digest})
      Arca.Test.SharedThreads.close!(thread.id)
      assert %FrameCredential{state: "revoked"} = Arca.Repo.get!(FrameCredential, closed.id)
      assert {:error, :not_found} = frame_put(c.actor, closed, thread.id, "k", 1, 0, true)

      assert rows(thread.id) == []

      assert Arca.Repo.all(
               from(m in Arca.Schemas.SharedThreadMember,
                 where: m.thread_id == ^thread.id and not is_nil(m.told_seq)
               )
             ) == []
    end

    test "a denied member's frame is refused by its revoked credential, and the keys they wrote " <>
           "stay for the member who remains" do
      [a, b, c] = [
        Arca.Test.Shares.owner!(),
        Arca.Test.Shares.owner!(),
        Arca.Test.Shares.owner!()
      ]

      thread = group!([a, b, c])
      frame = frame!(a.actor, thread.id)
      {:ok, _} = frame_put(a.actor, frame, thread.id, "k", "a's", 0)

      {:ok, _} =
        Arca.SecurityTransitions.deny_user(server(), a.user.id,
          slot: :none,
          verify: fn _rows -> :ok end
        )

      assert {:error, :not_found} = frame_put(a.actor, frame, thread.id, "k", "late", 1)
      assert [%{key: "k", value: "a's"}] = read!(b.actor, {:seat, b.user.id}, thread.id).items
    end

    test "a person not seated reads nothing through a seat" do
      [a, b] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      thread = group!([a])
      {:ok, _} = frame_put(a.actor, frame!(a.actor, thread.id), thread.id, "k", 1, 0)

      assert {:error, :not_found} = FrameState.read(b.actor, {:seat, b.user.id}, thread.id, :all)
      # An athanor's read of a shared thread's id finds none of its rows.
      assert %{revision: 0, items: []} = read!(b.actor, :athanor, thread.id)

      # A seat is the actor's own person's: naming a seated person's id
      # reads nothing for another person's actor.
      assert {:error, :not_found} = FrameState.read(b.actor, {:seat, a.user.id}, thread.id, :all)
      assert [%{key: "k"}] = read!(a.actor, {:seat, a.user.id}, thread.id).items
    end
  end

  # ---- the rule at commit: Aqua's put ------------------------------------------

  # ---- a tincture's scope --------------------------------------------------

  # The tincture alice.board's scope in `owner`'s athanor (an owner!/0's).
  defp board(%{actor: actor}), do: FrameState.tincture_scope(actor, "alice", "board")

  # A share of `owner`'s tincture alice.board, to `audience`.
  defp board_share!(owner, audience \\ %{audience: "everyone"}) do
    %{
      id: Prima.UUID7.generate_id("shr"),
      athanor_id: owner.athanor.id,
      publisher: "alice",
      name: "board",
      created_by: owner.user.id
    }
    |> Map.merge(audience)
    |> Arca.Schemas.Share.changeset()
    |> Arca.Repo.insert!()
  end

  # A visit's live frame credential: the visitor's, in their athanor,
  # bound to no thread and naming `share`.
  defp visit!(visitor, share), do: frame!(visitor.actor, nil, %{share_id: share.id})

  # The owner's own window of alice.board, bound to no thread.
  defp window!(person), do: frame!(person.actor, nil)

  defp share_set!(share, fields) do
    {1, _} =
      Arca.Repo.update_all(from(s in Arca.Schemas.Share, where: s.id == ^share.id), set: fields)
  end

  describe "a tincture's put" do
    test "the owner's window and a visit write one scope in the owner's athanor, each read " <>
           "by the other with `by` naming who wrote it" do
      [owner, visitor] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      share = board_share!(owner)
      scope = board(owner)
      window = window!(owner)
      visit = visit!(visitor, share)

      assert {:ok, %{revision: 1}} = frame_put(owner.actor, window, scope, "mine", 1, 0)
      assert {:ok, %{revision: 2}} = frame_put(visitor.actor, visit, scope, "theirs", 2, 0)

      seen_by_visitor = read!(visitor.actor, {:frame, visit.id}, scope).items
      seen_by_owner = read!(owner.actor, {:frame, window.id}, scope).items
      assert seen_by_visitor == seen_by_owner

      assert [%{key: "theirs", by: by_visitor}, %{key: "mine", by: by_owner}] = seen_by_owner
      assert {by_visitor, by_owner} == {visitor.user.id, owner.user.id}

      # Every row, the head's among them, is the owner's athanor's,
      # whichever actor wrote it.
      assert [_, _, _] = rows = rows(scope)
      assert Enum.all?(rows, &(&1.athanor_id == owner.athanor.id))
      assert read!(visitor.actor, :athanor, scope).items == []
    end

    test "a visit's puts spend no use of its share" do
      [owner, visitor] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      share = board_share!(owner, %{audience: "everyone", person_daily: 1, total_daily: 1})
      visit = visit!(visitor, share)

      for n <- 0..2,
          do: assert({:ok, _} = frame_put(visitor.actor, visit, board(owner), "k", n, n))

      assert Arca.Repo.aggregate(
               from(u in Arca.Schemas.ShareUsage, where: u.share_id == ^share.id),
               :count
             ) == 0
    end

    test "a put with send is refused at a tincture's scope, and one without saves" do
      [owner, visitor] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      visit = visit!(visitor, board_share!(owner))

      assert {:error, {:invalid_argument, _}} =
               frame_put(visitor.actor, visit, board(owner), "k", 1, 0, true)

      assert {:ok, %{revision: 1}} = frame_put(visitor.actor, visit, board(owner), "k", 1, 0)
    end

    test "a window bound to a thread, another tincture's and another person's put nothing " <>
           "at the owner's tincture's scope" do
      [owner, other] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      scope = board(owner)

      bound = frame!(owner.actor, "daily")
      chart = frame!(owner.actor, nil, %{name: "chart"})
      theirs = window!(other)

      assert {:error, :not_found} = frame_put(owner.actor, bound, scope, "k", 1, 0)
      assert {:error, :not_found} = frame_put(owner.actor, chart, scope, "k", 1, 0)
      assert {:error, :not_found} = frame_put(other.actor, theirs, scope, "k", 1, 0)
      # Nor the owner's window at another tincture's scope of theirs.
      assert {:error, :not_found} =
               frame_put(
                 owner.actor,
                 window!(owner),
                 FrameState.tincture_scope(owner.actor, "alice", "chart"),
                 "k",
                 1,
                 0
               )

      assert rows(scope) == []
    end

    test "a visitor who installed the same tincture has two scopes apart: their own window's " <>
           "and the visit's" do
      [owner, visitor] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      visit = visit!(visitor, board_share!(owner))
      own = window!(visitor)

      assert board(owner) != board(visitor)
      {:ok, _} = frame_put(visitor.actor, visit, board(owner), "k", "the owner's", 0)
      {:ok, _} = frame_put(visitor.actor, own, board(visitor), "k", "the visitor's", 0)

      assert [%{value: "the owner's"}] =
               read!(visitor.actor, {:frame, visit.id}, board(owner)).items

      assert [%{value: "the visitor's"}] =
               read!(visitor.actor, {:frame, own.id}, board(visitor)).items

      # Neither window stands for the other's scope.
      assert {:error, :not_found} = frame_put(visitor.actor, visit, board(visitor), "k", 2, 1)
      assert {:error, :not_found} = frame_put(visitor.actor, own, board(owner), "k", 2, 1)

      assert {:error, :not_found} =
               FrameState.read(visitor.actor, {:frame, own.id}, board(owner), :all)

      assert Enum.all?(rows(board(owner)), &(&1.athanor_id == owner.athanor.id))
      assert Enum.all?(rows(board(visitor)), &(&1.athanor_id == visitor.athanor.id))
    end

    test "the store's own checks for a visit: the share revoked, its audience no longer holding " <>
           "the visitor, its athanor not active, another tincture's share, and a credential " <>
           "revoked while an everyone share stands, each with the visit's credential live" do
      [owner, visitor] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      scope = board(owner)
      apart = Arca.Test.Shares.thread!([owner.user.id])

      revoked = board_share!(owner)
      revoked_visit = visit!(visitor, revoked)
      share_set!(revoked, status: "revoked")
      assert {:error, :not_found} = frame_put(visitor.actor, revoked_visit, scope, "k", 1, 0)

      narrowed = board_share!(owner)
      narrowed_visit = visit!(visitor, narrowed)
      share_set!(narrowed, audience: "thread", thread_id: apart.id)
      assert {:error, :not_found} = frame_put(visitor.actor, narrowed_visit, scope, "k", 1, 0)

      chart = board_share!(owner, %{audience: "everyone", name: "chart"})

      assert {:error, :not_found} =
               frame_put(visitor.actor, visit!(visitor, chart), scope, "k", 1, 0)

      standing = board_share!(owner)
      revoked_window = visit!(visitor, standing)
      revoke!(visitor.actor, revoked_window)
      assert {:error, :not_found} = frame_put(visitor.actor, revoked_window, scope, "k", 1, 0)

      assert {:error, :not_found} =
               FrameState.read(visitor.actor, {:frame, revoked_window.id}, scope, :all)

      dormant = visit!(visitor, standing)

      {1, _} =
        Arca.Repo.update_all(
          from(a in Arca.Schemas.Athanor, where: a.id == ^owner.athanor.id),
          set: [status: "suspended"]
        )

      assert {:error, :not_found} = frame_put(visitor.actor, dormant, scope, "k", 1, 0)
      assert rows(scope) == []
    end

    test "after a revoke, a narrowed audience or a seat's end, a put admitted before and " <>
           "committed after writes nothing" do
      [owner, visitor] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      scope = board(owner)
      thread = Arca.Test.Shares.thread!([owner.user.id, visitor.user.id])
      apart = Arca.Test.Shares.thread!([owner.user.id])

      # Each visit's window was open, and its put admitted, before the end.
      revoked = board_share!(owner)
      revoked_visit = visit!(visitor, revoked)

      {:ok, _} =
        Arca.Shares.revoke(owner.actor, revoked.id, Map.take(revoked, [:audience, :thread_id]))

      assert {:error, :not_found} = frame_put(visitor.actor, revoked_visit, scope, "k", 1, 0)

      narrowed = board_share!(owner)
      narrowed_visit = visit!(visitor, narrowed)

      {:ok, _} =
        Arca.Shares.set_audience(
          owner.actor,
          narrowed.id,
          %{audience: "everyone", thread_id: nil},
          %{audience: "thread", thread_id: apart.id},
          line: "board is shared with this chat"
        )

      assert {:error, :not_found} = frame_put(visitor.actor, narrowed_visit, scope, "k", 1, 0)

      seated = board_share!(owner, %{audience: "thread", thread_id: thread.id})
      seated_visit = visit!(visitor, seated)
      assert {:ok, %{revision: 1}} = frame_put(visitor.actor, seated_visit, scope, "k", 1, 0)

      {:ok, _} =
        Arca.SharedThreadMembers.remove(server(), thread.id, visitor.user.id, owner.user.id)

      assert {:error, :not_found} = frame_put(visitor.actor, seated_visit, scope, "k", 2, 1)

      assert [%{key: "k", value: 1}] =
               read!(owner.actor, {:frame, window!(owner).id}, scope).items
    end

    test "a visitor who leaves the thread and rejoins puts nothing through the old window, and " <>
           "a fresh window puts" do
      [owner, visitor] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      thread = Arca.Test.Shares.thread!([owner.user.id, visitor.user.id])
      share = board_share!(owner, %{audience: "thread", thread_id: thread.id})
      old = visit!(visitor, share)

      {:ok, _} =
        Arca.SharedThreadMembers.remove(server(), thread.id, visitor.user.id, owner.user.id)

      {:ok, _} =
        Arca.SharedThreadMembers.seat(server(), thread.id, visitor.user.id, owner.user.id)

      assert {:error, :not_found} = frame_put(visitor.actor, old, board(owner), "k", 1, 0)

      assert {:ok, %{revision: 1}} =
               frame_put(visitor.actor, visit!(visitor, share), board(owner), "k", 1, 0)
    end

    test "a share moved from one chat to another ends the visits of the first chat's people " <>
           "with no seat in the second, and moved back, their old windows put nothing" do
      [owner, first, both] = [
        Arca.Test.Shares.owner!(),
        Arca.Test.Shares.owner!(),
        Arca.Test.Shares.owner!()
      ]

      one = Arca.Test.Shares.thread!([owner.user.id, first.user.id, both.user.id])
      two = Arca.Test.Shares.thread!([owner.user.id, both.user.id])
      share = board_share!(owner, %{audience: "thread", thread_id: one.id})
      [first_visit, both_visit] = [visit!(first, share), visit!(both, share)]

      move = fn from, to ->
        {:ok, _} =
          Arca.Shares.set_audience(
            owner.actor,
            share.id,
            %{audience: "thread", thread_id: from.id},
            %{audience: "thread", thread_id: to.id},
            line: "board is shared with this chat"
          )
      end

      move.(one, two)
      assert {:error, :not_found} = frame_put(first.actor, first_visit, board(owner), "k", 1, 0)

      move.(two, one)
      assert {:error, :not_found} = frame_put(first.actor, first_visit, board(owner), "k", 1, 0)
      # A member seated in both chats kept their visit through each move,
      # and the first chat's person puts again through a fresh window.
      assert {:ok, %{revision: 1}} = frame_put(both.actor, both_visit, board(owner), "k", 1, 0)
      assert {:ok, _} = frame_put(first.actor, visit!(first, share), board(owner), "k", 2, 1)
    end
  end

  describe "Aqua's put" do
    test "lands at its turn's own thread, and the shelf from a daily turn", %{actor: actor} do
      daily = day!(actor)
      turn = started!(actor, daily)

      assert {:ok, %{revision: 1}} =
               put(actor, aqua(turn), shelf(actor), "k", 1, 0)

      assert {:error, :not_found} =
               put(actor, aqua(turn), daily.id, "k", 1, 0)

      end!(actor, turn)

      workspace = workspace!(actor)
      turn = started!(actor, workspace)
      assert {:ok, _} = put(actor, aqua(turn), workspace.id, "k", 1, 0)

      assert {:error, :not_found} =
               put(actor, aqua(turn), shelf(actor), "k", 1, 0)

      assert [%{by_kind: "agent", by: by}] = read!(actor, :athanor, workspace.id).items
      assert by == actor.user_id
    end

    test "with its turn ended or moved writes nothing, from a daily and from a workspace turn",
         %{actor: actor} do
      for {thread, scope} <- [{day!(actor), shelf(actor)}, then(workspace!(actor), &{&1, &1.id})] do
        moved = started!(actor, thread)

        assert {:error, :not_found} =
                 put(actor, aqua(moved, moved.fence + 1), scope, "k", 1, 0)

        end!(actor, moved)
        assert {:error, :not_found} = put(actor, aqua(moved), scope, "k", 1, 0)
        assert rows(scope) == []
      end
    end

    # The standing a page's placement holds Aqua's turn to
    # (`Arca.SharedThreads.set_page/5`), checked at the put's commit.
    test "needs its turn started and standing at commit: a turn only accepted, and a started " <>
           "one whose athanor's standing moved under the same fence, write nothing at any scope" do
      [a, b] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      actor = a.actor
      thread = group!([a, b])
      workspace = workspace!(actor)

      for {home, scope} <- [
            {day!(actor), shelf(actor)},
            {workspace, workspace.id},
            {day!(actor), thread.id}
          ] do
        accepted = turn!(actor, home)
        assert {:error, :missing_grant} = put(actor, aqua(accepted), scope, "k", 1, 0)
        end!(actor, accepted)
        assert rows(scope) == []
      end

      started = started!(actor, day!(actor))
      assert {:ok, %{revision: 1}} = put(actor, aqua(started), thread.id, "k", 1, 0)
      moved!(actor.athanor_id)
      assert {:error, :not_standing} = put(actor, aqua(started), thread.id, "k", 2, 1)
      assert [%{value: 1}] = read!(actor, {:seat, a.user.id}, thread.id).items
    end

    test "is never a send", %{actor: actor} do
      turn = started!(actor, day!(actor))

      assert {:error, {:invalid_argument, _}} =
               put(actor, aqua(turn), shelf(actor), "k", 1, 0, true)
    end

    test "in a shared thread marks no seat and stamps no send, every switch on" do
      [a, b] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      thread = group!([a, b])

      {2, _} =
        Arca.Repo.update_all(
          from(m in Arca.Schemas.SharedThreadMember, where: m.thread_id == ^thread.id),
          set: [tell_aqua: true]
        )

      for {owner, base} <- [{a, 0}, {b, 1}] do
        turn = started!(owner.actor, day!(owner.actor))
        aqua = aqua(turn)
        assert {:ok, _} = put(owner.actor, aqua, thread.id, "k", owner.user.id, base)

        # Aqua's put is never a send: one marked a send is refused before
        # any statement, in a shared thread as on the shelf.
        assert {:error, {:invalid_argument, _}} =
                 put(owner.actor, aqua, thread.id, "k", "sent", base + 1, true)
      end

      assert Arca.Repo.all(
               from(m in Arca.Schemas.SharedThreadMember,
                 where: m.thread_id == ^thread.id,
                 select: {m.told_seq, m.told_revision}
               )
             ) == [{nil, nil}, {nil, nil}]

      assert %{revision: 2, sent_at: nil} = read!(a.actor, {:seat, a.user.id}, thread.id, :head)
    end

    test "from one standing daily turn: lands in an open group, and after its close a second " <>
           "read finds nothing and its put is refused" do
      [a, b] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      thread = group!([a, b])
      turn = started!(a.actor, day!(a.actor))
      aqua = aqua(turn)

      assert {:ok, %{revision: 1}} = put(a.actor, aqua, thread.id, "k", "v", 0)
      assert [%{by_kind: "agent"}] = read!(a.actor, {:seat, a.user.id}, thread.id).items

      Arca.Test.SharedThreads.close!(thread.id)

      assert {:error, :not_found} = FrameState.read(a.actor, {:seat, a.user.id}, thread.id, :all)
      assert {:error, :archived} = put(a.actor, aqua, thread.id, "k", "w", 1)
    end

    test "is refused in a group the person does not sit in" do
      [a, b] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      thread = group!([b])
      turn = started!(a.actor, day!(a.actor))

      assert {:error, :not_found} =
               put(a.actor, aqua(turn), thread.id, "k", 1, 0)

      assert rows(thread.id) == []
    end
  end

  # ---- a send ---------------------------------------------------------------

  describe "a put marked a send" do
    test "in an own thread writes one canvas_send while one is pending, and stamps sent_at", %{
      actor: actor
    } do
      workspace = workspace!(actor)
      frame = frame!(actor, workspace.id)

      {:ok, _} = frame_put(actor, frame, workspace.id, "k", 1, 0)
      {:ok, %{revision: 2}} = frame_put(actor, frame, workspace.id, "k", 2, 1, true)
      {:ok, _} = frame_put(actor, frame, workspace.id, "k", 3, 2, true)

      {:ok, [record]} = Arca.Outbox.pending(actor, @consumer, "canvas_send")
      assert record.source_id == workspace.id <> ":" <> actor.user_id
      assert record.snapshot["revision"] == 1
      assert %{sent_at: %DateTime{}} = read!(actor, :athanor, workspace.id, :head)
    end

    test "on the shelf writes its record too; a tincture's scope takes none", %{actor: actor} do
      frame = frame!(actor, "daily")
      {:ok, _} = frame_put(actor, frame, shelf(actor), "k", 1, 0, true)

      {:ok, [record]} = Arca.Outbox.pending(actor, @consumer, "canvas_send")
      assert record.source_id == shelf(actor) <> ":" <> actor.user_id

      assert {:error, {:invalid_argument, _}} =
               frame_put(actor, frame, "t:" <> actor.athanor_id <> ":abc", "k", 1, 0, true)
    end

    test "in a shared thread marks every seat whose switch is on once, whoever sent, and stamps sent_at" do
      [a, b] = [Arca.Test.Shares.owner!(), Arca.Test.Shares.owner!()]
      thread = group!([a, b])

      {1, _} =
        Arca.Repo.update_all(
          from(m in Arca.Schemas.SharedThreadMember,
            where: m.thread_id == ^thread.id and m.user_id == ^a.user.id
          ),
          set: [tell_aqua: true]
        )

      frame = frame!(a.actor, thread.id)
      {:ok, _} = frame_put(a.actor, frame, thread.id, "k", 1, 0)
      {:ok, _} = frame_put(a.actor, frame, thread.id, "k", 2, 1, true)
      {:ok, _} = frame_put(a.actor, frame, thread.id, "k", 3, 2, true)

      # The sender's own send, their switch on and the other's off, marks
      # the sender's seat alone, once, by the first send: the thread's
      # newest line and the head revision before its write.
      marked = marks(thread)
      assert {seq, 1} = marked[a.user.id]
      assert marked[b.user.id] == {nil, nil}
      assert is_integer(seq)
      assert {:ok, []} = Arca.Outbox.pending(a.actor, @consumer, "canvas_send")
      assert %{sent_at: %DateTime{}} = read!(a.actor, {:seat, a.user.id}, thread.id, :head)

      # The other member's send marks every seat whose switch is on: the
      # first sender's, not their own.
      Arca.Repo.update_all(
        from(m in Arca.Schemas.SharedThreadMember, where: m.thread_id == ^thread.id),
        set: [told_seq: nil, told_revision: nil]
      )

      theirs = frame!(b.actor, thread.id)
      {:ok, _} = frame_put(b.actor, theirs, thread.id, "k", 4, 3, true)
      assert %{a.user.id => {seq, 3}, b.user.id => {nil, nil}} == marks(thread)
    end
  end

  defp marks(thread) do
    from(m in Arca.Schemas.SharedThreadMember,
      where: m.thread_id == ^thread.id,
      select: {m.user_id, {m.told_seq, m.told_revision}}
    )
    |> Arca.Repo.all()
    |> Map.new()
  end

  # ---- one publisher ----------------------------------------------------------

  describe "its change" do
    test "a committed put announces one change; a refused put none", %{actor: actor} do
      frame = frame!(actor, "daily")
      scope = shelf(actor)
      handler = "frame-state-change-#{System.unique_integer([:positive])}"
      parent = self()

      :telemetry.attach(
        handler,
        FrameState.event(),
        fn _event, _measurements, meta, _config -> send(parent, {:changed, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, %{revision: 1}} = frame_put(actor, frame, scope, "k", %{"a" => 1}, 0)

      assert_received {:changed,
                       %{
                         scope: ^scope,
                         key: "k",
                         kind: :set,
                         value: %{"a" => 1},
                         revision: 1,
                         by_kind: "person"
                       }}

      {:error, {:stale, 1, _}} = frame_put(actor, frame, scope, "k", 2, 0)
      {:ok, %{revision: 2}} = frame_put(actor, frame, scope, "k", nil, 1)
      assert_received {:changed, %{kind: :removed, value: nil, revision: 2}}
      refute_received {:changed, _}
    end
  end
end
