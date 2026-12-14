# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.OperationContractMirror do
  @moduledoc """
  A provider that mirrors every catalog operation's arguments and answers
  under its own tool names, for the operation contract's check
  (`Emissary.OperationContractTest`): each tool `t` of the catalog is
  `mirror_t` here, each action the same action with the same arguments,
  planes and declared answers, and its handler records what it receives
  and what it answers.

  What it answers is the answer queued for its action (`queue_answer/3`),
  else the `least` example of the action's first declared entry as the
  wire carries it, else, for an action that declares no answer, what it
  received (`%{"received" => args}`).

  What decides whether a call is admitted besides its arguments and
  planes is simplified alike for every action: each is a change
  (`kind: :write`) with no permission, consent or scope of its own, so
  every caller its planes reach meets the cast and the handler under one
  declaration. `Asked` declares the same actions as acts the person
  confirms (`consent: :interactive`) under `mirror_ask_t`, the one shape a
  tincture's request asks for; nothing calls it through the gate.

  Planted for one block with `Sanctum.Catalog.with_providers/2`; what a
  handler received and answered is read back with `received/0` after
  `start/0`.
  """
  @behaviour Prima.Provider

  alias Prima.Operation

  @table :operation_contract_mirror
  @queue :operation_contract_mirror_queue

  @doc "The mirror's name for the catalog's tool `tool`."
  @spec tool(String.t()) :: String.t()
  def tool(tool), do: "mirror_" <> tool

  @doc "Start recording on tables the calling process owns."
  @spec start() :: :ok
  def start do
    :ets.new(@table, [:named_table, :public, :duplicate_bag])
    :ets.new(@queue, [:named_table, :public, :set])
    :ok
  end

  @doc """
  Every call a handler received since the last read, as
  `{tool, args, answered}`, oldest first: `answered` is the answer the
  handler gave. An answer still queued, for a call that never reached a
  handler, is dropped with the read.
  """
  @spec received() :: [{String.t(), map(), term()}]
  def received do
    calls = @table |> :ets.tab2list() |> Enum.sort() |> Enum.map(fn {_at, call} -> call end)
    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(@queue)
    calls
  end

  @doc """
  Queue `answer` as what the mirror's `tool` answers its next call of
  `action`, `tool` being the mirror's name (`tool/1`, `Asked.tool/1`).
  """
  @spec queue_answer(String.t(), String.t(), term()) :: :ok
  def queue_answer(tool, action, answer) do
    :ets.insert(@queue, {{tool, action}, answer})
    :ok
  end

  @impl true
  def service, do: "mirror"

  @impl true
  def tools, do: mirrored(&tool/1, [])

  @doc false
  def mirrored(name, opts) do
    for provider <- Sanctum.Catalog.configured_providers(),
        catalog <- provider.tools() do
      catalog.operations
      |> Enum.map(fn %Operation{} = operation ->
        Operation.new(
          name.(operation.tool),
          operation.action,
          operation.description,
          operation.args,
          Keyword.merge(
            [kind: :write, planes: operation.planes, answers: operation.answers],
            opts
          )
        )
      end)
      |> Operation.tool()
    end
  end

  @impl true
  def handle(tool, _ctx, %{"action" => action} = args) do
    answer =
      case :ets.take(@queue, {tool, action}) do
        [{_key, queued}] -> queued
        [] -> unqueued(operation(tool, action), args)
      end

    :ets.insert(@table, {System.unique_integer([:monotonic]), {tool, args, answer}})
    {:ok, answer}
  end

  @doc """
  What the mirror answers a call of `operation` that received `args` with
  nothing queued: the least example of the first entry it declares, as the
  wire carries it, whatever it is (null and false among them), or for an
  action that declares none (or none found) what it received.
  """
  @spec unqueued(Operation.t() | nil, map()) :: term()
  def unqueued(operation, args) do
    case operation && Operation.entries(operation) do
      [first | _] ->
        operation
        |> Operation.example_answer(first.name, :least)
        |> Jason.encode!()
        |> Jason.decode!()

      _undeclared ->
        %{"received" => args}
    end
  end

  defp operation(tool, action) do
    case Sanctum.Catalog.get_tool(tool) do
      {:ok, definition} -> Enum.find(definition.operations, &(&1.action == action))
      {:error, :not_found} -> nil
    end
  end

  defmodule Asked do
    @moduledoc "The mirror's actions as acts the person confirms, under `mirror_ask_t`."
    @behaviour Prima.Provider

    alias Cyfr.Test.OperationContractMirror, as: Mirror

    @doc "The asked mirror's name for the catalog's tool `tool`."
    @spec tool(String.t()) :: String.t()
    def tool(tool), do: "mirror_ask_" <> tool

    @impl true
    def service, do: "mirror"

    @impl true
    def tools,
      do:
        Mirror.mirrored(&tool/1,
          consent: :interactive,
          words: %{title: "Do the mirrored act", sentence: "Does the mirrored act."}
        )

    @impl true
    defdelegate handle(tool, ctx, args), to: Mirror
  end
end
