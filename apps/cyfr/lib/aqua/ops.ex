# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Ops do
  @moduledoc """
  The assistant's adapter onto the operation catalog — Aqua's
  `PrismWeb.Ops`.

  Makes the assistant's own calls through the gate: an external one
  under the door `assistant`, an in-chain one under `turn` (`Prima.Via`).

  One deliberate exception lives outside this module: `Aqua.Intents`'
  read of the console route table, rostered in `Cyfr.Boundaries`. The
  assistant's live events go through `Cyfr.Bus`, the host's, never a
  surface.
  """

  @doc """
  Call a tool on the external plane under `ctx`, as Aqua's own call: it
  comes in by the door `assistant` (`Prima.Via`), whatever door the
  context it was handed came in by.
  """
  @spec call_tool(String.t(), Sanctum.Context.t(), map()) :: {:ok, term()} | {:error, term()}
  def call_tool(tool, %Sanctum.Context{} = ctx, args) when is_binary(tool) and is_map(args) do
    Sanctum.Gate.call_external(tool, %{ctx | via: :assistant}, args)
  end

  @doc """
  Call a tool from inside a turn, as the turn's call: it comes in by the
  door `turn` (`Prima.Via`), whatever door the turn's person came in by,
  and the gate decides it by the person's own rights
  (`Sanctum.Gate.call_in_turn/4`).

  `opts` are the gate's own: `:lineage`, the host-stamped turn, fence,
  step and thread a tool may trust, guest-supplied spellings dropped;
  `:server_digest`, the revision of an outside tool's server the call was
  offered under; `:cancel_handle` and `:runner`.
  """
  @spec call_in_turn(String.t(), Sanctum.Context.t(), map(), keyword()) ::
          {:ok, term()} | {:error, term()}
  def call_in_turn(tool, %Sanctum.Context{} = ctx, args, opts \\ []) do
    Sanctum.Gate.call_in_turn(tool, %{ctx | via: :turn}, args, opts)
  end

  @doc """
  The registry's `kind` annotation for `tool`/`action` — nil when the tool
  or the annotation is unknown, so the gap stays visible (no `_default`
  fallback). A catalogued tool's kind alone: `Sanctum.Catalog.tool_kind/2` also
  classifies the virtual hands and the external namespace.
  """
  @spec action_kind(String.t(), String.t()) :: atom() | nil
  def action_kind(tool, action) do
    case Sanctum.Catalog.get_tool(tool) do
      {:ok, tool_def} -> Sanctum.Annotations.kind(tool_def, action)
      _ -> nil
    end
  end

  @doc "Stop the supervised handler of the in-chain call named by `handle`."
  @spec cancel_call(Prima.Instance.t(), term()) :: :ok
  def cancel_call(%Prima.Instance{} = instance, handle),
    do: Sanctum.RunningTasks.cancel_handle(instance, handle)

  @doc """
  Wake the call that waits a worker runs (`Sanctum.RunningTasks.wake/1`):
  the gate answers it early once its handler waits, and a worker running
  no such call, or done, ignores it.
  """
  @spec wake_call(pid()) :: :ok
  def wake_call(worker), do: Sanctum.RunningTasks.wake(worker)

  @doc "Forget a call's cancellation handle once the loop is done with it."
  @spec release_call(Prima.Instance.t(), term()) :: :ok
  def release_call(%Prima.Instance{} = instance, handle),
    do: Sanctum.RunningTasks.release_handle(instance, handle)

  @doc """
  Whether `tool`/`action` is reviewed as safe to re-dispatch after an
  uncertain recovery (`recovery: :replay_safe`); false for an unknown
  tool or any other action.
  """
  @spec replay_safe?(String.t(), String.t()) :: boolean()
  def replay_safe?(tool, action) do
    case Sanctum.Catalog.get_tool(tool) do
      {:ok, tool_def} -> Sanctum.Annotations.recovery(tool_def, action) == :replay_safe
      _ -> false
    end
  end

  @doc """
  Whether a call of `tool`/`action` waits as long as it takes
  (`waits: true`, `Sanctum.Catalog.waits?/2`); false for an unknown tool
  or any other action.
  """
  @spec waits?(String.t(), String.t()) :: boolean()
  def waits?(tool, action), do: Sanctum.Catalog.waits?(tool, action)

  @doc """
  One sentence for a refusal: the gate's renderer (`Sanctum.Refusals.render/1`),
  the same sentence everywhere — this text persists as a thread message
  every member reads, so an internal term is never spelled into it.
  """
  @spec render_refusal(term()) :: String.t()
  def render_refusal(reason), do: Sanctum.Refusals.render(reason)
end
