# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Providers.Notes do
  @moduledoc """
  The `notes` tool: what somebody kept out of a thread, on the wire.

  The domain is `Aqua.Notes`; this module is its door, and two gates sit on
  it on two axes. The storage root is host-only — `Arca.Storage`'s layout
  gives `notes/` no guest name — so a WASM guest cannot name it as a path.
  And every action declares `consent: :interactive`: a note is kept, read
  and forgotten by a person's own session, never by a standing credential.
  An API key (a `*` key included) is refused at the registry's dispatch
  gate and does not see the tool in `tools/list`.

  The actions are reachable in-chain too, which is how an agent keeps a
  note at all: decided as any offered call, inside the chain under
  the turn's authority. Of the writes, `pin` is the about-you page. Every
  `pin`, a turn's or a device's at the door, names the revision of the
  page it read, and one changed since is refused, so no caller writes
  over what it did not read. Whether a write comes from a turn is read from the lineage the
  gate stamped: a `pin` in a chain, and a `keep` whose lineage
  names a turn, writes only while the turn the lineage names
  holds its fence, asked again where the write commits; a turn that ended,
  was superseded or is not found writes nothing. Only the person's own
  call at the door, and a `keep` from a reagent's chain, which names no
  turn, write with no turn. The consent class keeps its surface half
  there — only a `:session` chain gets through — so the same
  reagent started by a key or a schedule is refused exactly as at the
  door.

  ## Where a note lands

  Reads and writes take no scope: every action acts on the athanor in
  focus, the person's own.

  ## Provenance

  A note kept in a chain names the thread it was kept from and, from a
  reagent's run, the run's root execution, read from the host-stamped
  lineage, never from what the model wrote. What a turn writes in a
  chain (a kept note or a page `pin`) is kept by Aqua
  (`Prima.Author.agent/0`) and names the thread it was written in. What a note holds outlives the thread it was
  kept from, so reading a note never makes a turn one that read that
  thread. The person's own write of the pinned page, on the Aqua page, is
  theirs.
  """

  @behaviour Prima.Provider

  alias Aqua.Notes
  alias Sanctum.Context

  @impl true
  def service, do: "aqua"

  @impl true
  def tools, do: [definition()]

  @doc false
  def definition do
    alias Prima.{Arg, Operation}
    # In-chain as well as at the door: from a chain each action is decided
    # as any offered call, and the reads are bounded to the athanor
    # by the domain. Interactive on every action — the credential gate is
    # the same on both planes.
    Operation.tool(
      [
        Operation.new(
          "notes",
          "keep",
          "Keep notes",
          [
            Arg.new("name", :string,
              required: true,
              description: "What the note is called (keep, pin, read, forget)"
            ),
            Arg.new("content", :string,
              required: true,
              bulk: true,
              description: "keep: what to file. pin: the page — empty content clears it"
            ),
            Arg.new("thread", :string,
              description:
                "keep, pin, at the external entry: provenance — the thread the note was kept from. In a chain the host stamps it and this is ignored."
            ),
            Arg.new("execution", :string,
              description:
                "keep, pin, at the external entry: provenance — the execution the note was kept from. In a chain the host stamps it and this is ignored."
            )
          ],
          kind: :write,
          planes: [:external, :in_chain],
          consent: :interactive,
          answers: [
            answer(
              "kept",
              [
                field("kept", :string, description: "The note's name"),
                field("athanor_id", :string),
                field("replaced", :boolean,
                  description: "Whether a note of the name stood before"
                )
              ],
              "The note filed"
            )
          ]
        ),
        Operation.new(
          "notes",
          "pin",
          "Pin notes",
          [
            Arg.new("name", :string,
              required: true,
              description: "What the note is called (keep, pin, read, forget)"
            ),
            Arg.new("content", :string,
              required: true,
              bulk: true,
              description: "keep: what to file. pin: the page — empty content clears it"
            ),
            Arg.new("thread", :string,
              description:
                "keep, pin, at the external entry: provenance — the thread the note was kept from. In a chain the host stamps it and this is ignored."
            ),
            Arg.new("execution", :string,
              description:
                "keep, pin, at the external entry: provenance — the execution the note was kept from. In a chain the host stamps it and this is ignored."
            ),
            Arg.new("revision", :integer,
              required: true,
              min: 0,
              description:
                "pin: the revision the page stood at when it was read (read answers it, and a turn's Notes section shows it); a page written since is refused and left as it is."
            )
          ],
          kind: :write,
          planes: [:external, :in_chain],
          consent: :interactive,
          answers: [
            answer(
              "pinned",
              [
                field("pinned", :string, description: "The page's name"),
                field("athanor_id", :string)
              ],
              "The page written, given content"
            ),
            answer(
              "cleared",
              [
                field("cleared", :string, description: "The page's name"),
                field("athanor_id", :string)
              ],
              "The page cleared, given empty content"
            )
          ]
        ),
        Operation.new(
          "notes",
          "list",
          "List notes",
          [
            Arg.new("limit", :integer,
              description: "list, search: how many to answer at most (default 100).",
              min: 1,
              max: 500
            ),
            Arg.new("after", :string,
              description: "list, search: the `next` cursor a previous page answered."
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          consent: :interactive,
          recovery: :replay_safe,
          answers: [
            answer(
              "page",
              [
                field(
                  "notes",
                  {:array, Arg.new(nil, {:record, [field("name", :string)]})},
                  description: "The filed notes' names, sorted; the pinned page is left out"
                )
                | page_fields()
              ],
              "A page of the filed notes"
            )
          ]
        ),
        Operation.new(
          "notes",
          "read",
          "Read notes",
          [
            Arg.new("name", :string,
              required: true,
              description: "What the note is called (keep, pin, read, forget)"
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          consent: :interactive,
          recovery: :replay_safe,
          answers: [
            answer(
              "note",
              [
                field("name", :string),
                field("content", :string,
                  description: "The note's body; a page never written is empty"
                ),
                field("athanor_id", :string),
                field("kept_by", :string, nullable: true),
                field("kept_at", :string, nullable: true),
                field("thread", :string,
                  nullable: true,
                  description: "The thread it was kept from"
                ),
                field("execution", :string,
                  nullable: true,
                  description: "The execution it was kept from"
                ),
                field("revision", :integer,
                  min: 0,
                  description: "The revision it stands at, 0 for a page never written"
                ),
                field("from_deleted_thread", :boolean,
                  description: "Whether the thread it was kept from has been deleted"
                )
              ],
              "The note with its provenance"
            )
          ]
        ),
        Operation.new(
          "notes",
          "forget",
          "Forget notes",
          [
            Arg.new("name", :string,
              required: true,
              description: "What the note is called (keep, pin, read, forget)"
            )
          ],
          kind: :destructive,
          planes: [:external, :in_chain],
          consent: :interactive,
          destroys: "name",
          words: %{
            title: "Forget the note",
            sentence:
              "It is gone for everyone here, and Aqua no longer reads it. It cannot be brought back.",
            labels: %{"forgot" => "Forgot"}
          },
          answers: [
            answer(
              "forgot",
              [
                field("forgot", :string, description: "The note's name"),
                field("athanor_id", :string)
              ],
              "The note removed"
            )
          ]
        ),
        Operation.new(
          "notes",
          "search",
          "Search notes",
          [
            Arg.new("query", :string,
              required: true,
              description: "search: text to find in a note's name or body"
            ),
            Arg.new("limit", :integer,
              description: "list, search: how many to answer at most (default 100).",
              min: 1,
              max: 500
            ),
            Arg.new("after", :string,
              description: "list, search: the `next` cursor a previous page answered."
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          consent: :interactive,
          recovery: :replay_safe,
          answers: [
            answer(
              "matches",
              [
                field(
                  "matches",
                  {:array,
                   Arg.new(nil, {:record, [field("name", :string), field("snippet", :string)]})},
                  description: "Each note found, with the first line that matched"
                )
                | page_fields()
              ],
              "A page of the notes found"
            )
          ]
        )
      ],
      description:
        "What was kept out of a thread. Distinct from the transcript: erasing a thread does not erase what someone kept from it. A note lands in the athanor you are working in; the pinned page (about-you) is read into every turn and held short.",
      title: "Notes"
    )
  end

  # What each action answers (`Prima.Operation`'s `answers`), as
  # `Aqua.Notes` builds it.
  defp answer(name, fields, description),
    do: Prima.Arg.new(name, {:record, fields}, description: description)

  defp field(name, type, opts \\ []), do: Prima.Arg.new(name, type, [required: true] ++ opts)

  # A page, as `Aqua.Notes`' `t:page/1` spells it.
  defp page_fields,
    do: [
      field("more", :boolean, description: "Whether more lie beyond this page"),
      field("next", :string,
        nullable: true,
        description: "The cursor to continue from, null when no more remain"
      )
    ]

  # What a turn's pin is told when the page is not the one it read, and
  # what any pin is told when it names no revision at all.
  @page_moved "The about-you page changed since this turn read it, so nothing was written. " <>
                "Read it again with notes.read and write it whole over the revision that " <>
                "answers, keeping what the person wrote."
  @turn_moved "The turn's owner changed. Retry the operation."
  @page_unread "notes.pin names, as revision, the revision of the page it read: the one " <>
                 "notes.read answers, or a turn's Notes section shows beside the page; " <>
                 "0 when none is pinned."

  @impl true
  def handle("notes", %Context{} = ctx, args), do: dispatch(ctx, args)

  # ---------------------------------------------------------------------------

  # A note a turn keeps is written only while that turn holds its fence;
  # one a reagent's chain keeps, whose lineage names no turn, as before.
  defp dispatch(
         %Context{plane: :guest} = ctx,
         %{"action" => "keep", "name" => name, "content" => content} = args
       )
       when is_binary(name) and is_binary(content) do
    with {:ok, verify} <- keep_hold(ctx, args) do
      ctx
      |> Notes.keep(name, content, provenance(args, ctx), verify: verify)
      |> written_in_turn()
    end
  end

  defp dispatch(ctx, %{"action" => "keep", "name" => name, "content" => content} = args)
       when is_binary(name) and is_binary(content),
       do: Notes.keep(ctx, name, content, provenance(args, ctx))

  # The pinned page, whole: in a chain Aqua's, written only over the
  # revision the turn read, so a page the person changed since is never
  # written over by a turn that did not read it; at the door the person's,
  # over the revision it read as well.
  defp dispatch(
         %Context{plane: :guest} = ctx,
         %{"action" => "pin", "name" => name, "content" => content} = args
       )
       when is_binary(name) and is_binary(content) do
    with {:ok, revision} <- revision_read(args),
         {:ok, verify} <- turn_hold(ctx, args) do
      ctx
      |> Notes.pin(name, content, provenance(args, ctx), revision: revision, verify: verify)
      |> pinned_in_turn()
    end
  end

  defp dispatch(ctx, %{"action" => "pin", "name" => name, "content" => content} = args)
       when is_binary(name) and is_binary(content) do
    with {:ok, revision} <- revision_read(args),
         do: Notes.pin(ctx, name, content, provenance(args, ctx), revision: revision)
  end

  defp dispatch(ctx, %{"action" => "forget", "name" => name}) when is_binary(name),
    do: Notes.forget(ctx, name)

  defp dispatch(ctx, %{"action" => "list"} = args), do: Notes.list(ctx, page(args))

  defp dispatch(ctx, %{"action" => "read", "name" => name} = args) when is_binary(name),
    do: Notes.read(ctx, name, run: run(args))

  defp dispatch(ctx, %{"action" => "search", "query" => query} = args) when is_binary(query) do
    with {:ok, %{notes: matches} = page} <- Notes.search(ctx, query, page(args)) do
      {:ok, page |> Map.delete(:notes) |> Map.put(:matches, matches)}
    end
  end

  defp page(args), do: [limit: args["limit"], after: args["after"]]

  # The run a chain's read is made in, as the gate's lineage names it: a
  # turn by its id, a reagent's run by its root execution.
  defp run(%{"turn_id" => turn_id}) when is_binary(turn_id), do: {:turn, turn_id}
  defp run(%{"root_execution_id" => root}) when is_binary(root) and root != "", do: root
  defp run(_args), do: nil

  # Every pin names the revision it read.
  defp revision_read(%{"revision" => revision}) when is_integer(revision) and revision >= 0,
    do: {:ok, revision}

  defp revision_read(_args), do: {:error, {:invalid_argument, @page_unread}}

  # The owner check a write in a chain is published under, decided as
  # `thread.post` and `workspace.report` decide it: the turn the lineage
  # names, held by the holder that made the call (`Aqua.Tape.held_turn/2`),
  # whose fence is asked again where the publication commits
  # (`Aqua.Tape.hold/2`). A call no open turn answers for, one whose turn
  # ended, was superseded or is not found, or a chain with no turn,
  # writes nothing: only a call at the door, the person's own, writes with
  # no turn.
  defp turn_hold(ctx, args) do
    case Aqua.Tape.held_turn(ctx, args) do
      {:ok, turn} -> {:ok, fn -> Aqua.Tape.hold(ctx, turn) end}
      {:error, :not_addressable} -> {:error, :not_in_a_turn}
      {:error, :superseded} -> {:error, {:conflict, @turn_moved}}
      {:error, _unread} -> {:error, {:unavailable, "Notes"}}
    end
  end

  # A keep's: a turn's chain, whose lineage the gate stamps with the turn
  # (`Aqua.Loop.Binding`), as a pin's; a reagent's chain, whose lineage
  # names no turn, keeps with no turn's hold.
  defp keep_hold(ctx, %{"turn_id" => turn_id} = args) when is_binary(turn_id),
    do: turn_hold(ctx, args)

  defp keep_hold(_ctx, _args), do: {:ok, nil}

  defp pinned_in_turn({:error, {:conflict, _}}), do: {:error, {:conflict, @page_moved}}
  defp pinned_in_turn(answered), do: written_in_turn(answered)

  # A write whose turn lost its fence, or ended, before it committed.
  defp written_in_turn({:error, {:declined, :superseded}}), do: {:error, {:conflict, @turn_moved}}

  defp written_in_turn({:error, {:declined, :not_open}}),
    do: {:error, {:conflict, "The turn ended while this was being written; nothing was written."}}

  defp written_in_turn(answered), do: answered

  # Where a note was kept from. In a chain the registry stamps the
  # thread, and a reagent run's root execution, onto the call as host-only
  # keys (the gate's lineage), and those are the only
  # provenance read there — a value the model put under `thread` or
  # `execution` is ignored, never recorded. At the door a person says what
  # they choose to.
  # What a turn writes — a kept note or the pinned page — is kept by Aqua; a note a reagent's chain keeps,
  # whose lineage names no turn, by the person it runs for.
  defp provenance(args, %Context{plane: :guest}) do
    [thread: args["thread_id"], execution: args["root_execution_id"]] ++
      if(args["action"] == "pin" or is_binary(args["turn_id"]),
        do: [kept_by: Prima.Author.agent()],
        else: []
      )
  end

  defp provenance(args, _ctx) do
    [thread: args["thread"], execution: args["execution"]]
  end
end
