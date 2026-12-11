# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.TinctureAccess do
  @moduledoc """
  Centralized tincture access decisions.

  A tincture is reached by an authenticated person (`get_private/3`): the
  `Sanctum.Context` is authorized by `Context.authorize/2`, and a
  malformed reference reads as not found, as a missing tincture does.

  A tincture another person shared is reached through its share
  (`get_shared/3`): the share as `Sanctum.Shares.visit/2` reads it now,
  then the tincture in the owner's athanor, under the owner's context,
  at the release a visit opened. Every refusal reads as a missing
  tincture: a visitor learns nothing of why.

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

  @typedoc """
  The release a visit reads: `:active`, the owner's newest installed
  version, at a visit's opening; or a frame's pin, the version it opened
  and that version's release digest, at every later use.
  """
  @type pin :: :active | %{version: String.t(), version_digest: String.t()}

  @doc """
  The tincture of the share `share_id`, as the context's person may visit
  it now (`Sanctum.Shares.visit/2`), read in the owner's athanor under the
  owner's context: at `:active` the owner's newest installed version, at
  a pin the version it names, refused unless that version's release digest
  is the pinned one. Answers `{:ok, %{tincture, owner, share}}`, the
  tincture as `get_private/3` answers one and `owner` the owner's own
  context; `{:own, %{publisher, name}}` for a share of the person's own
  athanor; `{:error, :not_found}` for every refusal alike, a share not
  offered to the person now as a missing or moved release; and
  `{:error, :unavailable}` for a store that cannot answer.
  """
  @spec get_shared(Context.t(), String.t(), pin()) ::
          {:ok, %{tincture: map(), owner: Context.t(), share: map()}}
          | {:own, %{publisher: String.t(), name: String.t()}}
          | {:error, :not_found | :unavailable}
  def get_shared(%Context{} = ctx, share_id, pin) when is_binary(share_id) do
    case Sanctum.Shares.visit(ctx, share_id) do
      {:ok, %{owner: owner, share: share, publisher: publisher, name: name}} ->
        with {:ok, tincture} <- shared_release(owner, publisher, name, pin) do
          {:ok, %{tincture: tincture, owner: owner, share: share}}
        end

      {:own, _tincture} = own ->
        own

      {:error, :unavailable} ->
        {:error, :unavailable}

      {:error, _not_offered} ->
        {:error, :not_found}
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp shared_release(owner, publisher, name, :active),
    do: lookup_tincture(owner, publisher, name)

  # The pinned version, and only while it is the release the frame opened:
  # never the newest, which another version installed since would be.
  defp shared_release(owner, publisher, name, %{version: version, version_digest: digest})
       when is_binary(version) and is_binary(digest) do
    case Entries.get_entry(owner, name, version, publisher, "t") do
      {:ok, %{release_digest: ^digest} = tincture} -> enrich_with_segments(tincture)
      {:ok, _another_release} -> {:error, :not_found}
      {:error, reason} -> facts_refused(publisher, name, reason)
    end
  end

  defp validate_refs(publisher, name),
    do: EntryRef.validate_ref_parts(publisher, name)

  # Look up the latest tincture version through the port and enrich
  # with the Arca segments needed by controllers for asset serving. Every
  # answer but absence is a store that did not say whether the tincture
  # exists: unavailable, never not found.
  defp lookup_tincture(ctx, publisher, tincture_name) do
    case Entries.get_latest(ctx, tincture_name, publisher, "t") do
      {:ok, tincture} -> enrich_with_segments(tincture)
      {:error, reason} -> facts_refused(publisher, tincture_name, reason)
    end
  end

  defp facts_refused(_publisher, _tincture_name, :not_found), do: {:error, :not_found}

  defp facts_refused(_publisher, _tincture_name, reason) when Entries.is_outage(reason),
    do: {:error, :unavailable}

  defp facts_refused(publisher, tincture_name, reason) do
    Logger.warning(
      "[TinctureAccess] entry facts unreadable for " <>
        "#{publisher}/#{tincture_name}: #{inspect(error_kind(reason))}"
    )

    {:error, :unavailable}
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
