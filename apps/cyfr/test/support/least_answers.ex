# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.LeastAnswers do
  @moduledoc """
  A provider's tools answering their least answer
  (`Prima.Operation.example_answer/3`'s `:least`), so a test shows what a
  reader of a completed write does with an answer that carries only what
  its declaration requires. During `serve/3` the provider's tools keep
  their declarations and their names, and every call of them is
  answered that entry: the one `entries` names for `"tool.action"`, or
  the action's first. An entry that is a function answers the call
  itself, from its arguments. The configured provider is back when the block
  returns, and when its caller is killed inside it: the restore, the
  configured catalog's load, is registered with the test before anything
  is planted. A test that serves it runs `async: false`, as every test
  that plants a provider does (`Sanctum.Catalog.with_providers/3`).
  """

  @behaviour Prima.Provider

  # What the block serves, read by the gate's handler process too.
  @served {__MODULE__, :served}

  @doc "Runs `fun` with `provider`'s tools answering their least answers."
  @spec serve(module(), %{optional(String.t()) => String.t() | (map() -> term())}, (-> result)) ::
          result
        when result: term()
  def serve(provider, entries \\ %{}, fun) when is_map(entries) and is_function(fun, 0) do
    # A killed caller runs no `after` of `with_providers/3`.
    ExUnit.Callbacks.on_exit(fn -> Sanctum.Catalog.load!() end)

    Prima.Test.Env.with_persistent_term(@served, {provider, entries}, fn ->
      Sanctum.Catalog.with_providers([__MODULE__], [replacing: [provider]], fun)
    end)
  end

  @impl true
  def service, do: served_provider().service()

  @impl true
  def tools, do: served_provider().tools()

  @impl true
  def context_kind, do: Prima.Provider.context_kind(served_provider())

  @impl true
  def streams, do: delegated(:streams, [])

  @impl true
  def resources, do: delegated(:resources, [])

  @impl true
  def resource_templates, do: delegated(:resource_templates, [])

  defp delegated(callback, none) do
    provider = served_provider()
    if function_exported?(provider, callback, 0), do: apply(provider, callback, []), else: none
  end

  @impl true
  def handle(tool, _ctx, %{"action" => action} = args) do
    {provider, entries} = :persistent_term.get(@served)

    case Map.get(entries, "#{tool}.#{action}") do
      answer when is_function(answer, 1) -> answer.(args)
      entry -> least(provider, tool, action, entry)
    end
  end

  defp least(provider, tool, action, entry) do
    operation =
      Enum.find_value(provider.tools(), fn
        %{name: ^tool, operations: operations} -> Enum.find(operations, &(&1.action == action))
        _other -> nil
      end)

    entry = entry || hd(operation.answers).name
    {:ok, Prima.Operation.example_answer(operation, entry, :least)}
  end

  defp served_provider do
    case :persistent_term.get(@served, nil) do
      {provider, _entries} -> provider
      nil -> raise "Cyfr.Test.LeastAnswers serves nothing outside serve/3"
    end
  end
end
