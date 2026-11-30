# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.RuntimeService do
  @moduledoc """
  The runtime role of the test boot, reached as CYFR reaches it and
  reaching CYFR as it does: the test build of `cyfr-locus role runtime`, a
  child process of this VM, over HTTP through its listener and CYFR's host
  API listener, each on a port of the system's choosing. Its runners are
  OS processes of its own (the test build's direct launcher, which runs
  the checkout's runner), pooled and reused across tests. Both binaries
  are Locus's test binaries, which `scripts/locus-bins.sh pair` names and
  refuses when either is missing or not the checkout's.

  `wire!/1`, run once by `test_helper.exs` and by the step bench, starts
  the role with the key CYFR derives for `wrk_local` and where its runners
  reach CYFR, starting it again when those are not the ones it holds, and
  puts its endpoint in `config :cyfr, :locus_runtime_workers`, where
  `Opus.Dispatch` finds it. For the suite, the runners reach the host
  listener through the suite's wire (`Cyfr.Test.TwoServices.Wire`), which
  a test watches, holds a call on or loses a call on without restarting
  the role; the bench run alone (`mix cyfr.bench.step`) reaches it
  directly. A test that replaces `:locus_runtime_workers` restores what
  it found.

  The role is held by this module's process, registered under its name:
  its environment is built from nothing but its settings and this VM's
  temp folder, where its runners' homes go, it binds
  loopback alone, and its first boot takes a port of the system's choosing,
  read from its ready line, which every later boot takes again, so an
  endpoint a test holds names the role across a restart. Its standard
  input is the test build's keeper channel: when this VM ends, the role
  and its runners end with it. Every request the helper makes of the role
  goes by a client of its own, which no test's Req defaults reach. Every
  line the role logs is logged here at
  its level, so a test's captured log holds the role's lines as it held
  the in-VM service's. An end of the role that no restart asked for is
  logged as an error with its last lines, and every later call refuses.

  `status/0` and `boot/0` ask the role over the wire, `request!/3` and
  `start!/3` post a `Prima.WorkerAPI` request to its listener signed as
  CYFR signs it, and `restart!/0` ends the role and starts another, a new
  boot holding no attempt and a pool refilled from nothing, as an
  operator's restart does. `runners/0`, `retire_busy/0` and
  `await_reports/0` are its test control (`tests/fixtures/locus_test_control.json`,
  the control's one definition), on its listener in the test build alone.
  `signal_runner!/2` is the one way a test signals a runner's process, and
  `stop_runner!/1` stops one until the test's end.
  """

  use GenServer

  require Logger

  alias Opus.{HostListener, Keys}
  alias Cyfr.Test.TwoServices
  alias Prima.{WorkerAPI, WorkerAuth, WorkerWire}

  @service "wrk_local"

  @root Path.expand("../../../..", __DIR__)

  # The test control's one definition, read as this module compiles.
  @control_vector Path.join(@root, "tests/fixtures/locus_test_control.json")
  @external_resource @control_vector
  @control @control_vector |> File.read!() |> Jason.decode!()
  @routes Map.new(@control["routes"], &{&1, @control["prefix"] <> &1})
  @states Map.new(@control["states"], &{&1, String.to_atom(&1)})

  # Bounds of the helper's own, as the in-VM service's test support had
  # them: every busy runner retired, the reports in flight answered, an
  # asked end awaited, a boot's ready line read.
  @retire_ms 30_000
  @reports_ms 70_000
  @end_ms 10_000
  @boot_ms 30_000
  # A listed runner's pid read: the role learns it from the keeper's
  # spawned event, which may come after the runner was made busy.
  @pid_ms 10_000
  # The role's lines kept to say why it ended.
  @kept_lines 40

  @typedoc """
  One runner as the role's test control lists it: `pid` is its OS process,
  `nil` while the role has none for it (the control's 0).
  """
  @type runner :: %{
          id: String.t(),
          state: atom(),
          pid: pos_integer() | nil,
          athanor: String.t() | nil,
          execution_id: String.t() | nil
        }

  @doc "The configured worker service's id."
  @spec service() :: String.t()
  def service, do: @service

  @doc """
  Point the runtime at the running host listener — through the suite's wire
  unless `proxy: false` — and CYFR at the runtime's listener, starting the
  role, or starting it again when it holds other settings. Answers the
  role's endpoint (`t:Prima.WorkerAPI.endpoint/0`).
  """
  @spec wire!(keyword()) :: Prima.WorkerAPI.endpoint()
  def wire!(opts \\ []) do
    {:ok, worker_key} = Keys.locus_runtime_key(@service)

    reached =
      if Keyword.get(opts, :proxy, true),
        do: TwoServices.serve_wire!(host_url()).url,
        else: host_url()

    settings = %{
      "LOCUS_RUNTIME_SERVICE_ID" => @service,
      "LOCUS_RUNTIME_KEY" => Base.encode16(worker_key, case: :lower),
      "LOCUS_RUNTIME_HOST_API_URL" => reached,
      "LOCUS_RUNTIME_BIND" => "127.0.0.1",
      "LOCUS_LOG_LEVEL" => "warning",
      "LOCUS_LOG_FORMAT" => "json",
      # The direct launcher makes each runner's home in the role's temp
      # folder, and a role ended by a restart or with this VM leaves them:
      # this VM's own, which the harness that ran it sweeps.
      "TMPDIR" => System.tmp_dir!()
    }

    with nil <- GenServer.whereis(__MODULE__),
         {:error, why} <- GenServer.start(__MODULE__, settings, name: __MODULE__) do
      raise "the runtime role did not start: #{inspect(why)}"
    else
      {:ok, _pid} -> :ok
      _pid -> :ok = GenServer.call(__MODULE__, {:settings, settings}, call_ms())
    end

    endpoint = endpoint()
    Application.put_env(:cyfr, :locus_runtime_workers, [endpoint])
    endpoint
  end

  @doc "The base URL of CYFR's host API listener, where the suite's wire forwards."
  @spec host_url() :: String.t()
  def host_url do
    {_id, listener, _type, _modules} =
      Opus.Supervisor |> Supervisor.which_children() |> List.keyfind(HostListener, 0)

    "http://127.0.0.1:#{HostListener.port(listener)}"
  end

  @doc "The base URL of the runtime's listener: where CYFR posts its requests."
  @spec url() :: String.t()
  def url do
    case GenServer.call(__MODULE__, :port, call_ms()) do
      {:ok, port} -> "http://127.0.0.1:#{port}"
      {:error, ended} -> raise ended
    end
  end

  @doc "The service's endpoint entry, running any component."
  @spec endpoint() :: Prima.WorkerAPI.endpoint()
  def endpoint, do: %{id: @service, url: url(), components: nil}

  @doc """
  The service's status, asked over the wire: signed as CYFR's own client
  signs it, by this boot, and read as it reads it.
  """
  @spec status() :: Prima.WorkerAPI.status()
  def status do
    {200, answer} = request!(:status, %{}, boot: Prima.Boot.id())
    {:ok, value} = WorkerWire.read_answer(answer)
    {:ok, status} = WorkerAPI.read_status(value)
    status
  end

  @doc "The boot id the running service answers."
  @spec boot() :: String.t()
  def boot, do: status().boot

  @doc "Every runner the role's pool holds, in the order they were spawned."
  @spec runners() :: [runner()]
  def runners do
    {200, body} = control!("runners", @end_ms)
    decoded("runners", 200, body)
  end

  @doc """
  End every runner busy now, with no grace, and answer once no runner is
  left being ended, with the ids of those it ended. Fresh and idle runners
  stay pooled. A role a test is starting again has none to end: its
  runners went with the one before.
  """
  @spec retire_busy() :: [String.t()]
  def retire_busy do
    case control("retire_busy", @retire_ms) do
      {:ok, {200, body}} -> decoded("retire_busy", 200, body)
      {:error, :unreachable} -> []
      {:ok, other} -> raise "the runtime role answered retire_busy #{inspect(other)}"
    end
  end

  @doc """
  Answer once every runner exit the role is reporting has been answered by
  CYFR or given up on: for a test outside the wiring suite that ends a
  runner, before its end. A role a test is starting again has none.
  """
  @spec await_reports() :: :ok
  def await_reports do
    case control("await_reports", @reports_ms) do
      {:ok, {200, body}} -> true = decoded("await_reports", 200, body)
      {:error, :unreachable} -> true
      {:ok, other} -> raise "the runtime role answered await_reports #{inspect(other)}"
    end

    :ok
  end

  @doc """
  Send runner `id`'s process the signal `name` (as `kill` names it: "STOP",
  "KILL") once the test control lists the runner with its pid, and answer
  that pid. Raises naming the runner when no pid
  is listed within a bound, or when `kill` refuses. `kill` is given no pid
  but a positive one: 0 or a negative one would signal a process group,
  this VM's among them.
  """
  @spec signal_runner!(String.t(), String.t()) :: pos_integer()
  def signal_runner!(id, name), do: signal_runner!(id, name, &runners/0, &kill/1, @pid_ms)

  @doc false
  # signal_runner!/2 reading the control's runners with `read` and running
  # `kill` with its arguments, within `bound_ms`.
  @spec signal_runner!(
          String.t(),
          String.t(),
          (-> [runner()]),
          ([String.t()] -> {Collectable.t(), non_neg_integer()}),
          non_neg_integer()
        ) :: pos_integer()
  def signal_runner!(id, name, read, kill, bound_ms) when is_binary(id),
    do: signal!(kill, name, id, runner_pid!(id, read, bound_ms))

  @doc """
  Stop runner `id`'s process until the test's end, as `signal_runner!/2`
  signals it, and answer its pid. Its CONT is registered with the test's
  `on_exit` before the STOP is sent, so a test ended anywhere after leaves
  no runner stopped for the next; a runner ended by then is not an error,
  and nothing of the CONT's `kill` is asserted.
  """
  @spec stop_runner!(String.t()) :: pos_integer()
  def stop_runner!(id),
    do: stop_runner!(id, &runners/0, &kill/1, @pid_ms, &ExUnit.Callbacks.on_exit/1)

  @doc false
  # stop_runner!/1 as signal_runner!/5, registering its CONT with `on_exit`.
  @spec stop_runner!(
          String.t(),
          (-> [runner()]),
          ([String.t()] -> {Collectable.t(), non_neg_integer()}),
          non_neg_integer(),
          ((-> term()) -> term())
        ) :: pos_integer()
  def stop_runner!(id, read, kill, bound_ms, on_exit) when is_binary(id) do
    os_pid = runner_pid!(id, read, bound_ms)
    on_exit.(fn -> signal(kill, "CONT", os_pid) end)
    signal!(kill, "STOP", id, os_pid)
  end

  # Runner id's pid once the control lists one, within bound_ms; signals
  # nothing.
  defp runner_pid!(id, read, bound_ms),
    do: pid_of!(id, read, System.monotonic_time(:millisecond) + bound_ms, bound_ms)

  defp pid_of!(id, read, deadline, bound_ms) do
    case Enum.find(read.(), &(&1.id == id)) do
      %{pid: os_pid} when is_integer(os_pid) and os_pid > 0 ->
        os_pid

      listed ->
        if System.monotonic_time(:millisecond) >= deadline do
          raise "runner #{id} had no pid within #{bound_ms} ms: the test control listed #{inspect(listed)}"
        end

        # sleep-ok: a bounded poll of the test control for the runner's pid
        Process.sleep(10)
        pid_of!(id, read, deadline, bound_ms)
    end
  end

  defp signal!(kill, name, id, os_pid) do
    case signal(kill, name, os_pid) do
      {_, 0} -> os_pid
      {out, status} -> raise "kill -#{name} #{os_pid} of runner #{id} exited #{status}: #{out}"
    end
  end

  # Every signal's command is run by the role's owner, one at a time in the
  # order asked: a CONT asked while a STOP's command is outstanding is sent
  # after that command has ended, whatever became of the test that asked
  # for the STOP. A command that never ends raises the asker's call
  # timeout, and the owner still sends nothing out of order.
  defp signal(kill, name, os_pid) when is_integer(os_pid) and os_pid > 0,
    do:
      GenServer.call(
        __MODULE__,
        {:signal, kill, ["-" <> name, Integer.to_string(os_pid)]},
        call_ms()
      )

  # `kill` reads nothing from the environment, so it inherits none of it.
  defp kill(args), do: System.cmd("kill", args, env: bare_env(), stderr_to_stdout: true)

  @doc """
  Restart the role and its runners: the role ended and another started on
  its port, a new boot that holds no attempt and fills its pool from
  nothing. Answers the new boot id. For a sync test only: the role is one.
  """
  @spec restart!() :: String.t()
  def restart! do
    old = boot()
    :ok = GenServer.call(__MODULE__, :restart, call_ms())

    Prima.Test.Wait.wait_until(
      fn -> boot() != old end,
      @boot_ms,
      "the runtime role's new boot"
    )

    boot()
  end

  @doc """
  Post a worker request of `callback` with `args` to the service's
  listener, signed with its dispatch key for `boot` (default the running
  service's) as this boot. Answers the HTTP status and the decoded answer.
  """
  @spec request!(atom(), map(), keyword()) :: {non_neg_integer(), map()}
  def request!(callback, args, opts \\ []) do
    {:ok, worker_key} = Keys.locus_runtime_key(@service)
    body = Jason.encode!(WorkerWire.request_body(callback, args))

    request = %{
      service: @service,
      boot: Keyword.get_lazy(opts, :boot, &boot/0),
      ts: System.system_time(:millisecond),
      nonce: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    }

    {:ok, header} = WorkerAuth.request_header(WorkerAuth.dispatch_key(worker_key), request, body)

    {:ok, {status, answer}} =
      post_role(
        WorkerWire.worker_route(callback),
        [{WorkerWire.auth_header(), header}],
        body,
        @end_ms
      )

    {status, Jason.decode!(answer)}
  end

  @doc "Start `assignment` on the service over the wire: the `start` request as CYFR sends it."
  @spec start!(String.t(), String.t(), String.t()) :: :ok | {:error, :malformed}
  def start!(assignment, input, sealed_keys) do
    case request!(:start, %{
           "assignment" => assignment,
           "input" => input,
           "sealed_keys" => sealed_keys
         }) do
      {200, %{"ok" => true}} -> :ok
      {200, %{"error" => "malformed"}} -> {:error, :malformed}
    end
  end

  @doc """
  The Bandit servers of the wire between CYFR and the runtime that this VM
  holds — CYFR's host API listener and the suite's wire — whose connection
  processes carry the calls in flight. The role's own listener is another
  process's, and reaches no database.
  """
  @spec listeners() :: [pid()]
  def listeners do
    host =
      with {_id, listener, _type, _modules} <-
             Opus.Supervisor |> Supervisor.which_children() |> List.keyfind(HostListener, 0),
           {_id, server, _type, _modules} <-
             listener |> Supervisor.which_children() |> List.keyfind(:server, 0) do
        [server]
      else
        _ -> []
      end

    wire =
      case TwoServices.wire() do
        %{server: server} -> [server]
        nil -> []
      end

    host ++ wire
  end

  @doc false
  # The value of a control's answer: its route's, from its status and body,
  # as the vector defines them.
  @spec decoded(String.t(), non_neg_integer(), binary()) :: term()
  def decoded(route, 200, body) when is_map_key(@routes, route) do
    %{"v" => 4, "ok" => value} = Jason.decode!(body)
    value(route, value)
  end

  defp value("runners", runners) when is_list(runners), do: Enum.map(runners, &runner/1)

  defp value("retire_busy", ids) when is_list(ids) do
    true = Enum.all?(ids, &is_binary/1)
    ids
  end

  defp value("await_reports", true), do: true

  # One runner of the answer, its five members and no other.
  defp runner(runner) do
    %{
      "id" => id,
      "state" => state,
      "pid" => pid,
      "athanor" => athanor,
      "execution_id" => execution
    } =
      runner

    5 = map_size(runner)
    true = is_binary(id) and is_integer(pid) and pid >= 0
    true = (is_binary(athanor) or is_nil(athanor)) and (is_binary(execution) or is_nil(execution))

    %{
      id: id,
      state: Map.fetch!(@states, state),
      # The control's 0 is no pid: handed to `kill`, it would signal a
      # process group.
      pid: if(pid > 0, do: pid),
      athanor: athanor,
      execution_id: execution
    }
  end

  @doc false
  # The OS pid of the role's process.
  @spec os_pid() :: pos_integer()
  def os_pid, do: GenServer.call(__MODULE__, :os_pid, call_ms())

  @doc false
  # The role's last lines, each once this process has logged it.
  @spec lines() :: [String.t()]
  def lines, do: GenServer.call(__MODULE__, :lines, call_ms())

  # A control's answer, or unreachable where the role is not listening, as
  # while a test starts it again.
  defp control(route, bound_ms), do: post_role(Map.fetch!(@routes, route), [], "", bound_ms)

  # Every request the helper makes of the role goes by Finch, on Req's own
  # pool, and never through Req: a test may set this VM's Req defaults (a
  # stub's plug, among them) until its end, after this sweep has run, and
  # none of the helper's requests may take them. Answers the status and
  # body, or unreachable where the role is not listening, as while a test
  # starts it again.
  defp post_role(path, headers, body, bound_ms) do
    request = Finch.build(:post, url() <> path, headers, body)

    case Finch.request(request, Req.Finch, receive_timeout: bound_ms) do
      {:ok, %Finch.Response{status: status, body: answer}} ->
        {:ok, {status, answer}}

      {:error, %Mint.TransportError{reason: :econnrefused}} ->
        {:error, :unreachable}

      {:error, %Mint.TransportError{reason: :timeout}} ->
        raise "the runtime role did not answer POST #{path} within #{bound_ms} ms"

      {:error, error} ->
        raise "the runtime role's POST #{path} failed: #{Exception.message(error)}"
    end
  end

  defp control!(route, bound_ms) do
    {:ok, answer} = control(route, bound_ms)
    answer
  end

  # A call into the owner waits for a restart's end and the next boot.
  defp call_ms, do: @end_ms + @boot_ms + 5_000

  # ---------------------------------------------------------------------------
  # The owner of the role's process

  @impl true
  def init(settings) do
    case boot(settings, "0") do
      {:ok, state} -> {:ok, state}
      {:error, why} -> {:stop, why}
    end
  end

  @impl true
  def handle_call(:port, _from, %{ended: nil} = state), do: {:reply, {:ok, state.port}, state}
  def handle_call(:port, _from, state), do: {:reply, {:error, state.ended}, state}

  def handle_call({:settings, settings}, _from, %{settings: settings} = state),
    do: {:reply, :ok, state}

  def handle_call({:settings, settings}, _from, state), do: again(%{state | settings: settings})
  def handle_call(:restart, _from, state), do: again(state)
  def handle_call(:lines, _from, state), do: {:reply, :queue.to_list(state.lines), state}
  def handle_call(:os_pid, _from, state), do: {:reply, state.os_pid, state}
  def handle_call({:signal, kill, args}, _from, state), do: {:reply, kill.(args), state}

  @impl true
  def handle_info({os, {:data, data}}, %{os: os} = state), do: {:noreply, read(state, data)}

  def handle_info({os, {:exit_status, code}}, %{os: os} = state) do
    why =
      "the runtime role ended unasked (exit #{code}); its last lines:\n" <>
        Enum.join(:queue.to_list(state.lines), "\n")

    Logger.error(why)
    {:noreply, %{state | ended: why, os: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The role ended and another started on its port with the settings held.
  defp again(state) do
    :ok = stop(state)

    case boot(state.settings, Integer.to_string(state.port)) do
      {:ok, next} -> {:reply, :ok, next}
      {:error, why} -> {:stop, why, {:error, why}, %{state | os: nil, ended: why}}
    end
  end

  defp stop(%{os: nil}), do: :ok

  # The role's process ended, and its end read. An end already waiting is
  # read first, and then nothing is signalled: its pid was reaped, and may
  # by now be another process's. Only a child this process has not seen
  # end is signalled.
  defp stop(%{os: os, os_pid: os_pid}) do
    receive do
      {^os, {:exit_status, _code}} -> :ok
    after
      0 ->
        {_, 0} =
          System.cmd("kill", ["-KILL", Integer.to_string(os_pid)],
            env: bare_env(),
            stderr_to_stdout: true
          )

        receive do
          {^os, {:exit_status, _code}} -> :ok
        after
          @end_ms -> raise "the runtime role, pid #{os_pid}, did not end within #{@end_ms} ms"
        end
    end
  end

  # The role booted with settings on port, once its ready line names its
  # address; the lines it logs before it are logged as it logs them.
  defp boot(settings, port) do
    [runner, role] = bins!()
    # Every inherited variable is unset: the role refuses any LOCUS_ name it
    # does not read, and the control plane's own.
    env =
      Enum.map(System.get_env(), fn {name, _value} -> {String.to_charlist(name), false} end) ++
        Enum.map(Map.put(settings, "LOCUS_RUNTIME_PORT", port), fn {name, value} ->
          {String.to_charlist(name), String.to_charlist(value)}
        end)

    os =
      Port.open({:spawn_executable, role}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 65_536},
        args: ["role", "runtime", "--runner", runner],
        env: env
      ])

    {:os_pid, os_pid} = Port.info(os, :os_pid)

    state = %{
      os: os,
      os_pid: os_pid,
      port: nil,
      settings: settings,
      lines: :queue.new(),
      partial: "",
      ended: nil
    }

    ready(state, System.monotonic_time(:millisecond) + @boot_ms)
  end

  defp ready(%{os: os} = state, deadline) do
    receive do
      {^os, {:data, data}} ->
        state = read(state, data)
        if state.port, do: {:ok, state}, else: ready(state, deadline)

      {^os, {:exit_status, code}} ->
        {:error,
         "the runtime role ended at its boot (exit #{code}): " <>
           Enum.join(:queue.to_list(state.lines), "\n")}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        {:error, "the runtime role printed no ready line within #{@boot_ms} ms"}
    end
  end

  # A line the role wrote, whole or the start of a longer one.
  defp read(state, {:noeol, chunk}), do: %{state | partial: state.partial <> chunk}

  defp read(state, {:eol, chunk}) do
    line = state.partial <> chunk
    state = %{state | partial: "", lines: keep(state.lines, line)}

    case line do
      "[Locus] runtime ready on 127.0.0.1:" <> port when state.port == nil ->
        %{state | port: String.to_integer(port)}

      _ ->
        log(line)
        state
    end
  end

  defp keep(lines, line) do
    lines = :queue.in(line, lines)
    if :queue.len(lines) > @kept_lines, do: :queue.drop(lines), else: lines
  end

  # A JSON line at its level; anything else (a refused boot, a stack) as
  # an error.
  defp log(line) do
    case Jason.decode(line) do
      {:ok, %{"level" => level, "message" => message}} when is_binary(message) ->
        Logger.log(level(level), "[Locus] " <> message)

      _ ->
        Logger.error("[Locus] " <> line)
    end
  end

  defp level(name) when name in ~w(emergency alert critical error warning notice info debug),
    do: String.to_existing_atom(name)

  defp level(_name), do: :error

  # This VM's environment unset but for keep: a command run here reads
  # nothing else of it.
  defp bare_env(keep \\ []),
    do: for({name, _value} <- System.get_env(), name not in keep, do: {name, nil})

  # The runner's path, then the role's, refused where either is missing or
  # stale.
  defp bins! do
    case System.cmd(Path.join(@root, "scripts/locus-bins.sh"), ["pair"],
           env: bare_env(~w(PATH CARGO_TARGET_DIR LOCUS_BINS_DIR)),
           stderr_to_stdout: true
         ) do
      {out, 0} -> String.split(out, "\n", trim: true)
      {out, _status} -> raise "Locus's test binaries are not the checkout's: #{out}"
    end
  end
end
