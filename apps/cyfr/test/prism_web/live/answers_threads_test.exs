# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AnswersThreadsTest do
  @moduledoc """
  The thread pane and Aqua's panel read a completed write's answer by
  what its entry requires: handed the least answer `thread`'s
  declaration allows (`Cyfr.Test.LeastAnswers`), each still shows the act
  done.
  """

  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.ThreadStorage, as: Threads

  setup %{conn: conn} do
    test_path = Path.join(System.tmp_dir!(), "answers_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(test_path) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    user = test_user()
    athanor = Sanctum.Test.People.athanor!(user.user_id)
    {:ok, athanor} = Sanctum.TestContext.mark_provisioned(athanor)
    ready_athanor!(athanor.id, user.user_id)
    Cyfr.Test.Sandbox.stop_work_on_exit()

    conn = log_in_user(conn, user, athanor_id: athanor.id)
    here = %{Sanctum.TestContext.local(:prism) | user_id: user.user_id, athanor_id: athanor.id}
    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(here))

    {:ok, hello} =
      Threads.append(Sanctum.Context.actor(here), thread.id, %{
        author: user.user_id,
        sent_by: "person",
        content: "hello"
      })

    {:ok, thread} = Threads.get(Sanctum.Context.actor(here), thread.id)
    {:ok, conn: conn, athanor: athanor, here: here, thread: thread, hello: hello}
  end

  defp least(action, entry) do
    [tool | _] = Aqua.Providers.Thread.tools()
    operation = Enum.find(tool.operations, &(&1.action == action))
    Prima.Operation.example_answer(operation, entry, :least)
  end

  defp open_pane(conn, athanor, thread, session \\ %{}) do
    {:ok, pane, _} =
      live_isolated(conn, PrismWeb.ThreadPaneLive,
        session:
          view_session(
            Map.merge(%{"athanor_id" => athanor.id, "thread_id" => thread.id}, session)
          )
      )

    pane
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # A daily thread under the id a least answer names, so a reader that
  # follows the answered id reaches a row and shows it.
  defp answered_thread!(here, id, day \\ ~D[2001-01-01]) do
    Arca.Repo.insert!(
      Arca.Schemas.Thread.changeset(%Arca.Schemas.Thread{}, %{
        id: id,
        athanor_id: here.athanor_id,
        kind: "daily",
        day: day,
        title: "The answered thread",
        created_by: here.user_id
      })
    )
  end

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

  test "a paste answered its least answer says what it pasted, by the counts it answered",
       %{conn: conn, athanor: athanor, thread: thread, hello: hello} do
    plans = %{"shared_thread_id" => "sthr_least", "title" => "Plans"}
    pane = open_pane(conn, athanor, thread, %{"room" => plans, "paste_to" => [plans]})
    %{said_aloud: said, already_there: there} = least("aloud", "pasted")

    Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Thread, fn ->
      render_click(pane, "paste", %{
        "args" => %{
          "thread" => thread.id,
          "message_ids" => [hello.id],
          "target_thread" => "sthr_least",
          "client_id" => "pst:" <> hello.id
        },
        "chat" => "Plans"
      })
    end)

    assert assigns(pane).flash["info"] ==
             "Pasted #{said} onto Plans — attributed to you; #{there} " <>
               "#{if there == 1, do: "was", else: "were"} already there."
  end

  # The pane reads only not_stopped, empty in the least answer: the
  # delete went through the gate, and the pane says nothing went wrong.
  test "a delete answered its least answer, every turn stopped, says nothing went wrong",
       %{conn: conn, athanor: athanor, thread: thread} do
    pane = open_pane(conn, athanor, thread)
    assert %{not_stopped: []} = least("delete", "deleted")

    Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Thread, fn ->
      render_click(pane, "delete", %{
        "thread" => thread.id,
        "shown_threads" => [thread.id],
        "shown_readers" => [],
        "shown_working" => []
      })
    end)

    assert [_] =
             Arca.Repo.all(
               from(l in Arca.Schemas.CallLog,
                 where: l.tool == "thread" and l.action == "delete",
                 select: l.id
               )
             )

    assert assigns(pane).flash == %{}
    assert assigns(pane).after_delete == nil
  end

  # A send with files names today's thread first, stores the files under
  # the message and sends: each step answered its least answer, the send
  # is done, the composer cleared and nothing held, and the pane turns to
  # the thread the send answered it joined.
  test "a send with files answered least at today, attach and send is sent and the pane joins the thread it answered",
       %{conn: conn, athanor: athanor, here: here, thread: thread} do
    %{thread: joined} = least("send", "accepted")
    answered_thread!(here, joined)
    pane = open_pane(conn, athanor, thread)

    pane
    |> file_input("form[phx-submit=submit]", :attachments, [
      %{name: "note.txt", content: "hi there", type: "text/plain"}
    ])
    |> render_upload("note.txt")

    Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Thread, fn ->
      pane |> form("form[phx-submit=submit]", %{"message" => "read this"}) |> render_submit()
    end)

    assert %{id: ^joined} = assigns(pane).thread
    assert assigns(pane).input == ""
    assert assigns(pane).held_send == nil
    refute Map.has_key?(assigns(pane).flash, "error")
  end

  # The panel opening on today reads the id its today answered and shows
  # the row under it: the row comes after the panel, which held no thread of
  # today before, so the thread it shows is the one the answer named. The
  # row is today's, as the panel reads it again by its date at any change.
  test "the panel opening on today, answered its least answer, shows the thread it answered",
       %{conn: conn, here: here} do
    %{id: answered} = least("today", "thread")
    {desktop, _html} = mount_desktop(conn)
    panel = child!(desktop, "aqua-panel")
    assert assigns(panel).today == nil
    answered_thread!(here, answered, Aqua.today(here))

    Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Thread, fn ->
      render_hook(panel, "toggle", %{})
    end)

    assert %{id: ^answered} = assigns(panel).today
  end
end
