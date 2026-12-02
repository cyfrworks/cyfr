# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.TelemetryInstance do
  @moduledoc """
  The source rule that every event a CYFR's consumers hear names its CYFR:
  each `:telemetry.execute` call that may emit one of the given events
  passes metadata that carries `:instance` (`Cyfr.TelemetryCatalogTest`).
  `Cyfr.TelemetryBridge` drops an event that names none, so an emitter
  that leaves it out reaches no one.

  A call may emit one of the events when its event is a literal list among
  them, a family whose prefix one of them starts with, or a module
  attribute, or a map of them in one, naming one; an event read from
  anything else is held when the file's code spells one of the events.

  Metadata carries `:instance` when the rule can read it to: a map
  literal with the key (or an update of one that has it), `Map.put/3` of
  the key, `Map.merge/2` of a side that carries it, `Map.take/2` with the
  key in its literal list, a pipe into one of these, a variable every
  assignment of which in the clause carries it or that the clause's head
  matches with the key, a parameter every local call passes metadata that
  carries it in, or a local function each clause of which answers such
  metadata last. Anything else is a violation: the rule names the
  file and line, and the emitter is written in a form it reads.
  """

  # How many variables, parameters and local functions the rule follows
  # from one call's metadata before it gives up.
  @depth 4

  @doc """
  Every call of `ast`, quoted from `path`, that may emit one of `events`
  with metadata the rule cannot read to carry `:instance`, as
  `"path:line"`.
  """
  @spec violations(Macro.t(), String.t(), [[atom()]]) :: [String.t()]
  def violations(ast, path, events) when is_binary(path) and is_list(events) do
    file = %{
      attrs: attrs(ast),
      clauses: clauses(ast),
      spelled: spelled?(ast, events)
    }

    found =
      for {_head, body} = clause <- file.clauses,
          {event, metadata, line} <- emissions(body),
          held?(names(event, file), file, events),
          not carries?(metadata, clause, file, @depth),
          do: "#{path}:#{line}"

    Enum.sort(found)
  end

  # ---------------------------------------------------------------------------
  # The file

  defp clauses(ast) do
    {_ast, clauses} =
      Macro.prewalk(ast, [], fn
        {kind, _, [head, [{:do, body} | _]]} = node, acc when kind in [:def, :defp] ->
          {node, [{head, body} | acc]}

        node, acc ->
          {node, acc}
      end)

    clauses
  end

  defp attrs(ast) do
    {_ast, attrs} =
      Macro.prewalk(ast, %{}, fn
        {:@, _, [{name, _, [value]}]} = node, acc when is_atom(name) ->
          {node, Map.put_new(acc, name, value)}

        node, acc ->
          {node, acc}
      end)

    attrs
  end

  defp spelled?(ast, events) do
    {_ast, found} =
      Macro.prewalk(ast, false, fn
        list, acc when is_list(list) -> {list, acc or list in events}
        node, acc -> {node, acc}
      end)

    found
  end

  defp emissions(body) do
    {_ast, calls} =
      Macro.prewalk(body, [], fn
        {{:., _, [:telemetry, :execute]}, meta, [event, _measurements, metadata]} = node, acc ->
          {node, [{event, metadata, meta[:line]} | acc]}

        node, acc ->
          {node, acc}
      end)

    calls
  end

  # ---------------------------------------------------------------------------
  # The events a call names: event lists, `{:family, prefix}`, `:unknown`

  defp names(event, _file) when is_list(event) do
    if Enum.all?(event, &is_atom/1),
      do: [event],
      else: [{:family, Enum.take_while(event, &is_atom/1)}]
  end

  defp names({:@, _, [{name, _, _}]}, file), do: values(Map.get(file.attrs, name), file)

  defp names({{:., _, [{:__aliases__, _, [:Map]}, fun]}, _, [map | _]}, file)
       when fun in [:fetch!, :get],
       do: values(map, file)

  defp names({{:., _, [map, key]}, _, []}, file) when is_atom(key), do: values(map, file)
  defp names(_event, _file), do: [:unknown]

  defp values({:@, _, _} = attr, file), do: names(attr, file)
  defp values({:%{}, _, pairs}, file), do: Enum.flat_map(pairs, fn {_k, v} -> names(v, file) end)
  defp values(list, file) when is_list(list), do: names(list, file)
  defp values(_other, _file), do: [:unknown]

  defp held?(names, file, events) do
    Enum.any?(names, fn
      {:family, prefix} -> Enum.any?(events, &List.starts_with?(&1, prefix))
      :unknown -> file.spelled
      event -> event in events
    end)
  end

  # ---------------------------------------------------------------------------
  # Whether metadata, read in its clause, carries `:instance`

  defp carries?(_metadata, _clause, _file, 0), do: false

  defp carries?({:%{}, _, [{:|, _, [base, pairs]}]}, clause, file, depth),
    do: Keyword.has_key?(pairs, :instance) or carries?(base, clause, file, depth)

  defp carries?({:%{}, _, pairs}, _clause, _file, _depth), do: Keyword.has_key?(pairs, :instance)

  defp carries?({:|>, _, [left, {fun, meta, args}]}, clause, file, depth),
    do: carries?({fun, meta, [left | args || []]}, clause, file, depth)

  defp carries?(
         {{:., _, [{:__aliases__, _, [:Map]}, :put]}, _, [map, key, _]},
         clause,
         file,
         depth
       ),
       do: key == :instance or carries?(map, clause, file, depth)

  defp carries?({{:., _, [{:__aliases__, _, [:Map]}, :merge]}, _, [a, b]}, clause, file, depth),
    do: carries?(a, clause, file, depth) or carries?(b, clause, file, depth)

  defp carries?({{:., _, [{:__aliases__, _, [:Map]}, :take]}, _, [_map, keys]}, _c, _f, _d),
    do: is_list(keys) and :instance in keys

  defp carries?({var, _, context}, {head, body} = clause, file, depth)
       when is_atom(var) and is_atom(context) do
    case assignments(body, var) do
      [] -> matched?(head, var) or passed?(head, var, file, depth - 1)
      values -> Enum.all?(values, &carries?(&1, clause, file, depth - 1))
    end
  end

  defp carries?({fun, _, args}, _clause, file, depth) when is_atom(fun) and is_list(args) do
    case for({head, _} = clause <- file.clauses, defines?(head, fun, length(args)), do: clause) do
      [] -> false
      own -> Enum.all?(own, fn {_, body} = c -> carries?(last(body), c, file, depth - 1) end)
    end
  end

  defp carries?(_metadata, _clause, _file, _depth), do: false

  defp last({:__block__, _, exprs}), do: List.last(exprs)
  defp last(expr), do: expr

  defp assignments(body, var) do
    {_ast, values} =
      Macro.prewalk(body, [], fn
        {:=, _, [{^var, _, context}, value]} = node, acc when is_atom(context) ->
          {node, [value | acc]}

        node, acc ->
          {node, acc}
      end)

    values
  end

  # A head that matches `var` against a map with an `instance` key.
  defp matched?(head, var) do
    {_ast, found} =
      Macro.prewalk(head, false, fn
        {:=, _, [{:%{}, _, pairs}, {^var, _, _}]} = node, acc ->
          {node, acc or Keyword.has_key?(pairs, :instance)}

        {:=, _, [{^var, _, _}, {:%{}, _, pairs}]} = node, acc ->
          {node, acc or Keyword.has_key?(pairs, :instance)}

        node, acc ->
          {node, acc}
      end)

    found
  end

  # A parameter of the clause's function that every local call of it
  # passes metadata carrying `:instance` in.
  defp passed?(head, var, file, depth) do
    {fun, params} = call(head)
    arity = length(params)

    case Enum.find_index(params, &match?({^var, _, context} when is_atom(context), &1)) do
      nil ->
        false

      index ->
        sites =
          for {_head, body} = clause <- file.clauses,
              arg <- local_args(body, fun, arity, index),
              do: {arg, clause}

        sites != [] and
          Enum.all?(sites, fn {arg, clause} -> carries?(arg, clause, file, depth) end)
    end
  end

  defp defines?(head, fun, arity) do
    {name, params} = call(head)
    name == fun and length(params) == arity
  end

  defp call({:when, _, [call | _]}), do: call(call)
  defp call({fun, _, params}), do: {fun, params || []}

  defp local_args(body, fun, arity, index) do
    {_ast, args} =
      Macro.prewalk(body, [], fn
        {^fun, _, args} = node, acc when is_list(args) and length(args) == arity ->
          {node, [Enum.at(args, index) | acc]}

        node, acc ->
          {node, acc}
      end)

    args
  end
end
