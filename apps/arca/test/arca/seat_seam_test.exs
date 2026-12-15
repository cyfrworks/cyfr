# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SeatSeamTest do
  @moduledoc """
  The seat seam: every statement over a shared thread's people reads
  through its caller's seat, or is a statement the roster names with its
  reason and its bound (`Arca.SharedThreads`' moduledoc, "Reads through a
  seat").

  It reads every source of `apps/*/lib` one statement at a time. A
  statement is each `Arca.Repo` call with the query it is given, read
  with every clause its function composes into that query: a variable
  bound before the call, a function bound to a variable and called, a
  function of its own module that issues no `Arca.Repo` call (a query
  helper, read with its parameters bound to the call's arguments), a
  literal module attribute, and a parameter of the function, read at each
  call of the function in its module with that call's argument. A query
  `Enum`'s functions are given with `&Arca.Repo.verb/1` is that verb's
  statement, one per element of a written list. Each `subquery(...)` and
  each SQL fragment that reads a table is a statement of its own.

  It reads every statement over `thread_members`, and every one over
  `threads`, `messages` or `frame_state` without the athanor's condition: that column
  equal to or among anything but `nil`, a conjunct of a `where` (a
  condition no row of no athanor meets), one of the scoping helpers
  (`where_tenant`, `where_athanor`, `stamp_tenant!`), or, for an insert,
  the column given a value in its rows. A join's condition and an `or`
  scope nothing.

  A statement passes when it holds its caller's seat in itself: a
  binding over `thread_members` whose `user_id` is compared with a pinned
  value and whose `status` with `"active"`, each a conjunct of a `where`
  or of an inner join's condition, or a conjunct `x in subquery(...)` or
  `exists(subquery(...))` whose subquery holds one. Otherwise a row of
  `@roster` names it: its function, its class, the reason with its bound,
  and each statement it covers by the table the statement reads first and
  the fields its conditions name. A statement covered by a row names
  every field the row lists, so one that loses a field of its bound
  matches no row; each of a row's statements pairs with one of the
  function's own, and every one of the function's that holds no seat with
  one of the row's, so a statement the function gains matches none
  either. The roster is exact: a row whose function is gone, issues no
  statement this seam reads, names none or carries no reason fails.

  What it cannot see: a query that reaches a function as an argument from
  another module, or through two calls in its own; a function defined
  inside a quote or by a macro; `Arca.Repo` under another name than its
  own or `Repo`; and a positional binding named otherwise than its
  source's, read as the statement's first table. A fragment's SQL is read
  for the tables after `FROM`, `JOIN`, `INTO` and `UPDATE` and the fields
  its `WHERE` compares, and never holds a seat.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)

  # The functions of Arca.Repo that run a statement, as
  # Arca.UnscopedQuerySeamTest names them, less transact and transaction,
  # whose function's own statements are read where they are written.
  @verbs ~w(aggregate all all_by delete delete! delete_all exists? explain get get! get_by
            get_by! insert insert! insert_all insert_or_update insert_or_update! one one!
            preload query query! query_many query_many! reload reload! stream update update!
            update_all)a
  @sql_verbs [:query, :query!, :query_many, :query_many!]
  @insert_verbs [:insert, :insert!, :insert_all, :insert_or_update, :insert_or_update!]
  @scoping [:where_tenant, :where_athanor, :stamp_tenant!]
  @inner_joins [:join, :inner_join, :inner_lateral_join]
  @joins @inner_joins ++
           [:left_join, :right_join, :full_join, :cross_join, :cross_lateral_join] ++
           [:left_lateral_join]

  # Each class of row: the seat rule's listed exceptions (contract
  # numbers 1 to 8; the invitation's issuer, 5, holds a seat in itself),
  # its second form, the athanor side's statements without the
  # athanor's condition, and a fragment correlated to its statement's
  # seated row.
  @classes %{
    making:
      "the making: a thread's row inserted, read back and found, and its first seats, " <>
        "in the one transaction that makes or finds it",
    quota: "a quota count, answering a count alone under the people's locks",
    cleanup:
      "a leave's or a denial's cleanup, bounded by the threads it locked, or a withdrawn " <>
        "invitation's, by its identifier",
    announcement:
      "an announcement's read, after a change committed under its caller's seat; " <>
        "nothing it reads reaches a caller",
    sign_in: "a person's invitations at sign-in, by their own identifier",
    sweep: "the platform's sweep of directory heads",
    after_seat:
      "a step after the caller's seat was read under the thread's lock in another " <>
        "function, which one statement does not show",
    correlated:
      "a fragment read row by row of the seated row of the statement it sits in, " <>
        "by that row's thread",
    athanor_side: "an athanor's own statement that holds no athanor's condition in itself",
    frame_state:
      "a shared thread's state, written or read after the frame's credential row was read " <>
        "live and bound to the scope in the same transaction (under the thread's lock for a " <>
        "put), or after the person's seat was read under the thread's lock",
    marked: "the crew's one read across the CYFR of the athanors whose owner holds a marked seat"
  }

  @roster %{
    "Arca.SharedThreads.create/2" =>
      {:making,
       "the thread's row, inserted with no athanor, and read back by its id; " <>
         "bound: the one thread the transaction inserts",
       [threads: [], threads: [:id, :athanor_id]]},
    "Arca.SharedThreads.make_pair/3" =>
      {:making,
       "the pair's row, inserted with no athanor unless an open pair holds its pair_of, " <>
         "and read back by its id; bound: the one pair the transaction inserts",
       [threads: [], threads: [:id, :athanor_id]]},
    "Arca.SharedThreads.open_pair/1" =>
      {:making,
       "the open pair found by pair_of, after both people's seats were read under their " <>
         "locks; bound: the one pair the two people name",
       [threads: [:kind, :pair_of, :archived_at, :athanor_id]]},
    "Arca.SharedThreadMembers.seat!/4" =>
      {:making,
       "whether the thread the making inserted holds any row yet, read under its lock; " <>
         "bound: that one thread", [thread_members: [:thread_id]]},
    "Arca.SharedThreadMembers.first_seats/4" =>
      {:making,
       "the making's people, one for a thread and two for a pair, in one insert into " <>
         "the thread seat!/4 read empty; bound: that one thread", [thread_members: []]},
    "Arca.SharedThreads.created/1" =>
      {:quota,
       "a creator's open threads counted by created_by, whether they sit in them or not; " <>
         "bound: the one creator, a count alone",
       [threads: [:created_by, :kind, :archived_at, :athanor_id]]},
    "Arca.SharedThreads.pairs_cap/2" =>
      {:quota,
       "one of a pair's two people's open pairs counted by that person's own seats, " <>
         "which may be pairs the caller never joined; bound: the one person, a count alone",
       [threads: [:kind, :archived_at, :athanor_id, :user_id, :status]]},
    "Arca.SharedThreadMembers.last?/2" =>
      {:cleanup,
       "the one thread the leave or its read locked, read for any seat but the leaver's; " <>
         "bound: that thread's id", [thread_members: [:thread_id, :status, :user_id]]},
    "Arca.SharedThreads.closed!/1" =>
      {:cleanup,
       "the close of the one thread the last leave or a denial locked, its archived_at " <>
         "set by its id; bound: that thread", [threads: [:id, :athanor_id, :archived_at]]},
    "Arca.SecurityTransitions.lock_shared_threads/1" =>
      {:cleanup, "the denied person's threads, locked by their own seats; bound: the one person",
       [threads: [:id, :athanor_id]]},
    "Arca.SecurityTransitions.leave_shared_threads/4" =>
      {:cleanup,
       "the denied person's invitations by their identifier deleted, the threads it " <>
         "locked read for seats left, and those left empty and every pair closed; " <>
         "bound: the identifier and the locked threads' ids",
       [
         thread_members: [:person_identifier, :status],
         thread_members: [:thread_id, :status],
         threads: [:id, :athanor_id, :archived_at]
       ]},
    "Arca.SecurityTransitions.deny_holds/2" =>
      {:cleanup,
       "whether the denied person holds any row after the denial; bound: the one person",
       [thread_members: [:user_id]]},
    "Arca.SharedThreads.get/2" =>
      {:announcement, "the thread by its id alone; bound: the one thread the change named",
       [threads: [:id, :athanor_id]]},
    "Arca.SharedThreadMembers.list/2" =>
      {:announcement, "who is seated, to tell them; bound: the one thread the change named",
       [thread_members: [:thread_id]]},
    "Arca.SharedThreadMembers.unread/2" =>
      {:announcement,
       "what each seat of the thread has unread, to tell them; bound: the one thread the " <>
         "change named", [thread_members: [:thread_id, :status]]},
    "Arca.SharedThreadMembers.activate/3" =>
      {:sign_in,
       "the person's invitations in the open threads made their seats; bound: their own " <>
         "identifier", [thread_members: [:person_identifier, :status]]},
    "Arca.SharedThreadMembers.lock_open_threads/1" =>
      {:sign_in,
       "the open threads the person's invitations name, locked in id order; bound: their " <>
         "own identifier",
       [threads: [:id, :archived_at, :athanor_id], thread_members: [:person_identifier, :status]]},
    "Arca.SharedThreadMembers.invited?/2" =>
      {:cleanup,
       "whether any invitation is left for the identifier whose invitation was withdrawn, " <>
         "a yes or no that reaches no caller; bound: the one identifier",
       [thread_members: [:person_identifier, :status]]},
    "Arca.SharedThreadMembers.withdraw_identifier/2" =>
      {:sign_in,
       "the threads the identifier's invitations name, locked, and those invitations " <>
         "deleted; bound: the one identifier",
       [
         threads: [:id, :athanor_id],
         thread_members: [:person_identifier, :status],
         thread_members: [:person_identifier, :status]
       ]},
    "Arca.DirectoryHeads.unheld_swept/2" =>
      {:sweep,
       "the pending invitations' identifiers alone, which keep a head from the sweep; " <>
         "bound: invitations, their identifiers alone",
       [thread_members: [:status, :person_identifier]]},
    "Arca.SharedThreads.lock!/1" =>
      {:after_seat,
       "the thread's lock, which every change of a seat takes before the seat is read " <>
         "(seated?/2, held_by/2); bound: the one thread by its id", [threads: [:id, :athanor_id]]},
    "Arca.Shares.lock_thread/1" =>
      {:after_seat,
       "a thread share's thread, locked before the creator's seat in it is read " <>
         "(active_member?/2); bound: the one thread by its id", [threads: [:id, :athanor_id]]},
    "Arca.SharedThreads.transition/5" =>
      {:after_seat,
       "after lock!/1 and the caller's seat read under it (own_seat/2): the one thread " <>
         "by its id, changed and read back",
       [threads: [:id, :athanor_id], threads: [:id, :athanor_id]]},
    "Arca.SharedThreadMembers.add/5" =>
      {:after_seat,
       "after the thread's lock and the adder's seat read under it (seated/2): the row " <>
         "inserted and read back by its id", [thread_members: [], thread_members: [:id]]},
    "Arca.SharedThreadMembers.not_held/2" =>
      {:after_seat,
       "after add/5's lock and seat read: whether the thread holds the invitation; " <>
         "bound: the one thread and identifier",
       [thread_members: [:thread_id, :person_identifier, :status]]},
    "Arca.SharedThreadMembers.people_cap/2" =>
      {:after_seat,
       "after add/5's lock and seat read: the thread's rows counted; bound: the one " <>
         "thread, a count alone", [thread_members: [:thread_id]]},
    "Arca.SharedThreadMembers.drop/1" =>
      {:after_seat,
       "after held_by/2 locked the thread and read the caller's seat: withdraw/4's " <>
         "invitation deleted; bound: the one thread and identifier",
       [thread_members: [:thread_id, :person_identifier, :status]]},
    "Arca.SharedMessages.write/3" =>
      {:after_seat,
       "inside insert!/3, after its caller locked the thread and read the seat that " <>
         "admits the line (seated_write/2): the thread's last seq and the line inserted; " <>
         "bound: the one thread", [messages: [:thread_id], messages: []]},
    "Arca.SharedMessages.touch/3" =>
      {:after_seat,
       "after write/3: the thread's last_message_at moved and the line read back by its " <>
         "id; bound: the one thread and line",
       [threads: [:id, :athanor_id, :archived_at], messages: [:id]]},
    "Arca.SharedThreads.list_for/2" =>
      {:correlated,
       "each listed thread's unread count, by the seated row's thread, mark and person",
       [messages: [:thread_id, :kind, :seq, :author]]},
    "Arca.SharedMessages.read_tail/4" =>
      {:correlated,
       "the thread's newest lines and its unread count, by the seated row's thread, mark " <>
         "and person",
       [messages: [:thread_id, :kind], messages: [:thread_id, :kind, :seq, :author]]},
    "Arca.ThreadStorage.delete_rows/5" =>
      {:athanor_side,
       "a deleted thread's messages, by the ids read under the actor's athanor first",
       [messages: [:thread_id]]},
    "Arca.TurnStorage.nudge_candidates/3" =>
      {:athanor_side,
       "the nudging job's workspace threads across athanors, each then read under its " <>
         "own athanor's actor", [threads: [:workspace_state, :archived_at]]},
    "Arca.ThreadStorage.update/3" =>
      {:athanor_side,
       "the one thread thread_row/2 read under the actor's athanor, written by its id",
       [threads: []]},
    "Arca.ThreadStorage.name_workspace/4" =>
      {:athanor_side,
       "the one workspace held_row/2 read under the actor's athanor, written by its id",
       [threads: []]},
    "Arca.ThreadStorage.put!/3" =>
      {:athanor_side, "the one thread its head matched to the actor's athanor, written by its id",
       [threads: []]},
    "Arca.ThreadStorage.update_message/3" =>
      {:athanor_side,
       "the one message message_row/2 read under the actor's athanor, written by its id",
       [messages: []]},
    "Arca.TurnStorage.open_turn!/6" =>
      {:athanor_side,
       "the one thread the turn opens on, read under the actor's athanor, written by its id",
       [threads: []]},
    "Arca.FrameState.shared/3" =>
      {:frame_state,
       "a frame's put and refresh, and Aqua's after the seat: the head made or raised and " <>
         "stamped, a key read, counted, written and removed, the head and the keys read, and " <>
         "the thread's newest line for a send's marks; bound: the one scope's rows",
       [
         frame_state: [],
         frame_state: [],
         frame_state: [:scope, :key],
         frame_state: [:scope, :key],
         frame_state: [],
         frame_state: [:scope, :key],
         frame_state: [:scope, :key],
         frame_state: [:scope, :key],
         messages: [:thread_id]
       ]},
    "Arca.SharedThreadMembers.marked_athanors/1" =>
      {:marked,
       "the athanors whose owner holds a seat with marks; bound: marked active seats alone",
       [athanors: [:status, :told_seq]]},
    "Arca.SharedThreads.place/6" =>
      {:after_seat,
       "a placement's page columns written and read back by the thread's id, after " <>
         "placeable/2 read the placer's seat under the thread's lock (set_page/5, and " <>
         "place_starter_page/4, the making's, only while the thread names no page and " <>
         "for its maker); bound: that one thread",
       [threads: [:athanor_id, :id], threads: [:athanor_id, :id]]},
    "Arca.SharedThreadMembers.mark!/2" =>
      {:after_seat,
       "a send's marks on the seats whose switch is on, in the sender's transaction after " <>
         "its seat was read under the thread's lock; bound: that one thread's seats",
       [thread_members: [:status, :tell_aqua, :thread_id, :told_seq]]},
    "Arca.SharedThreadMembers.unmark!/1" =>
      {:after_seat,
       "a close's dropping of every seat's marks, in the closing transaction after the " <>
         "closer's or leaver's seat was read under the thread's lock; bound: that one " <>
         "thread's seats", [thread_members: [:thread_id, :told_seq]]},
    "Arca.SharedThreadMembers.marked/1" =>
      {:athanor_side,
       "the athanor's own owner's marked seats, read by the athanor it owns; bound: that one " <>
         "person's seats", [thread_members: [:id, :owner_user_id, :status, :told_seq, :user_id]]},
    "Arca.SharedThreadMembers.take_marks!/2" =>
      {:athanor_side,
       "the athanor's own owner's seat in one thread, its marks taken under the thread's lock " <>
         "in the accepting transaction; bound: that one seat",
       [
         thread_members: [:id, :owner_user_id, :status, :thread_id, :user_id],
         thread_members: [:id]
       ]}
  }

  setup_all do
    files =
      for path <- Prima.Test.SourceTree.files!(Path.join([@root, "apps/*/lib", "**/*.ex"])),
          into: %{},
          do: {Path.relative_to(path, @root), path}

    tables = tables(Map.values(files))

    statements =
      for {relative, path} <- files,
          into: %{},
          do: {relative, file_statements(relative, Prima.Test.SourceTree.quoted(path), tables)}

    %{files: files, tables: tables, statements: statements}
  end

  # ---- the tests -----------------------------------------------------------

  test "the tree holds the seat rule, every row matched", %{statements: statements} do
    assert problems(statements) == [],
           """
           Statements over a shared thread's people that hold no seat and match no row, or
           rows that match nothing:

           #{Enum.map_join(problems(statements), "\n", &"  #{&1}")}

           A caller's statement reads through their active seat: a join, a condition or a
           subquery reaching thread_members by their user_id with status "active". A
           statement that cannot is one of the seat rule's listed exceptions or its second
           form, and gets a row in @roster: its function, its class, the reason with its
           bound, and its statements by table and the fields of their bound.
           """
  end

  test "a row whose function is gone, reads nothing here or carries no reason fails",
       %{statements: statements} do
    gone =
      Map.put(@roster, "Arca.SharedThreads.gone/1", {:making, "a gone function", [threads: []]})

    assert [problem] = problems(statements, gone)
    assert problem =~ "Arca.SharedThreads.gone/1"

    unread =
      Map.put(@roster, "Arca.SharedThreads.valid/1", {:making, "reads nothing", [threads: []]})

    assert [problem] = problems(statements, unread)
    assert problem =~ "Arca.SharedThreads.valid/1"

    blank = Map.update!(@roster, "Arca.SharedThreads.open_pair/1", &put_elem(&1, 1, " "))
    assert [problem] = problems(statements, blank)
    assert problem =~ "Arca.SharedThreads.open_pair/1" and problem =~ "no reason"

    extra =
      Map.update!(@roster, "Arca.SharedThreads.open_pair/1", fn {class, reason, entries} ->
        {class, reason, entries ++ [threads: [:id]]}
      end)

    assert [problem] = problems(statements, extra)
    assert problem =~ "Arca.SharedThreads.open_pair/1"
  end

  # Planted: a statement over thread_members that holds no seat, in a seat
  # module and in another, matches no row; holding the seat, it passes.
  test "a statement over thread_members with no seat and no row fails", context do
    unseated = "Arca.Repo.all(from(m in SharedThreadMember, where: m.thread_id == ^id))"

    seated =
      "Arca.Repo.all(from(m in SharedThreadMember, " <>
        "where: m.thread_id == ^id and m.user_id == ^user_id and m.status == \"active\"))"

    for {path, module} <- [
          {"apps/arca/lib/arca/shared_thread_members.ex", "Arca.SharedThreadMembers"},
          {"apps/sanctum/lib/sanctum/planted.ex", "Sanctum.Planted"}
        ] do
      assert [problem] = problems(plant(context, path, module, unseated))
      assert problem =~ "#{module}.planted/2" and problem =~ "thread_members"

      assert problems(plant(context, path, module, seated)) == []
    end
  end

  # Planted: a statement over threads or messages with neither the
  # athanor's condition, a seat nor a row fails; `athanor_id IS NULL` is
  # no athanor's condition, an `or` scopes nothing, and a left join's
  # condition holds no seat.
  test "a statement over threads or messages with no athanor, no seat and no row fails",
       context do
    path = "apps/arca/lib/arca/planted.ex"

    failing = [
      "Arca.Repo.all(from(t in Thread, where: t.id == ^id))",
      "Arca.Repo.all(from(t in Thread, where: t.id == ^id and is_nil(t.athanor_id)))",
      "Arca.Repo.all(from(t in Thread, where: t.id == ^id or t.athanor_id == ^user_id))",
      "Arca.Repo.delete_all(from(s in Message, where: s.thread_id == ^id))",
      "Arca.Repo.insert_all(Message, [%{id: id, thread_id: id, athanor_id: nil}])",
      "Arca.Repo.all(from(t in Thread, left_join: m in SharedThreadMember, " <>
        "on: m.thread_id == t.id and m.user_id == ^user_id and m.status == \"active\", " <>
        "where: t.id == ^id))"
    ]

    for statement <- failing do
      assert [problem] = problems(plant(context, path, "Arca.Planted", statement)),
             "a planted #{statement} was not found"

      assert problem =~ "Arca.Planted.planted/2"
    end

    passing = [
      "Arca.Repo.all(from(t in Thread, where: t.id == ^id and t.athanor_id == ^user_id))",
      "Arca.Repo.get_by(Thread, id: id, athanor_id: user_id)",
      "Arca.Repo.insert_all(Message, [%{id: id, thread_id: id, athanor_id: user_id}])",
      "Arca.Repo.all(from(t in Thread, join: m in SharedThreadMember, " <>
        "on: m.thread_id == t.id and m.user_id == ^user_id and m.status == \"active\", " <>
        "where: t.id == ^id))"
    ]

    for statement <- passing do
      assert problems(plant(context, path, "Arca.Planted", statement)) == [],
             "a planted #{statement} was read as unseated"
    end
  end

  # Planted: a subquery is a statement of its own, so one that holds no
  # seat fails inside a seated statement and inside a rostered function
  # whose own statement still matches its row.
  test "a planted subquery fails, also inside a rostered function", context do
    subquery =
      "Arca.Repo.all(from(m in SharedThreadMember, " <>
        "where: m.user_id == ^user_id and m.status == \"active\" and " <>
        "m.thread_id in subquery(from(x in SharedThreadMember, select: x.thread_id))))"

    assert [problem] =
             problems(plant(context, "apps/arca/lib/arca/planted.ex", "Arca.Planted", subquery))

    assert problem =~ "Arca.Planted.planted/2" and problem =~ "thread_members"

    path = "apps/arca/lib/arca/shared_threads.ex"
    bound = "t.created_by == ^by and "
    source = Prima.Test.SourceTree.read(Path.join(@root, path))
    assert String.contains?(source, bound)

    widened =
      String.replace(
        source,
        bound,
        bound <> "t.id in subquery(from(m in SharedThreadMember, select: m.thread_id)) and "
      )

    assert [problem] = problems(replace(context, path, widened))
    assert problem =~ "Arca.SharedThreads.created/1"
  end

  # The directory's sweep reads pending invitations by their status: the
  # bound its row names. Without it, the subquery reads every seat's
  # identifier and matches no row.
  test "the directory's subquery without its bound fails", context do
    path = "apps/arca/lib/arca/directory_heads.ex"
    source = Prima.Test.SourceTree.read(Path.join(@root, path))
    bound = ~s(m.status == "invited" and )
    assert String.contains?(source, bound)

    assert [problem] = problems(replace(context, path, String.replace(source, bound, "")))
    assert problem =~ "Arca.DirectoryHeads.unheld_swept/2"
  end

  # A shared thread's state is read by its scope alone only in the store's
  # listed exception: a planted read by scope alone fails in the store and
  # in another module, and inside the excepted function itself; the
  # athanor's condition or a seat passes it.
  test "a planted read of frame_state by scope alone fails, also inside its exception", context do
    by_scope = "Arca.Repo.all(from(s in Arca.Schemas.FrameState, where: s.scope == ^id))"

    for {path, module} <- [
          {"apps/arca/lib/arca/frame_state.ex", "Arca.FrameState"},
          {"apps/arca/lib/arca/planted.ex", "Arca.Planted"}
        ] do
      assert [problem] = problems(plant(context, path, module, by_scope))
      assert problem =~ "#{module}.planted/2" and problem =~ "frame_state"
    end

    passing = [
      "Arca.Repo.all(from(s in Arca.Schemas.FrameState, " <>
        "where: s.scope == ^id and s.athanor_id == ^user_id))",
      "Arca.Repo.all(from(s in Arca.Schemas.FrameState, where: s.scope == ^id and " <>
        "s.scope in subquery(from(m in SharedThreadMember, where: m.user_id == ^user_id and " <>
        "m.status == \"active\", select: m.thread_id))))"
    ]

    for statement <- passing do
      planted = plant(context, "apps/arca/lib/arca/planted.ex", "Arca.Planted", statement)
      assert problems(planted) == [], "a planted #{statement} was read as unscoped"
    end

    path = "apps/arca/lib/arca/frame_state.ex"
    source = Prima.Test.SourceTree.read(Path.join(@root, path))
    anchor = "      :seq ->\n"
    assert String.contains?(source, anchor)

    widened =
      String.replace(
        source,
        anchor,
        "      :every ->\n        Repo.all(from(s in Row, where: s.key == ^arg))\n\n" <> anchor
      )

    assert [problem] = problems(replace(context, path, widened))
    assert problem =~ "Arca.FrameState.shared/3"
  end

  # Positive controls: each way a statement is given its query is read,
  # so a "none" from the tree is the tree's and not the reading's.
  test "each way a statement is given its query is read", context do
    path = "apps/arca/lib/arca/planted.ex"
    query = "from(m in SharedThreadMember, where: m.thread_id == ^id)"

    forms = [
      variable: "q = #{query}\n    Arca.Repo.all(q)",
      pipe: "#{query} |> Arca.Repo.all()",
      helper: "Arca.Repo.all(people(id))",
      bound_function: "f = fn id -> #{query} end\n    Arca.Repo.all(f.(id))",
      parameter: "run(#{query})",
      capture: "Enum.any?([#{query}], &Arca.Repo.exists?/1)",
      fragment:
        "Arca.Repo.all(from(t in Thread, where: t.athanor_id == ^user_id, " <>
          "select: fragment(\"(SELECT count(*) FROM thread_members AS x WHERE x.thread_id = ?)\", t.id)))"
    ]

    extra = """
      defp people(id), do: #{query}
      defp run(q), do: Arca.Repo.all(q)
    """

    for {form, statement} <- forms do
      found = problems(plant(context, path, "Arca.Planted", statement, extra))
      assert [_problem] = found, "the #{form} form was not read: #{inspect(found)}"
      assert hd(found) =~ "thread_members"
    end
  end

  # ---- planting --------------------------------------------------------------

  # The tree's statements with one function planted: in `module` at `path`
  # when the tree has that file, before its last line; otherwise in a new
  # file of its own.
  defp plant(context, path, module, statement, extra \\ "") do
    function = """
      def planted(id, user_id) do
        #{statement}
      end
    #{extra}
    """

    source =
      case Map.fetch(context.files, path) do
        {:ok, real} ->
          real = Prima.Test.SourceTree.read(real)
          [last | before] = real |> String.trim_trailing() |> String.split("\n") |> Enum.reverse()
          assert last == "end"
          Enum.join(Enum.reverse(before), "\n") <> "\n" <> function <> "end\n"

        :error ->
          """
          defmodule #{module} do
            import Ecto.Query
            alias Arca.Schemas.{Message, SharedThreadMember, Thread}

          #{function}end
          """
      end

    replace(context, path, source)
  end

  defp replace(context, path, source) do
    quoted = Code.string_to_quoted!(source, columns: true)
    Map.put(context.statements, path, file_statements(path, quoted, context.tables))
  end

  # ---- the verdict -----------------------------------------------------------

  defp problems(statements, roster \\ @roster) do
    read = statements |> Map.values() |> List.flatten() |> Enum.filter(&read?/1)
    by_fun = Enum.group_by(read, & &1.fun)

    unrostered =
      for {fun, found} <- by_fun,
          not Map.has_key?(roster, fun),
          statement <- found,
          not statement.seat?,
          do: "#{describe(statement)} holds no seat and no row names it"

    rostered =
      for {fun, row} <- roster,
          problem <- row_problems(fun, row, Map.get(by_fun, fun, [])),
          do: problem

    Enum.sort(unrostered ++ rostered)
  end

  defp read?(%{tables: tables, athanor?: athanor?}) do
    "thread_members" in tables or
      (not athanor? and Enum.any?(tables, &(&1 in ["threads", "messages", "frame_state"])))
  end

  defp row_problems(fun, {class, reason, entries}, found) do
    cond do
      not Map.has_key?(@classes, class) ->
        ["#{fun}: its row's class #{inspect(class)} is not one of @classes"]

      not is_binary(reason) or String.trim(reason) == "" ->
        ["#{fun}: its row carries no reason"]

      entries == [] ->
        ["#{fun}: its row names no statement"]

      found == [] ->
        ["#{fun}: its row names a function that is gone or issues no statement this seam reads"]

      pairs?(entries, found, MapSet.new()) ->
        []

      true ->
        [
          "#{fun}: its statements and its row's do not pair one to one:\n" <>
            Enum.map_join(found, "\n", &"      #{describe(&1)}") <>
            "\n    the row: #{inspect(entries)}"
        ]
    end
  end

  # Each entry paired with a statement of its own that names its table
  # first and every field it lists, and every unseated statement paired.
  defp pairs?([], found, used) do
    found
    |> Enum.with_index()
    |> Enum.all?(fn {statement, i} -> statement.seat? or i in used end)
  end

  defp pairs?([{table, fields} | entries], found, used) do
    found
    |> Enum.with_index()
    |> Enum.any?(fn {statement, i} ->
      i not in used and statement.table == Atom.to_string(table) and
        Enum.all?(fields, &(Atom.to_string(&1) in statement.fields)) and
        pairs?(entries, found, MapSet.put(used, i))
    end)
  end

  defp describe(statement) do
    fields = statement.fields |> Enum.sort() |> Enum.join(", ")

    "#{statement.path}:#{statement.line}: #{statement.fun} reads #{statement.table} by [#{fields}]"
  end

  # ---- the tables ------------------------------------------------------------

  # Every schema module with its table, from `schema "name"` in its body.
  defp tables(paths) do
    for path <- paths,
        {module, body} <- modules(Prima.Test.SourceTree.quoted(path)),
        {:schema, _, [table | _]} when is_binary(table) <- block(body),
        into: %{},
        do: {module, table}
  end

  # ---- modules, aliases and functions ----------------------------------------

  defp modules(ast), do: modules(ast, nil)

  defp modules({:defmodule, _, [name, [do: body]]}, outer) do
    full = Enum.join(List.wrap(outer) ++ segments(name, outer), ".")
    [{full, body} | Enum.flat_map(block(body), &modules(&1, full))]
  end

  defp modules({:__block__, _, exprs}, outer), do: Enum.flat_map(exprs, &modules(&1, outer))
  defp modules(_other, _outer), do: []

  defp block({:__block__, _, exprs}), do: exprs
  defp block(nil), do: []
  defp block(expr), do: [expr]

  defp segments({:__aliases__, _, parts}, module) do
    Enum.map(parts, fn
      {:__MODULE__, _, _} -> module
      part when is_atom(part) -> Atom.to_string(part)
      _ -> "?"
    end)
  end

  defp segments({:__MODULE__, _, _}, module), do: [module]
  defp segments(_other, _module), do: ["?"]

  # The aliases a module's body declares, by the name each binds.
  defp aliases(body, module) do
    for {:alias, _, [target | opts]} <- block(body),
        {name, full} <- alias_bindings(target, opts, module),
        into: %{},
        do: {name, full}
  end

  defp alias_bindings({{:., _, [base, :{}]}, _, members}, _opts, module) do
    for {:__aliases__, _, _} = member <- members do
      full = segments(base, module) ++ segments(member, module)
      {List.last(full), Enum.join(full, ".")}
    end
  end

  defp alias_bindings(target, opts, module) do
    full = segments(target, module)

    name =
      with [options | _] when is_list(options) <- opts,
           {:__aliases__, _, [as]} <- Keyword.get(options, :as) do
        Atom.to_string(as)
      else
        _ -> List.last(full)
      end

    [{name, Enum.join(full, ".")}]
  end

  defp resolve({:__aliases__, _, [first | rest]} = name, mod) when is_atom(first) do
    case Map.fetch(mod.aliases, Atom.to_string(first)) do
      {:ok, full} -> Enum.join([full | Enum.map(rest, &Atom.to_string/1)], ".")
      :error -> Enum.join(segments(name, mod.name), ".")
    end
  end

  defp resolve(name, mod), do: Enum.join(segments(name, mod.name), ".")

  # Each function's clauses by name and arity: its parameters and body.
  defp functions(body) do
    for {kind, _, [head, kw]} when kind in [:def, :defp] and is_list(kw) <- block(body),
        {name, args} = call_head(head),
        is_atom(name),
        reduce: %{} do
      acc ->
        clause = {args, Keyword.get(kw, :do)}
        Map.update(acc, {name, length(args)}, [clause], &(&1 ++ [clause]))
    end
  end

  defp call_head({:when, _, [head | _]}), do: call_head(head)
  defp call_head({name, _, args}) when is_list(args), do: {name, args}
  defp call_head({name, _, ctx}) when is_atom(ctx), do: {name, []}
  defp call_head(_other), do: {nil, []}

  defp literal?(value) when is_binary(value) or is_atom(value) or is_number(value), do: true
  defp literal?(list) when is_list(list), do: Enum.all?(list, &literal?/1)
  defp literal?({a, b}), do: literal?(a) and literal?(b)
  defp literal?(_other), do: false

  # ---- statements of a file --------------------------------------------------

  defp file_statements(path, quoted, tables) do
    for {name, body} <- modules(quoted),
        statement <- module_statements(path, name, body, tables),
        do: statement
  end

  # Each clause walked with its parameters unbound; a statement whose
  # table it cannot name is walked again at each call of its function in
  # the module, with the parameters bound to that call's arguments.
  defp module_statements(path, name, body, tables) do
    funs = functions(body)

    mod = %{
      name: name,
      aliases: aliases(body, name),
      helpers: Map.reject(funs, fn {_key, clauses} -> Enum.any?(clauses, &repo?/1) end),
      tables: tables,
      attributes:
        for(
          {:@, _, [{attr, _, [value]}]} <- block(body),
          literal?(value),
          into: %{},
          do: {attr, value}
        )
    }

    walked =
      for {key, clauses} <- funs,
          {clause, index} <- Enum.with_index(clauses),
          do: {key, index, clause, walk_clause(clause, %{})}

    sites = for {_key, _index, _clause, {_found, sites}} <- walked, site <- sites, do: site

    for {{fname, arity} = key, index, {params, _} = clause, {found, _}} <- walked,
        statement <- clause_statements(key, clause, params, found, sites, mod),
        do: Map.merge(statement, %{fun: "#{name}.#{fname}/#{arity}", path: path, clause: index})
  end

  defp clause_statements(key, clause, params, found, sites, mod) do
    base = analysed(found, mod)
    unresolved = for %{table: nil, id: id} <- base, do: id

    by_site =
      if unresolved == [] do
        []
      else
        for {^key, args, env} <- sites,
            {again, _sites} = walk_clause(clause, bind(params, args, env)),
            statement <- analysed(again, mod),
            Enum.any?(unresolved, &List.starts_with?(statement.id, &1)),
            do: statement
      end

    Enum.reject(base ++ by_site, &is_nil(&1.table))
  end

  defp analysed(found, mod) do
    found
    |> Enum.with_index()
    |> Enum.flat_map(fn {call, index} -> analyse(call, mod, [index]) end)
  end

  defp bind(params, args, env) do
    for {param, arg} <- Enum.zip(params, args),
        name <- names(param),
        into: %{},
        do: {name, {arg, env}}
  end

  defp names({:=, _, [left, right]}), do: names(left) ++ names(right)
  defp names({:\\, _, [param, _default]}), do: names(param)
  defp names({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: [name]
  defp names(_pattern), do: []

  defp repo?({_params, body}) do
    {_, found} =
      Macro.prewalk(body, false, fn node, acc -> {node, acc or repo_call?(node)} end)

    found
  end

  defp repo_call?({{:., _, [{:__aliases__, _, repo}, verb]}, _, args})
       when repo in [[:Arca, :Repo], [:Repo]] and is_list(args),
       do: verb in @verbs

  defp repo_call?(_node), do: false

  defp repo_capture?({:&, _, [{:/, _, [{{:., _, [{:__aliases__, _, repo}, verb]}, _, []}, 1]}]})
       when repo in [[:Arca, :Repo], [:Repo]],
       do: verb in @verbs

  defp repo_capture?(_node), do: false

  defp capture_verb({:&, _, [{:/, _, [{{:., _, [_repo, verb]}, _, []}, 1]}]}), do: verb

  # ---- the walk --------------------------------------------------------------

  # The clause's Repo calls, each with its verb, its arguments, the
  # variables bound before it and its line; and its calls of the module's
  # functions, each with its arguments and those variables.
  defp walk_clause({_params, body}, env) do
    {_env, acc} = walk(body, env, %{found: [], sites: []})
    {Enum.reverse(acc.found), Enum.reverse(acc.sites)}
  end

  defp walk({:__block__, _, exprs}, env, acc) do
    Enum.reduce(exprs, {env, acc}, fn expr, {env, acc} -> walk(expr, env, acc) end)
  end

  defp walk({:=, _, [left, right]}, env, acc) do
    {_, acc} = walk(right, env, acc)
    {Enum.into(names(left), env, &{&1, {right, env}}), acc}
  end

  defp walk({:|>, _, [left, {{:., _, _}, meta, args} = call]} = node, env, acc) do
    if repo_call?(call) do
      {_, acc} = walk(left, env, acc)
      {env, found(acc, {verb_of(call), [left | args], env, meta[:line]})}
    else
      walk_children(node, env, acc)
    end
  end

  defp walk({:|>, _, [left, {name, _, args}]}, env, acc) when is_atom(name) and is_list(args) do
    acc = site(acc, {name, length(args) + 1}, [left | args], env)
    walk_list([left | args], env, acc)
  end

  defp walk({{:., _, _}, meta, args} = call, env, acc) when is_list(args) do
    acc = if repo_call?(call), do: found(acc, {verb_of(call), args, env, meta[:line]}), else: acc

    acc =
      case Enum.find(args, &repo_capture?/1) do
        nil -> acc
        capture -> found(acc, {{:each, capture_verb(capture)}, [hd(args)], env, meta[:line]})
      end

    walk_children(call, env, acc)
  end

  defp walk({name, _, args} = call, env, acc) when is_atom(name) and is_list(args) do
    walk_children(call, env, site(acc, {name, length(args)}, args, env))
  end

  defp walk(node, env, acc), do: walk_children(node, env, acc)

  defp walk_children({_, _, args}, env, acc) when is_list(args), do: walk_list(args, env, acc)
  defp walk_children({a, b}, env, acc), do: walk_list([a, b], env, acc)
  defp walk_children(list, env, acc) when is_list(list), do: walk_list(list, env, acc)
  defp walk_children(_leaf, env, acc), do: {env, acc}

  # A node's children in order, a binding in one seen by the next (a
  # `with`'s clauses), none of them leaving the node.
  defp walk_list(list, env, acc) do
    {_, acc} = Enum.reduce(list, {env, acc}, fn expr, {env, acc} -> walk(expr, env, acc) end)
    {env, acc}
  end

  defp verb_of({{:., _, [_repo, verb]}, _, _}), do: verb

  defp found(acc, call), do: %{acc | found: [call | acc.found]}
  defp site(acc, key, args, env), do: %{acc | sites: [{key, args, env} | acc.sites]}

  # ---- one statement ---------------------------------------------------------

  defp analyse({{:each, verb}, [enumerable], env, line}, mod, id) do
    case expand(enumerable, env, mod, 0) do
      queries when is_list(queries) ->
        queries
        |> Enum.with_index()
        |> Enum.flat_map(fn {query, i} -> statements(verb, [query], line, mod, id ++ [i]) end)

      query ->
        statements(verb, [query], line, mod, id)
    end
  end

  defp analyse({verb, args, env, line}, mod, id),
    do: statements(verb, Enum.map(args, &expand(&1, env, mod, 0)), line, mod, id)

  # The call's statement, then its subqueries' and fragments', each with
  # the table it reads first, every table it reads, the fields its
  # conditions name, whether it holds a seat and whether it holds the
  # athanor's condition.
  defp statements(verb, [sql | _], line, _mod, id) when verb in @sql_verbs do
    if is_binary(sql), do: sql_statement(sql, line, id), else: [unresolved(id, line)]
  end

  defp statements(verb, args, line, mod, id) do
    {source, extra, rest} =
      case {verb, args} do
        {v, [s, _id | r]} when v in [:get, :get!] ->
          {s, ["id"], r}

        {v, [s, kw | r]} when v in [:get_by, :get_by!, :all_by] ->
          {{:from, [], [s, [where: kw]]}, [], r}

        {:explain, [_operation, s | r]} ->
          {s, [], r}

        {_verb, [s | r]} ->
          {s, [], r}

        {_verb, []} ->
          {nil, [], []}
      end

    {source, source_children} = children(source, mod, id, 0)
    {rest, rest_children} = children(rest, mod, id, length(source_children))

    bindings = bindings(source, mod)

    tables =
      if bindings == [], do: schema_tables(source, mod), else: Enum.map(bindings, &elem(&1, 1))

    table = List.first(tables)
    conditions = conditions(source)

    statement = %{
      id: id,
      line: line,
      table: table,
      tables: Enum.uniq(tables),
      fields: MapSet.new(Enum.flat_map(conditions, &fields/1) ++ extra),
      seat?: seat?(conditions, Map.new(bindings), table),
      athanor?:
        athanor?(conditions) or scoped?([source | rest]) or
          (verb in @insert_verbs and stamped?([source | rest]))
    }

    [statement | source_children ++ rest_children]
  end

  defp unresolved(id, line),
    do: %{
      id: id,
      line: line,
      table: nil,
      tables: [],
      fields: MapSet.new(),
      seat?: false,
      athanor?: false
    }

  # The subqueries and table-reading fragments of `ast`, each read as
  # statements of its own and replaced by a mark that keeps whether it
  # holds a seat.
  defp children(ast, mod, id, first) do
    {ast, {found, _}} =
      Macro.prewalk(ast, {[], first}, fn
        {:subquery, meta, [query | _]}, {found, n} ->
          [own | _] = statements = statements(:all, [query], meta[:line], mod, id ++ [n])
          {{:__seat_seam_child__, [], [own.seat?]}, {found ++ statements, n + 1}}

        {:fragment, meta, [sql | args]} = node, {found, n} when is_binary(sql) ->
          case sql_statement(sql, meta[:line], id ++ [n]) do
            [] -> {node, {found, n}}
            statements -> {{:fragment, meta, ["" | args]}, {found ++ statements, n + 1}}
          end

        node, acc ->
          {node, acc}
      end)

    {ast, found}
  end

  @sql_table ~r/\b(?:FROM|JOIN|INTO|UPDATE)\s+([a-z_][a-z0-9_]*)/i
  @sql_where ~r/\bWHERE\b(.*?)(?:\bORDER\s+BY\b|\bGROUP\s+BY\b|\bLIMIT\b|\)|$)/is
  @sql_field ~r/(?:\b[a-z_][a-z0-9_]*\.)?\b([a-z_][a-z0-9_]*)\s*(?:=|<>|!=|<=|>=|<|>|\bIN\b|\bIS\b|\bLIKE\b)/i

  defp sql_statement(sql, line, id) do
    case Regex.scan(@sql_table, sql) do
      [] ->
        []

      found ->
        tables = Enum.map(found, fn [_, table] -> String.downcase(table) end)

        fields =
          for [_, where] <- Regex.scan(@sql_where, sql),
              [_, field] <- Regex.scan(@sql_field, where),
              String.upcase(field) not in ~w(AND OR NOT),
              into: MapSet.new(),
              do: String.downcase(field)

        [
          %{
            id: id,
            line: line,
            table: hd(tables),
            tables: Enum.uniq(tables),
            fields: fields,
            seat?: false,
            athanor?: sql =~ ~r/athanor_id\s*=\s*\?/i
          }
        ]
    end
  end

  # ---- expansion -------------------------------------------------------------

  # Variables, literal module attributes, a bound function's body and the
  # module's query helpers, replaced by what they stand for. A pinned
  # value stays a value unless it is a whole condition (a `dynamic`); a
  # binding, a binding's field and a binding list stay as written.
  defp expand(ast, _env, _mod, depth) when depth > 12, do: ast

  defp expand({name, _, ctx} = var, env, mod, depth) when is_atom(name) and is_atom(ctx) do
    case Map.fetch(env, name) do
      {:ok, {expr, defined}} -> expand(expr, defined, mod, depth + 1)
      :error -> var
    end
  end

  defp expand({key, {:^, _, [value]}}, env, mod, depth) when key in [:where, :on, :having],
    do: {key, expand(value, env, mod, depth)}

  defp expand({:^, _, _} = pinned, _env, _mod, _depth), do: pinned

  defp expand({:@, _, [{attr, _, ctx}]} = node, _env, mod, _depth) when is_atom(ctx),
    do: Map.get(mod.attributes, attr, node)

  defp expand({{:., _, [{binding, _, ctx}, field]}, _, []} = node, _env, _mod, _depth)
       when is_atom(binding) and is_atom(ctx) and is_atom(field),
       do: node

  defp expand({:in, meta, [{binding, _, ctx} = left, right]}, env, mod, depth)
       when is_atom(binding) and is_atom(ctx),
       do: {:in, meta, [left, expand(right, env, mod, depth)]}

  defp expand({macro, meta, [query, {:^, _, [condition]}]}, env, mod, depth)
       when macro in [:where, :having],
       do: {macro, meta, [expand(query, env, mod, depth), [], expand(condition, env, mod, depth)]}

  defp expand({macro, meta, [query, bindings | rest]}, env, mod, depth)
       when macro in [:where, :having, :select, :select_merge, :order_by, :group_by] and
              is_list(bindings) do
    {macro, meta,
     [expand(query, env, mod, depth), bindings | Enum.map(rest, &expand(&1, env, mod, depth))]}
  end

  defp expand({:dynamic, meta, [bindings, condition]}, env, mod, depth) when is_list(bindings),
    do: {:dynamic, meta, [bindings, expand(condition, env, mod, depth)]}

  defp expand({{:., _, [{name, _, ctx}]}, meta, args} = call, env, mod, depth)
       when is_atom(name) and is_atom(ctx) do
    case Map.fetch(env, name) do
      {:ok, {{:fn, _, [{:->, _, [params, body]} | _]}, defined}} ->
        expand(body, Map.merge(defined, bind(params, args, env)), mod, depth + 1)

      _other ->
        {elem(call, 0), meta, Enum.map(args, &expand(&1, env, mod, depth))}
    end
  end

  defp expand({name, meta, args}, env, mod, depth) when is_atom(name) and is_list(args) do
    case Map.fetch(mod.helpers, {name, length(args)}) do
      {:ok, clauses} ->
        bodies =
          for {params, body} <- clauses, do: expand(body, bind(params, args, env), mod, depth + 1)

        if match?([_], bodies), do: hd(bodies), else: {:__block__, [], bodies}

      :error ->
        {name, meta, Enum.map(args, &expand(&1, env, mod, depth))}
    end
  end

  defp expand({call, meta, args}, env, mod, depth) when is_list(args),
    do: {expand(call, env, mod, depth), meta, Enum.map(args, &expand(&1, env, mod, depth))}

  defp expand({a, b}, env, mod, depth),
    do: {expand(a, env, mod, depth), expand(b, env, mod, depth)}

  defp expand(list, env, mod, depth) when is_list(list),
    do: Enum.map(list, &expand(&1, env, mod, depth))

  defp expand(leaf, _env, _mod, _depth), do: leaf

  # ---- reading a statement ---------------------------------------------------

  # The statement's bindings over a table, in the order they are written:
  # `b in Schema` and `b in "table"`.
  defp bindings(ast, mod) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        {:in, _, [{binding, _, ctx}, source]} = node, acc
        when is_atom(binding) and is_atom(ctx) ->
          case source_table(source, mod) do
            nil -> {node, acc}
            table -> {node, [{binding, table} | acc]}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(found)
  end

  defp source_table(table, _mod) when is_binary(table), do: table

  defp source_table({:__aliases__, _, _} = name, mod),
    do: Map.get(mod.tables, resolve(name, mod))

  defp source_table({:__MODULE__, _, _}, mod), do: Map.get(mod.tables, mod.name)
  defp source_table(_other, _mod), do: nil

  # The tables of every schema the expression names, in order: a struct,
  # a changeset of one, a schema given whole.
  defp schema_tables(ast, mod) do
    {_, found} =
      Macro.prewalk(ast, [], fn node, acc ->
        case source_table(node, mod) do
          table when is_binary(table) and not is_binary(node) -> {node, [table | acc]}
          _other -> {node, acc}
        end
      end)

    Enum.reverse(found)
  end

  # The statement's conditions, each `{:where | :having | :or_where |
  # {:on, inner?}, condition}`: a query's keyword clauses in order, a join's
  # `on:` with whether its join is inner, and the condition of each
  # `where` and `having` call.
  defp conditions(ast) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        list, acc when is_list(list) ->
          {list, keyword_conditions(list) ++ acc}

        {macro, _, [_query, bindings, condition]} = node, acc
        when macro in [:where, :having] and is_list(bindings) ->
          {node, [{macro, condition} | acc]}

        {macro, _, [bindings, condition]} = node, acc
        when macro in [:where, :having] and is_list(bindings) ->
          {node, [{macro, condition} | acc]}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp keyword_conditions(list) do
    {found, _join} =
      Enum.reduce(list, {[], nil}, fn
        {join, _}, {found, _} when join in @joins ->
          {found, join}

        {:on, condition}, {found, join} ->
          {[{{:on, join in @inner_joins}, condition} | found], join}

        {key, condition}, {found, join} when key in [:where, :or_where, :having] ->
          {[{key, condition} | found], join}

        _other, acc ->
          acc
      end)

    found
  end

  defp fields({_key, condition}) when is_list(condition) do
    if Keyword.keyword?(condition),
      do: for({key, _} <- condition, do: Atom.to_string(key)),
      else: field_names(condition)
  end

  defp fields({_key, condition}), do: field_names(condition)

  defp field_names(ast) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        {{:., _, [{binding, _, ctx}, field]}, _, []} = node, acc
        when is_atom(binding) and is_atom(ctx) and is_atom(field) ->
          {node, [Atom.to_string(field) | acc]}

        {:field, _, [_binding, field]} = node, acc when is_atom(field) ->
          {node, [Atom.to_string(field) | acc]}

        node, acc ->
          {node, acc}
      end)

    found
  end

  # The conjuncts the statement's rows all meet: each `where`'s and each
  # inner join's condition, split at `and`; none when an `or_where` makes
  # the statement's condition a disjunction.
  defp conjuncts(conditions) do
    if Enum.any?(conditions, &match?({:or_where, _}, &1)) do
      []
    else
      for {key, condition} <- conditions,
          key in [:where, {:on, true}],
          conjunct <- split_and(condition),
          do: conjunct
    end
  end

  defp split_and({:and, _, [left, right]}), do: split_and(left) ++ split_and(right)
  defp split_and(list) when is_list(list), do: [list]
  defp split_and(other), do: [other]

  # A seat: a binding over thread_members whose `user_id` equals a pinned
  # value and whose `status` equals "active", or a subquery holding one
  # that a conjunct takes its rows from.
  defp seat?(conditions, by_binding, table) do
    conjuncts = conjuncts(conditions)

    marks =
      for {:==, _, [left, right]} <- conjuncts,
          {binding, field, other} <- field_against(left, right) ++ field_against(right, left),
          Map.get(by_binding, binding, table) == "thread_members",
          mark = seat_mark(field, other),
          mark != nil,
          do: {binding, mark}

    by_binding_seat =
      marks
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.any?(fn {_binding, found} -> :user in found and :active in found end)

    by_binding_seat or
      Enum.any?(conjuncts, fn
        {:in, _, [_, {:__seat_seam_child__, _, [true]}]} -> true
        {:exists, _, [{:__seat_seam_child__, _, [true]}]} -> true
        _other -> false
      end)
  end

  defp field_against({{:., _, [{binding, _, ctx}, field]}, _, []}, other)
       when is_atom(binding) and is_atom(ctx) and is_atom(field),
       do: [{binding, field, other}]

  defp field_against(_node, _other), do: []

  defp seat_mark(:user_id, {:^, _, _}), do: :user
  defp seat_mark(:status, "active"), do: :active
  defp seat_mark(_field, _value), do: nil

  # The athanor's condition: the column equal to, or among, anything but
  # nil, as a conjunct of a `where`; a keyword `where` naming it.
  defp athanor?(conditions) do
    if Enum.any?(conditions, &match?({:or_where, _}, &1)) do
      false
    else
      Enum.any?(conditions, fn
        {:where, condition} -> Enum.any?(split_and(condition), &athanor_conjunct?/1)
        _other -> false
      end)
    end
  end

  defp athanor_conjunct?(list) when is_list(list),
    do: Keyword.keyword?(list) and Keyword.get(list, :athanor_id) != nil

  defp athanor_conjunct?({op, _, [left, right]}) when op in [:==, :in] do
    Enum.any?([{left, right}, {right, left}], fn
      {{{:., _, [_binding, :athanor_id]}, _, []}, other} -> other != nil
      _other -> false
    end)
  end

  defp athanor_conjunct?(_other), do: false

  defp scoped?(ast) do
    {_, found} =
      Macro.prewalk(ast, false, fn
        {name, _, args} = node, _acc when name in @scoping and is_list(args) -> {node, true}
        {{:., _, [_module, name]}, _, _} = node, _acc when name in @scoping -> {node, true}
        node, acc -> {node, acc}
      end)

    found
  end

  # An insert's rows give the column a value.
  defp stamped?(ast) do
    {_, found} =
      Macro.prewalk(ast, false, fn
        {:athanor_id, value} = node, _acc when value != nil -> {node, true}
        node, acc -> {node, acc}
      end)

    found
  end
end
