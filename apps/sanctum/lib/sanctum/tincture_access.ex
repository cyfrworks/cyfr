# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.TinctureAccess do
  @moduledoc """
  Centralized tincture access decisions.

  A tincture is reached by an authenticated person (`get_private/3`): the
  `Sanctum.Context` is authorized by `Context.authorize/2`, and a
  malformed reference reads as not found, as a missing tincture does.

  A store that cannot answer the entry facts is `{:error, :unavailable}`:
  never absence.

  Tincture lookups go through `Sanctum.Consent.Entries` (the port the
  authoritative entry store answers), not `Prism.TinctureRegistry` (a
  shell-only UI cache).
  """

  require Logger
  require Sanctum.Consent.Entries

  alias Prima.EntryRef
  alias Sanctum.Consent.Entries
  alias Sanctum.Context

  @doc """
  Look up a tincture for authenticated/private access.
  """
  @spec get_private(Context.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :forbidden | :unavailable}
  def get_private(%Context{} = ctx, publisher, tincture_name) do
    with :ok <- Context.authorize(ctx, :storage_read),
         :ok <- validate_refs(publisher, tincture_name) do
      lookup_tincture(ctx, publisher, tincture_name)
    else
      # An authorization refusal is 403; a malformed ref is an
      # indistinguishable 404. Branching on the refusal vocabulary, not on
      # the prose an English sentence happened to start with.
      {:error, reason} ->
        if Sanctum.Unauthorized.reason?(reason),
          do: {:error, :forbidden},
          else: {:error, :not_found}
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp validate_refs(publisher, name),
    do: EntryRef.validate_ref_parts(publisher, name)

  # Look up the latest tincture version through the port and enrich
  # with the Arca segments needed by controllers for asset serving. Every
  # answer but absence is a store that did not say whether the tincture
  # exists: unavailable, never not found.
  defp lookup_tincture(ctx, publisher, tincture_name) do
    case Entries.get_latest(ctx, tincture_name, publisher, "t") do
      {:ok, tincture} ->
        enrich_with_segments(tincture)

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, reason} when Entries.is_outage(reason) ->
        {:error, :unavailable}

      {:error, reason} ->
        Logger.warning(
          "[TinctureAccess] entry facts unreadable for " <>
            "#{publisher}/#{tincture_name}: #{inspect(error_kind(reason))}"
        )

        {:error, :unavailable}
    end
  end

  # What a warning may say of an error the facts answered: its kind, never
  # its text. An exception's message and a term's strings can carry
  # storage detail, which redaction by field name does not remove, and a
  # map shaped like an exception may name no module at all. The kind is an
  # atom the log line spells, so no term of the callee's is inspected here.
  defp error_kind(%{__exception__: true, __struct__: module}) when is_atom(module), do: module
  defp error_kind(reason) when is_atom(reason), do: reason
  defp error_kind(_reason), do: :unknown

  defp enrich_with_segments(tincture) do
    with {:ok, manifest} <- decoded_manifest(Map.get(tincture, :manifest)) do
      segments =
        Prima.EntryPath.version_dir(
          tincture.kind,
          tincture.publisher,
          tincture.name,
          tincture.version
        )

      {:ok,
       tincture
       |> Map.put(:segments, segments)
       |> Map.put(:manifest, manifest)}
    end
  end

  # The port hands a row's manifest decoded, or as the bytes storage holds
  # when they do not decode to a JSON object
  # (`Compendium.ConsentFacts.get_entry/5`). Those bytes, or no
  # manifest at all, are a declaration refused: the version holds no pages,
  # so it is not found here.
  defp decoded_manifest(manifest) when is_map(manifest), do: {:ok, manifest}
  defp decoded_manifest(_undecoded), do: {:error, :not_found}
end
