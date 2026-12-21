# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Brain.CleanupTest do
  @moduledoc """
  The `brain_cleanup` consumer (`Opus.Brain.Cleanup`) against the scripted
  backends service, the test playing the row's driver: a removal the
  driver confirms is receipted `applied`; one the driver refuses, one
  whose answer is lost, one whose caller died after its forget was written
  and one while the box is away stay owed and are
  tried again at the next drain; a successor's session and a row gone are
  `superseded`, a row that runs no driver stays owed until it names one,
  and none of the three opens anything. Every receipt is read whole from
  the store.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import Prima.Test.Wait

  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Opus.Brain.Cleanup

  @root :crypto.strong_rand_bytes(32)
  @session "1b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30"

  setup do
    Cyfr.Test.Sandbox.setup!()
    Arca.Cache.init()
    fake = Scripted.start(self(), @root)
    _controller = Scripted.supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000)
    assert_receive {:control, "reconcile", _message, _fields}, 2_000

    {:ok, user} =
      Sanctum.Test.People.linked(%{id: "cleanup-person", provider: "local", verified: true})

    athanor = Sanctum.Test.People.athanor!(user)

    ctx = %{
      Sanctum.TestContext.local(:prism)
      | user_id: user.id,
        athanor_id: athanor.id,
        permissions: MapSet.new([:*])
    }

    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)
    row = brain_row!(actor, "claude-code")
    {:ok, fake: fake, actor: actor, thread: thread, row: row}
  end

  defp brain_row!(
         actor,
         name,
         command \\ "cyfr-claude-code claude"
       ) do
    {:ok, row} =
      Arca.ProgramStorage.insert(actor, %{
        cap: 0,
        name: name,
        talk: "brain",
        home: "kept",
        command: command,
        env: %{}
      })

    row
  end

  defp owed!(actor, thread_id, row) do
    record =
      Prima.OutboxRecord.brain_forget(%{
        athanor_id: actor.athanor_id,
        thread_id: thread_id,
        row_id: row.id,
        session: @session,
        generation: 0
      })

    {:ok, :ok} = Arca.Repo.transaction(fn -> Arca.Outbox.put!(actor, record) end)
    record
  end

  defp pending(actor) do
    {:ok, records} = Arca.Outbox.pending(actor, Cleanup.consumer(), "brain_forget")
    records
  end

  defp outcome(actor, record),
    do:
      Arca.ConsumerReceipts.outcome(actor, Cleanup.consumer(), Prima.OutboxRecord.source(record))

  # A drain, run beside the test, which plays the row's driver.
  defp draining(actor), do: Task.async(fn -> Cleanup.drain(actor.instance, actor.athanor_id) end)

  # The driver's process opened, its hello written, its one command read.
  defp driver!(fake, row) do
    assert_receive {:session, "open", %{"mode" => "run", "home_id" => home}, _fields}, 5_000
    assert home == Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), row.id)
    assert_receive {:session, "recv", %{"after" => 0}, _fields}, 5_000

    Scripted.write(
      fake,
      row.id,
      Jason.encode!(%{
        "t" => "hello",
        "v" => Opus.Brain.Wire.version(),
        "driver" => "cyfr-claude-code",
        "boot" => "b1"
      })
    )

    assert_receive {:session, "send", %{"lines" => [line]}, _fields}, 5_000
    Jason.decode!(line)
  end

  defp say(fake, row, event), do: Scripted.write(fake, row.id, Jason.encode!(event))

  test "a row whose command names no driver leaves its removal owed until it names one again",
       %{fake: fake, actor: actor, thread: thread, row: row} do
    command = row.command
    set_command!(row, "claude")
    record = owed!(actor, thread.id, row)

    assert Cleanup.drain(actor.instance, actor.athanor_id) == {:ok, %{"owed" => 1}}
    refute_received {:session, "open", _open, _fields}
    assert pending(actor) == [record]
    assert outcome(actor, record) == :none

    set_command!(row, command)
    drain = draining(actor)
    assert %{"t" => "forget", "id" => id, "session" => @session} = driver!(fake, row)
    say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
    assert Task.await(drain, 10_000) == {:ok, %{"applied" => 1}}
    assert outcome(actor, record) == {:ok, "applied"}
  end

  # A drain is work of the CYFR's opening that no request carries: it
  # takes a ticket of its own before it reads anything, which a close
  # counts beside its holder's, and a closing opening refuses it.
  test "a drain of a closing CYFR is refused :closing: it opens, claims and receipts nothing",
       %{actor: actor, thread: thread, row: row} do
    instance = actor.instance
    record = owed!(actor, thread.id, row)
    on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
    assert {:ok, out} = Cyfr.Instances.Gate.begin_close(instance)

    assert Cleanup.drain(instance, actor.athanor_id) == {:error, :closing}
    assert Cleanup.drain_all(instance) == %{}

    # A drain does its work inside its own call: a hold's sync would be here.
    refute_received {:control, "sync", _message, _fields}
    refute_received {:session, "open", _open, _fields}
    assert Cyfr.Instances.Gate.tickets(instance) == out
    assert pending(actor) == [record]
    assert outcome(actor, record) == :none
  end

  test "a drain holds a ticket of its CYFR's opening beside its holder's, which a close counts",
       %{fake: fake, actor: actor, thread: thread, row: row} do
    instance = actor.instance
    record = owed!(actor, thread.id, row)
    base = Cyfr.Instances.Gate.tickets(instance)
    Scripted.hold(fake, "sync")

    drain = draining(actor)
    assert_receive {:held, "sync", service}, 5_000
    assert Cyfr.Instances.Gate.tickets(instance) == base + 2

    on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
    assert Cyfr.Instances.Gate.begin_close(instance) == {:ok, base + 2}
    :ok = Cyfr.Instances.Gate.reopen(instance)

    send(service, :go)
    %{"t" => "forget", "id" => id, "session" => @session} = driver!(fake, row)
    say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
    assert Task.await(drain, 10_000) == {:ok, %{"applied" => 1}}
    assert outcome(actor, record) == {:ok, "applied"}

    wait_until(
      fn -> Cyfr.Instances.Gate.tickets(instance) == base end,
      5_000,
      "the drain's and its holder's tickets returned"
    )
  end

  defp set_command!(row, command),
    do:
      {1, _} =
        Arca.Repo.update_all(from(r in Arca.Schemas.Program, where: r.id == ^row.id),
          set: [command: command]
        )

  test "a confirmed removal is receipted applied; a refused one stays owed and is tried again",
       %{fake: fake, actor: actor, thread: thread, row: row} do
    record = owed!(actor, thread.id, row)

    task = draining(actor)
    %{"t" => "forget", "id" => id, "session" => @session} = driver!(fake, row)
    say(fake, row, %{"t" => "refused", "id" => id, "reason" => "The folder could not be read."})
    assert Task.await(task, 10_000) == {:ok, %{"owed" => 1}}
    assert pending(actor) == [record]
    assert outcome(actor, record) == :none

    task = draining(actor)
    %{"t" => "forget", "id" => ^id} = driver!(fake, row)
    say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
    assert Task.await(task, 10_000) == {:ok, %{"applied" => 1}}
    assert pending(actor) == []
    assert outcome(actor, record) == {:ok, "applied"}

    # Nothing is owed any more: a drain opens nothing.
    assert Cleanup.drain(actor.instance, actor.athanor_id) == {:ok, %{}}
    refute_received {:session, "open", _open, _fields}
  end

  # Over without being done, and never asked again: nothing says a second try
  # is safe.
  for why <- Opus.Brain.Wire.refusals() do
    test "a removal the driver says is #{why} is receipted refused, logged and asked no more",
         %{fake: fake, actor: actor, thread: thread, row: row} do
      record = owed!(actor, thread.id, row)
      reason = "Claude Code keeps this session."

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          task = draining(actor)
          %{"t" => "forget", "id" => id} = driver!(fake, row)
          refused = %{"t" => "refused", "id" => id, "reason" => reason, "why" => unquote(why)}
          say(fake, row, refused)
          assert Task.await(task, 10_000) == {:ok, %{unquote(why) => 1}}
        end)

      assert log =~ "(#{unquote(why)}): #{reason}"
      assert outcome(actor, record) == {:ok, "refused"}
      assert Cleanup.drain(actor.instance, actor.athanor_id) == {:ok, %{}}
      refute_received {:session, "open", _open, _fields}
    end
  end

  # A holder of the row's owner for the test: it holds the owner and, given
  # `params`, opens the session they name as a brain holder of a thread
  # opens its own. Supervised by the test, it stops before the controller
  # started in the setup, as a brain holder would.
  defp holder!(owner, params \\ nil) do
    test = self()

    holding = fn ->
      {:ok, grant} = Opus.Programs.hold(owner)
      deadline = System.system_time(:millisecond) + 10_000

      opened =
        if params,
          do:
            Opus.Programs.box_open(
              Opus.Programs.lifetime(grant, params),
              self(),
              Map.take(params, [:argv]),
              deadline
            )

      send(test, {:holding, self(), opened})
      Process.sleep(:infinity)
    end

    pid = start_supervised!(Supervisor.child_spec({Task, holding}, id: make_ref()))
    assert_receive {:holding, ^pid, opened}, 10_000
    {pid, opened}
  end

  test "a forget whose open meets a dead holder's session still being closed waits, owed, writing nothing to it, and forgets in a process of its own",
       %{fake: fake, actor: actor, thread: thread, row: row} do
    record = owed!(actor, thread.id, row)

    owner = %{
      instance: actor.instance,
      athanor_id: actor.athanor_id,
      server_id: row.id,
      epoch: row.epoch
    }

    # The key a brain holder of the thread opens its session under.
    key = "brain-" <> binary_part(Prima.Digest.sha256_hex(thread.id), 0, 40)

    params = %{
      program: Opus.Programs.Definition.program_name(),
      home_id: row.id,
      key: key,
      mode: :run,
      argv: Opus.Programs.Words.new([])
    }

    # Another thread's holder keeps the row's owner, so the dead holder's
    # exit releases nothing.
    {_keeper, nil} = holder!(owner)
    {dying, {:ok, %{session: session, resumed: false}}} = holder!(owner, params)
    assert_receive {:session, "open", %{"key" => ^key}, _fields}, 5_000

    # Killed, it never closes: the box's own close of its session is held
    # on its way, so the session still runs at the service.
    Scripted.hold(fake, "close", 30_000)
    Process.exit(dying, :kill)
    assert_receive {:held, "close", closer}, 5_000

    task = draining(actor)
    assert_receive {:session, "open", %{"key" => ^key}, _fields} = forgetting, 5_000
    assert Task.yield(task, 500) == nil, "the forget did not wait for the dead holder's release"
    refute_received {:session, "recv", _message, _fields}
    refute_received {:session, "send", _message, _fields}
    assert pending(actor) == [record]
    assert outcome(actor, record) == :none
    assert %{running: true} = Scripted.sessions(fake, row.id)[session]

    # The close lands; the forget's open then starts a driver of its own.
    send(closer, :go)
    wait_until(fn -> not Scripted.sessions(fake, row.id)[session].running end, 5_000)
    # The open that waited is the one the driver answers.
    send(self(), forgetting)
    %{"t" => "forget", "id" => id, "session" => @session} = driver!(fake, row)
    say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
    assert Task.await(task, 10_000) == {:ok, %{"applied" => 1}}
    assert outcome(actor, record) == {:ok, "applied"}
  end

  test "a lost answer and a box away leave the removal owed until the box answers",
       %{fake: fake, actor: actor, thread: thread, row: row} do
    record = owed!(actor, thread.id, row)

    task = draining(actor)
    _forget = driver!(fake, row)
    Scripted.end_sessions(fake, row.id)
    assert Task.await(task, 10_000) == {:ok, %{"owed" => 1}}

    Scripted.down(fake)
    assert Cleanup.drain(actor.instance, actor.athanor_id) == {:ok, %{"owed" => 1}}
    assert pending(actor) == [record]
    Scripted.up(fake)

    task = draining(actor)
    %{"id" => id} = driver!(fake, row)
    say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
    assert Task.await(task, 30_000) == {:ok, %{"applied" => 1}}
    assert outcome(actor, record) == {:ok, "applied"}
  end

  test "a caller that dies after its forget was written leaves the removal owed, and the retry ends clean",
       %{fake: fake, actor: actor, thread: thread, row: row} do
    record = owed!(actor, thread.id, row)
    consumer = spawn(fn -> Cleanup.drain(actor.instance, actor.athanor_id) end)
    assert %{"t" => "forget", "id" => id, "session" => @session} = driver!(fake, row)
    # The write answered: the holder reads past the hello.
    assert_receive {:session, "recv", %{"after" => 1}, _fields}, 5_000
    holder = Opus.Brain.whereis(actor.instance, actor.athanor_id, thread.id)
    ended = Process.monitor(holder)

    Process.exit(consumer, :kill)
    assert_receive {:DOWN, ^ended, :process, ^holder, :normal}, 1_000
    assert Enum.all?(Scripted.sessions(fake, row.id), fn {_id, s} -> not s.running end)

    key = {Prima.Instance.Wire.encode(actor.instance, actor.athanor_id), row.id}
    controller = Opus.Programs.via("local")

    wait_until(
      fn ->
        state = :sys.get_state(controller)
        not is_map_key(state.owners, key) and not is_map_key(state.claims, key)
      end,
      2_000
    )

    assert {:ok, claim} =
             Arca.JobClaims.read(actor.instance, "program", actor.athanor_id <> ":" <> row.id)

    refute Arca.JobClaims.live?(actor.instance, claim)
    assert pending(actor) == [record]
    assert outcome(actor, record) == :none

    # The same member's next drain: the same forget, on a driver of its own.
    task = draining(actor)
    assert %{"t" => "forget", "id" => ^id, "session" => @session} = driver!(fake, row)
    say(fake, row, %{"t" => "forgot", "id" => id, "session" => @session})
    assert Task.await(task, 10_000) == {:ok, %{"applied" => 1}}
    assert pending(actor) == []
    assert outcome(actor, record) == {:ok, "applied"}
    assert Enum.all?(Scripted.sessions(fake, row.id), fn {_id, s} -> not s.running end)
  end

  test "a successor's session and a row gone are superseded, a row with no driver owed, none opened",
       %{actor: actor, thread: thread, row: row} do
    successor = owed!(actor, thread.id, row)

    {1, _} =
      Arca.Repo.update_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
        set: [brain_session: @session, brain_generation: 1]
      )

    gone = brain_row!(actor, "claude-code-gone")
    vanished = owed!(actor, "thr_gone", gone)
    {1, _} = Arca.Repo.delete_all(from(r in Arca.Schemas.Program, where: r.id == ^gone.id))

    bare = brain_row!(actor, "claude-code-bare", "npx -y @anthropic-ai/claude-code@2.1.323")
    driverless = owed!(actor, "thr_bare", bare)

    assert Cleanup.drain(actor.instance, actor.athanor_id) ==
             {:ok, %{"superseded" => 2, "owed" => 1}}

    assert outcome(actor, successor) == {:ok, "superseded"}
    assert outcome(actor, vanished) == {:ok, "superseded"}
    assert pending(actor) == [driverless]
    refute_received {:session, "open", _open, _fields}

    # The successor's session is untouched.
    assert {:ok, %{brain_session: @session, brain_generation: 1}} =
             Arca.ThreadStorage.get(actor, thread.id)
  end

  test "another member's claim on the athanor holds the drain off", %{
    actor: actor,
    thread: thread,
    row: row
  } do
    record = owed!(actor, thread.id, row)

    {:ok, _claim} =
      Arca.JobClaims.claim(
        actor.instance,
        Cleanup.consumer(),
        actor.athanor_id,
        "boot_other",
        60_000
      )

    assert Cleanup.drain(actor.instance, actor.athanor_id) == :busy
    assert pending(actor) == [record]
    refute_received {:session, "open", _open, _fields}
  end
end
