# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ToolServers.Provider do
  @moduledoc """
  The `connections` tool: the athanor's remote MCP servers, each reached
  at its URL — create, update, delete, list, get, test, refresh, enable,
  disable. A connection is a row of `connections` (`Arca.ConnectionStorage`):
  a URL, a header map that may name vault entries, a timeout, the tool
  patterns it may offer and whether the console may call its tools. A
  program, whatever CYFR says to it, is the `programs` tool's
  (`Opus.Programs.Operations`), and no operation turns one into the other.

  Every action but `list` is `permission: :admin`, because it reads or
  changes where this server sends requests and which stored credential
  rides along; the listing (names, status and the vault entries a
  connection reads) is open to any authenticated caller.

  `create` and `update` are also `consent: :interactive`: a definition
  binds vault entries to a URL's headers, and the server unseals those
  entries by name whenever it connects (`Sanctum.VaultReader`), so defining
  or changing one is a person's act in an interactive session, like
  `vault.create`. An admin API key operates saved connections — get,
  test, refresh, enable, disable, delete — and defines none. No action is
  reachable from a running chain.

  `create` and `update` refuse a definition whose header names no active
  vault entry with a destination covering the connection's URL, reading
  the entries' metadata and unsealing nothing; the refusal names the
  header, never the entry. A connect holds the entries to the same rules
  again (`Sanctum.VaultReader.unseal_for/4`), so a row changed underneath
  sends nothing outside them.

  The servers one athanor may hold, programs and connections together, is
  the platform setting `max_external_servers_per_athanor` (0 is no
  ceiling), read at each create and handed to
  `Arca.ConnectionStorage.insert/2`, which counts them and inserts in one
  transaction under the athanor's row lock.

  Every write raises the row's epoch. `update` names the epoch it read and
  is refused when the row has moved on; its `tool_patterns` left out keep
  what stands, and named null are every tool. `delete`'s words are the
  one sentence of what it destroys, and its answer names what it removed.
  A test whose server did not answer is a refusal in the server's words. A write that changes what runs —
  update, delete, disable — stops the connection's process; the next use
  starts it again at the new epoch.

  A literal credential in a credential-shaped header is refused rather than
  sealed — `connections.headers` is not an encrypted column, and a token
  written there would sit in plaintext. `vault:<name>` is the way in. An
  address whose query or fragment names a parameter as a credential is
  refused too, on every write, by the names the Vault refuses in a
  sign-in's addresses (`Prima.Sanitizer.sensitive_key?/1`) less four that
  hold none here (`@no_credential`). A row stored before keeps working
  until it is next saved.

  What the connections' *tools* then do lives next door:
  `Opus.ToolServers.Proxy` discovers and dispatches them, and both
  modules build their connection config from
  `Opus.ToolServers.Servers`.
  """

  @behaviour Prima.Provider

  require Logger

  @impl true
  def service, do: "opus"

  alias Opus.ToolServers.Proxy
  alias Opus.ToolServers.Servers
  alias Prima.VaultRef
  alias Sanctum.Context

  @impl true
  def tools, do: [definition()]

  # The stream MCP `subscriptions/listen` serves for connections: the
  # athanor's connections or their tool lists changed. It carries the
  # change's kind and nothing else, takes no subject, and a grant on it
  # lives no longer than the longest subscription window an operator may
  # set (24 hours).
  @impl true
  def streams do
    [
      %Prima.Provider.Stream{
        name: "connections.changes",
        topic: :connections,
        projection: ["kind"],
        deadline_bound: 86_400
      }
    ]
  end

  # The gate casts the arguments against `definition/0` first
  # (`Prima.Operation.cast/2`): the action is one this tool declares, and
  # every required argument is present and of its declared type.
  @impl true
  def handle("connections", %Context{} = ctx, %{"action" => action} = args),
    do: dispatch(action, ctx, args)

  @name_description "The connection's name (required for every action but list; refresh takes it or all)"

  @doc "The tool definition: name, annotations (the gate), and input schema."
  @spec definition() :: map()
  def definition do
    alias Prima.{Arg, Operation}
    # The listing (every row's name, id and epoch, status and the vault
    # entries it reads) is open to any authenticated caller; a
    # connection's config is the operator's. Neither is a chain
    # capability: a chain uses the connections' TOOLS through its
    # authority, it never reads the wiring behind them.
    config_arg =
      Arg.new(
        "config",
        {:record,
         [
           Arg.new("url", :string, bulk: true, description: "The MCP server's endpoint URL"),
           Arg.new("headers", {:map, Arg.new(nil, :string, bulk: :literal)},
             description:
               "HTTP headers. Use 'vault:ENTRY' or 'Bearer vault:ENTRY' to reference a single-field vault entry whose destination covers this connection's URL."
           ),
           Arg.new("timeout_ms", :integer,
             description: "Request timeout in milliseconds (default: 30000)"
           ),
           Arg.new("tool_patterns", {:array, Arg.new(nil, :string)},
             nullable: true,
             description:
               "The tools the connection may offer (default: all). An update without it keeps what stands; null is the default."
           ),
           Arg.new("console", :boolean,
             description:
               "Allow this connection's tools to be called from the console (external plane). Default false: proxied tools are reachable only from inside a chain."
           )
         ]},
        required: true,
        description:
          "The connection's configuration (required for create; update replaces it whole, but tool_patterns: absent keeps what stands, null is the default)"
      )

    name_arg = Arg.new("name", :string, required: true, description: @name_description)

    # The row a card or a page was drawn for, by its id: a call that names
    # it acts on that row alone, and on none made since under its name.
    id_arg =
      Arg.new("id", :string,
        description:
          "The connection's id (cnx_…) as the caller read it: another connection of the name is refused and nothing is taken"
      )

    Operation.tool(
      [
        Operation.new("connections", "create", "Create a connection", [name_arg, config_arg],
          answers: connection_answers(~w(ready error), []),
          kind: :write,
          planes: [:external],
          consent: :interactive,
          permission: :admin
        ),
        Operation.new(
          "connections",
          "update",
          "Update a connection",
          [
            name_arg,
            config_arg,
            Arg.new("epoch", :integer,
              required: true,
              description:
                "The epoch the caller read with get (required for update; refused when the connection has changed since)"
            ),
            Arg.new("keep_headers", {:array, Arg.new(nil, :string)},
              description:
                "Headers that keep the value stored at that epoch, which get shows as [set] and never answers; a name kept is not also given in config.headers"
            ),
            id_arg
          ],
          answers: connection_answers(~w(ready error disabled), [widened_field()]),
          kind: :write,
          planes: [:external],
          consent: :interactive,
          permission: :admin
        ),
        Operation.new(
          "connections",
          "delete",
          "Delete a connection",
          [name_arg, id_arg],
          answers: [removed_answer()],
          kind: :destructive,
          planes: [:external],
          permission: :admin,
          destroys: "name",
          words: %{
            title: "Delete the connection",
            sentence:
              "It is removed with its address and headers, and its tools stop being offered. " <>
                "Those switched on in Aqua stay listed there as no longer here until you switch them off.",
            labels: [{"deleted", "Removed"}]
          }
        ),
        Operation.new("connections", "list", "List connections", [],
          answers: [listed_answer()],
          kind: :read,
          planes: [:external]
        ),
        Operation.new("connections", "get", "Get a connection", [name_arg],
          answers: [detail_answer()],
          kind: :read,
          planes: [:external],
          permission: :admin
        ),
        Operation.new("connections", "test", "Test a connection", [name_arg],
          answers: [tested_answer()],
          kind: :execute,
          planes: [:external],
          permission: :admin
        ),
        Operation.new(
          "connections",
          "refresh",
          "Refresh a connection's tools: name one, or all: true for every enabled connection",
          [
            Arg.new("name", :string, description: @name_description),
            Arg.new("all", :boolean,
              description: "true refreshes every enabled connection; named instead of a name"
            )
          ],
          answers: refreshed_answers(),
          kind: :write,
          planes: [:external],
          permission: :admin
        ),
        Operation.new("connections", "enable", "Enable a connection", [name_arg],
          answers: [toggled_answer(true)],
          kind: :write,
          planes: [:external],
          permission: :admin
        ),
        Operation.new("connections", "disable", "Disable a connection", [name_arg],
          answers: [toggled_answer(false)],
          kind: :write,
          planes: [:external],
          permission: :admin
        )
      ],
      description:
        "Manage connections: remote MCP servers reached at a URL (Notion, GitHub, custom servers). Create, update, delete, enable/disable, test and refresh them. A connection's tools appear in tools/list as name:tool_name.",
      title: "Connections"
    )
  end

  # What each action answers (`Prima.Operation`'s `answers`), as its
  # handler below builds it. What a server says of itself (its server
  # info, its tools) is its own JSON, kept as given.
  defp text_list(name, opts \\ []),
    do: Prima.Arg.new(name, {:array, Prima.Arg.new(nil, :string)}, opts)

  # A stored connection as a write that leaves it standing answers it
  # (`summary/2`, `connect/2`), one entry per branch: connected with its
  # tools, its start or listing failed, or, for a change that leaves it off,
  # disabled.
  defp connection_answers(statuses, extra) do
    alias Prima.Arg

    row = fn status ->
      [
        Arg.new("id", :string, required: true),
        Arg.new("name", :string, required: true),
        Arg.new("url", :string, required: true, bulk: true),
        Arg.new("epoch", :integer, required: true, min: 1),
        # `connect/2`'s and `summary/2`'s words, written in the handlers.
        Arg.new("status", :string, required: true, example: status)
      ]
    end

    entries = [
      {"connected",
       row.("ready") ++
         [
           Arg.new("tools_discovered", :integer,
             required: true,
             description: "How many tools the server offered once it started"
           ),
           text_list("tool_names", required: true)
         ], "Saved, connected and offering its tools"},
      {"failed",
       row.("error") ++
         [Arg.new("error", :string, required: true, description: "Why the server is not ready")],
       "Saved, but the server did not start or did not name its tools"}
    ]

    entries =
      if "disabled" in statuses,
        do: entries ++ [{"disabled", row.("disabled"), "Saved, and off: nothing starts it"}],
        else: entries

    for {name, fields, description} <- entries,
        do: Arg.new(name, {:record, fields ++ extra}, description: description)
  end

  defp widened_field,
    do:
      text_list("widened",
        required: true,
        description: "What the change opened that the connection held closed"
      )

  defp removed_answer do
    alias Prima.Arg

    Arg.new(
      "removed",
      {:record,
       [
         Arg.new("deleted", :string, required: true, description: "The connection's name"),
         Arg.new("id", :string, required: true)
       ]},
      description: "The connection removed"
    )
  end

  defp listed_answer do
    alias Prima.Arg

    row =
      Arg.new(
        nil,
        {:record,
         [
           Arg.new("name", :string, required: true),
           Arg.new("id", :string, required: true),
           Arg.new("epoch", :integer, required: true, min: 1),
           Arg.new("url", :string, required: true, bulk: true),
           Arg.new("enabled", :boolean, required: true),
           Arg.new("status", :string, required: true, example: "ready"),
           Arg.new("tool_count", :integer, required: true),
           text_list("vault_refs", required: true)
         ]}
      )

    Arg.new(
      "connections",
      {:record,
       [
         Arg.new("connections", {:array, row}, required: true),
         Arg.new("count", :integer, required: true)
       ]},
      description: "The athanor's connections"
    )
  end

  defp detail_answer do
    alias Prima.Arg

    config =
      Arg.new(
        "config",
        {:record,
         [
           Arg.new("headers", {:map, Arg.new(nil, :string)},
             required: true,
             description: "Each header's vault reference, or [set] for a literal"
           ),
           Arg.new("timeout_ms", :integer, required: true),
           text_list("tool_patterns"),
           Arg.new("console", :boolean)
         ]},
        required: true
      )

    Arg.new(
      "connection",
      {:record,
       [
         Arg.new("id", :string, required: true),
         Arg.new("name", :string, required: true),
         Arg.new("url", :string, required: true, bulk: true),
         Arg.new("epoch", :integer, required: true, min: 1),
         Arg.new("enabled", :boolean, required: true),
         config,
         Arg.new("status", :string, required: true, example: "ready"),
         Arg.new("server_info", :json, required: true, nullable: true),
         Arg.new("tools", {:array, Arg.new(nil, :json)},
           required: true,
           description: "The tools the server offers, as it describes them"
         )
       ]},
      description: "The connection, its configuration and its tools"
    )
  end

  defp tested_answer do
    alias Prima.Arg

    Arg.new(
      "tested",
      {:record,
       [
         Arg.new("name", :string, required: true),
         Arg.new("status", :string, required: true, example: "ready"),
         Arg.new("tool_count", :integer, required: true),
         Arg.new("server_info", :json,
           required: true,
           nullable: true,
           description: "What the server says of itself, as given"
         )
       ]},
      description: "The connection, started again and asked for its tools"
    )
  end

  defp refreshed_answers do
    alias Prima.Arg

    failure =
      Arg.new(
        nil,
        {:record,
         [Arg.new("name", :string, required: true), Arg.new("error", :string, required: true)]}
      )

    [
      Arg.new("one", {:record, [text_list("refreshed", required: true, example: ["github"])]},
        description: "The one connection named"
      ),
      Arg.new(
        "all",
        {:record,
         [
           text_list("refreshed", required: true),
           Arg.new("failed", {:array, failure}, required: true)
         ]},
        description: "Every enabled connection, given all"
      )
    ]
  end

  defp toggled_answer(enabled) do
    alias Prima.Arg

    Arg.new(
      "toggled",
      {:record,
       [
         Arg.new("name", :string, required: true),
         Arg.new("enabled", :boolean, required: true, example: enabled),
         Arg.new("epoch", :integer, required: true, min: 1),
         Arg.new("action", :string,
           required: true,
           example: if(enabled, do: "enabled", else: "disabled")
         ),
         Arg.new("changed", :boolean,
           required: true,
           description: "false when the connection already stood so"
         )
       ]},
      description: if(enabled, do: "The connection turned on", else: "The connection turned off")
    )
  end

  defp dispatch("create", ctx, args), do: handle_create(ctx, args)
  defp dispatch("update", ctx, args), do: handle_update(ctx, args)
  defp dispatch("delete", ctx, args), do: handle_delete(ctx, args)
  defp dispatch("list", ctx, _args), do: handle_list(ctx)
  defp dispatch("get", ctx, args), do: handle_get(ctx, args)
  defp dispatch("test", ctx, args), do: handle_test(ctx, args)
  defp dispatch("refresh", ctx, args), do: handle_refresh(ctx, args)
  defp dispatch("enable", ctx, args), do: handle_enable_disable(ctx, args, true)
  defp dispatch("disable", ctx, args), do: handle_enable_disable(ctx, args, false)

  # ============================================================================
  # Action Handlers
  # ============================================================================

  # The cap is read at the write and counted in the insert's own
  # transaction. A cap the store cannot answer refuses: the setting refuses
  # a stale value, and no fallback number stands in for it.
  defp handle_create(ctx, args) do
    with {:ok, name, attrs} <- connection_args(ctx, args),
         {:ok, cap} <- server_cap(ctx) do
      attrs = Map.merge(attrs, %{name: name, cap: cap})

      case Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), attrs) do
        {:ok, connection} ->
          {:ok, connect(ctx, connection)}

        # One name space holds programs and connections: the holder may be
        # either, so the sentence names both.
        {:error, :exists} ->
          {:error,
           {:conflict,
            "'#{name}' is already used by a program or a connection: " <>
              "change that one or choose another name"}}

        {:error, :server_cap} ->
          {:error, {:limit_reached, :max_external_servers_per_athanor, cap}}

        {:error, reason} ->
          Logger.warning(
            "[Opus.ToolServers.Provider] failed to save a connection: #{inspect(reason)}"
          )

          {:error, {:unavailable, "The server store"}}
      end
    end
  end

  # The config is replaced whole, at the epoch the caller read, but for its
  # tools (`patched/2`); whether the connection is enabled is kept. A header named in `keep_headers`
  # takes the value the row stores at that epoch, so a literal the caller
  # was never shown survives the replacement; the update's own epoch check
  # refuses it should the row move meanwhile.
  defp handle_update(ctx, args) do
    with {:ok, epoch} <- epoch_arg(args),
         {:ok, name} <- name_arg(args),
         {:ok, stored} <- stored_at(ctx, name, epoch),
         :ok <- still_shown(stored, args),
         {:ok, args} <- kept_headers(stored, args),
         args = patched(args, stored),
         {:ok, name, attrs} <- connection_args(ctx, args) do
      case Arca.ConnectionStorage.update(
             Sanctum.Context.actor(ctx),
             name,
             attrs,
             %{id: stored.id, epoch: epoch}
           ) do
        {:ok, %{enabled: true} = connection} ->
          stop_process(ctx, name)
          {:ok, ctx |> connect(connection) |> Map.put(:widened, widened(stored, connection))}

        {:ok, connection} ->
          stop_process(ctx, name)
          changed(ctx)

          {:ok, summary(connection, %{status: "disabled", widened: widened(stored, connection)})}

        {:error, :not_found} ->
          {:error, {:not_found, "Server", name}}

        {:error, :stale_epoch} ->
          {:error, changed_since(name, epoch)}

        {:error, reason} ->
          Logger.warning(
            "[Opus.ToolServers.Provider] failed to update a connection: #{inspect(reason)}"
          )

          {:error, {:unavailable, "The server store"}}
      end
    end
  end

  # The tools an update leaves out keep what the row stores; named null,
  # they are the default, every tool. A missing key never widens what a
  # connection offers.
  defp patched(%{"config" => config} = args, stored) when is_map(config) do
    if Map.has_key?(config, "tool_patterns"),
      do: args,
      else: put_in(args, ["config", "tool_patterns"], stored.tool_patterns)
  end

  defp patched(args, _stored), do: args

  # What an update opened that the row it replaced held closed, as the
  # person reads it: an update saves at once, so its answer says it.
  defp widened(%{tool_patterns: [_ | _]}, %{tool_patterns: nil}), do: ["every tool"]
  defp widened(_stored, _written), do: []

  # The row an update replaces, at the epoch the caller read.
  defp stored_at(ctx, name, epoch) do
    case stored(ctx, name) do
      {:ok, %{epoch: ^epoch} = stored} -> {:ok, stored}
      {:ok, _moved} -> {:error, changed_since(name, epoch)}
      {:error, _reason} = error -> error
    end
  end

  defp stored(ctx, name) do
    case Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), name) do
      {:ok, connection} -> {:ok, connection}
      {:error, :not_found} -> {:error, {:not_found, "Server", name}}
      {:error, _reason} -> {:error, {:unavailable, "The server store"}}
    end
  end

  defp changed_since(name, epoch),
    do:
      {:conflict,
       "Server '#{name}' changed since epoch #{epoch} — read it again with get and retry"}

  defp kept_headers(_stored, %{"keep_headers" => []} = args), do: {:ok, args}

  defp kept_headers(stored, %{"keep_headers" => names} = args) when is_list(names) do
    config = args["config"] || %{}
    given = Map.get(config, "headers") || %{}
    stored_headers = stored.headers || %{}

    with :ok <- keepable(names, stored_headers, given) do
      kept = Map.take(stored_headers, names)
      {:ok, put_in(args, ["config", "headers"], Map.merge(given, kept))}
    end
  end

  defp kept_headers(_stored, args), do: {:ok, args}

  # A kept header is one the row stores, and not one the caller also sets.
  defp keepable(names, stored, given) do
    cond do
      (missing = Enum.reject(names, &Map.has_key?(stored, &1))) != [] ->
        {:error,
         {:invalid_argument,
          "keep_headers names a header this server does not store: #{Enum.join(missing, ", ")}"}}

      (both = Enum.filter(names, &Map.has_key?(given, &1))) != [] ->
        {:error,
         {:invalid_argument, "A header is kept or given, not both: #{Enum.join(both, ", ")}"}}

      true ->
        :ok
    end
  end

  defp epoch_arg(%{"epoch" => epoch}) when is_integer(epoch) and epoch > 0, do: {:ok, epoch}

  defp epoch_arg(_args),
    do: {:error, {:invalid_argument, "Missing required parameter: epoch (read it with get)"}}

  # A connection's columns from its config: its URL and header templates
  # checked, its timeout and tool patterns as given (absent: the default
  # timeout, every tool) and console reachability only when set — absent
  # means the in-chain default holds. `console` is not part of the consent
  # digest (`Sanctum.ToolServerDigest`).
  defp connection_args(ctx, %{"name" => name, "config" => config}) do
    url = config["url"]
    headers = config["headers"] || %{}

    cond do
      name == "" ->
        {:error, {:invalid_argument, "Missing required parameter: name"}}

      String.contains?(name, ":") ->
        {:error,
         {:invalid_argument, "Server name cannot contain ':' (reserved for tool namespacing)"}}

      is_nil(url) or url == "" ->
        {:error, {:invalid_argument, "Missing required parameter: config.url"}}

      true ->
        with :ok <- validate_tool_patterns(config["tool_patterns"]),
             :ok <- validate_address_credentials(url),
             :ok <- validate_header_credentials(headers),
             :ok <- header_destinations(ctx, headers, url),
             :ok <- validate_create_url(url) do
          {:ok, name,
           %{
             url: url,
             headers: headers,
             timeout_ms: config["timeout_ms"],
             tool_patterns: config["tool_patterns"],
             console: config["console"] == true
           }}
        end
    end
  end

  defp server_cap(ctx) do
    case Arca.PlatformSettings.effective(ctx.instance, "max_external_servers_per_athanor") do
      {:ok, cap} when is_integer(cap) and cap >= 0 -> {:ok, cap}
      {:error, :unavailable} -> {:error, {:unavailable, "The server store"}}
    end
  end

  defp validate_create_url(url) do
    case Sanctum.Network.validate_redirect_url(url, private_policy: :operator) do
      :ok -> :ok
      {:error, reason} -> {:error, {:invalid_argument, "Invalid URL: #{reason}"}}
    end
  end

  # Names the redaction vocabulary holds for what they carry elsewhere, and
  # which carry no credential in a server's address: `state` is a sign-in's,
  # which no connection's address makes; `fields` is a vault entry's
  # material, and in an address the columns asked for; `fragment` is a
  # sign-in's return, posted by a page; `stripe` is the service's name, and
  # its keys have names of their own (`stripe_key`).
  @no_credential ~w(state fields fragment stripe)

  # The address is stored and shown as it is, so it carries no credential by
  # name. It is read by the parser that accepts it (`Prima.Network.pin/3`'s),
  # so nothing one reads is passed over by the other, and one that does not
  # read is refused. The refusal repeats nothing of it: what was typed may be
  # the key.
  defp validate_address_credentials(url) do
    with {:ok, uri} <- Prima.Network.parse_url(url),
         true <- Enum.any?(Prima.Network.parameter_names(uri), &credential_parameter?/1) do
      {:error,
       {:invalid_argument,
        "This address has a parameter whose name says it holds a key, a token, a code or a " <>
          "password. An address is stored and shown as typed, so CYFR takes none there, even " <>
          "one that is no secret. Leave the parameter out. If the server takes its key in a " <>
          "header, add the header with Edit and give its value from the Vault: vault:ENTRY."}}
    else
      false -> :ok
      {:error, _type, reason} -> {:error, {:invalid_argument, "Invalid URL: #{reason}"}}
    end
  end

  defp credential_parameter?(name),
    do: Prima.Sanitizer.sensitive_key?(name) and String.downcase(name) not in @no_credential

  # A literal value in a credential-shaped header would be persisted
  # UNENCRYPTED in connections.headers. Reject it instead of sealing —
  # `vault:NAME` references resolve host-side from the sealed vault
  # (writer-independently).
  defp validate_header_credentials(headers) when is_map(headers) do
    Enum.find_value(headers, :ok, fn {key, value} ->
      cond do
        VaultRef.unresolved_ref?(value) ->
          {:error,
           "Header '#{key}' names a reference this server does not resolve — " <>
             "use \"vault:ENTRY\" (a single-field vault entry)"}

        is_binary(value) and not VaultRef.vault_ref?(value) and
            credential_shaped_header_name?(key) ->
          {:error,
           "Header '#{key}' looks like a credential and must reference a vault entry — " <>
             "use \"vault:ENTRY\" (a single-field vault entry)"}

        true ->
          nil
      end
    end)
  end

  # A header's entry goes to this connection's URL on every connect, so the
  # definition is refused unless the entry's destination covers it
  # (`Sanctum.Vault.destination_matches?/3`, metadata only). A missing or
  # inactive entry is refused alike, and the refusal names the header,
  # never the entry.
  defp header_destinations(ctx, headers, url) do
    Enum.find_value(headers, :ok, fn {key, value} ->
      with {:vault, %{name: entry}} <- VaultRef.classify(value),
           false <- Sanctum.Vault.destination_matches?(ctx, entry, url) do
        {:error,
         {:invalid_argument,
          "Header '#{key}' names no active vault entry whose destination covers " <>
            "this connection's URL"}}
      else
        _literal_or_covered -> nil
      end
    end)
  end

  # What a header's name holds when it carries a credential, in any case.
  @credential_words ~w(token secret auth key password passwd pwd)

  defp credential_shaped_header_name?(key) do
    k = key |> to_string() |> String.downcase()
    Prima.Network.credential_header?(k) or String.contains?(k, @credential_words)
  end

  defp validate_tool_patterns(nil), do: :ok

  defp validate_tool_patterns(patterns) when is_list(patterns) do
    case Enum.reject(patterns, &Prima.ToolPattern.valid?/1) do
      [] ->
        :ok

      bad ->
        {:error,
         {:invalid_argument,
          "Invalid tool_patterns #{inspect(bad)} — use \"*\", an exact tool name, " <>
            "or a dot-boundary prefix like \"issues.*\""}}
    end
  end

  # The stored connection started (or restarted, when its row moved) and
  # its tools discovered, as the answer to a write that leaves it enabled.
  defp connect(ctx, connection) do
    changed(ctx)

    case Opus.ToolServers.ServerSupervisor.ensure_started(Servers.server_config(connection, ctx)) do
      {:ok, _pid} ->
        case Opus.ToolServers.Server.get_tools(ctx.instance, connection.name, ctx.athanor_id) do
          {:ok, tools} ->
            summary(connection, %{
              status: "ready",
              tools_discovered: length(tools),
              tool_names: Enum.map(tools, & &1["name"])
            })

          {:error, reason} ->
            summary(connection, %{status: "error", error: error_text(reason)})
        end

      {:error, reason} ->
        summary(connection, %{
          status: "error",
          error: "Failed to start server process: #{error_text(reason)}"
        })
    end
  end

  defp summary(connection, extra) do
    Map.merge(
      %{
        id: connection.id,
        name: connection.name,
        url: connection.url,
        epoch: connection.epoch
      },
      extra
    )
  end

  # A server's own sentence as it wrote it; any other reason as the
  # table's sentence — a start failure can carry the row's configuration,
  # and a term is never spelled back.
  defp error_text(reason) when is_binary(reason), do: reason

  # Another party's words get the one treatment wherever they are taken:
  # treated as foreign (`Prima.Sanitizer.foreign/2`) and carried on a line
  # of their own under CYFR's (`Prima.Refusal.said/2`), which a page draws
  # with `said_line` and a command line prints as it is.
  defp error_text(%Prima.Refusal{reason: {:outside_error, _words} = reason}),
    do: error_text(reason)

  defp error_text({:outside_error, words}) when is_binary(words),
    do: Prima.Refusal.said("The server", Prima.Sanitizer.foreign(words))

  defp error_text(reason), do: Sanctum.Refusals.render(reason)

  # The row is deleted first, at the id and epoch read; stopping the
  # process then ends what it ran. A call that names the row it was drawn
  # for (`id`) removes that row alone: another row under the name is no
  # longer the connection it was asked for, and the delete's own statement
  # compares the id again, so one made after this read is refused there.
  # Its answer names what it removed, as the statement took it.
  defp handle_delete(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, stored} <- stored(ctx, name),
         :ok <- still_shown(stored, args) do
      case Arca.ConnectionStorage.delete(
             Sanctum.Context.actor(ctx),
             name,
             %{id: stored.id, epoch: stored.epoch}
           ) do
        {:ok, connection} ->
          stop_process(ctx, name)
          changed(ctx)
          {:ok, %{deleted: name, id: connection.id}}

        {:error, :not_found} ->
          {:error, {:not_found, "Server", name}}

        {:error, :stale_epoch} ->
          {:error,
           {:conflict, "Server '#{name}' changed since it was read — read it again and retry"}}

        {:error, reason} ->
          Logger.warning(
            "[Opus.ToolServers.Provider] failed to delete a connection: #{inspect(reason)}"
          )

          {:error, {:unavailable, "The server store"}}
      end
    end
  end

  defp still_shown(%{id: id}, %{"id" => id}), do: :ok

  defp still_shown(%{name: name}, %{"id" => shown}) when is_binary(shown),
    do:
      {:error,
       {:conflict,
        "'#{name}' is no longer the connection this was asked for, so nothing was taken. " <>
          "Read it again and retry."}}

  defp still_shown(_stored, _args), do: :ok

  defp handle_list(ctx) do
    case Arca.ConnectionStorage.list(Sanctum.Context.actor(ctx)) do
      {:ok, connections} ->
        listed =
          Enum.map(connections, fn connection ->
            # Listing reads; it does not connect. A connection never used
            # reports :disconnected here — invocation (and get, which
            # reports the live tool catalogue) starts it on demand.
            status = live_status(connection, ctx)

            %{
              name: connection.name,
              id: connection.id,
              epoch: connection.epoch,
              url: connection.url,
              enabled: connection.enabled,
              status: format_status(status),
              tool_count: format_tool_count(status),
              # The vault entries this connection's headers draw on, by
              # name only — so an entry can show who consumes it before
              # someone revokes it out from under a connection.
              vault_refs: vault_refs(connection)
            }
          end)

        {:ok, %{connections: listed, count: length(listed)}}

      {:error, reason} ->
        Logger.warning(
          "[Opus.ToolServers.Provider] failed to list connections: #{inspect(reason)}"
        )

        {:error, {:unavailable, "The server store"}}
    end
  end

  defp handle_get(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, connection} <- stored(ctx, name) do
      # An enabled connection is started, so its status reflects reality.
      if connection.enabled do
        Opus.ToolServers.ServerSupervisor.ensure_started(Servers.server_config(connection, ctx))
      end

      status = live_status(connection, ctx)

      tools =
        with %{status: :ready} <- status,
             {:ok, tools} <-
               Opus.ToolServers.Server.get_tools(ctx.instance, name, ctx.athanor_id) do
          tools
        else
          _ -> []
        end

      {:ok,
       Map.merge(summary(connection, %{}), %{
         enabled: connection.enabled,
         config: readable_config(connection),
         status: format_status(status),
         server_info: format_server_info(status),
         tools: tools
       })}
    end
  end

  defp handle_test(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, connection} <- stored(ctx, name) do
      if connection.enabled do
        case reinitialized(ctx, connection) do
          {:ok, _status} ->
            status = Opus.ToolServers.Server.status(ctx.instance, name, ctx.athanor_id)

            {:ok,
             %{
               name: name,
               status: format_status(status),
               tool_count: format_tool_count(status),
               server_info: format_server_info(status)
             }}

          # A failed probe is the server's own words, as it gave them,
          # whether its process did not start or it did not answer.
          {:error, {:start, reason}} ->
            {:error, error_text(reason)}

          {:error, reason} ->
            {:error, error_text(reason)}
        end
      else
        {:error, disabled(name)}
      end
    end
  end

  # One connection by name, or every enabled one by all: true, never
  # both; a call that names neither, or a blank name, refreshes nothing.
  defp handle_refresh(ctx, args) do
    case args do
      %{"name" => name} = args when is_binary(name) and not is_map_key(args, "all") ->
        if String.trim(name) == "", do: {:error, unnamed_refresh()}, else: refresh_one(ctx, name)

      %{"all" => true} = args when not is_map_key(args, "name") ->
        refresh_all(ctx)

      _ ->
        {:error, unnamed_refresh()}
    end
  end

  # A name blank after trimming is no name, as an empty one is.
  defp unnamed_refresh,
    do:
      {:invalid_argument,
       "Name one connection to refresh, or send all: true for every enabled one, not both"}

  defp refresh_one(ctx, name) do
    with {:ok, connection} <- stored(ctx, name) do
      if connection.enabled do
        case reinitialized(ctx, connection) do
          {:ok, _} ->
            Proxy.invalidate_external_tools_cache(ctx)
            {:ok, %{refreshed: [name]}}

          {:error, {:start, reason}} ->
            {:error, "Failed to start server '#{name}': #{error_text(reason)}"}

          {:error, reason} ->
            {:error, "Failed to refresh #{name}: #{error_text(reason)}"}
        end
      else
        {:error, disabled(name)}
      end
    end
  end

  # The connection's process started from its row, then initialized
  # again; a start that fails is `{:error, {:start, reason}}`.
  defp reinitialized(ctx, connection) do
    case Opus.ToolServers.ServerSupervisor.ensure_started(Servers.server_config(connection, ctx)) do
      {:ok, _pid} ->
        Opus.ToolServers.Server.reinitialize(ctx.instance, connection.name, ctx.athanor_id)

      {:error, reason} ->
        {:error, {:start, reason}}
    end
  end

  # Every enabled connection, in parallel with a concurrency limit.
  defp refresh_all(ctx) do
    case Arca.ConnectionStorage.list(Sanctum.Context.actor(ctx)) do
      {:ok, connections} ->
        results =
          connections
          |> Enum.filter(& &1.enabled)
          |> Task.async_stream(
            fn connection ->
              result =
                case reinitialized(ctx, connection) do
                  {:error, {:start, reason}} -> {:error, reason}
                  answer -> answer
                end

              {connection.name, result}
            end,
            max_concurrency: 10,
            timeout: 60_000,
            on_timeout: :kill_task,
            ordered: false
          )
          |> Enum.map(fn
            {:ok, {name, {:ok, _}}} -> {name, :ok}
            {:ok, {name, {:error, reason}}} -> {name, {:error, reason}}
            {:exit, reason} -> {"unknown", {:error, reason}}
          end)

        refreshed = for {name, :ok} <- results, do: name
        # Client-visible, so it says what failed and not what the refusal
        # was carrying — an OAuth refresh reason can quote the material it
        # could not use.
        failed =
          for {name, {:error, r}} <- results do
            Logger.warning(
              "[Opus.ToolServers.Provider] refresh failed for #{name}: #{inspect(r)}"
            )

            %{name: name, error: Sanctum.Refusals.render(r)}
          end

        if refreshed != [], do: Proxy.invalidate_external_tools_cache(ctx)

        {:ok, %{refreshed: refreshed, failed: failed}}

      {:error, reason} ->
        Logger.warning(
          "[Opus.ToolServers.Provider] failed to list connections: #{inspect(reason)}"
        )

        {:error, {:unavailable, "The server store"}}
    end
  end

  # A disabled connection is started by nothing: enabling it is the one
  # way back.
  defp disabled(name),
    do: {:invalid_argument, "Server '#{name}' is disabled — enable it first"}

  # A connection already in the state asked for changes nothing, as a
  # program does: no epoch, no stop, answered `changed: false`.
  defp handle_enable_disable(ctx, args, enabled) do
    action_name = if enabled, do: "enable", else: "disable"

    with {:ok, name} <- name_arg(args) do
      case Arca.ConnectionStorage.set_enabled(Sanctum.Context.actor(ctx), name, enabled) do
        {:ok, {connection, false}} ->
          {:ok, toggled(connection, action_name, false)}

        {:ok, {connection, true}} ->
          # The row's epoch moved, so a running process no longer matches
          # it; a disabled connection is not started again.
          stop_process(ctx, name)
          changed(ctx)
          {:ok, toggled(connection, action_name, true)}

        {:error, :not_found} ->
          {:error, {:not_found, "Server", name}}

        {:error, reason} ->
          {:error, "Failed to #{action_name} server: #{error_text(reason)}"}
      end
    end
  end

  defp toggled(connection, action_name, changed?),
    do: %{
      name: connection.name,
      enabled: connection.enabled,
      epoch: connection.epoch,
      action: "#{action_name}d",
      changed: changed?
    }

  defp name_arg(%{"name" => name}) when is_binary(name) and name != "", do: {:ok, name}
  defp name_arg(_args), do: {:error, {:invalid_argument, "Missing required parameter: name"}}

  defp stop_process(ctx, name),
    do: Opus.ToolServers.ServerSupervisor.stop(ctx.instance, name, ctx.athanor_id)

  defp changed(ctx) do
    Proxy.invalidate_external_tools_cache(ctx)
    broadcast_changed(ctx)
  end

  # The config as `get` shows it: everything except the literal value of a
  # header. `connections.headers` is not an encrypted column, and create
  # refuses a literal only in a header whose NAME looks like a credential —
  # a denylist that "x-hub" and "x-signature" walk past. Header names and
  # `vault:` binding names are the operator's wiring; literal values are
  # not shown.
  defp readable_config(connection) do
    %{
      "headers" => Map.new(connection.headers || %{}, &redact_header/1),
      "timeout_ms" => connection.timeout_ms || Servers.default_timeout_ms()
    }
    |> put_present("tool_patterns", connection.tool_patterns)
    |> put_present("console", if(connection.console, do: true))
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # A vault template names a vault entry, which is the binding an operator
  # needs to see; anything else is a literal and only its presence is
  # reported.
  defp redact_header({name, value}) do
    if VaultRef.vault_ref?(value), do: {name, value}, else: {name, "[set]"}
  end

  # The vault entry names a connection's header templates reference.
  defp vault_refs(connection) do
    (connection.headers || %{})
    |> VaultRef.names()
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A disabled row is stopped whatever a process stopping for it last
  # said: nothing starts it again until it is enabled.
  defp live_status(%{enabled: false}, _ctx), do: :stopped

  defp live_status(connection, ctx),
    do: Opus.ToolServers.Server.status(ctx.instance, connection.name, ctx.athanor_id)

  defp format_status(:stopped), do: "stopped"
  defp format_status(%{status: status}), do: to_string(status)
  defp format_status(:disconnected), do: "disconnected"
  defp format_status(_), do: "unknown"

  defp format_tool_count(%{tool_count: count}), do: count
  defp format_tool_count(_), do: 0

  defp format_server_info(%{server_info: info}), do: info
  defp format_server_info(_), do: nil

  # Publish the change for both console and MCP subscription clients.
  defp broadcast_changed(ctx) do
    actor = Sanctum.Context.actor(ctx)

    Cyfr.Bus.broadcast(
      actor,
      Cyfr.Bus.connections(actor),
      Cyfr.Bus.Connections.new(actor, :changed)
    )
  end
end
