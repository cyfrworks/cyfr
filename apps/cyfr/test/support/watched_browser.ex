# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.WatchedBrowser do
  @moduledoc """
  A person's workspace thread whose work has a page open in Aqua's
  browser, for a test of the page that shows it
  (`PrismWeb.ShellLive.BrowserLive`): the browser is a script
  (`Cyfr.Test.ScriptedDriver`) that reports to the test. Test-only.
  """

  import Ecto.Query, only: [from: 2]
  import ExUnit.Assertions

  alias Aqua.Providers.Workspace
  alias Arca.ThreadStorage, as: Threads
  alias Arca.TurnStorage
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Cyfr.Test.ScriptedDriver, as: Driver

  @doc "The person's browser, its driver the script this answers."
  def start!(ctx) do
    root = :crypto.strong_rand_bytes(32)
    fake = Scripted.start(self(), root)
    _controller = Scripted.supervise_controller(url: fake.url, root: root, tick_ms: 3_600_000)
    assert_receive {:control, "reconcile", _message, _fields}, 2_000

    page = {:ok, %{"url" => "https://example.com/", "title" => "Example"}}
    driver = Driver.start(self(), answer: fn _request -> page end)
    Scripted.set(fake, :terminal, driver)

    {:ok, _row} =
      Arca.ProgramStorage.insert(actor(ctx), %{
        cap: 0,
        name: Opus.Programs.Definition.browser_name(),
        talk: "browser",
        home: "kept",
        command: "cyfr-browser",
        env: %{}
      })

    driver
  end

  @doc "The person opens a workspace thread from a post of the thread `daily`."
  def open!(ctx, daily, title) do
    {:ok, %{message: asked}} =
      TurnStorage.accept_message(actor(ctx), daily.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "please #{title}"}
      })

    {:ok, %{workspace: id}} =
      Workspace.handle("workspace", ctx, %{
        "action" => "open",
        "thread" => daily.id,
        "refs" => [asked.id],
        "title" => title,
        "ask" => title
      })

    {:ok, workspace} = Threads.get(actor(ctx), id)
    workspace
  end

  @doc """
  A turn of the workspace thread opens a page in Aqua's browser, so the
  person's browser holds a window for it.
  """
  def browse!(ctx, workspace), do: browse!(ctx, workspace, work!(ctx, workspace))

  @doc """
  The turn of the workspace thread that `browse!/2` left running opens
  another page, and says that it did, as the loop does.
  """
  def browse_again!(ctx, workspace) do
    [turn] = Arca.Repo.all(from(t in Arca.Schemas.Turn, where: t.thread_id == ^workspace.id))
    browse!(ctx, workspace, turn)
    said = %{turn_id: turn.id, fence: turn.fence, entries: []}
    Aqua.Tape.announce(ctx, workspace.id, :tool_activity, said)
  end

  # The turn its opening opens, as its delivery opens it: accepted, and
  # never run here.
  defp work!(ctx, workspace) do
    [opening | _] =
      Enum.filter(
        Threads.messages(actor(ctx), workspace.id),
        &(&1.kind == "opening" and is_nil(&1.turn_id))
      )

    {:ok, %{turn: turn}} =
      TurnStorage.accept_message(actor(ctx), workspace.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: opening.content},
        opening_id: opening.id,
        turn: %{agent: "aqua", requested_by: ctx.user_id, origin: :interactive}
      })

    turn
  end

  defp browse!(ctx, workspace, turn) do
    {1, _} =
      Arca.Repo.update_all(from(t in Arca.Schemas.Turn, where: t.id == ^turn.id),
        set: [status: "running"]
      )

    lineage = %{"thread_id" => workspace.id, "turn_id" => turn.id, "fence" => turn.fence}

    assert {:ok, _} =
             Aqua.Providers.Browser.handle(
               "browser",
               Sanctum.Context.enter_guest(ctx),
               Map.merge(lineage, %{"action" => "open", "url" => "https://example.com/"})
             )

    assert_receive {:driver, :req, _session, %{"op" => "open"}}, 5_000
  end

  defp actor(ctx), do: Sanctum.Context.actor(ctx)
end
