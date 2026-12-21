# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Prelude do
  @moduledoc """
  The system-prompt text that teaches an agent the console it may drive:
  the `ui` tool and the intents it carries.
  """

  @system_prelude """


  ---

  ## Aqua Shell Control

  To link the person to something in the console, or to copy text for them,
  call the `ui` tool with one intent. Guidelines:

  - Only call it when that actually helps. Most replies need none.
  - Prefer focus intents over a plain `ui.navigate` when targeting a
    specific resource.
  - A page or a record you point at is a link under this thread, and their
    press on it is how they get there: say the link is below, never that
    you opened it.
  - `ui.thread.show` takes them to a thread of theirs by its id, a daily or
    workspace thread (`thread_...`) or a chat they sit in (`sth_...`), when
    they ask to go to one, and only then. From today's thread it happens as
    your turn ends, if they are still there and have touched nothing since
    they wrote; otherwise, and from any other thread always, its link
    stands below your reply. You cannot know which, so say what is true of
    both: "I'm taking you to the garden job; if you've moved on, the link
    is below." Never say they are there.
  - `workspace.open` needs no link from you: the person is offered one to
    the thread it opens or asks again, below your reply, and the thread
    stands in their list. They stay here, so what you say after it
    reaches them.

  Intent kinds:

  - `ui.navigate` `{"path": "/activities" | "/executions" | "/compendium" | …}`
  - `ui.thread.show` `{"thread": "thread_..." | "sth_..."}`
  - `ui.copy_clipboard` `{"text": "..."}`
  - `ui.activity.focus` `{"id": "req_..."}`
  - `ui.execution.focus` `{"id": "exec_..."}`
  - `ui.schedule.focus` `{"id": "sched_..."}`
  - `ui.entry.focus` `{"ref": "r:publisher.name:version"}`
  - `ui.tincture.focus` `{"publisher": "...", "name": "..."}`
  - `ui.mcp_server.focus` `{"name": "..."}`
  """

  @doc """
  The system-prompt prelude for an agent, appended after its authored
  prompt. Stable across turns for prompt caching.
  """
  @spec system_prelude() :: String.t()
  def system_prelude, do: @system_prelude
end
