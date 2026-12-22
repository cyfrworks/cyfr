# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.WorkspaceSettleRosterTest do
  @moduledoc """
  Every public function of every module under `apps/arca/lib` and
  `apps/cyfr/lib` that writes, bulk-writes or deletes a turn, a message, a
  thread or a permission question, the rows a workspace thread's one rule reads
  (`Arca.TurnStorage`'s "Workspace threads"), runs the one settle in its
  own transaction, or is rostered below by why what it writes moves no
  room's state. The writers are found by what they write, never by the
  file they sit in, from each module's syntax tree:

    * a **write** is a call of a write of a repo (`insert`, `insert!`,
      `insert_all`, `update`, `update!`, `update_all`, `delete`,
      `delete!`, `delete_all`, `insert_or_update`, `insert_or_update!`),
      or of a function of its own module that makes one; what it writes
      is its first argument (a call's every argument for a function of its
      own module), or what is piped into it, followed through the
      function's own bindings, the first argument of each call it is
      built by, and the functions of its own module that build a query;
      an argument the function was handed is read as its whole body;
    * a **writer** is a function with a write of `Arca.Schemas.Turn`,
      `Message`, `Thread` or `Question`, or of the table `turns`,
      `messages`, `threads` or `questions`, or a call of `Arca.ThreadStorage.insert_message!/4`, or a
      call of a writer of its own module, or of an in-transaction writer
      (a name ending in `!`) of another;
    * a **settler** is a function that calls `settle_work!/2`,
      `settled!/2` or `ended_work!/5`, directly or through a function of
      its own module, or of another, that does.

  A new public writer fails until it settles or is rostered; a rostered
  one that no longer writes, or no longer settles, fails too. A function
  that writes one of the four while it names another is rostered here
  too, by what it writes. An exemption holds whatever attributes its
  function is handed: each says why none of them is a column the rule
  reads.
  """

  use ExUnit.Case, async: true

  @apps Path.expand("../../..", __DIR__)
  @trees ~w(arca/lib cyfr/lib)

  @writes ~w(insert insert! insert_all update update! update_all delete delete! delete_all
             insert_or_update insert_or_update!)a
  @schemas ~w(Turn Message Thread Question)a
  @tables ~w(turns messages threads questions)
  @settles ~w(settle_work! settled! ended_work!)a

  # The public writers that run the one settle in their own transaction.
  @settling MapSet.new([
              {"Arca.Cards", "put/3"},
              {"Arca.Cards", "send/3"},
              {"Arca.Execution", "end_descendants!/2"},
              {"Arca.Execution", "end_turn_runs!/2"},
              {"Arca.Execution", "mark_failed_if_running/4"},
              {"Arca.Execution", "record_end/6"},
              {"Arca.Execution", "settle_descendants!/2"},
              {"Arca.Questions", "admit/2"},
              {"Arca.Questions", "answer/5"},
              {"Arca.Questions", "close_run!/2"},
              {"Arca.Questions", "put_standing/3"},
              {"Arca.SecurityTransitions", "restore/2"},
              {"Arca.ThreadStorage", "append/3"},
              {"Arca.ThreadStorage", "delete/4"},
              {"Arca.ThreadStorage", "update/3"},
              {"Arca.ThreadStorage", "update_message/3"},
              {"Arca.TurnStorage", "accept_message/3"},
              {"Arca.TurnStorage", "append_turn_row/3"},
              {"Arca.TurnStorage", "cancel_open!/4"},
              {"Arca.TurnStorage", "card_moved!/2"},
              {"Arca.TurnStorage", "end_call/4"},
              {"Arca.TurnStorage", "end_questions/3"},
              {"Arca.TurnStorage", "finish/4"},
              {"Arca.TurnStorage", "nudge/3"},
              {"Arca.TurnStorage", "open_workspace/2"},
              {"Arca.TurnStorage", "pause_recovered/3"},
              {"Arca.TurnStorage", "pause_uncertain/3"},
              {"Arca.TurnStorage", "refuse_opening/4"},
              {"Arca.TurnStorage", "report_workspace/4"},
              {"Arca.TurnStorage", "restored!/1"},
              {"Arca.TurnStorage", "resume/3"},
              {"Arca.TurnStorage", "settle_state!/2"},
              {"Arca.TurnStorage", "skip_steps/4"},
              {"Arca.TurnStorage", "start/3"},
              {"Arca.TurnStorage", "stop_work/3"},
              {"Arca.TurnStorage", "takeover/3"}
            ])

  @shared "a shared or pair thread's, which is no athanor's: no room's"

  # The public writers whose writes move no room's state, each with why.
  @exempt %{
    {"Arca.Cards", "carried!/4"} =>
      "a card batch a delivered row carries: an in-transaction helper of the acceptance, which settles",
    {"Arca.Cards", "forget!/2"} =>
      "the cards of threads a deletion removes: an in-transaction helper of the deletion, which settles",
    {"Arca.Cards", "settle!/3"} =>
      "a card's own rows: an in-transaction helper of a card's put and send, which settle",
    {"Arca.Cards", "settle_daily!/1"} => "a daily thread's cards: a daily thread has no state",
    {"Arca.Execution", "delete_ids/3"} =>
      "ended runs deleted with their questions, which each run's end closed: none still waits",
    {"Arca.FrameState", "put/4"} =>
      "a frame's state rows, found by their thread: no turn, row or thread",
    {"Arca.FrameState", "read/4"} =>
      "a frame's state rows, found by their thread: no turn, row or thread",
    {"Arca.FrameState", "sent!/2"} =>
      "a frame's state rows, found by their thread: no turn, row or thread",
    {"Arca.Outbox", "prune/3"} =>
      "outbox records deleted, their thread read to keep one it still owes: no turn, row or thread",
    {"Arca.Questions", "close_turn!/2"} =>
      "a turn's step questions closed: an in-transaction helper of the turn's end, which settles",
    {"Arca.Questions", "purge_runs!/2"} =>
      "the questions of runs a purge removes: an in-transaction helper of `Arca.Execution.delete_ids/3`",
    {"Arca.Questions", "purge_turns!/2"} =>
      "the questions of turns a deletion removes: an in-transaction helper of the deletion, which settles",
    {"Arca.SecurityTransitions", "deny_user/3"} =>
      "a person's seats in shared threads: " <> @shared,
    {"Arca.SecurityTransitions", "remove_user/3"} =>
      "a person's seats in shared threads: " <> @shared,
    {"Arca.SharedMessages", "append/3"} => @shared,
    {"Arca.SharedMessages", "insert!/3"} => @shared,
    {"Arca.SharedThreadMembers", "leave/4"} =>
      "a person's leave, which closes the thread when it was the last seat: " <> @shared,
    {"Arca.SharedThreadMembers", "seat!/4"} => @shared,
    {"Arca.SharedThreads", "closed!/1"} => @shared,
    {"Arca.SharedThreads", "create/2"} => @shared,
    {"Arca.SharedThreads", "pair/3"} => @shared,
    {"Arca.SharedThreads", "place_starter_page/4"} => @shared,
    {"Arca.SharedThreads", "rename/4"} => @shared,
    {"Arca.SharedThreads", "set_page/5"} => @shared,
    {"Arca.Shares", "create/3"} => "a share's line posted in a shared thread: " <> @shared,
    {"Arca.Shares", "set_audience/5"} => "a share's line posted in a shared thread: " <> @shared,
    {"Arca.ThreadArrangements", "put/4"} => "a thread's arrangement: no column the rule reads",
    {"Arca.ThreadStorage", "archive/2"} =>
      "a thread's archive mark, which asks the rule and writes none of what it reads",
    {"Arca.ThreadStorage", "archive_idle/2"} =>
      "a thread's archive mark, which asks the rule and writes none of what it reads",
    {"Arca.ThreadStorage", "unarchive!/2"} => "a thread's archive mark: no column the rule reads",
    {"Arca.ThreadStorage", "claim/4"} => "a thread's holder: no column the rule reads",
    {"Arca.ThreadStorage", "release/3"} => "a thread's holder: no column the rule reads",
    {"Arca.ThreadStorage", "release_all!/3"} => "a thread's holder: no column the rule reads",
    {"Arca.ThreadStorage", "take_claim!/3"} => "a thread's holder: no column the rule reads",
    {"Arca.ThreadStorage", "clear_sessions/2"} =>
      "a thread's brain session: no column the rule reads",
    {"Arca.ThreadStorage", "forget_sessions/2"} =>
      "a thread's brain session: no column the rule reads",
    {"Arca.ThreadStorage", "start_afresh/3"} =>
      "a thread's brain session: no column the rule reads",
    {"Arca.ThreadStorage", "crew_thread/3"} =>
      "a crew member's thread made, with no turn: nothing of it is read until a turn is",
    {"Arca.ThreadStorage", "daily/2"} => "a daily thread made: a daily thread has no state",
    {"Arca.ThreadStorage", "insert_thread!/2"} =>
      "a thread made, with no turn or row whatever its attributes: nothing of it is read until one is",
    {"Arca.ThreadStorage", "insert_message!/4"} =>
      "a row inserted inside its caller's transaction: every public caller is rostered here",
    {"Arca.ThreadStorage", "mark_read/3"} =>
      "the person's read mark: no turn and no row's kind, sender or status",
    {"Arca.ThreadStorage", "name_workspace/4"} =>
      "a workspace thread's canvas, title and tags: no column the rule reads",
    {"Arca.ThreadStorage", "retire/2"} =>
      "an idle crew thread's retired_at, refused while work remains in it: no turn ends, " <>
        "and the rule reads no retirement",
    {"Arca.ThreadStorage", "tag_workspace/3"} =>
      "a workspace thread's tags, or a thread made with no turn: no column the rule reads",
    {"Arca.TurnStorage", "carry/3"} => "a step carried by a brain's session: no turn's status",
    {"Arca.TurnStorage", "uncarry/3"} => "a step's carry released: no turn's status",
    {"Arca.TurnStorage", "close_step/4"} =>
      "a step closed with its result row, of the turn, whose kind is set here and names no addressee",
    {"Arca.TurnStorage", "commit_events/3"} =>
      "a step's events and the turn's rows, each of the turn, with no status or addressee",
    {"Arca.TurnStorage", "dispatch_step/3"} => "a step dispatched: no turn's status",
    {"Arca.TurnStorage", "put_step/3"} => "a step proposed: no turn's status",
    {"Arca.TurnStorage", "update_step/3"} => "a step's own columns: no turn's status",
    {"Arca.TurnStorage", "mark_step_uncertain/4"} =>
      "a step marked uncertain: the turn's pause, which settles, is its own write",
    {"Arca.TurnStorage", "drain_steer/3"} =>
      "a turn's window moved past its steers: no turn's status",
    {"Arca.TurnStorage", "forget_session/3"} => "a brain's session forgotten: no turn's status",
    {"Arca.TurnStorage", "held!/3"} =>
      "a turn held at its fence inside its caller's transaction: no status",
    {"Arca.TurnStorage", "standing_held!/3"} =>
      "a turn held at its fence under its standing inside its caller's transaction: no status",
    {"Arca.TurnStorage", "hold/3"} => "a turn's fence raised: no status",
    {"Arca.TurnStorage", "supersede/3"} =>
      "a turn's fence raised and its steps cancel-requested: no status",
    {"Arca.TurnStorage", "join_read/3"} => "the threads a turn read: no status",
    {"Arca.TurnStorage", "join_threads/4"} => "the threads a turn read: no status",
    {"Arca.TurnStorage", "next_generation/3"} => "a brain's generation: no turn's status",
    {"Arca.TurnStorage", "pin_program/4"} => "the program a turn's brain runs on: no status",
    {"Arca.TurnStorage", "reconcile_brain/3"} => "a turn's brain pins: no status"
  }

  test "every public writer of a row the rule reads settles, or is rostered by why it need not" do
    {writers, settlers} = scan()
    exempt = MapSet.new(Map.keys(@exempt))
    rostered = MapSet.union(@settling, exempt)

    assert %{
             neither_settling_nor_rostered: Enum.sort(MapSet.difference(writers, rostered)),
             rostered_and_no_writer: Enum.sort(MapSet.difference(rostered, writers)),
             rostered_as_settling_and_settling_nowhere:
               Enum.sort(MapSet.difference(@settling, settlers)),
             rostered_twice: Enum.sort(MapSet.intersection(@settling, exempt))
           } == %{
             neither_settling_nor_rostered: [],
             rostered_and_no_writer: [],
             rostered_as_settling_and_settling_nowhere: [],
             rostered_twice: []
           }
  end

  test "the scan finds a writer by what it writes, wherever it sits" do
    defs =
      defs(
        Code.string_to_quoted!("""
        defmodule Elsewhere do
          def ends(ids), do: updated(from(t in Turn, where: t.id in ^ids), status: "uncertain")
          def names_only(id), do: (thread = Repo.get(Thread, id)) && Repo.insert!(%Share{thread_id: id})
          def renames(thread, attrs), do: thread |> Thread.changeset(attrs) |> Repo.update()
          def settles(ids), do: Arca.TurnStorage.settle_state!(nil, ends(ids))
          defp updated(query, set), do: Repo.update_all(query, set: set)
        end
        """)
      )

    {writers, settlers} = scan(defs ++ for(tree <- @trees, d <- tree_defs(tree), do: d))
    mine = &MapSet.filter(&1, fn {mod, _} -> mod == "Elsewhere" end)

    assert Enum.sort(mine.(writers)) ==
             [{"Elsewhere", "ends/1"}, {"Elsewhere", "renames/2"}, {"Elsewhere", "settles/1"}]

    assert Enum.sort(mine.(settlers)) == [{"Elsewhere", "settles/1"}]
  end

  # ---- the scan ------------------------------------------------------------

  defp scan, do: scan(for tree <- @trees, d <- tree_defs(tree), do: d)

  defp scan(defs) do
    by_mod = Enum.group_by(defs, & &1.mod)
    builders = for d <- defs, names?(d.body), into: MapSet.new(), do: {d.mod, d.name}

    any = grow(defs, by_mod, &repo_write?(&1.body), fn _fun -> false end)

    writers =
      grow(
        defs,
        by_mod,
        &direct_write?(&1, local(any, &1.mod), builders),
        &String.ends_with?(Atom.to_string(&1), "!")
      )

    settlers = grow(defs, by_mod, &direct_settle?(&1.body), fn _fun -> true end)
    public = for d <- defs, d.public, into: MapSet.new(), do: d.key

    {MapSet.intersection(writers, public), MapSet.intersection(settlers, public)}
  end

  defp tree_defs(tree) do
    for file <- Path.wildcard(Path.join([@apps, tree, "**", "*.ex"])),
        d <- file |> File.read!() |> Code.string_to_quoted!() |> expand_aliases() |> defs(),
        do: d
  end

  # A call through an alias is read as a call of the module it names: the
  # file's `alias A.B`, `alias A.B, as: C` and `alias A.{B, C}`, resolved.
  defp expand_aliases(ast) do
    {_, aliases} =
      Macro.prewalk(ast, %{}, fn
        {:alias, _, [target | opts]} = node, acc ->
          {node, Map.merge(acc, aliased(target, List.first(opts) || []))}

        node, acc ->
          {node, acc}
      end)

    Macro.prewalk(ast, fn
      {:__aliases__, meta, [first | rest]} when is_map_key(aliases, first) ->
        {:__aliases__, meta, Map.fetch!(aliases, first) ++ rest}

      node ->
        node
    end)
  end

  defp aliased({:__aliases__, _, parts}, opts) do
    case Keyword.get(opts, :as) do
      {:__aliases__, _, [as]} -> %{as => parts}
      _none -> %{List.last(parts) => parts}
    end
  end

  defp aliased({{:., _, [{:__aliases__, _, base}, :{}]}, _, names}, _opts),
    do: for({:__aliases__, _, parts} <- names, into: %{}, do: {List.last(parts), base ++ parts})

  defp aliased(_target, _opts), do: %{}

  defp defs(ast) do
    {_, acc} =
      Macro.prewalk(ast, {nil, []}, fn
        {:defmodule, _, [{:__aliases__, _, [first | _] = parts} | _]} = node, {_, acc}
        when is_atom(first) ->
          {node, {module_name(parts), acc}}

        {kind, _, [head, body]} = node, {mod, acc} when kind in [:def, :defp] ->
          case name_args(head) do
            {name, args} ->
              d = %{
                key: {mod, "#{name}/#{length(args)}"},
                mod: mod,
                name: name,
                public: kind == :def,
                args: args,
                body: body
              }

              {node, {mod, [d | acc]}}

            nil ->
              {node, {mod, acc}}
          end

        node, acc ->
          {node, acc}
      end)

    acc |> elem(1) |> Enum.uniq_by(&{&1.key, &1.body})
  end

  defp name_args({:when, _, [head | _]}), do: name_args(head)
  defp name_args({name, _, args}) when is_atom(name) and is_list(args), do: {name, args}
  defp name_args({name, _, nil}) when is_atom(name), do: {name, []}
  defp name_args(_), do: nil

  # Grow a property from its seeds through calls of a function that has it:
  # one of the same module by name whatever its arity, or one of another
  # module whose name `remote?` admits.
  defp grow(defs, by_mod, seed?, remote?) do
    known = for d <- defs, seed?.(d), into: MapSet.new(), do: d.key
    grow(defs, by_mod, remote?, known, :start)
  end

  defp grow(defs, by_mod, remote?, known, _) do
    names = for {mod, label} <- known, into: MapSet.new(), do: {mod, fun_name(label)}

    more =
      for d <- defs,
          not MapSet.member?(known, d.key),
          calls?(d, by_mod, names, remote?),
          into: MapSet.new(),
          do: d.key

    if MapSet.size(more) == 0,
      do: known,
      else: grow(defs, by_mod, remote?, MapSet.union(known, more), :more)
  end

  defp fun_name(label), do: label |> String.split("/") |> hd()

  defp module_name(parts), do: Enum.map_join(parts, ".", &Atom.to_string/1)

  defp calls?(d, by_mod, names, remote?) do
    walk(d.body, fn
      {:&, _, [{:/, _, [{name, _, _}, _]}]} when is_atom(name) ->
        MapSet.member?(names, {d.mod, Atom.to_string(name)})

      {{:., _, [{:__aliases__, _, [first | _] = parts}, fun]}, _, _}
      when is_atom(first) and is_atom(fun) ->
        mod = module_name(parts)

        mod != d.mod and Map.has_key?(by_mod, mod) and remote?.(fun) and
          MapSet.member?(names, {mod, Atom.to_string(fun)})

      {name, _, args} when is_atom(name) and is_list(args) ->
        MapSet.member?(names, {d.mod, Atom.to_string(name)})

      _ ->
        false
    end)
  end

  defp local(known, mod), do: for({^mod, label} <- known, into: MapSet.new(), do: fun_name(label))

  defp direct_write?(d, local_any, builders) do
    binds = bindings(d.body)
    params = vars(d.args)
    built? = fn ast -> calls_builder?(ast, d.mod, builders) end

    Enum.any?(write_calls(d.body, local_any), fn {piped, call} ->
      call |> subjects(piped) |> Enum.any?(&subject?(&1, binds, params, d.body, built?))
    end) or remote?(d.body, [:Arca, :ThreadStorage], [:insert_message!])
  end

  defp direct_settle?(body),
    do:
      walk(body, fn
        {name, _, args} when is_atom(name) and is_list(args) -> name in @settles
        _ -> false
      end)

  defp repo_write?(body), do: walk(body, &repo_write_call?/1)

  defp repo_write_call?({{:., _, [{:__aliases__, _, parts}, fun]}, _, _}),
    do: List.last(parts) == :Repo and fun in @writes

  defp repo_write_call?(_), do: false

  defp write_call?(node, local_any) do
    repo_write_call?(node) or
      (match?({name, _, args} when is_atom(name) and is_list(args), node) and
         MapSet.member?(local_any, Atom.to_string(elem(node, 0))))
  end

  # Each write call of a body, with what is piped into it.
  defp write_calls(body, local_any) do
    {_, calls} =
      Macro.prewalk(body, [], fn
        {:|>, _, [left, right]} = node, acc ->
          if write_call?(right, local_any),
            do: {node, [{left, right} | acc]},
            else: {node, acc}

        node, acc ->
          if write_call?(node, local_any), do: {node, [{nil, node} | acc]}, else: {node, acc}
      end)

    calls
  end

  # What a write writes: what is piped into it; else a repo's write's first
  # argument, or every argument of a function of its own module.
  defp subjects({{:., _, _}, _, args}, nil), do: Enum.take(args, 1)
  defp subjects({_name, _, args}, nil), do: args
  defp subjects(_call, piped), do: [piped]

  defp subject?(ast, binds, params, body, built?, seen \\ MapSet.new()) do
    case ast do
      {var, _, context} when is_atom(var) and is_atom(context) ->
        cond do
          MapSet.member?(seen, var) ->
            false

          Map.has_key?(binds, var) ->
            Enum.any?(
              binds[var],
              &subject?(&1, binds, params, body, built?, MapSet.put(seen, var))
            )

          var in params ->
            names?(body)

          true ->
            false
        end

      {:|>, _, [left, _]} ->
        names?(ast) or built?.(ast) or subject?(left, binds, params, body, built?, seen)

      {_call, _, [first | _]} ->
        names?(ast) or built?.(ast) or subject?(first, binds, params, body, built?, seen)

      other ->
        names?(other) or built?.(other)
    end
  end

  defp calls_builder?(ast, mod, builders),
    do:
      walk(ast, fn
        {name, _, args} when is_atom(name) and is_list(args) ->
          MapSet.member?(builders, {mod, name})

        _ ->
          false
      end)

  # The variables a body binds, each to every expression it is bound to.
  defp bindings(body) do
    {_, binds} =
      Macro.prewalk(body, %{}, fn
        {:<-, _, [pattern, expr]} = node, acc ->
          {node, bind(acc, pattern, expr)}

        {:=, _, [left, right]} = node, acc ->
          {node, acc |> bind(left, right) |> bind(right, left)}

        node, acc ->
          {node, acc}
      end)

    binds
  end

  defp bind(acc, pattern, expr),
    do: Enum.reduce(vars(pattern), acc, &Map.update(&2, &1, [expr], fn list -> [expr | list] end))

  defp vars(ast) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        {var, _, context} = node, acc when is_atom(var) and is_atom(context) ->
          {node, [var | acc]}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp names?(ast),
    do:
      walk(ast, fn
        {:__aliases__, _, parts} -> List.last(parts) in @schemas
        table when is_binary(table) -> table in @tables
        _ -> false
      end)

  defp remote?(body, mod, funs),
    do:
      walk(body, fn
        {{:., _, [{:__aliases__, _, ^mod}, fun]}, _, _} -> fun in funs
        _ -> false
      end)

  defp walk(ast, found?) do
    {_, found} = Macro.prewalk(ast, false, fn node, acc -> {node, acc or found?.(node)} end)
    found
  end
end
