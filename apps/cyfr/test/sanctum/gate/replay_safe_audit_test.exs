# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.ReplaySafeAuditTest do
  @moduledoc """
  `recovery: :replay_safe` is a reviewed property of a read: the boot
  audit refuses it on any other kind, any other value; the reader answers
  it for a read alone; the set a recovered turn may re-dispatch is what
  the reader answers over the declarations, and that set is the review
  record.
  """

  use ExUnit.Case, async: true

  alias Sanctum.{Annotations, Catalog}

  defmodule Carrier do
    @behaviour Prima.Provider

    def service, do: "carrier"

    def tools do
      alias Prima.Operation

      valid =
        for {action, kind} <- [{"peek", :read}, {"poke", :write}, {"odd", :read}] do
          Operation.new("carrier", action, "Replay probe", [],
            kind: kind,
            planes: [:in_chain],
            answers: [Prima.Arg.new("empty", {:record, []})]
          )
        end

      definition = Operation.tool(valid)

      operations =
        Enum.map(valid, fn op ->
          %{op | recovery: if(op.action == "odd", do: :reconcile, else: :replay_safe)}
        end)

      [
        %{
          definition
          | operations: operations,
            annotations: %{actions: Map.new(operations, &{&1.action, Operation.annotations(&1)})}
        }
      ]
    end

    def handle(_tool, _ctx, _args), do: {:ok, %{}}
  end

  test "the audit refuses replay safety on a write and any value but replay_safe" do
    assert {:error, missing} = Catalog.audit_action_kinds([Carrier])

    assert Enum.map(missing, &{&1.action, &1.reason}) |> Enum.sort() ==
             [
               {"odd", :invalid_operation},
               {"poke", :invalid_operation}
             ]
  end

  test "the reader answers replay_safe for a read and nothing else" do
    [tool] = Carrier.tools()
    assert Annotations.recovery(tool, "peek") == :replay_safe
    assert Annotations.recovery(tool, "poke") == nil
    assert Annotations.recovery(tool, "odd") == nil
    assert Annotations.recovery(tool, "nope") == nil
  end

  # Every `tool.action` the reader answers replay-safe, over `tools`.
  defp replay_safe(tools) do
    for tool <- tools,
        {action, _annotation} <- Annotations.actions_of(tool),
        Annotations.recovery(tool, action) == :replay_safe,
        do: "#{tool.name}.#{action}"
  end

  test "the derived set is the review record" do
    table = for {_name, {_module, tool}} <- Catalog.operations(), do: tool

    assert Enum.sort(replay_safe(table)) == [
             "aqua.skill_get",
             "aqua.skill_list",
             # A wait until a time, held again: it waits out what is left,
             # and changes nothing.
             "aqua.wait",
             # The page in the turn's browser window, read again: what it
             # shows now, and nothing on it pressed; and the person's
             # browser setting, read again.
             "browser.read",
             "browser.status",
             # A thread's cards as one snapshot answers them, read again.
             "card.read",
             # Who is in the crew, read again, changes nothing.
             "crew.list",
             "entry.inspect",
             "entry.list",
             # The four declared resource reads: a resource read is always
             # replay-safe (`Prima.Operation.validate!/1`).
             "entry.read_resource",
             "execution.read_resource",
             "notes.list",
             "notes.read",
             "notes.search",
             # A turn's programs, and what its session printed past an
             # offset, read again: what stands now, and nothing moved.
             "program.list",
             "program.read",
             "program.wait",
             "resource.read",
             "session.read_resource",
             # An entry's own source, read: re-reading it after an unknown
             # outcome tells the model what is there now, and changes nothing.
             "source.grep",
             "source.read",
             "source.tree",
             # Past posts of the athanor's own threads, searched or read
             # again: a repeat joins the same threads and answers the posts
             # as they stand now, a deleted thread's not at all.
             "thread.events",
             "thread.search",
             # A shared thread the person sits in, read or searched again:
             # what it says now, and no read mark moved; a thread's state, read again: the
             # keys as they stand now.
             "threads.list",
             "threads.read",
             "threads.search",
             "threads.state",
             "workspace.list"
           ]

    assert replay_safe(Carrier.tools()) == ["carrier.peek"]
    assert Aqua.Ops.replay_safe?("notes", "read")
    refute Aqua.Ops.replay_safe?("notes", "keep")
    refute Aqua.Ops.replay_safe?("http", "get")
  end
end
