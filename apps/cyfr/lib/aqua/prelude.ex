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

  When the person asks you to change the interface, or you want to point
  them at something, call the `ui` tool with one intent. Guidelines:

  - Only call it when navigation or UI control actually helps. Most
    replies need none.
  - Prefer focus intents over a plain `ui.navigate` when targeting a
    specific resource.
  - You cannot move the person's screen. A page, a record or a thread you
    point at is a link under this thread, and their press on it is how
    they get there: say the link is below, never that you opened it or
    took them there.
  - `ui.thread.show` links a thread of theirs by its id. Use it when they
    ask to go to one.
  - `workspace.open` needs no link from you: its post in this thread has
    an Open of its own, and the new thread stands in their list. They stay
    here, so what you say after it reaches them.

  Intent kinds:

  - `ui.navigate` `{"path": "/activities" | "/executions" | "/compendium" | …}`
  - `ui.thread.show` `{"thread": "thread_..."}`
  - `ui.overlay.open` `{"state"?: "half" | "full"}`
  - `ui.overlay.close`
  - `ui.overlay.focus_input`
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
