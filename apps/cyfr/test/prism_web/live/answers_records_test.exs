# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AnswersRecordsTest do
  @moduledoc """
  The Files page reads a completed write's answer by what its entry
  requires: handed the least answer `file`'s declaration allows
  (`Cyfr.Test.LeastAnswers`), it still shows each act done.
  """

  use PrismWeb.ConnCase, async: false

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
    :ok = Arca.ensure_roots(Sanctum.Context.actor(ctx))
    {view, _html} = mount_athanor(conn, "/files?p=data")
    {:ok, view: view}
  end

  defp least(action, entry) do
    [tool] = Arca.Providers.Files.tools()
    operation = Enum.find(tool.operations, &(&1.action == action))
    Prima.Operation.example_answer(operation, entry, :least)
  end

  # What the page answered the last press with: said where it was pressed
  # (the page's answer in place), or, where nothing is left to say it
  # beside, the notice.
  defp said(view) do
    assigns = :sys.get_state(view.pid).socket.assigns

    case assigns.answer do
      %{kind: :said, lines: lines} -> Enum.join(lines, " ")
      _none_in_place -> assigns.flash["info"]
    end
  end

  defp served(fun), do: Cyfr.Test.LeastAnswers.serve(Arca.Providers.Files, fun)

  test "an acceptance answered its least answer is shown accepted where its one file landed",
       %{view: view} do
    %{folder: folder, receipts: [%{filename: name, delivery: "landed"}]} =
      least("accept", "acceptance")

    served(fn -> render_click(view, "accept", %{"offer_id" => "ofr_least"}) end)

    # The accepted card is the answer: it names the folder, and no notice
    # says it a second time.
    assigns = :sys.get_state(view.pid).socket.assigns
    assert [%{offer_id: "ofr_least", files: [%{filename: ^name}]}] = assigns.accepted
    assert assigns.flash == %{}
    assert view |> element("#accepted-ofr_least") |> render() =~ folder
  end

  test "an offer answered its least answer says what it offered", %{view: view} do
    served(fn ->
      render_click(view, "toggle_select", %{"path" => "data/a.txt"})
      render_click(view, "send_copy", %{"to" => "usr_least"})
    end)

    assert %{files: [_one]} = least("offer", "offer")
    assert said(view) == "Offered a copy of 1 file"
  end

  test "a move answered its least answer says what moved where", %{view: view} do
    %{moved: moved, to: to} = least("move", "moved")

    served(fn ->
      render_click(view, "relocate", %{"path" => "data/a.txt", "mode" => "rename"})
      render_click(view, "move", %{"name" => "b.txt"})
    end)

    assert said(view) == "Moved #{moved} to #{to}"
  end

  test "a delete, a save, a decline and a withdrawal answered their least answers are shown done",
       %{view: view} do
    served(fn -> render_click(view, "delete", %{"path" => "data/a.txt"}) end)
    assert said(view) == "Deleted data/a.txt"

    served(fn ->
      render_click(view, "open", %{"path" => "data/a.txt"})
      render_click(view, "edit", %{})
      render_click(view, "save", %{"content" => "new"})
    end)

    assert said(view) =~ "Saved "

    served(fn -> render_click(view, "decline", %{"offer_id" => "ofr_least"}) end)
    assert said(view) == "Declined"

    served(fn -> render_click(view, "withdraw", %{"offer_id" => "ofr_least"}) end)
    assert said(view) == "Withdrawn"
  end
end
