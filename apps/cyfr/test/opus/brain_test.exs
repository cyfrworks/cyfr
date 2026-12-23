# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.BrainTest do
  @moduledoc """
  The brain holder (`Opus.Brain`) against the scripted backends service,
  the test playing the driver: it reads the lines the holder sends and
  writes the driver's into the session (`Cyfr.Test.ScriptedBackends`).

  A session opens fresh for a binding that proves a running turn, its
  driver's hello handed first; one command is written at a time, after
  the hello; each batch is handed whole and the next read only once the
  attendant says; a write is refused, with nothing written, for a binding
  of another athanor, person, row or epoch, a moved fence, a moved
  generation, a step that is not the turn's decided `program.start` of
  that row and epoch, one closed denied or skipped, and a turn that is
  not running; a paused turn's
  proof writes a post or an answer of its own work and nothing else; a
  stale open ends no successor. A start writes the caller's configuration
  unchanged, the member's access among it, and a work is written to the
  process that started. A line that does not read, one past the bound, one lost
  unread, a read the box refuses, the row's change, the driver's end, a
  lost answer to a write and a take-over each end the session, its box
  session closed. A holder of one command ends as well on its caller's
  exit, shutdown and its deadline, and on each end its session is closed
  and its owner and claim are given back. A program whose turn is over
  waits two minutes for the thread's next, which goes on with it when a
  start of that turn would open the same; it is ended when it does
  something meanwhile and by whatever needs its row, and tells its keeper
  alone what it goes on with, whose it is, and how it ended.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import Prima.Test.Wait

  alias Arca.TurnStorage
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Opus.Brain
  alias Opus.Brain.Wire

  @root :crypto.strong_rand_bytes(32)

  @listing %{
    models: [
      %{id: "opus", name: "Opus", efforts: ["low", "high"]},
      %{id: "haiku", name: "Haiku", efforts: []}
    ],
    access: [%{id: "default", name: "Default mode"}],
    default: nil
  }

  setup tags do
    Cyfr.Test.Sandbox.setup!(Map.take(tags, [:ownership_timeout, :timeout]))
    Arca.Cache.init()
    fake = Scripted.start(self(), @root)
    _controller = Scripted.supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000)
    assert_receive {:control, "reconcile", _message, _fields}, 2_000

    {ctx, _user} = person!("brain-person")
    row = brain_row!(ctx)
    {turn, thread} = turn!(ctx)
    step = start_step!(ctx, turn, row)

    binding = %{
      ctx: ctx,
      thread_id: thread.id,
      agent: turn.agent,
      turn_id: turn.id,
      origin: turn.origin,
      fence: turn.fence,
      step: step.id,
      row_id: row.id,
      epoch: row.epoch,
      generation: thread.brain_generation,
      admits?: fn -> true end
    }

    {:ok, fake: fake, ctx: ctx, row: row, turn: turn, thread: thread, binding: binding}
  end

  defp person!(key) do
    {:ok, user} = Sanctum.Test.People.linked(%{id: key, provider: "local", verified: true})
    athanor = Sanctum.Test.People.athanor!(user)

    ctx = %{
      Sanctum.TestContext.local(:prism)
      | user_id: user.id,
        athanor_id: athanor.id,
        permissions: MapSet.new([:*])
    }

    {ctx, user}
  end

  defp brain_row!(ctx, name \\ "claude-code") do
    {:ok, row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        talk: "brain",
        home: "kept",
        command: "cyfr-claude-code claude",
        env: %{}
      })

    row
  end

  defp turn!(ctx) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "work on it"},
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    running!(ctx, turn)
    {:ok, turn} = TurnStorage.get(actor, turn.id)
    {:ok, thread} = Arca.ThreadStorage.get(actor, thread.id)
    {turn, thread}
  end

  # Running under its athanor's standing, as a start leaves it
  # (`TurnStorage.start/3`): the generation it was admitted at.
  defp running!(ctx, turn) do
    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)
    set_turn(turn, status: "running", athanor_generation: grant.generation)
  end

  # The step that admitted the program's start, as the loop records and
  # decides one: the model's `program.start` of `row` at its epoch, its
  # `tool_call` row and its step written as a response's call, and
  # dispatched, which the loop does only once it decided the call.
  defp start_step!(ctx, turn, row, opts \\ []) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, model} = TurnStorage.put_step(actor, turn.id, %{kind: "model", fence: turn.fence})

    args =
      Keyword.get(opts, :args, %{"action" => "start", "program" => row.id, "epoch" => row.epoch})

    call_id = "call_#{System.unique_integer([:positive])}"

    {:ok, %{asks: [%{step: step}]}} =
      TurnStorage.commit_events(
        actor,
        %{thread: turn.thread_id, agent: turn.agent, turn: %{id: turn.id, fence: turn.fence}},
        %{
          events: [
            {:ask,
             %{
               kind: "tool",
               tool: "program",
               action: "start",
               idempotency_key: "call:#{turn.id}:#{model.id}:#{call_id}",
               call: %{
                 kind: "tool_call",
                 content: "program",
                 payload: %{
                   "tool_call_id" => call_id,
                   "name" => "program",
                   "tool" => "program",
                   "action" => "start",
                   "arguments" => args,
                   "step_id" => model.id
                 }
               }
             }}
          ],
          position: {:step, model.id}
        }
      )

    # A step's dispatch carries the turn's effect: it stands on the turn's
    # stamp.
    {:ok, step} =
      TurnStorage.dispatch_step(actor, step.id, %{
        fence: turn.fence,
        grant: :stored,
        verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
      })

    step
  end

  # The thread's turn over, and the next one addressed to `agent`.
  defp next_turn!(ctx, thread_id, turn, agent) do
    set_turn(turn, status: "completed")

    {:ok, %{turn: later}} =
      TurnStorage.accept_message(Sanctum.Context.actor(ctx), thread_id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "#{agent}, go on"},
        turn: %{agent: agent, requested_by: ctx.user_id, origin: :interactive}
      })

    later
  end

  # `turn` running with its `program.start` of `row` admitted: its binding.
  defp admitted!(ctx, binding, turn, row) do
    running!(ctx, turn)
    {:ok, turn} = TurnStorage.get(Sanctum.Context.actor(ctx), turn.id)
    step = start_step!(ctx, turn, row)

    %{
      binding
      | agent: turn.agent,
        turn_id: turn.id,
        fence: turn.fence,
        step: step.id,
        row_id: row.id,
        epoch: row.epoch
    }
  end

  # The opens and closes the service saw so far, dropped.
  defp flush_opens_and_closes do
    receive do
      {:session, op, _wire, _fields} when op in ["open", "close"] -> flush_opens_and_closes()
    after
      0 -> :ok
    end
  end

  # The next `count` opens and closes the service saw, in its order.
  defp opens_and_closes(count) do
    for _ <- 1..count do
      receive do
        {:session, op, wire, _fields} when op in ["open", "close"] -> {op, wire}
      after
        5_000 -> flunk("the service saw no open or close")
      end
    end
  end

  # The driver accepts the command `id` just written, and the holder
  # reads it.
  defp accepted!(fake, row, brain, id, boot \\ "boot-one") do
    say(fake, row, %{"t" => "accepted", "id" => id})
    assert {^boot, [{seq, %{"t" => "accepted", "id" => ^id}}]} = batch(brain)
    :ok = Brain.read_on(brain, boot, seq)
  end

  # A step written by hand, for the steps that are no decided start.
  defp bare_step!(ctx, turn, attrs \\ %{}) do
    {:ok, step} =
      TurnStorage.put_step(
        Sanctum.Context.actor(ctx),
        turn.id,
        Map.merge(
          %{
            kind: "tool",
            tool: "program",
            action: "start",
            dispatch_state: "dispatched",
            fence: turn.fence
          },
          attrs
        )
      )

    step
  end

  defp set_turn(turn, fields),
    do:
      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id), set: fields)

  # The driver writes `event` into the session.
  defp say(fake, row, event) when is_map(event),
    do: Scripted.write(fake, row.id, Jason.encode!(event))

  defp say(fake, row, line) when is_binary(line), do: Scripted.write(fake, row.id, line)

  defp hello(boot \\ "boot-one"),
    do: %{"t" => "hello", "v" => Wire.version(), "driver" => "cyfr-claude-code", "boot" => boot}

  # The next batch handed to this attendant.
  defp batch({_pid, ref}) do
    assert_receive {Brain, ^ref, {:lines, boot, lines}}, 5_000
    {boot, lines}
  end

  defp sent do
    assert_receive {:session, "send", %{"lines" => [line]}, _fields}, 5_000
    Jason.decode!(line)
  end

  defp refute_sent, do: refute_received({:session, "send", _wire, _fields})

  # A held session past its hello, the hello's batch taken.
  defp opened!(fake, row, binding, boot \\ "boot-one") do
    {:ok, brain} = Brain.open(binding)
    say(fake, row, hello(boot))
    assert {^boot, [{1, %{"t" => "hello"}}]} = batch(brain)
    :ok = Brain.read_on(brain, boot, 1)
    brain
  end

  # A held session whose harness has started.
  defp started!(fake, row, binding, config \\ %{}, gen \\ 0) do
    brain = opened!(fake, row, binding)
    assert :ok = Brain.write(brain, binding, %{"t" => "start", "gen" => gen, "config" => config})
    assert %{"t" => "start"} = sent()
    harness_started!(fake, row, brain)
  end

  # The driver answers the start just written, and the holder reads it.
  defp harness_started!(fake, row, brain, boot \\ "boot-one", says \\ %{}) do
    started = %{
      "t" => "started",
      "session" => "4b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30",
      "fresh" => true,
      "held" => []
    }

    say(fake, row, Map.merge(started, says))

    assert {^boot, [{seq, %{"t" => "started"}}]} = batch(brain)
    :ok = Brain.read_on(brain, boot, seq)
    brain
  end

  defp post(binding, id \\ "stp_post", work \\ nil),
    do: %{
      "t" => "post",
      "id" => id,
      "work" => work || binding.turn_id,
      "content" => [%{"type" => "text", "text" => "hi"}]
    }

  defp set_generation(thread, generation),
    do:
      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
          set: [brain_generation: generation]
        )

  defp running_sessions(fake, row),
    do: fake |> Scripted.sessions(row.id) |> Enum.filter(fn {_id, s} -> s.running end)

  describe "a session" do
    test "a start of another generation than the binding's writes nothing", %{
      fake: fake,
      row: row,
      binding: binding
    } do
      brain = opened!(fake, row, binding, "boot-one")

      assert Brain.write(brain, binding, %{
               "t" => "start",
               "gen" => binding.generation + 1,
               "config" => %{}
             }) ==
               {:error, :not_this_generation}

      refute_sent()
    end

    test "opens a fresh run session of the driver in the row's kept folder, its hello handed first",
         %{fake: fake, row: row, binding: binding} do
      {:ok, brain} = Brain.open(binding)
      assert_receive {:session, "open", open, _fields}, 5_000
      assert %{"mode" => "run", "home_id" => home, "key" => "brain-" <> _, "argv" => []} = open
      assert home == Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), row.id)

      # Nothing is written before the driver's hello.
      assert Brain.write(brain, binding, %{"t" => "start", "gen" => 0, "config" => %{}}) ==
               {:error, :busy}

      refute_sent()

      say(fake, row, hello())
      assert {"boot-one", [{1, %{"t" => "hello", "boot" => "boot-one"}}]} = batch(brain)
    end

    test "a holder handed a grant of a boot the service has left opens under the one it runs",
         %{fake: fake, row: row, binding: binding} do
      owner = %{
        instance: binding.ctx.instance,
        athanor_id: row.athanor_id,
        server_id: row.id,
        epoch: row.epoch
      }

      # A live owner answers the brain's hold at once, with the boot it was synced under.
      assert {:ok, %{boot: "bb_first"}} = Opus.Programs.hold(owner)
      Scripted.restart(fake, "bb_second")

      assert {:ok, _brain} = Brain.open(binding)
      assert_receive {:session, "open", _open, %{boot: "bb_second"}}, 5_000
      assert [_one] = running_sessions(fake, row)
    end

    test "a driver whose hello names an older version is ended as an old driver before " <>
           "anything is written to it",
         %{fake: fake, row: row, binding: binding} do
      {:ok, {pid, ref} = brain} = Brain.open(binding)
      monitor = Process.monitor(pid)
      say(fake, row, %{hello() | "v" => Wire.version() - 1})
      assert_receive {Brain, ^ref, {:ended, :old_driver}}, 5_000
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 5_000
      refute_received {Brain, ^ref, {:lines, _boot, _lines}}

      assert Brain.write(brain, binding, %{
               "t" => "start",
               "gen" => 0,
               "config" => %{"access" => "default"}
             }) ==
               {:error, :unavailable}

      refute_sent()
      assert running_sessions(fake, row) == []
    end

    test "writes one command at a time: the next only once the last is answered",
         %{fake: fake, row: row, binding: binding} do
      brain = opened!(fake, row, binding)
      assert :ok = Brain.write(brain, binding, %{"t" => "start", "gen" => 0, "config" => %{}})
      assert %{"t" => "start", "gen" => 0} = sent()
      assert Brain.write(brain, binding, post(binding)) == {:error, :busy}
      refute_sent()

      say(fake, row, %{
        "t" => "started",
        "session" => "4b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30",
        "fresh" => true,
        "held" => []
      })

      {_boot, [{seq, _started}]} = batch(brain)
      :ok = Brain.read_on(brain, "boot-one", seq)
      assert :ok = Brain.write(brain, binding, post(binding))
      assert %{"t" => "post", "id" => "stp_post"} = sent()
      assert Brain.write(brain, binding, post(binding, "stp_second")) == {:error, :busy}
      say(fake, row, %{"t" => "accepted", "id" => "stp_post"})
      {_boot, [{seq, _accepted}]} = batch(brain)
      :ok = Brain.read_on(brain, "boot-one", seq)
      assert :ok = Brain.write(brain, binding, post(binding, "stp_second"))
    end

    test "a post answered later is answered: an ask's answer is written straight after it",
         %{fake: fake, row: row, binding: binding} do
      brain = started!(fake, row, binding)
      assert :ok = Brain.write(brain, binding, post(binding))
      assert %{"t" => "post", "id" => "stp_post"} = sent()

      say(fake, row, %{
        "t" => "ask",
        "gen" => 0,
        "work" => binding.turn_id,
        "ask" => "ask-1",
        "name" => "files",
        "arguments" => %{}
      })

      assert {"boot-one", [{seq, %{"t" => "ask"}}]} = batch(brain)
      :ok = Brain.read_on(brain, "boot-one", seq)
      say(fake, row, %{"t" => "later", "id" => "stp_post"})
      assert {"boot-one", [{seq, %{"t" => "later", "id" => "stp_post"}}]} = batch(brain)
      :ok = Brain.read_on(brain, "boot-one", seq)

      answer = %{
        "t" => "answer",
        "id" => "stp_answer",
        "ask" => "ask-1",
        "content" => "done",
        "is_error" => false
      }

      assert :ok = Brain.write(brain, binding, answer)
      assert %{"t" => "answer", "id" => "stp_answer"} = sent()
    end

    test "hands a batch whole and reads past it only once told", %{
      fake: fake,
      row: row,
      binding: binding
    } do
      brain = started!(fake, row, binding)

      # Both lines in one write, so the brain's read meets them together
      # and hands them as one batch.
      said = for n <- 1..2, do: %{"t" => "text", "gen" => 0, "message" => "m", "delta" => "#{n}"}
      Scripted.write_lines(fake, row.id, Enum.map(said, &Jason.encode!/1))

      {_boot, lines} = batch(brain)
      last = lines |> List.last() |> elem(0)
      say(fake, row, %{"t" => "text", "gen" => 0, "message" => "m", "delta" => "after"})
      refute_receive {Brain, _ref, {:lines, _boot, _lines}}, 300

      :ok = Brain.read_on(brain, "boot-one", last)
      assert {_boot, [{_seq, %{"delta" => "after"}}]} = batch(brain)
    end

    test "re-hands what the attendant did not commit, keeping each line's effect once",
         %{fake: fake, row: row, binding: binding} do
      brain = started!(fake, row, binding)

      ask = %{
        "t" => "ask",
        "gen" => 0,
        "work" => binding.turn_id,
        "ask" => "ask-1",
        "name" => "files",
        "arguments" => %{}
      }

      say(fake, row, ask)
      {_boot, [{ask_seq, _ask}]} = batch(brain)

      # The attendant committed only what came before the ask: it is handed again.
      :ok = Brain.read_on(brain, "boot-one", ask_seq - 1)
      assert {_boot, [{^ask_seq, %{"t" => "ask"}}]} = batch(brain)
      :ok = Brain.read_on(brain, "boot-one", ask_seq)

      answer = %{
        "t" => "answer",
        "id" => "stp_answer",
        "ask" => "ask-1",
        "content" => "done",
        "is_error" => false
      }

      assert :ok = Brain.write(brain, binding, answer)
      assert %{"t" => "answer"} = sent()
      say(fake, row, %{"t" => "accepted", "id" => "stp_answer"})
      {_boot, [{seq, _}]} = batch(brain)

      # What the attendant committed is never handed again, and an answered
      # ask is not answerable again.
      :ok = Brain.read_on(brain, "boot-one", ask_seq - 1)
      {_boot, _again} = batch(brain)
      :ok = Brain.read_on(brain, "boot-one", seq)

      assert Brain.write(brain, binding, %{answer | "id" => "stp_twice"}) ==
               {:error, :not_this_work}
    end
  end

  describe "what is known of the account" do
    # What one request needs is that request's: another of the program's
    # models may need no sign-in, so neither a start nor a refused post says
    # anything of the program's account, whatever was known, nothing at all
    # among it, and a configured key and what it is for stand.
    test "a start and a refused post that need a sign-in say nothing of the program's account",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      known = fn ->
        Map.take(Brain.known(ctx, row.id, row.epoch), [:account, :plan, :connections])
      end

      signed_out = %{"account" => "signed_out", "version" => "2.1.323"}

      for stands <- [
            nil,
            %{account: :unknown},
            %{account: :key, connections: ["OpenAI"]},
            %{account: :signed_in, plan: "max"},
            %{account: :signed_out}
          ] do
        if stands, do: Scripted.stands!(ctx, row, stands)
        before = known.()
        brain = opened!(fake, row, binding)
        assert :ok = Brain.write(brain, binding, %{"t" => "start", "gen" => 0, "config" => %{}})
        assert %{"t" => "start"} = sent()
        harness_started!(fake, row, brain, "boot-one", signed_out)
        assert known.() == before

        # A program nothing was known of is known to be there, and each page
        # that shows it asks.
        unless stands,
          do: assert(%{program: :available, unsaid: true} = Brain.known(ctx, row.id, row.epoch))

        assert :ok = Brain.write(brain, binding, post(binding))
        assert %{"t" => "post", "id" => id} = sent()
        refused = %{"t" => "refused", "id" => id, "reason" => "Sign it in."}
        say(fake, row, Map.put(refused, "account", "signed_out"))
        assert {"boot-one", [{seq, %{"t" => "refused"}}]} = batch(brain)
        :ok = Brain.read_on(brain, "boot-one", seq)
        assert known.() == before
        :ok = Brain.close(brain)
      end
    end

    # A program that starts, or runs a turn, is not signed out, whoever
    # signed it in: that stands no more, and each page hears it and asks.
    # Only a status says that it is signed in.
    for ran <- [:start, :turn] do
      @tag ran: ran
      test "a #{ran} that ran takes back a known sign-out, and says no sign-in",
           %{fake: fake, ctx: ctx, row: row, binding: binding, ran: ran} do
        actor = Sanctum.Context.actor(ctx)
        :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.program_rows(actor))
        if ran == :start, do: Scripted.stands!(ctx, row, account: :signed_out)
        brain = started!(fake, row, binding)

        if ran == :turn do
          Scripted.stands!(ctx, row, account: :signed_out)
          idle = %{"t" => "idle", "gen" => 0, "work" => binding.turn_id, "answered" => []}
          say(fake, row, Map.put(idle, "stop", "end_turn"))
          assert {"boot-one", [{_seq, %{"t" => "idle"}}]} = batch(brain)
        end

        assert_receive %Cyfr.Bus.ProgramRows{kind: :changed}, 5_000
        assert %{account: nil, unsaid: true} = Brain.known(ctx, row.id, row.epoch)
      end
    end

    test "a start's version is known, and a start that names none leaves it",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      version = fn -> Brain.known(ctx, row.id, row.epoch).version end
      assert version.() == nil

      for {says, known} <- [
            {%{"version" => "2.1.323"}, "2.1.323"},
            {%{}, "2.1.323"},
            {%{"version" => "2.1.337"}, "2.1.337"}
          ] do
        brain = opened!(fake, row, binding)
        assert :ok = Brain.write(brain, binding, %{"t" => "start", "gen" => 0, "config" => %{}})
        assert %{"t" => "start"} = sent()
        harness_started!(fake, row, brain, "boot-one", says)
        assert version.() == known, inspect(says)
        :ok = Brain.close(brain)
      end
    end

    test "a start's version that is no version is not known, and leaves the one known",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      version = fn -> Brain.known(ctx, row.id, row.epoch).version end

      for {says, known} <- [
            {"2.1.345+https://example.invalid/?key=SAMPLE-ONLY-123", nil},
            {"2.1.323", "2.1.323"},
            {"2.1.337\e[31m-red", "2.1.323"}
          ] do
        brain = opened!(fake, row, binding)
        assert :ok = Brain.write(brain, binding, %{"t" => "start", "gen" => 0, "config" => %{}})
        assert %{"t" => "start"} = sent()
        harness_started!(fake, row, brain, "boot-one", %{"version" => says})
        assert version.() == known, inspect(says)
        :ok = Brain.close(brain)
      end
    end

    for before <- [nil, :signed_out, :signed_in] do
      @tag before: before
      test "an authentication error, an account read's failure and an idle after an error " <>
             "neither set nor clear it, known #{inspect(before)}",
           %{fake: fake, ctx: ctx, row: row, binding: binding, before: before} do
        known = fn -> Brain.known(ctx, row.id, row.epoch).account end
        brain = started!(fake, row, binding)
        if before, do: Scripted.stands!(ctx, row, account: before)

        assert :ok = Brain.write(brain, binding, post(binding))
        assert %{"t" => "post", "id" => id} = sent()
        work = %{"gen" => 0, "work" => binding.turn_id}

        for event <- [
              %{"t" => "refused", "id" => id, "reason" => "The account could not be read."},
              Map.merge(work, %{
                "t" => "error",
                "type" => "authentication",
                "message" => "Refused."
              }),
              Map.merge(work, %{"t" => "idle", "answered" => [], "stop" => "error"})
            ] do
          say(fake, row, event)
          type = event["t"]
          assert {"boot-one", [{seq, %{"t" => ^type}}]} = batch(brain)
          :ok = Brain.read_on(brain, "boot-one", seq)
          assert known.() == before
        end
      end
    end
  end

  describe "the configuration" do
    # What a caller names: the member's model and options, its access
    # among them.
    @named %{
      "model" => "opus",
      "effort" => "high",
      "access" => "default"
    }

    test "a start writes the caller's configuration unchanged, its access among it",
         %{fake: fake, row: row, binding: binding} do
      brain = opened!(fake, row, binding)
      start = %{"t" => "start", "gen" => 0, "config" => @named}
      assert :ok = Brain.write(brain, binding, start)
      assert sent() == start
      harness_started!(fake, row, brain)
      work = %{"t" => "work", "id" => "stp_work", "work" => binding.turn_id}
      [{running, _}] = running_sessions(fake, row)
      assert :ok = Brain.write(brain, binding, work)
      assert sent() == work
      accepted!(fake, row, brain, work["id"], "boot-one")
      assert [{^running, %{running: true}}] = running_sessions(fake, row)
    end
  end

  describe "the binding to admitted work" do
    setup %{fake: fake, row: row, binding: binding} do
      {:ok, brain: started!(fake, row, binding)}
    end

    test "a completed turn cannot reopen its driver", %{binding: binding, turn: turn} do
      set_turn(turn, status: "completed")
      flush_opens_and_closes()

      assert Brain.open(binding) == {:error, {:not_admitted, :not_running}}
      refute_received {:session, "open", _wire, _fields}
    end

    test "a binding that proves the running turn writes", %{brain: brain, binding: binding} do
      assert :ok = Brain.write(brain, binding, post(binding))
      assert %{"t" => "post"} = sent()
    end

    test "another athanor, person, thread, row or epoch writes nothing",
         %{brain: brain, binding: binding, ctx: ctx} do
      {other_ctx, _} = person!("brain-other-person")
      other_row = brain_row!(ctx, "another-brain")

      for {binding, reason} <- [
            {%{binding | ctx: other_ctx}, :wrong_place},
            # A person of another athanor does not stand in this one.
            {%{binding | ctx: %{ctx | user_id: elem(person!("brain-third"), 0).user_id}},
             :not_standing},
            {%{binding | row_id: other_row.id}, :wrong_place},
            {%{binding | epoch: binding.epoch + 1}, :wrong_place},
            {%{binding | thread_id: "thr_other"}, :wrong_place}
          ] do
        assert Brain.write(brain, binding, post(binding)) == {:error, {:not_admitted, reason}}
      end

      refute_sent()
    end

    test "a turn another person asked for writes nothing", %{
      brain: brain,
      binding: binding,
      turn: turn
    } do
      set_turn(turn, requested_by: "usr_another")

      assert Brain.write(brain, binding, post(binding)) ==
               {:error, {:not_admitted, :wrong_person}}

      refute_sent()
    end

    test "a turn of another origin writes nothing", %{brain: brain, binding: binding} do
      assert Brain.write(brain, %{binding | origin: "scheduled"}, post(binding)) ==
               {:error, {:not_admitted, :wrong_origin}}

      refute_sent()
    end

    test "a stopped turn's start writes nothing", %{
      brain: brain,
      binding: binding,
      ctx: ctx,
      turn: turn
    } do
      # A stop retires the turn: it passes on the turn's stamp alone.
      {:ok, _turn} =
        TurnStorage.supersede(Sanctum.Context.actor(ctx), turn.id, %{
          fence: turn.fence,
          grant: :stored,
          verify: &Sanctum.ExecutionStanding.stamp_only/1
        })

      {:ok, stopped} = TurnStorage.get(Sanctum.Context.actor(ctx), turn.id)

      assert Brain.write(brain, %{binding | fence: stopped.fence}, post(binding)) ==
               {:error, {:not_admitted, :stopped}}

      refute_sent()
    end

    test "a changed row epoch writes nothing", %{brain: brain, binding: binding, row: row} do
      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^row.id),
          inc: [epoch: 1]
        )

      assert Brain.write(brain, binding, post(binding)) == {:error, {:not_admitted, :row_changed}}
      refute_sent()
    end

    test "a disabled row writes nothing", %{brain: brain, binding: binding, row: row} do
      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^row.id),
          set: [enabled: false]
        )

      assert Brain.write(brain, binding, post(binding)) == {:error, {:not_admitted, :disabled}}
      refute_sent()
    end

    test "a stale turn fence writes nothing", %{brain: brain, binding: binding, turn: turn} do
      set_turn(turn, fence: turn.fence + 1)
      assert Brain.write(brain, binding, post(binding)) == {:error, {:not_admitted, :superseded}}
      refute_sent()
    end

    test "a moved session generation writes nothing", %{
      brain: brain,
      binding: binding,
      thread: thread
    } do
      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
          inc: [brain_generation: 1]
        )

      assert Brain.write(brain, binding, post(binding)) ==
               {:error, {:not_admitted, :generation_moved}}

      refute_sent()
    end

    test "a step whose call started another program, or this one at another epoch, writes nothing",
         %{brain: brain, binding: binding, ctx: ctx, turn: turn, row: row} do
      other = brain_row!(ctx, "another")

      for args <- [
            %{"action" => "start", "program" => other.id, "epoch" => other.epoch},
            %{"action" => "start", "program" => row.id, "epoch" => row.epoch + 1}
          ] do
        step = start_step!(ctx, turn, row, args: args)

        assert Brain.write(brain, %{binding | step: step.id}, post(binding)) ==
                 {:error, {:not_admitted, :not_this_program}}
      end

      refute_sent()
    end

    test "the attendant's veto writes nothing, whatever the stored decision says", %{
      brain: brain,
      binding: binding
    } do
      assert Brain.write(brain, %{binding | admits?: fn -> false end}, post(binding)) ==
               {:error, {:not_admitted, :vetoed}}

      refute_sent()
    end

    test "a step that is not the turn's decided program.start writes nothing",
         %{brain: brain, binding: binding, ctx: ctx, turn: turn} do
      proposed = bare_step!(ctx, turn, %{dispatch_state: "proposed"})
      other = bare_step!(ctx, turn, %{tool: "files", action: "read"})
      {:ok, %{turn: elsewhere}} = elsewhere_turn(ctx)
      foreign = bare_step!(ctx, elsewhere)
      unrecorded = bare_step!(ctx, turn)

      for {step, reason} <- [
            {proposed.id, :not_decided},
            {other.id, :wrong_step},
            {foreign.id, :wrong_step},
            {unrecorded.id, :wrong_step},
            {"stp_none", :step_not_found}
          ] do
        assert Brain.write(brain, %{binding | step: step}, post(binding)) ==
                 {:error, {:not_admitted, reason}}
      end

      refute_sent()
    end

    test "a start closed denied or skipped writes nothing; one closed ok writes",
         %{brain: brain, binding: binding, ctx: ctx, turn: turn, row: row} do
      closed = fn outcome ->
        step = start_step!(ctx, turn, row)

        {:ok, _closed} =
          TurnStorage.close_step(Sanctum.Context.actor(ctx), step.id, outcome, %{
            fence: turn.fence,
            grant: :stored,
            verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
          })

        %{binding | step: step.id}
      end

      for outcome <- ["denied", "skipped"] do
        assert Brain.write(brain, closed.(outcome), post(binding)) ==
                 {:error, {:not_admitted, :not_allowed}}
      end

      refute_sent()

      assert :ok = Brain.write(brain, closed.("ok"), post(binding))
      assert %{"t" => "post", "id" => "stp_post"} = sent()
    end

    test "a person who no longer stands writes nothing", %{
      brain: brain,
      binding: binding,
      ctx: ctx
    } do
      {1, _} =
        Arca.Repo.update_all(from(a in Arca.Schemas.Athanor, where: a.id == ^ctx.athanor_id),
          set: [status: "archived"]
        )

      assert Brain.write(brain, binding, post(binding)) ==
               {:error, {:not_admitted, :not_standing}}

      refute_sent()
    end

    test "a post of another work, or an answer to an ask of another work, writes nothing",
         %{brain: brain, binding: binding, fake: fake, row: row} do
      assert Brain.write(brain, binding, post(binding, "stp_post", "trn_other")) ==
               {:error, :not_this_work}

      say(fake, row, %{
        "t" => "ask",
        "gen" => 0,
        "work" => "trn_other",
        "ask" => "ask-other",
        "name" => "files",
        "arguments" => %{}
      })

      say(fake, row, %{
        "t" => "ask",
        "gen" => 0,
        "ask" => "ask-none",
        "name" => "files",
        "arguments" => %{}
      })

      {_boot, lines} = batch(brain)
      :ok = Brain.read_on(brain, "boot-one", lines |> List.last() |> elem(0))

      for ask <- ["ask-other", "ask-none", "ask-never-shown"] do
        answer = %{
          "t" => "answer",
          "id" => "stp_a",
          "ask" => ask,
          "content" => "x",
          "is_error" => false
        }

        assert Brain.write(brain, binding, answer) == {:error, :not_this_work}
      end

      refute_sent()
    end
  end

  describe "a paused turn's narrow proof" do
    # The pause, a turn's one wait on its person (a call whose outcome is
    # unknown): the program's start or work is refused while it holds, the
    # same one written once the turn runs again, so the pause alone
    # refused it.
    test "on a pause, delivers a post or an answer of its own work, and neither starts nor works",
         %{fake: fake, row: row, binding: binding, turn: turn} do
      brain = opened!(fake, row, binding)
      set_turn(turn, status: "paused")

      start = %{"t" => "start", "gen" => 0, "config" => %{}}
      assert Brain.write(brain, binding, start) == {:error, {:not_admitted, :paused}}
      refute_sent()

      set_turn(turn, status: "running")
      assert :ok = Brain.write(brain, binding, start)
      assert sent() == start
      harness_started!(fake, row, brain)

      say(fake, row, %{
        "t" => "ask",
        "gen" => 0,
        "work" => binding.turn_id,
        "ask" => "ask-1",
        "name" => "files",
        "arguments" => %{}
      })

      {_boot, [{seq, _}]} = batch(brain)
      :ok = Brain.read_on(brain, "boot-one", seq)
      set_turn(turn, status: "paused")

      work = %{"t" => "work", "id" => "stp_work", "work" => binding.turn_id}
      assert Brain.write(brain, binding, work) == {:error, {:not_admitted, :paused}}
      refute_sent()

      assert :ok = Brain.write(brain, binding, post(binding))
      assert sent() == post(binding)
      accepted!(fake, row, brain, "stp_post")

      answer = %{
        "t" => "answer",
        "id" => "stp_answer",
        "ask" => "ask-1",
        "content" => "x",
        "is_error" => false
      }

      assert :ok = Brain.write(brain, binding, answer)
      assert sent() == answer
      accepted!(fake, row, brain, "stp_answer")

      set_turn(turn, status: "running")
      assert :ok = Brain.write(brain, binding, work)
      assert sent() == work
    end

    test "opens nothing: a paused turn starts no driver", %{
      binding: binding,
      turn: turn
    } do
      set_turn(turn, status: "paused")
      assert Brain.open(binding) == {:error, {:not_admitted, :paused}}
      refute_received {:session, "open", _wire, _fields}
    end

    test "a take-over ends it", %{fake: fake, row: row, binding: binding, turn: turn} do
      brain = started!(fake, row, binding)
      set_turn(turn, status: "paused", fence: turn.fence + 1)
      assert Brain.write(brain, binding, post(binding)) == {:error, {:not_admitted, :superseded}}
      refute_sent()
    end
  end

  describe "a program's question to its person" do
    setup %{fake: fake, row: row, binding: binding} do
      {:ok, brain: started!(fake, row, binding)}
    end

    # The driver asks `question` in `work`; the holder has read it.
    defp asked!(fake, row, brain, work, question) do
      say(
        fake,
        row,
        Map.merge(%{"t" => "question", "gen" => 0, "question" => "q1", "work" => work}, question)
      )

      assert {boot, [{seq, %{"t" => "question"}}]} = batch(brain)
      :ok = Brain.read_on(brain, boot, seq)
    end

    defp reply(members),
      do:
        Map.merge(
          %{
            "t" => "reply",
            "id" => "rpl_#{System.unique_integer([:positive])}",
            "question" => "q1"
          },
          members
        )

    @choice %{
      "kind" => "choice",
      "text" => "Which?",
      "decline" => false,
      "options" => [%{"id" => "a", "label" => "A", "is" => "other"}]
    }

    test "a reply is its work's alone: one under another work is refused, nothing written", %{
      fake: fake,
      row: row,
      binding: binding,
      brain: brain
    } do
      asked!(fake, row, brain, "trn_another", @choice)
      chosen = %{"outcome" => "chosen", "choice" => "a"}
      assert Brain.write(brain, binding, reply(chosen)) == {:error, :not_this_work}
      refute_sent()

      say(fake, row, %{"t" => "unasked", "gen" => 0, "question" => "q1", "work" => "trn_another"})
      assert {boot, [{seq, %{"t" => "unasked"}}]} = batch(brain)
      :ok = Brain.read_on(brain, boot, seq)
      asked!(fake, row, brain, binding.turn_id, @choice)
      assert Brain.write(brain, binding, reply(chosen)) == :ok
      assert %{"t" => "reply", "choice" => "a"} = sent()
    end

    test "a form's values are held to its fields: a value that does not fit is refused, " <>
           "nothing written",
         %{fake: fake, row: row, binding: binding, brain: brain} do
      asked!(fake, row, brain, binding.turn_id, %{
        "kind" => "form",
        "decline" => true,
        "form" => %{
          "fields" => [
            %{
              "name" => "n",
              "title" => "How many?",
              "type" => "integer",
              "required" => true,
              "maximum" => 3
            },
            %{"name" => "e", "title" => "Email", "type" => "string", "format" => "email"},
            %{
              "name" => "p",
              "title" => "Which?",
              "type" => "enum",
              "options" => [%{"value" => "a", "label" => "A"}]
            }
          ]
        }
      })

      for values <- [
            %{},
            %{"n" => "2"},
            %{"n" => nil},
            %{"n" => 4},
            %{"n" => 2, "e" => "nobody"},
            %{"n" => 2, "p" => "z"},
            %{"n" => 2, "x" => "y"}
          ] do
        submitted = %{"outcome" => "submitted", "form" => values}

        assert Brain.write(brain, binding, reply(submitted)) == {:error, :unfit},
               inspect(values)

        refute_sent()
      end

      fits = %{"n" => 3, "e" => "ana@example.com", "p" => "a"}
      submitted = %{"outcome" => "submitted", "form" => fits}
      assert Brain.write(brain, binding, reply(submitted)) == :ok
      assert %{"t" => "reply", "form" => ^fits} = sent()
    end
  end

  describe "its end" do
    setup %{fake: fake, row: row, binding: binding} do
      {:ok, brain: started!(fake, row, binding)}
    end

    test "a line that does not read ends it and closes its session", %{
      fake: fake,
      row: row,
      brain: {pid, ref} = _brain
    } do
      monitor = Process.monitor(pid)
      say(fake, row, "Welcome to Claude Code")
      assert_receive {Brain, ^ref, {:ended, :unreadable}}, 5_000
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 5_000
      assert running_sessions(fake, row) == []
    end

    for {name, line} <- [
          {"an unknown message", ~s({"t":"shell","cmd":"rm -rf /"})},
          {"a command from the driver", ~s({"t":"post","id":"p","work":"w","content":[]})},
          {"a second hello", ~s({"t":"hello","v":#{Wire.version()},"driver":"d","boot":"b"})},
          {"a member beyond its message's", ~s({"t":"accepted","id":"p","thread":"thr_other"})}
        ] do
      test "#{name} ends it", %{fake: fake, row: row, brain: {_pid, ref}} do
        say(fake, row, unquote(line))
        assert_receive {Brain, ^ref, {:ended, :unreadable}}, 5_000
      end
    end

    test "a later that answers no post ends it, as an unknown answer does", %{
      fake: fake,
      row: row,
      binding: binding,
      brain: {_pid, ref} = brain
    } do
      work = %{"t" => "work", "id" => "stp_work", "work" => binding.turn_id}
      assert :ok = Brain.write(brain, binding, work)
      assert %{"t" => "work"} = sent()
      say(fake, row, %{"t" => "later", "id" => "stp_work"})
      assert_receive {Brain, ^ref, {:ended, :unreadable}}, 5_000
    end

    # Its reply could be no work's, so it would wait for an answer that
    # cannot reach it: the session ends, and the question with it.
    test "a program's question for no work ends it rather than wait", %{
      fake: fake,
      row: row,
      brain: {pid, ref}
    } do
      monitor = Process.monitor(pid)

      say(fake, row, %{
        "t" => "question",
        "gen" => 0,
        "question" => "q1",
        "kind" => "choice",
        "text" => "Which?",
        "decline" => false,
        "options" => [%{"id" => "a", "label" => "A", "is" => "other"}]
      })

      assert_receive {Brain, ^ref, {:ended, :unreadable}}, 5_000
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 5_000
      assert running_sessions(fake, row) == []
    end

    test "a later while no command is out ends it", %{fake: fake, row: row, brain: {_pid, ref}} do
      say(fake, row, %{"t" => "later", "id" => "stp_post"})
      assert_receive {Brain, ^ref, {:ended, :unreadable}}, 5_000
    end

    test "a line lost unread ends it", %{fake: fake, row: row, brain: {_pid, ref}} do
      Scripted.set(fake, :dropped, 2)
      say(fake, row, %{"t" => "text", "gen" => 0, "message" => "m", "delta" => "x"})
      assert_receive {Brain, ^ref, {:ended, :dropped}}, 5_000
    end

    for {code, reason} <- [{"unknown_session", :exited}, {"bad_request", :unavailable}] do
      test "a read the box refuses #{code} ends it, its session closed", %{
        fake: fake,
        row: row,
        brain: {pid, ref} = brain
      } do
        # The reader waits on the holder once it handed a batch, so the
        # next read is the one refused.
        say(fake, row, %{"t" => "text", "gen" => 0, "message" => "m", "delta" => "x"})
        assert {"boot-one", [{seq, %{"t" => "text"}}]} = batch(brain)
        monitor = Process.monitor(pid)
        Scripted.refuse_once(fake, "recv", unquote(code))
        :ok = Brain.read_on(brain, "boot-one", seq)
        assert_receive {Brain, ^ref, {:ended, unquote(reason)}}, 5_000
        assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 5_000
        assert_receive {:session, "close", _wire, _fields}, 5_000
        assert running_sessions(fake, row) == []
      end
    end

    test "the row's change ends it", %{ctx: ctx, row: row, brain: {_pid, ref}} do
      :ok = Opus.Programs.end_mounts(ctx.instance, ctx.athanor_id, row.id)
      assert_receive {Brain, ^ref, {:ended, :row_changed}}, 5_000
    end

    test "being told ends it, its session closed", %{
      fake: fake,
      row: row,
      brain: {_pid, ref} = brain
    } do
      :ok = Brain.close(brain)
      assert_receive {Brain, ^ref, {:ended, :closed}}, 5_000
      assert running_sessions(fake, row) == []
    end

    test "a close says unanswered while the box still owes it, to its attendant too", %{
      fake: fake,
      brain: {_pid, ref} = brain
    } do
      Scripted.refuse_once(fake, "close", "unavailable")
      assert Brain.close(brain) == {:error, :unanswered}
      assert_receive {Brain, ^ref, {:ended, reason}}, 2_000
      assert reason == :unanswered
    end

    test "its attendant is told closed only once the close is confirmed", %{
      fake: fake,
      brain: {_pid, ref} = brain
    } do
      Scripted.hold(fake, "close")
      closing = Task.async(fn -> Brain.close(brain) end)
      assert_receive {:held, "close", service}, 5_000
      refute_receive {Brain, ^ref, {:ended, _reason}}, 200
      send(service, :go)
      assert Task.await(closing) == :ok
      assert_receive {Brain, ^ref, {:ended, :closed}}, 2_000
    end

    test "a close of a dead holder waits on a replacement box for what the holder left", %{
      fake: fake,
      brain: {pid, _ref} = brain
    } do
      box = GenServer.whereis(Opus.Programs.via("local"))
      Scripted.hold(fake, "close", 50_000)
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 5_000
      assert_receive {:held, "close", first}, 5_000
      on_exit(fn -> send(first, :go) end)

      Scripted.hold(fake, "close", 40_000)
      down = Process.monitor(box)
      Process.exit(box, :kill)
      assert_receive {:DOWN, ^down, :process, ^box, _reason}, 5_000
      wait_until(fn -> GenServer.whereis(Opus.Programs.via("local")) not in [nil, box] end, 5_000)
      replacement = GenServer.whereis(Opus.Programs.via("local"))
      wait_until(fn -> :sys.get_state(replacement).boot != nil end, 5_000)

      closing = Task.async(fn -> Brain.close(brain) end)
      assert Task.yield(closing, 500) == nil, "a close was answered from an empty record"
      assert_receive {:held, "close", second}, 5_000
      send(second, :go)
      assert Task.await(closing) == :ok
    end

    test "a close of a holder that ended first waits on the close it left", %{
      fake: fake,
      brain: {pid, _ref} = brain
    } do
      Scripted.hold(fake, "close")
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 5_000
      assert_receive {:held, "close", service}, 5_000

      closing = Task.async(fn -> Brain.close(brain) end)
      assert Task.yield(closing, 200) == nil
      send(service, :go)
      assert Task.await(closing) == :ok
    end

    test "the attendant's exit ends it, its session closed", %{
      fake: fake,
      row: row,
      binding: binding
    } do
      test = self()

      attendant =
        spawn(fn ->
          {:ok, {pid, _ref}} = Brain.open(%{binding | fence: binding.fence})
          send(test, {:holder, pid})
          receive do: (:never -> :ok)
        end)

      # The test's own holder is replaced by the attendant's.
      assert_receive {:holder, pid}, 5_000
      monitor = Process.monitor(pid)
      Process.exit(attendant, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 5_000
      assert running_sessions(fake, row) == []
    end
  end

  describe "a sync of its owner under the same boot" do
    test "ends no opening session: it goes on under the new grant, reading on",
         %{fake: fake, row: row, binding: binding} do
      {:ok, {holder, ref} = brain} = Brain.open(binding)
      controller = GenServer.whereis(Opus.Programs.via("local"))
      Scripted.hold_again(controller)
      assert_receive {:control, "sync", _message, _fields}, 2_000

      wait_until(
        fn -> :sys.get_state(controller).inflight == nil end,
        2_000,
        "the sync to settle"
      )

      # What the sync told the holder is handled.
      :sys.get_state(holder)
      refute_received {Brain, ^ref, {:ended, _reason}}

      say(fake, row, hello())
      assert {"boot-one", [{1, %{"t" => "hello"}}]} = batch(brain)
      assert Process.alive?(holder)
    end
  end

  describe "a crash or a loss with a tool result outstanding" do
    setup %{fake: fake, row: row, binding: binding} do
      brain = started!(fake, row, binding)

      say(fake, row, %{
        "t" => "ask",
        "gen" => 0,
        "work" => binding.turn_id,
        "ask" => "ask-1",
        "name" => "files",
        "arguments" => %{}
      })

      {_boot, [{seq, _}]} = batch(brain)
      :ok = Brain.read_on(brain, "boot-one", seq)

      {:ok,
       brain: brain,
       answer: %{
         "t" => "answer",
         "id" => "stp_answer",
         "ask" => "ask-1",
         "content" => "x",
         "is_error" => false
       }}
    end

    test "a write whose answer is lost is uncertain, ends the session and is never written again",
         %{fake: fake, row: row, binding: binding, brain: {_pid, ref} = brain, answer: answer} do
      Scripted.set(fake, :reset_send, true)
      assert Brain.write(brain, binding, answer) == {:error, :uncertain}
      assert_receive {:session, "send", %{"lines" => [_line]}, _fields}, 5_000
      assert_receive {Brain, ^ref, {:ended, :interrupted}}, 5_000
      assert running_sessions(fake, row) == []
      assert Brain.write(brain, binding, answer) == {:error, :unavailable}
      refute_sent()
    end

    test "a send the service answers ended may follow its writing, so it is uncertain",
         %{fake: fake, row: row, binding: binding, brain: brain, answer: answer} do
      # The reader waits on the attendant once it handed a line, so the
      # send is the first to meet the ended process.
      say(fake, row, %{"t" => "text", "gen" => 0, "message" => "m", "delta" => "x"})
      assert {_boot, [{_seq, %{"t" => "text"}}]} = batch(brain)
      Scripted.end_sessions(fake, row.id)
      assert Brain.write(brain, binding, answer) == {:error, :uncertain}
    end

    test "a write whose holder died with the answer is uncertain",
         %{fake: fake, binding: binding, brain: {pid, _ref} = brain, answer: answer} do
      killer =
        Task.async(fn ->
          assert_receive {:held, "send", service}, 5_000
          Process.exit(pid, :kill)
          service
        end)

      # The attendant is blocked in the write when the service reports the hold.
      Scripted.set(fake, :test, killer.pid)
      Scripted.hold(fake, "send", 30_000)

      result = Brain.write(brain, binding, answer)
      send(Task.await(killer), :go)
      assert result == {:error, :uncertain}
    end

    test "a write whose answer outlasts the caller's wait is uncertain, never refused",
         %{binding: binding, brain: {pid, _ref} = brain, answer: answer} do
      # The holder is stopped with the write in its mailbox, past the
      # caller's own timeout, as one whose reply is late.
      true = :erlang.suspend_process(pid)

      try do
        assert Brain.write(brain, binding, answer) == {:error, :uncertain}
      after
        :erlang.resume_process(pid)
      end
    end

    test "the driver's death ends the session; nothing more is written",
         %{fake: fake, row: row, binding: binding, brain: {_pid, ref} = brain, answer: answer} do
      Scripted.end_sessions(fake, row.id)
      assert_receive {Brain, ^ref, {:ended, :exited}}, 5_000
      assert Brain.write(brain, binding, answer) == {:error, :unavailable}
      refute_sent()
    end

    test "a driver that says why it ends ends the session with that why, never its words",
         %{fake: fake, row: row, brain: {_pid, ref} = brain} do
      say(fake, row, %{"t" => "ending", "why" => "servers_unlisted"})
      {_boot, [{seq, %{"t" => "ending"}}]} = batch(brain)
      :ok = Brain.read_on(brain, "boot-one", seq)
      Scripted.end_sessions(fake, row.id)
      assert_receive {Brain, ^ref, {:ended, {:exited, :servers_unlisted}}}, 5_000
    end

    test "a second ending, or any line after one, is read past and changes nothing",
         %{fake: fake, row: row, binding: binding, brain: {_pid, ref} = brain} do
      say(fake, row, %{"t" => "ending", "why" => "ended"})
      {_boot, [{seq, %{"t" => "ending"}}]} = batch(brain)
      :ok = Brain.read_on(brain, "boot-one", seq)
      say(fake, row, %{"t" => "ending", "why" => "outdated"})

      say(fake, row, %{
        "t" => "said",
        "gen" => 0,
        "work" => binding.turn_id,
        "message" => "msg_after",
        "text" => "after its end"
      })

      Scripted.end_sessions(fake, row.id)
      assert_receive {Brain, ^ref, {:ended, {:exited, :ended}}}, 5_000
      refute_received {Brain, ^ref, {:lines, _boot, _lines}}
    end

    test "an ending outside the wire's endings is a line that does not read",
         %{fake: fake, row: row, brain: {_pid, ref}} do
      say(fake, row, %{"t" => "ending", "why" => "ENOENT /home/person/.config"})
      assert_receive {Brain, ^ref, {:ended, :unreadable}}, 5_000
    end

    test "a service that started again ends the session as restarted, not as the driver's exit",
         %{fake: fake, brain: {_pid, ref}} do
      Scripted.restart(fake, "bb_again")
      assert_receive {Brain, ^ref, {:ended, :restarted}}, 5_000
    end

    test "the holder's death closes its session, and the next opens a driver that has heard nothing",
         %{fake: fake, row: row, binding: binding, brain: {pid, _ref}} do
      [{first, _}] = running_sessions(fake, row)
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5_000
      # Killed outright, it closes nothing itself: the box closes what a
      # holder leaves, and a new holder opens afresh in any case.
      {:ok, _brain} = Brain.open(binding)
      assert_receive {:session, "open", _open, _fields}, 5_000
      assert [{second, _}] = running_sessions(fake, row)
      assert second != first
    end

    test "a take-over ends the old holder and stops its writes",
         %{
           fake: fake,
           row: row,
           binding: binding,
           turn: turn,
           brain: {old, ref} = brain,
           answer: answer
         } do
      # A successor raises the turn's fence as it takes the turn over.
      taken = %{fence: turn.fence + 1}
      set_turn(turn, fence: taken.fence)
      assert Brain.write(brain, binding, answer) == {:error, {:not_admitted, :superseded}}
      refute_sent()

      monitor = Process.monitor(old)
      {:ok, _new} = Brain.open(%{binding | fence: taken.fence})
      assert_receive {Brain, ^ref, {:ended, :replaced}}, 5_000
      assert_receive {:DOWN, ^monitor, :process, ^old, _}, 5_000
      assert [{_one, _}] = running_sessions(fake, row)
    end
  end

  describe "a take-over" do
    # The ordering of #8138's second finding: the first open waits in its
    # binding's last callback, the turn's fence moves, the successor opens,
    # and only then is the first let go.
    test "a stale open paused in a wait is refused, and the successor it raced lives",
         %{binding: binding, turn: turn} do
      test = self()
      first = :atomics.new(1, [])

      stale = %{
        binding
        | admits?: fn ->
            if :atomics.add_get(first, 1, 1) == 1 do
              send(test, {:paused, self()})
              receive do: (:go -> :ok)
            end

            true
          end
      }

      opening = Task.async(fn -> Brain.open(stale) end)
      assert_receive {:paused, waiter}, 5_000

      set_turn(turn, fence: turn.fence + 1)

      successor =
        spawn_link(fn ->
          send(test, {:successor, Brain.open(%{binding | fence: turn.fence + 1})})
          receive do: (:done -> :ok)
        end)

      send(waiter, :go)
      assert Task.await(opening, 10_000) == {:error, {:not_admitted, :superseded}}
      assert_receive {:successor, {:ok, {holder, _ref}}}, 10_000
      assert Process.alive?(holder)

      assert Brain.whereis(binding.ctx.instance, binding.ctx.athanor_id, binding.thread_id) ==
               holder

      send(successor, :done)
    end

    test "a binding that goes stale while the driver's session opens opens nothing, its session closed",
         %{fake: fake, row: row, binding: binding, turn: turn} do
      Scripted.hold(fake, "opened")
      opening = Task.async(fn -> Brain.open(binding) end)
      assert_receive {:held, "opened", service}, 5_000
      holder = Brain.whereis(binding.ctx.instance, binding.ctx.athanor_id, binding.thread_id)
      monitor = Process.monitor(holder)

      set_turn(turn, fence: turn.fence + 1)
      send(service, :go)

      assert Task.await(opening, 10_000) == {:error, {:not_admitted, :superseded}}
      assert_receive {:DOWN, ^monitor, :process, ^holder, _reason}, 5_000
      assert running_sessions(fake, row) == []
    end

    test "another agent's work on the thread ends its holder first, so one driver process " <>
           "runs the thread's session",
         %{fake: fake, ctx: ctx, row: row, binding: binding, thread: thread, turn: turn} do
      actor = Sanctum.Context.actor(ctx)
      session = "4b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30"
      {aqua, aqua_ref} = started!(fake, row, binding)
      [{first, _}] = running_sessions(fake, row)
      keep_session!(actor, thread, row, turn.agent, session)
      later = next_turn!(ctx, thread.id, turn, "planner")
      planner = admitted!(ctx, binding, later, row)
      flush_opens_and_closes()

      assert {:ok, {holder, ref}} = Brain.open(planner)
      assert_receive {Brain, ^aqua_ref, {:ended, :replaced}}, 5_000
      refute Process.alive?(aqua)

      assert [{"close", %{"session" => ^first}}, {"open", %{"home_id" => home}}] =
               opens_and_closes(2)

      assert home == Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), row.id)
      assert [{second, %{running: true}}] = running_sessions(fake, row)
      assert Brain.whereis(ctx.instance, ctx.athanor_id, thread.id) == holder

      # And back: Aqua's next turn ends the planner's holder the same way.
      aqua_again =
        admitted!(ctx, binding, next_turn!(ctx, thread.id, %{id: later.id}, "aqua"), row)

      assert {:ok, {again, _ref}} = Brain.open(aqua_again)
      assert_receive {Brain, ^ref, {:ended, :replaced}}, 5_000
      refute Process.alive?(holder)
      assert [{"close", %{"session" => ^second}}, {"open", _open}] = opens_and_closes(2)
      assert [{third, %{running: true}}] = running_sessions(fake, row)
      assert third not in [first, second]
      assert Brain.whereis(ctx.instance, ctx.athanor_id, thread.id) == again
    end

    test "a stale open ends no holder: the successor's session stays",
         %{binding: binding, turn: turn} do
      set_turn(turn, fence: turn.fence + 1)
      {:ok, {holder, ref}} = Brain.open(%{binding | fence: turn.fence + 1})

      assert Brain.open(binding) == {:error, {:not_admitted, :superseded}}
      assert Process.alive?(holder)
      refute_received {Brain, ^ref, {:ended, _reason}}
    end
  end

  # A turn that is over leaves its program open for the thread's next, for
  # two minutes from the program's own word that it is over.
  describe "a program that waits" do
    setup :kept

    @start %{
      "t" => "start",
      "gen" => 0,
      "config" => %{"model" => "opus", "access" => "default"},
      "system" => "Be brief."
    }

    # This process is the session's keeper, as its thread's runner is.
    defp kept(%{binding: binding}), do: {:ok, binding: Map.put(binding, :keeper, self())}

    # A thread's program started with `@start`, its first turn over by its
    # own word, and let go to wait.
    defp waiting!(fake, row, binding) do
      brain = begun!(fake, row, binding)
      :ok = Brain.rest(brain)
      told_rests!(true)
      brain
    end

    # The service was told whether the program is at rest, with no line for its
    # driver.
    defp told_rests!(rests?) do
      assert_receive {:session, "send", %{"lines" => []} = wire, _fields}, 5_000
      assert Map.get(wire, "rests", false) == rests?
    end

    defp begun!(fake, row, binding) do
      brain = opened!(fake, row, binding)
      :ok = Brain.write(brain, binding, @start)
      assert %{"t" => "start"} = sent()
      worked!(fake, row, harness_started!(fake, row, brain), binding)
    end

    # The turn of `binding`, taken and answered.
    defp worked!(fake, row, brain, binding) do
      work = %{"t" => "work", "id" => binding.step, "work" => binding.turn_id}
      :ok = Brain.write(brain, binding, work)
      assert sent() == work
      accepted!(fake, row, brain, binding.step)
      post = post(binding, "stp_" <> binding.turn_id)
      :ok = Brain.write(brain, binding, post)
      assert sent() == post
      accepted!(fake, row, brain, post["id"])
      over!(fake, row, brain, binding, "end_turn")
    end

    defp over!(fake, row, brain, binding, stop) do
      say(fake, row, idle(binding, stop))
      assert {boot, [{seq, %{"t" => "idle"}}]} = batch(brain)
      :ok = Brain.read_on(brain, boot, seq)
      brain
    end

    defp idle(binding, stop),
      do: %{
        "t" => "idle",
        "gen" => 0,
        "work" => binding.turn_id,
        "answered" => ["stp_" <> binding.turn_id],
        "stop" => stop
      }

    # The thread's next turn, admitted on `row`.
    defp next!(ctx, binding, row),
      do:
        admitted!(
          ctx,
          binding,
          next_turn!(ctx, binding.thread_id, %{id: binding.turn_id}, "aqua"),
          row
        )

    # The program said `ms` milliseconds ago that its turn is over.
    defp said_ago!(pid, ms),
      do:
        :sys.replace_state(pid, fn state ->
          update_in(state.idle, fn {seq, at} -> {seq, at - ms} end)
        end)

    # What is left of the wait of the holder `pid`, and its timer.
    defp left(pid) do
      %{wait: wait} = :sys.get_state(pid)
      {wait, :erlang.read_timer(wait)}
    end

    defp gone!(fake, row, pid) do
      wait_until(
        fn -> not Process.alive?(pid) and running_sessions(fake, row) == [] end,
        5_000,
        "the waiting program to end"
      )
    end

    test "takes the thread's next turn with no start and no resume, each write proved anew",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      {pid, _ref} = brain = waiting!(fake, row, binding)
      flush_opens_and_closes()
      next = next!(ctx, binding, row)
      assert Brain.open(next, @start) == {:went_on, brain, []}

      # The turn before proves nothing any more.
      assert {:error, {:not_admitted, _why}} = Brain.write(brain, binding, post(binding))
      worked!(fake, row, brain, next)
      assert Brain.whereis(ctx.instance, ctx.athanor_id, next.thread_id) == pid
      assert [_one] = running_sessions(fake, row)
      refute_received {:session, "open", _wire, _fields}
      refute_received {:session, "close", _wire, _fields}

      # Its attendant is the turn's own again: with it, it ends.
      assert :ok = Brain.close(brain)
      assert_receive {Brain, _ref, {:ended, :closed}}, 5_000
    end

    test "waits only by its own word that its turn is over, with nothing owed either way",
         %{fake: fake, row: row, binding: binding} do
      brain = started!(fake, row, binding)
      assert Brain.rest(brain) == {:error, :not_idle}
      over!(fake, row, brain, binding, "cancelled")
      assert Brain.rest(brain) == {:error, :not_idle}

      over!(fake, row, brain, binding, "end_turn")
      :ok = Brain.write(brain, binding, post(binding))
      assert %{"t" => "post"} = sent()
      assert Brain.rest(brain) == {:error, :not_idle}
      accepted!(fake, row, brain, "stp_post")

      # What it says after that word takes it back.
      over!(fake, row, brain, binding, "end_turn")
      say(fake, row, %{"t" => "text", "gen" => 0, "message" => "m", "delta" => "and"})
      assert {boot, [{seq, _text}]} = batch(brain)
      :ok = Brain.read_on(brain, boot, seq)
      assert Brain.rest(brain) == {:error, :not_idle}
      refute_sent()
    end

    test "waits two minutes from that word, and a whole wait again after each answer",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      {pid, _ref} = brain = begun!(fake, row, binding)
      # A minute passed since the program said so.
      said_ago!(pid, 60_000)
      :ok = Brain.rest(brain)
      told_rests!(true)
      {first, left} = left(pid)
      assert left in 30_000..60_000

      next = next!(ctx, binding, row)
      assert {:went_on, ^brain, []} = Brain.open(next, @start)
      refute :erlang.read_timer(first)
      worked!(fake, row, brain, next)
      :ok = Brain.rest(brain)
      {_second, left} = left(pid)
      assert left in 90_000..120_000
    end

    test "ends when nobody came in its time, and the next turn starts its own",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      {pid, _ref} = brain = begun!(fake, row, binding)
      # Two minutes passed since the program said so.
      said_ago!(pid, 120_000)
      :ok = Brain.rest(brain)
      gone!(fake, row, pid)
      assert_received {Brain, ^brain, {:ended, :outlasted}}
      assert {:ok, {again, _ref}} = Brain.open(next!(ctx, binding, row), @start)
      assert again != pid
      assert [_one] = running_sessions(fake, row)
    end

    test "is ended before another opens for a turn with other model, access, instructions or tools",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      tools = [%{"name" => "files", "description" => "Files", "input_schema" => %{}}]

      Enum.reduce(
        [
          put_in(@start, ["config", "model"], "haiku"),
          put_in(@start, ["config", "access"], "plan"),
          %{@start | "system" => "Be thorough."},
          Map.put(@start, "tools", tools)
        ],
        binding,
        fn other, binding ->
          waiting!(fake, row, binding)
          next = next!(ctx, binding, row)
          flush_opens_and_closes()
          assert {:ok, brain} = Brain.open(next, other)
          assert [{"close", _first}, {"open", _second}] = opens_and_closes(2)
          assert [_one] = running_sessions(fake, row)
          :ok = Brain.close(brain)
          next
        end
      )
    end

    test "is ended before another opens once its version, its packs or its row are others",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      other_packs = fn pid -> :sys.replace_state(pid, &%{&1 | packs: "sha256:before"}) end
      version = fn _pid -> Scripted.stands!(ctx, row, version: "9.9.9") end
      other = brain_row!(ctx, "claude-next")

      Enum.reduce(
        [{version, row}, {fn _pid -> :ok end, other}, {other_packs, other}],
        {row, binding},
        fn {change, next_row}, {row, binding} ->
          {pid, _ref} = waiting!(fake, row, binding)
          change.(pid)
          next = next!(ctx, binding, next_row)
          flush_opens_and_closes()
          assert {:ok, brain} = Brain.open(next, @start)
          assert [{"close", _first}, {"open", _second}] = opens_and_closes(2)
          assert running_sessions(fake, row) == [] or next_row.id == row.id
          assert [_one] = running_sessions(fake, next_row)
          :ok = Brain.close(brain)
          {next_row, next}
        end
      )
    end

    test "is ended before the next turn's opens once its session was forgotten",
         %{fake: fake, ctx: ctx, row: row, thread: thread, binding: binding} do
      waiting!(fake, row, binding)
      set_generation(thread, binding.generation + 1)
      next = %{next!(ctx, binding, row) | generation: binding.generation + 1}
      flush_opens_and_closes()
      assert {:ok, _brain} = Brain.open(next, @start)
      assert [{"close", _first}, {"open", _second}] = opens_and_closes(2)
      assert [_one] = running_sessions(fake, row)
    end

    defp opens!(ctx, row, args),
      do: {:ok, _} = Opus.Programs.start(ctx, row.id, %{rows: 24, cols: 80, args: args})

    defp owner(ctx, row),
      do: %{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: row.id,
        epoch: row.epoch
      }

    defp act("the person opening a terminal of it", ctx, row, _binding), do: opens!(ctx, row, [])

    defp act("its sign-in", ctx, row, _binding),
      do: opens!(ctx, row, [Opus.Programs.Definition.sign_in_word()])

    defp act("the end of a sign-in", ctx, row, _binding),
      do: Brain.forget_account(owner(ctx, row))

    defp act("its row's change", ctx, row, _binding),
      do: Opus.Programs.end_mounts(ctx.instance, ctx.athanor_id, row.id)

    defp act("its session forgotten", ctx, _row, binding) do
      forgotten = %{thread_id: binding.thread_id, generation: binding.generation}
      Brain.forgotten(ctx.instance, ctx.athanor_id, [forgotten])
    end

    defp act("its person's archive", ctx, _row, _binding) do
      {1, _} =
        Arca.Repo.update_all(from(a in Arca.Schemas.Athanor, where: a.id == ^ctx.athanor_id),
          set: [status: "archived"]
        )

      Cyfr.Bus.broadcast_global(
        ctx.instance,
        Cyfr.Bus.athanor_archived_global(),
        Cyfr.Bus.AthanorArchived.new(ctx.athanor_id)
      )
    end

    defp act("CYFR's close", ctx, _row, _binding), do: Brain.quiesce(ctx.instance)

    for what <- [
          "the person opening a terminal of it",
          "its sign-in",
          "the end of a sign-in",
          "its row's change",
          "its session forgotten",
          "its person's archive",
          "CYFR's close"
        ] do
      test "is ended at once by #{what}", %{fake: fake, ctx: ctx, row: row, binding: binding} do
        {pid, ref} = waiting!(fake, row, binding)
        [{session, _}] = running_sessions(fake, row)
        act(unquote(what), ctx, row, binding)
        wait_until(fn -> not Process.alive?(pid) end, 5_000, "the waiting program to end")
        refute Scripted.sessions(fake, row.id)[session].running
        refute_received {Brain, ^ref, {:ended, _reason}}
      end
    end

    test "refuses no update, which begins once it is gone",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      waiting!(fake, row, binding)
      flush_opens_and_closes()
      flush_reads()
      updating = Task.async(fn -> Brain.update(ctx, row.id, row.epoch) end)
      assert [{"close", _waiting}, {"open", _updater}] = opens_and_closes(2)
      first_read!()
      say(fake, row, hello())
      assert %{"t" => "update", "id" => id} = sent()
      say(fake, row, installed(id))
      assert {:ok, _did} = Task.await(updating, 10_000)
    end

    test "is not kept after a turn during which its sign-in may have changed",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      brain = begun!(fake, row, binding)
      act("the end of a sign-in", ctx, row, binding)

      assert Brain.rest(brain) == {:error, :not_idle}
      assert [_working] = running_sessions(fake, row)
    end

    test "that crashed as it waited leaves the next turn a process of its own",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      {pid, ref} = waiting!(fake, row, binding)
      Scripted.end_sessions(fake, row.id, 1)
      gone!(fake, row, pid)
      refute_received {Brain, ^ref, {:ended, _reason}}
      assert {:ok, _brain} = Brain.open(next!(ctx, binding, row), @start)
      assert [_one] = running_sessions(fake, row)
    end
  end

  describe "a program at work in the background" do
    setup :kept

    # A thread's program whose turn is over and that left `on` running, let go
    # to its keeper, this process.
    defp running!(fake, row, binding, on) do
      brain = begun!(fake, row, binding)
      left!(fake, row, brain, on)
      :ok = Brain.rest(brain)
      stands!(brain, on, false)
      brain
    end

    # What the program has running, as its driver says during a turn.
    defp left!(fake, row, brain, on) do
      say(fake, row, background(on))
      assert {boot, [{seq, %{"t" => "background"}}]} = batch(brain)
      :ok = Brain.read_on(brain, boot, seq)
    end

    defp background(on), do: %{"t" => "background", "on" => on}

    # What its keeper is told of it, up to the word that `on` runs, whether it
    # began something and, of `turn`, that the session is that turn's.
    defp stands!(brain, on, woke, turn \\ nil) do
      assert_receive {Brain, ^brain, {:standing, standing}}, 5_000

      if standing.on == on and standing.woke == woke and turn in [nil, standing.turn],
        do: standing,
        else: stands!(brain, on, woke, turn)
    end

    defp owner!(ctx, row),
      do: %{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: row.id,
        epoch: row.epoch
      }

    test "keeps its place while anything runs, and is at rest for two minutes from when nothing does",
         %{fake: fake, row: row, binding: binding} do
      {pid, _ref} = brain = running!(fake, row, binding, ["npm run dev", "sleep 300"])
      refute_sent()
      {_wait, left} = left(pid)
      assert left in (Brain.running_ms() - 60_000)..Brain.running_ms()

      # Less of it is still something.
      say(fake, row, background(["npm run dev"]))
      stands!(brain, ["npm run dev"], false)
      refute_sent()

      say(fake, row, background([]))
      stands!(brain, [], false)
      told_rests!(true)
      {_wait, left} = left(pid)
      assert left in 60_000..120_000

      # And work begun again is work again.
      say(fake, row, background(["make"]))
      stands!(brain, ["make"], false)
      told_rests!(false)
    end

    test "ends four hours after its last word, and its keeper is told why",
         %{fake: fake, row: row, binding: binding} do
      {pid, _ref} = brain = running!(fake, row, binding, ["npm run dev"])
      {first, _left} = left(pid)

      say(fake, row, background(["npm run dev", "make"]))
      stands!(brain, ["npm run dev", "make"], false)
      refute :erlang.read_timer(first)

      %{wait: wait} = :sys.get_state(pid)
      send(pid, {:timeout, wait, :waited})
      assert_receive {Brain, ^brain, {:ended, :outlasted}}, 5_000
      gone!(fake, row, pid)
    end

    test "takes the person's next message at once, and says what runs with it",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      brain = running!(fake, row, binding, ["npm run dev"])
      flush_opens_and_closes()
      next = next!(ctx, binding, row)
      assert Brain.open(next, @start) == {:went_on, brain, ["npm run dev"]}
      worked!(fake, row, brain, next)
      :ok = Brain.rest(brain)
      stands!(brain, ["npm run dev"], false, next.turn_id)
      refute_received {:session, "open", _wire, _fields}
    end

    test "that begins something is a turn's that proves itself, once",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      brain = waiting!(fake, row, binding)
      own = Map.put(next!(ctx, binding, row), :own?, true)
      # Nothing is begun yet: such a turn finds none, and the program waits on.
      assert Brain.open(own, @start) == {:error, :gone}

      say(fake, row, %{"t" => "woke"})
      stands!(brain, [], true)
      told_rests!(false)

      assert {:error, {:not_admitted, _why}} = Brain.open(%{own | origin: "schedule"}, @start)
      assert Brain.open(own, @start) == {:went_on, brain, []}
      stands!(brain, [], false)
      worked!(fake, row, brain, own)
      :ok = Brain.rest(brain)
      assert Brain.open(own, @start) == {:error, :gone}
    end

    test "is asked for by the turn of what it began alone, and none is opened for that once gone",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      own = Map.put(next!(ctx, binding, row), :own?, true)
      assert Brain.open(own, @start) == {:error, :gone}
      assert running_sessions(fake, row) == []
    end

    # The turn of `binding` as one of `origin`, asked for `request`, if any.
    defp asked(binding, origin, request) do
      room = if request, do: "thr_room"

      set_turn(%{id: binding.turn_id},
        origin: origin,
        asking_thread_id: room,
        request_id: request
      )

      %{binding | origin: origin}
    end

    # One turn after another: its origin and request, what runs once it is
    # over, and whose the session is while it is on.
    test "is of its last turn, the least watched origin and the last request while anything " <>
           "runs, and of a turn alone that finds nothing running",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      first = asked(binding, "programmatic", "msg_one")
      brain = running!(fake, row, first, ["build"])

      for {origin, request, on, its_origin, its_request} <- [
            {"interactive", nil, ["build"], "programmatic", "msg_one"},
            {"schedule", "msg_two", [], "programmatic", "msg_two"},
            {"schedule", nil, ["test"], "schedule", nil},
            {"interactive", nil, [], "schedule", nil},
            {"interactive", "msg_three", [], "interactive", "msg_three"}
          ],
          reduce: first do
        before ->
          next = ctx |> next!(before, row) |> asked(origin, request)
          assert {:went_on, ^brain, ran} = Brain.open(next, @start)
          standing = stands!(brain, ran, false, next.turn_id)
          assert standing.origin == its_origin
          assert standing.request[:request_id] == its_request
          worked!(fake, row, brain, next)
          left!(fake, row, brain, on)
          :ok = Brain.rest(brain)
          # Told again as it rests, with no change of whose it is.
          assert %{origin: ^its_origin} = stands!(brain, on, false)
          next
      end
    end

    @tools for name <- ["files", "notes"],
               do: %{"name" => name, "description" => name, "parameters" => %{}}

    for {what, change, goes?} <- [
          {"a briefing that reads otherwise", {:put, "system", "Be brief. A note is kept."},
           true},
          {"a tool that is gone", {:tools, 1}, true},
          {"a tool its start did not have", {:tools, 3}, true},
          {"a tool described otherwise", :described, true},
          {"another model", {:put, "config", %{"model" => "haiku", "access" => "default"}},
           false},
          {"a sign-in since", :signed_in, false},
          {"its agent on another brain", :brain, false}
        ],
        own? <- [false, true] do
      whose = if own?, do: "what it began", else: "a person's message"
      verb = if goes?, do: "goes on", else: "is ended"

      @tag change: change, goes?: goes?, own?: own?
      test "#{verb} for #{whose} with #{what}",
           %{fake: fake, ctx: ctx, row: row, binding: binding} = test do
        start = Map.put(@start, "tools", Enum.take(@tools, 2))
        {pid, _ref} = brain = opened!(fake, row, binding)
        :ok = Brain.write(brain, binding, start)
        assert %{"t" => "start"} = sent()
        worked!(fake, row, harness_started!(fake, row, brain), binding)
        left!(fake, row, brain, ["npm run dev"])
        :ok = Brain.rest(brain)

        next = Map.put(next!(ctx, binding, row), :own?, test.own?)
        {start, next} = changed(test.change, start, next, pid, ctx, row)

        if test.own? do
          say(fake, row, %{"t" => "woke"})
          stands!(brain, ["npm run dev"], true)
        end

        flush_opens_and_closes()
        opened = Brain.open(next, start)

        cond do
          test.goes? ->
            assert opened == {:went_on, brain, ["npm run dev"]}

          test.own? ->
            assert opened == {:error, :gone}
            assert_receive {Brain, ^brain, {:ended, :changed}}, 5_000
            assert running_sessions(fake, row) == []

          true ->
            assert {:ok, {another, _ref}} = opened
            assert another != pid
            assert_receive {Brain, ^brain, {:ended, :changed}}, 5_000
            assert [{"close", _first}, {"open", _second}] = opens_and_closes(2)
        end
      end
    end

    defp changed(:described, start, next, _pid, _ctx, _row),
      do: {put_in(start, ["tools", Access.at(0), "description"], "All its files"), next}

    defp changed({:put, key, value}, start, next, _pid, _ctx, _row),
      do: {Map.put(start, key, value), next}

    defp changed({:tools, 1}, start, next, _pid, _ctx, _row),
      do: {Map.update!(start, "tools", &Enum.take(&1, 1)), next}

    defp changed({:tools, 3}, start, next, _pid, _ctx, _row) do
      more = %{"name" => "vault", "description" => "Vault", "parameters" => %{}}
      {Map.update!(start, "tools", &(&1 ++ [more])), next}
    end

    defp changed(:signed_in, start, next, pid, ctx, row) do
      Brain.end_waiting(owner!(ctx, row))
      refute goes?(pid)
      {start, next}
    end

    defp changed(:brain, start, next, _pid, _ctx, _row),
      do: {start, Map.put(next, :brain, "another")}

    test "says nothing else of its own while no turn has it, and one that does is ended",
         %{fake: fake, row: row, binding: binding} do
      {pid, _ref} = brain = running!(fake, row, binding, ["npm run dev"])
      say(fake, row, %{"t" => "said", "gen" => 0, "message" => "m", "text" => "by the way"})
      assert_receive {Brain, ^brain, {:ended, :unreadable}}, 5_000
      gone!(fake, row, pid)
    end

    test "goes on through a sign-in on its row, and is kept for no turn after it",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      {pid, _ref} = brain = running!(fake, row, binding, ["npm run dev"])
      Brain.end_waiting(owner!(ctx, row))
      refute goes?(pid)
      assert [_one] = running_sessions(fake, row)
      say(fake, row, background([]))
      assert_receive {Brain, ^brain, {:ended, :changed}}, 5_000
      gone!(fake, row, pid)
    end

    # Whether the holder still would keep the program for a next turn, read
    # after all it was sent.
    defp goes?(pid), do: :sys.get_state(pid).stays?

    for {what, on} <- [{"at rest", []}, {"with something running", ["npm run dev"]}] do
      test "ends with its keeper #{what}", %{fake: fake, row: row, binding: binding} do
        keeper = spawn(fn -> Process.sleep(:infinity) end)
        {pid, _ref} = brain = begun!(fake, row, %{binding | keeper: keeper})
        left!(fake, row, brain, unquote(on))
        :ok = Brain.rest(brain)
        assert [_one] = running_sessions(fake, row)
        Process.exit(keeper, :kill)
        gone!(fake, row, pid)
      end
    end

    test "is kept by nobody without one", %{fake: fake, row: row, binding: binding} do
      brain = begun!(fake, row, %{binding | keeper: nil})
      assert Brain.rest(brain) == {:error, :not_idle}
    end

    for {what, why} <- [
          {"its row's change", :row_changed},
          {"its session forgotten", :forgotten},
          {"its person's archive", :not_standing}
        ] do
      test "is ended by #{what}, and its keeper is told so",
           %{fake: fake, ctx: ctx, row: row, binding: binding} do
        {pid, _ref} = brain = running!(fake, row, binding, ["npm run dev"])
        act(unquote(what), ctx, row, binding)
        assert_receive {Brain, ^brain, {:ended, unquote(why)}}, 5_000
        gone!(fake, row, pid)
      end
    end
  end

  describe "paths no turn admits" do
    @session "1b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30"

    # A removal owed for `thread`'s session on `row`, as a forgetting
    # transaction records one.
    defp owed!(ctx, thread_id, row, opts \\ []) do
      record =
        Prima.OutboxRecord.brain_forget(%{
          athanor_id: ctx.athanor_id,
          thread_id: thread_id,
          row_id: row.id,
          session: Keyword.get(opts, :session, @session),
          generation: Keyword.get(opts, :generation, 0)
        })

      {:ok, :ok} =
        Arca.Repo.transaction(fn -> Arca.Outbox.put!(Sanctum.Context.actor(ctx), record) end)

      record
    end

    # The driver of a once-holder: its session opened, its hello written,
    # the one command it is sent read back.
    defp once_driver!(fake, row) do
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => home}, _fields}, 5_000
      assert home == Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), row.id)
      first_read!()
      say(fake, row, hello())
      sent()
    end

    # The session stands once its first read arrives: a line written
    # before then has no session to land in.
    defp first_read!,
      do: assert_receive({:session, "recv", %{"after" => 0}, _fields}, 5_000)

    # The write answered: the holder reads past the hello. Until then what
    # the service is told can still be the write's to answer.
    defp written_and_reading!,
      do: assert_receive({:session, "recv", %{"after" => 1}, _fields}, 5_000)

    # `opener` waits on the take-over it asked of `holder`, and `holder`
    # has handled the asking: the opener watches it twice then, for its
    # end and for the call, and the holder answers what came after.
    defp taking_over!(holder, opener) do
      wait_until(
        fn ->
          [status: status, monitors: monitors] = Process.info(opener, [:status, :monitors])
          status == :waiting and Enum.count(monitors, &(&1 == {:process, holder})) == 2
        end,
        5_000,
        "a take-over waiting on the holder"
      )

      :sys.get_state(holder)
    end

    # A discovery past its write, waiting on the driver's answer: the
    # process that asked, which tells the test what it was answered, the
    # holder and the command's id.
    defp discovering!(fake, ctx, row) do
      test = self()
      asker = spawn(fn -> send(test, {:asked, Brain.models(ctx, row.id)}) end)
      %{"t" => "models", "id" => id} = once_driver!(fake, row)
      written_and_reading!()
      holder = Brain.whereis(ctx.instance, ctx.athanor_id, "models:#{row.id}:#{row.epoch}")
      assert is_pid(holder)
      {asker, holder, id}
    end

    defp answered!(fake, row, id) do
      say(fake, row, %{
        "t" => "models",
        "id" => id,
        "models" => [],
        "access" => []
      })
    end

    defp ends_giving_back!(holder, reason, fake, ctx, row) do
      ends!(holder, reason)
      given_back!(fake, ctx, row)
    end

    defp ends!(holder, reason) do
      monitor = Process.monitor(holder)
      assert_receive {:DOWN, ^monitor, :process, ^holder, ^reason}, 1_000
    end

    # Nothing of the row's is left once the controller's job out has
    # settled: no session running at the service, no owner of the
    # controller's and no live claim.
    defp given_back!(fake, ctx, row) do
      wait_until(fn -> running_sessions(fake, row) == [] end, 2_000, "the session closed")
      key = controller_key(ctx, row)
      controller = Opus.Programs.via("local")

      wait_until(
        fn ->
          state = :sys.get_state(controller)

          state.inflight == nil and not is_map_key(state.owners, key) and
            not is_map_key(state.claims, key)
        end,
        2_000,
        "the owner and the claim given back"
      )

      # A claim given up is the row, its lease over.
      assert {:ok, claim} =
               Arca.JobClaims.read(ctx.instance, "program", ctx.athanor_id <> ":" <> row.id)

      refute Arca.JobClaims.live?(ctx.instance, claim)
    end

    # The row's key in the controller's owners and claims: the athanor as
    # the service is sent it.
    defp controller_key(ctx, row),
      do: {Prima.Instance.Wire.encode(ctx.instance, ctx.athanor_id), row.id}

    # A one command brought to each of its ends, the caller telling the
    # test what it was answered.
    defp left_by!(:refused_read, fake, ctx, row) do
      test = self()
      spawn(fn -> send(test, {:asked, Brain.models(ctx, row.id)}) end)
      assert_receive {:session, "open", _open, _fields}, 5_000
      first_read!()
      Scripted.refuse_once(fake, "recv", "bad_request")
      say(fake, row, hello())
    end

    defp left_by!(:write_unanswered, fake, ctx, row) do
      test = self()
      spawn(fn -> send(test, {:asked, Brain.models(ctx, row.id)}) end)
      assert_receive {:session, "open", _open, _fields}, 5_000
      first_read!()
      Scripted.set(fake, :reset_send, true)
      say(fake, row, hello())
    end

    defp left_by!(:open_refused, fake, ctx, row) do
      test = self()
      Scripted.refuse_once(fake, "open", "capacity")
      spawn(fn -> send(test, {:asked, Brain.models(ctx, row.id)}) end)
    end

    defp left_by!(ending, fake, ctx, row) do
      {_asker, holder, id} = discovering!(fake, ctx, row)

      case ending do
        :answer ->
          answered!(fake, row, id)

        :unreadable ->
          say(fake, row, "not a line of the wire")

        :dropped ->
          Scripted.set(fake, :dropped, 1)
          answered!(fake, row, id)

        :row_ended ->
          :ok = Opus.Programs.end_mounts(ctx.instance, ctx.athanor_id, row.id)

        :stand_down ->
          send(holder, {Opus.Programs, :stand_down, {ctx.athanor_id, row.id}})

        :shutdown ->
          spawn(fn -> DynamicSupervisor.terminate_child(Brain.Holders, holder) end)

        :driver_exit ->
          Scripted.end_sessions(fake, row.id)

        :reader_death ->
          Process.exit(:sys.get_state(holder).reader, :kill)

        :deadline ->
          send(holder, :once_over)
      end
    end

    # A discovery asked of a holder of its own by a deadline `ms` away,
    # where `Brain.models/2` gives a minute: the caller, which tells the
    # test what it was answered, and when that deadline is.
    defp due_in!(ctx, row, ms) do
      until = System.monotonic_time(:millisecond) + ms
      {holder, command} = one_command!(ctx, row, until)
      test = self()
      spawn(fn -> send(test, {:asked, GenServer.call(holder, command, 30_000)}) end)
      until
    end

    # A holder of its own and the discovery `until` is the deadline of.
    defp one_command!(ctx, row, until) do
      id = "mdl_#{System.unique_integer([:positive])}"

      {:ok, holder} =
        DynamicSupervisor.start_child(
          Brain.Holders,
          {Brain, {ctx.instance, {ctx.athanor_id, id}, self()}}
        )

      owner = %{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: row.id,
        epoch: row.epoch
      }

      {holder, {:once, owner, %{"t" => "models", "id" => id}, until}}
    end

    # What is left until `until`, and a second for what follows it.
    defp by(until), do: max(until - System.monotonic_time(:millisecond), 0) + 1_000

    # The controller's ticks, which renew the owner's lease, until `until`.
    defp renewing_until(until) do
      left = until - System.monotonic_time(:millisecond)

      if left > 0 do
        send(GenServer.whereis(Opus.Programs.via("local")), :tick)
        # sleep-ok: the real minute passes under renewals, the fixture's lease being 30 s
        Process.sleep(min(left, 5_000))
        renewing_until(until)
      end
    end

    # `cause` brings Box to close `holder`'s lifetime while the holder hears
    # nothing. The holder is let run once that close is confirmed, and a
    # second one would be held past every wait of the test's.
    defp confirmed_unheard!(fake, holder, cause) do
      controller = GenServer.whereis(Opus.Programs.via("local"))
      :erlang.suspend_process(holder)

      try do
        caused = cause.()
        assert_receive {:session, "close", _first, _fields}, 3_000

        wait_until(
          fn -> :sys.get_state(controller).closing == %{} end,
          2_000,
          "the first close confirmed"
        )

        Scripted.hold(fake, "close", 30_000)
        caused
      after
        :erlang.resume_process(holder)
      end
    end

    # The reads an earlier holder made, told already.
    defp flush_reads do
      receive do
        {:session, "recv", _read, _fields} -> flush_reads()
      after
        0 -> :ok
      end
    end

    test "a successor that kept the session while the cleanup waited for the key is never removed",
         %{fake: fake, ctx: ctx, row: row, thread: thread, binding: binding} do
      # The session `started!/5` reports, so the successor keeps the one
      # the record names.
      session = "4b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30"
      record = owed!(ctx, thread.id, row, session: session)
      test = self()
      handler = "brain-cleanup-pause-#{System.unique_integer([:positive])}"

      # The cleanup is held at its read of the row: past its first read of
      # the record, before its holder takes the key.
      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          fn _event, _measures, meta, _config ->
            if Process.get(:cleanup_held) == true and meta[:source] == "programs" do
              Process.delete(:cleanup_held)
              send(test, {:row_read, self()})

              receive do
                :go_on -> :ok
              after
                15_000 -> raise "the cleanup was not let go on"
              end
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      task =
        Task.async(fn ->
          Process.put(:cleanup_held, true)
          Brain.forget(ctx.instance, record)
        end)

      assert_receive {:row_read, cleanup}, 5_000

      # A successor opens under the key, keeps the session and ends.
      set_generation(thread, 1)
      brain = started!(fake, row, %{binding | generation: 1}, %{}, 1)
      assert_received {:session, "open", _successors, _fields}

      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
          set: [brain_session: session]
        )

      assert :ok = Brain.close(brain)
      flush_reads()
      send(cleanup, :go_on)

      # A cleanup that decided before the key was its own opens, and is
      # answered forgot here, so the test fails on the answer.
      ref = task.ref

      answer =
        receive do
          {^ref, answer} ->
            answer

          {:session, "open", _open, _fields} ->
            first_read!()
            say(fake, row, hello())
            %{"t" => "forget", "id" => id, "session" => ^session} = sent()
            say(fake, row, %{"t" => "forgot", "id" => id, "session" => session})
            Task.await(task, 10_000)
        after
          5_000 -> flunk("the cleanup neither answered nor opened")
        end

      Process.demonitor(ref, [:flush])
      assert answer == {:error, :successor}
      refute_received {:session, "open", _open, _fields}
    end

    test "a successor that opens while the cleanup holds the key waits for its end",
         %{fake: fake, ctx: ctx, row: row, thread: thread, binding: binding} do
      record = owed!(ctx, thread.id, row)
      task = Task.async(fn -> Brain.forget(ctx.instance, record) end)
      assert %{"t" => "forget", "id" => id, "session" => @session} = once_driver!(fake, row)
      cleanup = Brain.whereis(ctx.instance, ctx.athanor_id, thread.id)
      assert is_pid(cleanup)

      # The forget is written; a successor's open waits on the cleanup's
      # holder, which takes it up only once its one answer is read.
      set_generation(thread, 1)
      opener = Task.async(fn -> Brain.open(%{binding | generation: 1}) end)
      taking_over!(cleanup, opener.pid)
      assert Task.yield(opener, 0) == nil
      refute_received {:session, "open", _open, _fields}

      say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
      assert Task.await(task, 10_000) == :forgot
      assert {:ok, {successor, _ref}} = Task.await(opener, 20_000)
      assert successor != cleanup
      refute Process.alive?(cleanup)
    end

    test "cleanup forgets the session the stored record names and nothing else",
         %{fake: fake, ctx: ctx, row: row, thread: thread} do
      record = owed!(ctx, thread.id, row)
      task = Task.async(fn -> Brain.forget(ctx.instance, record) end)

      assert %{"t" => "forget", "id" => "obx_" <> _ = id, "session" => @session} =
               forget = once_driver!(fake, row)

      assert Map.keys(forget) == ["id", "session", "t"]
      say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
      assert Task.await(task, 10_000) == :forgot
      refute_sent()
      assert running_sessions(fake, row) == []

      # Every try of one record names the same id.
      again = Task.async(fn -> Brain.forget(ctx.instance, record) end)
      assert %{"id" => ^id} = once_driver!(fake, row)
      say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
      assert Task.await(again, 10_000) == :forgot
    end

    test "a row of either driver is a brain's", %{fake: fake, ctx: ctx, thread: thread} do
      codex = brain_row!(ctx, "openai-codex")

      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^codex.id),
          set: [command: "cyfr-codex codex", env: %{}]
        )

      record = owed!(ctx, thread.id, codex)
      task = Task.async(fn -> Brain.forget(ctx.instance, record) end)
      assert %{"t" => "forget", "id" => id, "session" => @session} = once_driver!(fake, codex)
      say(fake, codex, %{"t" => "forgot", "id" => id, "session" => @session})
      assert Task.await(task, 10_000) == :forgot
    end

    test "cleanup takes no answer but forgot of that id and session as a removal",
         %{fake: fake, ctx: ctx, row: row, thread: thread} do
      record = owed!(ctx, thread.id, row)

      for {answer, expected} <- [
            {fn id -> %{"t" => "refused", "id" => id, "reason" => "cannot look"} end,
             {:error, {:refused, "cannot look"}}},
            {fn id ->
               %{"t" => "forgot", "id" => id, "session" => "2b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30"}
             end, {:error, :unreadable}},
            {fn _id -> %{"t" => "forgot", "id" => "obx_other", "session" => @session} end,
             {:error, :unreadable}}
          ] do
        task = Task.async(fn -> Brain.forget(ctx.instance, record) end)
        %{"id" => id} = once_driver!(fake, row)
        say(fake, row, answer.(id))
        assert Task.await(task, 10_000) == expected
        assert running_sessions(fake, row) == []
      end
    end

    test "a lost answer, a box away and a write that may have landed are no removal",
         %{fake: fake, ctx: ctx, row: row, thread: thread} do
      record = owed!(ctx, thread.id, row)

      task = Task.async(fn -> Brain.forget(ctx.instance, record) end)
      _forget = once_driver!(fake, row)
      Scripted.end_sessions(fake, row.id)
      assert Task.await(task, 10_000) == {:error, :lost}

      Scripted.set(fake, :reset_send, true)
      task = Task.async(fn -> Brain.forget(ctx.instance, record) end)
      assert_receive {:session, "open", _open, _fields}, 5_000
      first_read!()
      say(fake, row, hello())
      assert Task.await(task, 70_000) == {:error, :lost}

      Scripted.down(fake)
      assert {:error, _away} = Brain.forget(ctx.instance, record)
      Scripted.up(fake)
    end

    test "cleanup acts only on a record still owed to the consumer",
         %{fake: fake, ctx: ctx, row: row, thread: thread} do
      # One the caller made up, never stored.
      made_up =
        Prima.OutboxRecord.brain_forget(%{
          athanor_id: ctx.athanor_id,
          thread_id: thread.id,
          row_id: row.id,
          session: @session,
          generation: 0
        })

      assert Brain.forget(ctx.instance, made_up) == {:error, :not_owed}

      # A stored one whose copy names another session: the stored one is
      # what is forgotten.
      stored = owed!(ctx, thread.id, row)
      altered = put_in(stored.snapshot["session"], "2b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30")
      task = Task.async(fn -> Brain.forget(ctx.instance, altered) end)
      assert %{"session" => @session, "id" => id} = once_driver!(fake, row)
      say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
      assert Task.await(task, 10_000) == :forgot

      # One receipted is owed no more.
      {:ok, claim} =
        Arca.JobClaims.claim(ctx.instance, "brain_cleanup", ctx.athanor_id, "boot_test", 60_000)

      :ok =
        Arca.ConsumerReceipts.record(
          Sanctum.Context.actor(ctx),
          claim,
          :none,
          Map.merge(Prima.OutboxRecord.source(stored), %{
            consumer: "brain_cleanup",
            outcome: "applied"
          })
        )

      assert Brain.forget(ctx.instance, stored) == {:error, :not_owed}
      refute_received {:session, "open", _open, _fields}
    end

    test "a thread holding the record's session again is a successor's, never removed",
         %{ctx: ctx, row: row, thread: thread} do
      record = owed!(ctx, thread.id, row)

      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
          set: [brain_session: @session, brain_generation: 1]
        )

      assert Brain.forget(ctx.instance, record) == {:error, :successor}
      refute_received {:session, "open", _open, _fields}
    end

    test "a row gone, one that runs no driver, another program and a disabled row open nothing",
         %{ctx: ctx, row: row, thread: thread} do
      actor = Sanctum.Context.actor(ctx)
      bare = brain_row!(ctx, "claude-code-bare")

      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^bare.id),
          set: [command: "npx -y @anthropic-ai/claude-code@2.1.323", env: %{}]
        )

      scratch = brain_row!(ctx, "claude-code-scratch")

      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^scratch.id),
          set: [home: "scratch"]
        )

      off = brain_row!(ctx, "claude-code-off")

      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^off.id),
          set: [enabled: false]
        )

      gone = brain_row!(ctx, "claude-code-gone")
      {1, _} = Arca.Repo.delete_all(from(r in Arca.Schemas.Program, where: r.id == ^gone.id))

      for {target, expected} <- [
            {bare, {:error, :no_driver}},
            {scratch, {:error, :not_a_brain_row}},
            {off, {:error, :disabled}},
            {gone, {:error, :row_gone}}
          ] do
        record = owed!(ctx, "thr_#{target.name}", target)
        assert Brain.forget(ctx.instance, record) == expected
      end

      refute_received {:session, "open", _open, _fields}
      assert {:ok, %{}} = Arca.ProgramStorage.get_by_id(actor, row.id)
      _ = thread
    end

    test "a removal owed on one row while the thread's holder runs on another stays owed, " <>
           "and is done once that holder ends",
         %{fake: fake, ctx: ctx, row: row, thread: thread, turn: turn, binding: binding} do
      # Another agent's work on the thread, on another row, at the
      # generation whose session the record names: its holder holds
      # nothing of the record's folder, and the cleanup waits for it.
      actor = Sanctum.Context.actor(ctx)
      other = brain_row!(ctx, "claude-code-other")
      planner = admitted!(ctx, binding, next_turn!(ctx, thread.id, turn, "planner"), other)
      {:ok, {pid, ref} = brain} = Brain.open(planner)
      record = owed!(ctx, thread.id, row, generation: binding.generation)
      flush_opens_and_closes()

      assert Task.await(draining(ctx), 10_000) == {:ok, %{"owed" => 1}}
      assert Process.alive?(pid)
      refute_received {Brain, ^ref, {:ended, _reason}}
      refute_received {:session, "open", _open, _fields}
      assert {:ok, [^record]} = Arca.Outbox.pending(actor, "brain_cleanup", "brain_forget")

      Brain.close(brain)
      flush_opens_and_closes()
      flush_reads()
      drain = draining(ctx)
      assert %{"t" => "forget", "id" => id, "session" => @session} = once_driver!(fake, row)
      say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
      assert Task.await(drain, 10_000) == {:ok, %{"applied" => 1}}
      assert {:ok, []} = Arca.Outbox.pending(actor, "brain_cleanup", "brain_forget")
    end

    # A drain of the athanor's removals, run beside the test, which plays
    # the row's driver.
    defp draining(ctx),
      do: Task.async(fn -> Opus.Brain.Cleanup.drain(ctx.instance, ctx.athanor_id) end)

    test "a deletion after a turn addressed another agent ends the session's holder and its " <>
           "driver process before the removal is sent",
         %{fake: fake, ctx: ctx, row: row, binding: binding, thread: thread, turn: turn} do
      actor = Sanctum.Context.actor(ctx)
      {pid, _ref} = started!(fake, row, binding)
      [{first, _}] = running_sessions(fake, row)
      keep_session!(actor, thread, row, turn.agent, "4b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30")
      later = next_turn!(ctx, thread.id, turn, "planner")
      set_turn(later, status: "completed")

      assert {:ok, %{cancelled: []}} = Cyfr.Test.Deletion.delete_thread(ctx, thread.id)
      {:ok, [record]} = Arca.Outbox.pending(actor, "brain_cleanup", "brain_forget")
      flush_opens_and_closes()
      flush_reads()
      task = Task.async(fn -> Brain.forget(ctx.instance, record) end)

      # Read as the cleanup's process opens, before its hello, which the
      # scripted service writes into every session of the row.
      assert_receive {:session, "open", %{"mode" => "run", "home_id" => home}, _fields}, 5_000
      at_the_open = {Scripted.sessions(fake, row.id)[first].running, Process.alive?(pid)}
      assert home == Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), row.id)
      first_read!()
      say(fake, row, hello())
      %{"t" => "forget", "id" => id, "session" => session} = sent()
      say(fake, row, %{"t" => "forgot", "id" => id, "session" => session})
      assert Task.await(task, 10_000) == :forgot
      assert at_the_open == {false, false}
    end

    test "cleanup ends a holder of the record's generation first, and waits for a successor's",
         %{fake: fake, ctx: ctx, row: row, binding: binding, thread: thread} do
      {_pid, ref} = started!(fake, row, binding)
      [{old, %{running: true}}] = running_sessions(fake, row)
      record = owed!(ctx, thread.id, row, generation: binding.generation)
      flush_reads()
      task = Task.async(fn -> Brain.forget(ctx.instance, record) end)

      # The old holder ends, and the process that ran the session is
      # closed before the forget is written, on a process of the driver of
      # its own under the same key: a close the box still owes when the
      # cleanup opens is made first (`fresh/2`).
      assert_receive {Brain, ^ref, {:ended, :forgotten}}, 5_000
      assert_receive {:session, "close", %{"session" => ^old}, _fields}, 5_000
      assert_receive {:session, "open", %{"key" => "brain-" <> _}, _fields}, 5_000
      first_read!()
      say(fake, row, hello())
      assert %{"t" => "forget", "id" => id} = sent()
      refute Scripted.sessions(fake, row.id)[old].running
      say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
      assert Task.await(task, 10_000) == :forgot

      # A holder of a later generation is a successor's: it runs on, and
      # the removal waits.
      set_generation(thread, binding.generation + 1)
      {:ok, {pid, ref}} = Brain.open(%{binding | generation: binding.generation + 1})
      assert Brain.forget(ctx.instance, record) == {:error, :busy}
      assert Process.alive?(pid)
      refute_received {Brain, ^ref, {:ended, _reason}}
    end

    test "a forgetting closes at once the holders of the sessions it owed, a successor's apart",
         %{fake: fake, ctx: ctx, row: row, binding: binding, thread: thread} do
      set_generation(thread, 1)
      binding = %{binding | generation: 1}
      {pid, ref} = started!(fake, row, binding, %{}, 1)
      older = %{thread_id: thread.id, generation: 0}
      assert :ok = Brain.forgotten(ctx.instance, ctx.athanor_id, [older])
      assert Process.alive?(pid)
      refute_received {Brain, ^ref, {:ended, _reason}}

      owed = %{thread_id: thread.id, generation: 1}
      assert :ok = Brain.forgotten(ctx.instance, ctx.athanor_id, [owed])
      assert_receive {Brain, ^ref, {:ended, :forgotten}}, 5_000
      assert_receive {:session, "close", _close, _fields}, 5_000
      refute Process.alive?(pid)
    end

    test "no binding writes a models, a forget, an update or a status, " <>
           "however its turn stands",
         %{fake: fake, row: row, binding: binding} do
      brain = opened!(fake, row, binding)

      for command <- [
            %{"t" => "models", "id" => "mdl_1"},
            %{"t" => "forget", "id" => "obx_1", "session" => @session},
            %{"t" => "update", "id" => "upd_1"},
            %{"t" => "status", "id" => "sts_1"}
          ] do
        assert Brain.write(brain, binding, command) == {:error, :not_a_delivery}
      end

      brain = started!(fake, row, binding)

      for command <- [
            %{"t" => "models", "id" => "mdl_2"},
            %{"t" => "forget", "id" => "obx_2", "session" => @session},
            %{"t" => "update", "id" => "upd_2"},
            %{"t" => "status", "id" => "sts_2"}
          ] do
        assert Brain.write(brain, binding, command) == {:error, :not_a_delivery}
      end

      refute_sent()
    end

    test "discovery lists the harness's models for a person at a screen",
         %{fake: fake, ctx: ctx, row: row} do
      task = Task.async(fn -> Brain.models(ctx, row.id) end)
      assert %{"t" => "models", "id" => "mdl_" <> _ = id} = models = once_driver!(fake, row)
      assert Map.keys(models) == ["id", "t"]

      say(fake, row, %{
        "t" => "models",
        "id" => id,
        "models" => [
          %{"id" => "opus", "name" => "Opus", "efforts" => ["low", "high"]},
          %{"id" => "haiku", "name" => "Haiku", "efforts" => []}
        ],
        "access" => [%{"id" => "default", "name" => "Default mode"}]
      })

      assert Task.await(task, 10_000) == {:ok, @listing}
      assert running_sessions(fake, row) == []
      # What it listed is known, and says nothing of how the program stands.
      listed = %{nothing_known(row.id, row.epoch) | listing: @listing}
      assert Brain.known(ctx, row.id, row.epoch) == listed

      task = Task.async(fn -> Brain.models(ctx, row.id) end)
      %{"id" => id} = once_driver!(fake, row)
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => "not listed"})
      assert Task.await(task, 10_000) == {:error, {:refused, "not listed"}}

      # A list that did not come is its caller's to say.
      assert Brain.known(ctx, row.id, row.epoch) == listed
    end

    test "a listing names the model the program takes by default, and is known with it",
         %{fake: fake, ctx: ctx, row: row} do
      task = Task.async(fn -> Brain.models(ctx, row.id) end)
      %{"id" => id} = once_driver!(fake, row)

      say(fake, row, %{
        "t" => "models",
        "id" => id,
        "models" => [
          %{"id" => "opus", "name" => "Opus", "efforts" => ["low", "high"]},
          %{"id" => "haiku", "name" => "Haiku", "efforts" => []}
        ],
        "access" => [%{"id" => "default", "name" => "Default mode"}],
        "default" => "opus"
      })

      listing = %{@listing | default: "opus"}
      assert Task.await(task, 10_000) == {:ok, listing}
      assert Brain.known(ctx, row.id, row.epoch).listing == listing
    end

    # Nothing known of the row `id` at `epoch`, which it names.
    defp nothing_known(id, epoch), do: %{Brain.nothing_known() | shown: {id, epoch}}

    # Asks how `row`'s program stands, its driver answering `says`.
    defp status!(fake, ctx, row, says) do
      task = Task.async(fn -> Brain.status(ctx, row.id, row.epoch) end)
      assert %{"t" => "status", "id" => "sts_" <> _ = id} = command = once_driver!(fake, row)
      assert Map.keys(command) == ["id", "t"]
      says = Map.merge(%{"t" => "status", "offers" => ["update"]}, says)
      say(fake, row, Map.put(says, "id", id))
      Task.await(task, 10_000)
    end

    # One driver process, one command, no message: each of a program's
    # standings is answered as its driver named it, and is what is known.
    test "a status says how the program stands, as the driver named it, and it is known",
         %{fake: fake, ctx: ctx, row: row} do
      available = %{"program" => "available", "version" => "2.1.353"}

      for {says, stands} <- [
            {%{"program" => "missing"}, %{program: :missing}},
            {%{"program" => "blocked"}, %{program: :blocked}},
            {%{"program" => "outdated", "version" => "2.1.0"},
             %{program: :outdated, version: "2.1.0"}},
            {%{"program" => "unknown"}, %{program: :unknown}},
            {Map.merge(available, %{"account" => "signed_in", "plan" => "max"}),
             %{program: :available, version: "2.1.353", account: :signed_in, plan: "max"}},
            {Map.merge(available, %{"account" => "key", "connections" => ["OpenAI"]}),
             %{
               program: :available,
               version: "2.1.353",
               account: :key,
               connections: ["OpenAI"]
             }},
            {Map.put(available, "account", "signed_out"),
             %{program: :available, version: "2.1.353", account: :signed_out}},
            {Map.put(available, "account", "not_needed"),
             %{program: :available, version: "2.1.353", account: :not_needed}},
            {Map.merge(available, %{"account" => "unknown", "offers" => []}),
             %{program: :available, version: "2.1.353", account: :unknown, offers: []}}
          ] do
        assert {:ok, standing} = status!(fake, ctx, row, says)
        known = Brain.known(ctx, row.id, row.epoch)
        nothing = nothing_known(row.id, row.epoch)
        wants = %{nothing | offers: [:update], unsaid: false} |> Map.merge(stands)
        assert known == wants, inspect(says)
        assert standing == Map.take(wants, Map.keys(standing)), inspect(says)
      end

      assert running_sessions(fake, row) == []
      refute_sent()

      # It is the athanor's, the row's and that epoch's, and nobody else's.
      {other, _user} = person!("brain-knows-nothing")
      assert Brain.known(other, row.id, row.epoch) == nothing_known(row.id, row.epoch)
      assert Brain.known(ctx, row.id, row.epoch + 1) == nothing_known(row.id, row.epoch + 1)

      assert Brain.known(ctx, "mcp_another", row.epoch) ==
               nothing_known("mcp_another", row.epoch)

      # Kept a day, as a restart of CYFR forgets it with the cache.
      actor = Sanctum.Context.actor(ctx)
      key = Arca.Cache.Keys.brain_known(actor, row.id, row.epoch, :standing)
      [{^key, %{account: :unknown}, until}] = :ets.lookup(Arca.Cache.table_name(), key)
      day = :timer.hours(24)
      assert (until - System.monotonic_time(:millisecond)) in (day - 60_000)..day
      :ok = Arca.Cache.invalidate(key)
      assert Brain.known(ctx, row.id, row.epoch) == nothing_known(row.id, row.epoch)
    end

    # The third answer: the program could not be asked, or did not say its
    # account. It is known as that and takes nothing else away, until a
    # status answers.
    test "a status that did not answer is known as that, and what was known stands",
         %{fake: fake, ctx: ctx, row: row} do
      known = fn -> Brain.known(ctx, row.id, row.epoch) end
      signed = %{"program" => "available", "version" => "2.1.353", "account" => "signed_in"}
      assert {:ok, %{unanswered: nil}} = status!(fake, ctx, row, signed)

      task = Task.async(fn -> Brain.status(ctx, row.id, row.epoch) end)
      once_driver!(fake, row)
      written_and_reading!()
      Scripted.end_sessions(fake, row.id)
      assert Task.await(task, 10_000) == {:error, :lost}
      assert %{account: :signed_in, version: "2.1.353"} = known.()
      assert %{unanswered: %{at: %DateTime{}, reason: nil}} = known.()

      task = Task.async(fn -> Brain.status(ctx, row.id, row.epoch) end)
      %{"id" => id} = once_driver!(fake, row)
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => "It runs no program."})
      assert Task.await(task, 10_000) == {:error, {:refused, "It runs no program."}}
      assert %{account: :signed_in, unanswered: %{reason: "It runs no program."}} = known.()

      # The program is there and did not say its account.
      says = Map.delete(signed, "account")
      assert {:ok, %{account: nil, unanswered: %{}}} = status!(fake, ctx, row, says)
      assert %{program: :available, account: nil, unanswered: %{reason: nil}} = known.()

      assert {:ok, _} = status!(fake, ctx, row, signed)
      assert %{account: :signed_in, unanswered: nil} = known.()
      refute_sent()
    end

    test "a status is one at a time, watched, told at its end and refused while the program is " <>
           "installed, and an install waits for it",
         %{fake: fake, ctx: ctx, row: row} do
      test = self()
      actor = Sanctum.Context.actor(ctx)
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.program_rows(actor))
      known = fn -> Brain.known(ctx, row.id, row.epoch) end
      refute known.().asking
      asker = spawn(fn -> Brain.status(ctx, row.id, row.epoch) end)
      %{"t" => "status", "id" => id} = once_driver!(fake, row)
      written_and_reading!()
      watch = Process.monitor(asker)
      Process.exit(asker, :kill)
      assert_receive {:DOWN, ^watch, :process, ^asker, :killed}, 5_000
      assert known.().asking
      assert %{status: {holder, monitor}} = Brain.watch(ctx, row.id, row.epoch)
      spawn(fn -> send(test, {:joined, Brain.status(ctx, row.id, row.epoch)}) end)

      wait_until(
        fn -> match?(%{once: %{joined: [_one]}}, :sys.get_state(holder)) end,
        5_000,
        "the second ask waiting on the first"
      )

      spawn(fn -> send(test, {:installed, Brain.update(ctx, row.id, row.epoch)}) end)
      assert_receive %Cyfr.Bus.ProgramRows{kind: :changed}, 5_000
      refute_receive {:session, "open", _install, _fields}, 300

      say(fake, row, %{"t" => "status", "id" => id, "program" => "missing", "offers" => []})
      assert_receive {:joined, {:ok, %{program: :missing}}}, 5_000
      assert_receive {:DOWN, ^monitor, :process, ^holder, :normal}, 5_000
      assert_receive %Cyfr.Bus.ProgramRows{kind: :changed}, 5_000

      %{"t" => "update", "id" => update} = once_driver!(fake, row)
      assert Brain.status(ctx, row.id, row.epoch) == {:error, :installing}
      done = %{"t" => "updated", "id" => update, "change" => "installed", "after" => "2.1.339"}
      say(fake, row, done)
      assert_receive {:installed, {:ok, _versions}}, 5_000
      # What it left there is said by its next status, which each page asks.
      assert %{program: :available, version: "2.1.339", unsaid: true, asking: false} = known.()
    end

    test "a status runs for no turn, no other athanor, no row at another epoch and no row " <>
           "but a brain's",
         %{ctx: ctx, row: row} do
      guest = Sanctum.Context.enter_guest(ctx)
      assert Brain.status(guest, row.id, row.epoch) == {:error, :not_interactive}
      {other, _user} = person!("brain-status-other")
      theirs = brain_row!(other, "claude-code-theirs")
      assert Brain.status(ctx, theirs.id, theirs.epoch) == {:error, :row_not_found}
      assert Brain.status(ctx, row.id, row.epoch + 1) == {:error, :row_changed}

      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^row.id),
          set: [talk: "mcp"]
        )

      assert Brain.status(ctx, row.id, row.epoch) == {:error, :not_a_brain_row}
      refute_received {:session, "open", _open, _fields}
    end

    # A program not there is asked for no list; a status asks whether it
    # still is not.
    test "a program a status found missing is asked nothing but its status",
         %{fake: fake, ctx: ctx, row: row} do
      assert {:ok, %{program: :missing}} = status!(fake, ctx, row, %{"program" => "missing"})
      assert Brain.models(ctx, row.id) == {:error, :not_installed}
      refute_receive {:session, "open", _asked, _fields}, 300

      there = %{"program" => "available", "version" => "2.1.353", "account" => "signed_out"}
      assert {:ok, _} = status!(fake, ctx, row, there)
      task = Task.async(fn -> Brain.models(ctx, row.id) end)
      %{"t" => "models", "id" => id} = once_driver!(fake, row)
      answered!(fake, row, id)
      assert {:ok, _} = Task.await(task, 10_000)
    end

    test "a list asked while the row is asked for it is that ask's answer, over one session",
         %{fake: fake, ctx: ctx, row: row} do
      test = self()
      {_asker, holder, id} = discovering!(fake, ctx, row)
      spawn(fn -> send(test, {:joined, Brain.models(ctx, row.id)}) end)

      wait_until(
        fn -> match?(%{once: %{joined: [_one]}}, :sys.get_state(holder)) end,
        5_000,
        "the second ask waiting on the first"
      )

      refute_receive {:session, "open", _another, _fields}, 100
      answered!(fake, row, id)
      assert_receive {:asked, {:ok, %{models: []}} = answer}, 5_000
      assert_receive {:joined, ^answer}, 5_000
      given_back!(fake, ctx, row)
    end

    # A question to a program is the row's, not the page's that asked it:
    # the page goes, the question ends in its own time, and its answer is
    # known to whoever comes next.
    test "a discovery whose caller dies goes on to its answer, which is known, all given back",
         %{fake: fake, ctx: ctx, row: row} do
      {asker, holder, id} = discovering!(fake, ctx, row)
      watch = Process.monitor(asker)
      Process.exit(asker, :kill)
      assert_receive {:DOWN, ^watch, :process, ^asker, :killed}, 5_000
      assert %{once: %{}} = :sys.get_state(holder)
      answered!(fake, row, id)
      ends_giving_back!(holder, :normal, fake, ctx, row)
      assert %{listing: %{models: []}} = Brain.known(ctx, row.id, row.epoch)
    end

    test "a status is over as its holder is, though the registry has not yet heard of that end",
         %{fake: fake, ctx: ctx, row: row} do
      task = Task.async(fn -> Brain.status(ctx, row.id, row.epoch) end)
      %{"t" => "status", "id" => id} = once_driver!(fake, row)
      assert %{status: {_pid, _monitor}} = Brain.watch(ctx, row.id, row.epoch)

      registry = for {_, pid, _, _} <- Supervisor.which_children(Opus.Brain.Registry), do: pid
      Enum.each(registry, &:sys.suspend/1)
      on_exit(fn -> Enum.each(registry, &:sys.resume/1) end)
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => "It runs no program."})
      assert Task.await(task, 5_000) == {:error, {:refused, "It runs no program."}}
      assert Brain.watch(ctx, row.id, row.epoch) == %{}
      Enum.each(registry, &:sys.resume/1)
    end

    # 60 seconds for the question and its answer. A driver gives up on its
    # program's answer before that, so its own words come first.
    test "a status has a minute in all, its driver's own bound inside it",
         %{fake: fake, ctx: ctx, row: row} do
      asker = spawn(fn -> Brain.status(ctx, row.id, row.epoch) end)
      %{"id" => id} = once_driver!(fake, row)
      assert %{status: {holder, _monitor}} = Brain.watch(ctx, row.id, row.epoch)
      %{until: until} = :sys.get_state(holder)
      assert (until - System.monotonic_time(:millisecond)) in 50_000..60_000
      assert Wire.status_wait_ms() < 60_000
      watch = Process.monitor(asker)
      say(fake, row, %{"t" => "status", "id" => id, "program" => "missing", "offers" => []})
      assert_receive {:DOWN, ^watch, :process, ^asker, :normal}, 5_000
    end

    test "a cleanup whose caller dies while its session opens writes nothing, all given back",
         %{fake: fake, ctx: ctx, row: row, thread: thread} do
      record = owed!(ctx, thread.id, row)
      Scripted.hold(fake, "opened")
      asker = spawn(fn -> Brain.forget(ctx.instance, record) end)
      assert_receive {:held, "opened", service}, 5_000
      holder = Brain.whereis(ctx.instance, ctx.athanor_id, thread.id)

      # The driver's hello stands before the open answers: what is read
      # first, the hello or the caller's death, decides the write.
      say(fake, row, hello())
      Process.exit(asker, :kill)
      send(service, :go)
      ends_giving_back!(holder, :normal, fake, ctx, row)
      refute_sent()
    end

    test "a discovery waiting on its driver ends on shutdown at once, all given back",
         %{fake: fake, ctx: ctx, row: row} do
      {_asker, holder, _id} = discovering!(fake, ctx, row)
      stopper = Task.async(fn -> DynamicSupervisor.terminate_child(Brain.Holders, holder) end)
      ends_giving_back!(holder, :shutdown, fake, ctx, row)
      assert Task.await(stopper) == :ok
      assert_receive {:asked, {:error, :lost}}, 1_000
    end

    test "a discovery ends on its row's end, its caller answered only once its close is",
         %{fake: fake, ctx: ctx, row: row} do
      {_asker, holder, _id} = discovering!(fake, ctx, row)
      Scripted.hold(fake, "close")
      :ok = Opus.Programs.end_mounts(ctx.instance, ctx.athanor_id, row.id)
      assert_receive {:held, "close", closer}, 1_000
      refute_received {:asked, _answer}
      send(closer, :go)
      ends_giving_back!(holder, :normal, fake, ctx, row)
      assert_receive {:asked, {:error, :lost}}, 1_000
    end

    test "a discovery ends when the box tells it to stand down for its row's change",
         %{fake: fake, ctx: ctx, row: row} do
      {_asker, holder, _id} = discovering!(fake, ctx, row)

      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^row.id),
          set: [epoch: row.epoch + 1]
        )

      changed = %{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: row.id,
        epoch: row.epoch + 1
      }

      ended = Process.monitor(holder)
      reading = Process.monitor(:sys.get_state(holder).reader)

      # The replaced session's close and the successor's sync each end it at
      # the service, which the reader would hear: with both held there, only
      # the box's telling stops the reading.
      Scripted.hold(fake, "close")
      Scripted.hold(fake, "sync")

      successor =
        Task.async(fn ->
          with {:ok, _grant} <- Opus.Programs.hold(changed), do: Opus.Programs.release(changed)
        end)

      assert_receive {:held, "close", closer}, 1_000
      assert_receive {:held, "sync", syncing}, 1_000
      assert_receive {:DOWN, ^reading, :process, _reader, :killed}, 1_000
      send(closer, :go)
      send(syncing, :go)
      assert_receive {:DOWN, ^ended, :process, ^holder, :normal}, 1_000
      assert_receive {:asked, {:error, :lost}}, 1_000
      assert Task.await(successor) == :ok
      given_back!(fake, ctx, row)
    end

    test "a discovery ends when its driver exits, all given back",
         %{fake: fake, ctx: ctx, row: row} do
      {_asker, holder, _id} = discovering!(fake, ctx, row)
      Scripted.end_sessions(fake, row.id)
      ends_giving_back!(holder, :normal, fake, ctx, row)
      assert_receive {:asked, {:error, :lost}}, 1_000
    end

    test "a discovery ends when its reader dies, all given back",
         %{fake: fake, ctx: ctx, row: row} do
      {_asker, holder, _id} = discovering!(fake, ctx, row)
      Process.exit(:sys.get_state(holder, 1_000).reader, :kill)
      ends_giving_back!(holder, :normal, fake, ctx, row)
      assert_receive {:asked, {:error, :lost}}, 1_000
    end

    test "a discovery ends at the first read the box refuses, all given back",
         %{fake: fake, ctx: ctx, row: row} do
      Scripted.refuse_once(fake, "recv", "bad_request")
      test = self()
      spawn(fn -> send(test, {:asked, Brain.models(ctx, row.id)}) end)
      assert_receive {:asked, {:error, :lost}}, 3_000
      given_back!(fake, ctx, row)
    end

    test "a discovery sets its deadline, a minute, and ends when it comes, all given back",
         %{fake: fake, ctx: ctx, row: row} do
      # A trace session of the test's own: it reads the timer the holder
      # sets and delivers that timer's message, so no minute is waited out.
      session = :trace.session_create(:brain_deadline, self(), [])
      on_exit(fn -> :trace.session_destroy(session) end)
      :trace.process(session, :new_processes, true, [:call])
      :trace.function(session, {:erlang, :send_after, :_}, true, [])

      {_asker, holder, _id} = discovering!(fake, ctx, row)

      # The minute is the caller's, so the timer is what is left of it. The
      # holder's claim deadline, armed as it began, is another timer.
      assert_receive {:trace, ^holder, :call,
                      {:erlang, :send_after, [ms, ^holder, :once_over | _]}}
                     when ms in 55_000..60_000,
                     1_000

      send(holder, :once_over)
      ends_giving_back!(holder, :normal, fake, ctx, row)
      assert_receive {:asked, {:error, :lost}}, 1_000
    end

    test "a sync of its owner under the same version does not end a discovery",
         %{fake: fake, ctx: ctx, row: row} do
      {_asker, holder, id} = discovering!(fake, ctx, row)
      controller = GenServer.whereis(Opus.Programs.via("local"))
      Scripted.hold_again(controller)
      assert_receive {:control, "sync", _message, _fields}, 2_000
      # The sync settled, and what it told the holder is handled.
      wait_until(
        fn -> :sys.get_state(controller).inflight == nil end,
        2_000,
        "the sync to settle"
      )

      :sys.get_state(holder)

      answered!(fake, row, id)
      assert_receive {:asked, {:ok, %{models: []}}}, 5_000
    end

    test "a discovery takes the first line after the hello as its answer, whatever follows it",
         %{fake: fake, ctx: ctx, row: row} do
      task = Task.async(fn -> Brain.models(ctx, row.id) end)
      assert_receive {:session, "open", _open, _fields}, 5_000
      first_read!()
      # The read after the hello is held, so both lines come in its answer.
      Scripted.hold(fake, "recv")
      say(fake, row, hello())
      %{"t" => "models", "id" => id} = sent()
      assert_receive {:held, "recv", read}, 5_000
      answered!(fake, row, id)
      say(fake, row, "not a line of the wire")
      send(read, :go)
      assert {:ok, %{models: []}} = Task.await(task, 5_000)
    end

    test "a discovery whose driver's first line is no hello writes nothing and reads unreadable",
         %{fake: fake, ctx: ctx, row: row} do
      task = Task.async(fn -> Brain.models(ctx, row.id) end)
      assert_receive {:session, "open", _open, _fields}, 5_000
      first_read!()
      say(fake, row, %{"t" => "accepted", "id" => "stp_1"})
      assert Task.await(task, 5_000) == {:error, :unreadable}
      refute_sent()
    end

    test "a status or a discovery whose driver's hello names an older wire version answers as " <>
           "an old driver, and a newer one as a new driver, with nothing written",
         %{fake: fake, ctx: ctx, row: row} do
      for {ask, v, said} <- [
            {fn -> Brain.status(ctx, row.id, row.epoch) end, Wire.version() - 1, :old_driver},
            {fn -> Brain.models(ctx, row.id) end, Wire.version() - 1, :old_driver},
            {fn -> Brain.status(ctx, row.id, row.epoch) end, Wire.version() + 1, :new_driver}
          ] do
        task = Task.async(ask)
        assert_receive {:session, "open", _open, _fields}, 5_000
        first_read!()
        say(fake, row, %{hello() | "v" => v})
        assert Task.await(task, 5_000) == {:error, said}
        refute_sent()
      end
    end

    test "a holder of one command shows neither its command nor its grant's key in its status",
         %{fake: fake, ctx: ctx, row: row, thread: thread} do
      record = owed!(ctx, thread.id, row)
      task = Task.async(fn -> Brain.forget(ctx.instance, record) end)
      assert %{"t" => "forget", "id" => id, "session" => @session} = once_driver!(fake, row)
      written_and_reading!()
      holder = Brain.whereis(ctx.instance, ctx.athanor_id, thread.id)

      status =
        inspect(:sys.get_status(holder, 1_000), limit: :infinity, printable_limit: :infinity)

      refute status =~ @session
      refute status =~ id
      refute status =~ inspect(:sys.get_state(holder).grant.owner_key)

      say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
      assert Task.await(task, 5_000) == :forgot
    end

    test "an open held to just before the deadline and then the write: the write is cut at it, " <>
           "and the caller answered after the close",
         %{fake: fake, ctx: ctx, row: row} do
      Scripted.hold(fake, "opened", 30_000)
      until = due_in!(ctx, row, 3_000)
      assert_receive {:held, "opened", opening}, 2_000
      # sleep-ok: the open is held until just before the deadline, which is the case itself
      Process.sleep(max(until - 1_500 - System.monotonic_time(:millisecond), 0))

      Scripted.hold(fake, "send", 30_000)
      Scripted.hold(fake, "close", 30_000)
      say(fake, row, hello())
      send(opening, :go)
      assert_receive {:held, "send", writing}, 1_500

      assert_receive {:held, "close", closing}, by(until)
      refute_received {:asked, _answer}
      send(closing, :go)
      assert_receive {:asked, {:error, :lost}}, 1_000
      given_back!(fake, ctx, row)
      send(writing, :go)
    end

    test "an open out at the deadline is cut at it, and the caller answered after its lifetime's close",
         %{fake: fake, ctx: ctx, row: row} do
      Scripted.hold(fake, "opened", 30_000)
      until = due_in!(ctx, row, 1_500)
      assert_receive {:held, "opened", opening}, 1_500
      Scripted.hold(fake, "close", 30_000)

      assert_receive {:held, "close", closing}, by(until)
      # Longer than a release waits: only the holder's own wait on the
      # close of the lifetime it minted keeps the answer back.
      refute_receive {:asked, _answer}, Opus.Programs.Box.release_timeout_ms() + 500
      # The fake holds both of two closes that come at once, so a second is
      # told as held or as let through.
      refute_received {:held, "close", _second}
      refute_received {:session, "close", _through, _fields}
      send(closing, :go)
      assert_receive {:asked, {:error, :deadline}}, 1_000
      assert_receive {:session, "close", %{"lifetime" => lifetime}, _fields}, 1_000
      given_back!(fake, ctx, row)
      refute_received {:session, "close", %{"lifetime" => ^lifetime}, _fields}
      send(opening, :go)
    end

    test "a refused open's close, confirmed before its holder hears of either, is the only one",
         %{fake: fake, ctx: ctx, row: row} do
      Scripted.refuse_once(fake, "open", "capacity")
      Scripted.hold(fake, "open", 15_000)
      until = System.monotonic_time(:millisecond) + 60_000
      {holder, command} = one_command!(ctx, row, until)
      asked = :gen_server.send_request(holder, command)
      assert_receive {:held, "open", opening}, 3_000

      confirmed_unheard!(fake, holder, fn -> send(opening, :go) end)

      assert {:reply, {:error, {:refused, :capacity, _boot}}} =
               :gen_server.wait_response(asked, 1_000)

      refute_received {:session, "close", _wire, _fields}
      given_back!(fake, ctx, row)
    end

    test "a replaced row's close, confirmed before its holder hears of it, is the only one",
         %{fake: fake, ctx: ctx, row: row} do
      {_asker, holder, _id} = discovering!(fake, ctx, row)

      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^row.id),
          set: [epoch: row.epoch + 1]
        )

      changed = %{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: row.id,
        epoch: row.epoch + 1
      }

      successor =
        confirmed_unheard!(fake, holder, fn ->
          Task.async(fn ->
            with {:ok, _grant} <- Opus.Programs.hold(changed), do: Opus.Programs.release(changed)
          end)
        end)

      assert_receive {:asked, {:error, :lost}}, 1_000
      refute_received {:session, "close", _wire, _fields}
      assert Task.await(successor) == :ok
      given_back!(fake, ctx, row)
    end

    test "a hold out at the deadline is cut at it, and nothing is opened",
         %{fake: fake, ctx: ctx, row: row} do
      Scripted.hold(fake, "sync", 30_000)
      until = due_in!(ctx, row, 1_500)
      assert_receive {:held, "sync", syncing}, 1_500

      assert_receive {:asked, {:error, :backends_unavailable}}, by(until)
      send(syncing, :go)
      given_back!(fake, ctx, row)
      refute_received {:session, "open", _open, _fields}
    end

    # A service that starts beside the CYFR does not answer yet: a discovery
    # asks it again by itself, and is answered.
    test "a discovery asked while the service does not answer is answered once it does",
         %{fake: fake, ctx: ctx, row: row} do
      Scripted.down(fake)
      task = Task.async(fn -> Brain.models(ctx, row.id) end)
      refute Task.yield(task, 1_500)
      Scripted.up(fake)
      %{"t" => "models", "id" => id} = once_driver!(fake, row)
      answered!(fake, row, id)
      assert {:ok, %{models: []}} = Task.await(task, 10_000)
    end

    test "a hold cut at the deadline answers only once its holder is no owner's",
         %{fake: fake, ctx: ctx, row: row} do
      Scripted.hold(fake, "sync", 30_000)
      until = due_in!(ctx, row, 1_500)
      assert_receive {:held, "sync", syncing}, 1_500
      controller = GenServer.whereis(Opus.Programs.via("local"))
      :ok = :sys.suspend(controller)

      try do
        # Past the deadline and short of a release's wait: a Box that cannot
        # hear the release keeps the answer back.
        refute_receive {:asked, _answer}, by(until)
      after
        :ok = :sys.resume(controller)
      end

      assert_receive {:asked, {:error, :backends_unavailable}}, 1_000
      refute is_map_key(:sys.get_state(controller).owners, controller_key(ctx, row))
      send(syncing, :go)
      given_back!(fake, ctx, row)
    end

    test "a stale boot's second hold has only what is left of the deadline",
         %{fake: fake, ctx: ctx, row: row} do
      Scripted.hold(fake, "open", 30_000)
      Scripted.refuse_once(fake, "open", "stale_boot")
      until = due_in!(ctx, row, 3_000)
      assert_receive {:held, "open", opening}, 2_000
      Scripted.hold(fake, "sync", 30_000)
      send(opening, :go)
      assert_receive {:held, "sync", syncing}, 2_000

      # The way out's release waits behind the sync still out, its bound.
      assert_receive {:asked, {:error, :backends_unavailable}},
                     by(until) + Opus.Programs.Box.release_timeout_ms()

      send(syncing, :go)
      given_back!(fake, ctx, row)
    end

    test "nothing is asked of the box for a command whose deadline has passed",
         %{ctx: ctx, row: row} do
      _until = due_in!(ctx, row, 0)
      assert_receive {:asked, {:error, :deadline}}, 1_000
      refute_received {:control, "sync", _sync, _fields}
      refute_received {:session, "open", _open, _fields}
    end

    for path <- [:models, :forget] do
      test "a #{path}'s caller waits its deadline, the way out's bound and a margin",
           %{fake: fake, ctx: ctx, row: row, thread: thread} do
        record = owed!(ctx, thread.id, row)
        session = :trace.session_create(:brain_caller, self(), [])
        on_exit(fn -> :trace.session_destroy(session) end)
        :trace.process(session, :new_processes, true, [:call])
        :trace.function(session, {GenServer, :call, 3}, true, [])

        asked = System.monotonic_time(:millisecond)

        task =
          case unquote(path) do
            :models -> Task.async(fn -> Brain.models(ctx, row.id) end)
            :forget -> Task.async(fn -> Brain.forget(ctx.instance, record) end)
          end

        %{"id" => id} = once_driver!(fake, row)
        say(fake, row, %{"t" => "refused", "id" => id, "reason" => "no"})
        assert Task.await(task, 5_000) == {:error, {:refused, "no"}}

        asker = task.pid

        assert_receive {:trace, ^asker, :call, {GenServer, :call, [_holder, message, wait]}}
                       when elem(message, 0) in [:once, :forget],
                       1_000

        deadline = elem(message, tuple_size(message) - 1) - asked
        box = Opus.Programs.Box

        # Both are read from what the caller sent: neither moves alone.
        assert_in_delta wait,
                        deadline + box.close_timeout_ms() + box.release_timeout_ms() + 5_000,
                        500
      end
    end

    for exit <- [
          :answer,
          :unreadable,
          :dropped,
          :row_ended,
          :stand_down,
          :shutdown,
          :driver_exit,
          :reader_death,
          :deadline,
          :refused_read,
          :write_unanswered,
          :open_refused
        ] do
      test "the caller's answer comes after the close: #{exit}",
           %{fake: fake, ctx: ctx, row: row} do
        Scripted.hold(fake, "close", 30_000)
        left_by!(unquote(exit), fake, ctx, row)
        assert_receive {:held, "close", closing}, 2_000
        refute_receive {:asked, _answer}, 300
        send(closing, :go)
        assert_receive {:asked, _answer}, 2_000
      end
    end

    test "a one command whose write meets its session ended for memory answers lost, and its " <>
           "holder ends without a crash",
         %{fake: fake, ctx: ctx, row: row} do
      test = self()
      Scripted.hold(fake, "send", 30_000)
      spawn(fn -> send(test, {:asked, Brain.models(ctx, row.id)}) end)
      assert_receive {:session, "open", _open, _fields}, 5_000
      first_read!()
      say(fake, row, hello())
      assert_receive {:held, "send", writing}, 5_000
      Scripted.end_sessions_for_memory(fake, row.id, :cap)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(writing, :go)
          assert_receive {:asked, answer}, 10_000
          assert answer == {:error, :lost}
          # A crash report is logged before its process is gone: once no
          # holder is left, every line it would log has been logged.
          wait_until(
            fn -> Registry.count(Opus.Brain.Registry) == 0 end,
            5_000,
            "the holder to end"
          )

          Logger.flush()
        end)

      refute log =~ "CaseClauseError"
      refute log =~ "terminating"
    end

    @tag :long
    @tag timeout: 180_000
    @tag ownership_timeout: 180_000
    test "at the real minute, a write begun just before the deadline is cut at it and its " <>
           "caller answered with nothing of the holder's left",
         %{fake: fake, ctx: ctx, row: row} do
      Scripted.hold(fake, "opened", 90_000)
      began = System.monotonic_time(:millisecond)
      test = self()
      spawn(fn -> send(test, {:asked, Brain.models(ctx, row.id)}) end)
      assert_receive {:held, "opened", opening}, 5_000
      renewing_until(began + 58_000)

      Scripted.hold(fake, "send", 30_000)
      say(fake, row, hello())
      send(opening, :go)
      assert_receive {:held, "send", writing}, 2_000

      assert_receive {:asked, answer}, 10_000
      assert answer == {:error, :lost}
      assert System.monotonic_time(:millisecond) - began < 64_000
      assert running_sessions(fake, row) == []
      state = :sys.get_state(Opus.Programs.via("local"))
      refute is_map_key(state.owners, controller_key(ctx, row))
      send(writing, :go)
    end

    test "a line that answers another command says nothing of the account",
         %{fake: fake, ctx: ctx, row: row} do
      task = Task.async(fn -> Brain.models(ctx, row.id) end)
      once_driver!(fake, row)

      say(fake, row, %{
        "t" => "refused",
        "id" => "mdl_another",
        "reason" => "Sign it in.",
        "account" => "signed_out"
      })

      assert Task.await(task, 10_000) == {:error, :unreadable}
      assert Brain.known(ctx, row.id, row.epoch).account == nil
    end

    test "discovery runs for no turn, no other athanor and no row but a brain's",
         %{ctx: ctx, row: row} do
      # A call in a turn's chain, as the gate hands a provider one.
      assert Brain.models(Sanctum.Context.enter_guest(ctx), row.id) == {:error, :not_interactive}

      {other, _user} = person!("brain-other")
      theirs = brain_row!(other, "claude-code-theirs")
      assert Brain.models(ctx, theirs.id) == {:error, :row_not_found}

      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^row.id),
          set: [command: "npx -y @anthropic-ai/claude-code@2.1.323", env: %{}]
        )

      assert Brain.models(ctx, row.id) == {:error, :no_driver}
      refute_received {:session, "open", _open, _fields}
    end

    test "an update answers the versions before and after, and the version after is known",
         %{fake: fake, ctx: ctx, row: row} do
      task = Task.async(fn -> Brain.update(ctx, row.id, row.epoch) end)
      assert %{"t" => "update", "id" => "upd_" <> _ = id} = command = once_driver!(fake, row)
      assert Map.keys(command) == ["id", "t"]
      did = %{"t" => "updated", "change" => "changed", "before" => "2.1.323"}
      say(fake, row, Map.merge(did, %{"id" => id, "after" => "2.1.337"}))

      assert Task.await(task, 10_000) ==
               {:ok, %{change: :changed, before: "2.1.323", after: "2.1.337"}}

      assert running_sessions(fake, row) == []
      assert Brain.known(ctx, row.id, row.epoch).version == "2.1.337"
    end

    # What an update did is its driver's word, unchanged and unknown among
    # them: one that left no version to read claims none.
    test "an update that changed nothing, or left no version to read, says so",
         %{fake: fake, ctx: ctx, row: row} do
      for {says, did, version} <- [
            {%{"change" => "unchanged", "before" => "2.1.337", "after" => "2.1.337"},
             %{change: :unchanged, before: "2.1.337", after: "2.1.337"}, "2.1.337"},
            {%{"change" => "unknown", "before" => "2.1.337"},
             %{change: :unknown, before: "2.1.337", after: nil}, nil}
          ] do
        task = Task.async(fn -> Brain.update(ctx, row.id, row.epoch) end)
        %{"t" => "update", "id" => id} = once_driver!(fake, row)
        say(fake, row, Map.merge(says, %{"t" => "updated", "id" => id}))
        assert Task.await(task, 10_000) == {:ok, did}
        assert Brain.known(ctx, row.id, row.epoch).version == version
      end
    end

    test "an update of a program missing from the row's folder installs it: no version " <>
           "before, and the version after is known",
         %{fake: fake, ctx: ctx, row: row} do
      task = Task.async(fn -> Brain.update(ctx, row.id, row.epoch) end)
      %{"t" => "update", "id" => id} = once_driver!(fake, row)
      say(fake, row, installed(id))

      assert Task.await(task, 10_000) ==
               {:ok, %{change: :installed, before: nil, after: "2.1.339"}}

      assert Brain.known(ctx, row.id, row.epoch).version == "2.1.339"
    end

    # An install is the row's: it runs to its end though the page that began
    # it goes, whoever reads the program knows of it, and a second press is
    # given its answer.
    test "an install whose caller dies goes on, is told and watched, is joined by the next ask",
         %{fake: fake, ctx: ctx, row: row} do
      test = self()
      actor = Sanctum.Context.actor(ctx)
      known = fn -> Brain.known(ctx, row.id, row.epoch) end
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.program_rows(actor))
      refute known.().installing

      asker = spawn(fn -> Brain.update(ctx, row.id, row.epoch) end)
      assert_receive %Cyfr.Bus.ProgramRows{kind: :changed}, 5_000
      %{"t" => "update", "id" => id} = once_driver!(fake, row)
      written_and_reading!()
      watch = Process.monitor(asker)
      Process.exit(asker, :kill)
      assert_receive {:DOWN, ^watch, :process, ^asker, :killed}, 5_000
      assert known.().installing
      assert %{update: {holder, monitor}} = Brain.watch(ctx, row.id, row.epoch)

      spawn(fn -> send(test, {:joined, Brain.update(ctx, row.id, row.epoch)}) end)

      wait_until(
        fn -> match?(%{once: %{joined: [_one]}}, :sys.get_state(holder)) end,
        5_000,
        "the second press waiting on the first"
      )

      say(fake, row, installed(id))
      assert_receive {:joined, {:ok, %{change: :installed, after: "2.1.339"}}}, 5_000
      assert_receive {:DOWN, ^monitor, :process, ^holder, :normal}, 5_000
      assert %{installing: false, version: "2.1.339"} = known.()
      assert Brain.watch(ctx, row.id, row.epoch) == %{}
    end

    defp installed(id),
      do: %{"t" => "updated", "id" => id, "change" => "installed", "after" => "2.1.339"}

    # An install that failed leaves no program in the folder: every reader
    # of the program is told, with the driver's sentence, the program is asked
    # nothing, and an install that ends well ends it.
    test "an install that fails is known with the driver's sentence and told, its program " <>
           "is asked nothing, and an install that ends well ends it",
         %{fake: fake, ctx: ctx, row: row} do
      actor = Sanctum.Context.actor(ctx)
      known = fn -> Brain.known(ctx, row.id, row.epoch) end
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.program_rows(actor))

      task = Task.async(fn -> Brain.update(ctx, row.id, row.epoch) end)
      %{"t" => "update", "id" => id} = once_driver!(fake, row)
      assert_receive %Cyfr.Bus.ProgramRows{kind: :changed}, 5_000

      words = "Claude Code's installer failed with status 6."
      failed = %{"t" => "refused", "id" => id, "reason" => words, "program" => "missing"}
      say(fake, row, failed)
      assert {:error, {:refused, ^words}} = Task.await(task, 10_000)
      wait_until(fn -> known.().install != nil end, 5_000, "the failed install known")
      assert_receive %Cyfr.Bus.ProgramRows{kind: :changed}, 5_000

      assert %{
               installing: false,
               program: :missing,
               version: nil,
               install: %{at: %DateTime{}, reason: ^words}
             } = known.()

      assert Brain.models(ctx, row.id) == {:error, :not_installed}
      refute_receive {:session, "open", _asked, _fields}, 300

      task = Task.async(fn -> Brain.update(ctx, row.id, row.epoch) end)
      %{"t" => "update", "id" => id} = once_driver!(fake, row)
      say(fake, row, installed(id))

      assert Task.await(task, 10_000) ==
               {:ok, %{change: :installed, before: nil, after: "2.1.339"}}

      wait_until(fn -> known.().install == nil end, 5_000, "the failed install over")
      assert known.().version == "2.1.339"
    end

    # How the program stands after a refused update is a member of the answer:
    # one that is there ends a failed install, whatever the words, and words
    # that name an installer or a missing program say nothing.
    test "an update refused of a program that is there ends a failed install, and its words " <>
           "never say how it stands",
         %{fake: fake, ctx: ctx, row: row} do
      known = fn -> Brain.known(ctx, row.id, row.epoch) end

      update = fn says ->
        task = Task.async(fn -> Brain.update(ctx, row.id, row.epoch) end)
        %{"t" => "update", "id" => id} = once_driver!(fake, row)
        say(fake, row, Map.merge(says, %{"t" => "refused", "id" => id}))
        Task.await(task, 10_000)
      end

      words = "Claude Code's installer did not finish. Install it again."

      # The version there now is known, and each page asks how it stands.
      for {program, version} <- [
            {"available", "2.1.337"},
            {"unknown", nil},
            {"outdated", "2.1.3"},
            {"blocked", nil}
          ] do
        assert {:error, _} = update.(%{"reason" => words, "program" => "missing"})
        assert %{reason: ^words} = known.().install
        Scripted.stands!(ctx, row, account: :signed_in, version: "2.1.323")
        says = if version, do: %{"version" => version}, else: %{}
        says = Map.merge(says, %{"reason" => words, "program" => program})
        assert {:error, {:refused, ^words}} = update.(says)
        assert %{install: nil, version: ^version, unsaid: true} = known.()
        assert to_string(known.().program) == program
      end

      for words <- [
            "Claude Code's installer failed: it did not start.",
            "Claude Code is not installed in this row's folder yet; install it first.",
            "Claude Code's updater failed."
          ] do
        before = %{known.() | unsaid: true}
        assert {:error, {:refused, ^words}} = update.(%{"reason" => words})
        assert known.() == before
      end
    end

    # The folder is the updater's while it runs: a discovery asked then opens
    # nothing, and one out when the update is asked runs first.
    test "a discovery asked while the row is installed opens nothing, and an install waits for " <>
           "the discovery out",
         %{fake: fake, ctx: ctx, row: row} do
      test = self()
      {_asker, _holder, listing} = discovering!(fake, ctx, row)

      spawn(fn -> send(test, {:installed, Brain.update(ctx, row.id, row.epoch)}) end)
      wait_until(fn -> Brain.known(ctx, row.id, row.epoch).installing end, 5_000, "installing")
      refute_receive {:session, "open", _install, _fields}, 300

      answered!(fake, row, listing)
      assert_receive {:asked, {:ok, _listing}}, 5_000
      %{"t" => "update", "id" => update} = once_driver!(fake, row)

      assert Brain.models(ctx, row.id) == {:error, :installing}
      refute_receive {:session, "open", _another, _fields}, 300

      say(fake, row, installed(update))
      assert_receive {:installed, {:ok, _versions}}, 5_000
    end

    test "an update's version that is no version is none, and is not known",
         %{fake: fake, ctx: ctx, row: row} do
      for {before, later} <- [
            {"2.1.323/x", "2.1.337"},
            {"2.1.337", "2.1.345+https://example.invalid/?key=SAMPLE-ONLY-123"}
          ] do
        task = Task.async(fn -> Brain.update(ctx, row.id, row.epoch) end)
        %{"t" => "update", "id" => id} = once_driver!(fake, row)
        did = %{"t" => "updated", "change" => "changed", "before" => before, "after" => later}
        say(fake, row, Map.put(did, "id", id))
        version = Wire.program_version(later)
        before = Wire.program_version(before)

        assert Task.await(task, 10_000) ==
                 {:ok, %{change: :changed, before: before, after: version}}

        assert Brain.known(ctx, row.id, row.epoch).version == version
      end
    end

    test "an update's refusal is answered in the driver's words and changes nothing known",
         %{fake: fake, ctx: ctx, row: row} do
      task = Task.async(fn -> Brain.update(ctx, row.id, row.epoch) end)
      %{"id" => id} = once_driver!(fake, row)
      words = "Claude Code's updater failed: Error: EACCES"
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => words})
      assert Task.await(task, 10_000) == {:error, {:refused, words}}
      assert Brain.known(ctx, row.id, row.epoch).version == nil
    end

    test "an update's refusal longer than the wire's detail bound is cut to it, between two " <>
           "characters, the cut's mark inside the bound",
         %{fake: fake, ctx: ctx, row: row} do
      task = Task.async(fn -> Brain.update(ctx, row.id, row.epoch) end)
      %{"id" => id} = once_driver!(fake, row)
      words = "Claude Code's updater failed: " <> String.duplicate("é", Wire.max_detail_bytes())
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => words})
      assert {:error, {:refused, cut}} = Task.await(task, 10_000)
      assert byte_size(cut) in (Wire.max_detail_bytes() - 1)..Wire.max_detail_bytes()
      assert String.valid?(cut) and String.ends_with?(cut, "é…")
      assert String.starts_with?(words, String.trim_trailing(cut, "…"))
    end

    test "a status's and a listing's refusal in the program's words are masked and cut to the " <>
           "wire's detail bound",
         %{fake: fake, ctx: ctx, row: row} do
      key = Prima.CredentialShape.mint(:api_key)
      words = "Claude Code could not be asked: Invalid key #{key}"
      said = "Claude Code could not be asked: Invalid key [REDACTED]"
      task = Task.async(fn -> Brain.status(ctx, row.id, row.epoch) end)
      %{"t" => "status", "id" => id} = once_driver!(fake, row)
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => words})
      assert Task.await(task, 10_000) == {:error, {:refused, said}}

      long = words <> " " <> String.duplicate("x", Wire.max_detail_bytes())
      task = Task.async(fn -> Brain.models(ctx, row.id) end)
      %{"id" => id} = once_driver!(fake, row)
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => long})
      assert {:error, {:refused, cut}} = Task.await(task, 10_000)

      assert byte_size(cut) == Wire.max_detail_bytes() and
               String.starts_with?(cut, said <> " xxx")
    end

    test "a removal's refusal in the program's words is masked and cut to the wire's detail " <>
           "bound, between two characters",
         %{fake: fake, ctx: ctx, row: row, thread: thread} do
      record = owed!(ctx, thread.id, row)
      task = Task.async(fn -> Brain.forget(ctx.instance, record) end)
      %{"t" => "forget", "id" => id} = once_driver!(fake, row)
      words = Prima.CredentialShape.mint(:api_key) <> ". " <> String.duplicate("界", 1200)
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => words})
      assert {:error, {:refused, cut}} = Task.await(task, 10_000)
      assert String.valid?(cut) and String.starts_with?(cut, "[REDACTED]. 界界")
      assert byte_size(cut) <= Wire.max_detail_bytes()
    end

    test "a listing's signed-out refusal in the program's words is masked and cut to the " <>
           "wire's detail bound, between two characters",
         %{fake: fake, ctx: ctx, row: row} do
      task = Task.async(fn -> Brain.models(ctx, row.id) end)
      %{"t" => "models", "id" => id} = once_driver!(fake, row)
      words = Prima.CredentialShape.mint(:api_key) <> ". " <> String.duplicate("界", 1200)

      say(fake, row, %{
        "t" => "refused",
        "id" => id,
        "reason" => words,
        "account" => "signed_out"
      })

      assert {:error, {:signed_out, cut}} = Task.await(task, 10_000)
      assert String.valid?(cut) and String.starts_with?(cut, "[REDACTED]. 界界")
      assert byte_size(cut) <= Wire.max_detail_bytes()
    end

    # Each carrier of a credential in a program's words, after the driver's
    # kind, and what is left of it (`Opus.Brain.detail/1`).
    for {carrier, words, said} <- [
          {"an Authorization header's value",
           "Error: 401. Authorization: Bearer abc.DEF-123_xyz\nretry later",
           "Error: 401. Authorization: [REDACTED]\nretry later"},
          {"a Proxy-Authorization header's value",
           "proxy said no; proxy-authorization: Basic dXNlcjpwYXNz",
           "proxy said no; proxy-authorization: [REDACTED]"},
          {"a bearer token in its prose",
           "sent bearer abc.DEF-123_xyz and was refused; Bearer authentication failed",
           "sent bearer [REDACTED] and was refused; Bearer [REDACTED] failed"},
          {"a basic token in its prose", "tried Basic dXNlcjpwYXNzd29yZA== at the proxy",
           "tried Basic [REDACTED] at the proxy"},
          {"a Cookie header's value", "Cookie: session=abc; theme=dark\nthen 403",
           "Cookie: [REDACTED]\nthen 403"},
          {"a Set-Cookie header's value", "got Set-Cookie: sid=abc123; Path=/; HttpOnly",
           "got Set-Cookie: [REDACTED]"},
          {"a URL's userinfo", "could not fetch https://ann:hunter2@example.invalid/v1/models",
           "could not fetch https://[REDACTED]@example.invalid/v1/models"},
          {"a URL's query values",
           "GET https://example.invalid/v1?key=abc123&region=eu#top failed",
           "GET https://example.invalid/v1?key=[REDACTED]&region=[REDACTED]#top failed"}
        ] do
      test "a refusal in the program's words masks #{carrier}", %{fake: fake, ctx: ctx, row: row} do
        lead = "Claude Code could not be asked: "
        task = Task.async(fn -> Brain.status(ctx, row.id, row.epoch) end)
        %{"t" => "status", "id" => id} = once_driver!(fake, row)
        say(fake, row, %{"t" => "refused", "id" => id, "reason" => lead <> unquote(words)})
        assert Task.await(task, 10_000) == {:error, {:refused, lead <> unquote(said)}}
      end
    end

    test "an update sets its deadline, a version read, the updater and a version read, and an answer after it " <>
           "is lost, the version known staying the one before",
         %{fake: fake, ctx: ctx, row: row} do
      task = Task.async(fn -> Brain.update(ctx, row.id, row.epoch) end)
      %{"id" => id} = once_driver!(fake, row)
      same = %{"t" => "updated", "change" => "unchanged", "before" => "2.1.323"}
      say(fake, row, Map.merge(same, %{"id" => id, "after" => "2.1.323"}))
      assert {:ok, _same} = Task.await(task, 10_000)

      # A trace session of the test's own: it reads the timer the holder
      # sets and delivers that timer's message, so no twelve minutes are
      # waited out.
      session = :trace.session_create(:brain_update_deadline, self(), [])
      on_exit(fn -> :trace.session_destroy(session) end)
      :trace.process(session, :new_processes, true, [:call])
      :trace.function(session, {:erlang, :send_after, :_}, true, [])

      test = self()
      spawn(fn -> send(test, {:asked, Brain.update(ctx, row.id, row.epoch)}) end)
      %{"id" => id} = once_driver!(fake, row)
      written_and_reading!()
      %{update: {holder, _monitor}} = Brain.watch(ctx, row.id, row.epoch)
      deadline = Wire.version_wait_ms() + Wire.update_wait_ms() + Wire.version_wait_ms()

      assert_receive {:trace, ^holder, :call, {:erlang, :send_after, [ms, ^holder, due | _]}}
                     when ms >= deadline - 5_000 and ms <= deadline,
                     1_000

      send(holder, due)
      ends_giving_back!(holder, :normal, fake, ctx, row)
      say(fake, row, Map.merge(same, %{"id" => id, "change" => "changed", "after" => "2.1.337"}))
      assert_receive {:asked, {:error, :lost}}, 1_000
      assert Brain.known(ctx, row.id, row.epoch).version == "2.1.323"
    end

    test "an update runs for no turn, no other athanor, no row at another epoch and no row " <>
           "but a brain's",
         %{ctx: ctx, row: row} do
      guest = Sanctum.Context.enter_guest(ctx)
      assert Brain.update(guest, row.id, row.epoch) == {:error, :not_interactive}

      {other, _user} = person!("brain-update-other")
      theirs = brain_row!(other, "claude-code-theirs")
      assert Brain.update(ctx, theirs.id, theirs.epoch) == {:error, :row_not_found}

      assert Brain.update(ctx, row.id, row.epoch + 1) == {:error, :row_changed}

      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^row.id),
          set: [talk: "mcp"]
        )

      assert Brain.update(ctx, row.id, row.epoch) == {:error, :not_a_brain_row}
      refute_received {:session, "open", _open, _fields}
    end

    # A row's talk decides it a brain's, not its command: a terminal that
    # runs a driver's command is a person's terminal alone.
    test "a kept row is a brain's by its talk, whatever driver its command names",
         %{ctx: ctx, row: row} do
      {:ok, terminal} =
        Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "claude-code-terminal",
          talk: "terminal",
          home: "kept",
          command: "cyfr-claude-code claude",
          env: %{}
        })

      assert {row.talk, row.command} == {"brain", terminal.command}
      assert Brain.brain_row?(row)
      refute Brain.brain_row?(terminal)
      assert Brain.models(ctx, terminal.id) == {:error, :not_a_brain_row}
      refute_received {:session, "open", _open, _fields}
    end

    # A status out when a sign-in ends may have read the account before it:
    # its answer is dropped, and it and whoever asked since are given one
    # asked after. Nothing says the old one meanwhile.
    test "a status out when the sign-in on the terminal ends answers from after it",
         %{fake: fake, ctx: ctx, row: row} do
      Scripted.stands!(ctx, row, account: :signed_out)
      early = Task.async(fn -> Brain.status(ctx, row.id, row.epoch) end)
      %{"t" => "status", "id" => id} = once_driver!(fake, row)
      signs_in!(ctx, row)
      assert %{status: {holder, _monitor}} = Brain.watch(ctx, row.id, row.epoch)
      late = Task.async(fn -> Brain.status(ctx, row.id, row.epoch) end)

      wait_until(
        fn -> match?(%{once: %{joined: [_one]}}, :sys.get_state(holder)) end,
        5_000,
        "the ask made after the end"
      )

      say(fake, row, account_of(id, "signed_out"))
      assert %{"t" => "status", "id" => again} = once_driver!(fake, row)
      assert again != id
      assert [_one] = running_sessions(fake, row)
      assert %{account: nil, unanswered: %{}} = Brain.known(ctx, row.id, row.epoch)
      say(fake, row, account_of(again, "signed_in"))
      assert {:ok, %{account: :signed_in}} = Task.await(early, 10_000)
      assert {:ok, %{account: :signed_in}} = Task.await(late, 10_000)
      assert %{account: :signed_in, unanswered: nil} = Brain.known(ctx, row.id, row.epoch)
      given_back!(fake, ctx, row)
    end

    # A list is of the account it was asked under, as a status is: one out as
    # a sign-in ends is dropped and asked once more, and one kept from before
    # says so until a list asked since answers.
    test "a list out when the sign-in on the terminal ends answers from after it",
         %{fake: fake, ctx: ctx, row: row} do
      models = fn id, names ->
        listed = for name <- names, do: %{"id" => name, "name" => name, "efforts" => []}
        %{"t" => "models", "id" => id, "models" => listed, "access" => []}
      end

      ids = fn %{models: listed} -> Enum.map(listed, & &1.id) end
      Scripted.stands!(ctx, row, account: :unknown)
      asked = Task.async(fn -> Brain.models(ctx, row.id) end)
      %{"t" => "models", "id" => id} = once_driver!(fake, row)
      signs_in!(ctx, row)
      say(fake, row, models.(id, ["free"]))
      assert %{"t" => "models", "id" => again} = once_driver!(fake, row)
      assert again != id
      assert Brain.known(ctx, row.id, row.epoch).listing == nil
      say(fake, row, models.(again, ["free", "of-the-login"]))
      assert {:ok, listing} = Task.await(asked, 10_000)
      assert ids.(listing) == ["free", "of-the-login"]
      known = Brain.known(ctx, row.id, row.epoch)
      assert ids.(known.listing) == ["free", "of-the-login"]
      refute :listing in known.old
      given_back!(fake, ctx, row)

      signs_in!(ctx, row)
      assert :listing in Brain.known(ctx, row.id, row.epoch).old

      # One asked since that gives none is the ask that end calls for, and the
      # list of before goes with it.
      asked = Task.async(fn -> Brain.models(ctx, row.id) end)
      %{"t" => "models", "id" => id} = once_driver!(fake, row)
      say(fake, row, %{"t" => "refused", "id" => id, "reason" => "It could not say."})
      assert {:error, {:refused, _reason}} = Task.await(asked, 10_000)
      assert %{listing: nil, old: old} = Brain.known(ctx, row.id, row.epoch)
      refute :listing in old
    end

    # One asked as the row's status goes, its answer given already, is asked
    # by a status of its own.
    test "a status asked while the last one is on its way out is asked afresh",
         %{fake: fake, ctx: ctx, row: row} do
      first = Task.async(fn -> Brain.status(ctx, row.id, row.epoch) end)
      %{"t" => "status", "id" => id} = once_driver!(fake, row)
      Scripted.hold(fake, "close")
      assert %{status: {holder, _monitor}} = Brain.watch(ctx, row.id, row.epoch)
      say(fake, row, account_of(id, "signed_out"))
      assert_receive {:held, "close", service}, 5_000
      signs_in!(ctx, row)
      late = Task.async(fn -> Brain.status(ctx, row.id, row.epoch) end)

      wait_until(
        fn -> Process.info(holder, :message_queue_len) != {:message_queue_len, 0} end,
        5_000,
        "the ask of the holder that goes"
      )

      send(service, :go)
      assert {:ok, %{account: :signed_out}} = Task.await(first, 10_000)
      assert %{"t" => "status", "id" => again} = once_driver!(fake, row)
      say(fake, row, account_of(again, "signed_in"))
      assert {:ok, %{account: :signed_in}} = Task.await(late, 10_000)
      assert %{account: :signed_in, unanswered: nil} = Brain.known(ctx, row.id, row.epoch)
    end

    # When a sign-in ended well is known until the program says it needs one,
    # to whatever it is asked.
    test "a sign-in that ended well is known until the program says it is signed out",
         %{fake: fake, ctx: ctx, row: row} do
      finished = fn -> Brain.known(ctx, row.id, row.epoch).sign_in_finished end
      status = fn -> Task.async(fn -> Brain.status(ctx, row.id, row.epoch) end) end
      at = DateTime.utc_now()

      owner = %{
        instance: ctx.instance,
        athanor_id: ctx.athanor_id,
        server_id: row.id,
        epoch: row.epoch
      }

      for {asks, says} <- [
            {status, &account_of(&1, "signed_out")},
            {fn -> Task.async(fn -> Brain.models(ctx, row.id) end) end,
             &%{"t" => "refused", "id" => &1, "reason" => "Sign in", "account" => "signed_out"}}
          ] do
        Brain.forget_account(owner, at)
        task = status.()
        %{"id" => id} = once_driver!(fake, row)
        say(fake, row, account_of(id, "unknown"))
        assert {:ok, %{account: :unknown}} = Task.await(task, 10_000)
        # Leaving its own terminal since says nothing of that sign-in.
        Brain.forget_account(owner)
        assert finished.() == at
        task = asks.()
        %{"id" => id} = once_driver!(fake, row)
        say(fake, row, says.(id))
        _ = Task.await(task, 10_000)
        assert finished.() == nil
      end
    end

    # The end of a sign-in on the row's terminal, as its owner says it.
    defp signs_in!(ctx, row) do
      :ok =
        Brain.forget_account(%{
          instance: ctx.instance,
          athanor_id: ctx.athanor_id,
          server_id: row.id,
          epoch: row.epoch
        })
    end

    defp account_of(id, account),
      do: %{
        "t" => "status",
        "id" => id,
        "program" => "available",
        "offers" => [],
        "version" => "2.1.353",
        "account" => account
      }

    # An update owns the row's folder: what holds the row refuses it, and it
    # refuses what comes, each in one sentence, with one session at a time.
    test "an update runs beside no turn, terminal or sign-in of its row, and none beside it",
         %{fake: fake, ctx: ctx, row: row, binding: binding} do
      update = fn -> Brain.update(ctx, row.id, row.epoch) end
      brain = opened!(fake, row, binding)
      assert update.() == {:error, :program_in_use}
      assert [_the_turn] = running_sessions(fake, row)
      :ok = Brain.close(brain)
      flush_sessions()

      # A sign-in holds it until the person closes it, and no longer.
      sign_in = %{rows: 24, cols: 80, args: [Opus.Programs.Definition.sign_in_word()]}
      {:ok, _sign_in} = Opus.Programs.start(ctx, row.id, sign_in)
      assert update.() == {:error, :program_in_use}
      :ok = Opus.Programs.end_sign_in(ctx, row.name)
      wait_until(fn -> Opus.Programs.running(ctx) == {:ok, []} end, 5_000, "the sign-in over")

      {:ok, _terminal} = Opus.Programs.start(ctx, row.id, %{rows: 24, cols: 80, args: []})
      assert update.() == {:error, :program_in_use}
      :ok = Scripted.end_sessions(fake, row.id)
      wait_until(fn -> Opus.Programs.running(ctx) == {:ok, []} end, 5_000, "the terminal over")
      flush_sessions()

      updating = Task.async(update)
      assert %{"t" => "update", "id" => id} = once_driver!(fake, row)
      assert Brain.open(binding) == {:error, :program_updating}
      assert Opus.Programs.start(ctx, row.id, sign_in) == {:error, :program_updating}

      assert Opus.Programs.start(ctx, row.id, %{rows: 24, cols: 80, args: []}) ==
               {:error, :program_updating}

      assert [_the_update] = running_sessions(fake, row)
      say(fake, row, installed(id))
      assert {:ok, _did} = Task.await(updating, 10_000)
      # It is over, and the next turn opens.
      assert {:ok, _brain} = Brain.open(binding)
    end

    defp flush_sessions do
      receive do
        {:session, _op, _message, _fields} -> flush_sessions()
      after
        0 -> :ok
      end
    end
  end

  describe "a thread's deletion" do
    # A held session of `agent` in `thread`, on a row of its own so that
    # one driver's hello reaches only its own session: a running turn
    # whose start admitted that row, its holder opened, and the session
    # kept on the thread; the turn then ends, as a session outlives it.
    defp held!(fake, ctx, binding, thread, agent, name) do
      actor = Sanctum.Context.actor(ctx)
      row = brain_row!(ctx, name)

      {:ok, %{turn: turn}} =
        TurnStorage.accept_message(actor, thread.id, %{
          message: %{author: ctx.user_id, sent_by: "person", content: "work on it"},
          turn: %{agent: agent, requested_by: ctx.user_id, origin: :interactive}
        })

      running!(ctx, turn)
      {:ok, turn} = TurnStorage.get(actor, turn.id)
      step = start_step!(ctx, turn, row)

      bound = %{
        binding
        | thread_id: thread.id,
          agent: agent,
          turn_id: turn.id,
          origin: turn.origin,
          fence: turn.fence,
          step: step.id,
          row_id: row.id,
          epoch: row.epoch,
          generation: 0
      }

      brain = opened!(fake, row, bound)
      keep_session!(actor, thread, row, agent, "#{name}-0000-4968-8776-000000000001")
      {brain, turn}
    end

    # The session kept as the attendant keeps a driver's `started`, with
    # the row it is stored with (`TurnStorage.commit_events/3`).
    defp keep_session!(actor, thread, row, agent, session) do
      {:ok, %{seen: false}} =
        TurnStorage.commit_events(actor, %{thread: thread.id, agent: agent, turn: nil}, %{
          events: [],
          position:
            {:session,
             %{
               generation: 0,
               boot: "boot-one",
               hello: true,
               seq: 1,
               row_id: row.id,
               epoch: row.epoch,
               silence_ms: Opus.Brain.silence_ms(actor.instance),
               session: session
             }}
        })
    end

    # The room, a crew member's thread under it and a thread that read it,
    # each with its session held.
    defp three_held!(fake, ctx, binding, thread) do
      actor = Sanctum.Context.actor(ctx)
      {:ok, child} = Arca.ThreadStorage.crew_thread(actor, thread.id, "planner")
      {:ok, reader} = Arca.Test.Days.thread(actor)
      room = held!(fake, ctx, binding, thread, "aqua", "6f1e2d3c")
      crew = held!(fake, ctx, binding, child, "planner", "7f1e2d3c")
      {_brain, reading} = read = held!(fake, ctx, binding, reader, "aqua", "8f1e2d3c")

      set_turn(reading, read_threads: Arca.ThreadStorage.threads_text([thread.id]))

      {room, crew, read}
    end

    test "ends at once the holders of its thread's session, its child's and its reader's",
         %{fake: fake, ctx: ctx, binding: binding, thread: thread, turn: setup_turn} do
      set_turn(setup_turn, status: "completed")
      held = three_held!(fake, ctx, binding, thread)
      {{room, room_turn}, {crew, crew_turn}, {read, read_turn}} = held
      for turn <- [room_turn, crew_turn, read_turn], do: set_turn(turn, status: "completed")

      assert {:ok, %{cancelled: []}} = Cyfr.Test.Deletion.delete_thread(ctx, thread.id)

      # Told before the deletion answers: no consumer runs under the suite
      # (`:brain_cleanup_enabled`), so no tick ended them.
      for {pid, ref} <- [room, crew, read] do
        assert_received {Brain, ^ref, {:ended, :forgotten}}
        refute Process.alive?(pid)
      end
    end

    test "a refused deletion ends none", %{
      fake: fake,
      ctx: ctx,
      binding: binding,
      thread: thread,
      turn: setup_turn
    } do
      set_turn(setup_turn, status: "completed")

      {{room, room_turn}, {crew, crew_turn}, {read, read_turn}} =
        three_held!(fake, ctx, binding, thread)

      for turn <- [room_turn, read_turn], do: set_turn(turn, status: "completed")
      # A running child turn carries its standing's stamp, as every start
      # leaves it, and ends only under it, which a deletion that carries
      # none is refused for.
      running!(ctx, crew_turn)

      assert {:error, :missing_grant} =
               Arca.Test.Deletion.delete(Sanctum.Context.actor(ctx), thread.id)

      for {pid, ref} <- [room, crew, read] do
        refute_received {Brain, ^ref, {:ended, _reason}}
        assert Process.alive?(pid)
      end
    end
  end

  test "nothing the person posts, the program says or the grant holds shows in its status",
       %{fake: fake, row: row, binding: binding} do
    {pid, _ref} = brain = started!(fake, row, binding)
    secret = "SECRET-POST-WORDS"

    assert :ok =
             Brain.write(brain, binding, %{
               post(binding)
               | "content" => [%{"type" => "text", "text" => secret}]
             })

    _ = sent()
    status = inspect(:sys.get_status(pid), limit: :infinity, printable_limit: :infinity)
    refute status =~ secret

    {:ok, grant} =
      Opus.Programs.hold(%{
        instance: binding.ctx.instance,
        athanor_id: binding.ctx.athanor_id,
        server_id: row.id,
        epoch: row.epoch
      })

    refute status =~ Base.encode16(grant.owner_key)
    refute status =~ inspect(grant.owner_key)
  end

  defp elsewhere_turn(ctx) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)

    result =
      TurnStorage.accept_message(actor, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "elsewhere"},
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    with {:ok, %{turn: turn}} <- result do
      {1, _} =
        Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
          set: [status: "running"]
        )

      {:ok, %{turn: %{turn | status: "running"}}}
    end
  end
end
