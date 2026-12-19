# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.PermissionVocabularyTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Pins the permission vocabulary to one list.

  A scope granted anywhere but missing from `Sanctum.Atoms` degrades
  silently: `safe_to_permission_atom/1` returns the string and
  `context_from_metadata/3` filters it out, so the key loses the scope
  without an error. These assertions turn that silence into a test failure.
  """

  test "a key may hold every permission but the wildcard, and its presets hold only those" do
    keyed = for {scope, _what} <- Sanctum.ApiKey.permissions(), do: scope

    assert Enum.sort(keyed) ==
             Enum.sort(Enum.map(Sanctum.Atoms.person_permissions(), &Atom.to_string/1))

    for {_name, scopes} <- Sanctum.ApiKey.presets(), scope <- scopes do
      assert scope in keyed, "preset scope #{inspect(scope)} is no key permission"
    end
  end

  test "every permission an action annotation gates is a known permission" do
    known = MapSet.new(Sanctum.Atoms.known_permissions())
    gated = annotation_permissions()

    assert MapSet.size(gated) > 0

    for perm <- gated do
      assert perm in known, "gated permission #{inspect(perm)} not in Sanctum.Atoms"
    end
  end

  test "every known permission but the wildcard gates something" do
    gated = MapSet.union(annotation_permissions(), checked_permissions())

    for name <- Sanctum.Atoms.known_permissions() -- ["*"] do
      assert name in gated,
             "#{name} is granted but gates no action annotation and no permission check"
    end
  end

  # What a page says a permission lets a key do is held to the operations,
  # both ways (`faults/2`): every operation a key can call under a
  # permission is spoken for by a line of that permission, and every
  # operation a line names is gated by that line's permission, and by the
  # second one the line says it wants. A gate is the operation's declared
  # permission, or one its own handling clause asks for in code
  # (`asked_in_code/2`).
  describe "what each permission is said to let a key do" do
    test "is held to the operations: none unspoken, none named that the permission does not gate" do
      assert faults(Sanctum.ApiKey.spoken(), operations()) == []
    end

    test "a line that names an operation its permission does not gate is a fault" do
      # `file.read` is declared under the reading permission, as
      # `resource.read` is, but nothing in its handling asks for `admin`.
      mistaken = renamed(Sanctum.ApiKey.spoken(), "admin", "resource.read", "file.read")
      found = faults(mistaken, operations())

      assert Enum.any?(found, &(&1 =~ "file.read" and &1 =~ "admin does not gate")),
             inspect(found)
    end

    test "a line that leaves unsaid the second permission its operations want is a fault" do
      silent =
        for {permission, lines} <- Sanctum.ApiKey.spoken() do
          {permission,
           for line <- lines do
             if permission == "execute" and "execution.logs" in line.operations,
               do: %{line | needs: nil},
               else: line
           end}
        end

      refute silent == Sanctum.ApiKey.spoken()
      found = faults(silent, operations())

      for operation <- ~w(execution.logs execution.cancel execution.retry) do
        assert Enum.any?(found, &(&1 =~ operation and &1 =~ "storage_read")),
               "#{operation}: #{inspect(found)}"
      end
    end

    test "a line that leaves an operation out, or names one that is ungated or a person's alone, is a fault" do
      spoken = Sanctum.ApiKey.spoken()

      dropped =
        for {permission, lines} <- spoken do
          {permission, Enum.map(lines, &%{&1 | operations: &1.operations -- ["system.notify"]})}
        end

      assert Enum.any?(faults(dropped, operations()), &(&1 =~ "system.notify"))

      ungated = renamed(spoken, "admin", "system.notify", "system.status")
      assert Enum.any?(faults(ungated, operations()), &(&1 =~ "system.status"))
    end

    test "every line rests on an operation or on a check in code, and one that wants a second permission says which" do
      labels = Map.new(Sanctum.ApiKey.permissions())
      root = Path.expand("../../../..", __DIR__)

      for {permission, lines} <- Sanctum.ApiKey.spoken() do
        assert lines != [], "#{permission} says nothing of what it lets a key do"

        for line <- lines do
          assert line.line == String.trim(line.line) and line.line != ""
          assert line.operations != [] or is_binary(line.check), inspect(line.line)

          if line.check do
            assert File.read!(Path.join(root, line.check)) =~
                     ~r/(?:require_permission|has_permission\?)\(\s*\w+,\s*:#{permission}\b/,
                   "#{line.check} asks for no #{permission}"
          end

          if line.needs do
            assert line.line =~ "“" <> Map.fetch!(labels, line.needs) <> "”",
                   "#{inspect(line.line)} wants #{line.needs} and does not name it"
          end
        end
      end

      assert Sanctum.ApiKey.lets() ==
               for(
                 {permission, lines} <- Sanctum.ApiKey.spoken(),
                 do: {permission, Enum.map(lines, & &1.line)}
               )
    end
  end

  # `table` (as `Sanctum.ApiKey.spoken/0`) with `from` named as `to` on
  # the lines of `permission`.
  defp renamed(table, permission, from, to) do
    for {name, lines} <- table do
      {name,
       for line <- lines do
         if name == permission,
           do: %{line | operations: Enum.map(line.operations, &if(&1 == from, do: to, else: &1))},
           else: line
       end}
    end
  end

  # Every way `table` says other than what `operations` are gated by, in
  # words; none when it holds.
  #
  #   * An operation a key can call under a permission that no line of
  #     that permission names.
  #   * A line naming what is no operation, or one only a person signed in
  #     can call.
  #   * A line of a permission naming an operation that permission does
  #     not gate: neither declared for it nor asked for in its handling.
  #   * A line that says it wants a second permission naming an operation
  #     that second permission does not gate.
  #   * An operation whose handling asks for another permission than the
  #     one declared, on a line that does not say so, when that other
  #     permission's own lines do not name the operation either.
  defp faults(table, operations) do
    declared =
      Map.new(operations, fn {operation, permission, consent, _provider, _verb} ->
        {operation, {permission, consent}}
      end)

    in_code =
      Map.new(operations, fn {operation, _permission, _consent, provider, verb} ->
        {operation, asked_in_code(provider, verb)}
      end)

    names = fn permission ->
      table
      |> List.keyfind(permission, 0, {permission, []})
      |> elem(1)
      |> Enum.flat_map(& &1.operations)
    end

    gates? = fn permission, operation ->
      match?({^permission, _}, declared[operation]) or
        permission in Map.get(in_code, operation, [])
    end

    unspoken =
      for {permission, _lines} <- table,
          named = names.(permission),
          {operation, ^permission, consent, _provider, _verb} <- operations,
          consent != :interactive,
          operation not in named do
        "#{permission} lets a key call #{operation}, and no line of it says so"
      end

    misnamed =
      for {permission, lines} <- table, line <- lines, operation <- line.operations do
        case declared[operation] do
          nil ->
            ["#{inspect(line.line)} names #{operation}, which is no operation"]

          {_gate, :interactive} ->
            ["#{inspect(line.line)} names #{operation}, which only a person signed in can call"]

          {gate, _consent} ->
            others = Enum.uniq([gate | in_code[operation]]) -- [permission, line.needs]

            [
              if(not gates?.(permission, operation),
                do: "#{inspect(line.line)} names #{operation}, which #{permission} does not gate"
              ),
              if(line.needs && not gates?.(line.needs, operation),
                do:
                  "#{inspect(line.line)} says #{operation} wants #{line.needs}, which does not gate it"
              )
              | for other <- others, operation not in names.(other) do
                  "#{inspect(line.line)} names #{operation}, which wants #{other} too, and neither it nor a line of #{other} says so"
                end
            ]
        end
      end

    unspoken ++ (misnamed |> List.flatten() |> Enum.reject(&is_nil/1))
  end

  # The permissions the handling of `provider`'s action `verb` asks for in
  # code: those named at a `require_permission`, `has_permission?` or
  # `authorize` call in the clauses of the provider's own source that take
  # that action (a map pattern holding `"action" => verb`), and in the
  # module's own functions those clauses call. A check further down, in
  # another module, is not seen here.
  defp asked_in_code(provider, verb) do
    {clauses, locals} = provider_source(provider)

    bodies = for {^verb, body} <- clauses, do: body

    called =
      for body <- bodies,
          name <- local_calls(body),
          helper <- Map.get(locals, name, []),
          do: helper

    (bodies ++ called) |> Enum.flat_map(&permission_checks/1) |> Enum.uniq()
  end

  # A provider's source read once: its clauses by the action each takes,
  # and its functions' bodies by name.
  defp provider_source(provider) do
    case Process.get({:provider_source, provider}) do
      nil ->
        root = Path.expand("../../../..", __DIR__)

        [_, relative] =
          Regex.run(~r{(apps/.+)\z}, to_string(provider.module_info(:compile)[:source]))

        ast = root |> Path.join(relative) |> File.read!() |> Code.string_to_quoted!()

        {_, definitions} =
          Macro.prewalk(ast, [], fn
            {kind, _, [head, body]} = node, acc when kind in [:def, :defp] ->
              {name, args} = head_of(head)
              {node, [{name, args, body} | acc]}

            node, acc ->
              {node, acc}
          end)

        clauses =
          for {_name, args, body} <- definitions, verb <- actions_taken(args), do: {verb, body}

        locals = Enum.group_by(definitions, &elem(&1, 0), &elem(&1, 2))
        Process.put({:provider_source, provider}, {clauses, locals})
        {clauses, locals}

      read ->
        read
    end
  end

  defp head_of({:when, _, [head | _guards]}), do: head_of(head)
  defp head_of({name, _, args}) when is_atom(name), do: {name, args || []}

  # The actions a clause's arguments take: each `"action" => "<verb>"` of
  # a map pattern among them.
  defp actions_taken(args) do
    {_, verbs} =
      Macro.prewalk(args, [], fn
        {"action", verb} = node, acc when is_binary(verb) -> {node, [verb | acc]}
        node, acc -> {node, acc}
      end)

    verbs
  end

  defp local_calls(body) do
    {_, names} =
      Macro.prewalk(body, [], fn
        {name, _, args} = node, acc when is_atom(name) and is_list(args) -> {node, [name | acc]}
        node, acc -> {node, acc}
      end)

    Enum.uniq(names)
  end

  @checks [:require_permission, :has_permission?, :authorize]

  defp permission_checks(body) do
    {_, found} =
      Macro.prewalk(body, [], fn
        {{:., _, [_module, check]}, _, [_ctx, permission | _]} = node, acc
        when check in @checks and is_atom(permission) ->
          {node, [Atom.to_string(permission) | acc]}

        {check, _, [_ctx, permission | _]} = node, acc
        when check in @checks and is_atom(permission) ->
          {node, [Atom.to_string(permission) | acc]}

        node, acc ->
          {node, acc}
      end)

    found
  end

  # Every operation the providers declare a permission for: its name, the
  # permission, who may call it, and the provider and action that take it.
  defp operations do
    for module <- Application.fetch_env!(:sanctum, :tool_providers),
        Code.ensure_loaded?(module),
        tool <- module.tools(),
        {verb, annotation} <- get_in(tool, [Access.key(:annotations, %{}), :actions]) || %{},
        permission = Map.get(annotation, :permission),
        not is_nil(permission) do
      {"#{tool.name}.#{verb}", Atom.to_string(permission), Map.get(annotation, :consent), module,
       to_string(verb)}
    end
  end

  defp annotation_permissions do
    for module <- Application.fetch_env!(:sanctum, :tool_providers),
        Code.ensure_loaded?(module),
        tool <- module.tools(),
        {_verb, annotation} <- get_in(tool, [Access.key(:annotations, %{}), :actions]) || %{},
        perm = Map.get(annotation, :permission),
        not is_nil(perm),
        into: MapSet.new() do
      Atom.to_string(perm)
    end
  end

  # The permissions named literally at a `require_permission`,
  # `has_permission?` or `authorize` call anywhere in the umbrella's code.
  defp checked_permissions do
    root = Path.expand("../../../..", __DIR__)

    for lib <- Prima.Test.SourceTree.app_libs(root),
        file <- Prima.Test.SourceTree.files!(Path.join([root, lib, "**/*.ex"])),
        [_, perm] <-
          Regex.scan(
            ~r/(?:require_permission|has_permission\?|authorize)\(\s*\w+,\s*:(\w+)/,
            File.read!(file)
          ),
        into: MapSet.new() do
      perm
    end
  end
end
