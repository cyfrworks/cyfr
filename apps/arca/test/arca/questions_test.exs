# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.QuestionsTest do
  @moduledoc """
  Questions and their standing answers in storage: a keyed admission
  that a run's end refuses, for the recipient the host names, a turn's
  question beside a run's, an answer under the run's lock and the
  question's, a `left` question answered past its deadline and its run,
  the identity of a standing answer, its line, entry's kind and allowed
  entry included, and a deny for any caller, every read bound to its
  athanor and person, and the writes that end a run, a declared restore
  and retention each settling a run's own questions but the `left` ones.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Arca.{Execution, ExecutionAttempts, Questions, SecurityTransitions}
  alias Arca.Schemas.{Question, QuestionAnswer}

  @athanor Arca.Test.Actor.athanor_id()
  @other "ath_questions_other"
  @person "usr_questions"
  @digest String.duplicate("a", 64)

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Arca.Test.Actor.athanor!(@athanor)
    Arca.Test.Actor.athanor!(@other)
    :ok
  end

  defp actor(athanor \\ @athanor, user \\ @person),
    do: %Prima.Actor{
      instance: Arca.Test.Actor.instance(),
      athanor_id: athanor,
      user_id: user,
      authenticated: true,
      scope: :athanor
    }

  # A running root, or a child of `parent`, with its current attempt.
  defp run!(athanor \\ @athanor, opts \\ []) do
    id = "exec_q_#{System.unique_integer([:positive])}"
    parent = Keyword.get(opts, :parent)

    attrs =
      %{
        id: id,
        root_execution_id: if(parent, do: parent.root, else: id),
        reference: "r:acme.tables:1.0.0",
        user_id: @person,
        athanor_id: athanor,
        function: "api#run",
        origin: :interactive
      }
      |> then(fn attrs ->
        if parent,
          do: Map.merge(attrs, %{parent_execution_id: parent.id, child_key: "ck_#{id}"}),
          else: attrs
      end)

    {:ok, %{attempt: attempt}} =
      Execution.admit(
        Arca.Test.Actor.instance(),
        attrs,
        if(parent, do: [parent_attempt: parent.attempt], else: []) ++
          [
            boot_id: "node@test",
            lease_until: DateTime.add(DateTime.utc_now(), 120, :second),
            grant: Arca.Test.Actor.grant(athanor),
            verify: &Arca.Test.Actor.admits/1
          ]
      )

    %{id: id, root: attrs.root_execution_id, attempt: attempt.attempt, athanor: athanor}
  end

  defp question(run, attrs \\ %{}) do
    Map.merge(
      %{
        ref: "q_#{System.unique_integer([:positive])}",
        execution_id: run.id,
        attempt_id: run.attempt,
        root_execution_id: run.root,
        ask_no: 1,
        request_digest: @digest,
        reagent_ref: "r:acme.tables:1.0.0",
        release_digest: Prima.Digest.sha256("release"),
        user_id: @person,
        line: "ask delete_table",
        title: "delete a table",
        summary: "Drop the table users in the project acme",
        operation: "DROP TABLE users;",
        masked: false,
        caller: "person",
        deadline: DateTime.add(DateTime.utc_now(), 600, :second),
        state: "open"
      },
      attrs
    )
  end

  defp admit!(run, attrs \\ %{}) do
    {:ok, row} = Questions.admit(actor(run.athanor), question(run, attrs))
    row
  end

  defp standing(attrs \\ %{}) do
    Map.merge(
      %{
        publisher: "acme",
        kind: "r",
        name: "tables",
        line: "ask delete_table",
        declaration_digest: @digest,
        caller: "any",
        effect: "allow",
        until: nil
      },
      attrs
    )
  end

  defp end!(run, status \\ "cancelled") do
    Execution.record_end(
      actor(run.athanor),
      run.id,
      status,
      %{completed_at: DateTime.utc_now(), duration_ms: 1},
      run.attempt,
      Arca.Test.Actor.stored()
    )
  end

  # A turn's question: its turn and step, no run's column.
  defp turn_question(turn_id, attrs \\ %{}) do
    question(%{id: nil, attempt: nil, root: nil}, attrs)
    |> Map.merge(%{ask_no: nil, release_digest: nil, turn_id: turn_id, step_id: "step_1"})
    |> Map.merge(Map.take(attrs, [:step_id]))
  end

  defp past, do: DateTime.add(DateTime.utc_now(), -1, :second)

  defp admit_turn!(attrs) do
    {:ok, row} =
      Questions.admit(actor(), turn_question(Map.get(attrs, :turn_id, "turn_q_1"), attrs))

    row
  end

  defp turn!(actor, thread) do
    {:ok, %{turn: turn}} =
      Arca.TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: actor.user_id, sent_by: "person", content: "go"},
        turn: %{agent: "aqua", requested_by: actor.user_id, origin: :interactive}
      })

    turn
  end

  defp state(ref), do: Arca.Repo.get!(Question, ref).state
  defp ok, do: :ok

  # A standing answer as written, without the questions its write closed
  # beside it: the row `standing/5` reads back.
  defp written({:ok, row}), do: {:ok, Map.delete(row, :covered)}
  defp written(refused), do: refused

  describe "the store's surface" do
    # Every operation is bound to an actor's athanor, so none takes no
    # argument: a server-wide write belongs to its own owner, never here.
    test "no exported operation takes no argument" do
      functions = Arca.Questions.__info__(:functions)
      assert {:admit, 2} in functions

      for {name, arity} <- functions do
        assert arity > 0, "Arca.Questions.#{name}/0 takes no actor"
      end
    end
  end

  describe "admit/2" do
    test "writes the keyed row with the actor's athanor and its recipient, open" do
      run = run!()
      row = admit!(run)

      assert %{athanor_id: @athanor, user_id: @person, state: "open", decided_at: nil} = row
      assert {:ok, ^row} = Questions.by_key(actor(), @person, run.attempt, 1)
      assert {:ok, ^row} = Questions.get(actor(), row.ref)
      assert {:ok, [^row]} = Questions.list_open(actor(), @person)
    end

    test "every admitted row opens on the database's clock, whatever its first state" do
      run = run!()
      supplied = ~U[2000-01-01 00:00:00.000000Z]

      firsts = [
        %{state: "open"},
        %{state: "allowed", standing_answer_id: "qan_1"},
        %{state: "denied", standing_answer_id: "qan_2"},
        %{state: "none", none_reason: "unavailable"}
      ]

      for {first, ask_no} <- Enum.with_index(firsts, 1) do
        before = Arca.ServerMetaStorage.now!()
        row = admit!(run, Map.merge(first, %{ask_no: ask_no, opened_at: supplied}))
        later = Arca.ServerMetaStorage.now!()

        assert %DateTime{} = opened = row.opened_at, inspect(first)
        refute opened == supplied
        assert DateTime.compare(opened, before) != :lt and DateTime.compare(opened, later) != :gt

        if first.state == "open",
          do: assert(is_nil(row.decided_at)),
          else: assert(row.decided_at == opened)

        # Every read answers it.
        assert {:ok, %{opened_at: ^opened}} = Questions.get(actor(), row.ref)

        assert {:ok, %{opened_at: ^opened}} =
                 Questions.by_key(actor(), @person, run.attempt, ask_no)
      end

      assert {:ok, [%{state: "open", opened_at: %DateTime{}, decided_at: nil}]} =
               Questions.list_open(actor(), @person)
    end

    test "a taken key is refused and the first row stands, whatever the second says" do
      run = run!()
      first = admit!(run)

      assert {:error, :exists} = Questions.admit(actor(), question(run))

      assert {:error, :exists} =
               Questions.admit(actor(), question(run, %{summary: "Drop another table"}))

      # A retry reads what the row holds.
      assert {:ok, ^first} = Questions.by_key(actor(), @person, run.attempt, 1)
      assert {:ok, %{ref: ref}} = Questions.admit(actor(), question(run, %{ask_no: 2}))
      refute ref == first.ref
    end

    test "is refused once the run has ended, leaving no row" do
      run = run!()
      assert {:ok, _} = end!(run)

      assert {:error, :closed} = Questions.admit(actor(), question(run))
      assert {:error, :not_found} = Questions.by_key(actor(), @person, run.attempt, 1)
    end

    test "is refused for an attempt that is not the run's current one" do
      run = run!()

      assert {:error, :closed} =
               Questions.admit(actor(), question(run, %{attempt_id: "att_gone"}))
    end

    test "is refused for a run of another athanor" do
      run = run!(@other)
      assert {:error, :closed} = Questions.admit(actor(@athanor), question(run))
    end

    test "a first state decided by a standing answer is stamped decided" do
      run = run!()

      row =
        admit!(run, %{state: "allowed", standing_answer_id: "qan_1"})

      assert %{state: "allowed", standing_answer_id: "qan_1", decided_by: nil} = row
      assert %DateTime{} = row.decided_at

      assert %{state: "none", none_reason: "invalid"} =
               admit!(run, %{ask_no: 2, state: "none", none_reason: "invalid"})
    end

    test "a row outside the table's rules writes nothing" do
      run = run!()

      for attrs <- [
            %{request_digest: "ABC"},
            %{request_digest: Prima.Digest.sha256("request")},
            %{release_digest: String.duplicate("b", 64)},
            %{ask_no: 0},
            %{state: "ended"},
            %{state: "none"},
            %{state: "none", none_reason: "unattended"},
            %{none_reason: "invalid"},
            %{line: "delete_table"},
            %{line: nil},
            %{user_id: nil},
            %{turn_id: "turn_1", step_id: "step_1"},
            %{execution_id: nil},
            %{standing_answer_id: "qan_1"},
            %{caller: "any"},
            %{ref: "has space"},
            %{summary: nil}
          ] do
        assert {:error, {:invalid, _}} = Questions.admit(actor(), question(run, attrs)),
               inspect(attrs)
      end

      assert Arca.Repo.aggregate(Question, :count) == 0
    end

    test "an actor with no person or no athanor is refused" do
      run = run!()

      assert {:error, :no_person} =
               Questions.admit(Arca.Test.Actor.in_athanor(@athanor), question(run))

      assert {:error, :no_athanor} =
               Questions.admit(
                 %Prima.Actor{instance: Arca.Test.Actor.instance(), user_id: @person},
                 question(run)
               )
    end
  end

  describe "long texts" do
    # A caller names a tincture's reference or an agent's name, and a
    # reference a publisher of up to 253 characters: neither is bounded at
    # 255, on either adapter.
    test "a caller and a reagent reference past 255 characters are stored whole" do
      publisher = Enum.map_join(~w(a b c d), ".", &String.duplicate(&1, 60))
      ref = "r:#{publisher}.tables:1.0.0"
      caller = "tincture:" <> String.duplicate("t", 300)
      assert {:ok, _} = Prima.EntryRef.parse(ref)
      assert String.length(ref) > 255

      run = run!()
      row = admit!(run, %{caller: caller, reagent_ref: ref})
      assert %{caller: ^caller, reagent_ref: ^ref} = row
      assert {:ok, [^caller]} = Questions.callers(actor(), @person, publisher, "r", "tables")

      assert {:ok, %{caller: ^caller}} =
               Questions.put_standing(actor(), standing(%{caller: caller}), verify: &ok/0)

      id = "exec_q_long_#{System.unique_integer([:positive])}"

      assert {:ok, %{caller: ^caller}} =
               Arca.Test.Writers.record_start(%{
                 id: id,
                 reference: "r:acme.tables:1.0.0",
                 user_id: @person,
                 athanor_id: @athanor,
                 started_at: DateTime.utc_now(),
                 status: "running",
                 function: "api#run",
                 caller: caller
               })
    end
  end

  describe "tenancy" do
    test "another athanor and another person read none of a person's rows" do
      run = run!()
      row = admit!(run)
      {:ok, _} = Questions.put_standing(actor(), standing(), verify: &ok/0)

      for other <- [actor(@other), actor(@athanor, "usr_someone_else")] do
        assert {:error, :not_found} = Questions.get(other, row.ref)
        assert {:error, :not_found} = Questions.by_key(other, other.user_id, run.attempt, 1)
        assert {:ok, []} = Questions.list_open(other, other.user_id)
        assert {:ok, []} = Questions.standing(other, other.user_id, "acme", "r", "tables")
        assert {:ok, []} = Questions.callers(other, other.user_id, "acme", "r", "tables")

        assert {:error, :not_found} =
                 Questions.answer(other, row.ref, "allowed", nil, verify: &ok/0)
      end

      # Another athanor reading the person's id finds nothing there either.
      assert {:ok, []} = Questions.list_open(actor(@other), @person)
      assert state(row.ref) == "open"
    end
  end

  describe "answer/5" do
    test "decides an open question by the actor's person, once" do
      run = run!()
      row = admit!(run)

      assert {:ok, answered} = Questions.answer(actor(), row.ref, "allowed", nil, verify: &ok/0)
      assert %{state: "allowed", decided_by: @person, standing_answer_id: nil} = answered
      assert %DateTime{} = answered.decided_at

      assert {:error, :closed} = Questions.answer(actor(), row.ref, "denied", nil, verify: &ok/0)
      assert state(row.ref) == "allowed"
    end

    test "writes a standing answer naming its question in the same transaction" do
      run = run!()
      row = admit!(run)

      assert {:ok, %{state: "denied"}} =
               Questions.answer(actor(), row.ref, "denied", standing(%{effect: "deny"}),
                 verify: &ok/0
               )

      assert {:ok, [%{effect: "deny", caller: "any", question_ref: ref}]} =
               Questions.standing(actor(), @person, "acme", "r", "tables")

      assert ref == row.ref
    end

    test "the closure's refusal rolls every write back" do
      run = run!()
      row = admit!(run)

      assert {:error, :stale_proof} =
               Questions.answer(actor(), row.ref, "allowed", standing(),
                 verify: fn -> {:error, :stale_proof} end
               )

      assert state(row.ref) == "open"
      assert Arca.Repo.aggregate(QuestionAnswer, :count) == 0
    end

    test "is refused once the run has ended" do
      run = run!()
      row = admit!(run)
      assert {:ok, _} = end!(run)

      assert {:error, :closed} = Questions.answer(actor(), row.ref, "allowed", nil, verify: &ok/0)
      assert state(row.ref) == "ended"
    end

    test "is refused when the asking attempt is no longer the run's" do
      run = run!()
      row = admit!(run)

      {1, _} =
        Arca.Repo.update_all(
          from(e in Arca.Schemas.Execution, where: e.id == ^run.id),
          set: [current_attempt: "att_successor"]
        )

      assert {:error, :closed} = Questions.answer(actor(), row.ref, "allowed", nil, verify: &ok/0)
      assert state(row.ref) == "open"
    end

    test "is refused once the deadline has passed, on the database's clock" do
      run = run!()
      row = admit!(run, %{deadline: DateTime.add(DateTime.utc_now(), -1, :second)})

      assert {:error, :closed} = Questions.answer(actor(), row.ref, "allowed", nil, verify: &ok/0)
      assert state(row.ref) == "open"
    end
  end

  describe "standing answers" do
    test "a new answer replaces its identity, a deny included" do
      assert {:ok, allow} = Questions.put_standing(actor(), standing(), verify: &ok/0)
      assert %{athanor_id: @athanor, user_id: @person, question_ref: nil} = allow

      assert {:ok, deny} =
               written(
                 Questions.put_standing(actor(), standing(%{effect: "deny"}), verify: &ok/0)
               )

      assert {:ok, [^deny]} = Questions.standing(actor(), @person, "acme", "r", "tables")
      refute deny.id == allow.id
    end

    test "a deny for any caller deletes the line's allows for single callers" do
      for caller <- ["key:key_1", "agent:helper"],
          do:
            {:ok, _} = Questions.put_standing(actor(), standing(%{caller: caller}), verify: &ok/0)

      {:ok, _} =
        Questions.put_standing(actor(), standing(%{line: "ask delete_rows", caller: "key:key_1"}),
          verify: &ok/0
        )

      {:ok, _} =
        Questions.put_standing(actor(), standing(%{caller: "device:d1", effect: "deny"}),
          verify: &ok/0
        )

      {:ok, _} = Questions.put_standing(actor(), standing(%{effect: "deny"}), verify: &ok/0)

      assert {:ok, rows} = Questions.standing(actor(), @person, "acme", "r", "tables")

      assert Enum.map(rows, &{&1.line, &1.caller, &1.effect}) == [
               {"ask delete_rows", "key:key_1", "allow"},
               {"ask delete_table", "any", "deny"},
               {"ask delete_table", "device:d1", "deny"}
             ]

      # An allow for one caller added after it stands.
      {:ok, _} = Questions.put_standing(actor(), standing(%{caller: "key:key_1"}), verify: &ok/0)
      assert {:ok, after_rows} = Questions.standing(actor(), @person, "acme", "r", "tables")

      assert {"ask delete_table", "key:key_1", "allow"} in Enum.map(
               after_rows,
               &{&1.line, &1.caller, &1.effect}
             )
    end

    test "an answer for every run of a schedule takes the place of those for one run alone" do
      put = &Questions.put_standing(actor(), standing(&1), verify: fn -> :ok end)
      stand = fn -> Questions.standing(actor(), @person, "acme", "r", "tables") end

      for effect <- ["allow", "deny"] do
        {:ok, _} = put.(%{caller: "schedule:sched_1/next"})
        {:ok, _} = put.(%{caller: "schedule:sched_1/occ_1"})
        {:ok, _} = put.(%{caller: "schedule:sched_1", effect: effect})
        assert {:ok, [%{caller: "schedule:sched_1", effect: ^effect}]} = stand.()
      end

      # One for a run alone stands beside it.
      {:ok, _} = put.(%{caller: "schedule:sched_1/next"})
      assert {:ok, [_, _]} = stand.()
    end

    test "an answer given for r:alice.x is not found for t:alice.x's question, and neither kind's answers replace, sweep or remove the other's" do
      reagent = standing(%{publisher: "alice", kind: "r", name: "x"})
      tincture = %{reagent | kind: "t"}

      assert {:ok, given} = written(Questions.put_standing(actor(), reagent, verify: &ok/0))

      assert {:ok, single} =
               written(
                 Questions.put_standing(actor(), %{reagent | caller: "key:key_1"}, verify: &ok/0)
               )

      assert {:ok, []} = Questions.standing(actor(), @person, "alice", "t", "x")
      assert {:ok, [^given, ^single]} = Questions.standing(actor(), @person, "alice", "r", "x")

      # The same publisher, name, line and caller under the other kind
      # is another identity: a deny for any caller of t:alice.x neither
      # replaces r:alice.x's answer nor sweeps its allow for one caller.
      assert {:ok, denied} =
               written(
                 Questions.put_standing(actor(), %{tincture | effect: "deny"}, verify: &ok/0)
               )

      assert {:ok, [^denied]} = Questions.standing(actor(), @person, "alice", "t", "x")
      assert {:ok, [^given, ^single]} = Questions.standing(actor(), @person, "alice", "r", "x")

      # The removal of the last t:alice.x takes its answers alone.
      assert {:ok, 1} =
               Arca.Repo.transaction(fn ->
                 Questions.delete_entry!(Arca.Test.Actor.in_athanor(@athanor), "alice", "t", "x")
               end)

      assert {:ok, []} = Questions.standing(actor(), @person, "alice", "t", "x")
      assert {:ok, [^given, ^single]} = Questions.standing(actor(), @person, "alice", "r", "x")

      # A question r:alice.x asked is r:alice.x's caller, never t:alice.x's.
      admit!(run!(), %{caller: "key:key_1", reagent_ref: "r:alice.x:1.0.0"})
      assert {:ok, ["key:key_1"]} = Questions.callers(actor(), @person, "alice", "r", "x")
      assert {:ok, []} = Questions.callers(actor(), @person, "alice", "t", "x")
    end

    test "the closure's refusal rolls the write back, the replaced answer standing" do
      {:ok, allow} = written(Questions.put_standing(actor(), standing(), verify: &ok/0))

      assert {:error, :no_proof} =
               Questions.put_standing(actor(), standing(%{effect: "deny"}),
                 verify: fn -> {:error, :no_proof} end
               )

      assert {:ok, [^allow]} = Questions.standing(actor(), @person, "acme", "r", "tables")
    end

    test "a row outside the table's rules is refused" do
      for attrs <- [
            %{caller: nil},
            %{caller: "robot:1"},
            %{effect: "maybe"},
            %{declaration_digest: "x"},
            %{kind: nil},
            %{kind: "reagent"},
            %{line: nil},
            %{line: "delete_table"},
            %{vault_entry_id: "ve_1"},
            %{line: "credential key api.example.com"},
            %{line: "credential key api.example.com", vault_entry_id: "ve_1", share_id: "shr_1"},
            %{line: "credential key api.example.com", effect: "deny", share_id: "shr_1"},
            %{line: "secret key"},
            %{line: "secret key", effect: "deny", vault_entry_id: "ve_1"},
            %{kind: "s"}
          ] do
        assert {:error, {:invalid, _}} =
                 Questions.put_standing(actor(), standing(attrs), verify: &ok/0)
      end
    end

    test "delete_standing removes the person's own answer only" do
      {:ok, row} = Questions.put_standing(actor(), standing(), verify: &ok/0)

      assert {:error, :not_found} =
               Questions.delete_standing(actor(@athanor, "usr_other"), row.id)

      assert {:error, :not_found} = Questions.delete_standing(actor(@other), row.id)
      assert :ok = Questions.delete_standing(actor(), row.id)
      assert {:error, :not_found} = Questions.delete_standing(actor(), row.id)
    end

    test "delete_entry! removes the reagent's answers in the athanor, whoever gave them" do
      {:ok, _} = Questions.put_standing(actor(), standing(), verify: &ok/0)
      {:ok, _} = Questions.put_standing(actor(@athanor, "usr_two"), standing(), verify: &ok/0)
      {:ok, _} = Questions.put_standing(actor(), standing(%{name: "rows"}), verify: &ok/0)
      {:ok, _} = Questions.put_standing(actor(@other), standing(), verify: &ok/0)

      assert {:ok, 2} =
               Arca.Repo.transaction(fn ->
                 Questions.delete_entry!(
                   Arca.Test.Actor.in_athanor(@athanor),
                   "acme",
                   "r",
                   "tables"
                 )
               end)

      assert {:ok, [%{name: "rows"}]} = Questions.standing(actor(), @person, "acme", "r", "rows")
      assert {:ok, [_]} = Questions.standing(actor(@other), @person, "acme", "r", "tables")
    end

    test "callers answers the distinct callers of the person's questions for a reagent" do
      run = run!()
      admit!(run, %{ask_no: 1, caller: "key:key_1"})
      admit!(run, %{ask_no: 2, caller: "key:key_1"})
      admit!(run, %{ask_no: 3, caller: "person"})
      admit!(run, %{ask_no: 4, caller: "agent:x", reagent_ref: "r:acme.rows:1.0.0"})

      assert {:ok, ["key:key_1", "person"]} =
               Questions.callers(actor(), @person, "acme", "r", "tables")
    end
  end

  describe "the writes that end a run" do
    test "an end closes the ending run's open questions and says which, its descendants' with each, no other run's" do
      run = run!()
      child = run!(@athanor, parent: run)
      other = run!()

      asked = admit!(run)
      answered = admit!(run, %{ask_no: 2})
      {:ok, _} = Questions.answer(actor(), answered.ref, "allowed", nil, verify: &ok/0)
      childs = admit!(child)
      others = admit!(other)

      assert {:ok, ended} = end!(run)

      assert ended.closed_questions == [
               %{ref: asked.ref, user_id: @person, deadline: asked.deadline, state: "ended"}
             ]

      # The child is settled with its parent's end, and its question with it,
      # answered on the child.
      child_id = child.id
      child_ref = childs.ref
      assert [%{id: ^child_id, closed_questions: [%{ref: ^child_ref}]}] = ended.settled

      assert state(asked.ref) == "ended"
      assert state(answered.ref) == "allowed"
      assert state(childs.ref) == "ended"
      assert state(others.ref) == "open"
    end

    test "an end with nothing open says none" do
      assert {:ok, %{closed_questions: []}} = end!(run!(), "completed")
    end

    test "a failure closes the failed run's open questions and says which" do
      run = run!()
      other = run!()
      asked = admit!(run)
      others = admit!(other)

      assert {1, seq, [%{ref: ref, user_id: @person}], []} =
               Execution.mark_failed_if_running(
                 Arca.Test.Actor.instance(),
                 run.id,
                 %{completed_at: DateTime.utc_now(), duration_ms: 1, error_message: "parent"},
                 Arca.Test.Actor.stored() ++ [attempt: run.attempt]
               )

      assert is_integer(seq) and ref == asked.ref
      assert state(asked.ref) == "ended"
      assert state(others.ref) == "open"
    end

    test "a lapse closes the lapsed run's open questions, and a lapse that misses closes none" do
      run = run!()
      asked = admit!(run)
      lease = ExecutionAttempts.get(Arca.Test.Actor.in_athanor(@athanor), run.attempt).lease_until
      failure = %{completed_at: DateTime.utc_now(), duration_ms: 1, error_message: "lapsed"}

      assert {0, nil, [], []} =
               Execution.mark_failed_if_running(
                 Arca.Test.Actor.instance(),
                 run.id,
                 failure,
                 Arca.Test.Actor.stored() ++
                   [attempt: run.attempt, lease_until: DateTime.add(lease, -5, :second)]
               )

      assert state(asked.ref) == "open"

      assert {1, _seq, [%{ref: ref}], []} =
               Execution.mark_failed_if_running(
                 Arca.Test.Actor.instance(),
                 run.id,
                 failure,
                 Arca.Test.Actor.stored() ++ [attempt: run.attempt, lease_until: lease]
               )

      assert ref == asked.ref
      assert state(asked.ref) == "ended"
    end

    test "a declared restore closes open questions, deletes standing allows and keeps denies" do
      run = run!()
      asked = admit!(run)
      {:ok, allow} = Questions.put_standing(actor(), standing(), verify: &ok/0)

      {:ok, deny} =
        Questions.put_standing(actor(), standing(%{line: "ask delete_rows", effect: "deny"}),
          verify: &ok/0
        )

      {:ok, _} = SecurityTransitions.mark_restore(Arca.Test.Actor.platform(), :none)

      assert {:ok, change} = SecurityTransitions.restore(Arca.Test.Actor.instance(), slot: :none)
      assert change.dropped_question_answer_ids == [allow.id]
      refute Map.has_key?(change, :closed_questions)

      assert state(asked.ref) == "ended"
      refute Arca.Repo.get(QuestionAnswer, allow.id)
      assert Arca.Repo.get(QuestionAnswer, deny.id)
    end

    test "a declared restore ends an open step question whose deadline passed, as a run's" do
      threads = Arca.Test.Actor.local()
      {:ok, day} = Arca.Test.Days.thread(threads)
      turn = turn!(threads, day)
      run = run!()
      of_run = admit!(run)
      lapsed = admit_turn!(%{turn_id: turn.id})
      waiting = admit_turn!(%{turn_id: turn.id, step_id: "step_2"})

      {2, _} =
        Arca.Repo.update_all(from(q in Question, where: q.ref in ^[lapsed.ref, of_run.ref]),
          set: [deadline: past()]
        )

      {:ok, _} = SecurityTransitions.mark_restore(Arca.Test.Actor.platform(), :none)
      {:ok, _} = SecurityTransitions.restore(Arca.Test.Actor.instance(), slot: :none)

      assert {state(of_run.ref), state(lapsed.ref), state(waiting.ref)} ==
               {"ended", "ended", "ended"}
    end

    test "an end leaves the run's left questions left" do
      run = run!()
      asked = admit!(run)
      left = admit!(run, %{ask_no: 2, state: "left"})

      assert {:ok, %{closed_questions: [%{ref: closed}]}} = end!(run)
      assert closed == asked.ref
      assert state(left.ref) == "left"
    end

    # A watched run whose deadline passes leaves its card as an unwatched
    # run's: left, taking always or no for the next run, never ended.
    test "an end past a question's deadline leaves it left and says so; one still to come it ends" do
      run = run!()
      lapsed = admit!(run)
      waiting = admit!(run, %{ask_no: 2})

      past = DateTime.add(DateTime.utc_now(), -60, :second)

      {1, _} =
        Arca.Repo.update_all(from(q in Question, where: q.ref == ^lapsed.ref),
          set: [deadline: past]
        )

      assert {:ok, %{closed_questions: closed}} = end!(run)

      assert Enum.sort_by(closed, & &1.ref) ==
               Enum.sort_by(
                 [
                   %{ref: lapsed.ref, user_id: @person, deadline: past, state: "left"},
                   %{
                     ref: waiting.ref,
                     user_id: @person,
                     deadline: waiting.deadline,
                     state: "ended"
                   }
                 ],
                 & &1.ref
               )

      assert %{state: "left", decided_at: nil} = Arca.Repo.get!(Question, lapsed.ref)
      assert state(waiting.ref) == "ended"

      # The left card still takes always, the answer the next run reads.
      assert {:ok, %{state: "allowed"}} =
               Questions.answer(actor(), lapsed.ref, "allowed", nil, verify: &ok/0)
    end
  end

  describe "a question for its recipient" do
    test "a question admitted for a webhook's run holds its creator's user_id" do
      run = run!()
      hook = actor(@athanor, "webhook:nightly")

      assert {:ok, row} = Questions.admit(hook, question(run))
      assert %{user_id: @person, state: "open"} = row

      # Its creator reads and answers it; the webhook's own name finds none.
      assert {:ok, ^row} = Questions.by_key(hook, @person, run.attempt, 1)
      assert {:error, :not_found} = Questions.by_key(hook, "webhook:nightly", run.attempt, 1)
      assert {:ok, [^row]} = Questions.list_open(actor(), @person)
      assert {:ok, []} = Questions.list_open(hook, "webhook:nightly")

      assert {:ok, %{state: "allowed"}} =
               Questions.answer(actor(), row.ref, "allowed", nil, verify: &ok/0)
    end

    test "a turn's question names its turn and step and no run, and is answered before its deadline" do
      assert {:ok, asked} = Questions.admit(actor(), turn_question("turn_q_1"))

      assert %{turn_id: "turn_q_1", step_id: "step_1", execution_id: nil, attempt_id: nil} =
               asked

      assert %{ask_no: nil, release_digest: nil, state: "open"} = asked
      assert {:ok, [^asked]} = Questions.list_open(actor(), @person)

      assert {:ok, %{state: "denied"}} =
               Questions.answer(actor(), asked.ref, "denied", nil, verify: &ok/0)

      late = admit_turn!(%{deadline: past()})

      assert {:error, :closed} =
               Questions.answer(actor(), late.ref, "allowed", nil, verify: &ok/0)

      assert state(late.ref) == "open"
    end
  end

  describe "a left question" do
    test "waits beside the open ones and takes an answer past its deadline, reading no run" do
      run = run!()
      open = admit!(run)
      left = admit!(run, %{ask_no: 2, state: "left", deadline: past()})

      assert %{decided_at: nil} = left
      assert {:ok, [^left, ^open]} = Questions.list_open(actor(), @person)

      # Its run's end and a successor attempt leave it waiting.
      assert {:ok, _} = end!(run)
      assert state(left.ref) == "left"

      assert {:ok, %{state: "allowed", decided_by: @person}} =
               Questions.answer(actor(), left.ref, "allowed", standing(), verify: &ok/0)

      # Its run stands, so the answered row stays, decided once.
      assert state(left.ref) == "allowed"
      assert {:error, :closed} = Questions.answer(actor(), left.ref, "denied", nil, verify: &ok/0)
    end

    test "survives its run's purge, is answered always past its deadline and goes in that answer's transaction" do
      run = run!()
      kept = run!()
      asked = admit!(run)
      left = admit!(run, %{ask_no: 2, state: "left", deadline: past()})
      decided = admit!(run, %{ask_no: 3, state: "none", none_reason: "invalid"})
      others = admit!(kept)
      assert {:ok, _} = end!(run)

      assert {:ok, 1} =
               Execution.delete_ids(Arca.Test.Actor.instance(), [run.id], athanor_id: @athanor)

      refute Arca.Repo.get(Question, asked.ref)
      refute Arca.Repo.get(Question, decided.ref)
      assert Arca.Repo.get(Question, others.ref)
      assert state(left.ref) == "left"

      # A refused closure rolls the answer back and the question waits on.
      assert {:error, :no_proof} =
               Questions.answer(actor(), left.ref, "allowed", standing(),
                 verify: fn -> {:error, :no_proof} end
               )

      assert state(left.ref) == "left"

      assert {:ok, %{state: "allowed", ref: ref}} =
               Questions.answer(actor(), left.ref, "allowed", standing(), verify: &ok/0)

      assert ref == left.ref
      refute Arca.Repo.get(Question, left.ref)

      # Its standing answer is its own row, and stays.
      assert {:ok, [%{effect: "allow", until: nil, question_ref: ^ref}]} =
               Questions.standing(actor(), @person, "acme", "r", "tables")
    end

    test "a standing answer closes in its write the left questions it covers and answers which, " <>
           "one whose run was purged going" do
      line = "credential key api.example.com"
      run = run!()
      purged = run!()
      left = fn run, attrs -> admit!(run, Map.merge(%{line: line, state: "left"}, attrs)) end

      unnamed = left.(run, %{ask_no: 1})
      named = left.(run, %{ask_no: 2, vault_entry_id: "ve_1"})
      gone = left.(purged, %{ask_no: 1})

      # Not covered: another entry named, another caller, another reagent,
      # and an open question that names no entry.
      waiting = [
        left.(run, %{ask_no: 3, vault_entry_id: "ve_2"}),
        left.(run, %{ask_no: 4, caller: "key:key_1"}),
        left.(run, %{ask_no: 5, reagent_ref: "r:acme.chairs:1.0.0"})
      ]

      open = admit!(run, %{ask_no: 6, line: line})

      assert {:ok, _} = end!(purged)

      assert {:ok, 1} =
               Execution.delete_ids(Arca.Test.Actor.instance(), [purged.id], athanor_id: @athanor)

      assert {:ok, %{id: id, covered: covered}} =
               Questions.put_standing(
                 actor(),
                 standing(%{line: line, caller: "person", vault_entry_id: "ve_1"}),
                 verify: &ok/0
               )

      closed =
        for q <- [unnamed, named, gone],
            do: %{ref: q.ref, user_id: @person, deadline: q.deadline, state: "allowed"}

      assert covered == Enum.sort_by(closed, & &1.ref)

      for q <- [unnamed, named] do
        assert %{state: "allowed", standing_answer_id: ^id, vault_entry_id: "ve_1"} =
                 Arca.Repo.get!(Question, q.ref)
      end

      refute Arca.Repo.get(Question, gone.ref)
      for q <- waiting, do: assert(state(q.ref) == "left")
      assert state(open.ref) == "open"
    end

    test "an allow naming a share leaves a visit's left question waiting; one naming an own " <>
           "entry closes it" do
      line = "credential key api.example.com"
      run = run!()
      visit = admit!(run, %{line: line, state: "left", visitor_id: "usr_visitor"})

      assert {:ok, %{covered: []}} =
               Questions.put_standing(actor(), standing(%{line: line, share_id: "shr_1"}),
                 verify: &ok/0
               )

      assert %{state: "left", share_id: nil} = Arca.Repo.get!(Question, visit.ref)

      assert {:ok, %{covered: [%{ref: ref, state: "allowed"}]}} =
               Questions.put_standing(actor(), standing(%{line: line, vault_entry_id: "ve_1"}),
                 verify: &ok/0
               )

      assert ref == visit.ref
      assert %{state: "allowed", vault_entry_id: "ve_1"} = Arca.Repo.get!(Question, visit.ref)
    end

    test "a thread's deletion keeps its left turn questions and deletes the rest" do
      threads = Arca.Test.Actor.local()
      {:ok, day} = Arca.Test.Days.thread(threads)
      {:ok, other} = Arca.Test.Days.thread(Arca.Test.Actor.local(user_id: "usr_questions_two"))
      turn = turn!(threads, day)
      elsewhere = turn!(Arca.Test.Actor.local(user_id: "usr_questions_two"), other)

      asked = admit_turn!(%{turn_id: turn.id})
      left = admit_turn!(%{turn_id: turn.id, step_id: "step_2", state: "left"})

      decided =
        admit_turn!(%{
          turn_id: turn.id,
          step_id: "step_3",
          state: "denied",
          standing_answer_id: "qan_1"
        })

      others = admit_turn!(%{turn_id: elsewhere.id})

      assert {:ok, _} =
               Arca.Test.Deletion.delete(threads, day.id, %{
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1
               })

      refute Arca.Repo.get(Question, asked.ref)
      refute Arca.Repo.get(Question, decided.ref)
      assert state(left.ref) == "left"
      assert state(others.ref) == "open"
    end
  end

  describe "a question's entry" do
    test "a credential question names the entry asked for, and an allow writes the one it chose" do
      run = run!()
      line = %{line: "credential key api.example.com", vault_entry_id: "ve_asked"}
      asked = admit!(run, line)
      assert %{vault_entry_id: "ve_asked", share_id: nil} = asked

      assert {:ok, %{state: "allowed", vault_entry_id: nil, share_id: "shr_chosen"}} =
               Questions.answer(actor(), asked.ref, "allowed", nil,
                 verify: &ok/0,
                 entry: %{share_id: "shr_chosen"}
               )

      # A denial leaves the entry the question named.
      denied = admit!(run, Map.put(line, :ask_no, 2))

      assert {:ok, %{state: "denied", vault_entry_id: "ve_asked"}} =
               Questions.answer(actor(), denied.ref, "denied", nil,
                 verify: &ok/0,
                 entry: %{share_id: "shr_chosen"}
               )

      assert {:error, {:invalid, _}} =
               Questions.admit(
                 actor(),
                 question(run, Map.merge(line, %{ask_no: 3, share_id: "s"}))
               )
    end
  end

  describe "by_step/3" do
    test "answers a turn's step's newest question, in the actor's athanor alone" do
      first = admit_turn!(%{turn_id: "turn_g", step_id: "step_g"})

      assert {:ok, %{ref: ref}} =
               Questions.by_step(Arca.Test.Actor.in_athanor(@athanor), "turn_g", "step_g")

      assert ref == first.ref

      {:ok, _} = Questions.answer(actor(), first.ref, "allowed", nil, verify: &ok/0)
      # sleep-ok: the newest is told by the database's clock, in microseconds
      Process.sleep(2)
      again = admit_turn!(%{turn_id: "turn_g", step_id: "step_g"})

      assert {:ok, %{ref: newest, state: "open"}} = Questions.by_step(actor(), "turn_g", "step_g")
      assert newest == again.ref
      assert {:error, :not_found} = Questions.by_step(actor(), "turn_g", "step_other")
      assert {:error, :not_found} = Questions.by_step(actor(@other), "turn_g", "step_g")
    end
  end

  describe "the soul's and a secret line's answers" do
    test "a turn's tool line is answered for its soul, by the agent's kind" do
      tool = standing(%{publisher: "local", kind: "agent", name: "aqua", line: "tool files.read"})

      assert {:ok, %{kind: "agent", line: "tool files.read"}} =
               Questions.put_standing(actor(), tool, verify: &ok/0)

      assert {:ok, [%{effect: "allow"}]} =
               Questions.standing(actor(), @person, "local", "agent", "aqua")
    end

    test "a secret line's allow names the one entry it hands over" do
      assert {:ok, %{line: "secret key", vault_entry_id: "ve_1"}} =
               Questions.put_standing(
                 actor(),
                 standing(%{line: "secret key", vault_entry_id: "ve_1"}),
                 verify: &ok/0
               )

      assert {:ok, %{vault_entry_id: nil, share_id: nil}} =
               Questions.put_standing(
                 actor(),
                 standing(%{line: "secret key", caller: "key:key_1", effect: "deny"}),
                 verify: &ok/0
               )
    end
  end

  describe "a credential line's answers" do
    @line "credential key api.example.com"

    test "hold a row for each entry allowed, and a forget removes one" do
      {:ok, first} =
        Questions.put_standing(actor(), standing(%{line: @line, vault_entry_id: "ve_1"}),
          verify: &ok/0
        )

      {:ok, shared} =
        written(
          Questions.put_standing(actor(), standing(%{line: @line, share_id: "shr_1"}),
            verify: &ok/0
          )
        )

      # The same entry again replaces its own row.
      {:ok, again} =
        Questions.put_standing(actor(), standing(%{line: @line, vault_entry_id: "ve_1"}),
          verify: &ok/0
        )

      assert {:ok, rows} = Questions.standing(actor(), @person, "acme", "r", "tables")

      assert rows |> Enum.map(&{&1.vault_entry_id, &1.share_id}) |> Enum.sort() ==
               [{nil, "shr_1"}, {"ve_1", nil}]

      refute Enum.any?(rows, &(&1.id == first.id))
      assert :ok = Questions.delete_standing(actor(), again.id)

      assert {:ok, [^shared]} = Questions.standing(actor(), @person, "acme", "r", "tables")
    end

    test "a no for a caller overrules its allows of the line, and a later allow its no" do
      for entry <- ["ve_1", "ve_2"],
          do:
            {:ok, _} =
              Questions.put_standing(
                actor(),
                standing(%{line: @line, caller: "key:key_1", vault_entry_id: entry}),
                verify: &ok/0
              )

      {:ok, _} =
        Questions.put_standing(actor(), standing(%{line: @line, vault_entry_id: "ve_3"}),
          verify: &ok/0
        )

      {:ok, no} =
        Questions.put_standing(
          actor(),
          standing(%{line: @line, caller: "key:key_1", effect: "deny"}),
          verify: &ok/0
        )

      assert {:ok, rows} = Questions.standing(actor(), @person, "acme", "r", "tables")

      assert rows |> Enum.map(&{&1.caller, &1.effect, &1.vault_entry_id}) |> Enum.sort() ==
               [{"any", "allow", "ve_3"}, {"key:key_1", "deny", nil}]

      {:ok, yes} =
        Questions.put_standing(
          actor(),
          standing(%{line: @line, caller: "key:key_1", vault_entry_id: "ve_2"}),
          verify: &ok/0
        )

      assert {:ok, rows} = Questions.standing(actor(), @person, "acme", "r", "tables")
      refute Enum.any?(rows, &(&1.id == no.id))
      assert Enum.any?(rows, &(&1.id == yes.id))

      # A no for any caller overrules every allow of the line.
      {:ok, every} =
        written(
          Questions.put_standing(actor(), standing(%{line: @line, effect: "deny"}), verify: &ok/0)
        )

      assert {:ok, [^every]} = Questions.standing(actor(), @person, "acme", "r", "tables")
    end
  end
end
