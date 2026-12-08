# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.External.Provider do
  @moduledoc """
  The `mcp_servers` tool: the operator's external MCP server connections —
  create, update, delete, list, get, test, refresh, enable, disable,
  restart.

  A row is one of two kinds, named by its transport:

    * `http` — a tool server elsewhere: a URL and a header map that may
      name vault entries;
    * `program` — a program CYFR runs: one command and an env map whose
      credentials are vault templates (`Opus.Programs.Definition`), which
      the backends service runs. Its mark says how it is spoken to: `mcp`,
      Emissary speaking MCP over its session and offering its tools, or
      `driven`, a program a person or a brain runs, never MCP.

  A program also carries its settings, stored as columns of its row
  (`Opus.Programs.Definition.validate_row/1`): its mark, its home
  (`scratch`, or `kept`: the row's own folder, which survives its
  sessions and is retired with the row), a kept home's disk bound and the
  hosts it may reach (none named: every public host). No row names a
  memory bound: a config naming `memory_bytes` is refused. A program is
  refused when this server runs no programs controller (`Opus.Programs`).

  `open` starts any program row's command,
  followed by the words the person typed, on a terminal as a session the
  server owns for the person (`Opus.Programs.start/3`), every later act on
  which reaches `Opus.Programs` directly under the same person's
  standing; `reset_home` empties a kept program's home under the same
  uid, and is refused `conflict` while the program starts in it or an
  earlier change of it has not finished; `upgrade` runs the program's
  own updater in a brain's row's folder, or its vendor's installer when
  the program is missing there (`Opus.Brain.update/3`), for the row the
  caller's page showed, by its id and epoch, and answers the versions
  before and after, `before` nil for an install, or the driver's words,
  the updater's own among them, to that caller alone. `sign_in` starts
  the program's own login there (`Opus.Brain.sign_in/3`) and answers its
  page, `auth_link`, its way and, for a device code, the `code` to enter
  on it; `sign_in_code` hands the login the code the page showed, or
  none, and answers once the program's own account answer, read after
  the login's end, says it signed in (`Opus.Brain.code/4`). The page and the code pass
  through to the caller and the login under names every log redacts
  (`Prima.Sanitizer`), and nothing keeps them. Each is a person's act:
  interactive, admin. `test` of a brain's row sends the program one short
  message (`Opus.Brain.check/3`) and answers `ready` or `refused`.

  `remove_disk` is a platform administrator's (`scope: :platform`):
  the removal of an archived person's disk, every kept folder of theirs
  and their `/work`, decided by `Opus.Programs.remove_disk/2` under the
  administrator's fresh confirmation, and answered in their words here.
  `removed` and `removing` are its results; a `conflict` and a refusal
  before anything was sent change nothing; and an answer that did not
  come is `uncertain`, never done and never failed.

  Both carry the tool patterns the server is allowed to offer at all. Every
  action but `list` is `permission: :admin`, because it reads or changes
  where this server sends requests, what the backends service runs and
  which stored credential rides along; the listing (names, transport,
  status and the vault entries a server reads) is open to any
  authenticated caller.

  `create` and `update` are also `consent: :interactive`: a definition
  binds vault entries to a command, a URL or headers, and the server
  unseals those entries by name whenever it starts, so defining or changing
  one is a person's act in an interactive session, like `vault.create` and
  `profile.grant`. An admin API key operates saved servers — get, test,
  refresh, restart, enable, disable, delete — and defines none. No action
  is reachable from a running chain.

  A program's definition is also a sensitive change (`program_definition`
  in `Sanctum.Pairing`'s table), confirmed by the person whatever surface
  asks, decided by what the row is and what it becomes: becoming a
  program, by an add or by an update of a tool server elsewhere, is an
  addition; a program whose definition an update moves
  (`Sanctum.ToolServerDigest.definition/1`, the digest its grants are
  bound at, so they ask again) is a change; a program that stops being
  one, by its delete or by an update to a tool server elsewhere, is its
  removal, which names every grant that stands on it and will ask again.
  The confirmation shows and binds the whole definition and the row it
  changes, its id and epoch (`definition_change/4`), so one given for
  `TOKEN=vault:personal` does not admit `TOKEN=vault:work`, and the write
  carries that id and epoch into the storage transaction, which refuses
  another row or a row written since. A re-save that moves nothing asks
  nothing, and a tool server elsewhere that stays one asks none.

  Deleting any row, a tool server elsewhere's too, blocks every profile
  whose grant stands on it (`Arca.McpServerStorage.delete/3`), so a
  grant of a server that is gone asks again rather than refusing at use.
  `get` names those grants (`grants`, `Sanctum.Mount.granted_to/2`), the
  ones a change's or a removal's confirmation names too.

  `create` and `update` refuse a definition whose header names no active
  vault entry with a destination covering the server's URL, or whose
  env names no active disclosed entry, reading the entries'
  metadata and unsealing nothing; the refusal names the header or the
  variable, never the entry. A connect holds the entries to the same
  rules again (`Sanctum.VaultReader.unseal_for/4`, `unseal_disclosed/2`),
  so a row changed underneath sends nothing outside them.

  The servers one athanor may hold is the platform setting
  `max_external_servers_per_athanor` (0 is no ceiling), read at each
  create and handed to `Arca.McpServerStorage.insert/2`, which counts the
  athanor's servers and inserts in one transaction under the athanor's row
  lock.

  Every write raises the row's epoch. `update` names the epoch it read and
  is refused when the row has moved on. A write that changes what runs —
  update, delete, disable, restart — stops the server's process, which
  releases a program on the backends service; the next use starts it
  again at the new epoch. A removed program's sessions end and its kept
  home is retired (`Emissary.External.Reconciler.row_deleted/3`), whether
  its row was deleted or made a tool server elsewhere.

  A literal credential in a credential-shaped header is refused rather than
  sealed — `mcp_servers.config_json` is not an encrypted column, and a token
  written there would sit in plaintext. `vault:<name>` is the way in.

  What the connected servers' *tools* then do lives next door:
  `Emissary.External.Proxy` discovers and dispatches them, and both
  modules build their connection config from
  `Emissary.External.Servers`.
  """

  @behaviour Prima.Provider

  require Logger

  @impl true
  def service, do: "emissary"

  alias Emissary.External.Proxy
  alias Emissary.External.Servers
  alias Opus.Programs.Definition
  alias Prima.VaultRef
  alias Sanctum.Context

  @impl true
  def tools, do: [definition()]

  # The one stream MCP `subscriptions/listen` serves: the athanor's
  # servers or their tool lists changed. It carries the change's kind and
  # nothing else, takes no subject, and a grant on it lives no longer than
  # the longest subscription window an operator may set (24 hours).
  @impl true
  def streams do
    [
      %Prima.Provider.Stream{
        name: "mcp_servers.changes",
        topic: :mcp_servers,
        projection: ["kind"],
        deadline_bound: 86_400
      }
    ]
  end

  # The gate casts the arguments against `definition/0` first
  # (`Prima.Operation.cast/2`): the action is one this tool declares,
  # every required argument is present and of its declared type, and an
  # enumerated one, a config's transport among them, holds one of its values.
  @impl true
  def handle("mcp_servers", %Context{} = ctx, %{"action" => action} = args),
    do: dispatch(action, ctx, args)

  # The names a person reads for the details a program definition's
  # confirmation carries (`definition_change/5`).
  @program_labels %{
    "becomes" => "Becomes the tool server at",
    "becomes_headers" => "Its headers",
    "command" => "Command",
    "environment" => "Environment",
    "folder" => "Folder",
    "grants_asking_again" => "Grants that ask again",
    "home_max_bytes" => "Folder size limit",
    "hosts" => "Hosts it may reach",
    "mark" => "Kind"
  }

  @doc "The tool definition: name, annotations (the gate), and input schema."
  @spec definition() :: map()
  def definition do
    alias Prima.{Arg, Operation}
    # The listing (every row's name, id and epoch, transport, status and
    # the vault entries it reads, and a brain's row's known version and
    # sign-in) is open to any authenticated caller; a server's connection
    # config is the operator's. Neither is a chain capability: a
    # reagent uses the connected servers' TOOLS through its authority
    # grants, it never reads the wiring behind them.
    config_arg =
      Arg.new(
        "config",
        {:record,
         [
           Arg.new("command", :string,
             description:
               "A program's command, run by a shell on the backends service. It never names a vault entry."
           ),
           Arg.new("env", {:map, Arg.new(nil, :string)},
             description:
               "A program's environment. Every value is 'vault:ENTRY' naming a disclosed entry except NODE_ENV, LOG_LEVEL, TZ, LANG, LC_ALL, NO_COLOR and DEBUG, which may be literals."
           ),
           Arg.new("console", :boolean,
             description:
               "Allow this server's tools to be called from the console (external plane). Default false: proxied tools are reachable only from inside a chain."
           ),
           Arg.new("headers", {:map, Arg.new(nil, :string)},
             description:
               "HTTP headers (http). Use 'vault:ENTRY' or 'Bearer vault:ENTRY' to reference a single-field vault entry whose destination covers this server's URL."
           ),
           Arg.new("timeout_ms", :integer,
             description: "Request timeout in milliseconds (default: 30000)"
           ),
           Arg.new("tool_patterns", {:array, Arg.new(nil, :string)},
             description: "The tools the server may offer (default: all)"
           ),
           Arg.new("transport", :string,
             description:
               "http (default): a tool server elsewhere, at a URL. program: a program CYFR runs on the backends service.",
             enum: ["http", "program"]
           ),
           Arg.new("mark", :string,
             description:
               "How a program is spoken to: mcp, CYFR speaks MCP to it and offers its tools; driven, a person or a brain runs it.",
             enum: ["mcp", "driven"]
           ),
           Arg.new("home", :string,
             description:
               "A program's home: scratch (default), scrubbed at retirement, or kept, the program's own folder, kept until the program is deleted.",
             enum: ["scratch", "kept"]
           ),
           Arg.new("home_max_bytes", :integer,
             description:
               "A kept home's disk bound in bytes (default: none beyond the homes volume)."
           ),
           Arg.new("hosts", {:array, Arg.new(nil, :string)},
             description:
               "A program's network list: the only hosts it reaches beside the deployment's private hosts, at most 32 exact hostnames (no wildcard, scheme or port), resolved each time it starts. A name sharing an address with another admits that other. Default: every public host."
           ),
           Arg.new("url", :string, description: "MCP server endpoint URL (http)")
         ]},
        required: true,
        description: "Server configuration (required for create; update replaces it whole)"
      )

    Operation.tool(
      [
        Operation.new(
          "mcp_servers",
          "create",
          "Create mcp servers",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Server name (required for every action but list; refresh without one refreshes every enabled server)"
            ),
            config_arg
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          permission: :admin,
          words: %{
            title: "Add the program",
            sentence: "It runs on this CYFR as listed.",
            labels: @program_labels
          }
        ),
        Operation.new(
          "mcp_servers",
          "update",
          "Update mcp servers",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Server name (required for every action but list; refresh without one refreshes every enabled server)"
            ),
            config_arg,
            Arg.new("epoch", :integer,
              required: true,
              description:
                "The epoch the caller read with get (required for update; refused when the server has changed since)"
            ),
            Arg.new("keep_headers", {:array, Arg.new(nil, :string)},
              description:
                "Headers of a tool server that keep the value stored at that epoch, which get shows as [set] and never answers; a name kept is not also given in config.headers"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          permission: :admin,
          words: %{
            title: "Change the program",
            sentence: "It changes to what is listed.",
            labels: @program_labels
          }
        ),
        Operation.new(
          "mcp_servers",
          "delete",
          "Delete mcp servers",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Server name (required for every action but list; refresh without one refreshes every enabled server)"
            )
          ],
          kind: :destructive,
          planes: [:external],
          permission: :admin,
          words: %{
            title: "Remove the program",
            sentence: "It stops, and what was granted it asks again.",
            labels: @program_labels
          }
        ),
        Operation.new("mcp_servers", "list", "List mcp servers", [],
          kind: :read,
          planes: [:external]
        ),
        Operation.new(
          "mcp_servers",
          "get",
          "Get mcp servers",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Server name (required for every action but list; refresh without one refreshes every enabled server)"
            )
          ],
          kind: :read,
          planes: [:external],
          permission: :admin
        ),
        Operation.new(
          "mcp_servers",
          "test",
          "Test a tool server or a program",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Server name (required for every action but list; refresh without one refreshes every enabled server)"
            )
          ],
          kind: :execute,
          planes: [:external],
          permission: :admin
        ),
        Operation.new(
          "mcp_servers",
          "refresh",
          "Refresh mcp servers",
          [
            Arg.new("name", :string,
              description:
                "Server name (required for every action but list; refresh without one refreshes every enabled server)"
            )
          ],
          kind: :write,
          planes: [:external],
          permission: :admin
        ),
        Operation.new(
          "mcp_servers",
          "enable",
          "Enable mcp servers",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Server name (required for every action but list; refresh without one refreshes every enabled server)"
            )
          ],
          kind: :write,
          planes: [:external],
          permission: :admin
        ),
        Operation.new(
          "mcp_servers",
          "disable",
          "Disable mcp servers",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Server name (required for every action but list; refresh without one refreshes every enabled server)"
            )
          ],
          kind: :write,
          planes: [:external],
          permission: :admin
        ),
        Operation.new(
          "mcp_servers",
          "restart",
          "Restart mcp servers",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Server name (required for every action but list; refresh without one refreshes every enabled server)"
            )
          ],
          kind: :write,
          planes: [:external],
          permission: :admin
        ),
        Operation.new(
          "mcp_servers",
          "open",
          "Open a program on a terminal",
          [
            Arg.new("name", :string,
              required: true,
              description: "The program's server name; its command runs in its own folder"
            ),
            Arg.new("terminal_args", {:array, Arg.new(nil, :string)},
              description:
                "Words to follow the program's command, as a person typed them (at most 64)"
            ),
            Arg.new("rows", :integer, description: "The terminal's rows, 1 to 1000 (default 24)"),
            Arg.new("cols", :integer,
              description: "The terminal's columns, 1 to 1000 (default 80)"
            )
          ],
          kind: :execute,
          planes: [:external],
          consent: :interactive,
          permission: :admin
        ),
        Operation.new(
          "mcp_servers",
          "upgrade",
          "Update a program with its own updater, or install it",
          [
            Arg.new("name", :string,
              required: true,
              description: "The program's server name; a program CYFR drives"
            ),
            Arg.new("id", :string,
              required: true,
              description:
                "The row's id as the caller read it; another row of the name is refused"
            ),
            Arg.new("epoch", :integer,
              required: true,
              description: "The row's epoch as the caller read it; a row changed since is refused"
            )
          ],
          kind: :execute,
          planes: [:external],
          consent: :interactive,
          permission: :admin
        ),
        Operation.new(
          "mcp_servers",
          "sign_in",
          "Start a program's sign-in",
          [
            Arg.new("name", :string,
              required: true,
              description: "The program's server name; a program CYFR drives"
            ),
            Arg.new("id", :string,
              required: true,
              description:
                "The row's id as the caller read it; another row of the name is refused"
            ),
            Arg.new("epoch", :integer,
              required: true,
              description: "The row's epoch as the caller read it; a row changed since is refused"
            )
          ],
          kind: :execute,
          planes: [:external],
          consent: :interactive,
          permission: :admin
        ),
        Operation.new(
          "mcp_servers",
          "sign_in_code",
          "Finish a program's sign-in",
          [
            Arg.new("name", :string,
              required: true,
              description: "The program's server name, whose sign-in this caller started"
            ),
            Arg.new("id", :string,
              required: true,
              description:
                "The row's id as the caller read it; another row of the name is refused"
            ),
            Arg.new("epoch", :integer,
              required: true,
              description: "The row's epoch as the caller read it; a row changed since is refused"
            ),
            Arg.new("code", :string,
              description:
                "The code the sign-in page showed, for a sign-in that takes one; none for the others"
            )
          ],
          kind: :execute,
          planes: [:external],
          consent: :interactive,
          permission: :admin
        ),
        Operation.new(
          "mcp_servers",
          "reset_home",
          "Reset a program's kept home",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "The program's server name; its kept home is emptied, under the same uid"
            )
          ],
          kind: :destructive,
          planes: [:external],
          consent: :interactive,
          permission: :admin
        ),
        Operation.new(
          "mcp_servers",
          "remove_disk",
          "Remove a person's disk",
          [
            Arg.new("person", :string,
              required: true,
              description:
                "The id (usr_…) of a person whose athanor is archived; their files in /work, " <>
                  "every program's folder and those programs' sign-ins are removed"
            )
          ],
          scope: :platform,
          kind: :destructive,
          planes: [:external],
          words: %{
            title: "Remove the disk of",
            sentence:
              "Their files, their programs' folders and those programs' sign-ins go, and this cannot be undone.",
            labels: %{
              "consequences" => "What goes",
              "name" => "Person"
            }
          }
        )
      ],
      description:
        "Manage programs and tool servers: tool servers elsewhere over HTTP (Notion, GitHub, custom servers) and programs CYFR runs on the backends service (npx packages), each marked mcp (CYFR offers its tools) or driven (a person or a brain runs it). Create, update, delete, enable/disable, restart and test them; open a program on a terminal, reset its home, install or update it and sign it in; and, as a platform administrator, remove an archived person's disk. A tool server's and an mcp program's tools appear in tools/list as server_name:tool_name.",
      title: "Programs"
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
  defp dispatch("restart", ctx, args), do: handle_restart(ctx, args)
  defp dispatch("open", ctx, args), do: handle_open(ctx, args)
  defp dispatch("reset_home", ctx, args), do: handle_reset_home(ctx, args)
  defp dispatch("upgrade", ctx, args), do: handle_upgrade(ctx, args)
  defp dispatch("sign_in", ctx, args), do: handle_sign_in(ctx, args)
  defp dispatch("sign_in_code", ctx, args), do: handle_sign_in_code(ctx, args)
  defp dispatch("remove_disk", ctx, args), do: handle_remove_disk(ctx, args)

  # ============================================================================
  # Action Handlers
  # ============================================================================

  # The cap is read at the write and counted in the insert's own
  # transaction. A cap the store cannot answer refuses: the setting refuses
  # a stale value, and no fallback number stands in for it.
  defp handle_create(ctx, args) do
    with {:ok, name, attrs} <- server_args(ctx, args),
         {:ok, cap} <- server_cap(ctx),
         :ok <- confirm_change(ctx, name, nil, attrs) do
      attrs = Map.merge(attrs, %{name: name, cap: cap})

      case Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), attrs) do
        {:ok, server} ->
          {:ok, ctx |> connect(server) |> with_warnings(server)}

        {:error, :exists} ->
          {:error, {:conflict, "Server '#{name}' already exists — change it with update"}}

        {:error, :server_cap} ->
          {:error, "Maximum server limit (#{cap}) reached"}

        {:error, reason} ->
          Logger.warning(
            "[Emissary.External.Provider] failed to save server config: #{inspect(reason)}"
          )

          {:error, {:unavailable, "The server store"}}
      end
    end
  end

  # The connection config is replaced whole, at the epoch the caller read;
  # whether the server is enabled is kept. A header named in
  # `keep_headers` takes the value the row stores at that epoch, so a
  # literal the caller was never shown survives the replacement; the
  # update's own epoch check refuses it should the row move meanwhile.
  defp handle_update(ctx, args) do
    with {:ok, epoch} <- epoch_arg(args),
         {:ok, args} <- kept_headers(ctx, args, epoch),
         {:ok, name, attrs} <- server_args(ctx, args),
         {:ok, stored} <- stored_at(ctx, name, epoch),
         :ok <- confirm_change(ctx, name, stored, attrs) do
      case Arca.McpServerStorage.update(
             Sanctum.Context.actor(ctx),
             name,
             attrs,
             %{id: stored.id, epoch: epoch}
           ) do
        {:ok, %{enabled: true} = server} ->
          stop_process(ctx, name)
          after_change(ctx, stored, server)
          {:ok, ctx |> connect(server) |> with_warnings(server)}

        {:ok, server} ->
          stop_process(ctx, name)
          after_change(ctx, stored, server)
          changed(ctx)
          {:ok, server |> summary(%{status: "disabled"}) |> with_warnings(server)}

        {:error, :not_found} ->
          {:error, {:not_found, "Server", name}}

        {:error, :stale_epoch} ->
          {:error,
           {:conflict,
            "Server '#{name}' changed since epoch #{epoch} — read it again with get and retry"}}

        {:error, :driver_fixed} ->
          {:error, {:invalid_argument, driver_fixed(name, stored)}}

        {:error, :folder_kept} ->
          {:error,
           {:invalid_argument,
            "Program '#{name}' keeps the records of its sessions in its folder, so its " <>
              "folder stays. Remove the program to remove them."}}

        {:error, reason} ->
          Logger.warning(
            "[Emissary.External.Provider] failed to update server config: #{inspect(reason)}"
          )

          {:error, {:unavailable, "The server store"}}
      end
    end
  end

  # A kept program's folder holds the records of the sessions its driver's
  # harness ran, which only that driver removes (`Arca.McpServerStorage.update/4`).
  defp driver_fixed(name, stored) do
    driver = Arca.McpServerStorage.driver(stored)

    "Program '#{name}' keeps the records of the sessions it ran with #{driver}, so its " <>
      "command must still start with #{driver}. Add a new program to run another one."
  end

  # A program made a tool server elsewhere is removed as a program: its
  # sessions end and its folder is retired, as its delete does. A program
  # whose confirmed definition moved ends its sessions the same way and
  # keeps its folder, so no session runs on under the old definition.
  defp after_change(ctx, %{transport: "program"} = stored, %{transport: "http"}),
    do: Emissary.External.Reconciler.row_deleted(ctx.instance, ctx.athanor_id, stored)

  defp after_change(ctx, %{transport: "program"} = stored, %{transport: "program"} = server) do
    if same_definition?(stored, server),
      do: :ok,
      else: Opus.Programs.end_mounts(ctx.instance, ctx.athanor_id, stored.id)
  end

  defp after_change(_ctx, _stored, _server), do: :ok

  defp kept_headers(_ctx, %{"keep_headers" => []} = args, _epoch), do: {:ok, args}

  defp kept_headers(ctx, %{"keep_headers" => names, "name" => name} = args, epoch)
       when is_list(names) and is_binary(name) do
    config = args["config"] || %{}
    given = Map.get(config, "headers") || %{}

    with {:ok, %{transport: "http", epoch: ^epoch} = server} <- stored_for_keep(ctx, name),
         stored = Arca.McpServerStorage.config(server)["headers"] || %{},
         :ok <- keepable(names, stored, given) do
      kept = Map.take(stored, names)
      {:ok, put_in(args, ["config", "headers"], Map.merge(given, kept))}
    else
      {:ok, %{transport: "http"}} ->
        {:error,
         {:conflict,
          "Server '#{name}' changed since epoch #{epoch} — read it again with get and retry"}}

      {:ok, _program} ->
        {:error, {:invalid_argument, "Only a tool server's headers are kept: a program has none"}}

      {:error, _reason} = error ->
        error
    end
  end

  defp kept_headers(_ctx, args, _epoch), do: {:ok, args}

  # The row an update replaces, at the epoch the caller read: what its
  # confirmation is decided against.
  defp stored_at(ctx, name, epoch) do
    case stored_for_keep(ctx, name) do
      {:ok, %{epoch: ^epoch} = stored} ->
        {:ok, stored}

      {:ok, _moved} ->
        {:error,
         {:conflict,
          "Server '#{name}' changed since epoch #{epoch} — read it again with get and retry"}}

      {:error, _reason} = error ->
        error
    end
  end

  defp stored_for_keep(ctx, name) do
    case Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), name) do
      {:ok, server} -> {:ok, server}
      {:error, :not_found} -> {:error, {:not_found, "Server", name}}
      {:error, _reason} -> {:error, {:unavailable, "The server store"}}
    end
  end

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

  defp server_args(ctx, %{"name" => name, "config" => config}) do
    cond do
      name == "" ->
        {:error, {:invalid_argument, "Missing required parameter: name"}}

      String.contains?(name, ":") ->
        {:error,
         {:invalid_argument, "Server name cannot contain ':' (reserved for tool namespacing)"}}

      true ->
        with :ok <- validate_tool_patterns(config["tool_patterns"]),
             {:ok, attrs} <- transport_args(ctx, config["transport"] || "http", config) do
          {:ok, name, attrs}
        end
    end
  end

  defp transport_args(ctx, "http", config) do
    cond do
      is_nil(config["url"]) or config["url"] == "" ->
        {:error, {:invalid_argument, "Missing required parameter: config.url"}}

      Map.has_key?(config, "command") or Map.has_key?(config, "env") ->
        {:error,
         {:invalid_argument, "An http server has no command or env — use transport program"}}

      Enum.any?(Definition.program_keys(), &Map.has_key?(config, &1)) ->
        {:error,
         {:invalid_argument,
          "An http server is no program: it has no mark, home, bounds or hosts"}}

      true ->
        with :ok <- validate_header_credentials(config["headers"]),
             :ok <- header_destinations(ctx, config["headers"], config["url"]),
             :ok <- validate_create_url(config["url"]) do
          base = %{"headers" => config["headers"] || %{}}

          {:ok,
           Map.merge(no_program(), %{
             transport: "http",
             url: config["url"],
             config_json: stored_config(base, config)
           })}
        end
    end
  end

  defp transport_args(ctx, "program", config) do
    cond do
      Map.has_key?(config, "url") ->
        {:error, {:invalid_argument, "A program has no url — it runs on the backends service"}}

      Map.has_key?(config, "headers") ->
        {:error, {:invalid_argument, "A program has no headers — use env"}}

      true ->
        with :ok <- programs_available(),
             {:ok, definition} <- Definition.validate(config),
             :ok <- env_disclosures(ctx, definition),
             {:ok, columns} <- Definition.validate_row(config) do
          base = definition

          {:ok,
           Map.merge(columns, %{
             transport: "program",
             url: nil,
             config_json: stored_config(base, config)
           })}
        end
    end
  end

  defp transport_args(_ctx, transport, _config),
    do: {:error, {:invalid_argument, "Unknown transport #{inspect(transport)}"}}

  # The program columns an http row carries: none, so an update to http
  # clears what a program row held.
  defp no_program,
    do: %{
      mark: nil,
      home: "scratch",
      home_max_bytes: nil,
      hosts: nil
    }

  defp programs_available do
    if Opus.Programs.running?() do
      :ok
    else
      {:error,
       {:invalid_argument,
        "No backends service is configured — set CYFR_LOCUS_BACKENDS_URL and " <>
          "CYFR_LOCUS_BACKENDS_KEY to run programs"}}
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

  # A literal value in a credential-shaped header would be persisted
  # UNENCRYPTED in mcp_servers.config_json. Reject it instead of sealing —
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

  defp validate_header_credentials(_headers), do: :ok

  # A header's entry goes to this server's URL on every connect, so the
  # definition is refused unless the entry's destination covers it
  # (`Sanctum.Vault.destination_matches?/3`, metadata only). A missing or
  # inactive entry is refused alike, and the refusal names the header,
  # never the entry.
  defp header_destinations(ctx, headers, url) when is_map(headers) do
    Enum.find_value(headers, :ok, fn {key, value} ->
      with {:vault, %{name: entry}} <- VaultRef.classify(value),
           false <- is_binary(url) and Sanctum.Vault.destination_matches?(ctx, entry, url) do
        {:error,
         {:invalid_argument,
          "Header '#{key}' names no active vault entry whose destination covers " <>
            "this server's URL"}}
      else
        _literal_or_covered -> nil
      end
    end)
  end

  defp header_destinations(_ctx, _headers, _url), do: :ok

  # A program's environment hands its values to the process it starts, so
  # an env template names only a disclosed entry
  # (`Sanctum.Vault.disclosed?/2`, metadata only). A missing or inactive
  # entry is refused alike, and the refusal names the variable, never the
  # entry.
  defp env_disclosures(ctx, %{"env" => env}) do
    Enum.find_value(env, :ok, fn {var, value} ->
      with {:vault, %{name: entry}} <- VaultRef.classify(value),
           false <- Sanctum.Vault.disclosed?(ctx, entry) do
        {:error,
         {:invalid_argument,
          "config.env #{var} names no active disclosed vault entry; " <>
            "a program's environment takes only a disclosed entry"}}
      else
        _literal_or_disclosed -> nil
      end
    end)
  end

  defp credential_shaped_header_name?(key) do
    k = key |> to_string() |> String.downcase()

    Prima.Network.credential_header?(k) or String.contains?(k, "token") or
      String.contains?(k, "secret") or
      String.contains?(k, "auth") or String.contains?(k, "key")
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

  # The stored document: the transport's own keys, the timeout, the tool
  # patterns when given, and console reachability only when set — absent
  # means the in-chain default holds. `console` is not part of the consent
  # digest (`Sanctum.ToolServerDigest`).
  defp stored_config(base, config) do
    base
    |> Map.put("timeout_ms", config["timeout_ms"] || 30_000)
    |> then(fn stored ->
      case config["tool_patterns"] do
        nil -> stored
        patterns -> Map.put(stored, "tool_patterns", patterns)
      end
    end)
    |> then(&if(config["console"] == true, do: Map.put(&1, "console", true), else: &1))
    |> Jason.encode!()
  end

  # The stored server started (or restarted, when its row moved) and its
  # tools discovered, as the answer to a write that leaves it enabled.
  defp connect(ctx, %{mark: "driven"} = server) do
    changed(ctx)
    summary(server, %{status: "ready"})
  end

  defp connect(ctx, server) do
    changed(ctx)

    case Emissary.External.ServerSupervisor.ensure_started(Servers.server_config(server, ctx)) do
      {:ok, _pid} ->
        case Emissary.External.Server.get_tools(ctx.instance, server.name, ctx.athanor_id) do
          {:ok, tools} ->
            summary(server, %{
              status: "ready",
              tools_discovered: length(tools),
              tool_names: Enum.map(tools, & &1["name"])
            })

          {:error, reason} ->
            summary(server, %{status: "error", error: error_text(reason)})
        end

      {:error, reason} ->
        summary(server, %{
          status: "error",
          error: "Failed to start server process: #{error_text(reason)}"
        })
    end
  end

  # What the stored definition does that its administrator chose and is
  # told of (`Opus.Programs.Definition.warnings/1`): the answer
  # to a create or update and `get` carry it, empty when there is none.
  defp with_warnings(result, server), do: Map.put(result, :warnings, warnings(server))

  defp warnings(%{transport: "program"} = server),
    do: Definition.warnings(Arca.McpServerStorage.config(server))

  defp warnings(_server), do: []

  defp summary(server, extra) do
    Map.merge(
      %{
        id: server.id,
        name: server.name,
        transport: server.transport,
        mark: server.mark,
        url: server.url,
        home: server.home,
        epoch: server.epoch
      },
      extra
    )
  end

  # What the programs controller refused, in the refusal vocabulary: its
  # own refusal as it is, anything else as the act being unavailable, with
  # the reason's shape in the log and never its value.
  defp programs_refusal(reason, act) do
    if Sanctum.Refusals.known?(reason) do
      reason
    else
      Prima.LoggerContext.unexpected(__MODULE__, reason)
      {:unavailable, act}
    end
  end

  # A server's own sentence as it wrote it; any other reason as the
  # table's sentence — a start failure can carry the row's configuration,
  # and a term is never spelled back.
  defp error_text(reason) when is_binary(reason), do: reason
  defp error_text(reason), do: Sanctum.Refusals.render(reason)

  # The row is deleted first; stopping the process then releases what it
  # ran. The delete carries the row read and confirmed, its id and epoch.
  defp handle_delete(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, stored} <- program_row(ctx, name),
         :ok <- confirm_change(ctx, name, stored, nil) do
      case Arca.McpServerStorage.delete(
             Sanctum.Context.actor(ctx),
             name,
             %{id: stored.id, epoch: stored.epoch}
           ) do
        {:ok, server} ->
          stop_process(ctx, name)
          Emissary.External.Reconciler.row_deleted(ctx.instance, ctx.athanor_id, server)
          changed(ctx)
          {:ok, %{deleted: name, id: server.id}}

        {:error, :not_found} ->
          {:error, {:not_found, "Server", name}}

        {:error, :stale_epoch} ->
          {:error,
           {:conflict, "Server '#{name}' changed since it was read — read it again and retry"}}

        {:error, reason} ->
          Logger.warning(
            "[Emissary.External.Provider] failed to delete server: #{inspect(reason)}"
          )

          {:error, {:unavailable, "The server store"}}
      end
    end
  end

  # ============================================================================
  # A program's definition, confirmed
  # ============================================================================

  # A program row's definition is a sensitive change (`program_definition`,
  # `Sanctum.Pairing`), decided by what the row is (`stored`, nil for an
  # add) and what it becomes (`attrs`, nil for a delete): becoming a
  # program is an addition, a program whose definition moves is a change,
  # and a program that stops being one is its removal. Whether a program's
  # definition moved is the one rule its grants are held to: its
  # definition's digest (`Sanctum.ToolServerDigest.definition/1`), every
  # value of its record and each literal's value with it. Enabling and
  # disabling are the one exception (`handle_enable_disable/3`).
  # A confirmed change to a stored row names the grants that stand on it
  # (`Sanctum.Mount.granted_to/2`): its digest moves, so each asks again.
  defp confirm_change(ctx, name, nil, %{transport: "program"} = attrs) do
    row = Map.merge(%{id: "new", enabled: true}, attrs)
    confirmed(ctx, definition_change("mcp_servers.create", name, row, nil))
  end

  defp confirm_change(
         ctx,
         name,
         %{transport: "program"} = stored,
         %{transport: "program"} = attrs
       ) do
    row = Map.merge(stored, attrs)

    if same_definition?(stored, row),
      do: :ok,
      else: confirm_with_grants(ctx, "mcp_servers.update", name, stored, row, nil)
  end

  # A program made a tool server elsewhere is bound to both halves: the
  # program that goes and the whole definition the row becomes, so the
  # confirmation admits that outcome alone, never a delete or another
  # address.
  defp confirm_change(ctx, name, %{transport: "program"} = stored, %{transport: "http"} = attrs),
    do:
      confirm_with_grants(
        ctx,
        "mcp_servers.update",
        name,
        stored,
        stored,
        Map.merge(stored, attrs)
      )

  defp confirm_change(ctx, name, %{transport: "program"} = stored, nil),
    do: confirm_with_grants(ctx, "mcp_servers.delete", name, stored, stored, nil)

  defp confirm_change(ctx, name, stored, %{transport: "program"} = attrs),
    do:
      confirm_with_grants(ctx, "mcp_servers.create", name, stored, Map.merge(stored, attrs), nil)

  defp confirm_change(_ctx, _name, _tool_server, _tool_server_or_nothing), do: :ok

  defp confirm_with_grants(ctx, operation, name, stored, row, becomes) do
    case Sanctum.Mount.granted_to(ctx.instance, ctx.athanor_id, stored) do
      {:ok, grants} -> confirmed(ctx, definition_change(operation, name, row, grants, becomes))
      {:error, :unavailable} -> {:error, grants_unavailable(name)}
    end
  end

  defp grants_unavailable(name), do: {:unavailable, "The grants that use '#{name}'"}

  defp same_definition?(stored, row) do
    case {Sanctum.ToolServerDigest.definition(stored), Sanctum.ToolServerDigest.definition(row)} do
      {{:ok, digest}, {:ok, digest}} -> true
      _moved_or_unrecorded -> false
    end
  end

  defp confirmed(ctx, {:ok, change}) do
    case Sanctum.Consent.confirm_program_definition(ctx, change) do
      {:error, :invalid_request} -> {:error, unshowable()}
      decided -> decided
    end
  end

  defp confirmed(_ctx, {:error, _unrecorded}), do: {:error, unshowable()}

  defp unshowable,
    do:
      {:invalid_argument,
       "This program cannot be shown in full in its confirmation, so it is not asked: " <>
         "its command at most #{Prima.Confirmation.Preview.max_text()} bytes and at most " <>
         "64 environment variables."}

  @doc """
  The `program_definition` change `operation` (`mcp_servers.create`,
  `update` or `delete`) makes to the program row `row` named `name`, as
  `Sanctum.Consent.confirm_program_definition/2` takes it: what the
  confirmation shows and what it binds, from one definition.

  The row is a stored row, or the row an add or update would store (its
  `id` and `epoch` the stored row's, `"new"` and none for an add). What
  is shown is its record (`Sanctum.ToolServerDigest.recorded/1`): the
  command, and each environment variable by its name with the vault
  entry it names (`TOKEN=vault:personal`), a literal by its name alone,
  and its settings: the folder (a kept program's is the row's own,
  `"new"` until it is made; a scratch program's is `"scratch"`), the
  hosts, and the disk bound; and beside it the mark. A change to a stored
  row also names `grants`, the entries whose grant stands on the row
  and asks again (`Sanctum.Mount.granted_to/2`), `nil` for an add of a
  new row. A program made a tool server elsewhere names `becomes`, the row
  it becomes: its address and each header by its name with the entry it
  names (`becomes`, `becomes_headers`), and its definition's digest
  among the arguments, so the confirmation admits that outcome alone. The
  arguments are the same definition with the row's stored config beside
  it, so a literal's value is bound without being shown, and the row's
  id and epoch, so an approval given for one row admits no other row
  made under its name. `{:error, _}` for a row that is no program or
  whose record does not read.
  """
  @spec definition_change(String.t(), String.t(), map(), [String.t()] | nil, map() | nil) ::
          {:ok, map()} | {:error, term()}
  def definition_change(operation, name, row, grants, becomes \\ nil) do
    with {:ok, record} <- Sanctum.ToolServerDigest.recorded(row),
         {:ok, becoming, becomes_digest} <- becoming(becomes) do
      kept? = record["folder"] == "kept"

      shown =
        %{
          "command" => record["address"],
          "environment" => environment(record["env"]),
          "mark" => row.mark,
          "folder" => if(kept?, do: row.id, else: "scratch"),
          "hosts" => record["hosts"] || "every public host",
          "home_max_bytes" =>
            if(kept?,
              do: bound(record["home_max_bytes"], "the folders' volume"),
              else: "scratch folder"
            )
        }
        |> put_present("grants_asking_again", if(grants == [], do: "none", else: grants))
        |> Map.merge(becoming)

      {:ok,
       %{
         operation: operation,
         arguments:
           shown
           |> Map.merge(%{"name" => name, "config" => row.config_json, "row" => row.id})
           |> put_present("epoch", Map.get(row, :epoch))
           |> put_present("becomes_digest", becomes_digest),
         resource: name,
         details: shown
       }}
    end
  end

  # What a program made a tool server elsewhere becomes, as shown: its
  # address and each header by its name with the entry it names, a
  # literal by its name alone; and its definition's digest, which binds
  # every value, a literal's included.
  defp becoming(nil), do: {:ok, %{}, nil}

  defp becoming(row) do
    with {:ok, record} <- Sanctum.ToolServerDigest.recorded(row),
         {:ok, digest} <- Sanctum.ToolServerDigest.definition(row) do
      {:ok,
       %{"becomes" => record["address"], "becomes_headers" => environment(record["headers"])},
       digest}
    end
  end

  defp environment([]), do: "none"

  defp environment(variables) do
    Enum.map(variables, fn
      %{"name" => name, "entry" => entry} = variable ->
        "#{name}=#{scheme(variable)}vault:#{entry}"

      %{"name" => name} ->
        "#{name} (a literal, not shown)"
    end)
  end

  defp scheme(%{"scheme" => scheme}), do: scheme <> " "
  defp scheme(_variable), do: ""

  defp bound(bytes, _absent) when is_integer(bytes), do: Integer.to_string(bytes)
  defp bound(nil, absent), do: absent

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # A program is released and started again at a new epoch.
  defp handle_restart(ctx, args) do
    with {:ok, name} <- name_arg(args) do
      case Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), name) do
        {:ok, %{transport: "http"}} ->
          {:error, {:invalid_argument, "Only a program restarts — '#{name}' is http"}}

        {:ok, %{enabled: false}} ->
          {:error, disabled(name)}

        {:ok, server} ->
          case Arca.McpServerStorage.bump_epoch(
                 Sanctum.Context.actor(ctx),
                 server.id,
                 server.epoch
               ) do
            {:ok, restarted} ->
              stop_process(ctx, name)
              {:ok, ctx |> connect(restarted) |> Map.put(:action, "restarted")}

            {:error, :stale_epoch} ->
              {:error, {:conflict, "Server '#{name}' changed while restarting — retry"}}

            {:error, :not_found} ->
              {:error, {:not_found, "Server", name}}

            {:error, :not_owner} = refused ->
              refused

            {:error, _reason} ->
              {:error, {:unavailable, "The server store"}}
          end

        {:error, :not_found} ->
          {:error, {:not_found, "Server", name}}

        {:error, reason} ->
          Logger.warning("[Emissary.External.Provider] failed to get server: #{inspect(reason)}")
          {:error, {:unavailable, "The server store"}}
      end
    end
  end

  # A person's start of a program on a terminal: the session is the
  # caller's athanor's and person's (`Opus.Programs.start/3`), which every
  # later act on it reaches directly, under the same person's standing.
  defp handle_open(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, words} <- open_args(args),
         {:ok, rows} <- open_size(args, "rows", 24),
         {:ok, cols} <- open_size(args, "cols", 80),
         {:ok, server} <- program_row(ctx, name) do
      opts = %{rows: rows, cols: cols, args: words}

      case Opus.Programs.start(ctx, server.id, opts) do
        {:ok, session} -> {:ok, %{session: session, program: name}}
        {:error, reason} -> {:error, open_refusal(reason, name)}
      end
    end
  end

  # The words are wrapped as they enter, so nothing that prints this
  # process's state or a message of it prints them.
  defp open_args(%{"terminal_args" => words}) when is_list(words) do
    if Enum.all?(words, &is_binary/1),
      do: {:ok, Opus.Programs.Words.new(words)},
      else: {:error, {:invalid_argument, "terminal_args are words of text"}}
  end

  defp open_args(%{"terminal_args" => nil}), do: {:ok, Opus.Programs.Words.new([])}

  defp open_args(%{"terminal_args" => _}),
    do: {:error, {:invalid_argument, "terminal_args are words of text"}}

  defp open_args(_args), do: {:ok, Opus.Programs.Words.new([])}

  defp open_size(args, key, default) do
    case Map.get(args, key) do
      nil -> {:ok, default}
      n when is_integer(n) -> {:ok, n}
      _ -> {:error, {:invalid_argument, "#{key} is a whole number of characters"}}
    end
  end

  defp open_refusal(:not_found, name), do: {:not_found, "Server", name}

  defp open_refusal(:not_a_program, name),
    do: {:invalid_argument, "'#{name}' is a tool server elsewhere; only a program opens here"}

  defp open_refusal(:disabled, name), do: disabled(name)

  defp open_refusal(:invalid_size, _name),
    do: {:invalid_argument, "rows and cols are each 1 to 1000"}

  defp open_refusal(:invalid_args, _name),
    do:
      {:invalid_argument,
       "terminal_args are at most 64 words, each at most 4096 bytes of text with no NUL"}

  defp open_refusal(:not_standing, _name), do: :not_standing
  defp open_refusal(reason, name), do: programs_refusal(reason, "Opening #{name}")

  # Every session in the row's home ends and it is made again empty, under
  # the same uid. A home the service is still making, for a program's start
  # or an earlier change, is `conflict`: busy, told apart from a service
  # that does not answer.
  defp handle_reset_home(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, server} <- program_row(ctx, name),
         :ok <- kept(server) do
      case Opus.Programs.home(ctx.instance, ctx.athanor_id, server.id, :reset) do
        :ok ->
          {:ok, %{reset: name}}

        {:error, :conflict} ->
          {:error,
           {:conflict,
            "The program is starting or its folder is being changed. " <>
              "Try again when that has finished."}}

        {:error, reason} ->
          {:error, programs_refusal(reason, "The folder reset")}
      end
    end
  end

  # The row is read by name under the caller and must be the one their
  # page showed, by its id and epoch: a press on a page left open while the
  # row was replaced or changed runs nothing. Its answer is the versions
  # before and after, or the driver's own words.
  defp handle_upgrade(ctx, args) do
    with {:ok, name, server} <- shown_program(ctx, args) do
      case Opus.Brain.update(ctx, server.id, server.epoch) do
        {:ok, %{before: before, after: later}} ->
          {:ok, %{name: name, before: before, after: later}}

        {:error, reason} ->
          {:error, brain_refusal(reason, name, :update)}
      end
    end
  end

  # A sign-in's page and code go to the caller alone, under keys every log
  # and the request's record redact (`auth_link` and `code`,
  # `Prima.Sanitizer`), so neither is kept.
  defp handle_sign_in(ctx, args) do
    with {:ok, name, server} <- shown_program(ctx, args) do
      case Opus.Brain.sign_in(ctx, server.id, server.epoch) do
        {:ok, %{way: way, link: link, code: code}} ->
          {:ok, %{name: name, way: way, auth_link: link, code: code}}

        {:error, reason} ->
          {:error, brain_refusal(reason, name, :sign_in)}
      end
    end
  end

  defp handle_sign_in_code(ctx, args) do
    with {:ok, name, server} <- shown_program(ctx, args),
         {:ok, code} <- code_arg(args) do
      case Opus.Brain.code(ctx, server.id, server.epoch, code) do
        {:ok, %{account: account, plan: plan}} ->
          {:ok, %{name: name, account: account, plan: plan}}

        {:error, reason} ->
          {:error, brain_refusal(reason, name, :sign_in)}
      end
    end
  end

  defp code_arg(%{"code" => code}) when is_binary(code) and code != "", do: {:ok, code}
  defp code_arg(%{"code" => code}) when code in [nil, ""], do: {:ok, nil}
  defp code_arg(%{"code" => _code}), do: {:error, {:invalid_argument, "code must be a string"}}
  defp code_arg(_args), do: {:ok, nil}

  defp shown_program(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, id, epoch} <- shown_row(args),
         {:ok, server} <- program_row(ctx, name),
         :ok <- shown(server, id, epoch),
         do: {:ok, name, server}
  end

  defp shown_row(%{"id" => id, "epoch" => epoch})
       when is_binary(id) and id != "" and is_integer(epoch),
       do: {:ok, id, epoch}

  defp shown_row(_args),
    do: {:error, {:invalid_argument, "Missing required parameters: id and epoch"}}

  defp shown(%{id: id, epoch: epoch}, id, epoch), do: :ok
  defp shown(%{name: name}, _id, _epoch), do: {:error, changed_since_shown(name)}

  defp changed_since_shown(name),
    do: {:conflict, "#{name} changed since the page showed it; open Programs again."}

  # A brain's act refused, in the act's own words.
  defp brain_refusal({:refused, reason}, _name, _act), do: {:conflict, reason}
  defp brain_refusal(:row_changed, name, _act), do: changed_since_shown(name)
  defp brain_refusal(:row_not_found, name, _act), do: changed_since_shown(name)

  defp brain_refusal(reason, name, act) when reason in [:not_a_brain_row, :no_driver],
    do:
      {:invalid_argument,
       "'#{name}' is not a program CYFR drives, so CYFR does not #{act_words(act)}."}

  defp brain_refusal(:disabled, name, act),
    do: {:invalid_argument, "'#{name}' is turned off: turn it on to #{act_words(act)}."}

  defp brain_refusal(:lost, _name, :update),
    do:
      {:timeout,
       "The update's answer did not come, so whether it finished is not known. " <>
         "The version shows again after the program's next start."}

  defp brain_refusal(:lost, name, :sign_in),
    do: {:timeout, "#{name}'s sign-in did not answer in time; sign in again."}

  defp brain_refusal(:lost, name, :check),
    do: {:timeout, "#{name} did not answer CYFR's check in time."}

  defp brain_refusal(:not_signed_in, name, _act),
    do: {:conflict, "#{name}'s own account answer does not say it signed in; sign in again."}

  defp brain_refusal(:busy, name, :check),
    do: {:conflict, "A check of #{name} is under way; wait for its answer."}

  defp brain_refusal(:no_sign_in, name, _act),
    do: {:conflict, "No sign-in of #{name} is under way here; sign in again."}

  defp brain_refusal(:invalid_code, _name, _act),
    do:
      {:invalid_argument,
       "That is not a code CYFR can pass on: paste the page's code on one line."}

  defp brain_refusal(reason, name, act),
    do: programs_refusal(reason, "#{act_doing(act)} #{name}")

  defp act_words(:update), do: "update it"
  defp act_words(:sign_in), do: "sign it in"
  defp act_words(:check), do: "check it"

  defp act_doing(:update), do: "Updating"
  defp act_doing(:sign_in), do: "Signing in"
  defp act_doing(:check), do: "Checking"

  # An administrator's removal of an archived person's disk. Every answer
  # is said here, once: done, still finishing, refused with nothing
  # changed, or unknown, which is neither done nor failed.
  defp handle_remove_disk(ctx, %{"person" => person}) when is_binary(person) and person != "" do
    case Opus.Programs.remove_disk(ctx, person) do
      {:ok, %{disk: disk, name: name, threads: threads} = removal} ->
        {:ok,
         %{
           person: removal.person,
           disk: Atom.to_string(disk),
           message: disk_words(disk, whose(name)) <> threads_words(threads)
         }}

      {:error, reason} ->
        {:error, disk_refusal(reason)}
    end
  end

  defp handle_remove_disk(_ctx, _args),
    do: {:error, {:invalid_argument, "Missing required parameter: person"}}

  defp disk_words(:removed, whose), do: "#{whose} disk is removed."

  defp disk_words(:removing, whose),
    do:
      "#{whose} disk is being removed and is not finished yet. Nothing of theirs can start " <>
        "meanwhile. CYFR goes on with it, and tries again each time it starts. Ask again to see " <>
        "whether it is done."

  defp threads_words(:forgotten), do: ""

  defp threads_words(:unforgotten),
    do: " CYFR could not check every thread's saved session. Ask again to clear any that remain."

  defp disk_refusal({:not_archived, name}),
    do:
      {:conflict,
       "Only an archived athanor's disk can be removed, and #{whose(name, :mid)} athanor is open."}

  defp disk_refusal({:busy, name}),
    do:
      {:conflict,
       "Nothing was removed: something of #{whose(name, :mid)} is still starting or changing, " <>
         "or their disk is already being removed. Ask again in a minute."}

  defp disk_refusal({:unanswered, name}), do: Opus.Programs.unknown_removal(name)

  # Nothing was sent, so nothing was removed, each with its own reason:
  # no controller here to send it, no answer from the programs' machine to
  # the greeting it waited behind, or the athanor unread just before.
  defp disk_refusal(:backends_not_configured),
    do: not_sent("CYFR could not send the removal")

  defp disk_refusal(:backends_unavailable),
    do: not_sent("the programs' machine could not be reached")

  defp disk_refusal(:athanor_unread), do: not_sent("the athanor could not be read")

  # The gate's, the confirmation's and the stores' own, as they are.
  defp disk_refusal(reason), do: reason

  defp not_sent(why) do
    refusal = Prima.Refusal.classify({:unavailable, "The disk's removal"})
    %{refusal | message: "Nothing was removed: #{why}. Ask again in a minute."}
  end

  # Whose disk, by the person's @name, else as the person.
  defp whose(name), do: whose(name, :start)
  defp whose(name, _at) when is_binary(name), do: name <> "'s"
  defp whose(nil, :start), do: "The person's"
  defp whose(nil, :mid), do: "the person's"

  defp program_row(ctx, name) do
    case Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), name) do
      {:ok, server} -> {:ok, server}
      {:error, :not_found} -> {:error, {:not_found, "Server", name}}
      {:error, _reason} -> {:error, {:unavailable, "The server store"}}
    end
  end

  defp kept(%{transport: "program", home: "kept"}), do: :ok

  defp kept(%{name: name}),
    do: {:error, {:invalid_argument, "'#{name}' keeps no home: only a kept program's resets"}}

  # What is known of a brain's program, as its last start or update
  # reported it, read without asking it (`Opus.Brain.known/3`): its version
  # and its account, each nil while nothing is known. Any other row has
  # neither.
  defp known(ctx, server) do
    if Opus.Brain.brain_row?(server) do
      Map.take(Opus.Brain.known(ctx, server.id, server.epoch), [:version, :account])
    else
      %{}
    end
  end

  defp handle_list(ctx) do
    case Arca.McpServerStorage.list(Sanctum.Context.actor(ctx)) do
      {:ok, servers} ->
        server_list =
          Enum.map(servers, fn server ->
            # Listing reads; it does not connect. A server that has never
            # been used reports :disconnected here — invocation (and get,
            # which reports the live tool catalogue) starts it on demand.
            status = live_status(server, ctx)

            %{
              name: server.name,
              # The row as read, which an act on that row names (`upgrade`),
              # and whether a brain runs in it (`Opus.Brain.brain_row?/1`).
              id: server.id,
              epoch: server.epoch,
              brain: Opus.Brain.brain_row?(server),
              transport: server.transport,
              mark: server.mark,
              url: server.url,
              home: server.home,
              enabled: server.enabled,
              status: format_status(status),
              tool_count: format_tool_count(status),
              # The vault entries this server's headers and env draw on, by
              # name only — so an entry can show who consumes it before
              # someone revokes it out from under a server.
              vault_refs: vault_refs(server)
            }
            |> Map.merge(known(ctx, server))
          end)

        {:ok, %{servers: server_list, count: length(server_list)}}

      {:error, reason} ->
        Logger.warning("[Emissary.External.Provider] failed to list servers: #{inspect(reason)}")
        {:error, {:unavailable, "The server store"}}
    end
  end

  defp handle_get(ctx, args) do
    with {:ok, name} <- name_arg(args) do
      case Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), name) do
        {:ok, server} ->
          # Auto-start enabled servers so status reflects reality
          if server.enabled do
            server_config = Servers.server_config(server, ctx)
            Emissary.External.ServerSupervisor.ensure_started(server_config)
          end

          status = live_status(server, ctx)

          tools =
            with %{status: :ready} <- status,
                 {:ok, tools} <-
                   Emissary.External.Server.get_tools(ctx.instance, name, ctx.athanor_id) do
              tools
            else
              _ -> []
            end

          case Sanctum.Mount.granted_to(ctx.instance, ctx.athanor_id, server) do
            {:ok, grants} ->
              {:ok,
               Map.merge(summary(server, %{}), %{
                 enabled: server.enabled,
                 config: readable_config(server),
                 status: format_status(status),
                 server_info: format_server_info(status),
                 tools: tools,
                 programs: program_status(ctx, server),
                 warnings: warnings(server),
                 grants: grants
               })}

            {:error, :unavailable} ->
              {:error, grants_unavailable(name)}
          end

        {:error, :not_found} ->
          {:error, {:not_found, "Server", name}}

        {:error, reason} ->
          Logger.warning("[Emissary.External.Provider] failed to get server: #{inspect(reason)}")
          {:error, {:unavailable, "The server store"}}
      end
    end
  end

  # What the backends service reports for a program: status,
  # restarts, the last crash, a scratch program's masked stderr tail or a
  # kept one's stderr length alone (a kept home's contents are the
  # person's), its home, the bytes its kept homes hold, whether one is over
  # its cap and its running sessions.
  # Nil for an http server, a disabled program, which nothing runs (the
  # box's fence refuses it), or when the service runs nothing for it.
  defp program_status(_ctx, %{enabled: false}), do: nil

  defp program_status(ctx, %{transport: "program"} = server) do
    case Opus.Programs.status(ctx.instance, ctx.athanor_id, server.id) do
      {:ok, %{"programs" => programs}} -> programs
      _ -> nil
    end
  end

  defp program_status(_ctx, _server), do: nil

  defp handle_test(ctx, args) do
    with {:ok, name} <- name_arg(args) do
      case Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), name) do
        {:ok, %{mark: "driven"} = server} ->
          if Opus.Brain.brain_row?(server), do: check(ctx, server), else: {:error, driven(name)}

        {:ok, %{enabled: false}} ->
          {:error, disabled(name)}

        {:ok, server} ->
          server_config = Servers.server_config(server, ctx)

          case Emissary.External.ServerSupervisor.ensure_started(server_config) do
            {:ok, _pid} ->
              case Emissary.External.Server.reinitialize(ctx.instance, name, ctx.athanor_id) do
                {:ok, _status} ->
                  status = Emissary.External.Server.status(ctx.instance, name, ctx.athanor_id)

                  {:ok,
                   %{
                     name: name,
                     status: format_status(status),
                     tool_count: format_tool_count(status),
                     server_info: format_server_info(status)
                   }}

                {:error, reason} ->
                  {:ok, %{name: name, status: "error", error: error_text(reason)}}
              end

            {:error, reason} ->
              {:ok,
               %{name: name, status: "error", error: "Failed to start: #{error_text(reason)}"}}
          end

        {:error, :not_found} ->
          {:error, {:not_found, "Server", name}}

        {:error, reason} ->
          Logger.warning("[Emissary.External.Provider] failed to get server: #{inspect(reason)}")
          {:error, {:unavailable, "The server store"}}
      end
    end
  end

  # A brain's program is tested by one short message of its own: ready, or
  # refused with the driver's words.
  defp check(ctx, %{name: name} = server) do
    case Opus.Brain.check(ctx, server.id, server.epoch) do
      :ok -> {:ok, %{name: name, status: "ready"}}
      {:error, {:refused, reason}} -> {:ok, %{name: name, status: "refused", error: reason}}
      {:error, reason} -> {:error, brain_refusal(reason, name, :check)}
    end
  end

  defp handle_refresh(ctx, args) do
    case args["name"] do
      name when is_binary(name) and name != "" -> refresh_one(ctx, name)
      _ -> refresh_all(ctx)
    end
  end

  defp refresh_one(ctx, name) do
    case Arca.McpServerStorage.get(Sanctum.Context.actor(ctx), name) do
      {:ok, %{mark: "driven"}} ->
        {:error, driven(name)}

      {:ok, %{enabled: false}} ->
        {:error, disabled(name)}

      {:ok, server} ->
        server_config = Servers.server_config(server, ctx)

        case Emissary.External.ServerSupervisor.ensure_started(server_config) do
          {:ok, _pid} ->
            case Emissary.External.Server.reinitialize(ctx.instance, name, ctx.athanor_id) do
              {:ok, _} ->
                Proxy.invalidate_external_tools_cache(ctx)
                {:ok, %{refreshed: [name]}}

              {:error, reason} ->
                {:error, "Failed to refresh #{name}: #{error_text(reason)}"}
            end

          {:error, reason} ->
            {:error, "Failed to start server '#{name}': #{error_text(reason)}"}
        end

      {:error, :not_found} ->
        {:error, {:not_found, "Server", name}}

      {:error, reason} ->
        Logger.warning("[Emissary.External.Provider] failed to get server: #{inspect(reason)}")
        {:error, {:unavailable, "The server store"}}
    end
  end

  # Every enabled server CYFR speaks MCP to, in parallel with a concurrency
  # limit: a driven program has no tools to refresh.
  defp refresh_all(ctx) do
    case Arca.McpServerStorage.list(Sanctum.Context.actor(ctx)) do
      {:ok, servers} ->
        results =
          servers
          |> Enum.filter(&(&1.enabled and &1.mark != "driven"))
          |> Task.async_stream(
            fn server ->
              server_config = Servers.server_config(server, ctx)

              result =
                case Emissary.External.ServerSupervisor.ensure_started(server_config) do
                  {:ok, _pid} ->
                    Emissary.External.Server.reinitialize(
                      ctx.instance,
                      server.name,
                      ctx.athanor_id
                    )

                  {:error, reason} ->
                    {:error, reason}
                end

              {server.name, result}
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
              "[Emissary.External.Provider] refresh failed for #{name}: #{inspect(r)}"
            )

            %{name: name, error: Sanctum.Refusals.render(r)}
          end

        if refreshed != [], do: Proxy.invalidate_external_tools_cache(ctx)

        {:ok, %{refreshed: refreshed, failed: failed}}

      {:error, reason} ->
        Logger.warning("[Emissary.External.Provider] failed to list servers: #{inspect(reason)}")
        {:error, {:unavailable, "The server store"}}
    end
  end

  # A driven program is run by a person or a crew member and has no MCP
  # server, enabled or not: a test of one no brain runs in, or a refresh of
  # any, by name is refused with this, before any word on its being
  # disabled.
  defp driven(name),
    do:
      {:invalid_argument,
       "'#{name}' is a driven program: a person or a crew member runs it, so it has no tools to test or refresh"}

  # A disabled server is started by nothing: enabling it is the one way back.
  defp disabled(name),
    do: {:invalid_argument, "Server '#{name}' is disabled — enable it first"}

  # Enabling and disabling ask no confirmation, though `enabled` is in the
  # definition's digest: the one stated exception to the rule that a moved
  # digest asks (`confirm_change/4`). Disabling only stops the program;
  # enabling brings back exactly the definition last confirmed, since
  # every change made while it was disabled was confirmed itself. A grant
  # made at the enabled definition stands again once it is enabled.
  defp handle_enable_disable(ctx, args, enabled) do
    action_name = if enabled, do: "enable", else: "disable"

    with {:ok, name} <- name_arg(args) do
      case Arca.McpServerStorage.update(Sanctum.Context.actor(ctx), name, %{enabled: enabled}) do
        {:ok, server} ->
          # The row's epoch moved either way, so a running process no longer
          # matches it; a disabled server is not started again.
          stop_process(ctx, name)
          changed(ctx)

          {:ok,
           %{
             name: server.name,
             enabled: server.enabled,
             epoch: server.epoch,
             action: "#{action_name}d"
           }}

        {:error, :not_found} ->
          {:error, {:not_found, "Server", name}}

        {:error, reason} ->
          {:error, "Failed to #{action_name} server: #{error_text(reason)}"}
      end
    end
  end

  defp name_arg(%{"name" => name}) when is_binary(name) and name != "", do: {:ok, name}
  defp name_arg(_args), do: {:error, {:invalid_argument, "Missing required parameter: name"}}

  defp stop_process(ctx, name),
    do: Emissary.External.ServerSupervisor.stop(ctx.instance, name, ctx.athanor_id)

  defp changed(ctx) do
    Proxy.invalidate_external_tools_cache(ctx)
    broadcast_mcp_servers_changed(ctx)
  end

  # The connection config as `get` shows it: everything except the literal
  # value of a header. `config_json` is not an encrypted column, and create
  # refuses a literal only in a header whose NAME looks like a credential — a
  # denylist that "x-hub" and "x-signature" walk past. Header names and
  # `vault:` binding names are the operator's wiring; literal values are not
  # shown. A program's env values are vault templates or the non-secret literals
  # `Opus.Programs.Definition` allows, and are shown as stored.
  defp readable_config(server) do
    config =
      server
      |> Arca.McpServerStorage.config()
      |> Map.put("transport", server.transport)
      |> with_program(server)

    case Map.get(config, "headers") do
      %{} = headers -> Map.put(config, "headers", Map.new(headers, &redact_header/1))
      _ -> config
    end
  end

  # A program's settings, stored as columns, shown in its config as given.
  defp with_program(config, server), do: Map.merge(config, Definition.settings(server))

  # A vault template names a vault entry, which is the binding an operator
  # needs to see; anything else is a literal and only its presence is
  # reported.
  defp redact_header({name, value}) do
    if VaultRef.vault_ref?(value), do: {name, value}, else: {name, "[set]"}
  end

  # The vault entry names a server's header and env templates reference.
  defp vault_refs(server) do
    config = Arca.McpServerStorage.config(server)

    headers =
      case config["headers"] do
        %{} = headers -> VaultRef.names(headers)
        _ -> []
      end

    (headers ++ Definition.entry_names(config))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A disabled row is stopped whatever a process stopping for it last
  # said: nothing starts it again until it is enabled.
  defp live_status(%{enabled: false}, _ctx), do: :stopped

  defp live_status(server, ctx),
    do: Emissary.External.Server.status(ctx.instance, server.name, ctx.athanor_id)

  defp format_status(:stopped), do: "stopped"
  defp format_status(%{status: status}), do: to_string(status)
  defp format_status(:disconnected), do: "disconnected"
  defp format_status(_), do: "unknown"

  defp format_tool_count(%{tool_count: count}), do: count
  defp format_tool_count(_), do: 0

  defp format_server_info(%{server_info: info}), do: info
  defp format_server_info(_), do: nil

  # Publish mcp_servers updates for both console and MCP subscription clients.
  defp broadcast_mcp_servers_changed(ctx) do
    actor = Sanctum.Context.actor(ctx)

    Cyfr.Bus.broadcast(
      actor,
      Cyfr.Bus.mcp_servers(actor),
      Cyfr.Bus.McpServers.new(actor, :changed)
    )
  end
end
