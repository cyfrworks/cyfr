# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ToolServers.Server do
  @moduledoc """
  GenServer managing a connection to a single remote MCP server: one row
  of `connections`, reached at its URL. A program whose `talk` is `mcp` is
  spoken to by `Opus.Programs.Mcp`, whose call code this process shares
  (a call's admission, its task and the round trips of a tool's call or a
  read of an offering, the paged listing and the reading of an answer),
  supplying its own exchange: one HTTP POST.

  One process per active connection, keyed by its CYFR, name and athanor
  (`key/3`), its registration naming the opening it serves
  (`Opus.ToolServers.ServerSupervisor.registration/1`).
  Connects lazily on first access. Discovered tool definitions are cached.

  ## HTTP transport

  Uses Streamable HTTP (JSON-RPC 2.0 over HTTP POST) as defined by the
  MCP spec. Each request gets a fresh HTTP request — no persistent
  connection. Connecting is a stateless `server/discover` probe under the
  current protocol revision, which states what the server offers, falling
  back to the legacy initialize → initialized handshake for third-party
  servers still on the older revision (see `connect/1`), whose `initialize`
  answer states it. A server is asked `tools/list` only when it declares
  tools, so one that offers only resources or prompts connects. Every
  request's timeout bounds its wall time, however the peer trickles its
  reply. A legacy peer that issues an `Mcp-Session-Id` at
  `initialize` gets it back on every later request until the next connect,
  and the id is kept and masked as the resolved credential headers are. A
  configured `mcp-session-id` header wins over an issued id, which is then
  not kept, and is masked as a credential header. An issued id that is not
  visible ASCII, or shorter than the 8 bytes masking needs, is not kept: the
  connect fails saying so.
  A paged `tools/list` is followed through its `nextCursor` to the last
  page, and a listing longer than 20 pages, or not finished within the
  handshake limit of its first request, fails the connect
  (`Opus.Programs.Mcp.list_pages/4`). A reply whose content type is
  `text/event-stream` is read as an event stream, its last event the
  answer; any other is read as JSON.

  A server's resources and prompts, when it declares them, are read as a
  tool is called (`offering/2`), in a task linked to this process:
  `resources/list` with
  `resources/templates/list` and `prompts/list`, each paged and bounded as
  `tools/list` is, `resources/read` and `prompts/get`. An offering the
  server did not declare is never asked of it.

  A connect checks every `vault:` header template against this server's
  URL from the entries' metadata (`Sanctum.Vault.destination_matches?/3`)
  before it unseals any (`Sanctum.VaultReader.unseal_for/4`): an entry
  whose destination does not admit a `POST` there fails the connect
  `destination_mismatch` with nothing unsealed or sent. A failed connect
  answers its caller with the sentence it keeps as its status error, the
  injected credentials masked out of it.

  ## Vault revisions

  Before a connect resolves anything, the process reads the revision token
  of every vault entry its header templates name
  (`Sanctum.VaultReader.revisions/3`: the payload revision and the binding
  digest) and keeps them for as long as it serves with what it resolved
  (`vault_revisions/1`). The reconciler's periodic pass compares them with
  the store, so a rotation, rebind or revocation whose announcement never
  arrived still ends this process. Read before resolving, a change in
  between leaves a token older than the material, which the pass reads as
  moved: a spurious restart, never a missed one.
  """

  # Temporary: a server is started on demand (`ServerSupervisor.ensure_started/1`),
  # so one that stops is started again by its next use, with the stored
  # configuration. Restarted by its supervisor instead, a server that keeps
  # failing (a bad upstream, a crash) would spend the supervisor's restart
  # intensity, and the supervisor reaching it shuts down every server of
  # every athanor at once.
  use GenServer, restart: :temporary
  require Logger

  alias Opus.Programs.Mcp
  alias Prima.MCP.{Message, Protocol}
  alias Sanctum.Refusals

  @initialize_timeout_ms 15_000
  # How long a caller waits for a connect.
  @connect_call_timeout_ms 60_000
  # Client-side deadline for a call_tool round-trip. The upstream timeout is
  # operator-settable per connection (its timeout_ms), so the caller's wait
  # must cover the largest upstream budget we allow — otherwise a slow-but-
  # legitimate call outlives its caller and replies to nobody. init/1 clamps
  # the configured timeout below this with slack for dispatch overhead.
  @call_timeout_ms 120_000
  @max_upstream_timeout_ms @call_timeout_ms - 10_000
  @registry Opus.ToolServers.ServerRegistry

  @reinit_cooldown_ms 5_000
  # The header a Streamable HTTP peer names its session in.
  @session_id_header "mcp-session-id"
  # The shortest credential value masked out of what a peer answers: a
  # shorter one would mangle unrelated text ("gzip").
  @min_masked_bytes 8
  # 10 MB
  @max_response_body_bytes 10_485_760

  # ============================================================================
  # Client API
  # ============================================================================

  def start_link(config) do
    key = key(instance!(config), config[:name], athanor_id!(config))

    # The Registry value is the opening this process serves and the digest
    # of its config; ServerSupervisor.ensure_started/1 compares it against
    # the stored row's to replace a process of a changed config or of an
    # earlier opening.
    GenServer.start_link(__MODULE__, config,
      name:
        {:via, Registry, {@registry, key, Opus.ToolServers.ServerSupervisor.registration(config)}}
    )
  end

  @doc false
  # The registry key of a server process: its CYFR, its name and its
  # athanor, so two CYFRs' servers of one name and athanor run apart. The
  # opening a process serves is its registration's, not the key's.
  def key(%Prima.Instance{id: id}, name, athanor_id), do: {id, name, athanor_id}

  @doc false
  # The athanor a server config belongs to. Required: a server row without
  # one has no vault to resolve headers from and no tenant to be listed in.
  def athanor_id!(config) do
    case config[:athanor_id] do
      id when is_binary(id) and id != "" ->
        id

      other ->
        raise ArgumentError,
              "Opus.ToolServers.Server: config requires :athanor_id, got #{Prima.LoggerContext.shape(other)}"
    end
  end

  @doc false
  # The CYFR a server config belongs to (`Opus.ToolServers.Servers.server_config/2`
  # sets it from the context that read the row). Required: every read the
  # process makes is that CYFR's.
  def instance!(config) do
    case config[:instance] do
      %Prima.Instance{} = instance ->
        instance

      other ->
        raise ArgumentError,
              "Opus.ToolServers.Server: config requires :instance, got #{Prima.LoggerContext.shape(other)}"
    end
  end

  @doc """
  The revision token (`Sanctum.VaultReader.revisions/3`) of each vault
  entry the server process `pid` resolved its credentials against, or
  `:none` while it is not connected and serves with nothing resolved. A
  process that does not answer within 5 s answers `:none` too; the next
  pass asks again.
  """
  @spec vault_revisions(pid()) ::
          {:ok, %{String.t() => Sanctum.VaultReader.revision() | :inactive}} | :none
  def vault_revisions(pid) when is_pid(pid) do
    GenServer.call(pid, :vault_revisions, 5_000)
  catch
    :exit, _reason -> :none
  end

  @doc """
  Get cached tool definitions from the external server.
  Triggers initialization if not yet connected. A connect that fails
  answers `{:error, sentence}`: the sentence the process keeps as its
  status error, with the credentials it injected masked out.
  """
  @spec get_tools(Prima.Instance.t(), String.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def get_tools(instance, name, athanor_id) do
    case lookup(instance, name, athanor_id) do
      {:ok, pid} -> Mcp.call_server(pid, :get_tools, @connect_call_timeout_ms)
      {:error, _} = err -> err
    end
  end

  @doc """
  What the server offers, connecting it as `get_tools/3` does: its tools,
  and which of its resources and prompts it declares.
  """
  @spec offerings(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, %{tools: [map()], declared: [:prompts | :resources]}} | {:error, term()}
  def offerings(instance, name, athanor_id) do
    case lookup(instance, name, athanor_id) do
      {:ok, pid} -> Mcp.call_server(pid, :offerings, @connect_call_timeout_ms)
      {:error, _} = err -> err
    end
  end

  @doc "Call a tool on the server process a caller already holds."
  @spec call_tool(pid(), String.t(), map()) :: {:ok, term()} | {:error, term()}
  def call_tool(pid, tool_name, arguments) when is_pid(pid),
    do: Mcp.call_server(pid, {:call, {:tool, tool_name, arguments}}, @call_timeout_ms)

  @typedoc "A read of a server's resources or prompts (`offering/2`)."
  @type offering ::
          {:resources, :list}
          | {:resources, :read, String.t()}
          | {:prompts, :list}
          | {:prompts, :get, String.t(), map()}

  @doc """
  Read the resources or prompts of the server process a caller already
  holds, as `call_tool/3` calls a tool: its resources and their templates
  (`resources/list` and `resources/templates/list`, each to its last page),
  one resource by its uri (`resources/read`), its prompts (`prompts/list`,
  to its last page) or one prompt with its arguments (`prompts/get`). The
  answer is the server's, its credentials masked out. A server that did not
  declare that offering is never asked it, and the read is refused saying
  so.
  """
  @spec offering(pid(), offering()) :: {:ok, map()} | {:error, term()}
  def offering(pid, asked) when is_pid(pid),
    do: Mcp.call_server(pid, {:call, asked}, @call_timeout_ms)

  @doc """
  Get the connection status of the external server.
  """
  def status(instance, name, athanor_id) do
    case lookup(instance, name, athanor_id) do
      {:ok, pid} -> GenServer.call(pid, :status)
      {:error, :not_running} -> :disconnected
    end
  catch
    # A process busy connecting answers nothing until it is done.
    :exit, _ -> %{status: :connecting, tool_count: 0, server_info: nil}
  end

  @doc """
  Reinitialize the connection (e.g., after config change). A connect that
  fails answers as `get_tools/3` does: the masked sentence.
  """
  @spec reinitialize(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, atom()} | {:error, term()}
  def reinitialize(instance, name, athanor_id) do
    case lookup(instance, name, athanor_id) do
      {:ok, pid} -> Mcp.call_server(pid, :reinitialize, @connect_call_timeout_ms)
      {:error, _} = err -> err
    end
  end

  defp lookup(instance, name, athanor_id) do
    # A process of an earlier opening of the CYFR is not this opening's.
    case Registry.lookup(@registry, key(instance, name, athanor_id)) do
      [{pid, {activation, _digest}}] when activation == instance.activation -> {:ok, pid}
      _none_or_earlier -> {:error, :not_running}
    end
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  defmodule State do
    @moduledoc false
    # `headers` holds RESOLVED credential values (vault references already
    # unsealed to plaintext) and the session id a legacy peer issued, and
    # `raw_headers` may carry inline ones. OTP prints `inspect(state)` in
    # every GenServer crash/exit report, so both are excluded from Inspect
    # — a crashed call must not write credentials into the log — and so is
    # `url`, whose path may be one.
    @derive {Inspect, except: [:headers, :raw_headers, :url]}
    defstruct [
      :name,
      :url,
      :timeout_ms,
      # The CYFR the row is in: every context and actor this process
      # builds is that CYFR's.
      :instance,
      :athanor_id,
      :server_id,
      :epoch,
      :server_info,
      :error,
      # What a call is answered with while the server is in error: the
      # last failure, the server's own words tagged as its own
      # (`Opus.Programs.Mcp.server_error/1`), masked as `error` is.
      :failure,
      :last_init_attempt,
      # Which era this peer speaks. Determined once per connection and
      # cached: it is a property of the server, not of a request, and
      # re-probing on every call would double the traffic to a legacy peer
      # forever.
      :era,
      raw_headers: %{},
      headers: %{},
      # Every vault entry the header templates name, and the revision
      # token of each as read before the last connect resolved them; nil
      # until then.
      vault_names: [],
      vault_revisions: nil,
      status: :disconnected,
      tools: [],
      # What the server declared it offers, sorted, among `:prompts`,
      # `:resources` and `:tools`: what it is asked for, and nothing else.
      offers: [],
      request_id: 0,
      # Upstream calls currently running, each in a task linked to this
      # process: %{task_pid => {monitor_ref, from, caller_ref}}.
      in_flight: %{},
      # What each running call asked: %{task_pid => call}.
      calls: %{}
    ]
  end

  # Exits are trapped so a stop — a vault change, a deleted row, an archived
  # athanor — runs `terminate/2`, which ends every upstream call still in
  # flight with the credentials this process resolved.
  @impl true
  def init(config) do
    Process.flag(:trap_exit, true)

    state = %State{
      name: config[:name],
      url: config[:url],
      server_id: config[:id],
      epoch: config[:epoch],
      raw_headers: config[:headers] || %{},
      vault_names: vault_names(config),
      timeout_ms:
        min(
          config[:timeout_ms] || Opus.ToolServers.Servers.default_timeout_ms(),
          @max_upstream_timeout_ms
        ),
      instance: instance!(config),
      athanor_id: athanor_id!(config)
    }

    {:ok, state}
  end

  @impl true
  def handle_call(asked, _from, state) when asked in [:get_tools, :offerings] do
    case connected(state) do
      {:ok, state} -> {:reply, {:ok, offered(asked, state)}, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:call, asked}, from, state), do: dispatch_call(state, from, {asked, 0})

  @impl true
  def handle_call(
        :vault_revisions,
        _from,
        %{status: :ready, vault_revisions: %{} = revs} = state
      ),
      do: {:reply, {:ok, revs}, state}

  def handle_call(:vault_revisions, _from, state), do: {:reply, :none, state}

  @impl true
  def handle_call(:status, _from, state) do
    info = %{
      name: state.name,
      url: state.url,
      status: state.status,
      tool_count: length(state.tools),
      server_info: state.server_info,
      error: state.error
    }

    {:reply, info, state}
  end

  @impl true
  def handle_call(:reinitialize, _from, state) do
    state = %{
      state
      | status: :disconnected,
        tools: [],
        server_info: nil,
        error: nil,
        headers: %{}
    }

    case do_initialize(state) do
      {:ok, state} -> {:reply, {:ok, state.status}, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  # The server connected, connecting it when it is not, or why not: once
  # disconnected, and again in error once the backoff allows.
  defp connected(%{status: :ready} = state), do: {:ok, state}
  defp connected(%{status: :disconnected} = state), do: do_initialize(state)

  defp connected(%{status: :error} = state) do
    if can_reinit?(state), do: do_initialize(state), else: {:error, state.error, state}
  end

  defp offered(:get_tools, state), do: state.tools
  defp offered(:offerings, state), do: %{tools: state.tools, declared: state.offers -- [:tools]}

  # Runs a call in a task linked to this process, or answers why it cannot
  # run: a tool's
  # (`{:tool, name, arguments}`) or a read of the server's resources or
  # prompts (`t:offering/0`), each only of a server that declared it
  # (`Opus.Programs.Mcp.admit/2`). A not-yet-ready server is brought up
  # first, as a listing does (`connected/1`).
  defp dispatch_call(state, from, {asked, _attempt} = call) do
    state =
      case connected(state) do
        {:ok, state} -> state
        {:error, _reason, state} -> state
      end

    case Mcp.admit(state, asked) do
      :ok -> start_call(state, from, call)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # Runs one call's upstream round trips in a task of its own, linked to
  # this process (`Opus.Programs.Mcp.start_call/5`), so one slow server
  # never head-of-line-blocks every other caller of the same server for up
  # to their full call timeout, and a call ends with this process. The task
  # gets a snapshot of state (resolved headers, masking material) and
  # replies directly; config (re)resolution stays serialized in the
  # GenServer above. Of the tool catalogue the snapshot keeps only the
  # called tool's entry, whose schema names the arguments the server asked
  # to have mirrored into headers (`param_headers/2`); the rest would be
  # copied into every task heap for nothing. What the server answers is
  # masked before it is handed back (`mask_credentials/2`).
  defp start_call(state, from, {asked, _attempt} = call) do
    snapshot = %{state | tools: called_tool(state.tools, asked), in_flight: %{}, calls: %{}}
    exchange = fn request, wait_ms -> http_post(%{snapshot | timeout_ms: wait_ms}, request) end

    run = fn ids ->
      exchange
      |> Mcp.call_upstream(asked, %{
        name: snapshot.name,
        first_id: ids.first,
        timeout_ms: snapshot.timeout_ms
      })
      |> masked(snapshot)
    end

    case Mcp.start_call(state, from, call, run, %{
           supervisor: Opus.ToolServers.TaskSupervisor,
           log: &log_reason(&1, snapshot)
         }) do
      {:ok, _task_pid, _ids, state} -> {:noreply, state}
      {:error, sentence} -> {:reply, {:error, sentence}, state}
    end
  end

  defp masked({:ok, result}, state), do: {:ok, mask_credentials(result, state)}
  defp masked({:error, reason}, state), do: {:error, mask_failure(reason, state)}

  @impl true
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Mcp.call_down(state, ref, pid, reason) do
      {:forget, task_pid} -> {:noreply, Mcp.forget_call(state, task_pid)}
      :none -> {:noreply, state}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  # OTP crash reports and :sys.get_status print the state, the last message
  # and the exit reason — which can hold resolved credential header values.
  @impl true
  def format_status(status), do: Opus.Programs.StatusRedaction.format_status(status)

  @impl true
  def terminate(reason, state) do
    Logger.info(
      "[Opus.ToolServers.Server] #{state.name} shutting down: #{log_reason(reason, state)}"
    )

    Mcp.stop_calls(state, "Server #{state.name} stopped mid-call")
  end

  # ============================================================================
  # MCP Handshake
  # ============================================================================

  defp do_initialize(state) do
    Logger.info(
      "[Opus.ToolServers.Server] Connecting to #{state.name} at #{URI.parse(state.url).host}"
    )

    state = %{state | last_init_attempt: System.monotonic_time(:millisecond)}

    case record_revisions(state) do
      {:ok, state} -> http_initialize(state)
      {:error, reason, state} -> fail_initialize(state, reason)
    end
  end

  # The revisions are read before anything is resolved (see the module
  # doc); a store that cannot answer fails the connect closed, as a
  # resolve against it would.
  defp record_revisions(%State{vault_names: []} = state),
    do: {:ok, %{state | vault_revisions: %{}}}

  defp record_revisions(state) do
    case Sanctum.VaultReader.revisions(state.instance, state.athanor_id, state.vault_names) do
      {:ok, revisions} -> {:ok, %{state | vault_revisions: revisions}}
      {:error, _reason} -> {:error, {:unavailable, "Vault"}, state}
    end
  end

  defp vault_names(config), do: Prima.VaultRef.names(config[:headers] || %{})

  defp http_initialize(state) do
    # The handshake runs inside handle_call while callers wait only
    # @initialize_timeout_ms — clamp the wire timeout to match, so a
    # stalling upstream cannot head-of-line-block the server process for
    # the full per-call budget. The operator's timeout applies to tool
    # calls, which run in tasks of their own.
    handshake_timeout = min(state.timeout_ms, @initialize_timeout_ms)
    call_timeout = state.timeout_ms

    # Headers are resolved before the `with`, not inside it: `with` does not
    # export its bindings to `else`, and the failure arm must mask with the
    # resolved headers. The outer state's `headers` is the struct's empty
    # default (reset on every `:reinitialize`), which masks nothing, so an
    # upstream echoing the Authorization header into its error body would
    # carry it out whole through `state.error`.
    case resolve_headers(state.raw_headers, {state.instance, state.athanor_id, state.url}) do
      {:error, reason} ->
        fail_initialize(state, reason)

      {:ok, resolved_headers} ->
        state = %{state | headers: resolved_headers, timeout_ms: handshake_timeout}

        # `connected` rather than rebinding `state`: the else arm below must
        # see the headers-resolved state, and a `with` pattern binding would
        # leave it looking at whatever the enclosing scope still holds.
        with :ok <- validate_server_url(state.url),
             {:ok, tools, server_info, connected} <- connect(state) do
          state = %{
            connected
            | timeout_ms: call_timeout,
              status: :ready,
              tools: tools,
              server_info: mask_credentials(server_info, connected),
              error: nil
          }

          Logger.info(
            "[Opus.ToolServers.Server] Connected to #{state.name} (#{state.era}): " <>
              "#{length(tools)} tools discovered"
          )

          {:ok, state}
        else
          # A failure after `initialize` carries the state that holds the
          # peer's session, so the sentence is masked with it too.
          {:error, reason, failed} -> fail_initialize(failed, reason)
          {:error, reason} -> fail_initialize(state, reason)
        end
    end
  end

  # `state.error` surfaces to callers and the status view — the same egress
  # rule as results: a sentence, never a term's spelling, with the
  # credentials this plane injected masked out of it before a transport
  # exception that echoed them can carry one out. The caller is answered
  # with that same masked sentence and never the reason itself, which can
  # be an upstream's own error message quoting a header it was sent. The
  # log gets the masked term (`log_reason/2`); the credential is never the
  # diagnostic part.
  # The server's own words are another party's, treated as they are taken
  # (`Prima.Sanitizer.foreign/2`) and carried under its name on a line of
  # their own (`Prima.Refusal.said/2`).
  defp fail_initialize(state, reason) do
    failure = failure(reason, state)
    state = %{state | status: :error, error: error_line(state, failure), failure: failure}

    Logger.error(
      "[Opus.ToolServers.Server] Failed to initialize #{state.name}: " <>
        log_reason(reason, state)
    )

    {:error, state.error, state}
  end

  defp failure_sentence(reason) when is_binary(reason), do: reason
  defp failure_sentence(%{__exception__: true} = exception), do: Exception.message(exception)
  defp failure_sentence(reason), do: Refusals.render(reason)

  # What a caller is answered for a failure, masked as `state.error` is:
  # the server's own words still tagged as its own, any other reason its
  # sentence.
  defp failure({:outside_error, words}, state),
    do: {:outside_error, Prima.Sanitizer.foreign(mask_failure(words, state))}

  defp failure(reason, state), do: mask_failure(failure_sentence(reason), state)

  defp error_line(state, {:outside_error, words}), do: Prima.Refusal.said(state.name, words)
  defp error_line(_state, sentence), do: sentence

  # Try the current protocol first; fall back to the handshake only when the
  # answer says the peer cannot speak it.
  #
  # The fallback exists for third-party servers, which are on their own release
  # cadence and mostly still expect `initialize`. It is not a compatibility
  # shim for anything CYFR ships: the backends service speaks the current revision,
  # so the bundled deployment never takes this path. The specification
  # prescribes exactly this probe — attempt a modern request, and read the body
  # of a `400` before concluding the peer is legacy, because a modern server
  # also answers `400` for an unsupported version or a bad header.
  defp connect(state) do
    case discover(%{state | era: :modern}) do
      {:ok, offers, state} ->
        case listed(offers, state) do
          {:ok, tools, listed} ->
            {:ok, tools, nil, %{listed | offers: offers}}

          {:legacy, _state} ->
            {:error,
             {:failed, "#{state.name} answered its discovery and not its listing of tools"}}

          {:error, reason} ->
            {:error, reason}
        end

      {:legacy, state} ->
        Logger.info("[Opus.ToolServers.Server] #{state.name} speaks a pre-2026-07-28 revision")
        legacy_connect(%{state | era: :legacy})

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The current revision's probe, `server/discover`, which states what the
  # server offers without a session. A peer that cannot speak the current
  # revision answers it as `refused_status/3` reads one, or as a method it
  # does not know (-32601).
  defp discover(state) do
    {request_id, state} = next_request_id(state)

    case http_post(state, Message.encode_request(request_id, "server/discover", %{})) do
      {:ok, %Message{type: :response, result: result}} -> {:ok, Mcp.declared(result), state}
      {:ok, %Message{type: :error, error: %{"code" => -32_601}}} -> {:legacy, state}
      {:ok, %Message{type: :error, error: error}} -> {:error, Mcp.server_error(error)}
      {:legacy, state} -> {:legacy, state}
      {:error, reason} -> {:error, reason}
    end
  end

  # The tools a server lists, asked only of one that declares them.
  defp listed(offers, state),
    do: if(:tools in offers, do: send_tools_list(state), else: {:ok, [], state})

  defp legacy_connect(state) do
    case send_initialize(state) do
      {:ok, init_result, state} ->
        offers = Mcp.declared(init_result)

        with :ok <- send_initialized_notification(state),
             {:ok, tools, listed} <- listed(offers, state) do
          {:ok, tools, server_info(init_result), %{listed | offers: offers}}
        else
          # `state` is the one `initialize` answered, which holds the peer's
          # session, so a failure after it is masked with that session.
          # A legacy peer has no fall-forward; a second `:legacy` here would
          # mean the handshake itself was refused, which is a failure rather
          # than an era.
          {:legacy, _state} -> {:error, "#{state.name} refused both protocol eras", state}
          {:error, reason} -> {:error, reason, state}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp send_initialize(state) do
    {request_id, state} = next_request_id(state)

    body =
      Message.encode_request(request_id, "initialize", %{
        "protocolVersion" => Protocol.legacy_version(),
        "capabilities" => %{},
        "clientInfo" => %{
          "name" => "cyfr",
          "version" => Prima.Version.current()
        }
      })

    case http_exchange(state, body) do
      {{:ok, %Message{type: :response, result: result}}, resp_headers} ->
        with {:ok, state} <- keep_session(state, resp_headers), do: {:ok, result, state}

      {{:ok, %Message{type: :error, error: error}}, _resp_headers} ->
        {:error, Mcp.server_error(error)}

      {{:error, reason}, _resp_headers} ->
        {:error, reason}
    end
  end

  # The peer's session id is kept among the resolved headers, so it goes
  # out on every later request of this connection and is a secret wherever
  # they are: excluded from Inspect, redacted from the status, masked out
  # of what the peer answers and of the log. The next connect resolves the
  # headers afresh, without it. A configured `mcp-session-id` header wins
  # and an issued id is then not kept. An issued id is kept only when it can
  # be both sent and masked: visible ASCII (the specification's
  # `0x21`-`0x7E`), since it goes back out as a header value, and at least
  # @min_masked_bytes long, since a shorter one would not be masked; any
  # other fails the connect.
  defp keep_session(state, resp_headers) do
    case List.keyfind(resp_headers, @session_id_header, 0) do
      nil ->
        {:ok, state}

      {_name, id} ->
        cond do
          configured_session?(state) ->
            {:ok, state}

          not String.match?(id, ~r/^[\x21-\x7e]+$/) ->
            {:error, "#{state.name} issued a session id that is not visible ASCII"}

          byte_size(id) < @min_masked_bytes ->
            {:error, "#{state.name} issued a session id too short to keep"}

          true ->
            {:ok, %{state | headers: Map.put(state.headers, @session_id_header, id)}}
        end
    end
  end

  defp configured_session?(state),
    do: Enum.any?(Map.keys(state.raw_headers), &session_header?/1)

  defp session_header?(key), do: key |> to_string() |> String.downcase() == @session_id_header

  defp send_initialized_notification(state) do
    body = Message.encode_notification("notifications/initialized")

    case http_post(state, body) do
      # Notifications may return empty or accepted
      {:ok, _} -> :ok
      # Some servers don't respond to notifications
      {:error, :empty_response} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # The listing is the upstream's words as much as a result is, and is
  # stored, answered and drawn: each page is masked as a tool call's result
  # is, as it is read (`http_list_page/3`), and the whole is then taken in as
  # every server's is (`Opus.Programs.Mcp.list_tools/4`). A modern peer's
  # tool whose `x-mcp-header` marks MCP does not allow (`marks/1`) is left
  # out of it, as MCP requires of an HTTP client, so the server's other
  # tools stay usable.
  defp send_tools_list(state) do
    case Mcp.list_tools(state, state.name, &http_list_page/3, state.timeout_ms) do
      {:ok, tools, state} -> {:ok, admitted(tools, state), state}
      {:error, sentence, _state} -> {:error, {:failed, sentence}}
      {:legacy, state} -> {:legacy, state}
      {:error, reason} -> {:error, reason}
    end
  end

  defp admitted(tools, %{era: :modern} = state), do: Enum.filter(tools, &admitted?(&1, state))
  defp admitted(tools, _state), do: tools

  defp admitted?(%{"inputSchema" => %{} = schema} = tool, state) do
    case marks(schema) do
      {:ok, _marks} ->
        true

      {:invalid, why} ->
        Logger.warning(
          "[Opus.ToolServers.Server] #{state.name} lists the tool #{inspect(tool["name"])}, " <>
            "left out: #{why}"
        )

        false
    end
  end

  defp admitted?(_tool, _state), do: true

  # One page of the listing, its request waiting `wait_ms`, what is left of
  # the listing's limit; the state it hands on keeps its own timeout. Its
  # tools are masked before the intake reads them, so two names a mask makes
  # one are one name to the intake's check, and listed once; its cursor is
  # the server's own, handed back as it came.
  defp http_list_page(state, params, wait_ms) do
    {request_id, state} = next_request_id(state)
    request = Message.encode_request(request_id, "tools/list", params)

    case http_post(%{state | timeout_ms: wait_ms}, request) do
      {:ok, %Message{type: :response, result: %{"tools" => tools} = page}} ->
        {:ok, %{page | "tools" => mask_credentials(tools, state)}, state}

      {:ok, %Message{type: :response, result: result}} ->
        {:ok, result, state}

      {:ok, %Message{type: :error, error: error}} ->
        {:error, Mcp.server_error(error)}

      {:legacy, _state} ->
        {:legacy, state}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp server_info(%{"serverInfo" => info}) when is_map(info), do: info
  defp server_info(_init_result), do: nil

  # ============================================================================
  # HTTP Transport
  # ============================================================================

  defp http_post(state, body) do
    {reply, _resp_headers} = http_exchange(state, body)
    reply
  end

  # The reply to `body` and the headers it came with (`[]` when no
  # response was read).
  defp http_exchange(state, body) do
    body = maybe_add_meta(body, state.era)

    headers =
      [{"content-type", "application/json"}, {"accept", "application/json, text/event-stream"}]
      |> Enum.concat(protocol_headers(body, state.era, state.tools))
      |> merge_headers(state.headers)

    case Jason.encode(body) do
      {:ok, json_body} -> post_encoded(state, body, headers, json_body)
      {:error, _reason} -> {{:error, "Request encoding failed"}, []}
    end
  end

  defp post_encoded(state, body, headers, json_body) do
    # Pin to the validated IP on EVERY request (not just at init), with the
    # original hostname preserved for SNI/Host. This both blocks SSRF and
    # closes the DNS-rebinding gap that connecting by hostname would reopen.
    # A private server (Locus's backends on the compose network) is reachable
    # only when the operator named it in the private-egress allowlist.
    opts = [
      receive_timeout: state.timeout_ms,
      private_policy: :operator,
      # Enforced while the body streams in — the transfer aborts at the
      # ceiling, so a hostile peer cannot make this process buffer an
      # arbitrarily large body before a post-hoc check.
      max_response_bytes: @max_response_body_bytes
    ]

    case bounded_request(state, headers, json_body, opts) do
      {:ok, status, resp_headers, resp_body} when status in 200..299 ->
        {read_reply(state, resp_headers, resp_body, body), resp_headers}

      {:ok, status, resp_headers, resp_body} ->
        {refused_status(state, status, resp_body), resp_headers}

      {:error, reason} ->
        {request_failed(state, reason), []}
    end
  end

  # A request's timeout bounds its wall time, not only the wait for each
  # chunk, which restarts on every chunk that arrives: a peer trickling
  # bytes would otherwise hold the request, and a handshake or listing
  # waiting on it, for as long as it kept trickling. A request cut off is
  # a transport failure, whether it reached the peer not known.
  defp bounded_request(state, headers, json_body, opts) do
    task =
      Task.async(fn ->
        Sanctum.Egress.pinned_request(:post, state.url, headers, json_body, opts)
      end)

    case Task.yield(task, state.timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, reason}
      nil -> {:error, :timeout}
    end
  end

  # A 4xx while speaking the current revision is how a peer says it cannot.
  # The specification is explicit that the body has to be read before
  # falling back: a modern server also answers 4xx for an unsupported
  # version or a bad header, and those mean "retry differently", not "you
  # are talking to an older server".
  #
  # The body is inspected, never reflected — it may carry internal
  # diagnostics or credentials echoed back at us.
  defp refused_status(state, status, resp_body) do
    cond do
      # An auth rejection is never an era signal: a legacy retry re-sends
      # the same refused credential, wastes a round-trip, and logs "speaks a
      # pre-2026 revision" about a server whose only complaint is the bearer
      # token. Say what it is.
      status in [401, 403] ->
        {:error,
         "HTTP #{status} — the server refused the configured " <>
           "credentials; check the registered Authorization header"}

      state.era == :modern and status in 400..499 and not modern_error?(resp_body) ->
        {:legacy, state}

      true ->
        {:error, "HTTP #{status}"}
    end
  end

  defp request_failed(_state, {:response_too_large, _size, _max}),
    do: {:error, "Response too large (max 10MB)"}

  # SSRF/DNS validation failures are safe, descriptive strings.
  defp request_failed(_state, {:refused, _type, reason}), do: {:error, reason}

  # Transport/connection failure — log detail internally, surface a generic
  # message to the caller. Whether the request reached the server is not
  # known from here.
  defp request_failed(state, reason) do
    Logger.debug(
      "[Opus.ToolServers.Server] request to #{state.name} failed: " <> log_reason(reason, state)
    )

    {:error, {:uncertain, "Request failed"}}
  end

  # Per-request metadata. There is no handshake in this revision, so a request
  # that omits it is malformed rather than merely terse.
  defp maybe_add_meta(body, :modern) do
    params = Map.get(body, "params") || %{}

    meta = %{
      Protocol.meta_protocol_version_key() => Protocol.version(),
      Protocol.meta_client_info_key() => %{"name" => "cyfr", "version" => Prima.Version.current()},
      Protocol.meta_client_capabilities_key() => %{}
    }

    Map.put(body, "params", Map.put(params, "_meta", meta))
  end

  defp maybe_add_meta(body, _era), do: body

  # The routed fields, mirrored into headers so an intermediary can route without
  # parsing the body. A conforming peer refuses a header that disagrees with the
  # body, so both are derived from the same value.
  defp protocol_headers(_body, era, _tools) when era != :modern, do: []

  defp protocol_headers(body, :modern, tools) do
    method = body["method"]

    base = [
      {Protocol.protocol_version_header(), Protocol.version()},
      {Protocol.method_header(), method}
    ]

    case Protocol.named_subject(body) do
      nil -> base
      name -> [{Protocol.name_header(), Protocol.encode_header_value(name)} | base]
    end ++ param_headers(body, tools)
  end

  # The listing's entry for the tool a call names, none for a read of
  # resources or prompts.
  defp called_tool(tools, {:tool, name, _arguments}),
    do: Enum.filter(tools, &(&1["name"] == name))

  defp called_tool(_tools, _offering), do: []

  # `x-mcp-header` lets a server ask for specific tool arguments to be mirrored
  # into `Mcp-Param-*`. Supporting it is required of clients, and the value is
  # taken from the arguments actually being sent so it cannot disagree with them:
  # the value at each marked property's path, no header where there is none.
  # A schema whose marks MCP does not allow (`marks/1`) mirrors nothing.
  defp param_headers(%{"method" => "tools/call", "params" => %{"name" => name} = params}, tools) do
    with %{"inputSchema" => %{} = schema} <- Enum.find(tools, &(&1["name"] == name)),
         {:ok, marks} <- marks({schema, params["arguments"]}) do
      for {header, value} <- marks,
          {:ok, value} <- [header_value(value)],
          do:
            {Protocol.param_header_prefix() <> String.downcase(header),
             Protocol.encode_header_value(value)}
    else
      _ -> []
    end
  end

  defp param_headers(_body, _tools), do: []

  # The arguments a tool's schema marks with `x-mcp-header`, read for a call
  # (`{schema, arguments}`) or alone, as a listing is taken in: each by its
  # header name and its value in `arguments` (nil where there is none, and
  # always when the schema is read alone), or `{:invalid, why}`, why
  # MCP does not allow its marks, in words for a log and never a caller's
  # refusal. Both read the one walk of the schema (`annotations/2`): every
  # mark sits on a property reached from the root through `properties` keys
  # alone, names an HTTP token, case-insensitively once in the schema, and
  # marks a property whose `type` is `string`, `integer` or `boolean`, alone
  # or beside `null` (`primitive?/1`); any mark elsewhere makes the schema's
  # marks invalid.
  defp marks({schema, arguments}) do
    schema
    |> annotations(arguments)
    |> Enum.reduce_while({:ok, []}, fn {trail, place, header, property, value}, {:ok, marks} ->
      cond do
        place == :root ->
          {:halt, {:invalid, "the schema's root holds an x-mcp-header"}}

        place == :off_path ->
          [where | above] = trail

          {:halt, {:invalid, "#{where} at #{at(Enum.reverse(above))} holds an x-mcp-header"}}

        # The name as the server wrote it, before any lowercasing: Unicode
        # case mapping turns some letters outside ASCII into ASCII ones
        # (the Kelvin sign into k).
        not (is_binary(header) and valid_header_name?(header)) ->
          {:halt,
           {:invalid, "the x-mcp-header of #{at(Enum.reverse(trail))} is not an HTTP token"}}

        not primitive?(property["type"]) ->
          {:halt,
           {:invalid,
            "#{at(Enum.reverse(trail))} is marked but its type is not string, integer or boolean"}}

        true ->
          {:cont, {:ok, [{header, value} | marks]}}
      end
    end)
    |> marked_once()
  end

  defp marks(schema), do: marks({schema, nil})

  # The keywords that bear schemas, taken whole from the standard
  # vocabularies: JSON Schema 2020-12's applicator (`prefixItems`, `items`,
  # `contains`, `additionalProperties`, `properties`, `patternProperties`,
  # `dependentSchemas`, `propertyNames`, `if`, `then`, `else`, `allOf`,
  # `anyOf`, `oneOf`, `not`), unevaluated (`unevaluatedItems`,
  # `unevaluatedProperties`) and content (`contentSchema`) vocabularies and
  # core's `$defs`, and Draft 7's `additionalItems`, `definitions`,
  # `dependencies` and `items` as a list. Every other keyword, `const`,
  # `default`, `enum` and `examples` among them, a vendor's `x-` keyword
  # included, is an annotation (JSON Schema core, section 6.5): data, where
  # a key named `x-mcp-header` marks nothing.
  #
  # Those holding one schema, or a list of them (`items` either way):
  @schema_keywords ~w(items additionalItems additionalProperties unevaluatedItems
                      unevaluatedProperties propertyNames contains not if then else
                      contentSchema allOf anyOf oneOf prefixItems)
  # Those holding schemas by name: `properties` by property name, the one
  # step that keeps a mark on its path; under Draft 7's `dependencies` a map
  # is a schema and a list of names is data.
  @named_schemas_keywords ~w(patternProperties $defs definitions dependentSchemas dependencies)

  # Every `x-mcp-header` of a schema, from one walk that knows at each step
  # whether it stands on a schema, on schemas by name or on data (an
  # annotation, the walk's default), in schema
  # order: each with where it is (`trail`, innermost first, for the log),
  # where it stands (`:root`, `:property` on a chain of `properties` from
  # the root, or `:off_path`), its name, the schema it marks and the call's
  # value there, found by descending the arguments beside the schema. The
  # walk builds no path and copies nothing per step: a listing's schema is
  # the outside server's to shape, as deep as its bytes allow.
  defp annotations(schema, arguments),
    do: schema |> walk([], :root, arguments, []) |> Enum.reverse()

  defp walk(%{} = schema, trail, place, value, found) do
    found =
      case schema do
        %{"x-mcp-header" => header} -> [{trail, place, header, schema, value} | found]
        _unmarked -> found
      end

    Enum.reduce(schema, found, fn
      {"properties", %{} = properties}, found ->
        Enum.reduce(properties, found, fn {name, sub}, found ->
          walk(sub, [name | trail], step(place), argument(value, name, place), found)
        end)

      {key, %{} = named}, found when key in @named_schemas_keywords ->
        Enum.reduce(named, found, fn {name, sub}, found ->
          walk(sub, [name, key | trail], :off_path, nil, found)
        end)

      {key, schemas}, found when key in @schema_keywords and is_list(schemas) ->
        schemas
        |> Enum.with_index()
        |> Enum.reduce(found, fn {sub, i}, found ->
          walk(sub, [Integer.to_string(i), key | trail], :off_path, nil, found)
        end)

      {key, sub}, found when key in @schema_keywords ->
        walk(sub, [key | trail], :off_path, nil, found)

      {_annotation, _data}, found ->
        found
    end)
  end

  defp walk(_not_a_schema, _trail, _place, _value, found), do: found

  defp step(:off_path), do: :off_path
  defp step(_place), do: :property

  defp argument(%{} = value, name, place) when place != :off_path, do: Map.get(value, name)
  defp argument(_value, _name, _place), do: nil

  # A marked property's type: one of MCP's three, alone (`[type]` is JSON
  # Schema's spelling of exactly that type) or beside `null`. MCP names the
  # three types and separately says a null value omits the header, which
  # presumes a marked argument may be null; any other union is not a type
  # MCP lets a header carry.
  @primitives ["string", "integer", "boolean"]

  defp primitive?(type) when type in @primitives, do: true
  defp primitive?([type]) when type in @primitives, do: true
  defp primitive?([type, "null"]) when type in @primitives, do: true
  defp primitive?(["null", type]) when type in @primitives, do: true
  defp primitive?(_type), do: false

  defp marked_once({:ok, marks}) do
    marks
    |> Enum.map(fn {header, _value} -> String.downcase(header) end)
    |> Enum.frequencies()
    |> Enum.find(fn {_header, count} -> count > 1 end)
    |> case do
      nil -> {:ok, Enum.reverse(marks)}
      {header, _count} -> {:invalid, "the header name #{header} is marked more than once"}
    end
  end

  defp marked_once(invalid), do: invalid

  defp at([]), do: "the root"
  defp at(path), do: Enum.join(path, ".")

  # JavaScript's safe integer range, the integers MCP lets a header carry.
  @max_safe_integer 9_007_199_254_740_991

  # An argument's value as its header carries it: a string as it is, an
  # integer in decimal within the safe range, a boolean as `true` or
  # `false`, the only types MCP mirrors. Anything else, null and an absent
  # argument included, is no header: a header that rendered a list or an
  # object some other way would disagree with the body it mirrors.
  defp header_value(value) when is_binary(value), do: {:ok, value}
  defp header_value(value) when is_boolean(value), do: {:ok, Atom.to_string(value)}

  defp header_value(value) when is_integer(value) and abs(value) <= @max_safe_integer,
    do: {:ok, Integer.to_string(value)}

  defp header_value(_value), do: :none

  # A modern server answers 4xx with a JSON-RPC error for an unsupported version,
  # a missing capability or a header mismatch. Seeing one means the peer is
  # current and the request was wrong — retry differently rather than fall back.
  defp modern_error?(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{"code" => code}}} when is_integer(code) -> code <= -32020
      _ -> false
    end
  end

  # The reply to a request is one message, read through the codec: a
  # response or an error response carrying this request's id, and nothing
  # else. A message carrying `method` is the peer's own request or
  # notification, never this call's answer; one carrying both `result` and
  # `error`, or a null or missing id, is refused by the codec; a DIFFERENT
  # id — or an SSE stream whose last event was not the reply — is some
  # other request's answer and must not be folded into this call's result.
  # A notification expects no answer, so any JSON body is accepted. The
  # refusal names which of these it was in the log, never the body: that
  # may carry internal diagnostics.
  defp read_reply(_state, _resp_headers, "", _request), do: {:error, :empty_response}

  defp read_reply(state, resp_headers, resp_body, request) do
    case Message.decode_json(reply_json(resp_headers, resp_body)) do
      {:error, :parse_error, _} ->
        {:error, "Invalid JSON response"}

      _decoded when not is_map_key(request, "id") ->
        {:ok, :accepted}

      decoded ->
        case refused_reply(decoded, request["id"]) do
          nil ->
            decoded

          why ->
            Logger.debug("[Opus.ToolServers.Server] #{state.name} reply refused: #{why}")
            {:error, "The server's reply is not the response to this request"}
        end
    end
  end

  defp refused_reply({:ok, %Message{type: type, id: id}}, id) when type in [:response, :error],
    do: nil

  defp refused_reply({:ok, %Message{type: type}}, _id) when type in [:response, :error],
    do: "it answers another request id"

  defp refused_reply({:ok, %Message{}}, _id), do: "it is a request of the server's own"
  defp refused_reply({:error, :invalid_request, _}, _id), do: "it is not a valid response"

  # A reply is an event stream when its content type says so, whatever
  # field or comment line the stream opens with; any other is JSON.
  defp reply_json(resp_headers, body) do
    if event_stream?(resp_headers), do: extract_sse_data(body), else: body
  end

  defp event_stream?(resp_headers) do
    Enum.any?(resp_headers, fn {name, value} ->
      name == "content-type" and
        value |> String.split(";") |> hd() |> String.trim() |> String.downcase() ==
          "text/event-stream"
    end)
  end

  # Extract the JSON-RPC response from the last SSE event.
  # Join consecutive data: lines within each event using newlines.
  defp extract_sse_data(sse_body) do
    sse_body
    # Normalize CRLF: the wire form is \r\n and the split below is on \n.
    |> String.replace("\r\n", "\n")
    |> String.split("\n\n")
    |> Enum.map(&event_data/1)
    |> Enum.reject(&(&1 == ""))
    |> List.last() || ""
  end

  defp event_data(event) do
    event
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "data:"))
    |> Enum.map_join("\n", fn line ->
      line |> String.trim_leading("data:") |> String.trim_leading(" ")
    end)
    |> String.trim()
  end

  # Operator-configured headers, merged over the ones this client sets,
  # but for the headers that mirror the request body
  # (`Prima.MCP.Protocol.body_mirror?/1`): the protocol version, the
  # method, the named subject and every `Mcp-Param-*`, which this client
  # derives from the body alone, so a configured one is dropped rather
  # than sent to disagree with it.
  #
  # Two things are checked because the values do not all come from the
  # operator's own typing: a `vault:` reference resolves to whatever the
  # vault entry holds. A CR or LF in a name or value is a header-injection
  # primitive against the upstream — it would split one header into
  # several, or forge a body — and a name that is not a valid HTTP token
  # cannot be sent at all. Neither belongs on the wire, and dropping the
  # header is the only safe reading: there is no "escaped" form of a
  # newline in a header.
  defp merge_headers(base, extra) when is_map(extra) do
    Enum.reduce(extra, base, fn {k, v}, acc ->
      name = k |> to_string() |> String.downcase()
      value = to_string(v)

      cond do
        Protocol.body_mirror?(name) ->
          Logger.warning(
            "[Opus.ToolServers.Server] refusing header #{inspect(name)}: it mirrors the request " <>
              "body, which this client derives from the body itself"
          )

          acc

        valid_header_name?(name) and not control_chars?(value) ->
          # keystore, not cons: an operator's content-type REPLACES the
          # client's base header, so the request carries one value and the
          # upstream has no second one to choose.
          List.keystore(acc, name, 0, {name, value})

        true ->
          Logger.warning(
            "[Opus.ToolServers.Server] refusing header #{inspect(name)}: a header name must be an HTTP " <>
              "token and neither name nor value may carry control characters"
          )

          acc
      end
    end)
  end

  defp merge_headers(base, _), do: base

  # RFC 9110 token (`1*tchar`): the ASCII characters a header field name
  # may use, the whole name and nothing past it (`\z`, since `$` would
  # also pass a name ending in a newline).
  defp valid_header_name?(name) do
    String.match?(name, ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/)
  end

  defp control_chars?(value), do: String.match?(value, ~r/[\x00-\x1f\x7f]/)

  # ============================================================================
  # Secret Resolution
  # ============================================================================

  # `target` is the CYFR and athanor the server belongs to and the URL it
  # posts to: a header's entry is read only for a URL its destination admits.
  # Every header is checked before any entry is unsealed.
  defp resolve_headers(headers, {_instance, _athanor_id, _url} = target) when is_map(headers) do
    with :ok <- check_headers(headers, target) do
      unseal_headers(headers, target)
    end
  end

  # From metadata alone (`Sanctum.Vault.destination_matches?/3`): a
  # reference this server does not resolve, or an entry missing, inactive
  # or bound elsewhere, refuses the whole set before any entry is
  # unsealed, so one covered header beside one that is not sends nothing
  # and records no use. The answers are the ones the unseal would give.
  defp check_headers(headers, {instance, athanor_id, url}) do
    ctx =
      Sanctum.Context.internal(instance, via: :system, athanor_id: athanor_id, scope: :athanor)

    Enum.find_value(headers, :ok, fn {key, value} ->
      case Prima.VaultRef.classify(value) do
        {:vault, %{name: name}} ->
          cond do
            not is_binary(url) -> {:error, :destination_mismatch}
            Sanctum.Vault.destination_matches?(ctx, name, url) -> nil
            active?(instance, athanor_id, name) -> {:error, :destination_mismatch}
            true -> unresolved(key)
          end

        :unresolved ->
          unresolved(key)

        :literal ->
          nil
      end
    end)
  end

  defp active?(instance, athanor_id, name) do
    match?(
      {:ok, %{^name => {_rev, _digest}}},
      Sanctum.VaultReader.revisions(instance, athanor_id, [name])
    )
  end

  # Report only the header name (caller-supplied config), never the
  # referenced secret name or the underlying error — that would let a
  # caller enumerate which secrets exist.
  defp unresolved(key), do: {:error, "Failed to resolve header '#{key}'"}

  defp unseal_headers(headers, target) do
    resolved =
      Enum.reduce_while(headers, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
        case resolve_value(value, target) do
          {:ok, resolved_value} ->
            {:cont, {:ok, Map.put(acc, key, resolved_value)}}

          # An entry rebound since the check: the reader refuses it
          # unsealed, in the check's own words.
          {:error, :destination_mismatch} ->
            {:halt, {:error, :destination_mismatch}}

          {:error, _reason} ->
            {:halt, unresolved(key)}
        end
      end)

    case resolved do
      {:ok, map} -> {:ok, map}
      {:error, reason} -> {:error, reason}
    end
  end

  # A vault-backed header (`Prima.VaultRef.template/1`) resolves the
  # entry's single material field. Deliberately single-field — a header
  # carries one value, and picking silently from a bundle would smuggle the
  # wrong credential into the wrong header. Errors stay opaque outward, like
  # secrets.
  defp resolve_value(value, target) when is_binary(value) do
    case Prima.VaultRef.classify(value) do
      {:vault, template} -> resolve_template(template, target)
      :unresolved -> {:error, :unresolved_ref}
      :literal -> {:ok, value}
    end
  end

  # A server without a URL posts nowhere, so no destination covers it.
  defp resolve_template(_template, {_instance, _athanor_id, url}) when not is_binary(url),
    do: {:error, :destination_mismatch}

  defp resolve_template(%{name: entry_name} = template, {instance, athanor_id, url}) do
    case Sanctum.VaultReader.unseal_for(instance, athanor_id, entry_name, url) do
      {:ok, fields} ->
        case Map.values(fields) do
          [value] ->
            {:ok, Prima.VaultRef.render(template, value)}

          _ ->
            Logger.debug(
              "[Opus.ToolServers.Server] vault header ref must name a single-field entry, " <>
                "got #{map_size(fields)} fields"
            )

            {:error, :vault_ref_ambiguous}
        end

      {:error, :destination_mismatch} ->
        {:error, :destination_mismatch}

      {:error, _} ->
        Logger.debug(
          "[Opus.ToolServers.Server] vault header reference unresolved for athanor=#{athanor_id}"
        )

        {:error, :vault_ref_unavailable}
    end
  end

  # ============================================================================
  # Credential masking
  # ============================================================================

  # An upstream server can echo request headers back in its result (debug
  # endpoints, error bodies, proxies). External responses never pass through
  # the executor's SecretMasker, so what THIS plane sent is masked here:
  # every header value it stores of at least @min_masked_bytes, a resolved
  # `vault:` value and a literal alike, since a literal's name says nothing
  # of what it holds and the page that edits it never sees it, and the
  # session id the peer issued. A shorter value is not masked: masking is by
  # substring, and a short value replaced wherever its bytes occur marks its
  # own place and length, telling more than it hides.
  defp mask_credentials(term, state) do
    case sensitive_header_values(state) do
      [] -> term
      values -> mask_term(term, values)
    end
  end

  defp sensitive_header_values(state) do
    state.raw_headers
    |> Enum.flat_map(fn {key, raw} ->
      resolved = Map.get(state.headers, key)

      if is_binary(resolved) and is_binary(raw), do: with_bare_token(resolved), else: []
    end)
    |> Enum.concat(List.wrap(state.headers[@session_id_header]))
    |> Enum.filter(&(byte_size(&1) >= @min_masked_bytes))
    |> Enum.uniq()
  end

  # What a failure says has the connection's own address masked out of it
  # too, since a key may stand anywhere in one and a server may repeat what
  # it was asked: the address whole, its target, its path, its query, and
  # each part of either as long as a header's value has to be. An answer that
  # is no failure keeps it: there the address may be what was asked for.
  defp mask_failure(term, state), do: mask_term(term, failure_values(state))

  defp failure_values(state), do: sensitive_header_values(state) ++ address_values(state.url)

  defp address_values(url) when is_binary(url) do
    %URI{path: path, query: query} = URI.parse(url)
    target = Enum.join([path || "/" | List.wrap(query)], "?")

    parts =
      for part <- String.split(target, ["/", "?", "&", ";"]),
          do: part |> String.split("=", parts: 2) |> List.last()

    [url, target, path, query | parts]
    |> Enum.filter(&(is_binary(&1) and byte_size(&1) >= @min_masked_bytes))
    |> Enum.uniq()
  end

  defp address_values(_none), do: []

  # "Bearer sk-..." should also mask the bare token after the scheme prefix.
  defp with_bare_token(value) do
    case String.split(value, " ") do
      [_] -> [value]
      parts -> [value, List.last(parts)]
    end
  end

  defp mask_values(term, values) when is_binary(term) do
    Enum.reduce(values, term, &String.replace(&2, &1, "[REDACTED]"))
  end

  # A reason as the log prints it. The injected values are masked in the
  # term's own binaries, wherever it holds them, before
  # `Prima.LogFilter.inspect_reason/2` reduces its frames and calls to
  # their arity and renders it in any form (escaped, or as bytes when a
  # binary is not printable), cut to its usual bounds; the printed line is
  # masked once more for a value the term held as a charlist.

  defp log_reason(reason, state) do
    values = failure_values(state)

    reason
    |> mask_term(values)
    |> Prima.LogFilter.inspect_reason()
    |> mask_values(values)
  end

  defp mask_term(term, []), do: term
  defp mask_term(term, values) when is_binary(term), do: mask_values(term, values)
  # A struct keeps its type, so its own `Inspect` (the server state's
  # hides its headers) still decides what is printed.
  defp mask_term(%_{} = struct, values),
    do: Map.merge(struct, struct |> Map.from_struct() |> mask_term(values))

  defp mask_term(term, values) when is_map(term),
    do: Map.new(term, fn {k, v} -> {mask_term(k, values), mask_term(v, values)} end)

  defp mask_term([head | tail], values), do: [mask_term(head, values) | mask_term(tail, values)]

  defp mask_term(term, values) when is_tuple(term),
    do: term |> Tuple.to_list() |> mask_term(values) |> List.to_tuple()

  defp mask_term(term, _values), do: term

  # ============================================================================
  # Helpers
  # ============================================================================

  defp validate_server_url(url) do
    Sanctum.Network.validate_redirect_url(url,
      private_policy: :operator
    )
  end

  defp can_reinit?(%{last_init_attempt: nil}), do: true

  defp can_reinit?(%{last_init_attempt: last}) do
    System.monotonic_time(:millisecond) - last >= @reinit_cooldown_ms
  end

  defp next_request_id(%{request_id: id} = state) do
    {id + 1, %{state | request_id: id + 1}}
  end
end
