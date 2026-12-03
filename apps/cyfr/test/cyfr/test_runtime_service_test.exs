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
  compiles. A runner the control lists with pid 0 reads with none.
  `signal_runner!/2` asks the control's signal route by the runner's id,
  and raises naming a runner the role sent nothing, one whose process has
  ended; `stop_runner!/1` registers the CONT before it sends the STOP, the
  CONT does nothing for a runner that has ended, and the role's owner asks
  a runner's signals one at a time, in the order asked.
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
        RuntimeService.decoded("runners", 200, Jason.encode!(%{"v" => 4, "ok" => [wrong]}))
      end
    end
  end

  test "an answer at another version, or of a route the vector does not name, is refused" do
    assert_raise MatchError, fn ->
      RuntimeService.decoded("await_reports", 200, ~s({"v":2,"ok":true}))
    end

    assert_raise FunctionClauseError, fn ->
      RuntimeService.decoded("stop_all", 200, ~s({"v":4,"ok":true}))
    end
  end

  test "the control's 0 for a runner's pid reads as none" do
    assert [%{id: "runner_8", pid: 4000}, %{id: "runner_9", pid: nil}] =
             RuntimeService.decoded("runners", 200, listed(0))
  end

  # The post is a recorded stand-in for the control's signal route in these
  # two: no runner here is a process.
  test "signal_runner! asks the control by the runner's id, and raises naming a runner it sent nothing" do
    test = self()

    post = fn answer ->
      fn id, name ->
        send(test, {:post, id, name})
        answer
      end
    end

    assert :ok = RuntimeService.signal_runner!("runner_9", "STOP", post.(true))
    assert_received {:post, "runner_9", "STOP"}

    assert_raise RuntimeError,
                 "runner runner_9 was not sent KILL: the runtime role runs no process of it",
                 fn -> RuntimeService.signal_runner!("runner_9", "KILL", post.(false)) end

    # A signal the control does not name is never asked.
    assert_raise FunctionClauseError, fn ->
      RuntimeService.signal_runner!("runner_9", "TERM", post.(true))
    end

    refute_received {:post, _, "TERM"}
  end

  # A post that fails is the asking test's alone: the role's owner hands it
  # back, the asker raises it in its words, and the owner, and the role it
  # holds, answer the next call.
  test "a signal's post that raises reaches its asker, and the role's owner lives on" do
    owner = GenServer.whereis(RuntimeService)
    post = fn _id, _name -> raise "the signal route could not be reached" end

    assert_raise RuntimeError, "the signal route could not be reached", fn ->
      RuntimeService.signal_runner!("runner_9", "STOP", post)
    end

    assert GenServer.whereis(RuntimeService) == owner
    assert is_list(RuntimeService.runners())
  end

  # Each request is a process of its own, as the control's route answers
  # beside the test that asked it: it outlives the test that started it.
  # The STOP's request is held just before it is answered until the test
  # releases it.
  test "stop_runner!'s CONT, registered before the STOP and asked while its request is held, is asked after it" do
    {:ok, record} = Agent.start_link(fn -> [] end)
    test = self()

    post = fn id, name ->
      request =
        spawn(fn ->
          if name == "STOP", do: receive(do: (:deliver -> :ok))
          Agent.update(record, &(&1 ++ [{id, name}]))
        end)

      if name == "STOP", do: send(test, {:stop_request, request})
      ref = Process.monitor(request)

      receive do
        {:DOWN, ^ref, :process, _, _} -> true
      end
    end

    on_exit = fn restore ->
      Agent.update(record, &(&1 ++ [:cont_registered]))
      send(test, {:on_exit, restore})
    end

    stopping = spawn(fn -> RuntimeService.stop_runner!("runner_9", post, on_exit) end)

    assert_receive {:on_exit, restore}, 5_000
    assert_receive {:stop_request, request}, 5_000

    # The test is ended while the STOP's request is outstanding, and its
    # teardown asks for the CONT, before the STOP is answered.
    Process.exit(stopping, :kill)
    continuing = Task.async(restore)
    owner = GenServer.whereis(RuntimeService)

    wait_until(fn ->
      {"runner_9", "CONT"} in Agent.get(record, & &1) or
        Enum.any?(queued(owner), &match?({:"$gen_call", _, {:signal, _, "runner_9", "CONT"}}, &1))
    end)

    send(request, :deliver)
    Task.await(continuing, 10_000)

    assert Agent.get(record, & &1) == [
             :cont_registered,
             {"runner_9", "STOP"},
             {"runner_9", "CONT"}
           ]
  end

  # The role's own runner, ended through the route: once its process has
  # ended, the role sends it nothing, a signal asked of it says so, and the
  # CONT registered for a test's end does nothing. The runner is one at
  # rest, fresh or kept idle: the pool stands a fresh one only on a free
  # uid, and the tests before this one may have left every uid to a kept
  # runner of theirs.
  test "a runner whose process has ended is sent nothing, and its CONT at a test's end does nothing" do
    wait_until(fn -> at_rest() != [] end)
    [%{id: id} | _] = at_rest()

    test = self()

    :ok =
      RuntimeService.stop_runner!(id, RuntimeService.poster(), &send(test, {:on_exit, &1}))

    assert_received {:on_exit, restore}
    assert :ok = RuntimeService.signal_runner!(id, "KILL")

    # Listed with no pid from the moment its end is heard, until the pool
    # lets it go.
    wait_until(fn ->
      not Enum.any?(RuntimeService.runners(), &(&1.id == id and is_integer(&1.pid)))
    end)

    # The CONT registered for the test's end is sent nothing.
    assert restore.() == false

    assert_raise RuntimeError,
                 "runner #{id} was not sent STOP: the runtime role runs no process of it",
                 fn -> RuntimeService.signal_runner!(id, "STOP") end
  end

  test "a line the role logs reaches this VM's log at its level" do
    # A header that was sent and does not verify is a refusal the role logs;
    # each of its lines is JSON with its own timestamp, so the new one is
    # told from any before it.
    said = ~s(POST "/worker/v1/status" refused: malformed)
    before = RuntimeService.lines()

    new_refusal? = fn line ->
      String.contains?(line, "/worker/v1/status") and
        String.contains?(line, "refused: malformed")
    end

    log =
      capture_log([level: :warning], fn ->
        assert {:ok, %Req.Response{status: 401}} =
                 Req.post(RuntimeService.url() <> "/worker/v1/status",
                   body: "",
                   headers: [{"x-cyfr-auth", "not a header"}],
                   retry: false
                 )

        wait_until(fn -> Enum.any?(RuntimeService.lines() -- before, new_refusal?) end)
      end)

    assert log =~ "[warning] [Locus] " <> said
  end

  test "a restart leaves no runner's home outside this VM's temp folder" do
    wait_until(fn -> Enum.any?(RuntimeService.runners(), &is_integer(&1.pid)) end)

    # The control lists a runner's pid only while its process runs, so a
    # home is kept only where the same runner lists the same pid after it
    # was read: the process read was that runner's, not one given its pid
    # since. A runner that ended in between lists none, and is left out.
    listed = fn ->
      for %{id: id, pid: pid} <- RuntimeService.runners(), is_integer(pid), do: {id, pid}
    end

    read =
      for {id, pid} <- listed.(),
          {:ok, home} <- [File.read_link("/proc/#{pid}/cwd")],
          do: {id, pid, home}

    still = listed.()
    homes = for {id, pid, home} <- read, {id, pid} in still, do: home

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
        "v" => 4,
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
        "v" => 4,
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

  # The pool's runners at rest whose process runs.
  defp at_rest do
    for %{state: state, pid: pid} = r <- RuntimeService.runners(),
        state in [:fresh, :idle],
        is_integer(pid),
        do: r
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
