# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.DiskRemovalTest do
  @moduledoc """
  `programs.remove_disk`, a platform administrator's removal of an
  archived person's disk (`Opus.Programs.remove_disk/2`), against a
  scripted backends service (`Cyfr.Test.ScriptedBackends`): refused,
  sending nothing, to anyone else, for an open athanor before any
  confirmation, and without the administrator's fresh confirmation bound
  to that person; confirmed, one `remove_disk` naming that person's
  athanor, their threads' kept sessions forgotten and no one else's; an
  answer that did not come, for each of its five causes, unknown, never
  done and never failed; and a resend after a restart of the service
  reads the athanor archived again.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Arca.Test.SuiteBoot
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Opus.Programs.Operations
  alias Prima.Instance.Wire
  alias Sanctum.Tenancy.Users

  @root :crypto.strong_rand_bytes(32)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Arca.Cache.init()

    n = System.unique_integer([:positive])
    [ops, mira, nell] = for name <- ~w(ops mira nell), do: person!(name, n)
    {:ok, mira} = Users.set_namespace(SuiteBoot.instance(), mira, "mira-#{n}")
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.id)
    admin = Sanctum.TestContext.session!(ops.id) |> Map.put(:platform_admin, true)

    Cyfr.Test.Lease.keep!(SuiteBoot.instance())
    fake = Scripted.start(self(), @root)
    controller = start_controller(fake, Map.get(tags, :disk_wait_ms))
    athanor = Sanctum.Test.People.athanor!(mira).id

    %{
      admin: admin,
      ops: ops,
      mira: mira,
      nell: nell,
      athanor: athanor,
      # Mira's athanor as the box sends it the service.
      wire: Wire.encode(SuiteBoot.instance(), athanor),
      fake: fake,
      controller: controller,
      who: "@mira-#{n}"
    }
  end

  defp person!(name, n) do
    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|#{name}-#{n}",
        provider: "github",
        email: "#{name}#{n}@example.com",
        verified: true
      })

    user
  end

  defp start_controller(fake, disk_wait_ms) do
    opts = [url: fake.url, root: @root, tick_ms: 3_600_000]
    opts = if disk_wait_ms, do: Keyword.put(opts, :disk_wait_ms, disk_wait_ms), else: opts
    controller = Scripted.supervise_controller(opts)
    assert_receive {:control, "hello", %{"g" => 1}, %{boot: "-"}}, 2_000
    assert_receive {:control, "reconcile", %{"keep" => []}, _fields}, 2_000
    controller
  end

  # Until the box has no open on the way and nothing in flight, beside or
  # queued: whatever it sent the service by then, the service told the test
  # before answering it.
  defp settled do
    box = GenServer.whereis(Opus.Programs.via(Opus.Programs.local()))

    wait_until(fn ->
      state = :sys.get_state(box)

      state.inflight == nil and state.beside == %{} and state.opens == %{} and
        :queue.is_empty(state.urgent) and :queue.is_empty(state.queue)
    end)
  end

  defp remove(ctx, person),
    do: Operations.handle("programs", ctx, %{"action" => "remove_disk", "person" => person})

  defp confirmed_removal(admin, person),
    do: Sanctum.TestContext.confirming(admin, &remove(&1, person))

  # A success held to the entry its action declares (`Prima.Operation`'s
  # `answers`), required fields and all.
  defp held(action, entry, result),
    do: Prima.Test.Answers.assert_answer(Operations, "programs", action, entry, result)

  defp deny!(person) do
    {:ok, _} = Users.deny(SuiteBoot.instance(), person)
    :ok
  end

  defp asked_confirmations(ops) do
    Arca.Repo.all(
      from(c in Arca.Schemas.PendingConfirmation,
        where: c.user_id == ^ops.id,
        select: c.operation
      )
    )
  end

  # A kept program of the person's athanor, a brain CYFR drives, and a
  # thread whose brain session that program keeps on its disk.
  defp kept_session!(person, session, name \\ "claude") do
    actor =
      Arca.Test.Actor.local(
        athanor_id: Sanctum.Test.People.athanor!(person).id,
        user_id: person.id
      )

    {:ok, row} =
      Arca.ProgramStorage.insert(actor, %{
        cap: 0,
        name: name,
        talk: "brain",
        home: "kept",
        command: "cyfr-claude-code claude",
        env: %{}
      })

    {:ok, thread} = Arca.Test.Days.thread(actor)
    progress = Jason.encode!(%{"row" => row.id, "epoch" => 1})

    {1, _} =
      from(t in Arca.Schemas.Thread, where: t.id == ^thread.id)
      |> Arca.Repo.update_all(set: [brain_session: session, brain_progress: progress])

    {actor, thread}
  end

  defp kept_session({actor, thread}) do
    {:ok, %{brain_session: session}} = Arca.ThreadStorage.get(actor, thread.id)
    session
  end

  defp generation({actor, thread}) do
    {:ok, %{brain_generation: generation}} = Arca.ThreadStorage.get(actor, thread.id)
    generation
  end

  # The local box ended and started again, as its supervisor would: a
  # removal it had sent is forgotten with it.
  defp restart_box! do
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()
    child = {Opus.Programs.Box, Opus.Programs.local()}
    :ok = Supervisor.terminate_child(supervisor, child)
    {:ok, _box} = Supervisor.restart_child(supervisor, child)
    :ok
  end

  defp uncertain?(reason), do: Prima.Refusal.classify(reason).class == :uncertain

  defp removing(who),
    do:
      "#{who}'s disk is being removed and is not finished yet. Nothing of theirs can start " <>
        "meanwhile. CYFR goes on with it, and tries again each time it starts. Ask again to " <>
        "see whether it is done."

  defp consequences(who),
    do:
      "Remove #{who}'s disk? Their files in /work, every program's folder with the " <>
        "programs they installed there, and those programs' sign-ins are removed from " <>
        "this CYFR. This cannot be undone. Snapshots that contain this disk keep their " <>
        "copy until you delete them, and restoring one brings back their athanor and " <>
        "their disk as they were then. If you let #{who} in again, they start with an " <>
        "empty disk (their programs are still listed, and each is signed in again)."

  describe "refused before anything is sent" do
    test "to a person who is not a platform administrator, at the gate and at the decision",
         %{mira: mira, nell: nell} do
      deny!(mira)
      person = Sanctum.TestContext.session!(nell.id)

      assert {:error, refusal} =
               Sanctum.Gate.call_external("programs", person, %{
                 "action" => "remove_disk",
                 "person" => mira.id
               })

      # The gate refuses before the operation's handler runs.
      assert %Prima.Refusal{class: :forbidden, stage: :admission} = refusal
      assert {:error, :platform_admin_required} = Opus.Programs.remove_disk(person, mira.id)
      assert asked_confirmations(nell) == []
      settled()
      refute_received {:control, "remove_disk", _message, _fields}
    end

    test "to an administrator whose mark another administrator took away, read as it is now",
         %{admin: admin, ops: ops, mira: mira, nell: nell} do
      {:ok, _} = Sanctum.TestContext.ensure_platform(nell.id)
      {:ok, ops_row} = Users.get(SuiteBoot.instance(), ops.id)
      {:ok, _} = Users.clear_platform_admin(SuiteBoot.instance(), ops_row, nell.id)
      deny!(mira)

      # The context still carries the mark it was built with.
      assert admin.platform_admin
      assert {:error, :platform_admin_required} = remove(admin, mira.id)
      assert asked_confirmations(ops) == []
      settled()
      refute_received {:control, "remove_disk", _message, _fields}
    end

    test "with a confirmation given while an administrator, consumed only while the mark stands",
         %{admin: admin, ops: ops, mira: mira, nell: nell, who: who} do
      deny!(mira)

      change = %{
        operation: "programs.remove_disk",
        arguments: %{"person" => mira.id},
        resource: who,
        details: %{"name" => who}
      }

      confirmed = Sanctum.TestContext.confirmed(admin, :disk_removal, change)
      assert is_binary(confirmed.confirmation_id)

      {:ok, _} = Sanctum.TestContext.ensure_platform(nell.id)
      {:ok, ops_row} = Users.get(SuiteBoot.instance(), ops.id)
      {:ok, _} = Users.clear_platform_admin(SuiteBoot.instance(), ops_row, nell.id)

      assert {:error, :platform_admin_required} =
               Sanctum.Consent.confirm_disk_removal(confirmed, change)
    end

    test "with a confirmation given on a paired device, consumed only while the store reads the mark, and then once",
         %{ops: ops, mira: mira, nell: nell, who: who} do
      deny!(mira)
      %{ctx: device} = Sanctum.Test.Devices.paired!(ops.id)

      change = %{
        operation: "programs.remove_disk",
        arguments: %{"person" => mira.id},
        resource: who,
        details: %{"name" => who}
      }

      confirmed = Sanctum.TestContext.confirmed(device, :disk_removal, change)
      assert is_binary(confirmed.confirmation_id)

      {:ok, _} = Sanctum.TestContext.ensure_platform(nell.id)
      {:ok, ops_row} = Users.get(SuiteBoot.instance(), ops.id)
      {:ok, _} = Users.clear_platform_admin(SuiteBoot.instance(), ops_row, nell.id)

      # The device's context still carries the mark it was connected with.
      assert confirmed.platform_admin

      assert {:error, :platform_admin_required} =
               Sanctum.Consent.confirm_disk_removal(confirmed, change)

      # The proof was left unspent: the mark given back lets it be used once.
      {:ok, _} = Users.mark_platform_admin(SuiteBoot.instance(), ops_row, nell.id)
      assert :ok = Sanctum.Consent.confirm_disk_removal(confirmed, change)

      assert {:error, {:confirmation_required, _}} =
               Sanctum.Consent.confirm_disk_removal(confirmed, change)

      settled()
      refute_received {:control, "remove_disk", _message, _fields}
    end

    test "with what goes in the preview the confirmation stores, which every surface that confirms draws",
         %{admin: admin, ops: ops, mira: mira, who: who} do
      deny!(mira)
      assert {:error, {:confirmation_required, _}} = remove(admin, mira.id)

      assert {:ok, [%{preview: preview}]} =
               Arca.PendingConfirmations.list_open(Sanctum.Context.actor(admin), ops.id)

      assert %{"resource" => ^who, "details" => %{"name" => ^who, "consequences" => said}} =
               Jason.decode!(preview)

      assert said ==
               "Remove #{who}'s disk? Their files in /work, every program's folder with the " <>
                 "programs they installed there, and those programs' sign-ins are removed from " <>
                 "this CYFR. This cannot be undone. Snapshots that contain this disk keep their " <>
                 "copy until you delete them, and restoring one brings back their athanor and " <>
                 "their disk as they were then. If you let #{who} in again, they start with an " <>
                 "empty disk (their programs are still listed, and each is signed in again)."

      settled()
      refute_received {:control, "remove_disk", _message, _fields}
    end

    test "a repeat of a removal cancelled where it waited says it was cancelled, in its own words",
         %{admin: admin, ops: ops, mira: mira} do
      deny!(mira)
      assert {:error, {:confirmation_required, %{id: id}}} = remove(admin, mira.id)

      {:ok, _} =
        Arca.PendingConfirmations.cancel(
          Sanctum.Context.actor(admin),
          Prima.Confirmation.ref(id)
        )

      assert {:error, Sanctum.Consent.Authz.cancelled()} ==
               remove(%{admin | confirmation_id: id}, mira.id)

      assert {:ok, []} = Arca.PendingConfirmations.list_open(Sanctum.Context.actor(admin), ops.id)
      settled()
      refute_received {:control, "remove_disk", _message, _fields}
    end

    test "for an open athanor, before any confirmation is asked",
         %{admin: admin, ops: ops, mira: mira, who: who} do
      assert {:error, {:conflict, sentence}} = remove(admin, mira.id)

      assert sentence ==
               "Only an archived athanor's disk can be removed, and #{who}'s athanor is open."

      assert asked_confirmations(ops) == []
      settled()
      refute_received {:control, "remove_disk", _message, _fields}
    end

    test "without the administrator's fresh confirmation, or with one given for another person",
         %{admin: admin, mira: mira, nell: nell} do
      deny!(mira)
      deny!(nell)

      assert {:error, {:confirmation_required, %{operation: "programs.remove_disk"}}} =
               remove(admin, mira.id)

      nells =
        Sanctum.TestContext.confirmed(admin, :disk_removal, %{
          operation: "programs.remove_disk",
          arguments: %{"person" => nell.id},
          resource: nell.id,
          details: %{"name" => nell.id}
        })

      assert is_binary(nells.confirmation_id)
      assert {:error, _not_mira} = remove(nells, mira.id)
      settled()
      refute_received {:control, "remove_disk", _message, _fields}
    end

    test "for a person this CYFR does not hold, or a value that names no person's id",
         %{admin: admin, mira: mira} do
      assert {:error, {:not_found, "Person", "usr_nobody"}} = remove(admin, "usr_nobody")
      assert {:error, {:invalid_argument, _}} = remove(admin, "@mira")

      assert {:error, {:invalid_argument, _}} =
               remove(admin, Users.identifier(SuiteBoot.instance(), mira.id) |> elem(1))

      settled()
      refute_received {:control, "remove_disk", _message, _fields}
    end

    test "where this CYFR could not send it: nothing was removed, which says nothing of the disk",
         %{admin: admin, mira: mira, fake: fake} do
      deny!(mira)
      Scripted.set(fake, :homes, %{"kept-home" => "ath_kept"})
      stop_supervised!({Opus.Programs.Box, Opus.Programs.local()})

      assert {:error, %Prima.Refusal{class: :unavailable, message: message}} =
               confirmed_removal(admin, mira.id)

      assert message ==
               "Nothing was removed: CYFR could not send the removal. Ask again in a minute."

      assert Map.has_key?(Scripted.homes(fake), "kept-home")
      refute_receive {:control, "remove_disk", _message, _fields}, 300
    end

    test "where the athanors cannot be read, never read as archived", %{admin: admin, mira: mira} do
      deny!(mira)

      # The table cannot be read: renamed inside the sandbox's transaction,
      # which rolls it back.
      Arca.Repo.query!("ALTER TABLE athanors RENAME TO athanors_unavailable")
      assert {:error, {:unavailable, "The athanor store"}} = remove(admin, mira.id)
      settled()
      refute_received {:control, "remove_disk", _message, _fields}
    end
  end

  describe "confirmed" do
    test "removes the archived person's disk alone, and forgets their threads' kept sessions, no one else's",
         %{admin: admin, mira: mira, nell: nell, wire: wire, who: who} do
      mine = kept_session!(mira, "claude-session-mira")
      theirs = kept_session!(nell, "claude-session-nell")
      deny!(mira)

      removed = confirmed_removal(admin, mira.id)
      held("remove_disk", "removal", removed)
      assert {:ok, %{disk: "removed", person: person, message: message}} = removed

      assert person == mira.id
      assert message == "#{who}'s disk is removed."
      assert_receive {:control, "remove_disk", %{"athanor" => ^wire} = sent, _fields}, 2_000
      assert Map.keys(sent) == ~w(athanor type version)
      settled()
      refute_received {:control, "remove_disk", _message, _fields}

      assert kept_session(mine) == nil
      assert kept_session(theirs) == "claude-session-nell"
    end

    # The ledger lists the disks the keeper may hold: an athanor leaves it
    # once the service says its disk is removed, never while it is still
    # being removed.
    test "takes the athanor out of the host's ledger once its disk is removed, and not before",
         %{admin: admin, mira: mira, fake: fake, controller: controller, wire: wire} do
      host_state = :sys.get_state(controller).host_state
      :ok = Cyfr.HostState.record_athanor(host_state, wire)
      [entry] = Path.wildcard(Path.join([host_state, "controller", "athanors", "*", "*"]))
      deny!(mira)

      Scripted.set(fake, :disk, "removing")
      assert {:ok, %{disk: "removing"}} = confirmed_removal(admin, mira.id)
      assert File.read!(entry) == wire

      Scripted.set(fake, :disk, "removed")
      assert {:ok, %{disk: "removed"}} = confirmed_removal(admin, mira.id)
      refute File.exists?(entry)
    end

    test "a removal still finishing is said as one",
         %{admin: admin, mira: mira, fake: fake, who: who} do
      deny!(mira)
      Scripted.set(fake, :disk, "removing")

      removing = confirmed_removal(admin, mira.id)
      held("remove_disk", "removal", removing)
      assert {:ok, %{disk: "removing", message: message}} = removing

      assert message == removing(who)
    end

    test "threads the box could not tell are said as such, and a removal still in progress claims no disk gone",
         %{admin: admin, mira: mira, fake: fake, who: who} do
      kept_session!(mira, "previous-session")
      deny!(mira)
      Scripted.set(fake, :disk, "removing")
      Scripted.hold(fake, "remove_disk", 10_000)
      removal = Task.async(fn -> confirmed_removal(admin, mira.id) end)
      assert_receive {:held, "remove_disk", responder}, 5_000

      # The threads cannot be written: renamed inside the sandbox's
      # transaction, which rolls it back.
      Arca.Repo.query!("ALTER TABLE threads RENAME TO threads_unavailable")
      send(responder, :go)

      assert {:ok, %{disk: "removing", message: message}} = Task.await(removal)

      assert message ==
               removing(who) <>
                 " CYFR could not check every thread's saved session. Ask again to clear any " <>
                 "that remain."
    end

    test "a conflict removes nothing and forgets nothing",
         %{admin: admin, mira: mira, fake: fake, who: who} do
      mine = kept_session!(mira, "claude-session-mira")
      deny!(mira)
      Scripted.refuse_once(fake, "remove_disk", "conflict")

      assert {:error, {:conflict, sentence}} = confirmed_removal(admin, mira.id)

      assert sentence ==
               "Nothing was removed: something of #{who}'s is still starting or changing, or " <>
                 "their disk is already being removed. Ask again in a minute."

      assert kept_session(mine) == "claude-session-mira"
    end
  end

  describe "the threads, told by the box once it hears the answer" do
    test "even when the caller stopped waiting after the send",
         %{admin: admin, mira: mira, who: who, fake: fake, controller: box} do
      mine = kept_session!(mira, "previous-session")
      deny!(mira)

      confirmed =
        Sanctum.TestContext.confirmed(admin, :disk_removal, %{
          operation: "programs.remove_disk",
          arguments: %{"person" => mira.id},
          resource: who,
          details: %{"name" => who, "consequences" => consequences(who)}
        })

      handle = {__MODULE__, make_ref()}
      Scripted.hold(fake, "remove_disk", 10_000)

      call =
        Task.async(fn ->
          Sanctum.Gate.call_external(
            "programs",
            confirmed,
            %{"action" => "remove_disk", "person" => mira.id},
            runner: :supervised,
            cancel_handle: handle
          )
        end)

      assert_receive {:held, "remove_disk", responder}, 5_000
      assert [_sender] = box |> :sys.get_state() |> Map.fetch!(:beside) |> Map.keys()
      :ok = Sanctum.RunningTasks.cancel_handle(SuiteBoot.instance(), handle)
      assert {:error, refusal} = Task.await(call)
      assert uncertain?(refusal)
      assert kept_session(mine) == "previous-session"

      send(responder, :go)
      wait_until(fn -> kept_session(mine) == nil end, 5_000, "the box tells the thread")
    end

    # The clearing writes the CYFR's file under a ticket of its own, which
    # a closing gate refuses: the threads are said untold, and a later
    # removal, asked once the CYFR serves again, clears them.
    test "but not while the CYFR closes, so they are said untold until a later removal",
         %{admin: admin, mira: mira, who: who, fake: fake} do
      instance = SuiteBoot.instance()
      mine = kept_session!(mira, "previous-session")
      deny!(mira)
      Scripted.hold(fake, "remove_disk", 10_000)
      removal = Task.async(fn -> confirmed_removal(admin, mira.id) end)
      assert_receive {:held, "remove_disk", responder}, 5_000

      on_exit(fn -> Cyfr.Instances.Gate.reopen(instance) end)
      assert {:ok, _tickets} = Cyfr.Instances.Gate.begin_close(instance)
      send(responder, :go)

      assert {:ok, %{disk: "removed", message: message}} = Task.await(removal)
      assert kept_session(mine) == "previous-session"

      assert message ==
               "#{who}'s disk is removed. CYFR could not check every thread's saved " <>
                 "session. Ask again to clear any that remain."

      :ok = Cyfr.Instances.Gate.reopen(instance)
      assert {:ok, %{disk: "removed", message: again}} = confirmed_removal(admin, mira.id)
      assert again == "#{who}'s disk is removed."

      assert kept_session(mine) == nil
    end

    test "and no program is asked to clean a transcript the disk took: after an allow, the cleanup opens nothing",
         %{admin: admin, mira: mira, athanor: athanor, fake: fake} do
      kept_session!(mira, "1b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30")
      deny!(mira)
      assert {:ok, %{disk: "removed"}} = confirmed_removal(admin, mira.id)
      assert {:ok, _} = Users.allow(SuiteBoot.instance(), mira)

      Scripted.refuse_once(fake, "open", "unavailable")
      assert {:ok, %{}} = Opus.Brain.Cleanup.drain(SuiteBoot.instance(), athanor)
      refute_received {:session, "open", _message, _fields}
    end
  end

  describe "what pointed at the disk is fixed as the removal is asked, and cleared alone" do
    test "so a late answer leaves what the person saved after they were let in again",
         %{admin: admin, mira: mira, fake: fake} do
      old = kept_session!(mira, "claude-session-before")
      resaved = kept_session!(mira, "claude-session-other", "claude-other")
      deny!(mira)
      Scripted.hold(fake, "remove_disk", 10_000)
      removal = Task.async(fn -> confirmed_removal(admin, mira.id) end)
      assert_receive {:held, "remove_disk", responder}, 5_000

      # Let in again, the person works on: a new program's thread, and a
      # thread's session kept anew, as a turn keeps one.
      {:ok, _} = Users.allow(SuiteBoot.instance(), mira)
      fresh = kept_session!(mira, "claude-session-after", "claude-fresh")
      {_actor, thread} = resaved

      {1, _} =
        from(t in Arca.Schemas.Thread, where: t.id == ^thread.id)
        |> Arca.Repo.update_all(set: [brain_session: "claude-session-resaved"])

      send(responder, :go)

      assert {:ok, %{disk: "removed"}} = Task.await(removal)
      assert kept_session(old) == nil
      assert kept_session(resaved) == "claude-session-resaved"
      assert kept_session(fresh) == "claude-session-after"
    end

    test "so with the caller and the box both gone before the answer nothing is cleared, until the next removal",
         %{admin: admin, mira: mira, who: who, fake: fake, controller: box} do
      mine = kept_session!(mira, "previous-session")
      before = generation(mine)
      deny!(mira)

      confirmed =
        Sanctum.TestContext.confirmed(admin, :disk_removal, %{
          operation: "programs.remove_disk",
          arguments: %{"person" => mira.id},
          resource: who,
          details: %{"name" => who, "consequences" => consequences(who)}
        })

      handle = {__MODULE__, make_ref()}
      Scripted.hold(fake, "remove_disk", 10_000)

      call =
        Task.async(fn ->
          Sanctum.Gate.call_external(
            "programs",
            confirmed,
            %{"action" => "remove_disk", "person" => mira.id},
            runner: :supervised,
            cancel_handle: handle
          )
        end)

      assert_receive {:held, "remove_disk", responder}, 5_000
      [sender] = box |> :sys.get_state() |> Map.fetch!(:beside) |> Map.keys()
      sent = Process.monitor(sender)
      :ok = Sanctum.RunningTasks.cancel_handle(SuiteBoot.instance(), handle)
      assert {:error, refusal} = Task.await(call)
      assert uncertain?(refusal)

      restart_box!()
      send(responder, :go)
      assert_receive {:DOWN, ^sent, :process, ^sender, _reason}, 5_000
      assert kept_session(mine) == "previous-session"
      assert generation(mine) == before

      assert {:ok, %{disk: "removed"}} = confirmed_removal(admin, mira.id)
      assert kept_session(mine) == nil
      assert generation(mine) == before + 1
    end

    test "so the box that ends as it clears and the caller that then clears too change a thread once",
         %{admin: admin, mira: mira} do
      mine = kept_session!(mira, "previous-session")
      before = generation(mine)
      deny!(mira)

      # The box's clearing is held inside its transaction once its
      # statement has run.
      hook = {__MODULE__, make_ref()}
      once = :atomics.new(1, [])
      test = self()
      on_exit(fn -> :telemetry.detach(hook) end)

      :ok =
        :telemetry.attach(
          hook,
          [:arca, :repo, :query],
          fn _event, _measures, meta, _config ->
            sql = to_string(meta.query)

            if String.starts_with?(sql, "UPDATE") and sql =~ ~s("threads") and
                 sql =~ "brain_generation" and :atomics.compare_exchange(once, 1, 0, 1) == :ok do
              send(test, {:clearing, self()})

              receive do
                :cleared -> :ok
              after
                5_000 -> :ok
              end
            end
          end,
          nil
        )

      removal = Task.async(fn -> confirmed_removal(admin, mira.id) end)
      assert_receive {:clearing, clearing}, 5_000
      done = Process.monitor(clearing)
      {:ok, supervisor} = ExUnit.fetch_test_supervisor()
      child = {Opus.Programs.Box, Opus.Programs.local()}
      :ok = Supervisor.terminate_child(supervisor, child)
      send(clearing, :cleared)
      {:ok, _box} = Supervisor.restart_child(supervisor, child)

      # The caller heard no answer, so it cleared too.
      assert {:error, reason} = Task.await(removal)
      assert uncertain?(reason)
      assert_receive {:DOWN, ^done, :process, ^clearing, :normal}, 5_000
      assert kept_session(mine) == nil
      assert generation(mine) == before + 1
    end
  end

  describe "the transcript cleanups owed when the removal is asked go with it" do
    test "so after an allow one cleanup tick opens no old program on the new disk",
         %{admin: admin, mira: mira, athanor: athanor, fake: fake} do
      {actor, _thread} = kept_session!(mira, "1b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30")
      {:ok, row} = Arca.ProgramStorage.get(actor, "claude")

      # Forgotten as a reset of the program's folder forgets it, which owes
      # its transcript's cleanup.
      assert {:ok, [_owed]} = Arca.ThreadStorage.forget_sessions(actor, row.id)
      deny!(mira)
      assert {:ok, %{disk: "removed"}} = confirmed_removal(admin, mira.id)
      assert {:ok, _} = Users.allow(SuiteBoot.instance(), mira)

      Scripted.refuse_once(fake, "open", "unavailable")
      assert {:ok, %{}} = Opus.Brain.Cleanup.drain(SuiteBoot.instance(), athanor)
      refute_received {:session, "open", _message, _fields}
    end

    test "even while a cleanup run holds the athanor, so no tick after it opens the old program",
         %{admin: admin, mira: mira, athanor: athanor, fake: fake, who: who} do
      {actor, _thread} = kept_session!(mira, "1b0c3b1e-2f43-4c5e-9d8a-1f6e2a7c9b30")
      {:ok, row} = Arca.ProgramStorage.get(actor, "claude")
      assert {:ok, [_owed]} = Arca.ThreadStorage.forget_sessions(actor, row.id)

      # A cleanup run holds the athanor while the removal is answered.
      {:ok, claim} =
        Arca.JobClaims.claim(
          SuiteBoot.instance(),
          Opus.Brain.Cleanup.consumer(),
          athanor,
          "a-cleanup-run",
          60_000
        )

      deny!(mira)
      assert {:ok, %{disk: "removed", message: message}} = confirmed_removal(admin, mira.id)
      assert message == "#{who}'s disk is removed."
      assert :ok = Arca.JobClaims.release(SuiteBoot.instance(), claim)
      assert {:ok, _} = Users.allow(SuiteBoot.instance(), mira)

      Scripted.refuse_once(fake, "open", "unavailable")
      assert {:ok, %{}} = Opus.Brain.Cleanup.drain(SuiteBoot.instance(), athanor)
      refute_received {:session, "open", _message, _fields}
    end

    test "and one owed since stays owed", %{admin: admin, mira: mira, fake: fake} do
      deny!(mira)
      Scripted.hold(fake, "remove_disk", 10_000)
      removal = Task.async(fn -> confirmed_removal(admin, mira.id) end)
      assert_receive {:held, "remove_disk", responder}, 5_000

      {:ok, _} = Users.allow(SuiteBoot.instance(), mira)
      {actor, _thread} = kept_session!(mira, "2c1d4c2f-3054-4d6f-8e9b-2a7f3b8d0c41", "claude-new")
      {:ok, row} = Arca.ProgramStorage.get(actor, "claude-new")
      assert {:ok, [_owed]} = Arca.ThreadStorage.forget_sessions(actor, row.id)
      send(responder, :go)

      assert {:ok, %{disk: "removed"}} = Task.await(removal)

      assert {:ok, [%{snapshot: %{"row_id" => owed_for}}]} =
               Arca.Outbox.pending(actor, Opus.Brain.Cleanup.consumer(), "brain_forget")

      assert owed_for == row.id
    end
  end

  describe "a program held before the removal" do
    # A program of `person`'s that loads no packs, held by the test process:
    # its grant, synced while their athanor is open.
    defp held_program!(person) do
      athanor = Sanctum.Test.People.athanor!(person).id
      actor = Arca.Test.Actor.local(athanor_id: athanor, user_id: person.id)

      {:ok, row} =
        Arca.ProgramStorage.insert(actor, %{
          cap: 0,
          name: "github",
          talk: "terminal",
          home: "kept",
          command: "npx -y @modelcontextprotocol/server-github",
          env: %{}
        })

      {:ok, grant} =
        Opus.Programs.hold(%{
          instance: actor.instance,
          athanor_id: athanor,
          server_id: row.id,
          epoch: row.epoch
        })

      assert_receive {:control, "sync", _sync, _fields}, 2_000
      grant
    end

    # The holder's open of a new lifetime of the program.
    defp opened(grant) do
      lifetime =
        Opus.Programs.lifetime(grant, %{
          program: Opus.Programs.Definition.program_name(),
          key: "k#{System.unique_integer([:positive])}"
        })

      Opus.Programs.box_open(lifetime, self(), %{}, System.system_time(:millisecond) + 15_000)
    end

    for {outcome, refusal} <- [removed: nil, unknown: "unavailable", conflict: "conflict"] do
      @tag outcome: outcome, refusal: refusal
      test "opens #{if outcome == :conflict, do: "as before", else: "nothing"} once the removal is #{outcome}, and a neighbour's opens as before",
           %{admin: admin, mira: mira, nell: nell, wire: wire, fake: fake} = context do
        mine = held_program!(mira)
        theirs = held_program!(nell)
        neighbour = Wire.encode(SuiteBoot.instance(), Sanctum.Test.People.athanor!(nell).id)
        deny!(mira)
        if context.refusal, do: Scripted.refuse_once(fake, "remove_disk", context.refusal)
        answer = confirmed_removal(admin, mira.id)

        case context.outcome do
          :removed -> assert {:ok, %{disk: "removed"}} = answer
          :unknown -> assert {:error, {:uncertain, _sentence}} = answer
          :conflict -> assert {:error, {:conflict, _sentence}} = answer
        end

        if context.outcome == :conflict do
          assert {:ok, _session} = opened(mine)

          assert_receive {:session, "open", %{"owner" => %{"athanor" => ^wire}}, _fields}, 2_000
        else
          assert {:error, :not_held} = opened(mine)

          settled()
          refute_received {:session, "open", %{"owner" => %{"athanor" => ^wire}}, _fields}
        end

        assert {:ok, _session} = opened(theirs)

        assert_receive {:session, "open", %{"owner" => %{"athanor" => ^neighbour}}, _fields},
                       2_000
      end
    end
  end

  describe "an answer that did not come is unknown, never done and never failed" do
    defp unknown!(result, who) do
      assert {:error, {:uncertain, sentence} = reason} = result
      assert uncertain?(reason)

      assert sentence ==
               "CYFR did not hear back, so it cannot say whether #{who}'s disk is removed. If " <>
                 "the removal began, CYFR goes on with it, and tries again each time it " <>
                 "starts. Ask again to see whether it is done."
    end

    test "when the service answers unavailable, and the threads are told all the same",
         %{admin: admin, mira: mira, fake: fake, who: who} do
      mine = kept_session!(mira, "claude-session-mira")
      deny!(mira)
      Scripted.refuse_once(fake, "remove_disk", "unavailable")

      unknown!(confirmed_removal(admin, mira.id), who)
      assert kept_session(mine) == nil
    end

    @tag disk_wait_ms: 300
    test "when no answer comes within the wait", %{admin: admin, mira: mira, fake: fake, who: who} do
      deny!(mira)
      Scripted.hold(fake, "remove_disk", 3_000)

      unknown!(confirmed_removal(admin, mira.id), who)
    end

    test "when the service cannot be reached", %{admin: admin, mira: mira, fake: fake, who: who} do
      deny!(mira)
      Scripted.down(fake)

      unknown!(confirmed_removal(admin, mira.id), who)
    end

    test "when the answer cannot be read", %{admin: admin, mira: mira, fake: fake, who: who} do
      deny!(mira)
      Scripted.set(fake, :answer_version, Prima.LocusBackends.version() + 1)

      unknown!(confirmed_removal(admin, mira.id), who)
    end

    test "when the process sending it dies after the send",
         %{admin: admin, mira: mira, fake: fake, controller: controller, who: who} do
      deny!(mira)
      Scripted.hold(fake, "remove_disk", 5_000)
      removal = Task.async(fn -> confirmed_removal(admin, mira.id) end)
      assert_receive {:held, "remove_disk", _handler}, 5_000

      [sender] = controller |> :sys.get_state() |> Map.fetch!(:beside) |> Map.keys()
      Process.exit(sender, :kill)

      unknown!(Task.await(removal), who)
    end
  end

  describe "a resend after a restart of the service" do
    test "is sent under the new boot while the athanor is archived",
         %{admin: admin, mira: mira, fake: fake, wire: wire} do
      deny!(mira)
      Scripted.restart(fake, "bb_second")

      assert {:ok, %{disk: "removed"}} = confirmed_removal(admin, mira.id)
      assert_receive {:control, "hello", _hello, %{boot: "-"}}, 2_000
      assert_receive {:control, "remove_disk", %{"athanor" => ^wire}, %{boot: "bb_second"}}, 2_000
    end

    test "reads the athanor again, and sends nothing once it is reopened",
         %{admin: admin, mira: mira, fake: fake, who: who} do
      deny!(mira)
      Scripted.restart(fake, "bb_second")
      Scripted.hold(fake, "hello", 5_000)
      removal = Task.async(fn -> confirmed_removal(admin, mira.id) end)
      assert_receive {:held, "hello", greeting}, 5_000

      {:ok, _} = Users.allow(SuiteBoot.instance(), mira)
      send(greeting, :go)

      assert {:error, {:conflict, sentence}} = Task.await(removal)

      assert sentence ==
               "Only an archived athanor's disk can be removed, and #{who}'s athanor is open."

      settled()
      refute_received {:control, "remove_disk", _message, _fields}
    end
  end
end
