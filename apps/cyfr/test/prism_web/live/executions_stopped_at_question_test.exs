# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ExecutionsStoppedAtQuestionTest do
  @moduledoc """
  A run that stopped at a question is told by what happened, once and for
  good: its stored sentence claims no present wait, and a child's stop
  reaches its root with the class it stopped with, so the root's row and
  the runs a canvas reads say one cause for one stop.
  """
  use PrismWeb.ConnCase, async: false

  alias Cyfr.Test.{AttemptFixtures, AttemptWaiter}
  alias Cyfr.Test.QuestionFixtures, as: Q
  alias Opus.Providers.Feed
  alias Sanctum.Questions

  setup %{conn: conn} do
    Q.isolate!()
    Sanctum.Test.Newcomers.directory!()
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()

    ctx =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.user_id,
        athanor_id: athanor.id,
        permissions: Sanctum.Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    %{conn: conn, ctx: %{ctx | origin: :interactive}, reagent: Q.reagent!(ctx)}
  end

  defp detail(conn, id) do
    {view, _} = mount_athanor(conn, "/executions")
    render_click(view, "toggle_expand", %{"id" => id})
    selector = "#executions-page section pre.text-status-error code"
    Prima.Test.Wait.wait_until(fn -> has_element?(view, selector) end, 3_000, "the run's error")
    view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
  end

  defp attached(%{ctx: ctx, reagent: reagent}, options) do
    AttemptFixtures.attached!(
      options ++
        [ctx: ctx, entry_ref: "r:local.tables:1.0.0", release_digest: reagent.release_digest]
    )
  end

  defp stop_at_question(fixture) do
    assert %{"error" => "asked"} =
             AttemptFixtures.call(fixture, "question_ask", %{
               "ask_no" => 1,
               "action" => "delete_table",
               "summary" => "Drop the table users",
               "operation" => "DROP TABLE users"
             })

    assert {:error, %Prima.Refusal{class: :confirmation_required, message: message}} =
             AttemptWaiter.await(fixture.pid, fixture.close)

    message
  end

  # The run as the canvas's runs stream pictures it.
  defp streamed_error(ctx, id) do
    assert {:ok, runs} = Feed.recent_runs(ctx, nil)
    Enum.find(runs, &(&1.execution_id == id)).error
  end

  defp row_class(id), do: Arca.Repo.get!(Arca.Schemas.Execution, id).error_class

  test "a visit's stopped run claims no wait once its owner said no",
       %{conn: conn, ctx: ctx} = setup do
    visitor = test_user(%{name: "Stopped Visitor"})
    root = attached(setup, share_use: Cyfr.Test.Visit.use!(ctx, visitor.user_id))
    owner = Sanctum.Tenancy.Users.public_name(ctx.instance, ctx.user_id)

    assert stop_at_question(root) ==
             "Stopped at a question for #{owner}: the question went to their screens."

    assert {:ok, [%{ref: ref, state: "left"}]} = Questions.pending(ctx)
    {:ok, no} = Prima.Question.Answer.decode(%{"effect" => "deny", "lasts" => "once"})
    assert {:ok, %{state: "denied"}} = Questions.answer(ctx, ref, no)
    assert {:ok, []} = Questions.pending(ctx)

    refute detail(conn, root.execution_id) =~ ~r/wait/i
  end

  for kind <- [:visit, :own] do
    test "a #{kind} run its child's question stopped is closed with the child's class",
         %{ctx: ctx} = setup do
      options =
        case unquote(kind) do
          :visit ->
            [share_use: Cyfr.Test.Visit.use!(ctx, test_user(%{name: "Stopped Visitor"}).user_id)]

          :own ->
            [ctx: %{ctx | origin: :programmatic}]
        end

      root = attached(setup, options)

      child =
        attached(setup,
          ctx: root.ctx,
          parent_execution_id: root.execution_id,
          parent_attempt: root.attempt,
          root_execution_id: root.execution_id
        )

      message = stop_at_question(child)
      assert {:error, %{message: ^message}} = AttemptWaiter.await(root.pid, root.close)

      for id <- [child.execution_id, root.execution_id] do
        assert row_class(id) == "confirmation_required"

        assert streamed_error(ctx, id) == %{
                 class: :confirmation_required,
                 cause: :stopped_at_question
               }
      end
    end
  end
end
