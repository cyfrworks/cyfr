# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SettingsDiskRemovalTest do
  @moduledoc """
  Remove disk in Settings' allowlist, against a scripted backends service
  (`Cyfr.Test.ScriptedBackends`): it stands on a deny that names a person
  of this CYFR and on no other entry, a deny of someone who never joined
  among them; it asks the administrator's fresh confirmation through the
  system layer, whose sheet says what goes; once confirmed the row says
  the removal is under way and the page then says its answer, an answer
  that did not come as a warning, never as done and never as failed.
  """
  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Sanctum.Tenancy.Users

  @root :crypto.strong_rand_bytes(32)

  setup do
    Cyfr.Test.Lease.keep!()
    fake = Scripted.start(self(), @root)
    Scripted.supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000)
    assert_receive {:control, "hello", _hello, _fields}, 2_000
    assert_receive {:control, "reconcile", _reconcile, _fields}, 2_000

    ops = test_user()
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.user_id)

    {:ok, own} =
      Sanctum.Tenancy.Athanors.get_by_owner(Arca.Test.SuiteBoot.instance(), ops.user_id)

    admin =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: ops.user_id,
        athanor_id: own.id,
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    mira = test_user()
    record_namespace!(mira)
    {:ok, mira_row} = Users.get(Arca.Test.SuiteBoot.instance(), mira.user_id)

    {:ok, _} =
      Sanctum.Door.Store.deny(Arca.Test.SuiteBoot.instance(), "person", mira.user_id, ops.user_id)

    {:ok, _} = Users.deny(Arca.Test.SuiteBoot.instance(), mira_row)

    %{
      fake: fake,
      ops: ops,
      own: own,
      admin: admin,
      mira: mira,
      athanor: Sanctum.Test.People.athanor!(mira.user_id).id,
      who: "@" <> mira.namespace
    }
  end

  # What the page's last press answered, which it draws in the person's row.
  defp answer(view), do: :sys.get_state(view.pid).socket.assigns.answer

  # The page heard the removal's answer: its row is let go.
  defp settled(view) do
    wait_until(
      fn -> :sys.get_state(view.pid).socket.assigns.removing_disk == nil end,
      5_000,
      "the page hears the removal's answer"
    )
  end

  defp mount!(%{ops: ops, own: own}) do
    {view, _html} = build_conn() |> log_in_user(ops) |> mount_athanor("/settings/people", own)
    view
  end

  # The blocked row's menu of the person `user_id`, opened: Remove disk is
  # in it.
  defp menu!(view, user_id) do
    %{id: id} =
      Enum.find(:sys.get_state(view.pid).socket.assigns.blocked, &(&1[:person] == user_id))

    render_click(view, "menu", %{"id" => id})
  end

  defp remove_disk(view, %{mira: mira}) do
    menu!(view, mira.user_id)

    view
    |> element(~s([data-test="door-remove-disk"][phx-value-person="#{mira.user_id}"]))
    |> render_click()

    settled(view)
  end

  defp asked(%{admin: admin, ops: ops}) do
    assert {:ok, [%{ref: ref, operation: "programs.remove_disk"}]} =
             Arca.PendingConfirmations.list_open(Sanctum.Context.actor(admin), ops.user_id)

    ref
  end

  defp confirm!(view, %{admin: admin} = setup) do
    Sanctum.TestContext.prove!(admin, asked(setup))
    view
  end

  test "stands on a deny naming a person of this CYFR, and on no deny of someone who never joined, nor on an allow",
       %{ops: ops, mira: mira} = setup do
    nobody =
      "per_" <> Prima.Digest.sha256_hex("never-joined-#{System.unique_integer([:positive])}")

    {:ok, _} =
      Sanctum.Door.Store.deny(Arca.Test.SuiteBoot.instance(), "identifier", nobody, ops.user_id)

    allowed = "per_" <> Prima.Digest.sha256_hex("allowed-#{System.unique_integer([:positive])}")

    {:ok, _} =
      Sanctum.Door.Store.allow(Arca.Test.SuiteBoot.instance(), "identifier", allowed, ops.user_id)

    view = mount!(setup)

    # Each blocked row's menu, opened in turn.
    offered =
      for %{id: id} <- :sys.get_state(view.pid).socket.assigns.blocked do
        render_click(view, "menu", %{"id" => id})

        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-test="door-remove-disk"]))
        |> LazyHTML.attribute("phx-value-person")
      end

    assert List.flatten(offered) == [mira.user_id]
  end

  test "asks the administrator's fresh confirmation, whose sheet says what goes and what a snapshot brings back; confirmed, the row says it is under way and the page that the disk is removed",
       %{fake: fake, athanor: athanor, who: who, mira: mira} = setup do
    view = mount!(setup)
    remove_disk(view, setup)

    _ref = asked(setup)
    refute_received {:control, "remove_disk", _message, _fields}

    # The sheet draws what goes from the confirmation's own preview, the one
    # a protected device draws too.
    sheet = view |> element(~s([data-test="confirmation-preview"])) |> render()

    said =
      sheet
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.replace(~r/\s+/, " ")

    assert said =~
             "Remove #{who}'s disk? Their files in /work, every program's folder with the " <>
               "programs they installed there, and those programs' sign-ins are removed from " <>
               "this CYFR. This cannot be undone. Snapshots that contain this disk keep their " <>
               "copy until you delete them, and restoring one brings back their athanor and " <>
               "their disk as they were then. If you let #{who} in again, they start with an " <>
               "empty disk (their programs are still listed, and each is signed in again)."

    PrismWeb.Vocabulary.refute_vocabulary(sheet)

    Scripted.hold(fake, "remove_disk", 10_000)
    confirm!(view, setup)
    assert_receive {:held, "remove_disk", handler}, 5_000

    wait_until(
      fn ->
        has_element?(view, ~s([data-test="door-removing-disk"]), "Removing #{who}'s disk…")
      end,
      2_000,
      "the row says the removal is under way"
    )

    refute has_element?(view, ~s([data-test="door-remove-disk"]))
    wire = Prima.Instance.Wire.encode(Arca.Test.SuiteBoot.instance(), athanor)
    assert_received {:control, "remove_disk", %{"athanor" => ^wire}, _fields}

    send(handler, :go)
    settled(view)

    assert %{kind: :said, lines: [said], row: {:person, person}} = answer(view)
    assert {said, person} == {"#{who}'s disk is removed.", mira.user_id}

    assert has_element?(
             view,
             ~s([data-test="blocked-row"] [data-test="row-answer"]),
             "#{who}'s disk is removed."
           )

    menu!(view, mira.user_id)
    assert has_element?(view, ~s([data-test="door-remove-disk"]))
    refute has_element?(view, ~s([data-test="door-removing-disk"]))
  end

  test "an answer that did not come shows as a warning, never as done and never as failed",
       %{fake: fake, who: who} = setup do
    view = mount!(setup)
    remove_disk(view, setup)
    Scripted.refuse_once(fake, "remove_disk", "unavailable")
    confirm!(view, setup)
    assert_receive {:control, "remove_disk", _message, _fields}, 5_000

    wait_until(fn -> answer(view) != nil end, 5_000, "the page says the answer")

    assert hd(answer(view).lines) ==
             "CYFR did not hear back, so it cannot say whether #{who}'s disk is removed. If " <>
               "the removal began, CYFR goes on with it, and tries again each time it starts. " <>
               "Ask again to see whether it is done."

    # A plain line in the row, never a refusal, and no toast.
    assert answer(view).kind == :said
    refute has_element?(view, ~s([data-test="row-answer"][data-kind="refused"]))
    refute has_element?(view, "#flash-info")
    refute has_element?(view, "#flash-error")

    # The open sheet says the same, never that the change was refused.
    status = view |> element(~s([data-test="confirmation-status"])) |> render()
    assert status =~ ~s(data-status="uncertain")
    refute status =~ "Refused"

    assert status |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim() ==
             "CYFR did not hear back, so it cannot say whether #{who}'s disk is removed. If " <>
               "the removal began, CYFR goes on with it, and tries again each time it starts. " <>
               "Ask again to see whether it is done."
  end

  test "the row says the disk is being removed only once the removal is confirmed",
       %{mira: mira} = setup do
    view = mount!(setup)
    test = self()
    hook = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(hook) end)

    # The first call is held as it opens the confirmation, before it answers.
    :telemetry.attach(
      hook,
      [:cyfr, :sanctum, :confirmation, :opened],
      fn _event, _measurements, meta, _config ->
        if meta.operation == "programs.remove_disk" do
          send(test, {:asking, self()})

          receive do
            :answer -> :ok
          after
            5_000 -> :ok
          end
        end
      end,
      nil
    )

    menu!(view, mira.user_id)

    view
    |> element(~s([data-test="door-remove-disk"][phx-value-person="#{mira.user_id}"]))
    |> render_click()

    assert_receive {:asking, asking}, 2_000
    said = has_element?(view, ~s([data-test="door-removing-disk"]))
    send(asking, :answer)
    settled(view)
    refute said
  end

  test "a confirmed call that ends before its answer reaches the page settles the open sheet as unknown too",
       %{fake: fake} = setup do
    view = mount!(setup)
    remove_disk(view, setup)
    Scripted.hold(fake, "remove_disk", 10_000)
    confirm!(view, setup)
    assert_receive {:held, "remove_disk", responder}, 5_000

    # The page's call, which the page watches, ends unanswered.
    [call] =
      Enum.filter(Task.Supervisor.children(Prism.TaskSupervisor), fn pid ->
        case Process.info(pid, :monitored_by) do
          {:monitored_by, watchers} -> view.pid in watchers
          nil -> false
        end
      end)

    Process.exit(call, :kill)
    settled(view)
    send(responder, :go)

    warning = hd(answer(view).lines)
    assert warning =~ "cannot say whether"
    status = view |> element(~s([data-test="confirmation-status"])) |> render()
    assert status =~ ~s(data-status="uncertain")
    assert status |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim() == warning
  end

  test "a call that ended before its answer reached the page lets the row go and says the outcome is unknown",
       %{mira: mira, who: who} do
    monitor = make_ref()

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        removing_disk: {mira.user_id, true, monitor},
        blocked: [
          %{kind: "person", value: mira.user_id, person: mira.user_id, name: mira.namespace}
        ]
      }
    }

    assert {:noreply, socket} =
             PrismWeb.SettingsLive.PeopleLive.handle_info(
               {:DOWN, monitor, :process, self(), :killed},
               socket
             )

    assert socket.assigns.removing_disk == nil

    assert %{kind: :said, lines: [unknown]} = socket.assigns.answer

    assert unknown ==
             "CYFR did not hear back, so it cannot say whether #{who}'s disk is removed. If " <>
               "the removal began, CYFR goes on with it, and tries again each time it starts. " <>
               "Ask again to see whether it is done."
  end
end
