# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Namespace do
  @moduledoc """
  A person's cyfr.run namespace, as this server knows it.

  cyfr.run is the authority for *what* the slug is: it is the person's
  handle there, claimed by a request a key of their account signs and
  bound to their identifier, never to a sign-in provider, and the same on
  every server. The `users` row is the authority for *whether this server
  knows it*: the slug is recorded on `users.namespace` the moment a
  registry answer names it as the person's
  (`Sanctum.SignIn.record_namespace/3`: a sign-in's lookup of the
  account's name, a name the person offered or typed, or a token mint)
  and read from there ever after. The registry push tokens in
  `Compendium.Registry.CredentialStore` are what a push needs, not who a
  person is: losing them costs a sync, never the identity.

  This module is the one-line lookup callers use to materialize
  `ctx.namespace` from `ctx.user_id`: a session's context
  (`Sanctum.Session`), the contexts `Sanctum.Caller` establishes (a frame
  bearer's, a webhook's attribution, one that arrives without it),
  API-key attribution (`Sanctum.ApiKey`) and a push's destination
  (`Compendium.OCI.Client`).
  """

  require Logger
  require Prima.TestSeam

  alias Sanctum.Tenancy.Users

  # Read on every request that carries a session or a bearer credential;
  # the users row changes only through `Users.set_namespace/3` (which
  # invalidates below), so a short TTL keeps the read off the hot path.
  # Only positive results cache: an unclaimed person stays on the live path
  # so a fresh claim is visible immediately. A release uses this TTL and
  # never reads `:namespace_cache_ttl_ms`, a test seam only a test build
  # reads (`Prima.TestSeam.value/2`); the test config sets it to 0, since a sandbox
  # rollback is a write no invalidation sees. At 0 an entry is expired on
  # arrival (`Sanctum.CyfrCache.get/2` serves one only before its expiry), so every
  # read asks the row.
  @cache_ttl_ms 60_000

  @doc """
  Resolve a person's namespace slug.

  Returns the slug when this server has recorded one for the person AND
  it still satisfies the canonical rule
  (`Prima.EntryRef.valid_personal_slug?/1`). Otherwise `nil`. Safe to
  call with `nil` / non-binary user_id (returns `nil`).

  Defense-in-depth: the rule is re-checked even though cyfr.run enforced it
  at claim time — a corrupted row must not inject `..`, slashes, or other
  path-unsafe characters into `ctx.namespace`.

  A read failure is reported as `nil` — the caller's invariant is
  "namespace populated when known, nil when not"; `lookup_status/2` is
  the form that tells a failure from an unclaimed person.
  """
  @spec lookup(Prima.Instance.t(), String.t() | nil) :: String.t() | nil
  def lookup(instance, user_id) do
    case lookup_status(instance, user_id) do
      {:ok, slug} -> slug
      _ -> nil
    end
  end

  @doc """
  Drop the cached slug for `user_id` — called when the users row's
  namespace is written, so a claim is visible on the next request, not
  after the TTL.
  """
  @spec invalidate(Prima.Instance.t(), String.t() | term()) :: :ok
  def invalidate(instance, user_id) when is_binary(user_id) do
    Sanctum.CyfrCache.invalidate(instance, {:namespace_slug, user_id})
    :ok
  end

  def invalidate(_instance, _), do: :ok

  @typedoc "Distinguishes a transient store failure from an unclaimed namespace."
  @type status :: {:ok, String.t()} | :not_claimed | {:error, term()}

  @doc """
  Like `lookup/2` but distinguishes a **transient store error**
  (`{:error, reason}` — retryable; the caller should surface a 503 rather
  than wedge the person at namespace claiming) from a genuinely
  **unclaimed** namespace (`:not_claimed`).
  """
  @spec lookup_status(Prima.Instance.t(), String.t() | nil) :: status()
  def lookup_status(instance, user_id) when is_binary(user_id) and user_id != "" do
    key = {:namespace_slug, user_id}
    # The bound is a test seam only a test build reads.
    ttl =
      Prima.TestSeam.value(@cache_ttl_ms, fn ->
        Application.get_env(:sanctum, :namespace_cache_ttl_ms, @cache_ttl_ms)
      end)

    case Sanctum.CyfrCache.get(instance, key) do
      {:ok, slug} ->
        {:ok, slug}

      :miss ->
        case Users.get(instance, user_id) do
          {:ok, %{namespace: slug}} when is_binary(slug) ->
            if Prima.EntryRef.valid_personal_slug?(slug) do
              Sanctum.CyfrCache.put(instance, key, slug, ttl)
              {:ok, slug}
            else
              Logger.warning(
                "[Sanctum.Namespace] users.namespace for user_id=#{inspect(user_id)} " <>
                  "is not a valid personal slug — treating as unclaimed"
              )

              :not_claimed
            end

          {:ok, _} ->
            :not_claimed

          {:error, :not_found} ->
            :not_claimed

          {:error, reason} ->
            Logger.warning(
              "[Sanctum.Namespace] transient namespace lookup failure for " <>
                "user_id=#{inspect(user_id)}: #{inspect(reason)} — treating as retryable"
            )

            {:error, reason}
        end
    end
  end

  def lookup_status(_instance, _), do: :not_claimed
end
