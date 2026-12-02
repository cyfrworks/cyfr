# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.OCI.Cache do
  @moduledoc """
  Content-addressable cache for OCI blobs and manifests.

  Routes all I/O through `Arca.Storage` (the default `Arca.Adapters.Local`,
  or a configured object-store adapter) under the global `cache/oci/` prefix:

  - `cache/oci/blobs/sha256/<hex>` — raw blob content
  - `cache/oci/manifests/<registry>/<repo>/<tag>.json` — cached manifest envelopes

  Tag refs re-check digest via HEAD; digest refs are immutable.

  ## Entitlement

  The bytes are shared, the permission to read them is not. A cached
  manifest or blob is served to a caller only once the registry has
  answered that caller's credential for the repository with a 200 — a
  HEAD, a manifest GET or a blob download — and that answer is memoized
  here for five minutes under the credential's key
  (`Compendium.OCI.Transport.credential_key/2`), the registry and the
  repository. An anonymous 200 is a public repository's entitlement.
  The memo lives in `Arca.Cache` and is never written to storage; blob
  deduplication stays keyed by digest alone.
  """

  require Logger

  # The global root this cache lives under — one spelling for the segment
  # builders below (membership in `Arca.Storage.global_prefixes/0` is
  # witnessed in the tests).
  @cache_root "cache"

  # How long a registry's 200 for one credential and repository stands in
  # for asking again.
  @entitlement_ttl_ms 300_000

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

  @doc """
  Whether the registry has answered `credential` for `repository` within
  the memo's lifetime.
  """
  @spec entitled?(Prima.Instance.t(), String.t(), String.t(), String.t()) :: boolean()
  def entitled?(%Prima.Instance{}, credential, registry, repository),
    do: Arca.Cache.get(entitlement_key(credential, registry, repository)) == {:ok, true}

  @doc """
  Record that the registry answered `credential` for `repository`. A cache
  that cannot take the memo only costs the next read another HEAD.
  """
  @spec entitle(Prima.Instance.t(), String.t(), String.t(), String.t()) :: :ok
  def entitle(%Prima.Instance{}, credential, registry, repository) do
    _ =
      Arca.Cache.put(entitlement_key(credential, registry, repository), true, @entitlement_ttl_ms)

    :ok
  end

  @doc "Drop the memo: the registry refused `credential` for `repository`."
  @spec forget_entitlement(Prima.Instance.t(), String.t(), String.t(), String.t()) :: :ok
  def forget_entitlement(%Prima.Instance{}, credential, registry, repository),
    do: Arca.Cache.invalidate(entitlement_key(credential, registry, repository))

  # ============================================================================
  # Private — path segments
  # ============================================================================

  defp blob_segments(hex), do: [@cache_root, "oci", "blobs", "sha256", hex]

  defp entitlement_key(credential, registry, repository),
    do: {:oci_entitlement, registry, repository, credential}

  defp manifest_segments(registry, repository, tag) do
    safe_repo = String.replace(repository, "/", "_")
    [@cache_root, "oci", "manifests", registry, safe_repo, "#{tag}.json"]
  end
end
