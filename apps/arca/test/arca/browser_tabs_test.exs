# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.BrowserTabsTest do
  @moduledoc """
  What a thread keeps of its browser window (`Arca.BrowserTabs`): it goes
  with the thread's row, no other read of the row carries it, and its
  addresses are in no log line and no telemetry event.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arca.BrowserTabs
  alias Arca.ThreadStorage, as: Threads

  @secret "https://bank.test/in?key=s3cr3t-in-the-query"
  @kept %{"tabs" => [%{"url" => @secret, "by" => "person"}], "front" => 0}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    Arca.Test.Actor.athanor!()
    actor = Arca.Test.Actor.local()
    {:ok, daily} = Arca.Test.Days.thread(actor)
    {:ok, actor: actor, daily: daily}
  end

  test "a thread keeps what it was last given, and nothing once it is given nothing",
       %{actor: actor, daily: daily} do
    assert BrowserTabs.get(actor, daily.id) == {:ok, nil}
    assert BrowserTabs.put(actor, daily.id, @kept) == :ok
    assert BrowserTabs.get(actor, daily.id) == {:ok, @kept}
    assert BrowserTabs.put(actor, daily.id, nil) == :ok
    assert BrowserTabs.get(actor, daily.id) == {:ok, nil}
  end

  test "an archived thread keeps its addresses, and a deleted one takes them with it",
       %{actor: actor, daily: daily} do
    :ok = BrowserTabs.put(actor, daily.id, @kept)
    {:ok, _} = Threads.archive(actor, daily.id)
    assert BrowserTabs.get(actor, daily.id) == {:ok, @kept}

    {:ok, _} = Arca.Test.Deletion.delete(actor, daily.id)
    assert BrowserTabs.put(actor, daily.id, @kept) == :ok
    assert BrowserTabs.get(actor, daily.id) == {:ok, nil}
  end

  test "no address is in the thread as it is read, listed or printed",
       %{actor: actor, daily: daily} do
    :ok = BrowserTabs.put(actor, daily.id, @kept)

    {:ok, read} = Threads.get(actor, daily.id)
    [_ | _] = listed = Threads.list(actor)
    row = Arca.Repo.get!(Arca.Schemas.Thread, daily.id)

    refute inspect({read, listed, row}, limit: :infinity, printable_limit: :infinity) =~ "s3cr3t"
    assert row.browser_tabs == nil
  end

  test "no address is in a log line or a telemetry event", %{actor: actor, daily: daily} do
    test = self()
    event = Arca.Repo.config()[:telemetry_prefix] || [:arca, :repo]
    name = "browser-tabs-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      name,
      event ++ [:query],
      fn _, _, meta, _ -> send(test, {:query, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(name) end)

    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log(fn ->
        :ok = BrowserTabs.put(actor, daily.id, @kept)
        {:ok, @kept} = BrowserTabs.get(actor, daily.id)
        # The repository's other statements do report.
        {:ok, _} = Threads.get(actor, daily.id)
      end)

    refute log =~ "s3cr3t"
    assert_received {:query, _}
    refute inspect(heard(), limit: :infinity, printable_limit: :infinity) =~ "s3cr3t"
  end

  defp heard do
    receive do
      {:query, meta} -> [meta | heard()]
    after
      0 -> []
    end
  end
end
