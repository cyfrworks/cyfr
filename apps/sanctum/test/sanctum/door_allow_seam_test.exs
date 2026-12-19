# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.DoorAllowSeamTest do
  @moduledoc """
  Every allow of an account is written by `Arca.Doors.allow_unless_denied/3`,
  which refuses one while a deny names the account or its person. An
  Unblock rests on it: the allow it finds beside an older door's deny of a
  person is the one their block left, and goes with that deny
  (`Sanctum.Door.Store.remove/4`).

  Read from every source of `apps/*/lib`: the door's rows are named by
  `Arca.Doors` and their schema alone, `Arca.Doors` writes them in the
  functions named here, `Sanctum.Door.Store` alone calls those, and its
  `allow/5`, which turns a deny into an allow, is called for the switch
  (`"wildcard"`) alone. A road that lets someone in any other way fails
  here.

  What it cannot see: a call through `apply/3` or through a module held in
  a variable, and raw SQL that spells the table in pieces.
  """
  use ExUnit.Case, async: true

  alias Prima.Test.SourceTree

  @root Path.expand("../../../..", __DIR__)
  @doors "apps/arca/lib/arca/doors.ex"
  @schema "apps/arca/lib/arca/schemas/server_allowlist_entry.ex"
  @store "apps/sanctum/lib/sanctum/door/store.ex"
  @provider "apps/sanctum/lib/sanctum/providers/door.ex"
  @repo_writes [:insert, :insert!, :insert_all, :insert_or_update, :insert_or_update!] ++
                 [:update, :update!, :update_all, :query, :query!]

  defp sources do
    for lib <- SourceTree.app_libs(@root),
        path <- SourceTree.files!(Path.join([@root, lib, "**/*.ex"])),
        do: {Path.relative_to(path, @root), SourceTree.quoted(path)}
  end

  # Every `Module.function` of `ast` with its arguments, by the last part
  # of the module's name: a call's, and a capture's, whose arguments are
  # none.
  defp remotes(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {{:., _, [{:__aliases__, _, parts}, fun]}, _, args} = node, acc ->
          {node, [{List.last(parts), fun, args} | acc]}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp names_rows?(ast) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        {:__aliases__, _, parts} = node, acc -> {node, acc or :ServerAllowlistEntry in parts}
        text, acc when is_binary(text) -> {text, acc or table?(text)}
        node, acc -> {node, acc}
      end)

    found?
  end

  # The table in a statement, not a moduledoc that speaks of it.
  defp table?(text),
    do: text == "server_allowlist" or text =~ ~r/(INTO|UPDATE|FROM)\s+"?server_allowlist/i

  test "the door's rows are named by Arca.Doors and their schema alone" do
    naming = for {path, ast} <- sources(), names_rows?(ast), do: path
    assert Enum.sort(naming) == Enum.sort([@doors, @schema])
  end

  test "Arca.Doors writes an entry in three functions, and Sanctum.Door.Store alone calls them" do
    ast = SourceTree.quoted(Path.join(@root, @doors))

    {_ast, writing} =
      Macro.prewalk(ast, MapSet.new(), fn
        {kind, _, [head, _body]} = node, acc when kind in [:def, :defp] ->
          writes? =
            Enum.any?(remotes(node), fn {mod, fun, _} -> mod == :Repo and fun in @repo_writes end)

          {node, if(writes?, do: MapSet.put(acc, name(head)), else: acc)}

        node, acc ->
          {node, acc}
      end)

    assert writing == MapSet.new([:insert, :update, :allow_unless_denied])

    calling =
      for {path, ast} <- sources(),
          {:Doors, fun, _args} <- remotes(ast),
          fun in [:own_allow | MapSet.to_list(writing)],
          uniq: true,
          do: path

    assert calling == [@store]
  end

  test "Sanctum.Door.Store.allow/5 is called for the switch alone" do
    calls =
      for {path, ast} <- sources(), {:Store, :allow, args} <- remotes(ast), do: {path, args}

    assert [{@provider, [_instance, "wildcard", "*" | _]}] = calls
  end

  defp name({:when, _, [head | _]}), do: name(head)
  defp name({fun, _, _}), do: fun
end
