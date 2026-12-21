# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AnswersAquaTest do
  @moduledoc """
  The Aqua page reads a completed write's answer by what its entry
  requires: handed the least answer the `aqua` and `notes` declarations
  allow (`Cyfr.Test.LeastAnswers`), the crew, the scrolls, the restore
  card and the notes each still show the act done.
  """

  use PrismWeb.ConnCase, async: false

  import Cyfr.Test.AquaPage, only: [mount_permissions: 1]

  setup %{conn: conn} do
    test_path = Path.join(System.tmp_dir!(), "answers_aqua_#{System.unique_integer([:positive])}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    on_exit(fn -> File.rm_rf(test_path) end)

    # The person's athanor, holding one crew member of its own, whose row
    # says what became of a write on it.
    user = test_user()
    mine = Sanctum.Test.People.athanor!(user.user_id)
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: mine.id}
    {:ok, _} = Cyfr.Test.AquaTool.call(ctx, %{"action" => "create", "name" => "scout"})

    conn = log_in_user(conn, user)
    {view, _html} = mount_athanor(conn, "/aqua")
    {tools, _html} = mount_permissions(conn)
    {:ok, view: view, tools: tools}
  end

  defp least(provider, tool, action, entry) do
    [declared] = Enum.filter(provider.tools(), &(&1.name == tool))
    op = Enum.find(declared.operations, &(&1.action == action))
    Prima.Operation.example_answer(op, entry, :least)
  end

  test "a crew member's delete answered its least receipt says which member went", %{view: view} do
    %{deleted: name} = least(Aqua.Providers.Aqua, "aqua", "delete", "deleted")

    html =
      Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Aqua, fn ->
        view |> with_target("#aqua-agents") |> render_click("editor_delete", %{"name" => "scout"})
      end)

    assert html =~ "Deleted the crew member &#39;#{name}&#39;."
  end

  test "a member's revert answered its least answer says what it restored and kept",
       %{view: view} do
    html =
      Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Aqua, %{"aqua.reset" => "restored"}, fn ->
        view
        |> with_target("#aqua-agents")
        |> render_click("editor_revert", %{"name" => "scout", "shown" => "x"})
      end)

    assert html =~ "Restored to what ships: nothing. Kept: nothing."
  end

  test "the restore card answered either least answer shows what the reset took",
       %{view: view} do
    for entry <- ["reset", "restored"] do
      html =
        Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Aqua, %{"aqua.reset" => entry}, fn ->
          view
          |> with_target("#aqua-restore-section")
          |> render_click("restore_all", %{"shown" => "x"})
        end)

      assert html =~ "aqua-restore-result", entry
    end
  end

  test "a scroll's delete answered its least receipt says which scroll went", %{tools: view} do
    %{deleted: name} = least(Aqua.Providers.Aqua, "aqua", "skill_delete", "deleted")

    html =
      Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Aqua, fn ->
        view
        |> with_target("#aqua-scrolls-section")
        |> render_click("scroll_delete", %{"name" => "mine:ivy"})
      end)

    assert html =~ "Deleted the scroll #{name}."
  end

  test "the pinned page's save answered its least answer says it was pinned", %{view: view} do
    %{pinned: name} = least(Aqua.Providers.Notes, "notes", "pin", "pinned")

    html =
      Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Notes, fn ->
        view
        |> with_target("#aqua-notes-section")
        |> render_click("about_save", %{"content" => "We plan a trip."})
      end)

    assert html =~ "📝 Pinned #{name}"
  end

  test "the pinned page cleared, answered its least answer, says it was cleared", %{view: view} do
    %{cleared: name} = least(Aqua.Providers.Notes, "notes", "pin", "cleared")

    html =
      Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Notes, %{"notes.pin" => "cleared"}, fn ->
        view
        |> with_target("#aqua-notes-section")
        |> render_click("about_save", %{"content" => ""})
      end)

    assert html =~ "📝 Cleared #{name}"
  end

  test "a note's forget answered its least receipt says which note went", %{view: view} do
    %{forgot: name} = least(Aqua.Providers.Notes, "notes", "forget", "forgot")

    html =
      Cyfr.Test.LeastAnswers.serve(Aqua.Providers.Notes, fn ->
        view
        |> with_target("#aqua-notes-section")
        |> render_click("note_forget", %{"name" => "plan"})
      end)

    assert html =~ "📝 Forgot the note: #{name}"
  end
end
