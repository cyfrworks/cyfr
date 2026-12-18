# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.Key do
  @moduledoc """
  API key tool handlers for Sanctum's provider — create, get, list,
  revoke, rotate, and re-enable API keys. `revoke` declares the words a
  person is asked with and the argument naming what it destroys, and
  answers `message`, its sentence of what went.
  """

  require Logger
  require Prima.ConsentSignal
  require Sanctum.Issuance

  # A sensitive change's own answers (`Sanctum.Consent.Authz`), which pass
  # as they are: the confirmation signal is matched apart, by its shape.
  @confirmation_refusals [:identity_stale, :identity_gone, :missing_tenant]

  alias Sanctum.Context

  @doc false
  # The tool's wire definition — schema and access annotations beside the
  # handler they gate; Sanctum.Provider assembles its roster from these.
  def definition do
    alias Prima.{Arg, Operation}
    text = &text/2

    Operation.tool(
      [
        Operation.new(
          "key",
          "create",
          "Create key",
          [
            Arg.new("name", :string,
              required: true,
              description: "Human-readable name for the key"
            ),
            Arg.new("scope", {:array, Arg.new(nil, :string)},
              description:
                "What the key may do, fixed once it is made; omitted, the first preset's: " <>
                  scope_description()
            ),
            Arg.new("tools", {:array, Arg.new(nil, :string)},
              description:
                "The only tools the key may run, each an entry named without its version " <>
                  "(r:local.my-tool) or an outside server's tool (server:tool), fixed once it is " <>
                  "made; omitted, it runs any tool"
            ),
            Arg.new("ip_allowlist", {:array, Arg.new(nil, :string)},
              description: "List of allowed IPs/CIDRs (e.g., ['192.168.1.0/24', '10.0.0.1'])"
            )
          ],
          kind: :write,
          planes: [:external],
          permission: :admin,
          answers: [
            Arg.new("created", {:record, secret_fields(1) ++ [text.("created_at", [])]},
              description: "The key made, with its secret"
            )
          ],
          words: %{
            title: "Make the API key",
            sentence: "Whoever holds it acts as you, within its scope, until you revoke it.",
            labels: %{
              "scope" => "What it may do",
              "tools" => "Reagents it may run"
            }
          }
        ),
        Operation.new(
          "key",
          "get",
          "Get key",
          [
            Arg.new("name", :string,
              required: true,
              description: "Human-readable name for the key"
            )
          ],
          kind: :read,
          planes: [:external],
          permission: :admin,
          answers: [
            Arg.new("key", {:record, key_fields()}, description: "The key, without its secret")
          ]
        ),
        Operation.new("key", "list", "List key", [],
          kind: :read,
          planes: [:external],
          permission: :admin,
          answers: [
            Arg.new(
              "keys",
              {:record,
               [
                 Arg.new("keys", {:array, Arg.new(nil, {:record, key_fields()})},
                   required: true,
                   description: "The keys not revoked, oldest first, without their secrets"
                 ),
                 Arg.new("count", :integer, required: true, min: 0)
               ]},
              description: "The athanor's keys"
            )
          ]
        ),
        Operation.new(
          "key",
          "revoke",
          "Revoke key",
          [
            Arg.new("name", :string,
              required: true,
              description: "Human-readable name for the key"
            ),
            Arg.new("key_id", :string,
              required: true,
              description:
                "The key's id, as key.list answers it: only that key is revoked, and nothing " <>
                  "when the name now names another key"
            )
          ],
          reduces_authority: true,
          kind: :write,
          planes: [:external],
          permission: :admin,
          answers: [
            Arg.new(
              "receipt",
              {:record,
               [
                 Arg.new("revoked", :boolean, required: true, example: true),
                 text.("name", []),
                 text.("message", description: "What went, in a sentence")
               ]},
              description: "The key revoked"
            )
          ],
          destroys: "name",
          words: %{
            title: "Revoke the API key",
            sentence:
              "Anything that calls this CYFR with it is refused from now on, and a revoked key " <>
                "never works again."
          }
        ),
        Operation.new(
          "key",
          "rotate",
          "Rotate key",
          [
            Arg.new("name", :string,
              required: true,
              description: "Human-readable name for the key"
            )
          ],
          kind: :write,
          planes: [:external],
          permission: :admin,
          answers: [
            Arg.new("rotated", {:record, secret_fields() ++ [text.("rotated_at", [])]},
              description: "The key with its new secret"
            )
          ],
          words: %{
            title: "Replace the secret of the API key",
            sentence: "The old secret stops working now: whoever uses the key needs the new one."
          }
        ),
        Operation.new(
          "key",
          "reenable",
          "Re-enable a key a restore suspended",
          [
            Arg.new("key_id", :string,
              required: true,
              description:
                "The id of your key that restoring this CYFR from a backup suspended (key.list shows it)"
            )
          ],
          kind: :write,
          planes: [:external],
          permission: :admin,
          consent: :interactive,
          answers: [
            Arg.new(
              "reenabled",
              {:record,
               [
                 Arg.new("reenabled", {:record, key_fields(false)},
                   required: true,
                   description: "The key, without its secret"
                 )
               ]},
              description: "The key re-enabled"
            )
          ],
          words: %{
            title: "Re-enable the API key",
            sentence:
              "It was suspended when this CYFR was restored from a backup, and its secret works again.",
            labels: %{
              "effect" => "What it does"
            }
          }
        )
      ],
      description:
        "Manage API keys - create, get, list, revoke, rotate, or re-enable a key a restore suspended",
      title: "API Key Management"
    )
  end

  # What key's actions answer. No word of an entry names an action: a view
  # of the tool shows these to a caller shown only some of its actions.
  defp text(name, opts), do: Prima.Arg.new(name, :string, [required: true] ++ opts)

  # A permission, by the vocabulary a key's scope is written in.
  defp permission,
    do: Prima.Arg.new(nil, :string, enum: Enum.map(Sanctum.ApiKey.permissions(), &elem(&1, 0)))

  # A key as it is read back (`Sanctum.ApiKey`'s redacted view), never its
  # secret.
  defp key_fields(suspended \\ nil) do
    strings = Prima.Arg.new(nil, :string)

    [
      text("id", []),
      text("name", []),
      text("key_prefix", description: "The secret's first characters, to tell keys apart"),
      Prima.Arg.new("suspended", :boolean,
        required: true,
        example: suspended,
        description: "Suspended when this CYFR was restored from a backup"
      ),
      Prima.Arg.new("scope", {:array, permission()}, required: true),
      Prima.Arg.new("tools", {:array, strings},
        required: true,
        description: "The only tools it may run; empty, any"
      ),
      Prima.Arg.new("scope_unreadable", :boolean,
        required: true,
        example: false,
        description: "The stored scope cannot be read, so scope and tools are empty"
      ),
      Prima.Arg.new("ip_allowlist", {:array, strings}, required: true, nullable: true),
      text("created_at", description: "ISO 8601"),
      text("rotated_at", nullable: true, description: "ISO 8601, null until it is rotated")
    ]
  end

  # A key's secret, answered once, when it is made or rotated; a key made
  # names at least one permission.
  defp secret_fields(scope_min \\ nil) do
    strings = Prima.Arg.new(nil, :string)

    [
      text("api_key", description: "The key's secret, answered this once and never again"),
      text("name", []),
      Prima.Arg.new("scope", {:array, permission()}, required: true, min: scope_min),
      Prima.Arg.new("tools", {:array, strings},
        required: true,
        description: "The only tools it may run; empty, any"
      )
    ]
  end

  def handle(%Context{} = ctx, %{"action" => "list"}) do
    case Sanctum.ApiKey.list(ctx) do
      {:ok, keys} ->
        {:ok, %{keys: keys, count: length(keys)}}

      {:error, reason} ->
        Logger.error("[Sanctum.Providers.Key] Failed to list keys: #{inspect(reason)}")
        {:error, "Failed to list keys"}
    end
  end

  def handle(%Context{} = ctx, %{"action" => "get", "name" => name}) do
    case Sanctum.ApiKey.get(ctx, name) do
      {:ok, key_info} ->
        {:ok, key_info}

      {:error, :not_found} ->
        {:error, {:not_found, "Key", name}}

      # A store that cannot answer is unavailable, never an absence.
      {:error, _unread} ->
        {:error, {:unavailable, "Storage"}}
    end
  end

  def handle(_ctx, %{"action" => "get"}) do
    {:error, "Missing required argument: name"}
  end

  def handle(%Context{} = ctx, %{"action" => "create", "name" => name} = args) do
    opts = %{
      name: name,
      scope: Map.get(args, "scope"),
      tools: Map.get(args, "tools"),
      ip_allowlist: Map.get(args, "ip_allowlist")
    }

    case Sanctum.ApiKey.create(ctx, opts) do
      {:ok, result} ->
        broadcast_api_keys_changed(ctx)
        {:ok, result}

      {:error, :already_exists} ->
        {:error, {:conflict, "Key already exists: #{name}"}}

      {:error, {:unknown_permission, _}} ->
        {:error,
         %Prima.Refusal{
           class: :invalid_argument,
           reason: :unknown_permission,
           message: "A key's permissions are among these: " <> scope_description()
         }}

      {:error, {:invalid_tool, _}} ->
        {:error,
         %Prima.Refusal{
           class: :invalid_argument,
           reason: :invalid_tool,
           message:
             "Name each tool as its type, namespace and name without a version, " <>
               "such as r:local.my-tool, or an outside server's tool as server:tool"
         }}

      {:error, :invalid_name} ->
        {:error,
         %Prima.Refusal{
           class: :invalid_argument,
           reason: :invalid_name,
           message:
             "A key's name is text of at most #{Prima.Confirmation.Preview.max_text()} bytes " <>
               "with no line break, tab or other control character, so its confirmation shows it"
         }}

      {:error, :unshowable_tools} ->
        {:error,
         %Prima.Refusal{
           class: :invalid_argument,
           reason: :unshowable_tools,
           message:
             "A key names at most #{Prima.Confirmation.Preview.max_list()} tools, each name at most " <>
               "#{Prima.Confirmation.Preview.max_text()} bytes, so its confirmation shows them " <>
               "all: name fewer tools on this key"
         }}

      {:error, reason} when Sanctum.Issuance.standing_refusal?(reason) ->
        {:error, Sanctum.Issuance.standing_refusal(reason)}

      {:error, {:confirmation_required, payload} = signal}
      when Prima.ConsentSignal.is_signal(:confirmation_required, payload) ->
        {:error, signal}

      {:error, reason} when reason in @confirmation_refusals ->
        {:error, reason}

      {:error, {:conflict, message} = conflict} when is_binary(message) ->
        {:error, conflict}

      # This server's slot is not live: nothing was written, and the
      # refusal reads as itself.
      {:error, :not_owner} = refused ->
        refused

      # No re-log: the storage layer already logged this failure with the
      # exception detail (Arca.ApiKeyStorage).
      {:error, _reason} ->
        {:error, "Failed to create key"}
    end
  end

  def handle(_ctx, %{"action" => "create"}) do
    {:error, "Missing required argument: name"}
  end

  # A revoke names its key by id as well as name: an omitted id never
  # widens it to whichever key holds the name now.
  def handle(%Context{} = ctx, %{"action" => "revoke", "name" => name, "key_id" => key_id})
      when is_binary(name) and is_binary(key_id) do
    with :ok <- Sanctum.ApiKey.revoke(ctx, name, key_id) do
      broadcast_api_keys_changed(ctx)
      {:ok, %{revoked: true, name: name, message: "The API key #{name} is revoked."}}
    else
      {:error, :not_found} ->
        {:error,
         {:conflict, "The API key #{name} you were shown is no longer there: nothing was revoked"}}

      {:error, :replaced} ->
        {:error,
         {:conflict,
          "The API key #{name} you were shown is no longer the key under that name: it was " <>
            "revoked or replaced, and nothing was revoked"}}

      {:error, reason} ->
        Logger.error("[Sanctum.Providers.Key] Failed to revoke key: #{inspect(reason)}")
        {:error, "Failed to revoke key"}
    end
  end

  def handle(_ctx, %{"action" => "revoke"}) do
    {:error, "Missing required arguments: name, key_id (as key.list answers it)"}
  end

  def handle(%Context{} = ctx, %{"action" => "rotate", "name" => name} = _args) do
    case Sanctum.ApiKey.rotate(ctx, name) do
      {:ok, result} ->
        broadcast_api_keys_changed(ctx)
        {:ok, result}

      {:error, :not_found} ->
        {:error, {:not_found, "Key", name}}

      {:error, :suspended} ->
        {:error, suspended_refusal()}

      {:error, reason} when Sanctum.Issuance.standing_refusal?(reason) ->
        {:error, Sanctum.Issuance.standing_refusal(reason)}

      {:error, {:confirmation_required, payload} = signal}
      when Prima.ConsentSignal.is_signal(:confirmation_required, payload) ->
        {:error, signal}

      {:error, reason} when reason in @confirmation_refusals ->
        {:error, reason}

      {:error, {:conflict, message} = conflict} when is_binary(message) ->
        {:error, conflict}

      {:error, :not_owner} = refused ->
        refused

      {:error, reason} ->
        Logger.error("[Sanctum.Providers.Key] Failed to rotate key: #{inspect(reason)}")
        {:error, "Failed to rotate key"}
    end
  end

  def handle(_ctx, %{"action" => "rotate"}) do
    {:error, "Missing required argument: name"}
  end

  def handle(%Context{} = ctx, %{"action" => "reenable", "key_id" => key_id})
      when is_binary(key_id) do
    case Sanctum.ApiKey.reenable(ctx, key_id) do
      {:ok, key} ->
        broadcast_api_keys_changed(ctx)
        {:ok, %{reenabled: key}}

      {:error, reason} ->
        {:error, reenable_refusal(reason)}
    end
  end

  def handle(_ctx, %{"action" => "reenable"}) do
    {:error,
     %Prima.Refusal{
       class: :invalid_argument,
       reason: :missing_argument,
       message: "Name the key to re-enable by its id (key_id)"
     }}
  end

  def handle(_ctx, _args) do
    {:error, Prima.Provider.invalid_action("key", action_enum())}
  end

  # --- helpers ---

  # A re-enable's refusals, each in the sentence the person reads; the
  # confirmation's own answers pass as they are.
  defp reenable_refusal(:not_found),
    do: %Prima.Refusal{
      class: :not_found,
      reason: :not_found,
      message: "You have no key with that id in this athanor"
    }

  defp reenable_refusal(:revoked),
    do: %Prima.Refusal{
      class: :conflict,
      reason: :revoked,
      message: "That key was revoked, and a revoked key is never re-enabled: create a new one"
    }

  defp reenable_refusal(:not_suspended),
    do: %Prima.Refusal{
      class: :conflict,
      reason: :not_suspended,
      message: "That key is not suspended, so there is nothing to re-enable"
    }

  defp reenable_refusal(reason) when reason in [:database_error, :unavailable],
    do: Prima.Refusal.classify(:unavailable)

  defp reenable_refusal(reason) when Sanctum.Issuance.standing_refusal?(reason),
    do: Sanctum.Issuance.standing_refusal(reason)

  defp reenable_refusal(reason), do: reason

  defp suspended_refusal,
    do: %Prima.Refusal{
      class: :conflict,
      reason: :suspended,
      message:
        "This key was suspended when this CYFR was restored from a backup: " <>
          "re-enable it first, then rotate it"
    }

  # Each permission by its name and what it lets a key do.
  defp scope_description,
    do:
      Enum.map_join(Sanctum.ApiKey.permissions(), ", ", fn {name, what} -> "#{name} (#{what})" end)

  defp broadcast_api_keys_changed(ctx),
    do: Sanctum.Telemetry.api_keys_changed(ctx.instance, Sanctum.Context.athanor!(ctx))

  defp action_enum, do: Prima.Provider.action_enum(definition())
end
