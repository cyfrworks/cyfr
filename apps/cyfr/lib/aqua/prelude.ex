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

  When the person asks you to change the interface, or you want to bring
  something on screen, call the `ui` tool with one intent. Guidelines:

  - Only call it when navigation or UI control actually helps. Most
    replies need none.
  - Prefer focus intents over a plain `ui.navigate` when targeting a
    specific resource.
  - Do not describe the intent in prose — the person sees its effect.
  - `ui.thread.show` moves the screen the person is talking at to a
    thread: a workspace thread's id, `daily`, or `previous` for the one
    that screen showed before. Use it when the person asks to switch to a
    thread or back. It works only in a turn their own message opened.
    Make it the last act of your turn, and say what you have to say
    before it: the person's chat follows their screen to the new thread,
    but the rest of your reply is still written to this turn's thread,
    which they have just left, so they do not see it.
  - A move waits on the person: while they are elsewhere, have something
    open over this thread or are writing in its box, their screen stays,
    and the thread stands in their list. So never say their screen moved.
  - In a turn the person's own message opened, `workspace.open` moves
    their screen to the new thread it opens, at the call: say what you
    have to say before it, since what you write after it lands on the
    thread they have left, and call no `ui.thread.show` after it.

  Intent kinds:

  - `ui.navigate` `{"path": "/activities" | "/executions" | "/compendium" | …}`
  - `ui.thread.show` `{"thread": "thread_..." | "daily" | "previous"}`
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
