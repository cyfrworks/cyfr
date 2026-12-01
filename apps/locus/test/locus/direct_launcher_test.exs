# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.DirectLauncherTest do
  @moduledoc """
  The test environment's launcher holds a long-lived process for its
  owner: stdin as it is sent, stdout and stderr apart, a signal, a
  release with a grace, the exit and the release, the last; an owner that
  dies has the process group killed and its home removed. A release ends
  the process's whole group, the leader and everything it started: at
  once with no grace, and after the grace for what ignores the term
  signal. A stderr reader waiting on a fifo no
  process opened ends when its home is removed, and one stranded there,
  which that removal does not wake, is stopped on every path a process
  ends by: its release, its own exit and its owner's death.
  """

  use ExUnit.Case, async: true

  import Locus.Test.ProcessFamily
  import Prima.Test.Wait

  alias Locus.DirectLauncher

  defp alive?(os_pid) do
    {_out, status} = System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true, env: no_env())
    status == 0
  end

  # A script that starts a child, writes its own pid, the child's and its
  # home to `file`, one a line, and waits for longer than any test.
  defp lingering do
    file = Path.join(System.tmp_dir!(), "locus_dl_#{System.unique_integer([:positive])}.pids")
    on_exit(fn -> File.rm(file) end)
    {~s(sleep 300 & echo $$ > #{file}; echo $! >> #{file}; echo "$HOME" >> #{file}; wait), file}
  end

  defp left_in(file) do
    wait_until(
      fn ->
        match?({:ok, _}, File.read(file)) and
          length(String.split(File.read!(file), "\n", trim: true)) == 3
      end,
      10_000
    )

    [shell, child, home] = String.split(File.read!(file), "\n", trim: true)
    {[shell, child], home}
  end

  describe "a long-lived process" do
    test "is this launcher's under the test environment, by the executor's rule" do
      refute Locus.Keeper.running?()
      assert Locus.Executor.executor() == {:ok, DirectLauncher}
    end

    defp spawn_live(script, env \\ %{}) do
      DirectLauncher.spawn([], %{
        argv: ["/bin/sh", "-c", script],
        env: env,
        pool: "backends",
        memory_bytes: 268_435_456
      })
    end

    defp events_until_released(%{ref: ref}, acc \\ []) do
      receive do
        {DirectLauncher, ^ref, :released} -> Enum.reverse([:released | acc])
        {DirectLauncher, ^ref, event} -> events_until_released(%{ref: ref}, [event | acc])
      after
        10_000 -> flunk("no release; heard #{length(acc)} events")
      end
    end

    defp stream(events, name),
      do: for({^name, bytes} <- events, into: "", do: bytes)

    test "its owner hears it attached, its stdout and stderr apart, its exit and its release" do
      assert {:ok, handle} =
               spawn_live(~s(echo out; echo "$GREETING" >&2; printf '%s' "$HOME" >&2; exit 4), %{
                 "GREETING" => "hello"
               })

      assert is_integer(handle.pid) and handle.uid == nil
      events = events_until_released(handle)

      assert hd(events) == :attached
      assert stream(events, :stdout) == "out\n"
      assert "hello\n" <> home = stream(events, :stderr)
      assert Enum.take(events, -2) == [{:exited, 4, nil, nil}, :released]
      refute File.exists?(home)

      assert {:ok, %{size: 1, free: 1, quarantined: 0}} =
               DirectLauncher.pool_stats([], "backends")
    end

    test "send writes its stdin" do
      assert {:ok, handle} = spawn_live("exec head -c 150000")
      data = :binary.copy("0123456789", 15_000)
      assert :ok = DirectLauncher.send(handle, data)

      events = events_until_released(handle)
      assert stream(events, :stdout) == data
      assert {:exited, 0, nil, nil} in events
      assert {:error, :unknown_spawn} = DirectLauncher.send(handle, "late")
    end

    test "signal signals its process group" do
      assert {:ok, handle} = spawn_live("echo ready; exec sleep 30")
      assert_receive {DirectLauncher, _ref, {:stdout, "ready\n"}}, 10_000

      assert {:error, :unencodable} = DirectLauncher.signal(handle, "SIGSTOP")
      assert :ok = DirectLauncher.signal(handle, "SIGTERM")

      assert Enum.take(events_until_released(handle), -2) == [
               {:exited, nil, "SIGTERM", nil},
               :released
             ]
    end

    test "release with a grace lets it end on its own, and kills it once the grace passes" do
      script = ~s(trap 'echo term; exit 0' TERM; echo ready; while :; do sleep 0.1; done)
      assert {:ok, handle} = spawn_live(script)
      assert_receive {DirectLauncher, _ref, {:stdout, "ready\n"}}, 10_000

      :ok = DirectLauncher.release([], handle, 2_000)
      events = events_until_released(handle)
      assert stream(events, :stdout) =~ "term\n"
      assert {:exited, 0, nil, nil} in events

      assert {:ok, stubborn} =
               spawn_live(~s(trap '' TERM; echo ready; while :; do sleep 0.1; done))

      assert_receive {DirectLauncher, _ref, {:stdout, "ready\n"}}, 10_000
      started = System.monotonic_time(:millisecond)
      :ok = DirectLauncher.release([], stubborn, 300)

      assert Enum.take(events_until_released(stubborn), -2) == [
               {:exited, nil, "SIGKILL", nil},
               :released
             ]

      assert System.monotonic_time(:millisecond) - started >= 300
    end

    test "an owner that dies has its process group killed and its home removed" do
      {script, file} = lingering()
      test = self()

      owner =
        spawn(fn ->
          {:ok, handle} = spawn_live(script)
          send(test, {:spawned, handle})
          Process.sleep(:infinity)
        end)

      assert_receive {:spawned, _handle}, 10_000
      {os_pids, home} = left_in(file)
      assert Enum.all?(os_pids, &alive?/1)

      Process.exit(owner, :kill)

      for os_pid <- os_pids, do: wait_until(fn -> not alive?(os_pid) end, 10_000)
      wait_until(fn -> not File.exists?(home) end, 10_000)
    end
  end

  describe "a long-lived process's end" do
    test "a release with no grace kills the leader and the child it started" do
      {handle, leader, child} = spawn_family!()
      assert running?(leader) and running?(child)

      :ok = DirectLauncher.release([], handle, 0)

      assert_gone([leader, child])

      assert {:exited, nil, "SIGKILL", nil} =
               event_until(handle, &match?({:exited, _, _, _}, &1))

      assert :released = event_until(handle, &(&1 == :released))
    end

    test "a release with a grace kills what ignored the term signal once the grace is over" do
      {handle, leader, child} = spawn_family!(ignore_term: true)
      assert running?(leader) and running?(child)

      :ok = DirectLauncher.release([], handle, 200)

      assert_gone([leader, child])
    end

    # A process whose stderr reader is stranded (`strand_reader: true`):
    # the reader waits in its open of a fifo the process never opens and
    # the home's removal does not wake, so only the reader's stop ends it.
    # The process's handle and the reader's OS pid.
    defp stranded!(script) do
      spec = %{argv: ["/bin/sh", "-c", script], env: %{}, pool: "backends"}
      {:ok, handle} = DirectLauncher.spawn([strand_reader: true], spec)
      reader = "/bin/cat " <> Path.join(handle.home, "stderr")
      wait_until(fn -> readers(reader) != [] end, 10_000)
      [os_pid] = readers(reader)

      # On Linux the kernel says where it waits: for a writer of the fifo.
      if File.exists?("/proc/#{os_pid}/wchan") do
        wait_until(
          fn -> File.read("/proc/#{os_pid}/wchan") == {:ok, "wait_for_partner"} end,
          10_000
        )
      end

      {handle, os_pid}
    end

    # The OS pids of the processes whose command line is `command`.
    defp readers(command) do
      {listing, 0} = System.cmd("ps", ["-eo", "pid=,args="], env: no_env())

      for line <- String.split(listing, "\n"),
          [pid, args] <- [String.split(String.trim(line), " ", parts: 2)],
          args == command,
          do: String.to_integer(pid)
    end

    defp released!(%{ref: ref}) do
      receive do
        {DirectLauncher, ^ref, :released} -> :ok
        {DirectLauncher, ^ref, _event} -> released!(%{ref: ref})
      after
        10_000 -> flunk("the process was never released")
      end
    end

    defp reader_gone!(os_pid) do
      wait_until(fn -> not running?(os_pid) end, 10_000)
      refute running?(os_pid), "the stderr reader #{os_pid} outlived its process"
    end

    test "a stranded stderr reader of a released process is stopped" do
      {handle, reader} = stranded!("exec sleep 30")

      :ok = DirectLauncher.release([], handle, 0)

      released!(handle)
      reader_gone!(reader)
    end

    test "a stranded stderr reader of a process that ended on its own is stopped" do
      {handle, reader} = stranded!("sleep 0.5; exit 0")

      released!(handle)
      reader_gone!(reader)
    end

    test "a stranded stderr reader of a process whose owner died is stopped" do
      test = self()

      owner =
        spawn(fn ->
          send(test, {:stranded, stranded!("exec sleep 30")})
          Process.sleep(:infinity)
        end)

      assert_receive {:stranded, {handle, reader}}, 10_000
      Process.exit(owner, :kill)

      wait_until(fn -> not File.exists?(handle.home) end, 10_000)
      reader_gone!(reader)
    end

    # A home as a process's lays it out, and a reader of its fifo as the
    # launcher starts one, with no process ever opening the fifo to write:
    # the reader waits in its open, which is where a process ended before
    # its shell opened the fifo leaves it. Whatever the test leaves, the
    # reader is killed and seen gone, then the home removed, when it ends.
    defp stranded_reader! do
      home =
        Path.join(System.tmp_dir!(), "locus_spawn_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(home)
      on_exit(fn -> File.rm_rf!(home) end)
      log = Path.join(home, "stderr")
      {_out, 0} = System.cmd("mkfifo", ["-m", "600", log], env: no_env())
      reader = Port.open({:spawn_executable, "/bin/cat"}, [:binary, :stream, :eof, args: [log]])
      {:os_pid, os_pid} = Port.info(reader, :os_pid)

      on_exit(fn ->
        if running?(os_pid),
          do:
            System.cmd("/bin/kill", ["-KILL", Integer.to_string(os_pid)],
              stderr_to_stdout: true,
              env: no_env()
            )

        assert_gone([os_pid])
      end)

      {home, reader, os_pid}
    end

    test "a reader waiting on a fifo no process opened ends when the home is removed" do
      {home, reader, os_pid} = stranded_reader!()
      assert running?(os_pid)

      assert :ok = DirectLauncher.remove_home(home)

      assert_receive {^reader, :eof}, 5_000
      Port.close(reader)
      assert_gone([os_pid])
      refute File.exists?(home)
    end

    test "removing a home whose reader has already ended does not wait on its fifo" do
      {home, reader, os_pid} = stranded_reader!()
      Port.close(reader)
      System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true, env: no_env())
      assert_gone([os_pid])

      task = Task.async(fn -> DirectLauncher.remove_home(home) end)
      assert {:ok, :ok} = Task.yield(task, 5_000)
      refute File.exists?(home)
    end
  end
end
