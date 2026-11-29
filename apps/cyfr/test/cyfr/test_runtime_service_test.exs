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
    assert length(answers) >= 6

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

  test "a restart leaves no runner's home outside this VM's temp folder" do
    wait_until(fn -> Enum.any?(RuntimeService.runners(), &(&1.pid > 0)) end)

    homes =
      for %{pid: pid} <- RuntimeService.runners(),
          pid > 0,
          {:ok, home} <- [File.read_link("/proc/#{pid}/cwd")],
          do: home

    assert homes != []
    RuntimeService.restart!()
    tmp = System.tmp_dir!()

    for home <- homes,
        do:
          assert(
            String.starts_with?(home, Path.join(tmp, "cyfr-runner-")),
            "#{home} is outside #{tmp}"
          )
  end

  test "a restart asked while the role's end waits unread signals nothing and boots anew" do
    owner = GenServer.whereis(RuntimeService)
    old = RuntimeService.os_pid()
    port = URI.parse(RuntimeService.url()).port
    :ok = :sys.suspend(owner)
    on_exit(fn -> :sys.resume(owner) end)
    restart = Task.async(fn -> GenServer.call(owner, :restart, 60_000) end)
    wait_until(fn -> Enum.any?(queued(owner), &match?({:"$gen_call", _from, :restart}, &1)) end)

    # The role ends now and is reaped, its end queued behind the restart.
    {_, 0} =
      System.cmd("kill", ["-KILL", Integer.to_string(old)], env: bare(), stderr_to_stdout: true)

    wait_until(fn -> Enum.any?(queued(owner), &match?({_port, {:exit_status, _code}}, &1)) end)
    refute File.exists?("/proc/#{old}")
    :ok = :sys.resume(owner)

    assert :ok = Task.await(restart, 60_000)
    assert RuntimeService.os_pid() != old
    assert URI.parse(RuntimeService.url()).port == port
    assert %{service: "wrk_local"} = RuntimeService.status()
  end

  defp queued(pid), do: pid |> Process.info(:messages) |> elem(1)

  # `kill` reads nothing from the environment, so it inherits none of it.
  defp bare, do: Enum.map(System.get_env(), fn {name, _value} -> {name, nil} end)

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
