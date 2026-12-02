# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Registry.CredentialStore do
  @moduledoc """
  The entry domain's door to a person's registry push tokens.

  The tokens are identity's: `Sanctum.RegistryCredentials` seals, stores
  and opens them, keyed by the person the caller's context names. This
  module adds what only this domain knows — the device label a token is
  issued under — and the logging a best-effort cache write needs. Every
  function takes the caller's established context; none takes a user id.

  Reads keep their three failures apart from absence (`:unavailable`,
  `:corrupt`, `:not_found`), and a listing keeps a row that cannot be
  opened as `%{id: id, status: :corrupt}`.
  """

  require Logger

  alias Sanctum.Context
  alias Sanctum.RegistryCredentials

  @doc """
  Human-readable label for the device this credential was issued to.

  Precedence (first non-nil wins):

  1. The `device_label` platform setting, read through
     `Arca.PlatformSettings.effective/2` (`CYFR_DEVICE_LABEL` pins it).
  2. `:inet.gethostname/0` (the machine's configured hostname).

  It rides along on every stored credential and on the token-minting requests
  that produce them, so it is named here rather than at either call site.
  Labels are NOT unique — two devices with the same hostname produce
  duplicate-labeled tokens; distinguish by token id + `last_used_at` via
  `cyfr registry tokens list <ns>`.
  """
  @spec device_label(Prima.Instance.t()) :: String.t()
  def device_label(%Prima.Instance{} = instance) do
    # Unset is the hostname; the setting serves a stale value, so a store
    # outage labels with the last value read.
    case Arca.PlatformSettings.effective(instance, "device_label") do
      {:ok, label} when is_binary(label) ->
        label

      {:ok, nil} ->
        {:ok, host} = :inet.gethostname()
        to_string(host)
    end
  end

  @doc """
  The label a token-minting request carries (`tokens.mint`,
  `publisher.verify`), derived from `device_label/1` to the registry
  protocol's grammar (`Prima.RegistryRequest`: 1 to 64 printable ASCII
  characters): every printable ASCII character of the configured label
  kept, in order, and the rest dropped, then cut to 64. A label with none
  left falls back to the machine's hostname, derived the same way, and
  then to `cyfr`. The setting itself keeps what the operator wrote; only
  the wire sees this form.
  """
  @spec wire_label(Prima.Instance.t()) :: String.t()
  def wire_label(%Prima.Instance{} = instance) do
    {:ok, host} = :inet.gethostname()

    Enum.find_value([device_label(instance), to_string(host)], "cyfr", fn label ->
      case label |> String.replace(~r/[^\x20-\x7E]/u, "") |> String.slice(0, 64) do
        "" -> nil
        printable -> printable
      end
    end)
  end

  @doc """
  Store a push token for the caller under this device's label,
  best-effort.

  Shared by the operations that mint push tokens (`registry.sync`,
  `registry.verify_publisher`), which cache the same push-token shape. A
  failed write degrades to `{:error, reason}` rather than crashing the caller,
  which then decides whether to re-auth. A non-binary slug, or a token
  that is not a non-empty string, yields `:skipped`.
  """
  @spec put_push_token(Context.t(), String.t(), term(), term(), String.t()) ::
          :ok | :skipped | {:error, :unavailable | :forbidden | :not_owner}
  def put_push_token(%Context{} = ctx, registry, slug, token, role) do
    case RegistryCredentials.put_push_token(ctx, registry, slug, token, role,
           label: device_label(ctx.instance)
         ) do
      {:error, reason} = err ->
        Logger.warning(
          "[CredentialStore] push-token write failed for #{inspect(slug)}: #{inspect(reason)} — " <>
            "leaving an orphan token at the registry (server-side reaper backstop)"
        )

        err

      stored_or_skipped ->
        stored_or_skipped
    end
  end

  @doc """
  The caller's credential for one registry and namespace.
  """
  @spec get(Context.t(), String.t(), String.t()) ::
          {:ok, RegistryCredentials.credential()}
          | {:error, :not_found | :unavailable | :corrupt | :forbidden}
  defdelegate get(ctx, registry, namespace_slug), to: RegistryCredentials

  @doc """
  Every credential the caller holds for a registry, one per namespace,
  personal first then publisher-alphabetical. Used by:
  - `Compendium.Registry.Client` to pick a bearer for non-namespace-scoped
    calls (e.g. `/v1/entries`).
  - Registry `whoami` to present personal + membership identity.
  """
  @spec list_for_user(Context.t(), String.t()) ::
          {:ok, [RegistryCredentials.credential() | RegistryCredentials.corrupt()]}
          | {:error, :unavailable | :forbidden}
  def list_for_user(%Context{} = ctx, registry), do: RegistryCredentials.list(ctx, registry)

  @doc """
  The usable push tokens of a listing, in its order, or
  `{:error, {:corrupt, :registry_credential}}` when any row of it is one
  the decoder refused (`%{status: :corrupt}`). A damaged row fails the
  whole choice closed: skipping it would hand a caller whose personal
  token is damaged a publisher token instead, or send the request with no
  token at all, and either reads as some other refusal. Every credential
  the decoder hands back carries a non-empty token.
  """
  @spec push_tokens([map()]) ::
          {:ok, [RegistryCredentials.credential()]}
          | {:error, {:corrupt, :registry_credential}}
  def push_tokens(entries) when is_list(entries) do
    if Enum.any?(entries, &match?(%{status: :corrupt}, &1)) do
      {:error, {:corrupt, :registry_credential}}
    else
      {:ok,
       Enum.filter(entries, &match?(%{type: :push_token, token: token} when is_binary(token), &1))}
    end
  end
end
