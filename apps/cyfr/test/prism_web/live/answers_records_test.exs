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

  @in_place ~s(#files-page [data-test="row-answer"])

  defp words(view, selector),
    do:
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> squeezed()

  defp squeezed(text), do: text |> String.split() |> Enum.join(" ")

  # The answer the page drew in place: the one answer on the page, inside
  # `part`, said and not refused. No notice says the same.
  defp drawn_in(view, part) do
    drawn = words(view, part <> ~s( [data-test="row-answer"][data-kind="said"] [role="status"]))

    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(@in_place)
           |> Enum.count() ==
             1

    refute has_element?(view, "#flash-info", drawn)
    drawn
  end

  # The answer said by the notice, there being nowhere on the page left
  # to say it: no answer is drawn in place.
  defp noticed(view) do
    refute has_element?(view, @in_place)
    words(view, "#flash-info")
  end

  defp served(fun), do: Cyfr.Test.LeastAnswers.serve(Arca.Providers.Files, fun)

  test "an acceptance answered its least answer is shown accepted where its one file landed",
       %{view: view} do
    %{folder: folder, receipts: [%{filename: name, delivery: "landed"}]} =
      least("accept", "acceptance")

    served(fn -> render_click(view, "accept", %{"offer_id" => "ofr_least"}) end)

    # The accepted card is the answer: it is drawn with the folder and the
    # file, no notice says it a second time and nothing else is said.
    assert [%{offer_id: "ofr_least", files: [%{filename: ^name}]}] =
             :sys.get_state(view.pid).socket.assigns.accepted

    card = words(view, "#accepted-ofr_least")
    assert card =~ folder
    assert card =~ name
    refute has_element?(view, "#flash-info")
    refute has_element?(view, @in_place)
  end

  test "an offer answered its least answer says what it offered", %{view: view} do
    served(fn ->
      render_click(view, "toggle_select", %{"path" => "data/a.txt"})
      render_click(view, "send_copy", %{"to" => "usr_least"})
    end)

    assert %{files: [_one]} = least("offer", "offer")
    assert drawn_in(view, "#files-sent") == "Offered a copy of 1 file"
  end

  test "a move answered its least answer says what moved where", %{view: view} do
    %{moved: moved, to: to} = least("move", "moved")

    served(fn ->
      render_click(view, "relocate", %{"path" => "data/a.txt", "mode" => "rename"})
      render_click(view, "move", %{"name" => "b.txt"})
    end)

    # The least answer's target is no row of the folder in view, so the
    # move is said by the notice.
    assert noticed(view) =~ "Moved #{moved} to #{to}"
  end

  test "a delete, a save, a decline and a withdrawal answered their least answers are shown done",
       %{view: view} do
    served(fn -> render_click(view, "delete", %{"path" => "data/a.txt"}) end)
    assert noticed(view) =~ "Deleted data/a.txt"

    served(fn ->
      render_click(view, "open", %{"path" => "data/a.txt"})
      render_click(view, "edit", %{})
      render_click(view, "save", %{"content" => "new"})
    end)

    assert drawn_in(view, "#files-open") =~ "Saved "

    served(fn -> render_click(view, "decline", %{"offer_id" => "ofr_least"}) end)
    assert noticed(view) =~ "Declined"

    served(fn -> render_click(view, "withdraw", %{"offer_id" => "ofr_least"}) end)
    assert noticed(view) =~ "Withdrawn"
  end
end
