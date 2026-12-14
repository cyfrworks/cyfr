# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ExecutionReadThreadsTest do
  @moduledoc """
  A run's read threads on `executions.read_threads`: seeded in the
  admission transaction (a root's as its admission names them, a child's
  from its parent's as they stand, any its admission adds joined into its
  ancestors first), joined up the admission chain root first, and read as
  none where the stored text does not read. A run a turn starts is a root
  named by its turn, and its child carries that turn as it carries its
  read threads.
  """

  use ExUnit.Case, async: false

  require Ecto.Query

  alias Arca.Execution
  alias Arca.Schemas.Execution, as: Row

  @athanor Arca.Test.Actor.athanor_id()

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  defp actor, do: Arca.Test.Actor.in_athanor(@athanor)

  defp admit!(attrs) do
    {:ok, %{execution: row}} =
      Execution.admit(
        Arca.Test.Actor.instance(),
        Map.merge(
          %{
            id: "exec_threads_#{System.unique_integer([:positive])}",
            reference: "r:local.threads:1.0.0",
            user_id: "user_test",
            athanor_id: @athanor,
            function: "api#run",
            origin: :programmatic
          },
          attrs
        ),
        parent_attempt(attrs) ++ Arca.Test.Actor.standing(@athanor)
      )

    row
  end

  # A child is admitted under its parent's current attempt.
  defp parent_attempt(%{parent_execution_id: parent}),
    do: [parent_attempt: Arca.Repo.get!(Row, parent).current_attempt]

  defp parent_attempt(_root), do: []

  defp read_threads!(id) do
    {:ok, threads} = Execution.read_threads(actor(), id)
    threads
  end

  defp started_data(id) do
    Ecto.Query.from(e in Arca.Schemas.ExecutionEvent,
      where: e.execution_id == ^id and e.type == "execution.started",
      select: e.data
    )
    |> Arca.Repo.one()
    |> Jason.decode!()
  end

  test "a root is seeded as its admission names it, stored sorted once each, and the started event records only the attempt" do
    root = admit!(%{read_threads: ["thr_b", "thr_a", "thr_b"]})

    assert read_threads!(root.id) == ["thr_a", "thr_b"]
    assert Arca.Repo.get!(Row, root.id).read_threads == ~s(["thr_a","thr_b"])
    assert started_data(root.id) == %{"attempt" => root.current_attempt}

    bare = admit!(%{})
    assert read_threads!(bare.id) == []
    assert Arca.Repo.get!(Row, bare.id).read_threads == "[]"
  end

  test "a child starts from its parent's read threads as they stand, and what its admission adds reaches its ancestors first" do
    root = admit!(%{read_threads: ["thr_a"]})
    child = admit!(%{parent_execution_id: root.id, root_execution_id: root.id})
    assert read_threads!(child.id) == ["thr_a"]

    grandchild =
      admit!(%{
        parent_execution_id: child.id,
        root_execution_id: root.id,
        read_threads: ["thr_b"]
      })

    assert read_threads!(grandchild.id) == ["thr_a", "thr_b"]
    assert read_threads!(child.id) == ["thr_a", "thr_b"]
    assert read_threads!(root.id) == ["thr_a", "thr_b"]
  end

  test "a child's admission ignores no parent growth: a later child sees what its parent read since" do
    root = admit!(%{})
    first = admit!(%{parent_execution_id: root.id, root_execution_id: root.id})
    assert read_threads!(first.id) == []

    assert :ok = Execution.join_threads(actor(), root.id, ["thr_a"])
    second = admit!(%{parent_execution_id: root.id, root_execution_id: root.id})

    assert read_threads!(second.id) == ["thr_a"]
    assert read_threads!(first.id) == []
  end

  test "a join reaches the run and every ancestor, never a sibling, and only grows" do
    root = admit!(%{})
    parent = admit!(%{parent_execution_id: root.id, root_execution_id: root.id})
    child = admit!(%{parent_execution_id: parent.id, root_execution_id: root.id})
    sibling = admit!(%{parent_execution_id: root.id, root_execution_id: root.id})

    assert :ok = Execution.join_threads(actor(), child.id, ["thr_b"])
    assert :ok = Execution.join_threads(actor(), child.id, ["thr_a"])
    assert :ok = Execution.join_threads(actor(), parent.id, [])

    for id <- [child.id, parent.id, root.id], do: assert(read_threads!(id) == ["thr_a", "thr_b"])
    assert read_threads!(sibling.id) == []

    assert Execution.join_threads(actor(), "exec_none", ["thr_a"]) == {:error, :not_found}
  end

  test "a run a turn starts is a root named by its turn and seeded as its admission names it; its child carries its read threads and its turn, whatever the child names, and a join reaches it" do
    turn_id = "turn_threads_#{System.unique_integer([:positive])}"
    run = admit!(%{turn_id: turn_id, read_threads: ["thr_a"]})

    child =
      admit!(%{
        parent_execution_id: run.id,
        root_execution_id: run.id,
        turn_id: "turn_other"
      })

    assert %{parent_execution_id: nil, turn_id: ^turn_id} = Arca.Repo.get!(Row, run.id)
    assert Arca.Repo.get!(Row, child.id).turn_id == turn_id
    assert read_threads!(run.id) == ["thr_a"]
    assert read_threads!(child.id) == ["thr_a"]

    assert :ok = Execution.join_threads(actor(), child.id, ["thr_b"])

    assert read_threads!(child.id) == ["thr_a", "thr_b"]
    assert read_threads!(run.id) == ["thr_a", "thr_b"]
  end

  test "a stored text that does not read holds no read threads, and a child inherits none from it" do
    root = admit!(%{})

    {1, _} =
      Arca.Repo.update_all(Ecto.Query.from(e in Row, where: e.id == ^root.id),
        set: [read_threads: "not json"]
      )

    assert read_threads!(root.id) == []

    child = admit!(%{parent_execution_id: root.id, root_execution_id: root.id})
    assert read_threads!(child.id) == []
  end

  test "read threads admitted that are not a list of thread ids refuse the admission, writing nothing" do
    for named <- [[%{"id" => "thr_a"}], ["thr_a", :thr_b], "thr_a"] do
      id = "exec_threads_bad_#{System.unique_integer([:positive])}"

      assert {:error, :invalid_read_threads} =
               Execution.admit(
                 Arca.Test.Actor.instance(),
                 %{
                   id: id,
                   root_execution_id: id,
                   reference: "r:local.threads:1.0.0",
                   user_id: "user_test",
                   athanor_id: @athanor,
                   function: "api#run",
                   origin: :programmatic,
                   read_threads: named
                 },
                 Arca.Test.Actor.standing(@athanor)
               )

      assert is_nil(Arca.Repo.get(Row, id))
    end
  end
end
