# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.WorkspaceStateLiveTest do
  @moduledoc """
  A workspace thread's state, as the strip's row of it and a pointer an
  earlier release left on today's thread read it on every desktop of
  theirs: a write that
  moves it tells them after its commit (`Arca.TurnStorage`'s one rule,
  `[:cyfr, :arca, :thread, :moved]`), whoever wrote, and no other
  person's list hears it.
  """

  use PrismWeb.ConnCase, async: false

  import Prima.Test.Wait

  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage
  alias Aqua.Tape

  setup %{conn: conn} do
    test_path = Path.join(System.tmp_dir!(), "aqua_panel_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    user = test_user()
    other = test_user()
    mine = Sanctum.Test.People.athanor!(user.user_id)
    {:ok, mine} = Sanctum.TestContext.mark_provisioned(mine)
    conn = log_in_user(conn, user)

    me = %{
      Sanctum.TestContext.local()
      | user_id: user.user_id,
        athanor_id: mine.id,
        origin: :interactive
    }

    ready_athanor!(mine.id, user.user_id)
    script_model!()
    {:ok, conn: conn, user: user, other: other, me: me}
  end

  test "a recovery's pause alone moves both desktops' row and pointer to Stopped",
       %{conn: conn, me: me, user: user} do
    w = workspace!(me, "Moon report")
    t = running!(me, w)
    {:ok, step} = Tape.record_model_intent(me, t, %{})
    {:ok, _} = Tape.mark_dispatched(me, t, step)
    {:ok, _} = Tape.mark_uncertain(me, t, step, "lost")
    views = desktops(conn, user)
    shows!(views, w, "open", "Working")

    assert {:ok, [{:wait, %{status: "paused"}}]} = Aqua.Runner.RecoveryTable.plan(me, w.id)
    assert {:ok, %{workspace_state: "stopped"}} = Threads.get(Sanctum.Context.actor(me), w.id)
    shows!(views, w, "stopped", "Stopped")
    Cyfr.Test.Sandbox.end_views()
  end

  test "a crew member asked beside a paused turn moves both desktops to Working: its turn " <>
         "can run",
       %{conn: conn, me: me, user: user} do
    a = Sanctum.Context.actor(me)
    w = workspace!(me, "Moon report")
    t = running!(me, w)
    paused!(me, t)
    views = desktops(conn, user)
    shows!(views, w, "stopped", "Stopped")

    queued = crew_turn!(a, w)
    assert {:ok, %{workspace_state: "open"}} = Threads.get(a, w.id)
    start!(me, queued)
    shows!(views, w, "open", "Working")
    Cyfr.Test.Sandbox.end_views()
  end

  test "the person's pause and resume reach both desktops, and no other person's list",
       %{conn: conn, me: me, other: other, user: user} do
    a = Sanctum.Context.actor(me)
    w = workspace!(me, "Moon report")
    t = running!(me, w)
    views = desktops(conn, user)
    shows!(views, w, "open", "Working")
    :ok = Cyfr.Bus.subscribe(a, Cyfr.Bus.threads(a, other.user_id))

    paused = paused!(me, t)
    shows!(views, w, "stopped", "Stopped")
    resumed!(me, paused, Enum.flat_map(views, &Tuple.to_list/1))
    shows!(views, w, "open", "Working")

    id = w.id
    refute_received %Cyfr.Bus.ThreadListed{id: ^id}
    Cyfr.Test.Sandbox.end_views()
  end

  # Two desktops of the person, each with the Aqua panel open: the panel
  # and its pane, which shows today's thread and the pointer there. The panel
  # mounts its pane once a thread is open, as Ctrl+J opens it.
  defp desktops(conn, user) do
    for device <- [conn, log_in_user(build_conn(), user)] do
      {view, _html} = mount_desktop(device)
      panel = child!(view, "aqua-panel")

      if not has_element?(panel, "#aqua-panel-sheet"), do: render_click(panel, "toggle", %{})

      {panel, child!(panel, "aqua-panel-pane")}
    end
  end

  # The strip's row counts a run while the thread is at work, and no other
  # time, and the pointer on today's thread reads `label`, on every desktop.
  defp shows!(views, workspace, state, label) do
    for {panel, pane} <- views do
      wait_until(
        fn ->
          has_element?(panel, "#aqua-strip-thread-#{workspace.id}") and
            has_element?(panel, working(workspace)) == (state == "open")
        end,
        2000,
        "the strip's row as #{label}"
      )

      wait_until(
        fn -> has_element?(pane, pointer(state), label) end,
        2000,
        "the pointer shows #{label}"
      )
    end
  end

  # The run in progress a workspace thread's row counts.
  defp working(workspace), do: "#aqua-strip-thread-#{workspace.id} [data-working='1']"

  # Today's pointer to the one workspace thread reads `state`.
  defp pointer(state), do: ~s([id$="-state"][data-state="#{state}"])

  # A nested view mounts after its host renders; look again until it has.
  defp child!(parent, id, tries \\ 50) do
    render(parent)

    case find_live_child(parent, id) do
      nil when tries > 0 ->
        # sleep-ok: poll interval of child!'s bounded wait (50 tries) for the nested view to mount
        Process.sleep(20)
        child!(parent, id, tries - 1)

      nil ->
        flunk("no child #{id} under #{parent.id}")

      child ->
        child
    end
  end

  # A workspace thread the person opened from a post of today's thread;
  # the crew's delivery consumer is off in the suite, so it starts no turn.
  defp workspace!(me, title) do
    {:ok, today} = Aqua.Day.current(me)

    {:ok, %{message: asked}} =
      TurnStorage.accept_message(Sanctum.Context.actor(me), today.id, %{
        message: %{author: me.user_id, sent_by: "person", content: "please #{title}"}
      })

    {:ok, %{workspace: id}} =
      Aqua.Providers.Workspace.handle("workspace", me, %{
        "action" => "open",
        "thread" => today.id,
        "refs" => [asked.id],
        "title" => title,
        "ask" => title
      })

    # The pointer an earlier release would have written there: such rows
    # stay, and read the job's state as it is now.
    {:ok, %{message: written}} =
      TurnStorage.accept_message(Sanctum.Context.actor(me), today.id, %{
        message: %{
          author: Prima.Author.agent(),
          sent_by: "aqua",
          kind: "pointer",
          content: title,
          payload: %{"workspace" => id, "title" => title}
        }
      })

    # An earlier release's row, naming its workspace thread.
    _named = Arca.Test.EarlierRows.name!(written, id)

    {:ok, workspace} = Threads.get(Sanctum.Context.actor(me), id)
    workspace
  end

  # The workspace thread's opening delivered and its turn started, as its
  # runner starts it.
  defp running!(me, workspace) do
    actor = Sanctum.Context.actor(me)

    [opening | _] =
      Enum.filter(
        Threads.messages(actor, workspace.id),
        &(&1.kind == "opening" and is_nil(&1.turn_id))
      )

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{author: me.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: me.user_id, origin: :interactive}
      })

    start!(me, turn)
  end

  defp start!(me, turn) do
    {:ok, started} =
      Tape.start_turn(me, turn, %{
        grant: Cyfr.Test.AttemptFixtures.grant(me.athanor_id),
        recovery_limit: 3
      })

    started
  end

  # A call of `turn` dispatched and its outcome lost: the turn paused, and
  # announced as its runner announces it.
  defp paused!(me, turn) do
    {:ok, step} = Tape.record_model_intent(me, turn, %{})
    {:ok, _} = Tape.mark_dispatched(me, turn, step)
    {:ok, %{turn: paused}} = Tape.pause_uncertain(me, turn, %{step_id: step.id, generation: 0})
    :ok = Tape.announce(me, turn.thread_id, :turn_paused, %{turn_id: turn.id})
    paused
  end

  # The person's word to a paused turn, then its resume as the runner
  # resumes it: the views have read what the word announced, the thread
  # still stopped, before the resume.
  defp resumed!(me, paused, views) do
    {:ok, _} =
      Tape.accept(me, paused.thread_id, %{
        message: %{author: me.user_id, sent_by: "person", content: "continue"},
        steer_turn_id: paused.id
      })

    :ok = Tape.announce(me, paused.thread_id, :turn_started, paused.id)
    Enum.each(views, &render/1)
    {:ok, _} = Tape.resume(me, paused)
  end

  # Aqua's request of a crew member in `workspace`, delivered into the
  # member's thread as the crew's consumer delivers it: the turn it opens.
  defp crew_turn!(actor, workspace) do
    {:ok, %{message: request}} =
      TurnStorage.accept_message(actor, workspace.id, %{
        message: %{
          author: "aqua",
          sent_by: "aqua",
          addressee: "planner",
          status: "pending",
          content: "plan it"
        },
        request: %{
          member: "planner",
          task: "plan it",
          tools: nil,
          options: %{},
          person_id: actor.user_id,
          origin: :interactive
        }
      })

    {:ok, crew} = Threads.crew_thread(actor, workspace.id, "planner")

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor, crew.id, %{
        message: %{
          author: "aqua",
          sent_by: request.sent_by,
          addressee: crew.agent,
          content: request.content,
          payload: %{"request_id" => request.id}
        },
        turn: %{agent: crew.agent, requested_by: actor.user_id, origin: :interactive},
        reply_address: %{asking_thread_id: workspace.id, request_id: request.id}
      })

    turn
  end
end
