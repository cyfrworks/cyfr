# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SchemaVocabularyTest do
  @moduledoc """
  A status column holds only its owner's vocabulary, and the database
  itself refuses anything else.

  The baseline spells each vocabulary as a literal CHECK, so the migration
  stays the frozen text its fingerprint hashes; the owning module is where
  the code reads the set. This reads each CHECK back from the live
  catalog (`sqlite_master`) and holds it equal to its
  owner's set, so the two cannot drift apart unseen. A constraint the
  catalog does not answer for fails the case: an empty read is never a
  match.

  Each column is then written by direct SQL, past every changeset: every
  value of the vocabulary lands, `"bogus"` is refused by the named
  constraint and not by some other rule of an incomplete row, and a
  nullable column still takes NULL. The schedule's missed-run columns are
  held the same way, NULL and zero limits among the refused rows, and so
  is a pairing invitation's confirmer, whose kind and id are set together
  or not at all, an invitation's end, whose redeemer and time are set
  together and never beside a revocation, and an invitation's issuer
  generation, which is positive. So are a shared thread and a pair, the
  only `threads` rows with no athanor, which hold none of an own thread's
  fields and have a title or a pair and never both, one open pair to two
  people, and a shared thread's row of people, a seat naming its person or
  an invitation naming its identifier, and its read mark, never below 0;
  a shared thread's page, placed whole or not at all, and a seat's two
  toggles, off by default, and its pending nudge's marks, set together or
  not at all. So is a frame's state, one row a scope and key, a row of
  no athanor among them, its writer's kind of its vocabulary and its
  revision never below 0. So is a share's source, a vault entry or a
  tincture and exactly one, with one active share of a tincture per
  audience. So is a call row's door, one of `Prima.Via.doors/0` and never
  `system` or none.
  """

  use ExUnit.Case, async: false

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    n = System.unique_integer([:positive])
    {:ok, n: n, athanor: "ath_vocab_#{n}"}
  end

  # {table, constraint, column, the owner's set}
  defp vocabularies do
    [
      {"executions", "executions_status_known", "status", Prima.ExecutionState.statuses()},
      {"executions", "executions_error_class_known", "error_class",
       Arca.Schemas.Execution.error_classes()},
      {"execution_attempts", "execution_attempts_state_known", "state",
       Prima.ExecutionState.attempt_states()},
      {"execution_attempts", "execution_attempts_outcome_known", "outcome",
       Prima.ExecutionState.outcomes()},
      {"execution_attempts", "execution_attempts_ended_by_known", "ended_by",
       Prima.HostAPI.memory_ends()},
      {"questions", "questions_state_known", "state", Arca.Schemas.Question.states()},
      {"question_answers", "question_answers_effect_known", "effect",
       Arca.Schemas.QuestionAnswer.effects()},
      {"turns", "turns_status_known", "status", Prima.TurnState.statuses()},
      {"schedule_occurrences", "schedule_occurrences_state_known", "state",
       Arca.ScheduleOccurrences.states()},
      {"vault_entries", "vault_entries_status_known", "status",
       Arca.StatusTransitions.statuses(:credentials)},
      {"shares", "shares_status_known", "status", Arca.StatusTransitions.statuses(:shares)},
      {"shares", "shares_audience_known", "audience", Arca.Schemas.Share.audiences()},
      {"consumer_receipts", "consumer_receipts_outcome_known", "outcome",
       Arca.ConsumerReceipts.outcomes()},
      # A declared restore suspends an active client
      # (`Arca.SecurityTransitions.restore/1`), for good.
      {"paired_clients", "paired_clients_standing_known", "standing",
       Arca.Schemas.PairedClient.standings()},
      # What holds a protected device's key, as the device reports it.
      {"paired_clients", "paired_clients_holder_kind_known", "holder_kind",
       Arca.Schemas.PairedClient.holder_kinds()},
      {"thread_members", "thread_members_status_known", "status",
       Arca.Schemas.SharedThreadMember.statuses()},
      # How a person was made here (`Arca.Users.mint/3`), written once.
      {"users", "users_admission_known", "admission", Arca.Schemas.User.admissions()},
      {"programs", "programs_talk_known", "talk", Arca.Schemas.Program.talks()},
      {"programs", "programs_home_known", "home", Arca.Schemas.Program.homes()},
      {"threads", "threads_kind_known", "kind", Arca.Schemas.Thread.kinds()},
      {"threads", "threads_workspace_outcome_known", "workspace_outcome",
       Arca.Schemas.Thread.workspace_outcomes()},
      {"messages", "messages_outcome_known", "outcome", Arca.Schemas.Message.outcomes()},
      {"frame_state", "frame_state_by_kind_known", "by_kind", Arca.Schemas.FrameState.by_kinds()},
      # The door a call row names (`Prima.Via`): CYFR's own `system` is no
      # door, and no call row names it.
      {"call_logs", "call_logs_via_known", "via",
       Enum.map(Prima.Via.doors(), &Prima.Via.to_wire/1)}
    ]
  end

  describe "each status CHECK in the catalog" do
    test "is its owner's set, exactly" do
      for {table, constraint, column, owned} <- vocabularies() do
        {checked_column, values} = check!(table, constraint)

        assert checked_column == column, "#{constraint} constrains #{checked_column}"
        assert values == Enum.uniq(values), "#{constraint} lists a value twice"

        assert Enum.sort(values) == Enum.sort(owned),
               "#{constraint} lists #{inspect(values)}; its owner holds #{inspect(owned)}"
      end
    end

    test "names the sets the schemas validate with" do
      assert Arca.Schemas.Execution.statuses() == Prima.ExecutionState.statuses()
      assert Arca.Execution.statuses() == Prima.ExecutionState.statuses()
    end

    test "a message's status takes answered, and a thread's kind holds its own fields alone" do
      message = %{
        id: "msg_vocab",
        thread_id: "thread_vocab",
        athanor_id: "ath_vocab",
        seq: 1,
        author: "agent",
        sent_by: "aqua",
        kind: "text",
        inserted_at: DateTime.utc_now()
      }

      for status <- ~w(pending answered) do
        changeset =
          Arca.Schemas.Message.changeset(
            %Arca.Schemas.Message{},
            Map.put(message, :status, status)
          )

        assert changeset.valid?
      end

      changeset =
        Arca.Schemas.Message.changeset(
          %Arca.Schemas.Message{},
          Map.put(message, :status, "bogus")
        )

      refute changeset.valid?

      # A child thread names its room; the brain's session is the loop's
      # to keep, never a changeset's.
      thread = %{
        id: "thread_vocab",
        athanor_id: "ath_vocab",
        created_by: "user_vocab",
        kind: "crew",
        parent_id: "thread_room",
        title: "planner",
        brain_session: "session"
      }

      changeset = Arca.Schemas.Thread.changeset(%Arca.Schemas.Thread{}, thread)
      assert changeset.valid?

      assert %{kind: "crew", parent_id: "thread_room", brain_session: nil} =
               Ecto.Changeset.apply_changes(changeset)

      refute Arca.Schemas.Thread.changeset(%Arca.Schemas.Thread{}, %{thread | kind: "bogus"}).valid?

      daily = %{thread | kind: "daily", parent_id: nil} |> Map.put(:day, ~D[2026-11-16])

      workspace =
        %{thread | kind: "workspace", parent_id: nil} |> Map.put(:workspace_state, "open")

      for row <- [daily, Map.put(workspace, :opened_from, "msg_asked")] do
        assert Arca.Schemas.Thread.changeset(%Arca.Schemas.Thread{}, row).valid?
      end

      # Each kind's own fields, on it and on no other kind.
      for row <- [
            Map.delete(daily, :day),
            Map.put(daily, :workspace_state, "open"),
            Map.put(daily, :opened_from, "msg_asked"),
            Map.put(daily, :parent_id, "thread_room"),
            Map.delete(workspace, :workspace_state),
            %{workspace | workspace_state: "bogus"},
            %{workspace | workspace_state: "failed"},
            Map.put(workspace, :workspace_outcome, "failed"),
            Map.put(thread, :day, ~D[2026-11-16]),
            %{thread | parent_id: nil}
          ] do
        refute Arca.Schemas.Thread.changeset(%Arca.Schemas.Thread{}, row).valid?, inspect(row)
      end
    end
  end

  describe "a direct write of a status" do
    test "lands every value of an execution's vocabulary and refuses any other", ctx do
      for status <- ~w(running completed failed cancelled) do
        assert {1, _} = insert!("executions", execution(ctx, status))
      end

      refused!("executions", execution(ctx, "bogus"), "executions_status_known")
    end

    test "lands every attempt state and outcome, a NULL outcome among them, and refuses any other",
         ctx do
      execution_id = execution_row!(ctx)

      for state <- ~w(running completed failed cancelled lapsed) do
        assert {1, _} = insert!("execution_attempts", attempt(ctx, execution_id, state, nil))
      end

      for outcome <- ~w(ok error result_lost cancelled uncertain) do
        assert {1, _} =
                 insert!("execution_attempts", attempt(ctx, execution_id, "completed", outcome))
      end

      refused!(
        "execution_attempts",
        attempt(ctx, execution_id, "bogus", nil),
        "execution_attempts_state_known"
      )

      refused!(
        "execution_attempts",
        attempt(ctx, execution_id, "completed", "bogus"),
        "execution_attempts_outcome_known"
      )
    end

    test "lands every question state and answer effect and refuses any other", ctx do
      execution_id = execution_row!(ctx)

      for state <- ~w(open allowed denied none ended) do
        assert {1, _} = insert!("questions", question(ctx, execution_id, state))
      end

      refused!("questions", question(ctx, execution_id, "bogus"), "questions_state_known")

      for effect <- ~w(allow deny) do
        assert {1, _} = insert!("question_answers", question_answer(ctx, effect))
      end

      refused!(
        "question_answers",
        question_answer(ctx, "bogus"),
        "question_answers_effect_known"
      )
    end

    test "lands every turn status and refuses any other", ctx do
      thread_id = thread_row!(ctx)

      for status <- ~w(accepted running paused completed failed cancelled uncertain) do
        assert {1, _} = insert!("turns", turn(ctx, thread_id, status))
      end

      refused!("turns", turn(ctx, thread_id, "bogus"), "turns_status_known")
    end

    test "lands every occurrence state and refuses any other", ctx do
      schedule_id = schedule_row!(ctx)

      for state <- ~w(claimed started completed failed uncertain) do
        assert {1, _} = insert!("schedule_occurrences", occurrence(ctx, schedule_id, state))
      end

      refused!(
        "schedule_occurrences",
        occurrence(ctx, schedule_id, "bogus"),
        "schedule_occurrences_state_known"
      )
    end

    test "lands every receipt outcome and refuses any other", ctx do
      for outcome <- ~w(applied superseded conflict refused) do
        assert {1, _} = insert!("consumer_receipts", receipt(ctx, outcome))
      end

      refused!("consumer_receipts", receipt(ctx, "bogus"), "consumer_receipts_outcome_known")
    end

    test "lands every credential status and refuses any other", ctx do
      for status <- ~w(active needs_reauth revoked tombstoned) do
        assert {1, _} = insert!("vault_entries", vault_entry(ctx, status))
      end

      for status <- ~w(bogus needs_consent) do
        refused!("vault_entries", vault_entry(ctx, status), "vault_entries_status_known")
      end
    end

    test "lands every program home, scratch by default, and refuses any other", ctx do
      for home <- ~w(scratch kept) do
        assert {1, _} = insert!("programs", program(ctx, %{home: home}))
      end

      row = program(ctx, %{})
      assert {1, _} = insert!("programs", row)
      assert column!("programs", "home", row.id) == "scratch"

      refused!("programs", program(ctx, %{home: "bogus"}), "programs_home_known")
    end

    test "lands every way a program is talked to, and refuses any other", ctx do
      for talk <- ~w(terminal mcp brain browser) do
        assert {1, _} = insert!("programs", program(ctx, %{talk: talk}))
      end

      for talk <- ~w(driven http) do
        refused!("programs", program(ctx, %{talk: talk}), "programs_talk_known")
      end
    end

    test "lands every thread kind with its own fields, and refuses any other", ctx do
      room = thread(ctx, %{})

      for row <- [
            room,
            thread(ctx, %{kind: "workspace", day: nil, workspace_state: "needs_you"}),
            thread(ctx, %{
              kind: "workspace",
              day: nil,
              workspace_state: "needs_you",
              workspace_outcome: "done"
            }),
            thread(ctx, %{kind: "crew", day: nil, parent_id: room.id})
          ] do
        assert {1, _} = insert!("threads", row)
        assert column!("threads", "kind", row.id) == row.kind
      end

      refused!("threads", thread(ctx, %{kind: "bogus"}), "threads_kind_known")

      # `failed` is no state or outcome of a workspace thread any more: the
      # host says `error`.
      for state <- ["bogus", "failed"] do
        refused!(
          "threads",
          thread(ctx, %{kind: "workspace", day: nil, workspace_state: state}),
          "threads_workspace_state_known"
        )
      end

      # Nor is `needs_you` an outcome: a thread waits on its person only
      # through a card, which its state reads.
      for outcome <- ["failed", "needs_you"] do
        refused!(
          "threads",
          thread(ctx, %{
            kind: "workspace",
            day: nil,
            workspace_state: "done",
            workspace_outcome: outcome
          }),
          "threads_workspace_outcome_known"
        )
      end

      for {state, outcome} <- [
            {"stopped", "stopped"},
            {"error", "error"},
            {"needs_you", "done"}
          ] do
        row =
          thread(ctx, %{
            kind: "workspace",
            day: nil,
            workspace_state: state,
            workspace_outcome: outcome
          })

        assert {1, _} = insert!("threads", row)
      end

      refused!(
        "threads",
        thread(ctx, %{
          kind: "workspace",
          day: nil,
          workspace_state: "open",
          workspace_outcome: "open"
        }),
        "threads_workspace_outcome_known"
      )

      for row <- [
            thread(ctx, %{day: nil}),
            thread(ctx, %{workspace_state: "open"}),
            thread(ctx, %{opened_from: "msg_asked"}),
            thread(ctx, %{parent_id: room.id}),
            thread(ctx, %{kind: "workspace", day: nil}),
            thread(ctx, %{kind: "crew"}),
            thread(ctx, %{kind: "crew", day: nil}),
            thread(ctx, %{workspace_outcome: "done"}),
            thread(ctx, %{kind: "crew", day: nil, parent_id: room.id, workspace_outcome: "failed"})
          ] do
        refused!("threads", row, "threads_kind_whole")
      end

      refused!("threads", thread(ctx, %{read_seq: -1}), "threads_read_seq_counted")
    end

    test "holds an athanor to one daily thread per date", ctx do
      first = thread(ctx, %{})
      assert {1, _} = insert!("threads", first)

      refused!("threads", thread(ctx, %{day: first.day}), [
        "threads_athanor_id_day_index",
        "UNIQUE"
      ])
    end

    test "lands every message outcome and NULL, and refuses any other", ctx do
      thread_id = thread_row!(ctx)

      for outcome <- ~w(done failed cancelled uncertain) ++ [nil] do
        assert {1, _} = insert!("messages", message(ctx, thread_id, outcome))
      end

      refused!("messages", message(ctx, thread_id, "bogus"), "messages_outcome_known")
    end
  end

  describe "a share" do
    test "lands every status and audience of its vocabulary and refuses any other", ctx do
      for status <- ~w(active revoked) do
        assert {1, _} = insert!("shares", share(ctx, status, "everyone"))
      end

      refused!("shares", share(ctx, "bogus", "everyone"), "shares_status_known")
      refused!("shares", share(ctx, "needs_reauth", "everyone"), "shares_status_known")
      refused!("shares", share(ctx, "active", "listed"), "shares_audience_known")
    end

    test "names a shared thread exactly when its audience is one", ctx do
      thread = %{thread_id: id("sth")}
      assert {1, _} = insert!("shares", Map.merge(share(ctx, "active", "thread"), thread))

      refused!("shares", share(ctx, "active", "thread"), "shares_thread_named")

      refused!(
        "shares",
        Map.merge(share(ctx, "active", "thread"), %{thread_id: ""}),
        "shares_thread_named"
      )

      refused!(
        "shares",
        Map.merge(share(ctx, "active", "everyone"), thread),
        "shares_thread_named"
      )
    end

    test "has one source: an entry, or a tincture's publisher and name", ctx do
      assert catalog_sql!("table", "shares") =~ ~r/CONSTRAINT "?shares_source_one"? CHECK/

      tincture = %{publisher: "acme", name: "notes#{ctx.n}"}
      assert {1, _} = insert!("shares", share(ctx, "active", "everyone"))
      assert {1, _} = insert!("shares", tincture_share(ctx, tincture, "everyone"))

      # A tincture of its own, so that no index but the check can refuse it.
      both = %{publisher: "acme", name: "both#{ctx.n}"}
      refused!("shares", Map.merge(share(ctx, "active", "everyone"), both), "shares_source_one")

      refused!(
        "shares",
        tincture_share(ctx, tincture, "everyone") |> Map.delete(:publisher) |> Map.delete(:name),
        "shares_source_one"
      )

      refused!(
        "shares",
        tincture_share(ctx, tincture, "everyone") |> Map.delete(:name),
        "shares_source_one"
      )
    end

    test "its changeset takes exactly one source", ctx do
      row = %{id: id("shr"), athanor_id: ctx.athanor, audience: "everyone", created_by: "usr_v"}
      entry = %{vault_entry_id: id("cred")}
      tincture = %{publisher: "acme", name: "notes"}

      assert Arca.Schemas.Share.changeset(Map.merge(row, entry)).valid?
      assert Arca.Schemas.Share.changeset(Map.merge(row, tincture)).valid?

      for source <- [%{}, Map.merge(entry, tincture), %{publisher: "acme"}, %{name: "notes"}] do
        changeset = Arca.Schemas.Share.changeset(Map.merge(row, source))
        refute changeset.valid?, "a share took the source #{inspect(source)}"
        assert Keyword.has_key?(changeset.errors, :source)
      end
    end

    test "holds one active share of a tincture per audience", ctx do
      assert catalog_sql!("index", "shares_active_tincture_index") =~
               ~r/\("?athanor_id"?, "?publisher"?, "?name"?, "?audience"?, COALESCE\(thread_id, ''\)\) WHERE status = 'active'\z/

      tincture = %{publisher: "acme", name: "notes#{ctx.n}"}
      one = %{audience: "thread", thread_id: id("sth")}
      other = %{audience: "thread", thread_id: id("sth")}

      assert {1, _} = insert!("shares", tincture_share(ctx, tincture, "everyone"))

      refused!(
        "shares",
        tincture_share(ctx, tincture, "everyone"),
        "shares_active_tincture_index"
      )

      assert {1, _} = insert!("shares", Map.merge(tincture_share(ctx, tincture, "thread"), one))

      refused!(
        "shares",
        Map.merge(tincture_share(ctx, tincture, "thread"), one),
        "shares_active_tincture_index"
      )

      # Another thread, a revoked share and another tincture are other keys.
      assert {1, _} = insert!("shares", Map.merge(tincture_share(ctx, tincture, "thread"), other))

      assert {1, _} =
               insert!(
                 "shares",
                 Map.put(tincture_share(ctx, tincture, "everyone"), :status, "revoked")
               )

      assert {1, _} =
               insert!(
                 "shares",
                 tincture_share(ctx, %{tincture | name: "other#{ctx.n}"}, "everyone")
               )
    end
  end

  describe "a person's admission" do
    test "lands every admission, and refuses any other and none" do
      for admission <- ~w(setup invitation open remote) do
        assert {1, _} = insert!("users", person(admission))
      end

      refused!("users", person("github"), "users_admission_known")
      refused!("users", person("restore"), "users_admission_known")

      refused!("users", person(nil), [
        "users_admission_known",
        "NOT NULL",
        "not-null",
        "null value"
      ])
    end
  end

  describe "a call row's door" do
    test "lands every door and refuses any other and none", ctx do
      for door <- Prima.Via.doors() do
        assert {1, _} = insert!("call_logs", call_row(ctx, Prima.Via.to_wire(door)))
      end

      for other <- ["system", "tools/call", "POST /hooks/:slug", "bogus"] do
        refused!("call_logs", call_row(ctx, other), "call_logs_via_known")
      end

      refused!("call_logs", call_row(ctx, nil), [
        "call_logs_via_known",
        "NOT NULL",
        "not-null",
        "null value"
      ])
    end

    test "its changeset takes a door alone" do
      row = %{
        id: id("call"),
        user_id: "usr_x",
        athanor_id: "ath_x",
        timestamp: DateTime.utc_now()
      }

      for door <- Prima.Via.doors() do
        assert Arca.Schemas.CallLog.create_changeset(Map.put(row, :via, Prima.Via.to_wire(door))).valid?
      end

      for other <- [nil, "system", "tools/call"] do
        refute Arca.Schemas.CallLog.create_changeset(Map.put(row, :via, other)).valid?
      end
    end
  end

  describe "a door entry's kind" do
    test "an allow names an identifier or *, a deny a person or an identifier" do
      for {kind, effect} <- [
            {"identifier", "allow"},
            {"wildcard", "allow"},
            {"person", "deny"},
            {"identifier", "deny"}
          ] do
        assert {1, _} = insert!("server_allowlist", door(kind, effect))
      end

      for {kind, effect} <- [
            {"person", "allow"},
            {"wildcard", "deny"},
            {"email", "allow"},
            {"user_id", "deny"}
          ] do
        refused!("server_allowlist", door(kind, effect), "server_allowlist_kind_known")
      end
    end
  end

  describe "an invitation's end" do
    test "lands open, redeemed with its redeemer, or revoked, and refuses a half redemption or both ends",
         ctx do
      at = now()

      for ending <- [%{}, %{redeemed_by: id("usr"), redeemed_at: at}, %{revoked_at: at}] do
        assert {1, _} = insert!("invitations", invitation(ctx, ending))
      end

      for half <- [%{redeemed_by: id("usr")}, %{redeemed_at: at}] do
        refused!("invitations", invitation(ctx, half), "invitations_redeemed_whole")
      end

      refused!(
        "invitations",
        invitation(ctx, %{redeemed_by: id("usr"), redeemed_at: at, revoked_at: at}),
        "invitations_one_end"
      )
    end

    test "records a positive issuer generation, and refuses zero", ctx do
      refused!(
        "invitations",
        invitation(ctx, %{issuer_generation: 0}),
        "invitations_issuer_generation_positive"
      )
    end
  end

  describe "a shared thread" do
    test "is a titled thread of people or an untitled pair, and refuses either half of the other" do
      assert {1, _} = insert!("threads", shared_thread("shared", "Plans", nil))
      assert {1, _} = insert!("threads", shared_thread("pair", nil, id("usr")))

      for {kind, title, pair_of} <- [
            {"shared", nil, nil},
            {"shared", "Plans", id("usr")},
            {"pair", nil, nil},
            {"pair", "Plans", id("usr")}
          ] do
        refused!("threads", shared_thread(kind, title, pair_of), "threads_kind_whole")
      end
    end

    test "is exactly the thread with no athanor, and holds none of an own thread's fields",
         ctx do
      for row <- [shared_thread("shared", "Plans", nil), shared_thread("pair", nil, id("usr"))] do
        assert {1, _} = insert!("threads", row)
        assert column!("threads", "athanor_id", row.id) == nil
      end

      shared = shared_thread("shared", "Plans", nil)

      for row <- [
            Map.put(shared, :athanor_id, ctx.athanor),
            thread(ctx, %{athanor_id: nil}),
            thread(ctx, %{athanor_id: nil, kind: "workspace", day: nil, workspace_state: "open"}),
            Map.put(shared, :canvas, "t:local.board"),
            Map.put(shared, :active_turn_id, id("turn")),
            Map.put(shared, :brain_session, "session"),
            Map.put(shared, :read_seq, 1)
          ] do
        refused!("threads", row, "threads_kind_whole")
      end
    end

    test "holds one open pair of two people, and a closed one frees them" do
      pair_of = Enum.join(Enum.sort([id("usr"), id("usr")]), ":")

      closed = Map.put(shared_thread("pair", nil, pair_of), :archived_at, now())
      assert {1, _} = insert!("threads", closed)
      assert {1, _} = insert!("threads", shared_thread("pair", nil, pair_of))

      refused!("threads", shared_thread("pair", nil, pair_of), [
        "threads_pair_of_index",
        "UNIQUE constraint failed: threads.pair_of"
      ])
    end

    test "seats a person or invites an identifier, and refuses a row that is both or neither" do
      thread = shared_thread("shared", "Plans", nil)
      assert {1, _} = insert!("threads", thread)

      assert {1, _} = insert!("thread_members", seat(thread.id, "active", id("usr"), nil))
      assert {1, _} = insert!("thread_members", seat(thread.id, "invited", nil, id("per")))

      refused!(
        "thread_members",
        seat(thread.id, "bogus", id("usr"), nil),
        "thread_members_status_known"
      )

      for {status, user, identifier} <- [
            {"active", nil, id("per")},
            {"active", id("usr"), id("per")},
            {"active", nil, nil},
            {"invited", id("usr"), nil},
            {"invited", id("usr"), id("per")},
            {"invited", nil, nil}
          ] do
        refused!(
          "thread_members",
          seat(thread.id, status, user, identifier),
          "thread_members_seat_whole"
        )
      end
    end

    test "starts a seat's read mark at 0 and refuses one below it" do
      thread = shared_thread("shared", "Plans", nil)
      assert {1, _} = insert!("threads", thread)

      row = seat(thread.id, "active", id("usr"), nil)

      assert {1, [%{read_seq: 0}]} =
               Arca.Repo.insert_all("thread_members", [row], returning: [:read_seq])

      refused!(
        "thread_members",
        Map.put(seat(thread.id, "active", id("usr"), nil), :read_seq, -1),
        "thread_members_read_seq_counted"
      )
    end
  end

  describe "a shared thread's page and a seat's toggles" do
    test "a page is placed whole, its reference, digest and placer, or not at all" do
      page = %{page_ref: "t:local.board@1.1.0", page_digest: "sha256:abc", page_by: id("usr")}

      assert {1, _} = insert!("threads", shared_thread("shared", "Plans", nil))
      assert {1, _} = insert!("threads", Map.merge(shared_thread("shared", "Plans", nil), page))

      for missing <- Map.keys(page) do
        refused!(
          "threads",
          Map.merge(shared_thread("shared", "Plans", nil), Map.delete(page, missing)),
          "threads_page_whole"
        )
      end
    end

    test "a seat's switch starts off and its archive unset, and its marks are set together or not at all" do
      thread = shared_thread("shared", "Plans", nil)
      assert {1, _} = insert!("threads", thread)

      assert {1, [%{tell_aqua: on, archived_at: nil, told_seq: nil, told_revision: nil}]} =
               Arca.Repo.insert_all(
                 "thread_members",
                 [seat(thread.id, "active", id("usr"), nil)],
                 returning: [:tell_aqua, :archived_at, :told_seq, :told_revision]
               )

      # SQLite answers a boolean column read with no schema as 0 or 1.
      assert on in [false, 0]

      marked =
        Map.merge(seat(thread.id, "active", id("usr"), nil), %{told_seq: 4, told_revision: 2})

      assert {1, _} = insert!("thread_members", marked)

      for half <- [%{told_seq: 4}, %{told_revision: 2}] do
        refused!(
          "thread_members",
          Map.merge(seat(thread.id, "active", id("usr"), nil), half),
          "thread_members_told_whole"
        )
      end
    end
  end

  describe "a frame's state" do
    test "is one row a scope and key, a shared thread's of no athanor, and never below revision 0",
         ctx do
      own = state("daily:" <> ctx.athanor, ctx.athanor)
      shared = state(id("sth"), nil)

      assert {1, _} = insert!("frame_state", own)
      assert {1, _} = insert!("frame_state", shared)
      assert state_athanor!(shared.scope) == nil

      # The head of a scope: key "", no value, no writer.
      assert {1, _} =
               insert!("frame_state", %{
                 state(shared.scope, nil)
                 | key: "",
                   value: nil,
                   by: nil,
                   by_kind: nil
               })

      refused!("frame_state", own, ["frame_state_scope_key_index", "UNIQUE constraint failed"])

      refused!(
        "frame_state",
        %{own | key: id("k"), by_kind: "bogus"},
        "frame_state_by_kind_known"
      )

      refused!("frame_state", %{own | key: id("k"), revision: -1}, "frame_state_revision_counted")
    end
  end

  describe "a schedule's missed-run columns" do
    test "default to skip with no limit and no episode", ctx do
      {1, [row]} =
        Arca.Repo.insert_all("cron_schedules", [schedule(ctx, %{})],
          returning: [:missed_runs, :catch_up_limit, :catch_up_until, :catch_up_left]
        )

      assert row == %{
               missed_runs: "skip",
               catch_up_limit: nil,
               catch_up_until: nil,
               catch_up_left: 0
             }
    end

    test "hold a catch-up limit of 1 to 24 under catch_up and none under skip", ctx do
      for limit <- [1, 24] do
        assert {1, _} =
                 insert!(
                   "cron_schedules",
                   schedule(ctx, %{missed_runs: "catch_up", catch_up_limit: limit})
                 )
      end

      assert {1, _} = insert!("cron_schedules", schedule(ctx, %{missed_runs: "skip"}))

      assert check!("cron_schedules", "cron_schedules_missed_runs_known") ==
               {"missed_runs", ["skip", "catch_up"]}

      # An unknown policy breaks the limit's rule as well; either adapter
      # may name either.
      refused!("cron_schedules", schedule(ctx, %{missed_runs: "bogus"}), [
        "cron_schedules_missed_runs_known",
        "cron_schedules_catch_up_limit_declared"
      ])

      for limit <- [nil, 0, -1, 25] do
        refused!(
          "cron_schedules",
          schedule(ctx, %{missed_runs: "catch_up", catch_up_limit: limit}),
          "cron_schedules_catch_up_limit_declared"
        )
      end

      for limit <- [0, 1] do
        refused!(
          "cron_schedules",
          schedule(ctx, %{missed_runs: "skip", catch_up_limit: limit}),
          "cron_schedules_catch_up_limit_declared"
        )
      end
    end

    test "hold an episode's work only under catch_up, within the limit's range and with its cursor",
         ctx do
      until = NaiveDateTime.utc_now()
      catch_up = %{missed_runs: "catch_up", catch_up_limit: 3}

      for episode <- [
            %{catch_up_left: 3, catch_up_until: until},
            %{catch_up_left: 0, catch_up_until: until},
            %{catch_up_left: 0, catch_up_until: nil}
          ] do
        assert {1, _} = insert!("cron_schedules", schedule(ctx, Map.merge(catch_up, episode)))
      end

      assert {1, _} =
               insert!(
                 "cron_schedules",
                 schedule(ctx, %{missed_runs: "skip", catch_up_until: until})
               )

      for row <- [
            Map.merge(catch_up, %{catch_up_left: 2, catch_up_until: nil}),
            Map.merge(catch_up, %{catch_up_left: -1, catch_up_until: until}),
            Map.merge(catch_up, %{catch_up_left: 25, catch_up_until: until}),
            %{missed_runs: "skip", catch_up_left: 1, catch_up_until: until}
          ] do
        refused!("cron_schedules", schedule(ctx, row), "cron_schedules_catch_up_episode")
      end
    end
  end

  # The column and the quoted values of one CHECK, as the live catalog
  # spells it: the CREATE TABLE text keeps each check inline.
  defp check!(table, constraint) do
    %{rows: rows} =
      Arca.Repo.query!(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?1",
        [table]
      )

    assert [[sql]] = rows, "the catalog holds no table #{table}"

    assert [_, definition] =
             Regex.run(~r/CONSTRAINT "?#{constraint}"? CHECK \((\w+ IN \([^)]*\))\)/, sql),
           "#{table} carries no CHECK #{constraint}"

    assert [_, column] =
             Regex.run(~r/^(?:CHECK )?\(*(\w+)\)?(?:::text)? (?:IN|= ANY)/, definition),
           "#{constraint} reads #{definition}"

    {column, Regex.scan(~r/'([^']*)'/, definition, capture: :all_but_first) |> List.flatten()}
  end

  # The text the live catalog keeps for one table or index.
  defp catalog_sql!(type, name) do
    %{rows: rows} =
      Arca.Repo.query!("SELECT sql FROM sqlite_master WHERE type = ?1 AND name = ?2", [type, name])

    assert [[sql]] = rows, "the catalog holds no #{type} #{name}"
    sql
  end

  # A direct insert inside a savepoint, rolled back alone when the row is
  # refused.
  defp insert!(table, row) do
    {:ok, result} = Arca.Repo.transaction(fn -> Arca.Repo.insert_all(table, [row]) end)
    result
  end

  defp refused!(table, row, constraints) do
    message =
      try do
        insert!(table, row)
        nil
      rescue
        error -> Exception.message(error)
      end

    assert message, "#{table} took #{inspect(row)}"

    assert Enum.any?(List.wrap(constraints), &(message =~ &1)),
           "#{table} refused #{inspect(row)} for another reason: #{message}"
  end

  defp id(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"

  defp call_row(%{athanor: athanor}, via) do
    %{id: id("call"), user_id: "usr_x", athanor_id: athanor, timestamp: now(), via: via}
  end

  defp person(admission) do
    user = id("usr")

    %{
      id: user,
      admission: admission,
      first_seen_at: now(),
      last_seen_at: now(),
      created_at: now(),
      updated_at: now()
    }
  end

  # The value is unique per row, so only the kind and the effect decide.
  defp door(kind, effect) do
    %{
      id: id("door"),
      kind: kind,
      value: id("v"),
      effect: effect,
      status: "allowed",
      created_at: now(),
      updated_at: now()
    }
  end

  defp now, do: NaiveDateTime.utc_now()

  defp execution(%{athanor: athanor}, status) do
    id = id("exec")

    %{
      id: id,
      root_execution_id: id,
      reference: "r:local.vocab",
      user_id: "user_vocab",
      started_at: now(),
      status: status,
      athanor_id: athanor
    }
  end

  defp execution_row!(ctx) do
    row = execution(ctx, "running")
    {1, _} = insert!("executions", row)
    row.id
  end

  defp attempt(%{athanor: athanor}, execution_id, state, outcome) do
    %{
      attempt: id("att"),
      athanor_id: athanor,
      athanor_generation: 1,
      execution_id: execution_id,
      fence: System.unique_integer([:positive]),
      boot_id: "boot_vocab",
      lease_until: now(),
      state: state,
      outcome: outcome,
      started_at: now()
    }
  end

  defp question(%{athanor: athanor}, execution_id, state) do
    %{
      ref: id("q"),
      athanor_id: athanor,
      user_id: "user_vocab",
      execution_id: execution_id,
      attempt_id: "att_vocab",
      root_execution_id: execution_id,
      ask_no: System.unique_integer([:positive]),
      request_digest: "d",
      reagent_ref: "r:local.vocab:1.0.0",
      release_digest: "r",
      line: "http api.example.com",
      title: "delete a table",
      summary: "s",
      operation: "o",
      masked: false,
      caller: "person",
      opened_at: now(),
      deadline: now(),
      state: state
    }
  end

  defp question_answer(%{athanor: athanor}, effect) do
    %{
      id: id("qan"),
      athanor_id: athanor,
      user_id: "user_vocab",
      publisher: "local",
      kind: "r",
      name: "vocab",
      line: id("line"),
      declaration_digest: "d",
      caller: "any",
      effect: effect,
      answered_at: now()
    }
  end

  # A daily thread of a date of its own unless `attrs` says otherwise.
  defp thread(%{athanor: athanor}, attrs) do
    Map.merge(
      %{
        id: id("thread"),
        athanor_id: athanor,
        kind: "daily",
        day: Arca.Test.Days.next(),
        title: "a day",
        created_by: "user_vocab",
        inserted_at: now(),
        updated_at: now()
      },
      attrs
    )
  end

  defp thread_row!(ctx) do
    row = thread(ctx, %{})
    {1, _} = insert!("threads", row)
    row.id
  end

  defp message(%{athanor: athanor}, thread_id, outcome) do
    %{
      id: id("msg"),
      thread_id: thread_id,
      athanor_id: athanor,
      seq: System.unique_integer([:positive]),
      author: "agent",
      outcome: outcome,
      inserted_at: now()
    }
  end

  defp program(%{athanor: athanor}, attrs) do
    Map.merge(
      %{
        id: id("mcp"),
        name: id("program"),
        talk: "mcp",
        epoch: 1,
        created_by: "user_vocab",
        athanor_id: athanor,
        inserted_at: now(),
        updated_at: now()
      },
      attrs
    )
  end

  # One column of one row, read past every schema.
  defp column!(table, column, id) do
    %{rows: [[value]]} = Arca.Repo.query!("SELECT #{column} FROM #{table} WHERE id = ?1", [id])

    value
  end

  defp turn(%{athanor: athanor}, thread_id, status) do
    %{
      id: id("turn"),
      athanor_id: athanor,
      thread_id: thread_id,
      status: status,
      accepted_at: now(),
      origin: "interactive",
      fence: 1
    }
  end

  defp schedule(%{athanor: athanor}, attrs) do
    Map.merge(
      %{
        id: id("sched"),
        user_id: "user_vocab",
        name: id("name"),
        cron_expression: "0 * * * *",
        reference: "r:local.vocab",
        resolved_reference: "r:local.vocab:1.0.0",
        athanor_id: athanor,
        created_at: now(),
        updated_at: now()
      },
      attrs
    )
  end

  defp schedule_row!(ctx) do
    row = schedule(ctx, %{})
    {1, _} = insert!("cron_schedules", row)
    row.id
  end

  defp occurrence(%{athanor: athanor}, schedule_id, state) do
    %{
      id: id("occ"),
      athanor_id: athanor,
      schedule_id: schedule_id,
      # Distinct per row: an occurrence is one per schedule and time.
      scheduled_for: NaiveDateTime.add(now(), System.unique_integer([:positive]), :second),
      state: state,
      claimed_at: now()
    }
  end

  # A shared thread or a pair: a row of `threads` of no athanor.
  defp shared_thread(kind, title, pair_of) do
    %{
      id: id("sth"),
      kind: kind,
      title: title,
      pair_of: pair_of,
      created_by: id("usr"),
      inserted_at: now(),
      updated_at: now()
    }
  end

  defp state(scope, athanor_id) do
    %{
      scope: scope,
      key: "board",
      athanor_id: athanor_id,
      value: ~s({"cards":[]}),
      revision: 1,
      by: id("usr"),
      by_kind: "person",
      updated_at: now()
    }
  end

  defp state_athanor!(scope) do
    %{rows: [[athanor_id]]} =
      Arca.Repo.query!(
        "SELECT athanor_id FROM frame_state WHERE scope = ?1 AND key = 'board'",
        [scope]
      )

    athanor_id
  end

  defp seat(thread_id, status, user_id, identifier) do
    %{
      id: id("stm"),
      thread_id: thread_id,
      status: status,
      user_id: user_id,
      person_identifier: identifier,
      added_by: id("usr"),
      created_at: now()
    }
  end

  defp receipt(%{athanor: athanor}, outcome) do
    %{
      consumer: "schedule_notes",
      source_kind: "schedule_occurrence",
      source_id: id("occ"),
      source_revision: "2026-10-16T00:00:00.000000Z",
      athanor_id: athanor,
      outcome: outcome,
      inserted_at: now()
    }
  end

  defp vault_entry(%{athanor: athanor}, status) do
    %{
      id: id("vault"),
      athanor_id: athanor,
      name: id("entry"),
      kind: "api_key",
      destination: ~s({"hosts":["api.example.com"]}),
      status: status,
      inserted_at: now(),
      updated_at: now()
    }
  end

  defp invitation(_ctx, ending) do
    Map.merge(
      %{
        id: id("inv"),
        code_hash: id("hash"),
        issued_by: id("usr"),
        issuer_generation: 1,
        expires_at: now(),
        inserted_at: now(),
        updated_at: now()
      },
      ending
    )
  end

  # Each share names an entry of its own, so the natural key never decides.
  defp share(%{athanor: athanor} = ctx, status, audience) do
    entry = vault_entry(ctx, "active")
    {1, _} = insert!("vault_entries", entry)

    %{
      id: id("shr"),
      athanor_id: athanor,
      vault_entry_id: entry.id,
      audience: audience,
      status: status,
      created_by: "user_vocab",
      inserted_at: now(),
      updated_at: now()
    }
  end

  # An active share of the tincture `%{publisher, name}`, naming no entry.
  defp tincture_share(%{athanor: athanor}, tincture, audience) do
    Map.merge(tincture, %{
      id: id("shr"),
      athanor_id: athanor,
      audience: audience,
      status: "active",
      created_by: "user_vocab",
      inserted_at: now(),
      updated_at: now()
    })
  end
end
