# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.OperationContractMirror do
  @moduledoc """
  A provider that mirrors every catalog operation's arguments under its
  own tool names, for the operation contract's check
  (`Emissary.OperationContractTest`): each tool `t` of the catalog is
  `mirror_t` here, each action the same action with the same arguments,
  and its handler records what it receives and answers what it received (`answer/1`).

  What decides whether a call is admitted besides its arguments is
  simplified alike for every action: each is a change (`kind: :write`)
  reachable on both planes, with no permission, consent or scope of its
  own, so every caller reaches the cast and the handler under one
  declaration. `Asked` declares the same actions as acts the person
  confirms (`consent: :interactive`) under `mirror_ask_t`, the one shape a
  tincture's request asks for; nothing calls it through the gate.

  Planted for one block with `Sanctum.Catalog.with_providers/2`; what a
  handler received is read back with `received/0` after `start/0`.
  """
  @behaviour Prima.Provider

  alias Prima.Operation

  @table :operation_contract_mirror

  @doc "The mirror's name for the catalog's tool `tool`."
  @spec tool(String.t()) :: String.t()
  def tool(tool), do: "mirror_" <> tool

  @doc "Start recording on a table the calling process owns."
  @spec start() :: :ok
  def start do
    :ets.new(@table, [:named_table, :public, :duplicate_bag])
    :ok
  end

  @doc "Every call a handler received since the last read, as `{tool, args}`, oldest first."
  @spec received() :: [{String.t(), map()}]
  def received do
    calls = @table |> :ets.tab2list() |> Enum.sort() |> Enum.map(fn {_at, call} -> call end)
    :ets.delete_all_objects(@table)
    calls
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
          Keyword.merge([kind: :write, planes: [:external, :in_chain]], opts)
        )
      end)
      |> Operation.tool()
    end
  end

  @doc "What the mirror answers a call that received `args`: what it received."
  @spec answer(map()) :: map()
  def answer(args), do: %{"received" => args}

  @impl true
  def handle(tool, _ctx, args) do
    :ets.insert(@table, {System.unique_integer([:monotonic]), {tool, args}})
    {:ok, answer(args)}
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
