# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.OCI.Cache do
  @moduledoc """
  Content-addressable cache for OCI blobs and manifests.

  Routes all I/O through `Arca.Storage` (the default `Arca.Adapters.Local`,
  or a configured object-store adapter) under the global `cache/oci/` prefix:

  - `cache/oci/blobs/sha256/<hex>` — raw blob content
  - `cache/oci/manifests/<registry>/<repo>/<tag>.json` — cached manifest envelopes

  A cached manifest is served once the registry's HEAD agrees with it
  (`Compendium.OCI.Client`); a blob is kept and served by its digest.

  Every entry is public, as the registry's content is: a cached manifest
  or blob is served to any caller of the CYFR.
  """

  require Logger

  # The global root this cache lives under — one spelling for the segment
  # builders below (membership in `Arca.Storage.global_prefixes/0` is
  # witnessed in the tests).
  @cache_root "cache"

  # Every cache operation runs as the CYFR's system actor: the `cache/`
  # prefix is in `Arca.Storage.global_prefixes/0`, so the adapter writes
  # to that CYFR's storage root rather than user-scoping by `user_id`.
  defp actor(instance), do: Prima.Actor.system(instance)

  @doc """
  Get a cached blob by digest.

  Returns `{:ok, bytes}` if cached, `:miss` if not.
  """
  @spec get_blob(Prima.Instance.t(), String.t()) :: {:ok, binary()} | :miss
  def get_blob(%Prima.Instance{} = instance, "sha256:" <> hex = digest) do
    case Arca.get(actor(instance), blob_segments(hex)) do
      {:ok, bytes} ->
        if Prima.Digest.sha256(bytes) == digest do
          {:ok, bytes}
        else
          Logger.error("[OCI.Cache.get_blob] Corrupt cache entry for #{digest}, removing")
          Arca.delete(actor(instance), blob_segments(hex))
          :miss
        end

      {:error, :not_found} ->
        :miss

      {:error, _reason} ->
        :miss
    end
  end

  def get_blob(%Prima.Instance{}, _), do: :miss

  @doc """
  Store a blob in the cache by digest.
  """
  @spec put_blob(Prima.Instance.t(), String.t(), binary()) :: :ok | {:error, term()}
  def put_blob(%Prima.Instance{} = instance, "sha256:" <> hex, content) do
    case Arca.put(actor(instance), blob_segments(hex), content) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("[OCI.Cache.put_blob] Failed to write blob cache: #{inspect(reason)}")
        {:error, reason}
    end
  end

  def put_blob(%Prima.Instance{}, _, _), do: {:error, :invalid_digest_format}

  @doc """
  Get a cached manifest for a registry/repo/tag.

  Returns `{:ok, manifest_json, digest}` if cached, `:miss` if not.
  """
  @spec get_manifest(Prima.Instance.t(), String.t(), String.t(), String.t()) ::
          {:ok, String.t(), String.t()} | :miss
  def get_manifest(%Prima.Instance{} = instance, registry, repository, tag) do
    case Arca.get(actor(instance), manifest_segments(registry, repository, tag)) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, %{"manifest" => manifest, "digest" => digest}} ->
            {:ok, manifest, digest}

          _ ->
            :miss
        end

      {:error, _} ->
        :miss
    end
  end

  @doc """
  Store a manifest in the cache.
  """
  @spec put_manifest(
          Prima.Instance.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) ::
          :ok | {:error, term()}
  def put_manifest(%Prima.Instance{} = instance, registry, repository, tag, manifest_json, digest) do
    payload = %{
      "manifest" => manifest_json,
      "digest" => digest,
      "cached_at" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    with {:ok, entry} <- Jason.encode(payload),
         :ok <- Arca.put(actor(instance), manifest_segments(registry, repository, tag), entry) do
      :ok
    else
      {:error, %Jason.EncodeError{} = err} ->
        Logger.warning("[OCI.Cache.put_manifest] Failed to encode entry: #{inspect(err)}")
        {:error, {:json_encode, err}}

      {:error, reason} ->
        Logger.warning(
          "[OCI.Cache.put_manifest] Failed to write manifest cache: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  # ============================================================================
  # Private — path segments
  # ============================================================================

  defp blob_segments(hex), do: [@cache_root, "oci", "blobs", "sha256", hex]

  defp manifest_segments(registry, repository, tag) do
    safe_repo = String.replace(repository, "/", "_")
    [@cache_root, "oci", "manifests", registry, safe_repo, "#{tag}.json"]
  end
end
