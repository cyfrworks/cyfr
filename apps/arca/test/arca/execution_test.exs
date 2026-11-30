# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ExecutionTest do
  use ExUnit.Case, async: false

  require Ecto.Query

  alias Arca.Execution
  alias Arca.Schemas.Execution, as: Row

  @athanor Arca.Test.Actor.athanor_id()

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  describe "start_changeset/1" do
    test "creates valid changeset with required fields" do
      attrs = %{
        id: "exec_test123",
        root_execution_id: "exec_test123",
        reference: ~s({"local": "./test.wasm"}),
        user_id: "user_abc",
        athanor_id: @athanor,
        started_at: DateTime.utc_now(),
        status: "running",
        function: "api#run"
      }

      changeset = Row.start_changeset(attrs)
      assert changeset.valid?
    end

    test "a reagent's run names the function it calls, canonically, and a turn or a tool call names none" do
      base = %{
        id: "exec_function_check",
        root_execution_id: "exec_function_check",
        reference: "r:local.test:1.0.0",
        user_id: "user_abc",
        athanor_id: @athanor,
        started_at: DateTime.utc_now(),
        status: "running"
      }

      # A row is a reagent's run unless it says otherwise, and that run
      # must name its function.
      refute Row.start_changeset(base).valid?
      assert {"can't be blank", _} = Row.start_changeset(base).errors[:function]

      for function <- ["api#run", "model:chat/chat@1.0.0#chat", "run"] do
        assert Row.start_changeset(Map.put(base, :function, function)).valid?, function
      end

      for function <- ["api#read_text", "api#", "#run", "api run"] do
        changeset = Row.start_changeset(Map.put(base, :function, function))
        refute changeset.valid?, function
        assert {"is not a canonical function name", _} = changeset.errors[:function]
      end

      for kind <- ["turn", "tool_call"] do
        assert Row.start_changeset(Map.put(base, :kind, kind)).valid?, kind

        changeset = Row.start_changeset(Map.merge(base, %{kind: kind, function: "api#run"}))
        refute changeset.valid?, kind
        assert {"is named only by a reagent's run", _} = changeset.errors[:function]
      end
    end

    test "keeps an absent caller absent and refuses a supplied one the codec refuses" do
      attrs = %{
        id: "exec_caller",
        root_execution_id: "exec_caller",
        reference: "r:local.test:1.0.0",
        user_id: "user_abc",
        athanor_id: @athanor,
        started_at: DateTime.utc_now(),
        status: "running",
        function: "api#run"
      }

      for absent <- [attrs, Map.put(attrs, :caller, nil)] do
        changeset = Row.start_changeset(absent)
        assert changeset.valid?
        assert Ecto.Changeset.get_field(changeset, :caller) == nil
      end

      for caller <- ["person", "key:key_1", "tincture:a:b"] do
        assert Row.start_changeset(Map.put(attrs, :caller, caller)).valid?, caller
      end

      for caller <- ["", " ", "any", "key:", "robot:1", :person] do
        changeset = Row.start_changeset(Map.put(attrs, :caller, caller))
        refute changeset.valid?, inspect(caller)
        assert {"names no caller", _} = changeset.errors[:caller]
      end

      # The cast takes string keys as well, and so does the check.
      string_keyed = Map.new(attrs, fn {key, value} -> {Atom.to_string(key), value} end)
      assert Row.start_changeset(Map.put(string_keyed, "caller", "person")).valid?

      for caller <- ["", "any"] do
        changeset = Row.start_changeset(Map.put(string_keyed, "caller", caller))
        refute changeset.valid?, inspect(caller)
        assert {"names no caller", _} = changeset.errors[:caller]
      end
    end

    test "requires id" do
      attrs = %{
        reference: ~s({"local": "./test.wasm"}),
        user_id: "user_abc",
        athanor_id: @athanor,
        started_at: DateTime.utc_now(),
        status: "running",
        function: "api#run"
      }

      changeset = Row.start_changeset(attrs)
      refute changeset.valid?
      assert {:id, _} = hd(changeset.errors)
    end

    test "requires the root of the run's tree" do
      attrs = %{
        id: "exec_test123",
        reference: ~s({"local": "./test.wasm"}),
        user_id: "user_abc",
        athanor_id: @athanor,
        started_at: DateTime.utc_now(),
        status: "running",
        function: "api#run"
      }

      changeset = Row.start_changeset(attrs)
      refute changeset.valid?
      assert [root_execution_id: _] = changeset.errors
    end

    test "requires reference" do
      attrs = %{
        id: "exec_test123",
        root_execution_id: "exec_test123",
        user_id: "user_abc",
        athanor_id: @athanor,
        started_at: DateTime.utc_now(),
        status: "running",
        function: "api#run"
      }

      changeset = Row.start_changeset(attrs)
      refute changeset.valid?
      assert {:reference, _} = hd(changeset.errors)
    end

    test "validates status inclusion" do
      attrs = %{
        id: "exec_test123",
        root_execution_id: "exec_test123",
        reference: ~s({"local": "./test.wasm"}),
        user_id: "user_abc",
        athanor_id: @athanor,
        started_at: DateTime.utc_now(),
        status: "invalid_status",
        function: "api#run"
      }

      changeset = Row.start_changeset(attrs)
      refute changeset.valid?
      assert {:status, _} = hd(changeset.errors)
    end

    test "validates kind inclusion" do
      attrs = %{
        id: "exec_test123",
        root_execution_id: "exec_test123",
        reference: ~s({"local": "./test.wasm"}),
        user_id: "user_abc",
        athanor_id: @athanor,
        started_at: DateTime.utc_now(),
        status: "running",
        kind: "component"
      }

      changeset = Row.start_changeset(attrs)
      refute changeset.valid?
      assert [kind: _] = changeset.errors
    end

    test "accepts optional fields" do
      attrs = %{
        id: "exec_test123",
        root_execution_id: "exec_test123",
        reference: ~s({"local": "./test.wasm"}),
        user_id: "user_abc",
        athanor_id: @athanor,
        started_at: DateTime.utc_now(),
        status: "running",
        function: "api#run",
        component_digest: "sha256:abc123",
        input_hash: "def456"
      }

      changeset = Row.start_changeset(attrs)
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :function) == "api#run"
      assert Ecto.Changeset.get_field(changeset, :component_digest) == "sha256:abc123"
    end
  end

  describe "the admitting call" do
    test "a start keeps the call id of the admission it was started under" do
      Arca.Test.Actor.athanor!()
      actor = Arca.Test.Actor.local()
      id = "exec_call_#{System.unique_integer([:positive])}"

      {:ok, _row} =
        Arca.Test.Writers.record_start(%{
          id: id,
          reference: "r:local.call:1.0.0",
          user_id: "user_test",
          athanor_id: @athanor,
          started_at: DateTime.utc_now(),
          status: "running",
          function: "api#run",
          call_id: "call_admitting"
        })

      assert :call_id in Execution.start_fields()
      assert %{call_id: "call_admitting"} = Execution.get_tenant(actor, id)
    end
  end

  describe "the origin" do
    defp admit_origin(attrs) do
      Execution.admit(
        Map.merge(
          %{
            id: "exec_origin_#{System.unique_integer([:positive])}",
            reference: "r:local.test:1.0.0",
            user_id: "user_test",
            athanor_id: @athanor,
            function: "api#run"
          },
          attrs
        )
        |> then(&Map.put_new(&1, :root_execution_id, &1[:parent_execution_id])),
        grant: Arca.Test.Actor.grant(@athanor),
        verify: &Arca.Test.Actor.admits/1
      )
    end

    test "a root records the origin its caller names, and one naming none is refused" do
      assert {:ok, %{execution: root}} = admit_origin(%{origin: :programmatic})
      assert root.origin == "programmatic"
      assert Arca.Repo.get!(Row, root.id).origin == "programmatic"

      # No default stands in for the admission path: nothing is written.
      bare = "exec_origin_bare_#{System.unique_integer([:positive])}"
      assert {:error, :no_origin} = admit_origin(%{id: bare})
      assert {:error, :no_origin} = admit_origin(%{id: bare, origin: nil})
      assert is_nil(Arca.Repo.get(Row, bare))
      refute Arca.Repo.get_by(Arca.Schemas.ExecutionAttempt, execution_id: bare)

      assert {:error, {:invalid, %{origin: _}}} = admit_origin(%{origin: "batch"})
    end

    test "a child of a parent that records no origin is refused, with nothing written" do
      {:ok, %{execution: parent}} = admit_origin(%{origin: :webhook})

      # Past every writer's guard, as a hand edit or a restored row reaches it.
      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(e in Row, where: e.id == ^parent.id),
          set: [origin: nil]
        )

      id = "exec_origin_orphan_#{System.unique_integer([:positive])}"

      for named <- [nil, :interactive] do
        assert {:error, :no_origin} =
                 admit_origin(%{
                   id: id,
                   parent_execution_id: parent.id,
                   root_execution_id: parent.id,
                   origin: named
                 })
      end

      assert is_nil(Arca.Repo.get(Row, id))
    end

    test "a child carries its parent's origin, and one naming another is refused" do
      {:ok, %{execution: parent}} = admit_origin(%{origin: "schedule"})

      assert {:ok, %{execution: child}} =
               admit_origin(%{parent_execution_id: parent.id, root_execution_id: parent.id})

      assert child.origin == "schedule"

      assert {:ok, %{execution: named}} =
               admit_origin(%{
                 parent_execution_id: parent.id,
                 root_execution_id: parent.id,
                 origin: :schedule
               })

      assert named.origin == "schedule"
      id = "exec_origin_other_#{System.unique_integer([:positive])}"

      assert {:error, :origin_mismatch} =
               admit_origin(%{
                 id: id,
                 parent_execution_id: parent.id,
                 root_execution_id: parent.id,
                 origin: :interactive
               })

      assert is_nil(Arca.Repo.get(Row, id))
    end
  end

  describe "complete_changeset/2" do
    test "creates valid changeset for completion" do
      execution = %Row{
        id: "exec_test123",
        reference: ~s({"local": "./test.wasm"}),
        user_id: "user_abc",
        athanor_id: @athanor,
        started_at: DateTime.utc_now(),
        status: "running"
      }

      attrs = %{
        completed_at: DateTime.utc_now(),
        duration_ms: 150,
        status: "completed"
      }

      changeset = Row.complete_changeset(execution, attrs)
      assert changeset.valid?
    end

    test "accepts error_message for failed status" do
      execution = %Row{
        id: "exec_test123",
        reference: ~s({"local": "./test.wasm"}),
        user_id: "user_abc",
        athanor_id: @athanor,
        started_at: DateTime.utc_now(),
        status: "running"
      }

      attrs = %{
        completed_at: DateTime.utc_now(),
        duration_ms: 50,
        status: "failed",
        error_message: "Component crashed"
      }

      changeset = Row.complete_changeset(execution, attrs)
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :error_message) == "Component crashed"
    end

    test "keeps a failed error's refusal class, one of the refusal table's alone" do
      execution = %Row{id: "exec_test123", status: "running"}
      attrs = %{completed_at: DateTime.utc_now(), duration_ms: 5, status: "failed"}

      for class <- Prima.Refusal.classes() do
        changeset =
          Row.complete_changeset(
            execution,
            Map.merge(attrs, %{error_message: "x", error_class: Atom.to_string(class)})
          )

        assert changeset.valid?, "#{class}"
      end

      changeset = Row.complete_changeset(execution, Map.put(attrs, :error_class, "bogus"))
      refute changeset.valid?
      assert {:error_class, _} = hd(changeset.errors)
    end

    test "validates status for completion" do
      execution = %Row{id: "exec_test123", status: "running"}

      # Invalid status for completion
      attrs = %{
        completed_at: DateTime.utc_now(),
        duration_ms: 100,
        status: "invalid_status"
      }

      changeset = Row.complete_changeset(execution, attrs)
      refute changeset.valid?
      assert {:status, _} = hd(changeset.errors)
    end
  end

  describe "child_by_key/3" do
    defp start!(attrs) do
      {:ok, row} =
        Arca.Test.Writers.record_start(
          Map.merge(
            %{
              reference: "r:local.child:1.0.0",
              user_id: "user_test",
              athanor_id: @athanor,
              started_at: DateTime.utc_now(),
              status: "running",
              function: "api#run"
            },
            attrs
          )
        )

      row
    end

    test "answers the child admitted under a key for its parent, in the caller's athanor" do
      Arca.Test.Actor.athanor!()
      actor = Arca.Test.Actor.local()
      parent = start!(%{id: "exec_p_#{System.unique_integer([:positive])}"})

      child =
        start!(%{
          id: "exec_c_#{System.unique_integer([:positive])}",
          parent_execution_id: parent.id,
          child_key: "ck_one"
        })

      assert {:ok, %{id: id}} =
               Execution.child_by_key(actor, parent.id, "ck_one")

      assert id == child.id
      assert :none = Execution.child_by_key(actor, parent.id, "ck_two")
      assert :none = Execution.child_by_key(actor, child.id, "ck_one")

      other = %{actor | athanor_id: "ath_other"}
      assert :none = Execution.child_by_key(other, parent.id, "ck_one")
    end

    test "one key admits one child per parent; the same key elsewhere is another child" do
      parent = admitted!(%{id: "exec_p_#{System.unique_integer([:positive])}"})
      sibling = admitted!(%{id: "exec_p_#{System.unique_integer([:positive])}"})

      _first =
        start!(%{
          id: "exec_c_#{System.unique_integer([:positive])}",
          parent_execution_id: parent.id,
          child_key: "ck_dup"
        })

      duplicate = "exec_c_#{System.unique_integer([:positive])}"

      assert {:error, :duplicate_child_key} =
               admit_child(%{id: duplicate, parent_execution_id: parent.id, child_key: "ck_dup"})

      refute Arca.Repo.get(Row, duplicate)

      assert {:ok, %{execution: %{child_key: "ck_dup"}}} =
               admit_child(%{
                 id: "exec_c_#{System.unique_integer([:positive])}",
                 parent_execution_id: sibling.id,
                 child_key: "ck_dup"
               })

      # Roots carry no key, and two of them never collide.
      assert %{child_key: nil} =
               start!(%{id: "exec_r_#{System.unique_integer([:positive])}"})

      assert %{child_key: nil} =
               start!(%{id: "exec_r_#{System.unique_integer([:positive])}"})
    end

    test "a root is its own tree's root, and a child naming no root is refused, writing nothing" do
      parent = admitted!(%{id: "exec_p_#{System.unique_integer([:positive])}"})
      assert Arca.Repo.get!(Row, parent.id).root_execution_id == parent.id

      orphan = "exec_c_#{System.unique_integer([:positive])}"

      assert {:error, {:invalid, %{root_execution_id: _}}} =
               Execution.admit(
                 %{
                   id: orphan,
                   reference: "r:local.child:1.0.0",
                   user_id: "user_test",
                   athanor_id: @athanor,
                   function: "api#run",
                   parent_execution_id: parent.id,
                   child_key: "ck_rootless"
                 },
                 Arca.Test.Actor.standing(@athanor)
               )

      refute Arca.Repo.get(Row, orphan)
    end

    test "a malformed key, or a key without a parent, is refused before any write" do
      parent = admitted!(%{id: "exec_p_#{System.unique_integer([:positive])}"})
      malformed = "exec_c_#{System.unique_integer([:positive])}"

      assert {:error, {:invalid, errors}} =
               admit_child(%{id: malformed, parent_execution_id: parent.id, child_key: "no key"})

      assert Map.has_key?(errors, :child_key)
      refute Arca.Repo.get(Row, malformed)

      orphan = "exec_c_#{System.unique_integer([:positive])}"

      assert {:error, {:invalid, errors}} =
               admit_child(%{id: orphan, origin: :programmatic, child_key: "ck_orphan"})

      assert Map.has_key?(errors, :parent_execution_id)
      refute Arca.Repo.get(Row, orphan)
    end

    # A root admitted with an attempt under the athanor's grant: a child
    # admitted under it inherits that stamp.
    defp admitted!(attrs) do
      {:ok, %{execution: row}} =
        admit_child(Map.merge(%{origin: :programmatic}, attrs))

      row
    end

    defp admit_child(attrs) do
      Execution.admit(
        Map.merge(
          %{
            reference: "r:local.child:1.0.0",
            user_id: "user_test",
            athanor_id: @athanor,
            function: "api#run"
          },
          attrs
        )
        |> then(&Map.put_new(&1, :root_execution_id, &1[:parent_execution_id])),
        Arca.Test.Actor.standing(@athanor)
      )
    end
  end

  describe "a run's end settles its descendants" do
    # A tree admitted as admission writes it: a root with its attempt and
    # reservation, a child under the root's attempt and a grandchild under
    # the child's, each child holding a charge on the root's reservation.
    defp tree! do
      root_id = "exec_root_#{System.unique_integer([:positive])}"
      budget_id = "bgt_#{System.unique_integer([:positive])}"

      {:ok, %{execution: root, attempt: root_attempt}} =
        admit_node(%{id: root_id, origin: :programmatic},
          reservation: %{budget_id: budget_id, cap: 4}
        )

      child = admit_charged!(root, root_attempt.attempt, budget_id)
      grandchild = admit_charged!(child, child.current_attempt, budget_id)

      %{root: root, child: child, grandchild: grandchild, budget_id: budget_id}
    end

    defp admit_node(attrs, opts) do
      Execution.admit(
        Map.merge(
          %{
            reference: "r:local.tree:1.0.0",
            user_id: "user_test",
            athanor_id: @athanor,
            function: "api#run"
          },
          attrs
        ),
        Keyword.merge(Arca.Test.Actor.standing(@athanor), opts)
      )
    end

    # A child of `parent`, held by its charge on the root's reservation as
    # a dispatch takes one: the row first, then the admission that stamps
    # it admitted.
    defp admit_charged!(parent, parent_attempt, budget_id) do
      id = "exec_node_#{System.unique_integer([:positive])}"
      charge_id = "chg_#{System.unique_integer([:positive])}"
      actor = Arca.Test.Actor.local()

      :ok =
        Arca.BudgetReservations.charge(
          actor,
          budget_id,
          %{id: charge_id, attempt: parent_attempt, generation: 0, holder_execution_id: id},
          1
        )

      {:ok, %{execution: row}} =
        admit_node(
          %{
            id: id,
            parent_execution_id: parent.id,
            root_execution_id: parent.root_execution_id
          },
          parent_attempt: parent_attempt,
          charge: %{reservation_id: budget_id, id: charge_id}
        )

      row
    end

    # What the end leaves of a node: its row's status and error, its
    # attempt's state and outcome, and its terminal events.
    defp node_state(id) do
      row = Arca.Repo.get!(Row, id)

      attempt =
        Arca.Repo.one!(
          Ecto.Query.from(a in Arca.Schemas.ExecutionAttempt,
            where: a.attempt == ^row.current_attempt
          )
        )

      {:ok, events} = Arca.ExecutionEvents.since(Arca.Test.Actor.local(), id, 0)

      %{
        status: row.status,
        error: row.error_message,
        class: row.error_class,
        attempt: {attempt.state, attempt.outcome},
        terminal:
          for(%{type: type} <- events, type in Arca.ExecutionEvents.terminal_types(), do: type)
      }
    end

    defp settled_node,
      do: %{
        status: "failed",
        error: "Parent execution ended",
        class: "cancelled",
        attempt: {"failed", "error"},
        terminal: ["execution.failed"]
      }

    defp charges(budget_id) do
      {:ok, rows} = Arca.BudgetReservations.charges(Arca.Test.Actor.local(), budget_id)
      rows
    end

    defp charged(budget_id),
      do: Arca.BudgetReservations.lookup(Arca.Test.Actor.local(), budget_id).charged

    # The reservation as it stands, whole: its count and every charge row
    # on it, by holder, with its size and whether admission stamped it.
    defp reservation_state(budget_id) do
      %{
        charged: charged(budget_id),
        charges:
          budget_id
          |> charges()
          |> Enum.map(
            &%{holder: &1.holder_execution_id, n: &1.n, admitted: !is_nil(&1.admitted_at)}
          )
          |> Enum.sort_by(& &1.holder)
      }
    end

    defp assert_settled(tree, settled) do
      assert Enum.map(settled, & &1.id) == [tree.child.id, tree.grandchild.id]
      assert node_state(tree.child.id) == settled_node()
      assert node_state(tree.grandchild.id) == settled_node()

      assert Enum.map(settled, &length(&1.charges)) == [1, 1]
      assert Enum.all?(settled, &(hd(&1.charges).reservation_id == tree.budget_id))
      assert charges(tree.budget_id) == []
      assert charged(tree.budget_id) == 0
    end

    test "a completion fails every open descendant and gives back its charge in its write" do
      Arca.Test.Actor.athanor!()
      tree = tree!()
      assert length(charges(tree.budget_id)) == 2
      assert charged(tree.budget_id) == 2

      assert {:ok, %{status: "completed", settled: settled}} =
               Execution.record_end(
                 Arca.Test.Actor.local(),
                 tree.root.id,
                 "completed",
                 %{completed_at: DateTime.utc_now(), duration_ms: 5},
                 tree.root.current_attempt,
                 Arca.Test.Actor.stored()
               )

      assert_settled(tree, settled)
    end

    test "a cancel fails every open descendant and gives back its charge in its write" do
      Arca.Test.Actor.athanor!()
      tree = tree!()

      assert {:ok, %{status: "cancelled", settled: settled}} =
               Execution.record_end(
                 Arca.Test.Actor.local(),
                 tree.root.id,
                 "cancelled",
                 %{completed_at: DateTime.utc_now(), duration_ms: 5},
                 tree.root.current_attempt,
                 Arca.Test.Actor.stored()
               )

      assert_settled(tree, settled)
    end

    test "a run with nothing open under it settles nothing, and so does an id no row has" do
      Arca.Test.Actor.athanor!()

      {:ok, %{execution: root}} =
        admit_node(
          %{id: "exec_root_#{System.unique_integer([:positive])}", origin: :programmatic},
          reservation: %{budget_id: "bgt_#{System.unique_integer([:positive])}", cap: 4}
        )

      assert {:ok, %{status: "completed", settled: []}} =
               Execution.record_end(
                 Arca.Test.Actor.local(),
                 root.id,
                 "completed",
                 %{completed_at: DateTime.utc_now(), duration_ms: 5},
                 root.current_attempt,
                 Arca.Test.Actor.stored()
               )

      assert {:ok, []} =
               Arca.Repo.transaction(fn ->
                 Execution.settle_descendants!(Arca.Test.Actor.local(), "exec_no_such_parent")
               end)
    end

    test "an end whose settlement the store cannot complete ends nothing: the run and its " <>
           "descendants stand, with their charges" do
      Arca.Test.Actor.athanor!()
      tree = tree!()
      before = Enum.map([tree.root.id, tree.child.id, tree.grandchild.id], &node_state/1)

      # Rolled back with the sandbox; renamed back before the rows are read.
      Arca.Repo.query!("ALTER TABLE budget_charges RENAME TO budget_charges_unreadable")

      assert {:error, _unreadable} =
               Execution.record_end(
                 Arca.Test.Actor.local(),
                 tree.root.id,
                 "cancelled",
                 %{completed_at: DateTime.utc_now(), duration_ms: 5},
                 tree.root.current_attempt,
                 Arca.Test.Actor.stored()
               )

      Arca.Repo.query!("ALTER TABLE budget_charges_unreadable RENAME TO budget_charges")

      assert Enum.map([tree.root.id, tree.child.id, tree.grandchild.id], &node_state/1) == before

      assert Enum.map(charges(tree.budget_id), & &1.holder_execution_id) |> Enum.sort() ==
               Enum.sort([tree.child.id, tree.grandchild.id])

      assert charged(tree.budget_id) == 2
    end

    test "a lapse fails every open descendant and gives back its charge in its write" do
      Arca.Test.Actor.athanor!()
      tree = tree!()

      lease =
        Arca.Repo.one!(
          Ecto.Query.from(a in Arca.Schemas.ExecutionAttempt,
            where: a.attempt == ^tree.root.current_attempt,
            select: a.lease_until
          )
        )

      assert {1, seq, [], settled} =
               Execution.mark_failed_if_running(
                 tree.root.id,
                 %{completed_at: DateTime.utc_now(), duration_ms: 5, error_message: "lapsed"},
                 Arca.Test.Actor.stored()
                 |> Keyword.put(:attempt, tree.root.current_attempt)
                 |> Keyword.put(:lease_until, lease)
               )

      assert is_integer(seq)
      assert_settled(tree, settled)
    end

    test "a child's end settles its own descendants and leaves its parent and siblings" do
      Arca.Test.Actor.athanor!()
      tree = tree!()
      sibling = admit_charged!(tree.root, tree.root.current_attempt, tree.budget_id)

      assert {:ok, %{status: "failed", settled: [settled]}} =
               Execution.record_end(
                 Arca.Test.Actor.local(),
                 tree.child.id,
                 "failed",
                 %{completed_at: DateTime.utc_now(), duration_ms: 5, error_message: "boom"},
                 tree.child.current_attempt,
                 Arca.Test.Actor.stored()
               )

      assert settled.id == tree.grandchild.id
      assert node_state(tree.grandchild.id) == settled_node()
      assert %{status: "running"} = node_state(tree.root.id)
      assert %{status: "running"} = node_state(sibling.id)

      # The ended child's own charge is its attempt's to give back; the
      # sibling's stands.
      holders = tree.budget_id |> charges() |> Enum.map(& &1.holder_execution_id) |> Enum.sort()
      assert holders == Enum.sort([tree.child.id, sibling.id])
      assert charged(tree.budget_id) == 2
    end

    test "a descendant that ended first, and a row of another athanor naming the parent, stand" do
      Arca.Test.Actor.athanor!()
      tree = tree!()

      {:ok, _} =
        Execution.record_end(
          Arca.Test.Actor.local(),
          tree.grandchild.id,
          "completed",
          %{completed_at: DateTime.utc_now(), duration_ms: 5},
          tree.grandchild.current_attempt,
          Arca.Test.Actor.stored()
        )

      foreign = "exec_foreign_#{System.unique_integer([:positive])}"

      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: foreign,
          reference: "r:local.child:1.0.0",
          user_id: "user_test",
          athanor_id: "ath_other",
          started_at: DateTime.utc_now(),
          status: "running",
          function: "api#run",
          parent_execution_id: tree.root.id
        })

      assert {:ok, %{settled: settled}} =
               Execution.record_end(
                 Arca.Test.Actor.local(),
                 tree.root.id,
                 "cancelled",
                 %{completed_at: DateTime.utc_now(), duration_ms: 5},
                 tree.root.current_attempt,
                 Arca.Test.Actor.stored()
               )

      assert Enum.map(settled, & &1.id) == [tree.child.id]
      assert %{status: "completed", attempt: {"completed", "ok"}} = node_state(tree.grandchild.id)
      assert Arca.Repo.get!(Row, foreign).status == "running"
    end

    test "a grandchild admitted before its grandparent's end is settled with it" do
      Arca.Test.Actor.athanor!()
      tree = tree!()
      late = admit_charged!(tree.grandchild, tree.grandchild.current_attempt, tree.budget_id)

      assert {:ok, %{settled: settled}} =
               Execution.record_end(
                 Arca.Test.Actor.local(),
                 tree.root.id,
                 "cancelled",
                 %{completed_at: DateTime.utc_now(), duration_ms: 5},
                 tree.root.current_attempt,
                 Arca.Test.Actor.stored()
               )

      assert Enum.map(settled, & &1.id) == [tree.child.id, tree.grandchild.id, late.id]
      assert node_state(late.id) == settled_node()
      assert Enum.map(settled, &length(&1.charges)) == [1, 1, 1]
      assert reservation_state(tree.budget_id) == %{charged: 0, charges: []}
    end

    test "a grandchild admitted after its grandparent's end is refused, writing nothing" do
      Arca.Test.Actor.athanor!()
      tree = tree!()
      late = "exec_late_#{System.unique_integer([:positive])}"
      late_charge = "chg_#{System.unique_integer([:positive])}"

      :ok =
        Arca.BudgetReservations.charge(
          Arca.Test.Actor.local(),
          tree.budget_id,
          %{
            id: late_charge,
            attempt: tree.grandchild.current_attempt,
            generation: 0,
            holder_execution_id: late
          },
          1
        )

      {:ok, %{settled: settled}} =
        Execution.record_end(
          Arca.Test.Actor.local(),
          tree.root.id,
          "cancelled",
          %{completed_at: DateTime.utc_now(), duration_ms: 5},
          tree.root.current_attempt,
          Arca.Test.Actor.stored()
        )

      assert Enum.map(settled, &{&1.id, length(&1.charges)}) == [
               {tree.child.id, 1},
               {tree.grandchild.id, 1}
             ]

      unadmitted = %{charged: 1, charges: [%{holder: late, n: 1, admitted: false}]}
      assert reservation_state(tree.budget_id) == unadmitted

      assert {:error, :parent_ended} =
               admit_node(
                 %{
                   id: late,
                   parent_execution_id: tree.grandchild.id,
                   root_execution_id: tree.root.id
                 },
                 parent_attempt: tree.grandchild.current_attempt,
                 charge: %{reservation_id: tree.budget_id, id: late_charge}
               )

      refute Arca.Repo.get(Row, late)

      # The refused admission's charge stays held until its caller gives it
      # back, as a dispatch does after a refusal.
      assert reservation_state(tree.budget_id) == unadmitted

      assert :ok =
               Arca.BudgetReservations.release(
                 Arca.Test.Actor.local(),
                 tree.budget_id,
                 late_charge
               )

      assert reservation_state(tree.budget_id) == %{charged: 0, charges: []}
    end
  end

  describe "mark_failed_if_running/2" do
    test "marks running execution as failed" do
      id = "exec_mark_#{System.unique_integer([:positive])}"
      now = DateTime.utc_now()

      {:ok, _} =
        Execution.admit(
          %{
            id: id,
            root_execution_id: id,
            reference: "r:local.test:1.0.0",
            user_id: "user_test",
            athanor_id: @athanor,
            started_at: now,
            function: "api#run",
            origin: :programmatic
          },
          Arca.Test.Actor.standing(@athanor)
        )

      failure = %{completed_at: now, duration_ms: 500, error_message: "Parent terminated"}

      # A failure names the stamp it retires under; one that names none
      # fails nothing.
      assert {0, nil, [], []} = Execution.mark_failed_if_running(id, failure)

      {count, _, _, []} = Execution.mark_failed_if_running(id, failure, Arca.Test.Actor.stored())

      assert count == 1

      actor = Arca.Test.Actor.platform(user_id: "user_test", athanor_id: @athanor)

      updated = Execution.get_tenant(actor, id)
      assert updated.status == "failed"
      assert updated.error_message == "Parent terminated"
    end

    test "does not overwrite already-completed execution" do
      id = "exec_mark_#{System.unique_integer([:positive])}"
      now = DateTime.utc_now()

      {:ok, _} =
        Arca.Test.Writers.record_start(%{
          id: id,
          reference: "r:local.test:1.0.0",
          user_id: "user_test",
          athanor_id: @athanor,
          started_at: now,
          status: "running",
          function: "api#run"
        })

      # Complete it first
      actor = %Prima.Actor{
        athanor_id: @athanor,
        user_id: "user_test",
        authenticated: true,
        scope: :athanor,
        system: false
      }

      {:ok, _} =
        Arca.Test.Writers.record_complete(
          actor,
          id,
          %{completed_at: now, duration_ms: 100, status: "completed"},
          Arca.Test.Actor.standing(@athanor)
        )

      # Try to mark as failed — should be a no-op
      {count, _, _, _} =
        Execution.mark_failed_if_running(
          id,
          %{
            completed_at: now,
            duration_ms: 500,
            error_message: "Parent terminated"
          },
          Arca.Test.Actor.stored()
        )

      assert count == 0

      updated = Execution.get_tenant(actor, id)
      assert updated.status == "completed"
    end
  end

  describe "list_stale_running/2 over attempts" do
    defp running!(lease_until, opts \\ []) do
      id = "exec_lease_#{System.unique_integer([:positive])}"

      {:ok, %{attempt: attempt}} =
        Execution.admit(
          %{
            id: id,
            root_execution_id: id,
            reference: "r:local.test:1.0.0",
            user_id: "user_test",
            athanor_id: @athanor,
            function: "api#run",
            origin: :programmatic
          },
          attempt: Keyword.get(opts, :attempt),
          boot_id: "node@test",
          lease_until: lease_until,
          grant: Arca.Test.Actor.grant(@athanor),
          verify: &Arca.Test.Actor.admits/1
        )

      {id, attempt.attempt}
    end

    test "returns running executions whose lease has lapsed, with the attempt beside the row" do
      {id, attempt} = running!(DateTime.add(DateTime.utc_now(), -60, :second))
      [stale] = Enum.filter(Execution.list_stale_running(DateTime.utc_now()), &(&1.id == id))
      assert stale.attempt == attempt
      assert stale.boot_id == "node@test"
      assert %DateTime{} = stale.lease_until
    end

    test "leaves a running execution whose lease still holds" do
      {id, _} = running!(DateTime.add(DateTime.utc_now(), 120, :second))
      stale_ids = Execution.list_stale_running(DateTime.utc_now()) |> Enum.map(& &1.id)
      refute id in stale_ids
    end

    test "the sweep is fenced on what it observed: a renewal in between wins" do
      lapsed = DateTime.add(DateTime.utc_now(), -60, :second)
      {id, live} = running!(lapsed, attempt: "att_live")

      [observed] = Enum.filter(Execution.list_stale_running(DateTime.utc_now()), &(&1.id == id))
      assert observed.attempt == live

      renewed_until = DateTime.add(DateTime.utc_now(), 180, :second)

      assert {:ok, ^renewed_until} =
               Arca.ExecutionAttempts.renew(live, renewed_until, Arca.Test.Actor.stored())

      assert {0, _, _, []} =
               Execution.mark_failed_if_running(
                 id,
                 %{completed_at: DateTime.utc_now(), duration_ms: 1, error_message: "stale"},
                 attempt: observed.attempt,
                 lease_until: observed.lease_until,
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1
               )

      # A stale attempt can neither renew nor finish the row…
      assert :lost =
               Arca.ExecutionAttempts.renew("att_stale", renewed_until, Arca.Test.Actor.stored())

      assert {:error, :not_running} =
               Execution.record_end(
                 Arca.Test.Actor.local(),
                 id,
                 "completed",
                 %{completed_at: DateTime.utc_now(), duration_ms: 1},
                 "att_stale",
                 Arca.Test.Actor.stored()
               )

      # …and the live one still can, closing its attempt with the row.
      assert {:ok, _} =
               Execution.record_end(
                 Arca.Test.Actor.local(),
                 id,
                 "completed",
                 %{completed_at: DateTime.utc_now(), duration_ms: 1},
                 live,
                 Arca.Test.Actor.stored()
               )

      assert %{state: "completed", outcome: "ok"} =
               Arca.ExecutionAttempts.get(Prima.Actor.in_athanor(@athanor), live)
    end

    test "a renewed lease takes an execution out of the sweep" do
      {id, attempt} = running!(DateTime.add(DateTime.utc_now(), -60, :second))

      assert {:ok, _} =
               Arca.ExecutionAttempts.renew(
                 attempt,
                 DateTime.add(DateTime.utc_now(), 180, :second),
                 Arca.Test.Actor.stored()
               )

      stale_ids = Execution.list_stale_running(DateTime.utc_now()) |> Enum.map(& &1.id)
      refute id in stale_ids

      # A finished execution is not renewed.
      {:ok, _} =
        Execution.record_end(
          Arca.Test.Actor.local(),
          id,
          "completed",
          %{completed_at: DateTime.utc_now(), duration_ms: 1},
          attempt,
          Arca.Test.Actor.stored()
        )

      assert :lost =
               Arca.ExecutionAttempts.renew(
                 attempt,
                 DateTime.add(DateTime.utc_now(), 180, :second),
                 Arca.Test.Actor.stored()
               )
    end

    test "a sweep fails the lapsed attempt's row and retires the attempt" do
      lapsed = DateTime.add(DateTime.utc_now(), -60, :second)
      {id, attempt} = running!(lapsed)
      [observed] = Enum.filter(Execution.list_stale_running(DateTime.utc_now()), &(&1.id == id))

      assert {1, _, _, []} =
               Execution.mark_failed_if_running(
                 id,
                 %{completed_at: DateTime.utc_now(), duration_ms: 1, error_message: "stale"},
                 attempt: observed.attempt,
                 lease_until: observed.lease_until,
                 grant: :stored,
                 verify: &Arca.Test.Actor.admits/1
               )

      assert %{state: "lapsed", outcome: "uncertain"} =
               Arca.ExecutionAttempts.get(Prima.Actor.in_athanor(@athanor), attempt)

      assert Arca.Repo.get!(Row, id).status == "failed"
    end

    test "respects limit parameter" do
      for _ <- 1..3, do: running!(DateTime.add(DateTime.utc_now(), -60, :second))
      assert length(Execution.list_stale_running(DateTime.utc_now(), 1)) == 1
    end
  end

  describe "root_consent/2" do
    test "answers the consent revision a root was admitted at, in the caller's athanor alone" do
      Arca.Test.Actor.athanor!("ath_other")
      id = "exec_rooted_#{System.unique_integer([:positive])}"

      {:ok, _row} =
        Arca.Test.Writers.record_start(%{
          id: id,
          root_execution_id: id,
          reference: "r:local.rooted:1.0.0",
          user_id: "user_test",
          athanor_id: @athanor,
          started_at: DateTime.utc_now(),
          status: "running",
          function: "api#run",
          profile_id: "prof_rooted",
          consent_id: "consent-rooted-1"
        })

      assert Execution.root_consent(Arca.Test.Actor.local(), id) == {:ok, "consent-rooted-1"}

      assert Execution.root_consent(Arca.Test.Actor.local(athanor_id: "ath_other"), id) ==
               {:error, :not_found}

      assert Execution.root_consent(Arca.Test.Actor.local(), "exec_nobody") ==
               {:error, :not_found}
    end
  end

  describe "list_by_profile/3" do
    defp profile_row(attrs) do
      id = "exec_by_profile_#{System.unique_integer([:positive])}"

      {:ok, row} =
        Arca.Test.Writers.record_start(
          Map.merge(
            %{
              id: id,
              root_execution_id: id,
              reference: "r:local.usage:1.0.0",
              user_id: "user_test",
              athanor_id: @athanor,
              started_at: DateTime.utc_now(),
              status: "running",
              function: "api#run"
            },
            attrs
          )
        )

      row
    end

    test "answers the runs the profile rooted, newest first, with origin, root and time" do
      profile_id = "prof_usage_#{System.unique_integer([:positive])}"
      earlier = DateTime.add(DateTime.utc_now(), -60, :second)

      first =
        profile_row(%{profile_id: profile_id, origin: "interactive", started_at: earlier})

      second = profile_row(%{profile_id: profile_id, origin: "schedule", schedule_id: "sch_1"})

      # A child walks its root's authority and carries no profile of its own.
      _child =
        profile_row(%{
          parent_execution_id: second.id,
          root_execution_id: second.id,
          origin: "schedule"
        })

      _other_profile = profile_row(%{profile_id: profile_id <> "_other", origin: "webhook"})

      assert {:ok, [newest, oldest]} =
               Execution.list_by_profile(Arca.Test.Actor.local(), profile_id, 20)

      assert %{id: id, root_execution_id: id, origin: "schedule", schedule_id: "sch_1"} = newest
      assert id == second.id
      assert %{id: id, origin: "interactive", kind: "reagent", status: "running"} = oldest
      assert id == first.id
      assert DateTime.compare(oldest.started_at, earlier) == :eq
      assert is_nil(oldest.completed_at)
    end

    test "is bounded by its limit, keeping the newest" do
      profile_id = "prof_usage_#{System.unique_integer([:positive])}"

      _older =
        profile_row(%{
          profile_id: profile_id,
          origin: "programmatic",
          started_at: DateTime.add(DateTime.utc_now(), -60, :second)
        })

      newer = profile_row(%{profile_id: profile_id, origin: "programmatic"})

      assert {:ok, [only]} = Execution.list_by_profile(Arca.Test.Actor.local(), profile_id, 1)
      assert only.id == newer.id
    end

    test "never crosses athanors: another athanor's rows under the same id are not read" do
      Arca.Test.Actor.athanor!("ath_other")
      profile_id = "prof_usage_#{System.unique_integer([:positive])}"
      mine = profile_row(%{profile_id: profile_id, origin: "interactive"})
      theirs = profile_row(%{profile_id: profile_id, origin: "webhook", athanor_id: "ath_other"})

      assert {:ok, [%{id: id}]} =
               Execution.list_by_profile(Arca.Test.Actor.local(), profile_id, 20)

      assert id == mine.id

      assert {:ok, [%{id: id}]} =
               Execution.list_by_profile(Arca.Test.Actor.in_athanor("ath_other"), profile_id, 20)

      assert id == theirs.id

      # A platform-scope actor reads the one athanor it carries, never all.
      assert {:ok, [%{id: id}]} =
               Execution.list_by_profile(
                 Arca.Test.Actor.platform(athanor_id: @athanor),
                 profile_id,
                 20
               )

      assert id == mine.id
    end

    test "a profile with no runs is an empty answer, and an actor with no athanor is refused" do
      assert {:ok, []} =
               Execution.list_by_profile(Arca.Test.Actor.local(), "prof_usage_none", 20)

      for athanor_id <- [nil, ""] do
        assert {:error, :no_athanor} =
                 Execution.list_by_profile(
                   Arca.Test.Actor.local(athanor_id: athanor_id),
                   "prof_usage_none",
                   20
                 )
      end

      assert {:error, :no_athanor} =
               Execution.list_by_profile(Arca.Test.Actor.platform(), "prof_usage_none", 20)
    end
  end

  describe "an admission for a schedule's occurrence" do
    test "a claimant whose claim a recoverer took over starts nothing: refused, nothing written" do
      actor = Arca.Test.Actor.local()

      {:ok, schedule} =
        Arca.CronSchedule.create(actor, %{
          user_id: actor.user_id,
          athanor_id: @athanor,
          name: "start-claimant-#{System.unique_integer([:positive])}",
          cron_expression: "0 * * * *",
          reference: "r:local.test:1.0.0",
          resolved_reference: "r:local.test:1.0.0",
          profile_id: "prof_test",
          cap: 1_000
        })

      past = DateTime.add(DateTime.utc_now(), -60, :second)

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(s in Arca.Schemas.CronSchedule, where: s.id == ^schedule.id),
          set: [next_run_at: past]
        )

      # This boot claims the occurrence; a recoverer takes it over.
      next = DateTime.add(DateTime.utc_now(), 300, :second)

      {:ok, occurrence} =
        Arca.ScheduleOccurrences.claim(%{schedule | next_run_at: past}, Prima.Boot.id(), %{
          next_after: fn _instant -> {:ok, next} end,
          missed_bound_ms: :timer.hours(1)
        })

      assert :ok =
               Arca.ScheduleOccurrences.recover(
                 actor,
                 occurrence.id,
                 Prima.Boot.id(),
                 "boot-recoverer"
               )

      # The original claimant's slow admission starts nothing.
      execution_id = Prima.UUID7.execution_id()

      assert {:error, :occurrence_not_claimed} =
               Execution.admit(
                 %{
                   id: execution_id,
                   root_execution_id: execution_id,
                   reference: "r:local.test:1.0.0",
                   user_id: actor.user_id,
                   athanor_id: @athanor,
                   function: "api#run",
                   schedule_id: schedule.id,
                   origin: :schedule
                 },
                 occurrence_id: occurrence.id,
                 grant: Arca.Test.Actor.grant(@athanor),
                 verify: &Arca.Test.Actor.admits/1
               )

      assert Arca.Repo.get(Row, execution_id) == nil

      assert [] =
               Arca.Repo.all(
                 Ecto.Query.from(a in Arca.Schemas.ExecutionAttempt,
                   where: a.execution_id == ^execution_id
                 )
               )

      assert [] =
               Arca.Repo.all(
                 Ecto.Query.from(e in "execution_events",
                   where: e.execution_id == ^execution_id,
                   select: e.id
                 )
               )

      assert {:ok,
              %{state: "claimed", claimed_by: "boot-recoverer", execution_id: nil, attempts: 0}} =
               Arca.ScheduleOccurrences.get(actor, occurrence.id)
    end
  end

  describe "hash_input/1" do
    test "returns consistent hash for same input" do
      input = %{"method" => "GET", "url" => "https://example.com"}

      hash1 = Execution.hash_input(input)
      hash2 = Execution.hash_input(input)

      assert hash1 == hash2
      assert is_binary(hash1)
      # SHA256 hex is 64 chars
      assert String.length(hash1) == 64
    end

    test "returns different hash for different input" do
      input1 = %{"method" => "GET"}
      input2 = %{"method" => "POST"}

      hash1 = Execution.hash_input(input1)
      hash2 = Execution.hash_input(input2)

      refute hash1 == hash2
    end

    test "returns nil for non-map input" do
      assert Execution.hash_input(nil) == nil
      assert Execution.hash_input("string") == nil
      assert Execution.hash_input(123) == nil
    end

    test "returns nil for non-encodable map input" do
      # A map with a PID value cannot be JSON-encoded
      assert Execution.hash_input(%{"pid" => self()}) == nil
    end
  end
end

defmodule Arca.ExecutionTakeoverTest do
  @moduledoc """
  A stale member's admission of a feed's run, in the sequence that makes
  one stale with no clock drift and no edit to the lease row: the member's
  cached standing passes, the admission waits on its athanor's row, the
  member's lease runs out on the cell's clock, a successor takes the slot
  through `Arca.ControlPlane.take/3`, and only then does the admission go
  on. Admission verifies the member's slot in its own transaction, after
  its last lock, so it commits nothing: no execution, no attempt, no
  started occurrence and no `execution.started` event.

  The admission runs on a connection of its own, outside the sandbox. On
  PostgreSQL it really waits, on the athanor's row, which another
  transaction holds locked across the expiry and the takeover. SQLite's
  one write lock would hold the successor's take behind that transaction
  too, so there the takeover commits first and the admission runs while
  this member's cached standing still says it holds the slot: the same
  divergence between the cache and the row. The case works in an athanor
  of its own, whose rows it deletes when it ends.
  """

  # Writes the process-wide standing record and the claimant switch, and
  # holds a row locked across connections; the case restores both.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Arca.Test.Adapter, only: [postgres?: 0]

  alias Arca.{ControlPlane, CronSchedule, ScheduleOccurrences}
  alias Arca.Schemas.{CellLease, ExecutionAttempt, ScheduleOccurrence}
  alias Arca.Schemas.CronSchedule, as: ScheduleRow
  alias Arca.Schemas.Execution, as: Row
  alias Arca.Test.LockWait
  alias Ecto.Adapters.SQL.Sandbox

  # Short enough to run out while the case waits; the setup is done under
  # a long lease, which the member then renews to this.
  @lease_ms 300

  @keys [
    {Arca.ControlPlane, :standing},
    {Arca.ControlPlane, :generation},
    {Arca.ControlPlane, :slot}
  ]

  setup do
    saved = Map.new(@keys, &{&1, :persistent_term.get(&1, :absent)})
    claim = Application.get_env(:arca, :control_plane_claim_enabled)
    athanor = "ath_exec_fence_#{System.unique_integer([:positive])}"
    node = "node-exec-fence-#{System.unique_integer([:positive])}"
    unboxed(fn -> Arca.Test.Actor.ensure_athanor_row(athanor) end)

    on_exit(fn ->
      unboxed(fn ->
        ids = from(e in Row, where: e.athanor_id == ^athanor, select: e.id)

        Arca.Repo.delete_all(
          from(i in "execution_events", where: i.execution_id in subquery(ids))
        )

        Arca.Repo.delete_all(from(a in ExecutionAttempt, where: a.athanor_id == ^athanor))
        Arca.Repo.delete_all(from(e in Row, where: e.athanor_id == ^athanor))
        Arca.Repo.delete_all(from(o in ScheduleOccurrence, where: o.athanor_id == ^athanor))
        Arca.Repo.delete_all(from(s in ScheduleRow, where: s.athanor_id == ^athanor))
        Arca.Repo.delete_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor))
        Arca.Repo.delete_all(from(l in CellLease, where: l.node == ^node))
      end)

      for {key, value} <- saved do
        if value == :absent,
          do: :persistent_term.erase(key),
          else: :persistent_term.put(key, value)
      end

      if is_nil(claim),
        do: Application.delete_env(:arca, :control_plane_claim_enabled),
        else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    # A claimant runs, as a deployment's does, and this member holds its
    # slot under a lease long enough for the case's own setup.
    Application.put_env(:arca, :control_plane_claim_enabled, true)
    {:ok, slot} = unboxed(fn -> ControlPlane.take(node, node <> "#boot_a", 60_000) end)

    {:ok, actor: Arca.Test.Actor.local(athanor_id: athanor), slot: slot}
  end

  test "a feed's admission after ownership loss writes no execution, attempt, started occurrence or event",
       %{actor: actor, slot: slot} do
    athanor = actor.athanor_id
    {feed, occurrence} = unboxed(fn -> claimed_feed!(actor) end)
    grant = unboxed(fn -> Arca.Test.Actor.grant(athanor) end)
    execution_id = Prima.UUID7.execution_id()

    answer =
      stale_write(slot, lock_athanor(athanor), fn ->
        Arca.Execution.admit(
          %{
            id: execution_id,
            root_execution_id: execution_id,
            reference: "r:local.markets:1.0.0",
            user_id: actor.user_id,
            athanor_id: athanor,
            function: "api#run",
            schedule_id: feed.id,
            origin: :schedule
          },
          occurrence_id: occurrence.id,
          grant: grant,
          verify: &Arca.Test.Actor.verify/1
        )
      end)

    assert answer == {:error, :not_owner}

    unboxed(fn ->
      assert Arca.Repo.get(Row, execution_id) == nil
      assert [] = Arca.Repo.all(from(a in ExecutionAttempt, where: a.athanor_id == ^athanor))

      assert [] =
               Arca.Repo.all(
                 from(i in "execution_events", where: i.athanor_id == ^athanor, select: i.id)
               )

      assert {:ok, %{state: "claimed", execution_id: nil, attempts: 0, claimed_by: claimant}} =
               ScheduleOccurrences.get(actor, occurrence.id)

      assert claimant == Prima.Boot.id()
    end)
  end

  # A feed bound and its first occurrence claimed, each under the member's
  # live slot.
  defp claimed_feed!(actor) do
    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => "feed-#{System.unique_integer([:positive])}",
        "label" => "A feed",
        "reference" => "r:local.markets",
        "function" => "api#quote",
        "args" => %{},
        "interval_minutes" => 5,
        "result_shape" => %{"type" => "json"},
        "actions" => []
      })

    {:ok, feed} =
      CronSchedule.create_feed(actor, %{
        binding: binding,
        resolved_reference: "r:local.markets:1.0.0",
        profile_id: "prof_test",
        cap: 10
      })

    past = DateTime.add(DateTime.utc_now(), -60, :second)

    {1, _} =
      Arca.Repo.update_all(from(s in ScheduleRow, where: s.id == ^feed.id),
        set: [next_run_at: past]
      )

    feed = %{feed | next_run_at: past}
    next = DateTime.add(DateTime.utc_now(), 300, :second)
    # Claimed as this boot, the boot admission starts an occurrence for.
    # A bound under which the cursor put a minute back is an ordinary due time.
    cadence = %{next_after: fn _instant -> {:ok, next} end, missed_bound_ms: :timer.hours(1)}
    {:ok, occurrence} = ScheduleOccurrences.claim(feed, Prima.Boot.id(), cadence)
    {feed, occurrence}
  end

  defp lock_athanor(athanor) do
    fn ->
      from(a in Arca.Schemas.Athanor, where: a.id == ^athanor)
      |> Arca.QueryHelpers.for_update()
      |> Arca.Repo.one()
    end
  end

  # ---- the stale write ---------------------------------------------------------

  # The member's cached standing passes, `write` waits, the lease runs out
  # and a successor takes the slot, then `write` goes on: on PostgreSQL it
  # waits on `lock`, held by another transaction until the takeover has
  # committed; on SQLite the takeover commits first. Answers what `write`
  # answered.
  defp stale_write(slot, lock, write) do
    slot = expiring!(slot)
    assert ControlPlane.held?()
    test = self()

    if postgres?() do
      holder = holding(lock)

      writer =
        Task.async(fn ->
          unboxed(fn ->
            send(test, {:backend, backend_pid()})
            write.()
          end)
        end)

      assert_receive {:backend, backend}, 15_000
      LockWait.await_lock_wait!(backend, [], timeout_ms: 10_000)
      taken_over!(slot)
      release(holder)
      Task.await(writer, 30_000)
    else
      taken_over!(slot)
      unboxed(write)
    end
  end

  # The member renews to a short lease, a write of its own, and its
  # cached standing is held whatever the lease then does.
  defp expiring!(slot) do
    {:ok, renewed} = unboxed(fn -> ControlPlane.renew(@lease_ms) end)
    assert renewed.generation == slot.generation
    hold_cached(renewed)
    renewed
  end

  defp hold_cached(slot) do
    ControlPlane.record_slot(slot)
    ControlPlane.record_generation(slot.generation)
    ControlPlane.record({:held, 60_000})
  end

  # The lease runs out on the cell's clock with no edit to its row, and a
  # successor takes the slot over through `take/3`. `take/3` records what
  # it won in this VM's standing; the successor is another member, so this
  # member's own standing is put back.
  defp taken_over!(slot) do
    await_expiry(slot.node)

    assert {:ok, %{generation: generation}} =
             unboxed(fn -> ControlPlane.take(slot.node, slot.node <> "#boot_b", 60_000) end)

    assert generation == slot.generation + 1
    hold_cached(slot)
  end

  defp await_expiry(node, tries \\ 500)
  defp await_expiry(_node, 0), do: flunk("the member's lease never ran out")

  defp await_expiry(node, tries) do
    expired? =
      unboxed(fn ->
        {:ok, %{lease_until: lease_until}} = ControlPlane.slot(node)
        DateTime.compare(lease_until, Arca.ServerMetaStorage.now!()) != :gt
      end)

    unless expired? do
      # sleep-ok: poll interval of await_expiry's bounded wait (500 tries) for the member's lease
      # to run out
      Process.sleep(20)
      await_expiry(node, tries - 1)
    end
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Arca.Repo, fun)

  # Run `lock` in a transaction of its own and hold it open until
  # `release/1`.
  defp holding(lock) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          Arca.Repo.transaction(fn ->
            lock.()
            send(test, {:holding, self()})

            receive do
              :commit -> :ok
            end
          end)
        end)
      end)

    assert_receive {:holding, _pid}, 15_000
    task
  end

  defp release(task) do
    send(task.pid, :commit)
    assert {:ok, _} = Task.await(task, 30_000)
  end

  defp backend_pid do
    %{rows: [[pid]]} = Arca.Repo.query!("SELECT pg_backend_pid()")
    pid
  end
end

defmodule Arca.ExecutionSeedLockOrderTest do
  @moduledoc """
  A child whose admission names read threads joins them into its
  ancestors' execution rows before it takes any attempt row, the order a
  takeover takes them in, so the two never deadlock
  (`Arca.Execution.admit/2`).

  The case runs on PostgreSQL alone, on connections of its own outside
  the sandbox, in an athanor of its own whose rows it deletes when it
  ends: SQLite's one write lock serializes the two transactions.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Execution
  alias Arca.Schemas.ExecutionAttempt
  alias Arca.Schemas.Execution, as: Row
  alias Arca.Test.LockWait
  alias Ecto.Adapters.SQL.Sandbox

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  @tag :postgres
  test "a child naming read threads waits on its root's row a takeover holds, and neither deadlocks" do
    athanor = "ath_exec_seed_#{System.unique_integer([:positive])}"
    unboxed(fn -> Arca.Test.Actor.ensure_athanor_row(athanor) end)

    on_exit(fn ->
      unboxed(fn ->
        ids = from(e in Row, where: e.athanor_id == ^athanor, select: e.id)

        Arca.Repo.delete_all(
          from(i in "execution_events", where: i.execution_id in subquery(ids))
        )

        Arca.Repo.delete_all(from(a in ExecutionAttempt, where: a.athanor_id == ^athanor))
        Arca.Repo.delete_all(from(e in Row, where: e.athanor_id == ^athanor))
        Arca.Repo.delete_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor))
      end)
    end)

    grant = unboxed(fn -> Arca.Test.Actor.grant(athanor) end)
    root = "exec_root_#{System.unique_integer([:positive])}"

    {:ok, %{attempt: %{attempt: attempt}}} =
      unboxed(fn -> admit(athanor, root, %{}, grant) end)

    test = self()

    # A takeover's order: the root's execution row, then its current
    # attempt, held apart so the admission can start between them.
    takeover =
      Task.async(fn ->
        unboxed(fn ->
          Arca.Repo.transaction(fn ->
            from(e in Row, where: e.athanor_id == ^athanor and e.id == ^root)
            |> Arca.QueryHelpers.for_update()
            |> Arca.Repo.one!()

            send(test, :root_held)

            receive do
              :take_attempt -> :ok
            end

            from(a in ExecutionAttempt, where: a.athanor_id == ^athanor and a.attempt == ^attempt)
            |> Arca.QueryHelpers.for_update()
            |> Arca.Repo.one!()

            :taken
          end)
        end)
      end)

    assert_receive :root_held, 15_000
    child = "exec_child_#{System.unique_integer([:positive])}"

    admission =
      Task.async(fn ->
        unboxed(fn ->
          send(test, {:backend, backend_pid()})

          admit(
            athanor,
            child,
            %{parent_execution_id: root, root_execution_id: root, read_threads: ["thr_a"]},
            grant
          )
        end)
      end)

    assert_receive {:backend, backend}, 15_000
    LockWait.await_lock_wait!(backend, [], timeout_ms: 10_000)
    send(takeover.pid, :take_attempt)

    assert {:ok, :taken} = Task.await(takeover, 30_000)
    assert {:ok, %{execution: %{id: ^child}}} = Task.await(admission, 30_000)

    assert {:ok, ["thr_a"]} =
             unboxed(fn ->
               Execution.read_threads(Arca.Test.Actor.local(athanor_id: athanor), root)
             end)
  end

  defp admit(athanor, id, lineage, grant) do
    Execution.admit(
      Map.merge(
        %{
          id: id,
          reference: "r:local.seed:1.0.0",
          user_id: "user_test",
          athanor_id: athanor,
          function: "api#run",
          origin: :programmatic
        },
        lineage
      )
      |> then(&Map.put_new(&1, :root_execution_id, &1[:parent_execution_id])),
      grant: grant,
      verify: &Arca.Test.Actor.verify/1
    )
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Arca.Repo, fun)

  defp backend_pid do
    %{rows: [[pid]]} = Arca.Repo.query!("SELECT pg_backend_pid()")
    pid
  end
end
