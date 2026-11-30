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
  compiles. A runner the control lists with pid 0 reads with none, and
  `signal_runner!/2` signals a runner only once it is listed with its pid;
  `stop_runner!/1` registers the CONT before it sends the STOP, and the
  role's owner sends a runner's signals one at a time, in the order asked.
  A line the role logs reaches this VM's log at its level, as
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

  test "the control's 0 for a runner's pid reads as none" do
    assert [%{id: "runner_8", pid: 4000}, %{id: "runner_9", pid: nil}] =
             RuntimeService.decoded("runners", 200, listed(0))
  end

  # The kill is a recorded stand-in in these two: no pid here is a process.
  test "signal_runner! waits for a runner listed with no pid and signals its pid alone" do
    reads = :counters.new(1, [])

    read = fn ->
      :counters.add(reads, 1, 1)
      pid = if :counters.get(reads, 1) < 3, do: 0, else: 4242
      RuntimeService.decoded("runners", 200, listed(pid))
    end

    assert 4242 = RuntimeService.signal_runner!("runner_9", "STOP", read, recording_kill(), 5_000)
    assert_received {:kill, ["-STOP", "4242"]}
    refute_received {:kill, _}
    assert :counters.get(reads, 1) == 3
  end

  test "signal_runner! raises naming a runner whose pid never comes, and signals nothing" do
    read = fn -> RuntimeService.decoded("runners", 200, listed(0)) end

    assert_raise RuntimeError, ~r/^runner runner_9 had no pid within 50 ms/, fn ->
      RuntimeService.signal_runner!("runner_9", "STOP", read, recording_kill(), 50)
    end

    refute_received {:kill, _}
  end

  # Each command is a process of its own, as `kill` is an OS process of its
  # own: it outlives the test that started it. The STOP's command is held
  # just before it delivers until the test releases it.
  test "stop_runner!'s CONT, registered before the STOP and asked while its command is held, is sent after it" do
    {:ok, record} = Agent.start_link(fn -> [] end)
    test = self()
    read = fn -> RuntimeService.decoded("runners", 200, listed(4242)) end

    kill = fn args ->
      command =
        spawn(fn ->
          if hd(args) == "-STOP", do: receive(do: (:deliver -> :ok))
          Agent.update(record, &(&1 ++ [args]))
        end)

      if hd(args) == "-STOP", do: send(test, {:stop_command, command})
      ref = Process.monitor(command)

      receive do
        {:DOWN, ^ref, :process, _, _} -> {"", 0}
      end
    end

    on_exit = fn restore ->
      Agent.update(record, &(&1 ++ [:cont_registered]))
      send(test, {:on_exit, restore})
    end

    stopping =
      spawn(fn -> RuntimeService.stop_runner!("runner_9", read, kill, 5_000, on_exit) end)

    assert_receive {:on_exit, restore}, 5_000
    assert_receive {:stop_command, command}, 5_000

    # The test is ended while the STOP's command is outstanding, and its
    # teardown asks for the CONT, before the STOP is delivered.
    Process.exit(stopping, :kill)
    continuing = Task.async(restore)
    owner = GenServer.whereis(RuntimeService)

    wait_until(fn ->
      ["-CONT", "4242"] in Agent.get(record, & &1) or
        Enum.any?(queued(owner), &match?({:"$gen_call", _, {:signal, _, ["-CONT", "4242"]}}, &1))
    end)

    send(command, :deliver)
    Task.await(continuing, 10_000)

    assert Agent.get(record, & &1) == [:cont_registered, ["-STOP", "4242"], ["-CONT", "4242"]]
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
    wait_until(fn -> Enum.any?(RuntimeService.runners(), &is_integer(&1.pid)) end)

    homes =
      for %{pid: pid} <- RuntimeService.runners(),
          is_integer(pid),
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

  # runner_8, fresh with its pid, and runner_9, busy with pid.
  defp listed(pid),
    do:
      Jason.encode!(%{
        "v" => 3,
        "ok" => [
          %{
            "id" => "runner_8",
            "state" => "fresh",
            "pid" => 4000,
            "athanor" => nil,
            "execution_id" => nil
          },
          %{
            "id" => "runner_9",
            "state" => "busy",
            "pid" => pid,
            "athanor" => "ath_a",
            "execution_id" => "exec_1"
          }
        ]
      })

  defp recording_kill do
    test = self()

    fn args ->
      send(test, {:kill, args})
      {"", 0}
    end
  end

  defp value(%{"route" => "runners", "value" => runners}) do
    for r <- runners do
      %{
        id: r["id"],
        state: String.to_existing_atom(r["state"]),
        pid: if(r["pid"] > 0, do: r["pid"]),
        athanor: r["athanor"],
        execution_id: r["execution_id"]
      }
    end
  end

  defp value(%{"value" => value}), do: value
end
