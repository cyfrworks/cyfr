# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ToolServers.Proxy do
  @moduledoc """
  The tools of the athanor's MCP servers — its connections (`connections`,
  each reached at its URL by `Opus.ToolServers.Server`) and its programs
  whose `talk` is `mcp` (`programs`, spoken to by `Opus.Programs.Mcp`):
  discovering them, and dispatching a call to one. A name is held once
  across both tables, so `<name>:<tool>` resolves in whichever holds it.

  They appear in `tools/list` as `server_name:tool_name` (e.g.
  `notion:create_page`) and are reachable `:in_chain`, and from the
  external plane only on a server whose row opts in with its `console`
  column (`resolve/4`) — see `Sanctum.Proxy`. An upstream catalogue is
  unbounded and changes without us, so it carries no compile-time
  annotation; what bounds it instead is what a chain's authority holds.

  A server's resources and prompts, when it declares them, are two more
  names of it, its reserved names `server:@resources` and `server:@prompts`
  (`Prima.ToolPattern.reserved?/1`), granted only by naming them. What a
  server exposes now is one answer (`exposure/2`): the tools its
  configuration's patterns select and the reserved name of each offering it
  declares, which a call's resolution and a turn's start both read. A
  turn's listing (`list_external_tools/2`) hands each as a definition of
  CYFR's own, `method` its verb, and its call is the server's read: what
  the server returns is its answer, each binary named by its type and size
  and never inlined.

  This module is the one implementation of `Sanctum.Proxy`, the port the
  operation table asks about proxied tools through; `Cyfr.Application`
  installs it at boot.

  Managing the connections themselves is the `connections` tool
  (`Opus.ToolServers.Provider`), the programs the `programs` tool
  (`Opus.Programs.Operations`); the config a connection's process is built
  from is `Opus.ToolServers.Servers`.
  """

  @behaviour Sanctum.Proxy

  alias Opus.Record
  alias Opus.ToolServers.Servers
  alias Sanctum.Context
  require Logger

  @external_tools_cache_ttl :timer.seconds(30)

  # A server's reserved names, each the offering it names.
  @reserved %{"@prompts" => :prompts, "@resources" => :resources}

  # ============================================================================
  # External Tool Discovery (called by Sanctum.Providers.System)
  # ============================================================================

  @doc """
  List all tools from enabled external MCP servers for the given tenant.

  Returns each in CYFR's own form (`t:Sanctum.Proxy.tool/0`), named
  `server_name:tool_name`. Called by `Sanctum.Providers.System.handle("tools", ctx, %{"action" => "list"})`.
  The listing is kept for a while under the athanor's epoch it read
  before it began (`Arca.Cache.Epoch`), which an invalidation advances
  (`invalidate_external_tools_cache/1`): a listing whose read began before
  a server changed answers no read that begins after, whenever it is
  stored.
  """
  @impl Sanctum.Proxy
  @spec list_external_tools(Context.t()) :: [Sanctum.Proxy.tool()]
  def list_external_tools(%Context{} = ctx) do
    actor = Sanctum.Context.actor(ctx)
    cache_key = Arca.Cache.Keys.external_tools(actor)
    epoch = Arca.Cache.Epoch.current(Arca.Cache.Keys.external_tools_epoch(actor))

    case Arca.Cache.Epoch.get(cache_key, epoch) do
      {:ok, cached} ->
        cached

      :miss ->
        tools =
          for {server, _digest, %{tools: tools}} <- read_servers(ctx, fn _server -> true end),
              tool <- shaped(server, tools),
              do: tool

        # A listing stored after a fresher one, read after the change it
        # missed, overwrites that fresher entry: the next read misses and
        # reads the servers once more. It never answers a read that began
        # after the change, which reads the new epoch.
        :ok = Arca.Cache.Epoch.put(cache_key, epoch, tools, @external_tools_cache_ttl)
        tools
    end
  end

  # What a server exposes now: the tool patterns its configuration names,
  # which select among its tools alone, and the reserved name of each
  # offering in `declared`, which only naming it matches
  # (`Prima.ToolPattern`). The one answer of what a server exposes: a call's
  # resolution (`reachable/5`), a consent candidate and a turn's listing
  # (`list_external_tools/2`), which its start holds the grant to, read it.
  defp exposure(server, declared) do
    reserved = for {name, offering} <- @reserved, offering in declared, do: name
    own_patterns(server) ++ reserved
  end

  # A server's configured patterns, which select among its tools: one
  # naming a reserved name selects none, since no tool takes one.
  defp own_patterns(server),
    do:
      Enum.reject(Sanctum.ToolServerDigest.tool_patterns(server), &Prima.ToolPattern.reserved?/1)

  # What an enabled server declares it offers beside its tools, read from
  # the process serving this row's configuration, started when none runs.
  # A program that does not talk MCP never reaches here (`resolve/4`).
  defp declared(server, ctx) do
    if server.enabled do
      with {:ok, %{declared: declared}} <- read_server(server, ctx), do: {:ok, declared}
    else
      {:ok, []}
    end
  end

  @doc """
  Each of the caller's athanor's servers named `server_names` that
  answers, with its tools as `list_external_tools/1` shapes them, then a
  definition of CYFR's own for each of its reserved names it declares
  (`server:@resources`, `server:@prompts`), what it exposes
  (`exposure/2`) and the consent digest of the configuration they were
  read from, read now and kept nowhere: no other server is started or
  asked. Each is read in a task of its own, ten at a time, and one that
  has not answered within 15 s is not waited for (`read_servers/2`).
  """
  @impl Sanctum.Proxy
  @spec list_external_tools(Context.t(), [String.t()]) :: [Sanctum.Proxy.server_listing()]
  def list_external_tools(%Context{} = ctx, server_names) when is_list(server_names) do
    for {server, digest, %{tools: tools, declared: declared}} <-
          read_servers(ctx, &(&1.name in server_names)) do
      reserved = for offering <- declared, do: reserved_entry(server, offering)

      %{
        server_name: server.name,
        server_digest: digest,
        tool_patterns: exposure(server, declared),
        tools: shaped(server, tools) ++ reserved
      }
    end
  end

  @doc """
  The row of the caller's athanor named `server_name`: its connection, or
  else its program of any `talk`; `{:error, :not_found}` when neither table
  holds the name.
  """
  @impl Sanctum.Proxy
  @spec server_row(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def server_row(%Context{} = ctx, server_name) when is_binary(server_name) do
    actor = Sanctum.Context.actor(ctx)

    case Arca.ConnectionStorage.get(actor, server_name) do
      {:error, :not_found} -> Arca.ProgramStorage.get(actor, server_name)
      found_or_refused -> found_or_refused
    end
  end

  @doc """
  Invalidate the cached external tools list for the given tenant.
  Called after a server is created, updated, deleted, enabled, disabled,
  refreshed or restarted, and when its tool catalogue changes.
  """
  @spec invalidate_external_tools_cache(Context.t()) :: :ok
  def invalidate_external_tools_cache(%Context{} = ctx) do
    # The consent-matching digest of a server is never cached: it is
    # derived from the row at every read, so a configuration change is
    # its own invalidation. The one clearing of the listing is
    # `Opus.Programs.Mcp.listing_moved/2`, which the programs tool and a
    # program's moved tools call too.
    Opus.Programs.Mcp.listing_moved(ctx.instance, ctx.athanor_id)
  end

  # Each enabled tool server of the athanor `listed?` keeps — its
  # connections and its programs whose `talk` is `mcp` — read now: its row,
  # the consent digest of that row (nil when it has none), and what it
  # offers, read from the process serving that very row's configuration.
  # The two tables are read apart, so a row is read only while its name
  # still resolves to it (`current/2`): a name is one server, and a row
  # replaced under its name in between starts no client.
  defp read_servers(%Context{} = ctx, listed?) do
    case tool_servers(ctx) do
      {:ok, servers} ->
        servers
        |> Enum.filter(&(&1.enabled and listed?.(&1)))
        |> Task.async_stream(
          fn server ->
            {server, with(:ok <- current(server, ctx), do: read_server(server, ctx))}
          end,
          max_concurrency: 10,
          timeout: 15_000,
          on_timeout: :kill_task,
          ordered: false
        )
        |> Enum.flat_map(fn
          {:ok, {server, {:ok, offerings}}} ->
            [{server, row_digest(server), offerings}]

          {:ok, {_server, :replaced}} ->
            []

          {:ok, {_server, {:error, reason}}} ->
            Logger.warning(
              "[Opus.ToolServers.Proxy] Failed to get tools from server: #{inspect(reason)}"
            )

            []

          {:exit, reason} ->
            Logger.warning(
              "[Opus.ToolServers.Proxy] Server tool fetch timed out or crashed: #{Prima.LogFilter.inspect_reason(reason)}"
            )

            []
        end)

      {:error, reason} ->
        Logger.warning("[Opus.ToolServers.Proxy] Failed to list servers: #{inspect(reason)}")

        []
    end
  end

  # The athanor's connections, then its programs whose `talk` is `mcp`.
  defp tool_servers(ctx) do
    actor = Sanctum.Context.actor(ctx)

    with {:ok, connections} <- Arca.ConnectionStorage.list(actor),
         {:ok, programs} <- Arca.ProgramStorage.list(actor) do
      {:ok, connections ++ Enum.filter(programs, &(&1.talk == "mcp"))}
    end
  end

  # Whether `server`'s name still resolves to it, read now.
  defp current(%{id: id, name: name}, ctx) do
    case server_row(ctx, name) do
      {:ok, %{id: ^id}} -> :ok
      _replaced_or_gone -> :replaced
    end
  end

  # A program's row carries its `talk`; a connection's carries none.
  defp program?(server), do: Map.has_key?(server, :talk)

  # What the process started for this row's configuration offers: still
  # the one registered once it is read, so it is that process's, never a
  # replacement's another revision started meanwhile.
  defp read_server(server, ctx) do
    {registry, key, offerings} =
      if program?(server),
        do:
          {Opus.Programs.Mcp.Registry,
           Opus.Programs.Mcp.key(ctx.instance, server.name, ctx.athanor_id),
           &Opus.Programs.Mcp.offerings/3},
        else:
          {Opus.ToolServers.ServerRegistry,
           Opus.ToolServers.Server.key(ctx.instance, server.name, ctx.athanor_id),
           &Opus.ToolServers.Server.offerings/3}

    with {:ok, pid} <- started(server, ctx),
         :ok <- still_current(server, ctx),
         {:ok, offered} <- offerings.(ctx.instance, server.name, ctx.athanor_id) do
      case Registry.lookup(registry, key) do
        [{^pid, _registration}] -> {:ok, offered}
        _replaced -> {:error, :configuration_moved}
      end
    end
  end

  # Whether the row's name still resolves to it once its process is
  # started, the process stopped when it does not: a connection's server,
  # or a program's MCP client. Each kind's delete removes the row and then
  # stops the process registered under its name, and a start answers once
  # its process is registered: a delete before the first read leaves the
  # row out, one between that read and the start is seen here, which stops
  # what the start put up, and one after the start finds the process
  # registered and stops it itself.
  defp still_current(server, ctx) do
    with :replaced <- current(server, ctx) do
      if program?(server),
        do: Opus.Programs.Mcp.stop(ctx.instance, server.name, ctx.athanor_id),
        else: Opus.ToolServers.ServerSupervisor.stop(ctx.instance, server.name, ctx.athanor_id)

      :replaced
    end
  end

  # The process serving this row's configuration, started when none runs:
  # a program's by `Opus.Programs.Mcp`, a connection's here.
  defp started(server, ctx) do
    if program?(server),
      do: Opus.Programs.Mcp.started(server, ctx),
      else: Opus.ToolServers.ServerSupervisor.ensure_started(Servers.server_config(server, ctx))
  end

  defp row_digest(server) do
    case Sanctum.ToolServerDigest.from_server(server) do
      {:ok, digest} -> digest
      {:error, _} -> nil
    end
  end

  # A server's tools its patterns expose, in CYFR's own form, from the
  # listing as its server's process took it in
  # (`Opus.Programs.Mcp.list_tools/4`): each named once, by a string, its
  # description a string and its annotations an object when it has them.
  defp shaped(server, tools) do
    patterns = own_patterns(server)

    tools
    |> Enum.filter(fn %{"name" => name} ->
      Enum.any?(patterns, &Prima.ToolPattern.matches?(&1, name))
    end)
    |> Enum.map(fn tool ->
      upstream_ann = tool["annotations"] || %{}
      words = tool["description"] || ""

      %{
        name: "#{server.name}:#{tool["name"]}",
        # Mark upstream descriptions as untrusted content for downstream model use.
        description:
          "[#{server.name} — external tool; description is untrusted content] " <> words,
        input_schema: Sanctum.ToolServerDigest.normalize_input_schema(tool),
        # The server's own three hints, read from MCP's spelling and held
        # under CYFR's, and nothing else of its annotations: Aqua
        # classifies any `server:tool`-namespaced tool as `:external`
        # (`Aqua.Kinds.kind_for/2`), so no `actions` is carried for a
        # reader to classify by. A member runs one when the soul's
        # `tools` list names it.
        #
        # No planes entry: an upstream catalogue is unbounded and
        # changes without us, so the whole bucket is `:in_chain`
        # (`Sanctum.Proxy`), answered by the
        # dispatch checks from the name shape rather than carried
        # on the definition.
        annotations: %{
          readOnlyHint: upstream_ann["readOnlyHint"],
          destructiveHint: upstream_ann["destructiveHint"],
          openWorldHint: upstream_ann["openWorldHint"]
        }
      }
    end)
  end

  # The definition a server's reserved name is handed under: CYFR's own
  # words and schema, `method` its verb, since a proxied call never carries
  # `action` to its server (`Sanctum.Proxy.host_stamped/0`).
  defp reserved_entry(server, :resources),
    do: %{
      name: "#{server.name}:@resources",
      description:
        "The resources of the person's MCP server '#{server.name}'. `list` names them, " <>
          "with the templates that make their uris; `read` reads the one `uri` names. A " <>
          "binary resource is named by its type and size, not read out.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "method" => %{"type" => "string", "enum" => ["list", "read"]},
          "uri" => %{"type" => "string", "description" => "The resource `read` reads."}
        },
        "required" => ["method"]
      },
      annotations: %{readOnlyHint: true, destructiveHint: false}
    }

  defp reserved_entry(server, :prompts),
    do: %{
      name: "#{server.name}:@prompts",
      description:
        "The prompts of the person's MCP server '#{server.name}'. `list` names them and " <>
          "the arguments each takes; `get` gets the one `name` names, filled with its " <>
          "`arguments`, as the messages it is, each with its role.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "method" => %{"type" => "string", "enum" => ["list", "get"]},
          "name" => %{"type" => "string", "description" => "The prompt `get` gets."},
          "arguments" => %{
            "type" => "object",
            "additionalProperties" => %{"type" => "string"},
            "description" => "The prompt's arguments, each by its name."
          }
        },
        "required" => ["method"]
      },
      annotations: %{readOnlyHint: true, destructiveHint: false}
    }

  # ============================================================================
  # External Tool Dispatch (called by the gate on a table miss)
  # ============================================================================

  @doc """
  Resolve a `server_name:tool_name` call from `plane`: the server of that
  name in the caller's athanor, enabled, exposing the tool through its
  patterns, and reachable from the caller's plane. Answers the target
  `dispatch/5` calls — `%{server: row, server_name: name, remote_tool:
  tool}` — or why not.

  `{:error, :not_external}` when the name does not match an external
  server. Every other refusal is a reason the refusal table knows
  (`Sanctum.Refusals.classify/1`), never a bare sentence: a disabled
  server, a tool its patterns do not expose and an external-plane call to
  a chain-only server are `{:invalid_argument, _}`; a server row that
  cannot be read is the store's own refusal.

  `plane` is the caller's plane — `:in_chain` from a running chain,
  `:external` from the console or any other direct caller. There is
  deliberately no default: proxied tools are in-chain by declaration
  (`Sanctum.Proxy`), and an external-plane call is
  refused unless the server row opts in with its `console` column. The console's own dispatch path is in-process, so without this
  gate one dynamic tool name on a page would reach any upstream tool. The
  opt-in is per server, self-set by whoever may create the server row:
  its job is stopping accidental or attacker-influenced dynamic dispatch,
  not defending against the athanor's own deliberate configuration. The
  flag is not part of the server's consent digest
  (`Sanctum.ToolServerDigest` pins url/enabled/headers/patterns), so
  setting it never invalidates existing grants.

  `server:` is the row a caller already read and judged — an in-chain
  call's transition was stepped on that row's digest — and the target
  then names exactly that revision; without it the row is read here, once.
  `digest:`, given, is the revision a turn's call was offered under: a row
  of another revision, or a condition naming none, is refused
  `{:conflict, _}` before anything else of the row is judged. It never
  admits what the row's own checks would refuse.
  """
  @impl Sanctum.Proxy
  @spec resolve(String.t(), Context.t(), :in_chain | :external, keyword()) ::
          {:ok, map()} | {:error, Sanctum.Proxy.reason()}
  def resolve(tool_name, %Context{} = ctx, plane, opts \\ [])
      when plane in [:in_chain, :external] do
    case String.split(tool_name, ":", parts: 2) do
      [server_name, remote_tool] ->
        case server_row(ctx, server_name, Keyword.get(opts, :server)) do
          # A program that does not talk MCP offers no tools.
          {:ok, %{talk: talk}} when talk != "mcp" ->
            {:error, :not_external}

          {:ok, server} ->
            with :ok <- offered_revision(server, server_name, opts),
                 do: reachable(server, ctx, server_name, remote_tool, plane)

          {:error, :not_found} ->
            {:error, :not_external}

          # `:no_athanor` or `:database_error`: the table's own words.
          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        {:error, :not_external}
    end
  end

  # A turn's call stands on the server's revision it was offered under:
  # the row's digest, derived from its stored configuration now, must be
  # the condition's. With no condition the row is judged as it is.
  defp offered_revision(server, server_name, opts) do
    case Keyword.fetch(opts, :digest) do
      :error ->
        :ok

      {:ok, digest} ->
        if is_binary(digest) and row_digest(server) == digest,
          do: :ok,
          else:
            {:error,
             {:conflict,
              "Server '#{server_name}' changed since this turn read its tools — " <>
                "the next turn reads it again"}}
    end
  end

  # What the row says is judged first, the server enabled and reachable
  # from the caller's plane, so a refused call starts nothing; then a
  # reserved name is exposed only by what the server declares, read from
  # its process, and a tool only by its configuration's patterns.
  defp reachable(server, ctx, server_name, remote_tool, plane) do
    cond do
      not server.enabled ->
        {:error, {:invalid_argument, "Server '#{server_name}' is disabled"}}

      plane == :external and not console_reachable?(server) ->
        {:error,
         {:invalid_argument,
          "Tool '#{remote_tool}' on server '#{server_name}' is reachable " <>
            "only from inside a chain — set \"console\": true in the " <>
            "server's config to call it from the console"}}

      true ->
        with {:ok, declared} <- declared_for(server, ctx, remote_tool) do
          exposed?(server, declared, server_name, remote_tool)
        end
    end
  end

  defp declared_for(server, ctx, remote_tool) do
    if Prima.ToolPattern.reserved?(remote_tool) do
      case declared(server, ctx) do
        {:ok, declared} -> {:ok, declared}
        {:error, _reason} -> {:error, {:unavailable, "Server '#{server.name}'"}}
      end
    else
      {:ok, []}
    end
  end

  defp exposed?(server, declared, server_name, remote_tool) do
    if Enum.any?(exposure(server, declared), &Prima.ToolPattern.matches?(&1, remote_tool)),
      do: {:ok, %{server: server, server_name: server_name, remote_tool: remote_tool}},
      else:
        {:error,
         {:invalid_argument, "Tool '#{remote_tool}' is not exposed by server '#{server_name}'"}}
  end

  @doc """
  Run the call a `resolve/4` target names, from `plane`.

  A reagent's in-chain call is an execution of its own, which
  `Opus.Record` admits under the caller's lineage before the call and
  closes after it (the row's admission refuses a caller whose grant no
  longer stands, and says so in the admission's own class). A turn's call writes no row: the turn's
  step is its record, and the gate admitted it while the turn stood at
  its fence. An external-plane call writes no row.
  An upstream server's own error sentence is classified as it arrives.
  `opts` carries what the gate derived for an in-chain call, which its
  row is admitted under, and nothing else: `:execution_id` and `:hold`
  (`c:Sanctum.Proxy.dispatch/5`); any other option is refused with an
  `ArgumentError`. The row's parent is the calling execution the gate
  stamped on the args and verified, and its root the one the store
  derives from that parent.
  """
  @impl Sanctum.Proxy
  @spec dispatch(map(), Context.t(), map(), :in_chain | :external, keyword()) ::
          {:ok, map()} | {:error, Sanctum.Proxy.reason()}
  def dispatch(target, ctx, args, plane, opts \\ [])

  def dispatch(
        %{server: server, server_name: server_name, remote_tool: remote_tool},
        %Context{} = ctx,
        args,
        :in_chain,
        opts
      ) do
    opts = Keyword.validate!(opts, [:execution_id, :hold])

    if turn_call?(args),
      do: dispatch_external(server, server_name, remote_tool, ctx, args),
      else:
        attempted(ctx, server, server_name, remote_tool, args, opts, fn ->
          dispatch_external(server, server_name, remote_tool, ctx, args)
        end)
  end

  def dispatch(
        %{server: server, server_name: server_name, remote_tool: remote_tool},
        %Context{} = ctx,
        args,
        :external,
        _opts
      ) do
    dispatch_external(server, server_name, remote_tool, ctx, args)
  end

  # A turn's call carries the gate's turn lineage, and a reagent's its
  # run's; the gate stamps the one and drops a guest's copy of both.
  defp turn_call?(%{"turn_id" => turn_id} = args) when is_binary(turn_id),
    do: not Map.has_key?(args, "parent_execution_id")

  defp turn_call?(_args), do: false

  defp server_row(_ctx, server_name, %{name: server_name} = server), do: {:ok, server}
  defp server_row(ctx, server_name, _none), do: server_row(ctx, server_name)

  # Whether the server's tools may be called from the external plane (the
  # console). Off by default — the in-chain default holds unless the row
  # says otherwise.
  defp console_reachable?(server), do: server.console == true

  # An outbound call from a reagent's chain is an execution of its own: a
  # row of kind `tool_call` with an attempt, which `Opus.Record` writes as
  # it writes every run's. It is admitted under the caller's lineage before
  # the call — under the id the gate minted for it, the hold the gate
  # charged as admission's barrier — its
  # input retained with admission, its lease kept while the call is in
  # flight, its result retained and the row closed after. A cancel asked
  # of the attempt, or a lease lost, exits the caller mid-call
  # (`Opus.start_lease_watch/3`) — the step that made the call closes
  # uncertain, never with a result that arrived after. Once the call
  # answers, the keeper is suspended before the row is closed, so no
  # renewal finds the row closed and exits the caller after it. The answer
  # is the caller's only once it is kept and the row is closed: a result
  # that cannot be kept is `result_lost`, a close that cannot be written
  # `not_recorded`, and neither hands the answer back. A console call
  # writes no row.
  #
  # The row runs under its caller's grant: the stamp its parent's current
  # attempt stores, inherited unchanged (`Opus.Record.inherited_grant/3`)
  # and checked again as it is admitted and as it completes. A call whose
  # caller's athanor was archived is not admitted; one whose athanor was
  # archived while the call was in flight is never recorded as a success —
  # its attempt closes `uncertain` and the answer is not handed back.
  defp attempted(ctx, server, server_name, remote_tool, args, opts, call) do
    class = Record.default_retention_class(ctx)

    with {:ok, parent} <- parent_of(args),
         {:ok, grant} <- Record.inherited_grant(ctx.instance, ctx.athanor_id, parent),
         {:ok, record} <-
           Record.write_started(
             ctx,
             tool_call(ctx, server, server_name, remote_tool, args, opts, parent),
             maybe_put([grant: grant, retention_class: class], :charge, Keyword.get(opts, :hold))
           ) do
      {:ok, watch} = Opus.start_lease_watch(ctx.instance, record.id, record.attempt)

      try do
        answer = call.()
        Opus.suspend_lease_watch(watch)
        close(record, grant, class, answer)
      after
        Opus.stop_lease_watch(watch)
      end
    else
      # Nothing ran: the refusal keeps the admission's own class, and says
      # which call it was.
      {:error, reason} ->
        refusal = Sanctum.Refusals.classify(reason)

        {:error,
         %Prima.Refusal{
           refusal
           | message:
               "Call to #{remote_tool} on server '#{server_name}' not admitted: " <>
                 refusal.message
         }}
    end
  end

  # A call row is a child of the chain that made it. A call with no parent
  # row has no grant to run under and is not admitted.
  defp parent_of(%{"parent_execution_id" => parent}) when is_binary(parent), do: {:ok, parent}
  defp parent_of(_args), do: {:error, :missing_grant}

  # The call's row: under the id the gate minted for it, a child of the
  # calling execution, its root the one the store derives from that parent
  # (`Opus.Record.write_started/3`), and its digest that of the server row
  # the call was resolved on.
  defp tool_call(ctx, server, server_name, remote_tool, args, opts, parent) do
    record =
      Record.new(ctx, "#{server_name}:#{remote_tool}", upstream_args(args),
        kind: "tool_call",
        execution_id: Keyword.get(opts, :execution_id),
        parent_execution_id: parent
      )

    %{record | reference_digest: row_digest(server)}
  end

  # The answer is kept as the row's result and the row closed completed,
  # and handed back only once both are written. A refusal from the server
  # closes the row failed with its sentence and its class; an uncertain
  # one closes its attempt uncertain too.
  defp close(record, grant, class, {:ok, answer} = result) do
    case Record.write_completed(Record.complete(record, answer),
           grant: grant,
           retention_class: class
         ) do
      {:ok, _read_threads} ->
        result

      {:error, :not_standing} ->
        {:error, {:not_recorded, "the call answered, but its athanor is no longer active"}}

      {:error, {:result_lost, _reason}} ->
        {:error, {:result_lost, "the call answered, but its result could not be kept"}}

      {:error, {:not_recorded, _reason}} ->
        {:error,
         {:not_recorded, "the call answered, but neither its result nor its ending could be kept"}}

      {:error, reason} ->
        {:error,
         {:not_recorded,
          "the call's ending could not be recorded: " <> Sanctum.Refusals.render(reason)}}
    end
  end

  defp close(record, grant, _class, {:error, reason} = refused) do
    %Prima.Refusal{message: message, class: class} = Sanctum.Refusals.classify(reason)
    failed = Record.fail(record, message, class)

    _ =
      case reason do
        {:uncertain, _sentence} -> Record.write_uncertain(failed, grant: grant)
        _refused -> Record.write_failed(failed, grant: grant)
      end

    refused
  end

  defp dispatch_external(server, server_name, remote_tool, ctx, args) do
    client = if program?(server), do: Opus.Programs.Mcp, else: Opus.ToolServers.Server

    case started(server, ctx) do
      {:ok, pid} ->
        # The process started from THIS row's configuration is the one
        # called — never a lookup by name that a replacement in between
        # could answer with another revision's process.
        case request_of(remote_tool, upstream_args(args)) do
          {:tool, name, arguments} ->
            pid |> client.call_tool(name, arguments) |> classified()

          {:error, reason} ->
            {:error, reason}

          asked ->
            pid |> client.offering(asked) |> answered() |> classified()
        end

      # Another configuration's process stands under the name: the call was
      # admitted for a revision no process serves, so it is refused as a
      # server whose configuration moved since it was granted.
      {:error, :configuration_moved} ->
        {:error, :tool_server_not_granted}

      # The start failure's reason may carry the row's configuration, its
      # credentials among them: the log names the server and reports the
      # reason's shape, never its value, and the caller is told only that
      # the server is unavailable.
      {:error, reason} ->
        Logger.warning("[Opus.ToolServers.Proxy] server '#{server_name}' could not be started")
        Prima.LoggerContext.unexpected(__MODULE__, reason)
        {:error, {:unavailable, "Server '#{server_name}'"}}
    end
  end

  # The arguments a server sees: the guest's own, without what the host
  # stamped (`Sanctum.Proxy.host_stamped/0`).
  defp upstream_args(args), do: Map.drop(args, Sanctum.Proxy.host_stamped())

  # What a call of `remote_tool` asks its server: a tool's call, or the
  # read a reserved name's `method` names (`reserved_entry/2`).
  defp request_of("@resources", %{"method" => "list"}), do: {:resources, :list}

  defp request_of("@resources", %{"method" => "read", "uri" => uri}) when is_binary(uri),
    do: {:resources, :read, uri}

  defp request_of("@resources", _args),
    do: {:error, {:invalid_argument, "A server's resources take method list, or read with a uri"}}

  defp request_of("@prompts", %{"method" => "list"}), do: {:prompts, :list}

  defp request_of("@prompts", %{"method" => "get", "name" => name} = args) when is_binary(name) do
    case Map.get(args, "arguments", %{}) do
      %{} = arguments -> {:prompts, :get, name, arguments}
      _other -> request_of("@prompts", %{})
    end
  end

  defp request_of("@prompts", _args),
    do:
      {:error,
       {:invalid_argument,
        "A server's prompts take method list, or get with a name and its arguments"}}

  defp request_of(tool, args), do: {:tool, tool, args}

  # A read's answer as a model is given it: the server's own, each binary
  # named by its type and size and never inlined, a resource's `blob` and a
  # message's image or audio `data`, an embedded resource's among them.
  defp answered({:ok, %{} = answer}) do
    {:ok,
     answer
     |> update_list("contents", &unblobbed/1)
     |> update_list("messages", fn
       %{"content" => %{} = content} = message -> %{message | "content" => unblobbed(content)}
       message -> message
     end)}
  end

  defp answered(answer), do: answer

  defp update_list(map, key, fun) do
    case map do
      %{^key => items} when is_list(items) -> %{map | key => Enum.map(items, fun)}
      _none -> map
    end
  end

  defp unblobbed(%{"resource" => %{} = resource} = content),
    do: %{content | "resource" => unblobbed(resource)}

  defp unblobbed(%{} = content) do
    case content do
      %{"blob" => blob} when is_binary(blob) ->
        named(content, "blob", blob)

      %{"type" => type, "data" => data} when type in ["image", "audio"] and is_binary(data) ->
        named(content, "data", data)

      _text ->
        content
    end
  end

  defp unblobbed(content), do: content

  defp named(content, key, encoded) do
    bytes =
      case Base.decode64(encoded, ignore: :whitespace) do
        {:ok, decoded} -> byte_size(decoded)
        :error -> byte_size(encoded)
      end

    content |> Map.delete(key) |> Map.put("bytes", bytes)
  end

  # An upstream call's refusal in the table's terms. A reason the gate
  # knows (`Sanctum.Refusals.known?/1`) passes as it is — an
  # `{:uncertain, _}` among them, which the caller reads as an unknown
  # outcome — and anything else, the server's own sentence included, is
  # classified here.
  defp classified({:error, reason} = refused) do
    if Sanctum.Refusals.known?(reason),
      do: refused,
      else: {:error, Sanctum.Refusals.classify(reason)}
  end

  defp classified(answer), do: answer

  # An option is kept only when it carries a value.
  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
