# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.RuntimeServiceTest do
  @moduledoc """
  The test helper's reading of the runtime role's test control
  (`Cyfr.Test.RuntimeService`) holds to the control's one definition,
  `tests/fixtures/locus_test_control.json`, which the Go control is held
  to as well (`TestTheTestControlIsTheVectors`): every answer of the vector
  reads back to its value, and an answer the vector does not define is
  refused. The helper takes its routes and states from the vector as it
  compiles. A line the role logs reaches this VM's log at its level, as
  the in-VM service's did, so a test's captured log holds it.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Prima.Test.Wait

  alias Cyfr.Test.RuntimeService

  @vector "../../../../tests/fixtures/locus_test_control.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()

  test "every answer of the vector reads back to its value" do
    answers = @vector["answers"]
    assert length(answers) >= 7

    for %{"name" => name, "route" => route, "status" => status, "answer" => answer} = c <- answers do
      assert RuntimeService.decoded(route, status, answer) == value(c), name
    end
  end

  test "a runner of every state the vector names reads, and one of no state it names is refused" do
    for state <- @vector["states"] do
      assert [%{state: atom}] = RuntimeService.decoded("runners", 200, runners(state))
      assert Atom.to_string(atom) == state
    end

    assert_raise KeyError, fn -> RuntimeService.decoded("runners", 200, runners("asleep")) end
  end

  test "a runner with a member the vector does not name, or without one, is refused" do
    runner = %{
      "id" => "runner_1",
      "state" => "fresh",
      "pid" => 1,
      "athanor" => nil,
      "execution_id" => nil
    }

    for wrong <- [
          Map.put(runner, "home", "/x"),
          Map.delete(runner, "pid"),
          %{runner | "pid" => -1}
        ] do
      assert_raise MatchError, fn ->
        RuntimeService.decoded("runners", 200, Jason.encode!(%{"v" => 3, "ok" => [wrong]}))
      end
    end
  end

  test "an answer at another version, or of a route the vector does not name, is refused" do
    assert_raise MatchError, fn ->
      RuntimeService.decoded("await_reports", 200, ~s({"v":2,"ok":true}))
    end

    assert_raise FunctionClauseError, fn ->
      RuntimeService.decoded("stop_all", 200, ~s({"v":3,"ok":true}))
    end
  end

  test "a line the role logs reaches this VM's log at its level" do
    route = "/worker/v1/nothing_#{System.unique_integer([:positive])}"

    log =
      capture_log([level: :warning], fn ->
        assert {:ok, %Req.Response{status: 404}} =
                 Req.post(RuntimeService.url() <> route, body: "", retry: false)

        wait_until(fn -> Enum.any?(RuntimeService.lines(), &String.contains?(&1, route)) end)
      end)

    assert log =~ ~s([warning] [Locus] POST "#{route}" refused: not_found)
  end

  defp runners(state),
    do:
      Jason.encode!(%{
        "v" => 3,
        "ok" => [
          %{
            "id" => "runner_1",
            "state" => state,
            "pid" => 1,
            "athanor" => nil,
            "execution_id" => nil
          }
        ]
      })

  defp value(%{"status" => 503}), do: {:error, :unavailable}

  defp value(%{"route" => "runners", "value" => runners}) do
    for r <- runners do
      %{
        id: r["id"],
        state: String.to_existing_atom(r["state"]),
        pid: r["pid"],
        athanor: r["athanor"],
        execution_id: r["execution_id"]
      }
    end
  end

  defp value(%{"value" => value}), do: value
end
