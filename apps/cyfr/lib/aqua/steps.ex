# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Steps do
  @moduledoc """
  What Aqua did in a thread, as a person reads it: one sentence a step,
  worded here from the operation the step called and nothing else. No
  text a model wrote enters a step: not its arguments, its results or a
  name it chose.

  This is the one table from an operation to its sentence (`sentence/2`).
  A thread's kept steps (`steps/3`, across its turns, newest first) and
  the live entries the loop announces while a call runs
  (`Cyfr.Bus.ThreadEvent`'s `:tool_activity`) are worded by it alike, so
  a step reads the same while it runs and after.

  An operation the table does not name is worded by what kind of call it
  was: a reagent's run, a step that shows something, or a call of a
  tool.

  A program brain's own tool, of which no step is kept, is worded by the
  kind its driver read it as (`own_sentence/1`).

  A step a page in Aqua's browser called (purpose `page`,
  `Aqua.PageCalls`) is worded as the page's: "The page ran a reagent".
  """

  alias Sanctum.Context

  @typedoc "Whether a step runs, or how it ended."
  @type status :: :running | :done | :failed | :refused | :skipped

  @typedoc "A step as a view reads it."
  @type step :: %{
          id: String.t(),
          turn: String.t(),
          at: DateTime.t() | nil,
          sentence: String.t(),
          status: status()
        }

  @sentences %{
    {"aqua", "get"} => "Read Aqua's setup",
    {"aqua", "list"} => "Looked at the crew",
    {"aqua", "share_offer"} => "Offered to share a tincture",
    {"aqua", "skill_create"} => "Wrote a scroll",
    {"aqua", "skill_file"} => "Wrote a file beside a scroll",
    {"aqua", "skill_get"} => "Read a scroll",
    {"aqua", "skill_list"} => "Looked at the scrolls",
    {"aqua", "skill_pack"} => "Offered a pack",
    {"aqua", "skill_update"} => "Changed a scroll",
    {"aqua", "wait"} => "Waited",
    {"build", "compile"} => "Built a reagent",
    {"build", "toolchains"} => "Looked at the build tools",
    {"canvas", "catalog"} => "Looked at what a canvas may read",
    {"canvas", "versions"} => "Looked at a canvas's versions",
    {"canvas", "write"} => "Wrote a canvas",
    {"entry", "create"} => "Made an entry",
    {"entry", "inspect"} => "Looked at an entry",
    {"entry", "list"} => "Looked at the entries",
    {"entry", "pull"} => "Installed an entry",
    {"entry", "search"} => "Searched the entries",
    {"execution", "logs"} => "Read a run's log",
    {"feed", "bind"} => "Set up a feed",
    {"feed", "list"} => "Looked at the feeds",
    {"feed", "remove"} => "Removed a feed",
    {"layout", "edit"} => "Arranged the canvas",
    {"layout", "get"} => "Looked at the canvas's arrangement",
    {"program", "list"} => "Looked at the programs",
    {"program", "read"} => "Read a program's output",
    {"program", "send"} => "Typed on a program",
    {"program", "start"} => "Started a program",
    {"program", "stop"} => "Stopped a program",
    {"program", "wait"} => "Waited for a program",
    {"schedule", "create"} => "Made a schedule",
    {"schedule", "delete"} => "Deleted a schedule",
    {"schedule", "get"} => "Read a schedule",
    {"schedule", "list"} => "Looked at the schedules",
    {"schedule", "pause"} => "Paused a schedule",
    {"schedule", "resume"} => "Resumed a schedule",
    {"schedule", "update"} => "Changed a schedule",
    {"share", "list"} => "Looked at your shares",
    {"share", "offered"} => "Looked at the shares offered to you",
    {"share", "usage"} => "Looked at a share's use",
    {"source", "edit"} => "Edited an entry's source",
    {"source", "grep"} => "Searched an entry's source",
    {"source", "read"} => "Read an entry's source",
    {"source", "tree"} => "Looked through an entry's source",
    {"source", "write"} => "Wrote an entry's source",
    {"storage", "list"} => "Looked at saved data",
    {"system", "status"} => "Checked how CYFR is running",
    {"workspace", "canvas"} => "Set the thread's canvas",
    {"files", "read"} => "Read a file",
    {"files", "write"} => "Wrote a file",
    {"files", "edit"} => "Edited a file",
    {"files", "delete"} => "Deleted a file",
    {"files", "search"} => "Searched the files",
    {"files", "grep"} => "Searched the files",
    {"files", "tree"} => "Looked through the files",
    {"files", "list"} => "Looked through the files",
    {"storage", "read"} => "Read saved data",
    {"storage", "write"} => "Saved data",
    {"storage", "delete"} => "Removed saved data",
    {"http", "read"} => "Read a page on the web",
    {"http", "links"} => "Read a page's links",
    {"http", "metadata"} => "Read a page's title",
    {"execution", "run"} => "Ran a reagent",
    {"crew", "ask"} => "Asked the crew for help",
    {"crew", "list"} => "Looked at who is in the crew",
    {"thread", "post"} => "Posted in the thread",
    {"thread", "search"} => "Searched past posts",
    {"thread", "events"} => "Read a thread",
    {"workspace", "open"} => "Opened a workspace thread",
    {"workspace", "report"} => "Reported back to the daily thread",
    {"workspace", "list"} => "Looked at the workspace threads",
    {"card", "put"} => "Wrote cards",
    {"card", "read"} => "Read the cards",
    {"threads", "list"} => "Looked at the shared threads",
    {"threads", "page"} => "Placed a shared thread's page",
    {"threads", "put"} => "Wrote a thread's state",
    {"threads", "read"} => "Read a shared thread",
    {"threads", "search"} => "Searched a shared thread",
    {"threads", "state"} => "Read a thread's state",
    {"notes", "keep"} => "Kept a note",
    {"notes", "pin"} => "Wrote the about-you page",
    {"notes", "read"} => "Read a note",
    {"notes", "list"} => "Looked at the notes",
    {"notes", "forget"} => "Forgot a note",
    {"notes", "search"} => "Searched the notes"
  }

  # A program brain's own tool by its kind (`Opus.Brain.Wire.kinds/0`);
  # `other` reads as a call of a tool.
  @own %{
    "read" => "Read a file",
    "edit" => "Changed a file",
    "run" => "Ran a command",
    "search" => "Searched",
    "fetch" => "Read from the web"
  }

  # The tools whose every action reads one way, whatever the action.
  @by_tool %{
    "http" => "Sent a request on the web",
    "notes" => "Worked on the notes",
    "browser" => "Used the browser"
  }

  @doc """
  The sentence of a step that calls `action` of `tool`. A tool or an
  action the table does not name reads as a call of a tool.
  """
  @spec sentence(String.t() | nil, String.t() | nil) :: String.t()
  def sentence(tool, action) do
    Map.get(@sentences, {tool, action}) || Map.get(@by_tool, tool) || "Used a tool"
  end

  @doc """
  The sentence of a program brain's own tool of `kind`, one of
  `Opus.Brain.Wire.kinds/0`: `other` reads as a call of a tool.
  """
  @spec own_sentence(String.t()) :: String.t()
  def own_sentence(kind), do: Map.get(@own, kind) || sentence(nil, nil)

  @doc """
  The sentence of a step of `purpose` that calls `action` of `tool`: a
  page's step (`"page"`) as the page's, any other as `sentence/2`.
  """
  @spec sentence(String.t() | nil, String.t() | nil, String.t() | nil) :: String.t()
  def sentence(tool, action, purpose), do: tool |> sentence(action) |> by(purpose)

  @doc """
  The steps of `thread_id` across its turns, newest first, at most 100,
  each `%{id, turn, at, sentence, status}`. `opts`: `:limit` and
  `:before` (a step's id: the page after it), as
  `Arca.TurnStorage.thread_steps/3` takes them. A thread of another
  athanor has none.
  """
  @spec steps(Context.t(), String.t(), keyword()) :: {:ok, [step()]} | {:error, term()}
  def steps(%Context{} = ctx, thread_id, opts \\ []) when is_binary(thread_id) do
    with {:ok, rows} <- Aqua.Tape.thread_steps(ctx, thread_id, opts) do
      {:ok, Enum.map(rows, &step/1)}
    end
  end

  defp step(row) do
    %{
      id: row.id,
      turn: row.turn_id,
      at: row.started_at || row.ended_at,
      sentence: row |> worded() |> by(row.purpose),
      status: status(row)
    }
  end

  defp worded(%{kind: "launch"}), do: sentence("execution", "run")
  defp worded(%{kind: "ui"}), do: "Showed something on the screen"
  defp worded(%{tool: tool, action: action}), do: sentence(tool, action)

  # Every sentence opens on its verb, which follows the page's name.
  defp by(<<first::utf8, rest::binary>>, "page"),
    do: "The page " <> String.downcase(<<first::utf8>>) <> rest

  defp by(sentence, _purpose), do: sentence

  @doc "A step's status from the outcome its row keeps, none while it runs."
  @spec status(%{:outcome => String.t() | nil, optional(atom()) => term()}) :: status()
  def status(%{outcome: nil}), do: :running
  def status(%{outcome: "ok"}), do: :done
  def status(%{outcome: "denied"}), do: :refused
  def status(%{outcome: outcome}) when outcome in ["skipped", "cancelled"], do: :skipped
  def status(%{outcome: _failed}), do: :failed
end
