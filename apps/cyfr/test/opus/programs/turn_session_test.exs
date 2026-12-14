# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.TurnSessionTest do
  @moduledoc """
  A turn's own program sessions (`Opus.Programs` with a turn caller, the
  `program` tool's provider), against the scripted backends service: the
  turn is proved from the store from the gate's lineage, never from an
  argument; a turn reaches only the sessions it started, a person's
  screen only lists and closes them, and a turn never reaches a person's;
  what a session printed is read by offset, bounded and counted; a turn
  holds a few at once; a session ends with its turn, and one whose
  program exited answers its last output until then.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Arca.TurnStorage
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Opus.Programs
  alias Opus.Programs.Provider

  @root :crypto.strong_rand_bytes(32)

  setup do
    Cyfr.Test.Sandbox.setup!()
    Arca.Cache.init()
    fake = Scripted.start(self(), @root)
    controller = Scripted.supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000)
    assert_receive {:control, "reconcile", _message, _fields}, 2_000

    {ctx, _user} = person!("turn-person")
    row = program_row(ctx, "gh")
    {turn, lineage} = turn!(ctx)

    :ok =
      Cyfr.Bus.subscribe(
        Sanctum.Context.actor(ctx),
        Cyfr.Bus.programs(Sanctum.Context.actor(ctx), ctx.user_id)
      )

    {:ok, fake: fake, controller: controller, ctx: ctx, row: row, turn: turn, lineage: lineage}
  end

  defp person!(key) do
    {:ok, user} = Sanctum.Test.People.linked(%{id: key, provider: "local", verified: true})
    athanor = Sanctum.Test.People.athanor!(user)

    ctx = %{
      Sanctum.TestContext.local()
      | user_id: user.id,
        athanor_id: athanor.id,
        permissions: MapSet.new([:*])
    }

    {ctx, user}
  end

  defp program_row(ctx, name, over \\ %{}) do
    {:ok, row} =
      Arca.ProgramStorage.insert(
        Sanctum.Context.actor(ctx),
        Map.merge(
          %{
            cap: 0,
            name: name,
            talk: "terminal",
            home: "kept",
            home_max_bytes: 2_147_483_648,
            command: name,
            env: %{}
          },
          over
        )
      )

    row
  end

  # A running turn of a thread of the person's, its root execution set as
  # its start sets it, and the lineage the gate stamps on its own calls.
  defp turn!(ctx, opts \\ []) do
    actor = Sanctum.Context.actor(ctx)

    thread =
      Keyword.get_lazy(opts, :thread, fn ->
        {:ok, thread} = Arca.Test.Days.thread(actor)
        thread
      end)

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "run gh"},
        turn: %{
          agent: "aqua",
          requested_by: Keyword.get(opts, :requested_by, ctx.user_id),
          origin: :interactive
        }
      })

    {1, _} =
      Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [status: "running"]
      )

    # The turn's lineage, as the gate stamps it on the turn's own call.
    lineage = %{
      "turn_id" => turn.id,
      "fence" => turn.fence,
      "step_id" => "stp_program_#{System.unique_integer([:positive])}",
      "thread_id" => thread.id
    }

    {%{turn | status: "running"}, lineage}
  end

  defp set_status(turn, status) do
    {1, _} =
      Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [status: status]
      )
  end

  defp guest(ctx), do: Sanctum.Context.enter_guest(ctx)
  defp turn_caller(ctx, lineage), do: Programs.turn(guest(ctx), lineage)

  defp call(ctx, lineage, action, args),
    do:
      Provider.handle("program", guest(ctx), Map.merge(args, Map.put(lineage, "action", action)))

  defp start!(ctx, lineage, row, args \\ %{}) do
    started =
      call(
        ctx,
        lineage,
        "start",
        Map.merge(%{"program" => row.id, "epoch" => row.epoch, "wait_ms" => 0}, args)
      )

    assert {:ok, %{session: id} = answer} = started
    held("start", "transcript", started)

    key = key_of(id)
    assert_receive {:session, "open", %{"key" => ^key} = open, _fields}, 2_000
    {id, Map.put(open, "session", backend_session(id)), answer}
  end

  # The key the terminal `id` opened under: its one lifetime's.
  defp key_of(id), do: :sys.get_state(terminal(id)).lifetime.key

  # The backend's id of the session the terminal `id` was given.
  defp backend_session(id), do: :sys.get_state(terminal(id)).session

  # The terminal's waits held now, or nil while it holds none.
  defp waiters(id) do
    case Map.values(:sys.get_state(terminal(id)).waiters) do
      [] -> nil
      held -> held
    end
  end

  defp terminal(id) do
    [{pid, _owner}] = Registry.lookup(Opus.Programs.Registry, {:terminal, id})
    pid
  end

  defp eventually(check, what, deadline \\ System.monotonic_time(:millisecond) + 3_000) do
    case check.() do
      falsy when falsy in [nil, false] ->
        if System.monotonic_time(:millisecond) > deadline,
          do: flunk("timed out waiting for #{what}")

        # sleep-ok: poll interval of eventually's bounded wait (3 s)
        Process.sleep(10)
        eventually(check, what, deadline)

      truthy ->
        truthy
    end
  end

  # A success held to the entry its action declares (`Prima.Operation`'s
  # `answers`), required fields and all.
  defp held(action, entry, result),
    do: Prima.Test.Answers.assert_answer(Provider, "program", action, entry, result)

  # A gate answer's body, keyed by strings as a wire reader reads it.
  defp jsonish({:ok, answer}), do: {:ok, answer |> Jason.encode!() |> Jason.decode!()}
  defp jsonish(other), do: other

  defp written(id, bytes),
    do: eventually(fn -> :sys.get_state(terminal(id)).written >= bytes end, "#{bytes} bytes")

  describe "the caller" do
    test "a turn's own call starts a session the turn owns, with its words, started by Aqua",
         %{ctx: ctx, row: row, turn: turn, lineage: lineage} do
      {id, open, answer} =
        start!(ctx, lineage, row, %{"terminal_args" => ["repo", "view", "cyfr/cyfr"]})

      assert open["argv"] == ["repo", "view", "cyfr/cyfr"]
      assert open["rows"] == 50 and open["cols"] == 200

      assert answer == %{
               session: id,
               program: "gh",
               output: "",
               next: 0,
               dropped: 0,
               running: true,
               ended: nil
             }

      assert [{_pid, {instance, {athanor, user, turn_id}}}] =
               Registry.lookup(Opus.Programs.Registry, {:terminal, id})

      assert {instance, athanor, user, turn_id} ==
               {ctx.instance, ctx.athanor_id, ctx.user_id, turn.id}

      # The person lists it, started by Aqua; the turn lists it too.
      assert {:ok, [%{session: ^id, by: :aqua, row_id: row_id}]} = Programs.running(ctx)
      assert row_id == row.id
      assert {:ok, [%{session: ^id}]} = Programs.running(turn_caller(ctx, lineage))
    end

    test "is a turn only as the store holds it: a lineage of no open turn of the person's reaches nothing",
         %{ctx: ctx, row: row, lineage: lineage} do
      {other_person, _user} = person!("other-person")
      {_their_turn, theirs} = turn!(other_person)
      {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))

      {_asked_by_another, asked_by_another} =
        turn!(ctx, thread: thread, requested_by: other_person.user_id)

      {ended_turn, ended} = turn!(ctx)

      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^ended_turn.id),
          set: [status: "completed"]
        )

      refused = [
        # A reagent the turn started calls with its run's lineage.
        %{
          "thread_id" => lineage["thread_id"],
          "parent_execution_id" => "exe_a_hand",
          "root_execution_id" => "exe_a_hand"
        },
        # No such turn in that thread.
        Map.put(lineage, "turn_id", "turn_nobody"),
        # This turn at a fence a takeover moved past.
        Map.put(lineage, "fence", lineage["fence"] - 1),
        # Another thread's id with this turn.
        Map.put(lineage, "thread_id", thread.id),
        # Another person's turn, named in this person's call.
        theirs,
        # A turn of this person's thread another person asked for.
        asked_by_another,
        # A turn that ended.
        ended,
        # No lineage at all.
        %{}
      ]

      for bad <- refused do
        args = %{"program" => row.id, "epoch" => row.epoch}

        assert {:error, {:not_found, _what, _that}} =
                 Provider.handle(
                   "program",
                   guest(ctx),
                   Map.merge(args, Map.put(bad, "action", "start"))
                 ),
               inspect(bad)

        assert {:error, :not_found} = Programs.rows(turn_caller(ctx, bad))
      end

      refute_received {:session, "open", _message, _fields}
    end

    test "a context outside a chain, or a key's chain, is no turn", %{
      ctx: ctx,
      row: row,
      lineage: lineage
    } do
      key = %{guest(ctx) | auth_method: :api_key, api_key_id: "key_1"}
      args = Map.merge(lineage, %{"action" => "start", "program" => row.id, "epoch" => row.epoch})

      # The person's screen context, handed a lineage, is not a turn's call.
      assert {:error, :not_found} =
               Programs.start({:turn, ctx, lineage}, row.id, %{rows: 2, cols: 2, args: []})

      assert {:error, {:not_found, _, _}} = Provider.handle("program", key, args)
      refute_received {:session, "open", _message, _fields}
    end

    test "the gate offers the tool in a chain alone", %{ctx: ctx} do
      assert {:error, %Prima.Refusal{stage: :admission}} =
               Sanctum.Gate.call_external("program", ctx, %{"action" => "list"})
    end

    test "list names the enabled programs by id, name, command and epoch, nothing else",
         %{ctx: ctx, row: row, lineage: lineage} do
      _off = program_row(ctx, "off", %{enabled: false})

      {:ok, _remote} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "remote",
          url: "https://mcp.example.test/mcp",
          headers: %{}
        })

      programs = call(ctx, lineage, "list", %{})
      assert {:ok, %{programs: [listed]}} = programs
      held("list", "programs", programs)
      assert listed == %{id: row.id, name: "gh", command: "gh", epoch: row.epoch}
    end
  end

  describe "a turn that is not running" do
    test "keeps its sessions, printing, and neither reads nor types on them until it runs again",
         %{ctx: ctx, row: row, turn: turn, lineage: lineage, fake: fake} do
      {id, _open, _answer} = start!(ctx, lineage, row)

      # Paused on a call whose outcome is unknown, waiting on its person.
      set_status(turn, "paused")

      gate = fn action, args ->
        call(ctx, lineage, action, Map.put(args, "session", id))
      end

      assert {:error, _} = gate.("read", %{})
      assert {:error, _} = gate.("send", %{"terminal_input" => "execute\r"})
      # A stop is answered as a stranger's, and ends nothing.
      assert {:ok, %{stopped: :already_gone}} = gate.("stop", %{})
      assert {:error, _} = gate.("list", %{})
      refute_received {:session, "input", _message, _fields}

      # It goes on printing meanwhile, and its session stays.
      Scripted.write(fake, row.id, "while paused")
      written(id, 1)
      assert {:ok, [%{session: ^id}]} = Programs.running(ctx)

      set_status(turn, "running")
      assert {:ok, %{"output" => "while paused\n"}} = jsonish(gate.("read", %{}))
    end

    test "an accepted, paused or ended turn reaches nothing of its sessions",
         %{ctx: ctx, row: row, turn: turn, lineage: lineage} do
      {id, _open, _answer} = start!(ctx, lineage, row)

      for status <- ~w(accepted paused completed failed cancelled uncertain) do
        set_status(turn, status)

        assert {:error, {:not_found, _, _}} = call(ctx, lineage, "read", %{"session" => id}),
               status

        assert {:error, :not_found} = Programs.rows(turn_caller(ctx, lineage)), status
      end
    end
  end

  describe "a start racing the turn's end" do
    test "registered after the end ran, it reads the ended turn and opens nothing",
         %{ctx: ctx, row: row, lineage: lineage, turn: turn} do
      relays = Process.whereis(Opus.Programs.Relays)
      :ok = :sys.suspend(relays)
      on_exit(fn -> if Process.alive?(relays), do: :sys.resume(relays) end)
      caller = turn_caller(ctx, lineage)

      task =
        Task.async(fn ->
          Programs.start(caller, row.id, %{rows: 50, cols: 200, args: [], epoch: row.epoch})
        end)

      eventually(
        fn ->
          {:messages, messages} = Process.info(relays, :messages)
          Enum.any?(messages, &match?({:"$gen_call", _, {:start_child, _}}, &1))
        end,
        "the start to wait at the supervisor"
      )

      set_status(turn, "completed")
      :ok = Programs.end_turn(ctx.instance, ctx.athanor_id, turn.id)
      :ok = :sys.resume(relays)

      assert {:error, :not_found} = Task.await(task, 5_000)
      assert {:ok, []} = Programs.running(ctx)
      refute_received {:session, "open", _message, _fields}
    end

    test "registered before the end, its opening is refused by the end",
         %{ctx: ctx, row: row, lineage: lineage, turn: turn, fake: fake} do
      Scripted.hold(fake, "opened")
      caller = turn_caller(ctx, lineage)

      task =
        Task.async(fn ->
          Programs.start(caller, row.id, %{rows: 50, cols: 200, args: [], epoch: row.epoch})
        end)

      assert_receive {:session, "open", %{"key" => key}, _fields}, 2_000

      assert [id] =
               Registry.select(Opus.Programs.Registry, [
                 {{{:terminal, :"$1"}, :_, :_}, [], [:"$1"]}
               ])

      assert key_of(id) == key
      set_status(turn, "completed")
      :ok = Programs.end_turn(ctx.instance, ctx.athanor_id, turn.id)

      assert {:error, :not_found} = Task.await(task, 5_000)
      assert {:ok, []} = Programs.running(ctx)

      eventually(
        fn -> Registry.lookup(Opus.Programs.Registry, {:terminal, id}) == [] end,
        "the refused start's process to end"
      )
    end
  end

  describe "who reaches a session" do
    test "a person's screen lists and closes the turn's session, and attaches to, types on and reads nothing of it",
         %{ctx: ctx, row: row, lineage: lineage} do
      {id, _open, _answer} = start!(ctx, lineage, row)

      assert {:error, :not_found} = Programs.attach(ctx, id)
      assert {:error, :not_found} = Programs.input(ctx, id, "y\r")
      assert {:error, :not_found} = Programs.read(ctx, id, 0)
      assert {:error, :not_found} = Programs.keep(ctx, id, true)
      assert {:error, :not_found} = Programs.resize(ctx, id, 10, 10)
      refute_received {:session, "input", _message, _fields}

      assert {:ok, :closed} = Programs.close(ctx, id)
      assert_receive {:session, "close", _message, _fields}, 2_000
      assert {:error, {:not_found, _, _}} = call(ctx, lineage, "read", %{"session" => id})
    end

    test "a turn reaches no session a person started, nor another turn's, nor another person's",
         %{ctx: ctx, row: row, lineage: lineage} do
      assert {:ok, person_session} = Programs.start(ctx, row.id, %{rows: 24, cols: 80, args: []})
      {_second_turn, second} = turn!(ctx)
      {theirs, _open, _answer} = start!(ctx, second, row)

      for id <- [person_session, theirs] do
        for {action, args} <- [
              {"read", %{}},
              {"wait", %{"ms" => 0}},
              {"send", %{"terminal_input" => "x"}}
            ] do
          assert {:error, {:not_found, _, _}} =
                   call(ctx, lineage, action, Map.put(args, "session", id)),
                 "#{action} #{id}"
        end

        assert {:ok, %{stopped: :already_gone}} = call(ctx, lineage, "stop", %{"session" => id})
      end

      assert {:ok, [%{session: ^theirs}]} = Programs.running(turn_caller(ctx, second))

      {stranger, _user} = person!("turn-stranger")
      assert {:ok, []} = Programs.running(stranger)
      assert {:ok, :already_gone} = Programs.close(stranger, theirs)
    end
  end

  describe "a start" do
    test "takes words that are readable text, from a turn or a person",
         %{ctx: ctx, row: row, lineage: lineage} do
      for word <- [
            String.duplicate("a", 250) <> <<1>> <> "TAIL",
            "tab\there",
            <<0xC2, 0x85>>,
            "del\x7F"
          ] do
        opts = %{rows: 2, cols: 2, args: ["ok", word], epoch: row.epoch}
        assert {:error, :invalid_args} = Programs.start(turn_caller(ctx, lineage), row.id, opts)
        assert {:error, :invalid_args} = Programs.start(ctx, row.id, opts)
      end

      refute_received {:session, "open", _message, _fields}
    end

    test "names the row's epoch: a row changed since is not started",
         %{ctx: ctx, row: row, lineage: lineage} do
      assert {:error, {:invalid_argument, message}} =
               call(ctx, lineage, "start", %{"program" => row.id, "epoch" => row.epoch + 1})

      assert message == "The program changed since it was shown; ask again"
      refute_received {:session, "open", _message, _fields}
    end

    test "a turn holds four sessions at once, ended ones it has not stopped among them",
         %{ctx: ctx, row: row, lineage: lineage, fake: fake} do
      sessions = for _ <- 1..4, do: elem(start!(ctx, lineage, row), 0)
      Scripted.end_sessions(fake, row.id, 0)

      eventually(
        fn -> Enum.all?(sessions, &(:sys.get_state(terminal(&1)).ended == :exited)) end,
        "the programs to exit"
      )

      assert {:error, {:invalid_argument, message}} =
               call(ctx, lineage, "start", %{"program" => row.id, "epoch" => row.epoch})

      assert message == "This turn already runs 4 programs; stop one first"

      stopped = call(ctx, lineage, "stop", %{"session" => hd(sessions)})
      assert {:ok, %{stopped: :already_gone}} = stopped
      held("stop", "stopped", stopped)

      start!(ctx, lineage, row)
    end

    test "a stop that answered has freed its slot before its session's process is gone, " <>
           "an ended session's and a running one's",
         %{ctx: ctx, row: row, lineage: lineage, fake: fake} do
      sessions = for _ <- 1..4, do: elem(start!(ctx, lineage, row), 0)
      Scripted.end_sessions(fake, row.id, 0)

      eventually(
        fn -> Enum.all?(sessions, &(:sys.get_state(terminal(&1)).ended == :exited)) end,
        "the programs to exit"
      )

      # The registry drops a dead process's name once it reads its exit:
      # held, it reads none, so only the stop itself can free the slot.
      partition = Process.whereis(Opus.Programs.Registry.PIDPartition0)
      :ok = :sys.suspend(partition)

      try do
        assert {:ok, %{stopped: :already_gone}} =
                 call(ctx, lineage, "stop", %{"session" => hd(sessions)})

        {running, _open, _answer} = start!(ctx, lineage, row)
        stopped = call(ctx, lineage, "stop", %{"session" => running})
        assert {:ok, %{stopped: :closed}} = stopped
        held("stop", "stopped", stopped)
        start!(ctx, lineage, row)
      after
        :sys.resume(partition)
      end
    end

    test "a stop of a program that exited says gone only once its close is confirmed",
         %{ctx: ctx, row: row, lineage: lineage, fake: fake} do
      {id, _open, _answer} = start!(ctx, lineage, row)
      Scripted.refuse_once(fake, "close", "internal")
      Scripted.end_sessions(fake, row.id, 0)
      assert_receive {:session, "close", _message, _fields}, 5_000
      eventually(fn -> :sys.get_state(terminal(id)).ended == :exited end, "the program to exit")

      Scripted.refuse_once(fake, "close", "internal")
      assert {:error, _unanswered} = call(ctx, lineage, "stop", %{"session" => id})
      assert {:ok, %{stopped: :already_gone}} = call(ctx, lineage, "stop", %{"session" => id})
    end

    test "a stop the backend left unanswered keeps its slot while its session's process lives",
         %{ctx: ctx, row: row, lineage: lineage, fake: fake} do
      [stopped | _] = for _ <- 1..4, do: elem(start!(ctx, lineage, row), 0)

      running = fn ->
        length(for {_id, %{running: true}} <- Scripted.sessions(fake, row.id), do: 1)
      end

      assert running.() == 4

      # Held, the registry reads no exit, so the slot stays the stopped
      # session's as long as its process would live.
      partition = Process.whereis(Opus.Programs.Registry.PIDPartition0)
      :ok = :sys.suspend(partition)

      try do
        Scripted.refuse_once(fake, "close", "internal")
        assert {:error, _unanswered} = call(ctx, lineage, "stop", %{"session" => stopped})

        assert {:error, {:invalid_argument, message}} =
                 call(ctx, lineage, "start", %{"program" => row.id, "epoch" => row.epoch})

        assert message == "This turn already runs 4 programs; stop one first"
        assert running.() == 4
      after
        :sys.resume(partition)
      end
    end
  end

  describe "what a turn reads" do
    test "a start answers what its program printed once it paused, and a read reads on from next",
         %{ctx: ctx, row: row, lineage: lineage, fake: fake} do
      {id, _open, _answer} = start!(ctx, lineage, row)
      Scripted.write(fake, row.id, "\e[1mOwner\e[0m: cyfr")
      written(id, 1)

      waited = call(ctx, lineage, "wait", %{"session" => id, "after" => 0, "ms" => 5_000})
      assert {:ok, %{output: "Owner: cyfr\n", next: next, running: true}} = waited
      held("wait", "transcript", waited)

      Scripted.write(fake, row.id, "Stars: 3")

      assert {:ok, %{output: "Stars: 3\n", running: true}} =
               call(ctx, lineage, "wait", %{"session" => id, "after" => next, "ms" => 5_000})

      read = call(ctx, lineage, "read", %{"session" => id})
      assert {:ok, %{output: "Owner: cyfr\nStars: 3\n"}} = read
      held("read", "transcript", read)
    end

    test "a wait with nothing new answers when its time passes", %{
      ctx: ctx,
      row: row,
      lineage: lineage
    } do
      {id, _open, _answer} = start!(ctx, lineage, row)
      started = System.monotonic_time(:millisecond)

      assert {:ok, %{output: "", next: 0, running: true}} =
               call(ctx, lineage, "wait", %{"session" => id, "after" => 0, "ms" => 300})

      assert System.monotonic_time(:millisecond) - started >= 300
    end

    test "a wait that names no time waits as long as it takes, and answers its program's end",
         %{ctx: ctx, row: row, lineage: lineage, fake: fake} do
      {id, _open, _answer} = start!(ctx, lineage, row)
      wait = Task.async(fn -> call(ctx, lineage, "wait", %{"session" => id, "after" => 0}) end)

      # Held with no timer of its own: nothing but the run's end, or output
      # that pauses, answers it, however long that takes.
      [waiter] = eventually(fn -> waiters(id) end, "wait")
      assert waiter.timer == nil
      assert Task.yield(wait, 0) == nil

      Scripted.end_sessions(fake, row.id, 0)

      waited = Task.await(wait, 5_000)
      assert {:ok, %{output: "", running: false, ended: "exited"}} = waited
      held("wait", "transcript", waited)
    end

    test "a wait may name a time past thirty seconds",
         %{ctx: ctx, row: row, lineage: lineage, fake: fake} do
      {id, _open, _answer} = start!(ctx, lineage, row)
      ms = 30 * 60_000

      wait =
        Task.async(fn ->
          call(ctx, lineage, "wait", %{"session" => id, "after" => 0, "ms" => ms})
        end)

      [waiter] = eventually(fn -> waiters(id) end, "wait")
      assert Process.read_timer(waiter.timer) > 29 * 60_000

      Scripted.write(fake, row.id, "done")
      assert {:ok, %{output: "done\n", running: true}} = Task.await(wait, 5_000)
    end

    test "a wait its live terminal did not answer in time says the program is still running",
         %{ctx: ctx, row: row, lineage: lineage} do
      {id, _open, _answer} = start!(ctx, lineage, row)
      pid = terminal(id)
      :ok = :sys.suspend(pid)

      answer =
        try do
          call(ctx, lineage, "wait", %{"session" => id, "ms" => 0})
        after
          :sys.resume(pid)
        end

      assert answer ==
               {:error, {:invalid_argument, "The program is still running; wait on it again"}}

      assert {:ok, %{running: true}} = call(ctx, lineage, "read", %{"session" => id})
    end

    test "a wait on a session of the turn's whose process is gone answers that it ended",
         %{ctx: ctx, row: row, lineage: lineage} do
      {id, _open, _answer} = start!(ctx, lineage, row)

      # The run lost with its holder, as a restart of CYFR loses it.
      pid = terminal(id)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2_000

      assert {:error, {:invalid_argument, "The program is no longer running"}} =
               call(ctx, lineage, "wait", %{"session" => id, "after" => 0})

      # Another turn's call on it reads nothing of it.
      {_second, second} = turn!(ctx)

      assert {:error, {:not_found, _, _}} =
               call(ctx, second, "wait", %{"session" => id, "after" => 0, "ms" => 0})
    end

    test "keeps the last 256 KiB counted from the first byte, and answers 64 KiB a read",
         %{ctx: ctx, row: row, lineage: lineage, fake: fake} do
      {id, _open, _answer} = start!(ctx, lineage, row)
      line = String.duplicate("x", 1022)

      # 300 lines of 1024 bytes each, with their line ends.
      for _ <- 1..300, do: Scripted.write(fake, row.id, line)
      written(id, 300 * 1024)
      kept = 256 * 1024
      first = 300 * 1024 - kept

      assert {:ok, %{from: ^first, next: next, dropped: ^first, output: output}} =
               Programs.read(turn_caller(ctx, lineage), id, 0)

      assert next == first + 64 * 1024
      assert byte_size(output.bytes) == 64 * 1024

      assert {:ok, %{from: ^next, dropped: 0}} =
               Programs.read(turn_caller(ctx, lineage), id, next)

      assert {:ok, %{next: last, output: %{bytes: ""}}} =
               Programs.read(turn_caller(ctx, lineage), id, 400 * 1024)

      assert last == 300 * 1024
    end

    test "a send types at most 64 KiB, with Enter when asked",
         %{ctx: ctx, row: row, lineage: lineage} do
      {id, open, _answer} = start!(ctx, lineage, row)
      session = open["session"]

      sent =
        call(ctx, lineage, "send", %{
          "session" => id,
          "terminal_input" => "y",
          "enter" => true
        })

      assert {:ok, %{sent: 2}} = sent
      held("send", "sent", sent)

      encoded = Base.encode64("y\r")
      assert_receive {:session, "input", %{"session" => ^session, "bytes" => ^encoded}, _}, 2_000

      assert {:error, {:invalid_argument, "Too much to type at once"}} =
               call(ctx, lineage, "send", %{
                 "session" => id,
                 "terminal_input" => String.duplicate("a", 64 * 1024 + 1)
               })
    end

    test "the text has no escape sequences or controls, and its lines end in newlines" do
      assert Provider.text("\e]0;title\a\e[31mred\e[0m\r\nnext\rover\e(B\x07\x00 tab\tend") ==
               "red\nnext\nover tab\tend"

      assert Provider.text(<<"ok ", 0xFF, " done">>) == "ok � done"
    end
  end

  describe "its end" do
    test "a program that exits keeps its last output and its ending for its turn, and the turn's end ends it",
         %{ctx: ctx, row: row, lineage: lineage, fake: fake, turn: turn} do
      {id, open, _answer} = start!(ctx, lineage, row)
      session = open["session"]
      Scripted.write(fake, row.id, "done")
      written(id, 1)
      Scripted.end_sessions(fake, row.id, 0)

      assert_receive {:session, "close", %{"session" => ^session}, _}, 3_000

      assert {:ok, %{output: "done\n", running: false, ended: "exited"}} =
               call(ctx, lineage, "wait", %{"session" => id, "after" => 0, "ms" => 5_000})

      # It is no longer running for the person, and nothing types on it.
      assert {:ok, []} = Programs.running(ctx)

      assert {:error, {:invalid_argument, _}} =
               call(ctx, lineage, "send", %{"session" => id, "terminal_input" => "x"})

      pid = terminal(id)
      ref = Process.monitor(pid)
      :ok = Programs.end_turn(ctx.instance, ctx.athanor_id, turn.id)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    end

    # A memory limit's end is read as `memory`, whichever limit it was. Its
    # terminal stops as it ends, so the wait held on it is what reads it.
    test "a wait held on a program a memory limit ends answers it ended by memory",
         %{ctx: ctx, row: row, lineage: lineage, fake: fake} do
      {id, _open, _answer} = start!(ctx, lineage, row)
      wait = Task.async(fn -> call(ctx, lineage, "wait", %{"session" => id, "after" => 0}) end)
      [_waiter] = eventually(fn -> waiters(id) end, "wait")

      Scripted.end_sessions_for_memory(fake, row.id, :cap)

      waited = Task.await(wait, 5_000)
      assert {:ok, %{ended: "memory", running: false}} = waited
      held("wait", "transcript", waited)

      assert_receive %Cyfr.Bus.Program{kind: :ended, session: ^id, reason: {:ended_by, :cap}},
                     3_000
    end

    test "the turn's end ends a running session, and leaves another turn's",
         %{ctx: ctx, row: row, lineage: lineage, turn: turn} do
      {id, open, _answer} = start!(ctx, lineage, row)
      {_second, second} = turn!(ctx)
      {other, _open, _answer} = start!(ctx, second, row)
      session = open["session"]

      :ok = Programs.end_turn(ctx.instance, ctx.athanor_id, turn.id)
      assert_receive {:session, "close", %{"session" => ^session}, _}, 2_000
      assert_receive %Cyfr.Bus.Program{kind: :ended, session: ^id, reason: :standing}, 2_000
      assert {:ok, [%{session: ^other}]} = Programs.running(ctx)
    end

    test "a turn that ended without saying so ends its sessions at the next standing check",
         %{ctx: ctx, row: row, lineage: lineage, turn: turn} do
      {id, open, _answer} = start!(ctx, lineage, row)
      session = open["session"]
      send(terminal(id), :standing)
      assert {:ok, [_still]} = Programs.running(ctx)

      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
          set: [status: "cancelled"]
        )

      send(terminal(id), :standing)
      assert_receive {:session, "close", %{"session" => ^session}, _}, 2_000
    end
  end

  describe "what the tool declares" do
    test "every action of program declares what it answers" do
      [tool] = Provider.tools()
      assert Enum.all?(tool.operations, &match?([_ | _], Prima.Operation.entries(&1)))
    end

    # An answer's words name no action of the tool, its own included: a caller
    # shown one action learns of no other from what it answers. The words
    # read are the tool's own; its wait's woken entry is Prima's.
    test "no answer's description names an action of program" do
      [tool] = Provider.tools()
      actions = Enum.map(tool.operations, & &1.action)

      for op <- tool.operations,
          entry <- op.answers,
          word <- answer_words(entry) do
        refute word in actions, "#{op.action} #{entry.name}: #{word}"
      end
    end

    # Its wait may answer the woken string, no object, so neither the tool
    # as declared nor a chain's listing of it carries an output schema.
    test "the program tool carries no output schema, as declared or in a chain's listing" do
      [tool] = Provider.tools()
      refute Map.get(tool, :output_schema)
      assert Prima.Operation.output_schema(tool.operations) == nil

      assert [view] = Sanctum.Catalog.in_chain_view([tool])
      assert "wait" in Enum.map(view.operations, & &1.action)
      refute Map.get(view, :output_schema)
    end
  end

  describe "the person's browser" do
    test "is nothing of a turn's: it lists it not, may not start its row, reads nothing of it, and no turn's end ends it",
         %{ctx: ctx, turn: turn, lineage: lineage} do
      {:ok, browser} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: Programs.Definition.browser_name(),
          talk: "browser",
          home: "kept",
          command: "cyfr-browser",
          env: %{}
        })

      assert {:ok, id} =
               Programs.start(
                 Programs.browser(ctx.instance, ctx.athanor_id, ctx.user_id),
                 browser.id,
                 %{
                   rows: 50,
                   cols: 200,
                   args: [],
                   held_by: self()
                 }
               )

      key = key_of(id)
      assert_receive {:session, "open", %{"key" => ^key}, _fields}, 2_000

      assert {:ok, %{programs: programs}} = call(ctx, lineage, "list", %{})
      refute Enum.any?(programs, &(&1.id == browser.id))

      assert {:error, {:invalid_argument, sentence}} =
               call(ctx, lineage, "start", %{"program" => browser.id, "epoch" => browser.epoch})

      assert sentence =~ "Aqua's browser"

      caller = turn_caller(ctx, lineage)
      assert {:ok, []} = Programs.running(caller)
      assert {:error, :not_found} = Programs.read(caller, id, 0)
      assert {:error, :not_found} = Programs.input(caller, id, "typed")
      assert {:ok, :already_gone} = Programs.close(caller, id)

      set_status(turn, "completed")
      :ok = Programs.end_turn(ctx.instance, ctx.athanor_id, turn.id)
      # sleep-ok: 100 ms after the turn ended in which Aqua's browser session must not end
      Process.sleep(100)
      assert {:ok, [%{session: ^id, by: :browser}]} = Programs.running(ctx)
    end
  end

  # The words of an answer's description and its fields', at every depth.
  defp answer_words(%Prima.Arg{description: description, type: type}) do
    words = (description || "") |> String.downcase() |> String.split(~r/[^a-z_]+/, trim: true)

    words ++
      case type do
        {:record, fields} -> Enum.flat_map(fields, &answer_words/1)
        {kind, item} when kind in [:array, :map] -> answer_words(item)
        _scalar -> []
      end
  end
end
