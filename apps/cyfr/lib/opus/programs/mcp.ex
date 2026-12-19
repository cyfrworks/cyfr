# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.Mcp do
  @moduledoc """
  The MCP client of a program whose `talk` is `mcp`, and the MCP call code
  a program and a connection share.

  ## A program's client

  One process per program row in use, keyed by its CYFR, name and athanor
  (`key/3`), its registration naming the opening it serves and the digest
  of what it runs, under this module's registry and
  dynamic supervisor in `Opus.Supervisor`. It is started on demand
  (`started/2`, `ensure_started/2`) and never restarted by its supervisor:
  one that stops is started again by its next use, so no program's failures
  spend the restart intensity every other's life depends on. A row whose
  `talk` is not `mcp` has no client: CYFR speaks MCP to no other program.

  Connecting asks the programs controller for the row's owner
  (`Opus.Programs.hold/2`), which answers a grant, then opens the
  program's session through the controller, the only way to open one
  (`Opus.Programs.box_open/4`), under the key `"mcp"`, in the row's own
  home when it keeps one, as one lifetime per process of the command
  (`Opus.Programs.lifetime/2`): this process keeps it until that process
  ends and asks again for it, which the service answers while it runs,
  and opens another once the service says it is over, or runs another
  boot than the lifetime's, under a grant of that boot. A client started
  again holds no lifetime, so it starts its program afresh. A program
  started afresh (`resumed: false`) is initialized at the legacy protocol
  revision (`Prima.MCP.Protocol.legacy_version/0`) and told
  `notifications/initialized`, its answer stating what it offers. The
  answer has the program's configured timeout within the connect
  deadline. A failed handshake closes the lifetime, so only a greeted
  process resumes. When it declares tools, it is asked `tools/list`, every
  page of it, and its tools are this client's by the names it lists, which
  the proxy offers as `<row name>:<tool>`. Every request is one JSON-RPC
  line `send` writes; a reader process waits on `recv` and hands this
  process the lines, each answer going to the call that awaits its id.
  The program's own request is answered `-32601`; its
  `notifications/tools/list_changed` lists its tools again, and a moved
  list publishes `Cyfr.Bus.ProgramRows` `:changed`.

  A session whose process ended — idle past the owner's idle period, a
  crash, a restart of the service — reads `running: false`: every call
  awaiting it fails, saying so (and, where memory ended it, which of its
  three causes did, `Prima.Refusal`'s `{:memory, name, cause}`), and the
  next call opens the session again, initializing the program afresh. A
  session refused for room says that not enough memory is free for it,
  and names no program, size or sum: a reagent calling the tool is told
  as much as anyone. The tools listed stay listed meanwhile.

  One opening of the CYFR runs an owner; one that does not hold its
  claim refuses the connection (`:claimed_elsewhere`). A call the service
  refuses before running it with `stale_boot`, `epoch_ahead`,
  `unknown_owner` or `lapsed` holds the owner again and is sent once more;
  `stale_epoch` re-reads the row, and a row whose epoch moved leaves this
  process in error until it is replaced. The controller's
  `{Opus.Programs, :owner, grant}` replaces the grant and drops the
  session, which the next call opens again; its
  `{Opus.Programs, :stand_down, _}` stops this process. Stopping the
  process releases its hold within 3 s.

  The owner is held, and with it a ticket of the CYFR's opening
  (`Opus.Programs.hold/2`), while the program's session may be live:
  from a use until the owner's idle period (the grant's `idle_ms`) has
  passed with no call in flight, by when the service has ended the
  session for idleness. The process then closes its lifetime and lets
  the owner go, its ticket with it, so the session that ended holds off
  no idle close of the CYFR. The next call holds the owner again, which
  an opening that closes refuses (`:closing`), and starts the program
  afresh.

  Before a connect resolves anything, the process reads the revision
  token of every vault entry its env templates name
  (`Sanctum.VaultReader.revisions/3`) and keeps them while it serves with
  what it resolved (`vault_revisions/1`), which the reconciler's pass
  compares with the store.

  ## The call code both kinds share

  `call_server/3` is a caller's call into a serving process. `admit/2`,
  `start_call/5`, `call_down/4`, `forget_call/2` and `stop_calls/2` keep a
  serving process's calls: each runs its upstream round trips in a task
  linked to that process, so one slow server never blocks every other
  caller, at most 8 at once, and a call ends with its process. `call_upstream/3` is one call's round
  trips, `list_pages/4` a paged listing, `answered/3` the reading of one
  reply, `declared/1` what a server says it offers and `server_error/1` its
  own words. Each takes the transport's one exchange from its caller: a
  line on a program's session here, an HTTP POST for a connection
  (`Opus.ToolServers.Server`). None of them masks: a caller whose
  requests carry credentials masks what they answer.
  """

  # Temporary: a client is started on demand (`started/2`), so one that
  # stops is started again by its next use, with the stored row.
  use GenServer, restart: :temporary
  use Prima.InstanceParticipant
  require Logger

  alias Prima.MCP.{Message, Protocol}
  alias Sanctum.Refusals

  @registry Opus.Programs.Mcp.Registry
  @supervisor Opus.Programs.Mcp.Supervisor
  @tasks Opus.ToolServers.TaskSupervisor

  @default_timeout_ms 30_000
  @initialize_timeout_ms 15_000
  # How long a caller waits for a connect, which includes the service
  # starting its program.
  @connect_call_timeout_ms 60_000
  # The box's open reply can trail its deadline by 1 s. Leave time for it
  # and for this client's reply to the caller.
  @connect_reply_margin_ms 2_000
  @retried_refusals [:stale_boot, :epoch_ahead, :unknown_owner, :lapsed]
  # A reader's wait on one recv; the service answers sooner on a line.
  @recv_wait_ms 25_000
  # The key every program session of a row opens under.
  @session_key "mcp"
  # Client-side deadline for a call_tool round trip. The upstream timeout is
  # settable per row (timeout_ms), so the caller's wait must cover the
  # largest upstream budget allowed — otherwise a slow-but-legitimate call
  # outlives its caller and replies to nobody. init/1 clamps the configured
  # timeout below this with slack for dispatch overhead.
  @call_timeout_ms 120_000
  @max_upstream_timeout_ms @call_timeout_ms - 10_000
  # Upstream calls run in tasks of their own, linked to their process, so
  # one slow server never blocks its process; the cap keeps a stalled
  # upstream from accumulating an unbounded task pile.
  @max_in_flight 8
  # Matched in a pattern, so it has to be a compile-time literal — but it is
  # initialized from the one place the vocabulary is defined.
  @input_required Protocol.result_type(:input_required)
  @reinit_cooldown_ms 5_000
  # The most pages of a paged listing read before it fails rather than keep
  # a listing it knows is cut short. The whole listing also runs under one
  # deadline, the handshake limit, so a slow pager cannot hold a connect
  # page after page.
  @max_listing_pages 20

  # ============================================================================
  # The shared call code: types
  # ============================================================================

  @typedoc "What a server declares it offers."
  @type offer :: :prompts | :resources | :tools

  @typedoc "A read of a server's resources or prompts (`offering/2`)."
  @type offering ::
          {:resources, :list}
          | {:resources, :read, String.t()}
          | {:prompts, :list}
          | {:prompts, :get, String.t(), map()}

  @typedoc "What one call asks: a tool's call, or a read of an offering."
  @type asked :: {:tool, String.t(), map() | nil} | offering()

  @typedoc "A call and the times the service refused it before running it."
  @type call :: {asked(), non_neg_integer()}

  @typedoc """
  What one exchange answers: the decoded reply, or why not. `{:legacy, _}`
  is an HTTP peer's era signal; `{:backends_refused, code, boot}` a
  program's service refusing before it ran.
  """
  @type reply ::
          {:ok, Message.t()}
          | {:error, term()}
          | {:legacy, term()}
          | {:backends_refused, atom(), String.t() | nil}

  @typedoc "The transport's one exchange: the request sent, the most ms to wait for its answer."
  @type exchange :: (map(), non_neg_integer() -> reply())

  @typedoc "What a call answers."
  @type answer :: {:ok, term()} | {:error, term()} | {:backends_refused, atom(), String.t() | nil}

  # ============================================================================
  # A program's client: the API
  # ============================================================================

  @doc "The upstream call timeout of a row that names none."
  @spec default_timeout_ms() :: pos_integer()
  def default_timeout_ms, do: @default_timeout_ms

  @doc false
  def start_link(config) do
    GenServer.start_link(__MODULE__, config,
      name: {:via, Registry, {@registry, key_of(config), registration(config)}}
    )
  end

  @doc """
  The registry key of a client: its CYFR, its name and its athanor, so two
  CYFRs' clients of one name and athanor run apart. The opening a process
  serves is its registration's, not the key's.
  """
  @spec key(Prima.Instance.t(), String.t(), String.t()) :: {String.t(), String.t(), String.t()}
  def key(%Prima.Instance{id: id}, name, athanor_id), do: {id, name, athanor_id}

  # A client's registry value: the activation of the opening it serves and
  # a SHA-256 over what it runs — the row, its epoch, its command, its env
  # templates (names and vault references, never resolved values), its
  # timeout and its kept home. Every write to a row raises its epoch, so a
  # changed row, a row deleted and made again under its name, or a later
  # opening of the CYFR replaces the process before the next call.
  defp registration(config) do
    fields =
      {config[:id], config[:epoch], config[:command], config[:env] || %{}, config[:timeout_ms],
       config[:home_id]}

    {instance!(config).activation,
     :crypto.hash(:sha256, :erlang.term_to_binary(fields, [:deterministic]))}
  end

  @doc """
  The client of the `programs` row `row` of `ctx`'s athanor, started when
  it is not running, or replacing one that serves another configuration
  or an earlier opening. A start that meets a process another start of
  the name put up meanwhile, serving another configuration, is refused
  `:configuration_moved`. A row whose `talk` is not `mcp` is refused.
  """
  @spec started(map(), Sanctum.Context.t()) :: {:ok, pid()} | {:error, term()}
  def started(%{talk: "mcp"} = row, %Sanctum.Context{} = ctx) do
    config = config(row, ctx)
    value = registration(config)

    case Registry.lookup(@registry, key_of(config)) do
      # The registry drops a stopped process's entry only when its partition
      # handles the exit; until then the lookup still lists the dead
      # process, which is started again as if absent.
      [{pid, ^value}] ->
        if Process.alive?(pid), do: {:ok, pid}, else: start_child(config)

      [{pid, _another}] ->
        DynamicSupervisor.terminate_child(@supervisor, pid)
        start_child(config)

      [] ->
        start_child(config)
    end
  end

  def started(%{name: name}, _ctx),
    do:
      {:error,
       {:invalid_argument,
        "'#{name}' is no MCP program: CYFR speaks MCP only to a program whose talk is mcp"}}

  @doc """
  Start the row's client if it is not running (`started/2`), and answer
  its tools. Always a typed answer: a client stopped between the two
  halves is `{:error, {:server_exited, reason}}`, never an exit of the
  caller.
  """
  @spec ensure_started(map(), Sanctum.Context.t()) :: {:ok, [map()]} | {:error, term()}
  def ensure_started(row, %Sanctum.Context{} = ctx) do
    case started(row, ctx) do
      {:ok, _pid} -> get_tools(ctx.instance, row.name, ctx.athanor_id)
      {:error, reason} -> {:error, reason}
    end
  end

  defp start_child(config) do
    case DynamicSupervisor.start_child(@supervisor, {__MODULE__, config}) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        value = registration(config)

        case Registry.lookup(@registry, key_of(config)) do
          [{^pid, ^value}] -> {:ok, pid}
          _another_configuration -> {:error, :configuration_moved}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # What a client runs, from its stored row: its id, name, epoch, command,
  # env templates (resolved by the backends service at its start), its
  # kept home and its timeout; `registration/1` digests it.
  defp config(row, ctx) do
    [
      id: row.id,
      name: row.name,
      epoch: row.epoch,
      command: row.command,
      env: row.env || %{},
      home_id: if(row.home == "kept", do: row.id),
      timeout_ms: row.timeout_ms || @default_timeout_ms,
      instance: ctx.instance,
      athanor_id: ctx.athanor_id
    ]
  end

  defp key_of(config), do: key(instance!(config), config[:name], athanor_id!(config))

  defp instance!(config) do
    case config[:instance] do
      %Prima.Instance{} = instance ->
        instance

      other ->
        raise ArgumentError,
              "#{inspect(__MODULE__)}: config requires :instance, got #{Prima.LoggerContext.shape(other)}"
    end
  end

  defp athanor_id!(config) do
    case config[:athanor_id] do
      id when is_binary(id) and id != "" ->
        id

      other ->
        raise ArgumentError,
              "#{inspect(__MODULE__)}: config requires :athanor_id, got #{Prima.LoggerContext.shape(other)}"
    end
  end

  @doc """
  The revision token (`Sanctum.VaultReader.revisions/3`) of each vault
  entry the client `pid` resolved its program's env against, or `:none`
  while it is not connected. A process that does not answer within 5 s
  answers `:none` too; the next pass asks again.
  """
  @spec vault_revisions(pid()) ::
          {:ok, %{String.t() => Sanctum.VaultReader.revision() | :inactive}} | :none
  def vault_revisions(pid) when is_pid(pid) do
    GenServer.call(pid, :vault_revisions, 5_000)
  catch
    :exit, _reason -> :none
  end

  @doc """
  The program's tools, connecting it when it is not. A connect that fails
  answers `{:error, sentence}`.
  """
  @spec get_tools(Prima.Instance.t(), String.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def get_tools(instance, name, athanor_id) do
    case lookup(instance, name, athanor_id) do
      {:ok, pid} -> call_server(pid, :get_tools, @connect_call_timeout_ms)
      {:error, _} = err -> err
    end
  end

  @doc """
  What the program offers, connecting it as `get_tools/3` does: its tools,
  and which of its resources and prompts it declares.
  """
  @spec offerings(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, %{tools: [map()], declared: [:prompts | :resources]}} | {:error, term()}
  def offerings(instance, name, athanor_id) do
    case lookup(instance, name, athanor_id) do
      {:ok, pid} -> call_server(pid, :offerings, @connect_call_timeout_ms)
      {:error, _} = err -> err
    end
  end

  @doc "Call a tool on the client a caller already holds."
  @spec call_tool(pid(), String.t(), map()) :: {:ok, term()} | {:error, term()}
  def call_tool(pid, tool_name, arguments) when is_pid(pid),
    do: call_server(pid, {:call, {:tool, tool_name, arguments}}, @call_timeout_ms)

  @doc """
  Read the resources or prompts of the client a caller already holds, as
  `call_tool/3` calls a tool. A program that did not declare that offering
  is never asked it, and the read is refused saying so.
  """
  @spec offering(pid(), offering()) :: {:ok, map()} | {:error, term()}
  def offering(pid, asked) when is_pid(pid),
    do: call_server(pid, {:call, asked}, @call_timeout_ms)

  @doc "The client's connection status, `:disconnected` when none runs."
  @spec status(Prima.Instance.t(), String.t(), String.t()) :: map() | :disconnected
  def status(instance, name, athanor_id) do
    case lookup(instance, name, athanor_id) do
      {:ok, pid} -> GenServer.call(pid, :status)
      {:error, :not_running} -> :disconnected
    end
  catch
    # A process busy connecting answers nothing until it is done.
    :exit, _ -> %{status: :connecting, tool_count: 0, server_info: nil}
  end

  @doc "Connect the program again, as `get_tools/3` does."
  @spec reinitialize(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, atom()} | {:error, term()}
  def reinitialize(instance, name, athanor_id) do
    case lookup(instance, name, athanor_id) do
      {:ok, pid} -> call_server(pid, :reinitialize, @connect_call_timeout_ms)
      {:error, _} = err -> err
    end
  end

  @doc """
  Every client of `instance`'s CYFR, whichever opening started it, as
  `{name, athanor_id, pid}`.
  """
  @spec live(Prima.Instance.t()) :: [{String.t(), String.t(), pid()}]
  def live(%Prima.Instance{id: id}) do
    Registry.select(@registry, [{{{id, :"$1", :"$2"}, :"$3", :_}, [], [{{:"$1", :"$2", :"$3"}}]}])
  end

  @doc "Stop `instance`'s client `name` of `athanor_id`."
  @spec stop(Prima.Instance.t(), String.t(), String.t()) :: :ok
  def stop(instance, name, athanor_id) do
    case Registry.lookup(@registry, key(instance, name, athanor_id)) do
      [{pid, _}] ->
        _ = DynamicSupervisor.terminate_child(@supervisor, pid)
        :ok

      [] ->
        :ok
    end
  end

  @doc "Stop every client serving `athanor_id` of `instance`'s CYFR."
  @spec stop_athanor(Prima.Instance.t(), String.t()) :: :ok
  def stop_athanor(%Prima.Instance{id: id}, athanor_id) when is_binary(athanor_id) do
    @registry
    |> Registry.select([{{{id, :_, athanor_id}, :"$1", :_}, [], [:"$1"]}])
    |> Enum.each(&DynamicSupervisor.terminate_child(@supervisor, &1))
  end

  @doc """
  At an operator's close of `instance`'s opening, stop every client that
  opening started, side by side (`Opus.Programs.stop_holders/2`): each
  releases its owner and returns its ticket as it ends.
  """
  @impl Prima.InstanceParticipant
  def quiesce(%Prima.Instance{} = instance), do: Opus.Programs.stop_holders(of_opening(instance))

  @doc "The close of `instance`'s opening: every client that opening started is stopped."
  @impl Prima.InstanceParticipant
  def close(%Prima.Instance{} = instance) do
    instance
    |> of_opening()
    |> Enum.each(&DynamicSupervisor.terminate_child(@supervisor, &1))
  end

  # None once this registry has stopped, as the server stops.
  defp of_opening(%Prima.Instance{id: id, activation: activation}) do
    if Process.whereis(@registry),
      do: Registry.select(@registry, [{{{id, :_, :_}, :"$1", {activation, :_}}, [], [:"$1"]}]),
      else: []
  end

  @doc """
  The outside tools of `instance`'s athanor `athanor_id` moved, a
  program or a connection written or an `mcp` program's tools: the
  athanor's cached listing of outside tools (`Opus.ToolServers.Proxy`'s)
  is read again. Its epoch moves first, so a listing read before it is
  never stored as an answer to a later read. The one clearing of that
  listing: the proxy's `invalidate_external_tools_cache/1` calls it.
  """
  @spec listing_moved(Prima.Instance.t(), String.t()) :: :ok
  def listing_moved(%Prima.Instance{} = instance, athanor_id) do
    actor = Prima.Actor.in_athanor(instance, athanor_id)
    :ok = Arca.Cache.Epoch.advance(Arca.Cache.Keys.external_tools_epoch(actor))
    Arca.Cache.invalidate(Arca.Cache.Keys.external_tools(actor))
    :ok
  end

  # A program's tools moved: the listing is read again and the athanor's
  # programs are said to have changed.
  defp tools_moved(state) do
    listing_moved(state.instance, state.athanor_id)
    actor = Prima.Actor.in_athanor(state.instance, state.athanor_id)

    Cyfr.Bus.broadcast(
      actor,
      Cyfr.Bus.program_rows(actor),
      Cyfr.Bus.ProgramRows.new(actor, :changed)
    )
  end

  @doc """
  `message` sent to the serving process `pid`, a program's client or a
  connection's server, and its answer, never an exit of the caller: a
  serving process is stopped from outside it (a vault change, an archived
  athanor, a changed row, a claim moved), so a call in flight when one
  lands sees its process go. A call (`{:call, asked}`) that meets the
  process's exit may have reached its server, so it answers
  `{:error, {:uncertain, sentence}}`, never a failure. Any other message,
  a listing or a reconnect, may itself have opened or dropped a session,
  but dispatches no person's tool call: what meeting the exit loses is a
  catalogue or a connection's answer, and it answers
  `{:error, {:server_exited, reason}}`.
  """
  @spec call_server(pid(), term(), timeout()) :: term()
  def call_server(pid, message, timeout) do
    GenServer.call(pid, message, timeout)
  catch
    :exit, reason -> exited(message, reason)
  end

  defp exited({:call, _asked}, _reason),
    do: {:error, {:uncertain, "External call did not complete"}}

  defp exited(_message, reason), do: {:error, {:server_exited, reason}}

  defp lookup(instance, name, athanor_id) do
    # A process of an earlier opening of the CYFR is not this opening's.
    case Registry.lookup(@registry, key(instance, name, athanor_id)) do
      [{pid, {activation, _digest}}] when activation == instance.activation -> {:ok, pid}
      _none_or_earlier -> {:error, :not_running}
    end
  end

  # ============================================================================
  # The shared call code: reading an answer
  # ============================================================================

  @doc """
  What a server's discovery or `initialize` answer declares it offers,
  sorted: what it is asked for, and nothing else.
  """
  @spec declared(term()) :: [offer()]
  def declared(%{"capabilities" => %{} = capabilities}) do
    for {name, offering} <- [{"prompts", :prompts}, {"resources", :resources}, {"tools", :tools}],
        is_map_key(capabilities, name),
        do: offering
  end

  def declared(_answer), do: []

  @doc """
  The one reading of a server's JSON-RPC error: its own words, tagged as
  its own (`Prima.Refusal.outside?/1`), so a model reads them as outside
  data. One without a message is named as such rather than spelled.
  """
  @spec server_error(term()) :: {:outside_error, String.t()}
  def server_error(%{"message" => message}) when is_binary(message), do: {:outside_error, message}
  def server_error(_error), do: {:outside_error, "the server answered an error with no message"}

  @doc """
  The reply `reply` to `request` of the server `name`, read: a response's
  result; an error response as `server_error/1`; an era signal mid-call as
  a failure; a refusal of the service and any other failure as it is.
  A server asking for more input (`input_required`, how a server requests
  sampling, elicitation or roots) is refused, deliberately: fulfilling one
  would let an outside server drive a model or a person's prompt from
  inside a running chain, and reading it as a completed result would hand
  the caller an interim answer as final.
  """
  @spec answered(String.t(), map(), reply()) :: answer()
  def answered(name, request, reply) do
    case reply do
      {:ok, %Message{type: :response, result: %{"resultType" => @input_required}}} ->
        Logger.warning(
          "[Opus.Programs.Mcp] #{name} returned input_required for " <>
            "#{Protocol.named_subject(request) || request["method"]}; refused"
        )

        {:error, "#{name} asked for additional input, which external servers may not do."}

      {:ok, %Message{type: :response, result: result}} ->
        {:ok, result}

      {:ok, %Message{type: :error, error: error}} ->
        {:error, server_error(error)}

      {:legacy, _} ->
        {:error, "#{name} changed protocol era mid-connection"}

      {:backends_refused, _code, _boot} = refused ->
        refused

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ============================================================================
  # The shared call code: a paged listing
  # ============================================================================

  @doc """
  Every item a paged listing holds, `{who, method, key}`: the items at
  `key` of each page of `method` that `who` answers (`tools/list`'s
  `tools`, `resources/list`'s `resources`, `resources/templates/list`'s
  `resourceTemplates`, `prompts/list`'s `prompts`). `fetch` asks for one
  page, given the caller's state `s`, the page's params and the most ms it
  may wait, and answers `{:ok, result, s}` or what the caller passes back
  as it is. Pages are read while the peer names a next cursor, to 20, and
  all of them within `min(timeout_ms, 15_000)` counted from the first
  request: each page waits only for what is left, and a listing that runs
  out fails as one too long does.
  """
  @spec list_pages(
          s,
          {String.t(), String.t(), String.t()},
          (s, map(), non_neg_integer() -> {:ok, map(), s} | term()),
          pos_integer()
        ) :: {:ok, [map()], s} | {:error, String.t(), s} | term()
        when s: var
  def list_pages(s, {who, method, key}, fetch, timeout_ms) do
    limit = min(timeout_ms, @initialize_timeout_ms)
    deadline = System.monotonic_time(:millisecond) + limit
    list_pages(s, {{who, method, key}, fetch, deadline, limit}, %{}, [], 1)
  end

  defp list_pages(s, {what, fetch, deadline, limit} = listing, params, acc, page) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, out_of_time(what, limit), s}
    else
      s |> fetch.(params, remaining) |> listed_page(s, listing, acc, page)
    end
  end

  defp listed_page({:ok, result, s}, _before, {what, _, deadline, limit} = listing, acc, page) do
    {who, method, key} = what
    late? = System.monotonic_time(:millisecond) > deadline

    case {listed_items(result, key), next_cursor(result)} do
      _page when late? ->
        {:error, out_of_time(what, limit), s}

      {:error, _cursor} ->
        {:error, "#{who} answered #{method} without a list of #{words(key)}", s}

      {{:ok, items}, nil} ->
        {:ok, acc ++ items, s}

      {{:ok, _items}, _cursor} when page >= @max_listing_pages ->
        {:error, "#{who} listed more than #{@max_listing_pages} pages of #{words(key)}", s}

      {{:ok, items}, cursor} ->
        list_pages(s, listing, %{"cursor" => cursor}, acc ++ items, page + 1)
    end
  end

  # A page that failed because the deadline cut its wait short is the
  # listing running out of time, not the peer's failure.
  defp listed_page(failed, before, {what, _, deadline, limit}, _acc, _page)
       when is_tuple(failed) and elem(failed, 0) == :error do
    if System.monotonic_time(:millisecond) >= deadline do
      s =
        case failed do
          {:error, _reason, s} -> s
          _failed -> before
        end

      {:error, out_of_time(what, limit), s}
    else
      failed
    end
  end

  defp listed_page(other, _before, _listing, _acc, _page), do: other

  @doc """
  Every tool `who` lists, read as `list_pages/4` reads a listing, and
  taken in once, before it is kept, for every reader that keeps, answers
  or draws it: a tool is kept only under a name, a string other than
  empty, which a call can name it by; a name listed twice is the first
  tool listed of it; and a description that is not a string and
  annotations that are not an object are left out of the tool, as absent.
  Its schema is kept as the server gave it. One malformed tool costs
  itself, never another of the listing.
  """
  @spec list_tools(
          s,
          String.t(),
          (s, map(), non_neg_integer() -> {:ok, map(), s} | term()),
          pos_integer()
        ) :: {:ok, [map()], s} | {:error, String.t(), s} | term()
        when s: var
  def list_tools(s, who, fetch, timeout_ms) do
    case list_pages(s, {who, "tools/list", "tools"}, fetch, timeout_ms) do
      {:ok, tools, s} -> {:ok, taken_tools(tools), s}
      other -> other
    end
  end

  defp taken_tools(tools) do
    tools
    |> Enum.filter(&named?/1)
    |> Enum.uniq_by(& &1["name"])
    |> Enum.map(&typed/1)
  end

  defp named?(%{"name" => name}), do: is_binary(name) and name != ""
  defp named?(_tool), do: false

  # A field of a type it cannot hold is left out, as absent.
  defp typed(tool) do
    tool
    |> typed("description", &is_binary/1)
    |> typed("annotations", &is_map/1)
  end

  defp typed(tool, key, of_type?) do
    case tool do
      %{^key => value} -> if of_type?.(value), do: tool, else: Map.delete(tool, key)
      _absent -> tool
    end
  end

  defp out_of_time({who, _method, key}, limit),
    do: "#{who} did not finish listing its #{words(key)} within #{limit} ms"

  defp words("resourceTemplates"), do: "resource templates"
  defp words(key), do: key

  defp next_cursor(%{"nextCursor" => cursor}) when is_binary(cursor) and cursor != "", do: cursor
  defp next_cursor(_result), do: nil

  # A listing is a list at its key or, for some servers, with no such key
  # at all; anything else is no listing. An item that is not an object is
  # no item of it, and is left out alone: one malformed entry costs itself,
  # never the rest of the listing.
  defp listed_items(result, key) when is_map(result) do
    case result do
      %{^key => items} when is_list(items) ->
        {:ok, Enum.filter(items, &is_map/1)}

      %{^key => _not_a_list} ->
        :error

      _none ->
        {:ok, []}
    end
  end

  defp listed_items(_result, _key), do: :error

  # ============================================================================
  # The shared call code: a call's round trips
  # ============================================================================

  @doc """
  How many request ids one call may use, each of its own: a listing reads
  up to its page bound, and a read of resources two listings.
  """
  @spec requests(asked()) :: pos_integer()
  def requests({:resources, :list}), do: 2 * @max_listing_pages
  def requests({:prompts, :list}), do: @max_listing_pages
  def requests(_one), do: 1

  @doc """
  One call's round trips through `exchange`, from the call's task: a
  `tools/call`, whose result the server marked an error (`isError`)
  answers `{:error, {:outside_error, words}}`, or the read of an offering (`resources/list` with
  `resources/templates/list`, each to its last page, `prompts/list` to its
  last page, `resources/read`, `prompts/get`). Its requests carry the ids
  from `first_id` upward, at most `requests/1` of them; each waits
  `timeout_ms`, a listing's page what is left of its limit. A server that
  answers its templates' listing as a method it does not know (-32601) has
  no templates. The answer is unmasked.
  """
  @spec call_upstream(exchange(), asked(), %{
          name: String.t(),
          first_id: pos_integer(),
          timeout_ms: pos_integer()
        }) :: answer()
  def call_upstream(exchange, asked, %{name: name, first_id: first, timeout_ms: timeout_ms}) do
    run = %{exchange: exchange, name: name, id: first - 1, timeout_ms: timeout_ms}

    case upstream_asked(run, asked) do
      {:ok, result} -> {:ok, result}
      {:error, reason, _run} -> {:error, reason}
      other -> other
    end
  end

  defp upstream_asked(run, {:tool, tool_name, arguments}) do
    {id, run} = next_id(run)

    request =
      Message.encode_request(id, "tools/call", %{
        "name" => tool_name,
        "arguments" => arguments || %{}
      })

    run.name |> answered(request, run.exchange.(request, run.timeout_ms)) |> tool_answer()
  end

  defp upstream_asked(run, {:resources, :list}) do
    templates = {run.name, "resources/templates/list", "resourceTemplates"}

    with {:ok, resources, run} <- read_listing(run, {"resources/list", "resources"}),
         {:ok, templates, _run} <- list_pages(run, templates, &templates_page/3, run.timeout_ms),
         do: {:ok, %{"resources" => resources, "resourceTemplates" => templates}}
  end

  defp upstream_asked(run, {:prompts, :list}) do
    with {:ok, prompts, _run} <- read_listing(run, {"prompts/list", "prompts"}),
         do: {:ok, %{"prompts" => prompts}}
  end

  defp upstream_asked(run, {:resources, :read, uri}) do
    with {:ok, result, _run} <-
           read_request(run, "resources/read", %{"uri" => uri}, run.timeout_ms),
         do: {:ok, result}
  end

  defp upstream_asked(run, {:prompts, :get, name, arguments}) do
    params = %{"name" => name, "arguments" => arguments}

    with {:ok, result, _run} <- read_request(run, "prompts/get", params, run.timeout_ms),
         do: {:ok, result}
  end

  # A tool's result the server marked an error (`isError`) is its refusal,
  # in its own words as `server_error/1` tags them: the result's text
  # blocks, each other block named by its type.
  defp tool_answer({:ok, %{"isError" => true} = result}),
    do: {:error, {:outside_error, error_words(result["content"])}}

  defp tool_answer(answer), do: answer

  defp error_words([_ | _] = blocks), do: Enum.map_join(blocks, "\n", &block_words/1)
  defp error_words(_none), do: "the server marked its answer an error"

  defp block_words(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp block_words(%{"type" => type}) when is_binary(type), do: "[#{type}]"
  defp block_words(_block), do: "[content]"

  defp read_listing(run, {method, key}),
    do:
      list_pages(run, {run.name, method, key}, &read_request(&1, method, &2, &3), run.timeout_ms)

  # One request of a read: the server's answer, or why not.
  defp read_request(run, method, params, wait) do
    {id, run} = next_id(run)
    request = Message.encode_request(id, method, params)

    case answered(run.name, request, run.exchange.(request, wait)) do
      {:ok, result} -> {:ok, result, run}
      refused -> refused
    end
  end

  defp templates_page(run, params, wait) do
    {id, run} = next_id(run)
    request = Message.encode_request(id, "resources/templates/list", params)

    case run.exchange.(request, wait) do
      {:ok, %Message{type: :error, error: %{"code" => -32_601}}} ->
        {:ok, %{"resourceTemplates" => []}, run}

      reply ->
        case answered(run.name, request, reply) do
          {:ok, result} -> {:ok, result, run}
          refused -> refused
        end
    end
  end

  defp next_id(%{id: id} = run), do: {id + 1, %{run | id: id + 1}}

  # ============================================================================
  # The shared call code: a call's bookkeeping in its serving process
  # ============================================================================

  @doc """
  Whether the serving process `state` runs the call `asked` now, or why
  not: it is not ready (in its last failure's own words where that was
  the server's), the server did not declare the offering, or 8 calls are
  already in flight. `state` holds `name`, `status`, `error`, `failure`,
  `offers` and `in_flight`.
  """
  @spec admit(map(), asked()) :: :ok | {:error, term()}
  def admit(state, asked) do
    offering = offer_of(asked)

    cond do
      state.status != :ready ->
        {:error, not_ready(state)}

      offering not in state.offers ->
        {:error, {:invalid_argument, "#{state.name} declares no #{offering}"}}

      map_size(state.in_flight) >= @max_in_flight ->
        {:error,
         "Server #{state.name} is busy (#{@max_in_flight} calls in flight) — retry shortly"}

      true ->
        :ok
    end
  end

  defp not_ready(%{failure: {:outside_error, words}} = state),
    do: {:outside_error, "Server #{state.name} is not ready: #{words}"}

  defp not_ready(state), do: "Server #{state.name} is not ready: #{state.error}"

  defp offer_of({:tool, _name, _arguments}), do: :tools
  defp offer_of(asked), do: elem(asked, 0)

  @doc """
  Start the call `call` of the caller `from` as a task under `supervisor`
  that runs `run` over the call's request ids, taken from the process's
  count (`state.request_id`) so no two requests of the process share one.
  The task links itself to the process, so a process killed outright,
  which runs no `terminate/2`, takes its calls with it, and its callers
  hear `call_server/3`'s uncertain answer.
  The task and the caller are watched (`call_down/4`), and the call is kept
  in `state`'s `in_flight` and `calls`. In the task: a raise is logged
  through `log` and answered as the call failing; a refusal of the
  backends service is sent to the process as
  `{:backends_refused, task_pid, code, boot}`, for it to decide; any other
  answer is the caller's reply.
  """
  @spec start_call(
          state,
          GenServer.from(),
          call(),
          (Range.t() -> answer()),
          %{supervisor: atom(), log: (term() -> String.t())}
        ) :: {:ok, pid(), Range.t(), state} | {:error, String.t()}
        when state: map()
  def start_call(state, from, {asked, _attempt} = call, run, %{supervisor: supervisor, log: log}) do
    ids = (state.request_id + 1)..(state.request_id + requests(asked))
    server = self()
    logger_metadata = Prima.LoggerContext.capture()

    task = fn ->
      Process.link(server)
      Prima.LoggerContext.restore(logger_metadata)

      reply =
        try do
          run.(ids)
        rescue
          # The exception can carry what the upstream answered; the caller
          # gets the call's subject only, the log the rest.
          e ->
            Logger.warning("[Opus.Programs.Mcp] call to #{subject(asked)} raised: " <> log.(e))
            {:error, "External call failed for #{subject(asked)}"}
        end

      case reply do
        {:backends_refused, code, boot} -> send(server, {:backends_refused, self(), code, boot})
        reply -> GenServer.reply(from, reply)
      end
    end

    case Task.Supervisor.start_child(supervisor, task) do
      {:ok, task_pid} ->
        ref = Process.monitor(task_pid)
        # `from` rides along so an abnormal exit can still answer; the caller
        # is watched too, so a caller that goes away mid-call takes its
        # upstream round trip with it.
        {caller, _tag} = from
        caller_ref = Process.monitor(caller)

        {:ok, task_pid, ids,
         %{
           state
           | request_id: ids.last,
             in_flight: Map.put(state.in_flight, task_pid, {ref, from, caller_ref}),
             calls: Map.put(state.calls, task_pid, call)
         }}

      {:error, reason} ->
        {:error, "External call failed to start: #{Refusals.render(reason)}"}
    end
  end

  defp subject({:tool, tool_name, _arguments}), do: tool_name
  defp subject(asked), do: "#{elem(asked, 0)}/#{elem(asked, 1)}"

  @doc """
  The serving process's `:DOWN` of `ref` and `pid`, for its calls: a
  call's task gone (its caller answered as uncertain when the task did not
  end normally: a kill or a shutdown leaves the caller unanswered
  otherwise), or a call's caller gone (its task killed, its round trip
  nobody's). `{:forget, task_pid}` names the call the process then forgets
  (`forget_call/2`); `:none` is a monitor of something else.
  """
  @spec call_down(map(), reference(), pid(), term()) :: {:forget, pid()} | :none
  def call_down(state, ref, pid, reason) do
    case Map.get(state.in_flight, pid) do
      {_ref, from, caller_ref} ->
        Process.demonitor(caller_ref, [:flush])

        if reason != :normal,
          do: GenServer.reply(from, {:error, {:uncertain, "External call did not complete"}})

        {:forget, pid}

      nil ->
        case Enum.find(state.in_flight, fn {_task, {_r, _f, caller_ref}} -> caller_ref == ref end) do
          {task_pid, {task_ref, _from, _caller_ref}} ->
            Process.demonitor(task_ref, [:flush])
            Process.exit(task_pid, :kill)
            {:forget, task_pid}

          nil ->
            :none
        end
    end
  end

  @doc "`state` without the call of the task `task_pid`."
  @spec forget_call(state, pid()) :: state when state: map()
  def forget_call(state, task_pid),
    do: %{
      state
      | in_flight: Map.delete(state.in_flight, task_pid),
        calls: Map.delete(state.calls, task_pid)
    }

  @doc """
  At the serving process's stop: every call still in flight is killed and
  its caller answered `{:error, {:uncertain, sentence}}`.
  """
  @spec stop_calls(map(), String.t()) :: :ok
  def stop_calls(state, sentence) do
    for {task_pid, {task_ref, from, caller_ref}} <- state.in_flight do
      Process.demonitor(task_ref, [:flush])
      Process.demonitor(caller_ref, [:flush])
      Process.exit(task_pid, :kill)
      GenServer.reply(from, {:error, {:uncertain, sentence}})
    end

    :ok
  end

  # ============================================================================
  # A program's client: the process
  # ============================================================================

  defmodule State do
    @moduledoc false
    # `grant` holds a program owner's key. OTP prints `inspect(state)` in
    # every GenServer crash/exit report, so it is excluded from Inspect.
    @derive {Inspect, except: [:grant]}
    defstruct [
      :name,
      :timeout_ms,
      # The CYFR the row is in: every context and actor this process
      # builds is that CYFR's.
      :instance,
      :athanor_id,
      :server_id,
      :epoch,
      # The grant `Opus.Programs.hold/2` answered.
      :grant,
      # A kept program's home: its row's id; nil for a scratch home.
      :home_id,
      :server_info,
      :error,
      # What a call is answered with while the client is in error: the
      # last failure, the program's own words tagged as its own.
      :failure,
      :last_init_attempt,
      # Every vault entry the env templates name, and the revision token
      # of each as read before the last connect; nil until then.
      vault_names: [],
      vault_revisions: nil,
      status: :disconnected,
      tools: [],
      # What the program declared it offers, sorted, among `:prompts`,
      # `:resources` and `:tools`. A program whose session resumes is not
      # initialized again, so it keeps what that program declared.
      offers: [],
      request_id: 0,
      # Upstream calls currently running, each in a task linked to this
      # process: %{task_pid => {monitor_ref, from, caller_ref}}.
      in_flight: %{},
      # What each running call asked, so a refused one can be sent again:
      # %{task_pid => {asked, attempt}}.
      calls: %{},
      # The lifetime of the program's process, kept until that ends.
      lifetime: nil,
      # A program's session and its reader:
      # %{session: id, reader: pid | nil, after: seq}, nil while none is open.
      session: nil,
      # The JSON-RPC ids a call's task awaits: %{id => task_pid}.
      pending: %{},
      # A held owner's idle clock, {timer, token}: armed at each use while
      # no call is in flight, cancelled by the next.
      idle: nil
    ]
  end

  # Exits are trapped so a stop runs `terminate/2`, which ends every call
  # still in flight and releases the program's owner on the service.
  @impl GenServer
  def init(config) do
    Process.flag(:trap_exit, true)

    {:ok,
     %State{
       name: config[:name],
       home_id: config[:home_id],
       server_id: config[:id],
       epoch: config[:epoch],
       vault_names: Opus.Programs.Definition.entry_names(%{"env" => config[:env] || %{}}),
       timeout_ms: min(config[:timeout_ms] || @default_timeout_ms, @max_upstream_timeout_ms),
       instance: instance!(config),
       athanor_id: athanor_id!(config)
     }}
  end

  @impl GenServer
  def handle_call(asked, _from, state) when asked in [:get_tools, :offerings] do
    case connected(state) do
      {:ok, state} -> {:reply, {:ok, offered(asked, state)}, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:call, asked}, from, state) do
    state |> dispatch_call(from, {asked, 0}) |> rearmed()
  end

  def handle_call(
        :vault_revisions,
        _from,
        %{status: :ready, vault_revisions: %{} = revs} = state
      ),
      do: {:reply, {:ok, revs}, state}

  def handle_call(:vault_revisions, _from, state), do: {:reply, :none, state}

  def handle_call(:status, _from, state) do
    info = %{
      name: state.name,
      status: state.status,
      tool_count: length(state.tools),
      server_info: state.server_info,
      error: state.error
    }

    {:reply, info, state}
  end

  def handle_call(:reinitialize, _from, state) do
    state = %{
      drop_session(state, :reinitialized)
      | status: :disconnected,
        tools: [],
        server_info: nil,
        error: nil,
        grant: nil
    }

    case do_initialize(state) do
      {:ok, state} -> {:reply, {:ok, state.status}, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  # The program connected, connecting it when it is not, or why not: once
  # disconnected, and again in error once the backoff allows.
  defp connected(%{status: :ready} = state), do: {:ok, state}
  defp connected(%{status: :disconnected} = state), do: do_initialize(state)

  defp connected(%{status: :error} = state) do
    if can_reinit?(state), do: do_initialize(state), else: {:error, state.error, state}
  end

  defp offered(:get_tools, state), do: state.tools
  defp offered(:offerings, state), do: %{tools: state.tools, declared: state.offers -- [:tools]}

  # Runs a call in a task linked to this process, or answers why it cannot
  # run. What is
  # checked is what the process the call is sent to declared: a session the
  # call itself opens may be a new process of the program, initialized
  # afresh, so the call is admitted again once it is open, before anything
  # is written to it.
  defp dispatch_call(state, from, {asked, _attempt} = call) do
    state = ensure_ready(state)

    case admit(state, asked) do
      :ok ->
        case ensure_session(state) do
          {:ok, opened} -> start_program_call(opened, from, call)
          {:error, reason, failed} -> {:reply, {:error, failure(reason)}, failed}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp start_program_call(state, from, {asked, _attempt} = call) do
    with :ok <- admit(state, asked) do
      snapshot = %{state | tools: [], in_flight: %{}, calls: %{}, pending: %{}}

      run = fn ids ->
        call_upstream(&exchange(snapshot, &1, &2), asked, %{
          name: state.name,
          first_id: ids.first,
          timeout_ms: state.timeout_ms
        })
      end

      case start_call(state, from, call, run, %{supervisor: @tasks, log: &log_reason/1}) do
        {:ok, task_pid, ids, started} ->
          pending = Map.merge(started.pending, Map.new(ids, &{&1, task_pid}))
          {:noreply, start_reader(%{started | pending: pending})}

        {:error, sentence} ->
          {:reply, {:error, sentence}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case call_down(state, ref, pid, reason) do
      {:forget, task_pid} -> {:noreply, forget(state, task_pid)}
      :none -> {:noreply, state}
    end
  end

  # The service refused a call before running it.
  def handle_info({:backends_refused, task_pid, code, boot}, state) do
    case Map.get(state.in_flight, task_pid) do
      {task_ref, from, caller_ref} ->
        Process.demonitor(task_ref, [:flush])
        Process.demonitor(caller_ref, [:flush])
        call = Map.fetch!(state.calls, task_pid)

        if code == :stale_boot and is_binary(boot), do: Opus.Programs.boot_seen(boot)

        state |> forget(task_pid) |> after_refusal(from, call, code) |> rearmed()

      nil ->
        {:noreply, state}
    end
  end

  # Lines the program's session wrote, from its reader, which waits to be
  # told whether to read on.
  def handle_info(
        {:session_lines, session, lines, last, ended, reader},
        %State{session: %{session: session}} = state
      ) do
    {state, _awaited} = on_lines(state, lines, nil)
    {:noreply, after_read(state, last, ended, reader, false)}
  end

  def handle_info({:session_lines, _session, _lines, _last, _ended, reader}, state) do
    send(reader, :stop)
    {:noreply, state}
  end

  def handle_info(:relist, state), do: {:noreply, state |> relist_tools() |> idle()}

  def handle_info({:session_lost, session, reason}, %State{session: %{session: session}} = state),
    do: {:noreply, session_ended(state, reason)}

  def handle_info({:session_lost, _session, _reason}, state), do: {:noreply, state}

  # A reader ends after its session does, and says so first.
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # The controller synced this client's owner again: the session ran on a
  # service, or under a version, the new grant does not name. It is opened
  # again by the next call.
  def handle_info({Opus.Programs, :owner, %{epoch: epoch} = grant}, %State{epoch: epoch} = state),
    do: {:noreply, %{drop_session(state, :owner_moved) | grant: grant}}

  def handle_info({Opus.Programs, :owner, _grant_for_another_epoch}, state),
    do: {:noreply, state}

  # The owner is not this process's to use any more: the claim moved, the
  # row changed or the service forgot it.
  def handle_info({Opus.Programs, :stand_down, _key}, state), do: {:stop, :normal, state}

  # The owner's idle period passed with no call: the program's session
  # has ended for idleness, and the owner goes with it.
  def handle_info({:idle, token}, %State{idle: {_timer, token}} = state),
    do: {:noreply, let_go(%{state | idle: nil})}

  def handle_info({:idle, _stale}, state), do: {:noreply, state}

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  defp forget(state, task_pid) do
    state = forget_call(state, task_pid)
    idle(%{state | pending: Map.reject(state.pending, fn {_id, pid} -> pid == task_pid end)})
  end

  # The idle clock of a held owner, started again at each use: armed while
  # no call is in flight, its token carried by its message so a timer
  # cancelled after it fired ends nothing.
  defp idle(%State{idle: {timer, _token}} = state) do
    Process.cancel_timer(timer)
    idle(%{state | idle: nil})
  end

  defp idle(%State{grant: %{idle_ms: idle_ms}, in_flight: none} = state)
       when map_size(none) == 0 do
    token = make_ref()
    %{state | idle: {Process.send_after(self(), {:idle, token}, idle_ms), token}}
  end

  defp idle(state), do: state

  defp rearmed({:reply, reply, state}), do: {:reply, reply, idle(state)}
  defp rearmed({:noreply, state}), do: {:noreply, idle(state)}

  # The program's lifetime closed and its owner released, the ticket of
  # the opening with it; the next call holds it again.
  defp let_go(state) do
    state = close_program(state, program_deadline())
    Opus.Programs.release(owner(state))
    %{state | grant: nil}
  end

  # A lifetime, generation or lease the grant no longer matches: sync again
  # and send the call once more.
  defp after_refusal(state, from, {asked, 0}, code) when code in @retried_refusals do
    state = %{
      drop_session(state, :refused)
      | status: :disconnected,
        grant: nil,
        last_init_attempt: nil
    }

    again(state, from, asked)
  end

  # The program's session ended before the call reached it (idle, a
  # crash): it is opened again, the program initialized afresh, and the
  # call sent once more.
  defp after_refusal(state, from, {asked, 0}, :session_ended),
    do: again(drop_session(state, :ended), from, asked)

  # The service runs a newer version of this owner. A row whose epoch moved
  # has been changed since this process started: it stays in error until
  # `started/2` replaces it.
  defp after_refusal(state, from, _call, :stale_epoch) do
    actor = Prima.Actor.in_athanor(state.instance, state.athanor_id)

    state =
      case Arca.ProgramStorage.get_by_id(actor, state.server_id) do
        {:ok, %{epoch: epoch}} when epoch == state.epoch ->
          state

        _moved_or_gone ->
          %{
            state
            | status: :error,
              error: "the program's configuration changed",
              failure: nil,
              grant: nil
          }
      end

    GenServer.reply(
      from,
      {:error, "Server #{state.name} changed while the call was sent — retry"}
    )

    {:noreply, state}
  end

  defp after_refusal(state, from, _call, code) do
    GenServer.reply(
      from,
      {:error, "The backends service refused the call to #{state.name} (#{code})"}
    )

    {:noreply, state}
  end

  defp again(state, from, asked) do
    case dispatch_call(state, from, {asked, 1}) do
      {:reply, reply, state} ->
        GenServer.reply(from, reply)
        {:noreply, state}

      {:noreply, state} ->
        {:noreply, state}
    end
  end

  # A program that said its tools changed is listed again; a refused or
  # failed listing leaves the catalogue as it was.
  defp relist_tools(%State{status: :ready} = state) do
    case list_program_tools(state) do
      {:ok, tools, state} ->
        if tools != state.tools do
          Logger.info("[Opus.Programs.Mcp] #{state.name}: #{length(tools)} tools after a change")
          tools_moved(state)
        end

        %{state | tools: tools}

      {:error, _reason, state} ->
        state
    end
  end

  defp relist_tools(state), do: state

  # Bring a not-yet-ready client up before dispatching, as a listing does
  # (`connected/1`).
  defp ensure_ready(state) do
    case connected(state) do
      {:ok, state} -> state
      {:error, _reason, state} -> state
    end
  end

  # OTP crash reports and :sys.get_status print the state, the last message
  # and the exit reason — which can hold a program owner's key.
  @impl GenServer
  def format_status(status), do: Opus.Programs.StatusRedaction.format_status(status)

  @impl GenServer
  def terminate(reason, state) do
    Logger.info("[Opus.Programs.Mcp] #{state.name} shutting down: #{log_reason(reason)}")
    stop_calls(state, "Server #{state.name} stopped mid-call")
    drop_session(state, :stopped)
    Opus.Programs.release(owner(state))
    :ok
  end

  defp owner(state),
    do: %{
      instance: state.instance,
      athanor_id: state.athanor_id,
      server_id: state.server_id,
      epoch: state.epoch
    }

  # ============================================================================
  # A program's client: the handshake
  # ============================================================================

  # A program connects through the programs controller: its owner held,
  # then its session opened and its tools listed.
  defp do_initialize(state) do
    Logger.info("[Opus.Programs.Mcp] Connecting to #{state.name} through the backends service")
    state = %{state | last_init_attempt: System.monotonic_time(:millisecond)}
    deadline = program_deadline()

    case record_revisions(state) do
      {:ok, state} ->
        case program_connect(state, deadline, 0) do
          {:ok, state} -> {:ok, idle(state)}
          {:error, reason, state} -> {:error, reason, idle(state)}
        end

      {:error, reason, state} ->
        fail_initialize(state, reason)
    end
  end

  # The revisions are read before anything is resolved; a store that
  # cannot answer fails the connect closed, as a resolve against it would.
  defp record_revisions(%State{vault_names: []} = state),
    do: {:ok, %{state | vault_revisions: %{}}}

  defp record_revisions(state) do
    case Sanctum.VaultReader.revisions(state.instance, state.athanor_id, state.vault_names) do
      {:ok, revisions} -> {:ok, %{state | vault_revisions: revisions}}
      {:error, _reason} -> {:error, {:unavailable, "Vault"}, state}
    end
  end

  defp program_connect(state, deadline, attempt) do
    with {:ok, grant} <- Opus.Programs.hold(owner(state), remaining(deadline)),
         {:ok, tools, listed} <- list_program_tools(%{state | grant: grant}, deadline) do
      Logger.info(
        "[Opus.Programs.Mcp] Connected to #{listed.name}: #{length(tools)} tools discovered"
      )

      {:ok, %{listed | status: :ready, tools: tools, error: nil}}
    else
      {:error, {:refused, code, _boot}, failed} when code in @retried_refusals and attempt == 0 ->
        program_connect(drop_session(%{failed | grant: nil}, :refused), deadline, 1)

      {:error, reason, failed} ->
        fail_initialize(close_program(failed, deadline), backends_words(failed, reason))

      {:error, reason} ->
        fail_initialize(
          drop_session(%{state | grant: nil}, :failed),
          backends_words(state, reason)
        )
    end
  end

  # The program's session ended under a call: the call fails with that
  # sentence, and the session is dropped so the next call opens it again.
  defp program_ended(state, {:ended_by, _cause} = ended),
    do: {:error, ended_words(state, ended), session_ended(state, ended)}

  defp program_ended(state, _ended),
    do: {:error, "#{state.name} ended", session_ended(state, :ended)}

  # How a session's end reads to a call it ended: memory said by its
  # cause, anything else as ending before it answered.
  defp ended(nil), do: :ended
  defp ended(cause), do: {:ended_by, cause}

  defp ended_words(state, {:ended_by, cause}),
    do: Prima.Refusal.message({:memory, state.name, cause})

  defp ended_words(state, _ended), do: "#{state.name} ended before it answered"

  # ============================================================================
  # A program's session
  # ============================================================================

  defp program_deadline do
    System.monotonic_time(:millisecond) + @connect_call_timeout_ms -
      Opus.Programs.box_close_timeout_ms() - @connect_reply_margin_ms
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # The program's session, asked for when it has none: of the process this
  # client already has, while that runs, or of a new one, which is
  # initialized before anything else is sent to it.
  defp ensure_session(state, deadline \\ program_deadline())

  defp ensure_session(%State{session: %{}} = state, _deadline), do: {:ok, state}

  defp ensure_session(%State{grant: nil} = state, deadline) do
    case Opus.Programs.hold(owner(state), remaining(deadline)) do
      {:ok, grant} -> ensure_session(%{state | grant: grant}, deadline)
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp ensure_session(%State{lifetime: nil} = state, deadline) do
    if remaining(deadline) > 0,
      do: open_program(with_lifetime(state), deadline),
      else: {:error, :deadline, state}
  end

  # Its process ended, or was closed: that place is asked back, and the
  # program starts afresh as another lifetime.
  defp ensure_session(state, deadline) do
    case open_program(state, deadline) do
      {:error, {:refused, :lifetime_over, _boot}, state} ->
        ensure_session(close_program(state, deadline), deadline)

      # The service runs another boot than the lifetime's: holding again
      # answers a grant of that one, and the next is minted under it.
      {:error, {:refused, :stale_boot, _boot}, state} ->
        ensure_session(%{close_program(state, deadline) | grant: nil}, deadline)

      answer ->
        answer
    end
  end

  defp close_program(%State{lifetime: nil} = state, _deadline), do: state

  defp close_program(state, deadline) do
    state = drop_session(state, :failed)
    close_by = deadline + Opus.Programs.box_close_timeout_ms()
    _ = Opus.Programs.box_close(state.lifetime, remaining(close_by))
    %{state | lifetime: nil}
  end

  defp with_lifetime(state) do
    named = %{
      program: Opus.Programs.Definition.program_name(),
      key: @session_key,
      home_id: state.home_id,
      mode: :run
    }

    %{state | lifetime: Opus.Programs.lifetime(state.grant, named)}
  end

  # A box that does not count this process a holder (one started in
  # another's place) is asked to once.
  defp open_program(state, deadline, held_again? \\ false) do
    open_deadline = System.system_time(:millisecond) + remaining(deadline)

    case Opus.Programs.box_open(state.lifetime, self(), %{}, open_deadline) do
      {:ok, %{session: session, resumed: resumed}} ->
        state = %{state | session: %{session: session, reader: nil, after: 0}}
        if resumed, do: {:ok, state}, else: initialize_program(state, deadline)

      {:error, :not_held} when not held_again? ->
        case Opus.Programs.hold(owner(state), remaining(deadline)) do
          {:ok, grant} -> open_program(%{state | grant: grant}, deadline, true)
          {:error, reason} -> {:error, reason, state}
        end

      {:error, {:refused, code, boot} = refused} ->
        if code == :stale_boot and is_binary(boot), do: Opus.Programs.boot_seen(boot)
        {:error, refused, state}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  @doc false
  @spec program_initialize_wait(integer(), integer()) :: non_neg_integer()
  def program_initialize_wait(timeout_ms, remaining_ms), do: max(min(timeout_ms, remaining_ms), 0)

  defp initialize_program(state, deadline) do
    params = %{
      "protocolVersion" => Protocol.legacy_version(),
      "capabilities" => %{},
      "clientInfo" => %{"name" => "cyfr", "version" => Prima.Version.current()}
    }

    now = System.monotonic_time(:millisecond)
    answer_by = now + program_initialize_wait(state.timeout_ms, deadline - now)

    with {:ok, result, %State{session: %{}} = greeted} <-
           request(state, "initialize", params, answer_by, false),
         {:ok, told} <- notify(greeted, "notifications/initialized", deadline) do
      {:ok, declared_anew(told, declared(result))}
    else
      {:ok, _result, ended} ->
        {:error, ended_words(ended, :ended), close_program(ended, deadline)}

      {:error, reason, failed} ->
        {:error, reason, close_program(failed, deadline)}
    end
  end

  # What an initialize declares replaces all the process declared before:
  # what it does not declare is empty, so a replacement that offers no tools
  # leaves none of its predecessor's, in this process or in the athanor's
  # listing.
  defp declared_anew(state, offers) do
    if :tools in offers or state.tools == [] do
      %{state | offers: offers}
    else
      tools_moved(state)
      %{state | offers: offers, tools: []}
    end
  end

  # The program's tools, asked only of one whose `initialize` declared them.
  defp list_program_tools(state, deadline \\ program_deadline()) do
    with {:ok, state} <- ensure_session(state, deadline) do
      fetch = &program_tools_page(&1, &2, &3, deadline)

      case :tools in state.offers && list_tools(state, state.name, fetch, state.timeout_ms) do
        false -> {:ok, [], state}
        {:ok, tools, state} -> {:ok, tools, state}
        {:error, reason, state} -> {:error, reason, state}
      end
    end
  end

  defp program_tools_page(state, params, wait, deadline) do
    answer_by = min(deadline, System.monotonic_time(:millisecond) + wait)
    request(state, "tools/list", params, answer_by, true)
  end

  # One request to the program, made from this process: its line sent, its
  # session read while the answer is outstanding, and this process's own
  # mailbox read for the reader's lines until the answer with its id
  # arrives, the session ends or the bound passes. Every other line read
  # meanwhile is handled as it would be outside. A session the service ended
  # meanwhile (idle, a crash) is opened again once, its program initialized
  # afresh.
  defp request(state, method, params, deadline, reopen?) do
    {id, state} = next_request_id(state)
    %{session: session} = state.session
    line = Jason.encode!(Message.encode_request(id, method, params))

    case send_program(state, line, deadline) do
      {:ok, :running} ->
        await(start_reader(state), session, id, deadline)

      {:ok, ended} when ended != :running and reopen? ->
        reopen(state, deadline, &request(&1, method, params, deadline, false))

      {:error, {:refused, :unknown_session, _boot}} when reopen? ->
        reopen(state, deadline, &request(&1, method, params, deadline, false))

      {:ok, ended} ->
        program_ended(state, ended)

      {:error, reason} ->
        {:error, reason, session_ended(state, :refused)}
    end
  end

  defp reopen(state, deadline, again) do
    case ensure_session(session_ended(state, :ended), deadline) do
      {:ok, state} -> again.(state)
      {:error, reason, state} -> {:error, reason, state}
    end
  end

  defp await(state, session, id, deadline) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:session_lines, ^session, lines, last, ended, reader} ->
        {state, found} = on_lines(state, lines, id)
        state = after_read(state, last, ended, reader, found == nil)

        case found do
          {:ok, %Message{type: :response, result: result}} ->
            {:ok, result, state}

          {:ok, %Message{type: :error, error: error}} ->
            {:error, server_error(error), state}

          nil when ended == :running ->
            await(state, session, id, deadline)

          nil ->
            {:error, ended_words(state, ended), state}
        end

      {:session_lost, ^session, reason} ->
        {:error, reason, session_ended(state, reason)}
    after
      wait ->
        {:error, reason} = program_timeout(state)
        {:error, reason, stop_reader(state)}
    end
  end

  defp program_timeout(state), do: {:error, "timeout: #{state.name} did not answer"}

  defp send_program(state, line, deadline) do
    case remaining(deadline) do
      0 -> program_timeout(state)
      wait -> Opus.Programs.Session.send(state.grant, state.session.session, [line], wait)
    end
  end

  defp notify(state, method, deadline) do
    line = Jason.encode!(Message.encode_notification(method))

    case send_program(state, line, deadline) do
      {:ok, :running} -> {:ok, state}
      {:ok, ended} -> program_ended(state, ended)
      {:error, reason} -> {:error, reason, session_ended(state, :refused)}
    end
  end

  # What the program wrote: an answer a call's task awaits goes to it, the
  # one `awaited` id is answered back, the program's own request is
  # answered `-32601`, a tools-changed notification lists its tools again,
  # and anything else is dropped.
  defp on_lines(state, lines, awaited) do
    Enum.reduce(lines, {state, nil}, fn line, {state, found} ->
      case Message.decode_json(line) do
        {:ok, %Message{type: type, id: ^awaited} = message}
        when type in [:response, :error] and awaited != nil ->
          {state, {:ok, message}}

        {:ok, %Message{type: type, id: id} = message} when type in [:response, :error] ->
          case Map.pop(state.pending, id) do
            {task, pending} when is_pid(task) ->
              send(task, {:rpc_reply, id, message})
              {%{state | pending: pending}, found}

            _ ->
              {state, found}
          end

        {:ok, %Message{type: :notification, method: "notifications/tools/list_changed"}} ->
          send(self(), :relist)
          {state, found}

        {:ok, %Message{type: :request, id: id, method: method}} ->
          refuse_program_request(state, id, method)
          {state, found}

        _ ->
          {state, found}
      end
    end)
  end

  defp refuse_program_request(state, id, method) do
    with %{session: session} <- state.session do
      error = %{
        "jsonrpc" => "2.0",
        "id" => id,
        "error" => %{"code" => -32_601, "message" => "method not supported: #{method}"}
      }

      _ = Opus.Programs.Session.send(state.grant, session, [Jason.encode!(error)])
    end

    :ok
  end

  # The program's session ended: every call awaiting it fails, and the next
  # call opens it again.
  defp session_ended(state, reason) do
    for {id, task} <- state.pending, do: send(task, {:rpc_failed, id, reason})

    case state.session do
      %{reader: reader} when is_pid(reader) ->
        Process.unlink(reader)
        Process.exit(reader, :kill)

      _none_or_unread ->
        :ok
    end

    %{state | session: nil, pending: %{}}
  end

  defp drop_session(%State{session: nil} = state, _reason), do: state
  defp drop_session(state, reason), do: session_ended(state, reason)

  # The session is read only while an answer is outstanding on it: a recv
  # is activity to the service, which ends a session with none within its
  # idle period, so a reader polling an idle session would keep it running
  # for ever. Lines the program writes while no one reads wait in the
  # service's buffer and are read by the next reader, from `after`.
  defp after_read(state, last, ended, reader, awaiting?) do
    case state.session do
      %{reader: ^reader} = session ->
        session = %{session | after: max(session.after, last)}

        cond do
          ended != :running ->
            send(reader, :stop)
            session_ended(%{state | session: session}, ended)

          awaiting? or state.pending != %{} ->
            send(reader, {:continue, session.after})
            %{state | session: session}

          true ->
            send(reader, :stop)
            Process.unlink(reader)
            %{state | session: %{session | reader: nil}}
        end

      _other ->
        send(reader, :stop)
        state
    end
  end

  defp start_reader(state) do
    case state.session do
      %{reader: nil, session: session, after: after_seq} = entry ->
        server = self()
        grant = state.grant
        reader = spawn_link(fn -> read(server, grant, session, after_seq) end)
        %{state | session: %{entry | reader: reader}}

      _running_or_gone ->
        state
    end
  end

  defp stop_reader(state) do
    case state.session do
      %{reader: reader} = entry when is_pid(reader) and state.pending == %{} ->
        Process.unlink(reader)
        Process.exit(reader, :kill)
        %{state | session: %{entry | reader: nil}}

      _ ->
        state
    end
  end

  # A reader: one recv at a time from `after`, each answer handed to the
  # client, which says whether to read on.
  defp read(server, grant, session, after_seq) do
    case Opus.Programs.Session.recv(grant, session, after_seq, @recv_wait_ms) do
      {:ok, %{lines: lines, running: running, ended_by: ended_by}} ->
        last = if lines == [], do: after_seq, else: List.last(lines).seq
        ended = if running, do: :running, else: ended(ended_by)
        send(server, {:session_lines, session, Enum.map(lines, & &1.text), last, ended, self()})

        receive do
          {:continue, from} -> read(server, grant, session, from)
          :stop -> :ok
        end

      {:error, reason} ->
        send(server, {:session_lost, session, reason})
    end
  end

  # A call's one exchange, from its task: its line sent on the program's
  # session, then the answer this client hands back by its id.
  defp exchange(state, request, wait) do
    %{session: session} = state.session
    id = request["id"]

    case Opus.Programs.Session.send(state.grant, session, [Jason.encode!(request)]) do
      {:ok, :running} ->
        receive do
          {:rpc_reply, ^id, message} ->
            {:ok, message}

          {:rpc_failed, ^id, reason} ->
            {:error, ended_words(state, reason)}
        after
          wait -> {:error, {:uncertain, "timeout: #{request["method"]}"}}
        end

      {:ok, :ended} ->
        {:backends_refused, :session_ended, nil}

      {:ok, {:ended_by, _cause}} ->
        {:backends_refused, :session_ended, nil}

      {:error, {:refused, :unknown_session, _boot}} ->
        {:backends_refused, :session_ended, nil}

      {:error, {:refused, code, boot}} when is_atom(code) ->
        {:backends_refused, code, boot}

      {:error, reason} ->
        {:error, said(backends_words(state, reason))}
    end
  end

  # A start refused for room says so and no more: its words reach whoever
  # called the tool, a reagent in a chain among them, which is untrusted
  # code, so they name no program, size or sum (the person reads those on
  # Aqua's turn, the terminal and the Aqua page). Tagged so that its log
  # line says only that it was refused for room.
  defp backends_words(state, {:refused, {:capacity, _held}, _boot}), do: no_room(state, :memory)
  defp backends_words(state, {:refused, :capacity, _boot}), do: no_room(state, :places)
  defp backends_words(state, :capacity), do: no_room(state, :places)
  defp backends_words(_state, reason), do: backends_reason(reason)

  defp no_room(state, :memory),
    do: {:no_room, Prima.Refusal.message({:program_full, state.name, :withheld, %{}})}

  defp no_room(state, :places),
    do: {:no_room, Prima.Refusal.message({:program_full, state.name, nil, %{}})}

  defp said({:no_room, sentence}), do: sentence
  defp said(words), do: words

  defp backends_reason({:refused, code, _boot}), do: "the backends service refused (#{code})"

  defp backends_reason({:unreadable, _error}),
    do: "the backends service answered something unreadable"

  defp backends_reason(:backends_not_configured), do: "no backends service is configured"
  defp backends_reason(:backends_unavailable), do: "the backends service is unavailable"

  defp backends_reason(:protocol_mismatch),
    do: "the backends service speaks another protocol version"

  defp backends_reason(:deadline), do: "the backends service did not answer in time"
  defp backends_reason(:control_plane_lost), do: "this server does not own its control plane"

  defp backends_reason(:claimed_elsewhere),
    do: "another boot of this server holds its program"

  defp backends_reason(:claim_unavailable),
    do: "which server holds this server's program could not be read"

  defp backends_reason({:control_too_large, limit}),
    do: "this server's program and its env exceed what one sync may carry (#{limit} bytes)"

  defp backends_reason({:env_unresolved, name}),
    do: "env #{name} does not resolve to a single-field vault entry"

  defp backends_reason(reason), do: reason

  # `state.error` surfaces to callers and the status view: a sentence,
  # never a term's spelling. The program's own words are another party's,
  # treated as they are taken (`Prima.Sanitizer.foreign/2`) and carried
  # under the program's name on a line of their own (`Prima.Refusal.said/2`).
  defp fail_initialize(state, reason) do
    failure = failure(reason)
    state = %{state | status: :error, error: error_line(state, failure), failure: failure}

    Logger.error("[Opus.Programs.Mcp] Failed to initialize #{state.name}: " <> log_reason(reason))

    {:error, state.error, state}
  end

  defp failure_sentence({:no_room, sentence}), do: sentence
  defp failure_sentence(reason) when is_binary(reason), do: reason
  defp failure_sentence(%{__exception__: true} = exception), do: Exception.message(exception)
  defp failure_sentence(reason), do: Refusals.render(reason)

  # What a caller is answered for a failure: the program's own words still
  # tagged as its own, treated, any other reason its sentence.
  defp failure({:outside_error, words}), do: {:outside_error, Prima.Sanitizer.foreign(words)}
  defp failure(reason), do: failure_sentence(reason)

  defp error_line(state, {:outside_error, words}), do: Prima.Refusal.said(state.name, words)
  defp error_line(_state, sentence), do: sentence

  # A reason as the log prints it; a refusal for room as that alone: its
  # sentence names the person's programs and their sizes, which no log
  # line carries.
  defp log_reason({:no_room, _sentence}), do: "a start was refused for room"
  defp log_reason(reason), do: Prima.LogFilter.inspect_reason(reason)

  defp can_reinit?(%{last_init_attempt: nil}), do: true

  defp can_reinit?(%{last_init_attempt: last}),
    do: System.monotonic_time(:millisecond) - last >= @reinit_cooldown_ms

  defp next_request_id(%{request_id: id} = state), do: {id + 1, %{state | request_id: id + 1}}
end
