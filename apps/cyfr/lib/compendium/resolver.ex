# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Resolver do
  @moduledoc """
  The string-in/string-out adapter over the one resolver
  (`Compendium.Component.resolve_component/2`): callers that hold a ref
  STRING and want a pinned ref string plus audit metadata (the executor,
  schedules, webhooks) speak this shape; everything that touches the
  registry to answer it lives with the owner.

  Already-pinned references pass through with no registry lookup.

  ## Resolution Rules

  | Input | Resolution |
  |-------|-----------|
  | `r:local.weather:0.1.0` | Pass-through (already pinned) |
  | `r:local.weather` | Resolve to latest version |
  | `local.weather` | Error — the kind's letter is required |

  ## Resolution Metadata

  Every resolution returns metadata for audit/telemetry:

      %{
        resolved_from: "r:local.weather",
        resolved_to: "r:local.weather:0.1.0",
        was_resolved: true,
        resolved_at: ~U[...],
        digest: "sha256:abc..."
      }

  """

  alias Sanctum.Context
  alias Prima.ComponentRef

  @type resolution_metadata :: %{
          resolved_from: String.t(),
          resolved_to: String.t(),
          was_resolved: boolean(),
          resolved_at: DateTime.t(),
          digest: String.t() | nil
        }

  @doc """
  Resolve an entry's reference to a pinned (exact-version) reference.

  Accepts both versionless refs (`r:local.weather`) and already-pinned
  refs (`r:local.weather:0.1.0`). The kind's letter is always required.

  Returns `{:ok, resolved_ref_string, metadata}` or `{:error, reason}`.
  """
  @spec resolve(Context.t(), String.t()) ::
          {:ok, String.t(), resolution_metadata()} | {:error, term()}
  def resolve(%Context{} = ctx, ref) when is_binary(ref) do
    case ComponentRef.normalize_flexible(ref) do
      {:ok, %ComponentRef{version: nil}} ->
        with {:ok, component, resolved} <- Compendium.Component.resolve_component(ctx, ref) do
          resolved_to =
            ComponentRef.build(resolved.kind, resolved.namespace, resolved.name, resolved.version)

          {:ok, resolved_to,
           %{
             resolved_from: ref,
             resolved_to: resolved_to,
             was_resolved: true,
             resolved_at: DateTime.utc_now(),
             digest: component.digest
           }}
        end

      {:ok, parsed} ->
        # Already pinned — pass through, no registry lookup.
        resolved_to = ComponentRef.to_string(parsed)

        {:ok, resolved_to,
         %{
           resolved_from: ref,
           resolved_to: resolved_to,
           was_resolved: false,
           resolved_at: DateTime.utc_now(),
           digest: nil
         }}

      {:error, _} = error ->
        error
    end
  end
end
