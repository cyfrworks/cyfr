# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.WorkspaceSettleRosterTest do
  @moduledoc """
  Every public function of the storage modules that writes, moves or
  deletes a turn's or a message's row, the rows a workspace thread's one
  rule reads (`Arca.TurnStorage`'s "Workspace threads"), runs the one
  settle in its own transaction, or is rostered below by why what it
  writes moves no room's state. The scan reads each module's syntax tree,
  as `Arca.OneFenceTest` does:

    * a **writer** is a function whose body names `Turn` or `Message` and
      calls a write of `Arca.Repo` (`insert`, `insert!`, `insert_all`,
      `update`, `update!`, `update_all`, `delete`, `delete!`,
      `delete_all`), or calls a writer of its own module or
      `Arca.ThreadStorage.insert_message!`;
    * a **settler** is a function that calls `settle_work!/2`,
      `settled!/2`, `ended_work!/5` or `Arca.TurnStorage.settle_state!/2`,
      directly or through a function of its own module that does.

  A new public writer fails until it settles or is rostered; a rostered
  one that no longer writes, or no longer settles, fails too.
  """

  use ExUnit.Case, async: true

  @lib Path.expand("../../lib/arca", __DIR__)
  @files ~w(turn_storage.ex thread_storage.ex cards.ex)

  @writes ~w(insert insert! insert_all update update! update_all delete delete! delete_all)a
  @settles ~w(settle_work! settled! ended_work!)a

  # The public writers that run the one settle in their own transaction.
  @settling MapSet.new([
              {"cards.ex", "put/3"},
              {"cards.ex", "send/3"},
              {"thread_storage.ex", "append/3"},
              {"thread_storage.ex", "delete/3"},
              {"thread_storage.ex", "update_message/3"},
              {"turn_storage.ex", "accept_message/3"},
              {"turn_storage.ex", "cancel_open!/4"},
              {"turn_storage.ex", "end_call/4"},
              {"turn_storage.ex", "finish/4"},
              {"turn_storage.ex", "nudge/3"},
              {"turn_storage.ex", "open_workspace/2"},
              {"turn_storage.ex", "pause_recovered/3"},
              {"turn_storage.ex", "pause_uncertain/3"},
              {"turn_storage.ex", "refuse_opening/4"},
              {"turn_storage.ex", "report_workspace/4"},
              {"turn_storage.ex", "resume/3"},
              {"turn_storage.ex", "skip_steps/4"},
              {"turn_storage.ex", "start/3"},
              {"turn_storage.ex", "stop_work/3"},
              {"turn_storage.ex", "takeover/3"}
            ])

  # The public writers whose rows move no room's state, each with why.
  @exempt %{
    {"cards.ex", "carried!/4"} =>
      "a card batch a delivered row carries: an in-transaction helper of the acceptance, which settles",
    {"cards.ex", "forget!/2"} =>
      "the cards of threads a deletion removes: an in-transaction helper of the deletion, which settles",
    {"cards.ex", "settle!/3"} =>
      "a card's own rows: an in-transaction helper of a card's put and send, which settle",
    {"cards.ex", "settle_daily!/1"} => "a daily thread's cards: a daily thread has no state",
    {"thread_storage.ex", "insert_message!/4"} =>
      "a row inserted inside its caller's transaction: every public caller is rostered here",
    {"thread_storage.ex", "mark_read/3"} =>
      "the person's read mark: no turn and no row's kind, sender or status",
    {"turn_storage.ex", "append_turn_row/3"} =>
      "a turn's own row under its fence, Aqua's or the server's: no person's line, opening or request",
    {"turn_storage.ex", "carry/3"} => "a step carried by a brain's session: no turn's status",
    {"turn_storage.ex", "uncarry/3"} => "a step's carry released: no turn's status",
    {"turn_storage.ex", "close_step/4"} => "a step closed with its rows: no turn's status",
    {"turn_storage.ex", "commit_events/3"} =>
      "a step's events and the turn's rows: no turn's status, no person's line",
    {"turn_storage.ex", "dispatch_step/3"} => "a step dispatched: no turn's status",
    {"turn_storage.ex", "put_step/3"} => "a step proposed: no turn's status",
    {"turn_storage.ex", "update_step/3"} => "a step's own columns: no turn's status",
    {"turn_storage.ex", "mark_step_uncertain/4"} =>
      "a step marked uncertain: the turn's pause, which settles, is its own write",
    {"turn_storage.ex", "drain_steer/3"} =>
      "a turn's window moved past its steers: no turn's status",
    {"turn_storage.ex", "forget_session/3"} => "a brain's session forgotten: no turn's status",
    {"turn_storage.ex", "held!/3"} =>
      "a turn held at its fence inside its caller's transaction: no status",
    {"turn_storage.ex", "standing_held!/3"} =>
      "a turn held at its fence under its standing inside its caller's transaction: no status",
    {"turn_storage.ex", "hold/3"} => "a turn's fence raised: no status",
    {"turn_storage.ex", "supersede/3"} =>
      "a turn's fence raised and its steps cancel-requested: no status",
    {"turn_storage.ex", "join_read/3"} => "the threads a turn read: no status",
    {"turn_storage.ex", "join_threads/4"} => "the threads a turn read: no status",
    {"turn_storage.ex", "next_generation/3"} => "a brain's generation: no turn's status",
    {"turn_storage.ex", "pin_program/4"} => "the program a turn's brain runs on: no status",
    {"turn_storage.ex", "reconcile_brain/3"} => "a turn's brain pins: no status"
  }

  test "every public writer of a row the rule reads settles, or is rostered by why it need not" do
    {writers, settlers} = scan()
    unsettled = MapSet.difference(writers, settlers)
    rostered = MapSet.union(@settling, MapSet.new(Map.keys(@exempt)))

    assert MapSet.difference(writers, rostered) |> Enum.sort() == [],
           "writers neither settling nor rostered: " <>
             inspect(Enum.sort(MapSet.difference(writers, rostered)), limit: :infinity) <>
             " settling: " <> inspect(Enum.sort(settlers), limit: :infinity)

    assert MapSet.difference(rostered, writers) |> Enum.sort() == [],
           "rostered, and no writer"

    assert MapSet.difference(@settling, settlers) |> Enum.sort() == [],
           "rostered as settling, and settling nowhere"

    assert MapSet.intersection(unsettled, @settling) |> Enum.sort() == []
  end

  # ---- the scan ------------------------------------------------------------

  defp scan do
    defs = for file <- @files, d <- defs(file), do: d
    by_key = Enum.group_by(defs, & &1.key)

    writers = grow(by_key, fn d -> direct_write?(d.body) end)
    settlers = grow(by_key, fn d -> direct_settle?(d.body) end)

    public = for d <- defs, d.public, into: MapSet.new(), do: d.key

    {MapSet.intersection(writers, public), MapSet.intersection(settlers, public)}
  end

  defp defs(file) do
    {:ok, ast} = file |> then(&Path.join(@lib, &1)) |> File.read!() |> Code.string_to_quoted()

    {_, acc} =
      Macro.prewalk(ast, [], fn
        {kind, _, [head, body]} = node, acc when kind in [:def, :defp] ->
          case name_arity(head) do
            {name, arity} ->
              {node,
               [
                 %{
                   key: {file, "#{name}/#{arity}"},
                   file: file,
                   name: name,
                   public: kind == :def,
                   body: body
                 }
                 | acc
               ]}

            nil ->
              {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    acc
  end

  defp name_arity({:when, _, [head | _]}), do: name_arity(head)
  defp name_arity({name, _, args}) when is_atom(name) and is_list(args), do: {name, length(args)}
  defp name_arity({name, _, nil}) when is_atom(name), do: {name, 0}
  defp name_arity(_), do: nil

  # Grow a property from its seeds through calls of a function of the same
  # module, by name whatever its arity.
  defp grow(by_key, seed?) do
    seeds = for {key, ds} <- by_key, Enum.any?(ds, seed?), into: MapSet.new(), do: key
    grow(by_key, seeds, :start)
  end

  defp grow(by_key, known, _) do
    names =
      for {file, label} <- known,
          into: MapSet.new(),
          do: {file, label |> String.split("/") |> hd()}

    more =
      for {key, ds} <- by_key,
          not MapSet.member?(known, key),
          Enum.any?(ds, fn d -> calls_local?(d.body, d.file, names) end),
          into: MapSet.new(),
          do: key

    if MapSet.size(more) == 0, do: known, else: grow(by_key, MapSet.union(known, more), :more)
  end

  defp calls_local?(body, file, names) do
    {_, found} =
      Macro.prewalk(body, false, fn
        {:&, _, [{:/, _, [{name, _, _}, _]}]} = node, acc when is_atom(name) ->
          {node, acc or MapSet.member?(names, {file, Atom.to_string(name)})}

        {name, _, args} = node, acc when is_atom(name) and is_list(args) ->
          {node, acc or MapSet.member?(names, {file, Atom.to_string(name)})}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp direct_write?(body) do
    (names_schema?(body) and remote?(body, [:Arca, :Repo], @writes)) or
      remote?(body, [:Arca, :ThreadStorage], [:insert_message!]) or
      (remote?(body, [:Repo], @writes) and names_schema?(body))
  end

  defp direct_settle?(body) do
    calls_named?(body, @settles) or remote?(body, [:Arca, :TurnStorage], [:settle_state!])
  end

  defp names_schema?(body) do
    {_, found} =
      Macro.prewalk(body, false, fn
        {:__aliases__, _, parts} = node, acc ->
          {node, acc or List.last(parts) in [:Turn, :Message]}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp remote?(body, mod, funs) do
    {_, found} =
      Macro.prewalk(body, false, fn
        {{:., _, [{:__aliases__, _, ^mod}, fun]}, _, _} = node, acc ->
          {node, acc or fun in funs}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp calls_named?(body, names) do
    {_, found} =
      Macro.prewalk(body, false, fn
        {name, _, args} = node, acc when is_atom(name) and is_list(args) ->
          {node, acc or name in names}

        node, acc ->
          {node, acc}
      end)

    found
  end
end
