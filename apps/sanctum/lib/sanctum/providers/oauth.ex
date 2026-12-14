# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.OAuth do
  @moduledoc """
  OAuth provider configuration for Sanctum's provider.

  `set_client` stores an OAuth app's client credentials for a provider in
  the athanor's provider-credential store, `list` names the providers that
  have them (never the secret) with the return address a client registers
  and the providers whose endpoints are preset, `delete_client` removes
  one. Grants
  themselves are connection-keyed — `vault.authorize` starts them, and the
  callback route completes them into a vault entry.
  """

  alias Sanctum.Context

  require Prima.ConsentSignal

  @doc false
  # The tool's wire definition — schema and access annotations beside the
  # handler they gate; Sanctum.Provider assembles its roster from these.
  def definition do
    alias Prima.{Arg, Operation}
    text = fn name, opts -> Arg.new(name, :string, [required: true] ++ opts) end
    # External only, like every other credential write (key.create,
    # vault.create, webhook.create). This one writes the operator's
    # OAuth *client* secret, so a reagent reaching it from inside
    # the sandbox would be the widest of the set, not the narrowest.
    #
    # The mutations are interactive for the same reason `vault.*` is:
    # this is the athanor's OAuth app identity, the material
    # `vault.authorize` spends to obtain third-party tokens. It sits on
    # the OUTBOUND side of the credential line, with vault entries —
    # not with the inbound credentials CYFR mints for itself (key,
    # webhook), which stay permission-gated. No API key can point the
    # athanor's next consent screen at someone else's OAuth app.
    # `list` stays a read.
    Operation.tool(
      [
        Operation.new(
          "oauth",
          "set_client",
          "Set client oauth",
          [
            Arg.new("provider", :string,
              required: true,
              description: "OAuth provider name (e.g. 'google')"
            ),
            Arg.new("client_id", :string,
              required: true,
              description: "The OAuth app's client id"
            ),
            # Not required by the schema: a set that leaves it out is
            # refused in the owner's words (`handle/2` below), since a
            # set replaces the stored client whole.
            Arg.new("client_secret", :string,
              nullable: true,
              description:
                "The OAuth app's client secret, never empty; null for a public client, " <>
                  "which has none. It replaces the stored one"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new(
              "stored",
              {:record,
               [
                 text.("status", enum: ["ok"]),
                 text.("provider", []),
                 text.("message", description: "What was stored, in a sentence")
               ]},
              description: "The client stored"
            )
          ],
          words: %{
            title: "Set the sign-in app of the provider",
            sentence: "Accounts at this provider connect through the app you entered.",
            labels: %{"stored" => "Its secret"}
          }
        ),
        Operation.new("oauth", "list", "List oauth", [],
          kind: :read,
          planes: [:external],
          permission: :vault_read,
          answers: [
            Arg.new(
              "clients",
              {:record,
               [
                 Arg.new(
                   "providers",
                   {:array,
                    Arg.new(
                      nil,
                      {:record,
                       [
                         text.("id", description: "The stored client's id (opc_…)"),
                         text.("provider", []),
                         text.("created_by", nullable: true, description: "Who stored it"),
                         text.("updated_at", description: "ISO 8601")
                       ]}
                    )},
                   required: true,
                   description: "The providers with a client stored, never its secret"
                 ),
                 Arg.new("count", :integer, required: true, min: 0),
                 text.("redirect_uri",
                   description: "The return address a provider's client registers"
                 ),
                 Arg.new(
                   "presets",
                   {:array, Arg.new(nil, :string, enum: Sanctum.Vault.OAuth.preset_providers())},
                   required: true,
                   min: length(Sanctum.Vault.OAuth.preset_providers()),
                   max: length(Sanctum.Vault.OAuth.preset_providers()),
                   example: Sanctum.Vault.OAuth.preset_providers(),
                   description: "The providers whose endpoints are preset"
                 )
               ]},
              description: "The stored clients and what setting one needs"
            )
          ]
        ),
        Operation.new(
          "oauth",
          "delete_client",
          "Delete client oauth",
          [
            Arg.new("provider", :string,
              required: true,
              description: "OAuth provider name (e.g. 'google')"
            ),
            Arg.new("id", :string,
              required: true,
              description:
                "The stored client's id (opc_…), as list answers it: a client set over " <>
                  "it since is another and is not removed"
            )
          ],
          kind: :destructive,
          planes: [:external],
          consent: :interactive,
          answers: [
            Arg.new(
              "receipt",
              {:record,
               [
                 text.("status", enum: ["deleted"]),
                 text.("provider", []),
                 text.("id", description: "The removed client's id")
               ]},
              description: "The client removed"
            )
          ],
          destroys: "provider",
          describe: {__MODULE__, :described_delete_client},
          words: %{
            title: "Remove the sign-in app of the provider",
            sentence:
              "Accounts at this provider that connect through it cannot refresh their " <>
                "tokens until another app is set.",
            labels: %{
              "provider" => "Provider",
              "client_id" => "Its client id",
              "stored" => "Its stored details"
            }
          }
        )
      ],
      description:
        "Store, list and remove OAuth app client credentials per provider. Grants are connection-keyed: start them with vault.authorize.",
      title: "OAuth Provider Configuration"
    )
  end

  # Beside the stored clients, what setting one needs: the return address
  # to register with the provider, and the providers whose endpoints are
  # preset, so an OAuth entry for any other names its own.
  def handle(%Context{} = ctx, %{"action" => "list"}) do
    case Sanctum.ProviderCredentials.list(ctx) do
      {:ok, rows} ->
        {:ok,
         %{
           providers: rows,
           count: length(rows),
           redirect_uri: Sanctum.Vault.OAuthGrant.redirect_uri(ctx.instance),
           presets: Sanctum.Vault.OAuth.preset_providers()
         }}

      {:error, reason} ->
        {:error, format_reason(reason)}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "delete_client", "provider" => provider, "id" => id})
      when is_binary(provider) and is_binary(id) do
    case Sanctum.ProviderCredentials.delete(ctx, provider, id) do
      :ok -> {:ok, %{status: "deleted", provider: provider, id: id}}
      {:error, :not_found} -> {:error, "No client credentials stored for provider '#{provider}'"}
      {:error, reason} -> {:error, removal_reason(provider, reason)}
    end
  end

  def handle(_ctx, %{"action" => "delete_client"}) do
    {:error, {:invalid_argument, "delete_client requires: provider and id"}}
  end

  def handle(
        %Context{} = ctx,
        %{"action" => "set_client", "provider" => provider, "client_id" => client_id} = args
      )
      when is_binary(provider) and is_binary(client_id) and is_map_key(args, "client_secret") do
    case Sanctum.ProviderCredentials.put(ctx, provider, client_id, args["client_secret"]) do
      :ok ->
        {:ok,
         %{
           status: "ok",
           provider: provider,
           message: "Client credentials stored for provider '#{provider}'"
         }}

      {:error, reason} ->
        {:error, format_reason(reason)}
    end
  end

  # A set replaces the stored client whole, so a secret left out would
  # clear the one stored: it is named, a secret or null for a public client.
  def handle(_ctx, %{"action" => "set_client", "provider" => p, "client_id" => c})
      when is_binary(p) and is_binary(c),
      do: {:error, {:invalid_argument, Sanctum.ProviderCredentials.secret_needed()}}

  def handle(_ctx, %{"action" => "set_client"}) do
    {:error,
     {:invalid_argument,
      "set_client requires: provider, client_id and client_secret (null for a public client)"}}
  end

  def handle(_ctx, _args) do
    {:error, Prima.Provider.invalid_action("oauth", action_enum())}
  end

  @doc false
  # What removing the client would take now, read from its stored row
  # (`Sanctum.ProviderCredentials.removal/3`), refusing what the removal
  # refuses; and, from what the removal answered, what went.
  def described_delete_client(%Context{} = ctx, %{"provider" => provider, "id" => id})
      when is_binary(provider) and is_binary(id) do
    case Sanctum.ProviderCredentials.removal(ctx, provider, id) do
      {:ok, %{client_id: :unreadable}} ->
        {:ok, %{details: %{"stored" => "cannot be read, and it is removed"}, takes: %{}}}

      {:ok, %{client_id: client_id}} ->
        {:ok, %{details: %{"client_id" => client_id}, takes: %{}}}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, removal_reason(provider, reason)}
    end
  end

  def described_delete_client(_ctx, _args),
    do: {:error, {:invalid_argument, "delete_client requires: provider and id"}}

  @doc false
  def described_delete_client(_ctx, _args, %{status: "deleted", provider: provider})
      when is_binary(provider),
      do: {:ok, %{details: %{"provider" => provider}, kept: %{provider: provider}}}

  def described_delete_client(_ctx, _args, _other), do: {:error, :unreadable}

  defp removal_reason(provider, :replaced),
    do:
      {:conflict,
       "The sign-in app of '#{provider}' was set again since it was shown; nothing was removed"}

  defp removal_reason(_provider, reason), do: format_reason(reason)

  defp action_enum, do: Prima.Provider.action_enum(definition())

  # Keep authorization refusals typed for dispatch error rendering.
  defp format_reason(reason) when is_binary(reason), do: reason

  # A credential entry's own answers (`Sanctum.Consent.Authz`) pass as they
  # are: the confirmation signal, whose id the surface confirms, and the
  # refusals the decision gives.
  defp format_reason({:confirmation_required, payload} = signal)
       when Prima.ConsentSignal.is_signal(:confirmation_required, payload),
       do: signal

  defp format_reason(reason)
       when reason in [:identity_stale, :identity_gone, :missing_tenant, :not_owner],
       do: reason

  defp format_reason({:conflict, message} = conflict) when is_binary(message), do: conflict

  # A caller the decision refused as one that could never confirm, in the
  # consent vocabulary's words (`Sanctum.Consent.Authz.message/1`).
  defp format_reason({:surface_not_permitted, _method} = refusal),
    do: {:consent_class_required, refusal}

  defp format_reason(reason) do
    if Sanctum.Unauthorized.reason?(reason), do: reason, else: to_string(reason)
  end
end
