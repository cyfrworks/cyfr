# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.ScriptedWorker do
  @moduledoc """
  A worker service (`Prima.WorkerAPI`) whose runners answer from a script
  instead of running a reagent. Configure it with `workers/2` inside the
  test; users are `async: false`, since the script is one named process.
  It names each run to the test (`calls/0`, `kills/0`, a probe) by the id
  its CYFR's file holds; what it sends CYFR names the run as it was sent,
  each id naming its CYFR (`Prima.Instance.Wire`).

  Everything but the reagent is real. This worker service has an id of
  its own (`service/0`) and a boot of its own, and its keys are its own: it
  never answers as the real worker service. It is served over HTTP by
  `Cyfr.Test.ScriptedWorkerListener` on a loopback port of its own, so
  `Opus.Dispatch` reaches it through
  `Opus.WorkerClient` exactly as it reaches the runtime: `endpoint/0`
  is where. A run of a scripted reference is admitted by CYFR and
  dispatched here; `start/3` checks the assignment is addressed to this
  worker service and this boot, its input matches its digest and its
  sealed keys open as its attempt, then starts a runner. The runner
  reaches its attempt over HTTP, through a real `Opus.HostListener`,
  as the runtime's runners do: at the address its assignment names, or, for an
  assignment naming none, at the listener this worker service starts on a
  loopback port of its own (`host_url/0`). Each call's body is the
  versioned request (`Prima.WorkerWire.request_body/2`) sealed under the
  attempt's seal key, its header is signed with the attempt's call key
  over the sealed bytes, and its answer is opened and read at this wire's
  version (`Prima.WorkerWire.read_answer/1`), so every scripted run
  crosses the listener's checks before the body, the seal and the
  versioned bodies. The runner attaches with the signed assignment (the
  claim; nothing is handed over at attach), records the call with
  the authority its assignment carries, pushes the script's events
  (`push_deltas`, masked by the attempt) and closes the run (`complete` or
  `fail`). A runner that exits leaving its attempt open is reported
  (`runner_exited`), plain, signed with this worker service's dispatch
  key and posted to the same listener. A report runs beside the worker
  service and is watched until it is answered: `await_reports/1` answers
  once none is in flight, and the worker service stops only once every
  report it made is answered, so a report a test's end left in flight
  lands while the test's sandbox owner still holds the connection.

  Its status counts its runners as every worker service does: `busy` while
  a run's process is alive, and `tainted` from a kill until the killed
  process has gone; it keeps no runner fresh or idle, bounds no runner's
  memory and never refuses one. A run's script is played in a process of
  its own beside its runner, as a runner runs a reagent's work beside
  its attempt's watch: one that has not answered within its
  budget, its timeout and no more than what is left of its deadline when
  it attached, is stopped and its run closed `fail` with
  `"Execution timeout after Nms"` and `abandoned: true`, as the runtime
  closes it, and CYFR counts the abandoned run against its athanor. Past
  that, it ends a runner still running at its assignment's deadline plus
  the runtime's default watchdog grace (`watchdog_grace_ms:` sets
  another) and reports the exit, as the runtime's worker service does
  (its handle's watch): no kill was asked of it, and
  `expired/0` lists it. Its kill is idempotent as
  `c:Prima.WorkerAPI.kill/1` says: `:ok` for an execution a runner of this
  boot holds or already ended, whether by a kill or on its own, and
  `{:error, :not_found}` only for one no runner of this boot ever held,
  which CYFR counts as nothing whose native work may still run. A reference it does
  not script never reaches it: starting it puts an
  entry for its scripted references alone ahead of the configured worker
  services in `config :cyfr, :locus_runtime_workers` (`workers/2`), so
  `Opus.Dispatch` routes every other reference to the worker
  services configured after it, and stopping it removes that entry. A test
  that changes `:locus_runtime_workers` itself restores it on exit.
  Started for a reference the routing did not name, or for an execution
  a runner of this boot still holds, it refuses the assignment
  `:malformed`, as the runtime's worker service refuses every start it
  cannot read as one new attempt for itself.

  A run's input is its call document (`Prima.Call`), read from the bytes
  its assignment's `input_digest` names; `calls/0` records it as each
  run's `input`. A script is a list
  consumed in order across runs. A run takes items until it reaches an
  answer, which is its result in the JSON form, as a reagent's run
  completes with it:

  - `%{...}` — for a call of `model:chat/chat@1.0.0#chat`, a chat
    response in Prima.Model's grammar, which the run answers as that
    function's result, `%{"ok" => response}`, the response in the
    interface's JSON form (`chat_result/1`): a response that names no
    `stop_reason` ends its turn (`end_turn`), and a member it leaves out
    stays out. For a call of any other function, the result itself.
  - `{:declined, %{"kind", "message"}}` — the run completes with the
    brain's `declined`, `%{"err" => declined}`, `kind` as WIT spells it
    (`rate-limited`); a missing `provider` is null.
  - `{:ok, value}` — the run completes with `%{"ok" => value}`: the
    success of a function whose result is a `result`, a hand's.
  - `{:output, value}` — the run completes with exactly `value` as its
    output: a result of any other shape.
  - `{:error, message}` — the run fails with `message`, CYFR's error.
  - `{:call_refused, message}` — the run fails with `message`, its call
    refused before the reagent ran, as a runner refuses an argument not of
    its parameter's type.
  - `{:emit, events}` — push the events (maps) on the run's stream before
    the next item.
  - `{:ask, ask}` — the run's one guarded host call: its guest's
    `question_ask` with `ask` (`ask_no`, `action`, `summary`,
    `operation`), for a run nobody watches. It plays on whatever the host
    answers but `asked`, which ends the run there (`Opus.Close.stopped_at_line/2`):
    its host closed it, so the script ends with no close of its own. It
    never waits on a card.
  - `{:storage, args}` — a guarded storage call of the run's guest
    (`action`, `path`, `content`, `ask_no`), posted once: it plays on
    whatever the host answers, `asked` included, so a `:hang` behind it is
    a run whose time ends while its person still reads the card.
  - `{:sleep, ms}` — wait before the next item.
  - `{:probe, pid}` — send `{:scripted_probe, player, execution_id}` to
    `pid` and wait for `:continue` (5 s), so a test can inspect what the
    run holds while it runs. `player` is the process playing the script,
    linked to the runner: killing it kills the runner.
  - `{:hold, pid}` — as `{:probe, pid}`, waiting for `:continue` with no
    deadline: for a test whose order rests on the run still being held,
    which a probe's five seconds cannot promise on a loaded machine. The
    run ends with the test's processes if nothing continues it.
  - `{:crash, :before_response}` — kill the process waiting on the run,
    once the runner has attached, and wait to be killed.
  - `{:crash, :after_persist}` — kill the process waiting on the run once
    the next answer is written, before that process can return it.
  - `:hang` — never answer: the run is abandoned at its budget.

  The process waiting on a run is the one registered under its execution
  id in `Opus.Registry` when the run is started, as dispatch
  registers its waiter before it starts a run.

  A brain's answers about itself are not the script's: a call of
  `model:chat/chat@1.0.0#describe` is answered with its description, and
  one of `#models` with no models.

  Started with `lose_start_answer: true`, `start/3` starts the runner,
  waits for it to attach, and then answers `{:error, :lost}` in place of
  `:ok`: what CYFR sees of a start whose answer a transport lost after the
  worker service acted.
  """

  @behaviour Prima.WorkerAPI

  use GenServer

  require Logger

  alias Prima.{Assignment, HostAPI, WorkerAuth, WorkerWire}
  alias Opus.{HostListener, Keys}
  alias Cyfr.Test.ScriptedWorkerListener
  alias Prima.Instance.Wire

  @attempt_fields [:athanor_id, :execution_id, :attempt, :fence, :generation]
  @chat Aqua.ModelChat.functions().chat
  @describe Aqua.ModelChat.functions().describe
  @models Aqua.ModelChat.functions().models
  @probe_wait_ms 5_000
  @attach_wait_ms 5_000
  # How long past its deadline a runner is left before this worker service
  # ends it: the runtime's default (its settings' `watchdog_grace_ms`,
  # tests/fixtures/locus_settings.json), so a test sees the order the
  # runtime keeps.
  @watchdog_grace_ms 5_000
  # A report's post is bounded by its callback's timeout; this is past it.
  @report_wait_ms HostAPI.request_timeout_ms(:runner_exited) + 5_000
  @service "wrk_scripted"
  # A loopback port nothing listens on (as `config/test.exs` names the
  # registry): the endpoint of this worker service while it is not started.
  @unserved "http://127.0.0.1:19"

  @doc false
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary,
      # Long enough for `terminate/2` to see every report in flight answered.
      shutdown: @report_wait_ms + 1_000
    }
  end

  @doc "This worker service's configured id."
  @spec service() :: String.t()
  def service, do: @service

  @doc """
  The base URL this worker service's listener answers on while it runs,
  and a loopback URL nothing answers on otherwise.
  """
  @spec url() :: String.t()
  def url do
    case Process.whereis(__MODULE__) do
      nil -> @unserved
      pid -> GenServer.call(pid, :url)
    end
  end

  @doc """
  The base URL of the host listener this worker service started, where a
  runner of an assignment naming no address posts its calls. Only while
  it runs.
  """
  @spec host_url() :: String.t()
  def host_url, do: GenServer.call(__MODULE__, :host_url)

  @doc """
  This worker service's endpoint (`t:Prima.WorkerAPI.endpoint/0`), running
  any reference: what a test hands an attempt as its `:worker`.
  """
  @spec endpoint() :: Prima.WorkerAPI.endpoint()
  def endpoint, do: %{id: @service, url: url(), reagents: nil}

  @doc """
  The `config :cyfr, :locus_runtime_workers` list that routes the scripted `refs` (any
  form `Prima.EntryRef.to_name_ref/1` reads) to this worker service and
  every other reference to the worker services in `configured` (the list
  being replaced, with any earlier entry of this worker service dropped).
  """
  @spec workers([String.t()] | String.t(), [map()] | nil) :: [map()]
  def workers(refs, configured), do: entries(names(refs), configured, url())

  defp entries(names, configured, url) do
    others = Enum.reject(configured || [], &(is_map(&1) and &1[:id] == @service))
    [%{id: @service, url: url, reagents: names} | others]
  end

  defp names(refs) do
    refs
    |> List.wrap()
    |> Enum.map(fn ref ->
      {:ok, name} = Prima.EntryRef.to_name_ref(ref)
      name
    end)
  end

  @doc """
  Start the worker service: `ref:` the scripted reference (or a list),
  `script:` its items, `window:` the context window a description answers
  for any model (default 200_000), `media_types:` the media types it says
  the model takes inline (default image/png and application/pdf),
  `provider_tools:` the provider tools it says the model has (default none),
  `describe:` `{:declined, declined}` to have a described model declined
  instead, or
  `{:hold, pid}` to have the first description held as a `{:hold, pid}`
  item holds its run and answered once continued (every later one is
  answered at once), `lose_start_answer:` true to answer
  every start `{:error, :lost}` once its runner attached.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Replace the remaining script."
  def script(items) when is_list(items), do: GenServer.call(__MODULE__, {:script, items})

  @doc "Every scripted run that attached, oldest first: `%{execution_id, input, authority}`."
  def calls, do: GenServer.call(__MODULE__, :calls)

  @doc "Every execution id this worker service was asked to kill, oldest first."
  def kills, do: GenServer.call(__MODULE__, :kills)

  @doc "Every execution id this worker service ended at its deadline, oldest first."
  def expired, do: GenServer.call(__MODULE__, :expired)

  @doc """
  Answer once every runner exit this worker service is reporting has been
  answered by CYFR or given up on; at once when none is in flight.
  """
  @spec await_reports(timeout()) :: :ok
  def await_reports(timeout_ms \\ @report_wait_ms),
    do: GenServer.call(__MODULE__, :await_reports, timeout_ms)

  @doc """
  `ctx` moved into an athanor minted for the calling test alone: a
  second person's active row under an id no other test names, so the node-global
  state keyed by athanor (`Prima.Slots`'s unreaped kills, the consented
  rate windows, the slot counts) holds this test's runs and nobody
  else's. The row is written through the test's own sandbox checkout.
  """
  @spec athanor!(Sanctum.Context.t()) :: Sanctum.Context.t()
  def athanor!(%Sanctum.Context{} = ctx) do
    n = System.unique_integer([:positive])

    {:ok, %{id: athanor_id, status: "active"}} =
      Sanctum.Tenancy.Athanors.create(ctx.instance, %{
        id: "ath_scripted_#{n}",
        name: "Scripted #{n}",
        slug: "scripted-#{n}",
        owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
        created_by: "system"
      })

    %{ctx | athanor_id: athanor_id}
  end

  @doc """
  Start the context's athanor on fresh execution limits: a fresh consented
  rate window (`Opus.Rates`) for the pinned releases of `refs`,
  and no unreaped-kill penalty (`Prima.Test.Slots.clear_unreaped/2`).
  Scripted runs are admitted, and their runners killed, for real, so every
  test sharing an athanor draws on the same limits.
  """
  def fresh_limits!(%Sanctum.Context{} = ctx, refs) when is_list(refs) do
    for ref <- refs do
      {:ok, pinned, _resolution} = Compendium.Resolver.resolve(ctx, ref)
      :ok = Arca.RateWindows.clear(Sanctum.Context.actor(ctx), pinned)
    end

    :ok =
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
  end

  # ---------------------------------------------------------------------------
  # Prima.WorkerAPI
  # ---------------------------------------------------------------------------

  @impl Prima.WorkerAPI
  def start(token, input, sealed_keys)
      when is_binary(token) and is_binary(input) and is_binary(sealed_keys) do
    case GenServer.call(__MODULE__, {:start, token, input, sealed_keys}) do
      {:ok, :answered} -> :ok
      {:ok, {:lose_once_attached, execution_id}} -> lose_once_attached(execution_id)
      {:error, :malformed} -> {:error, :malformed}
    end
  end

  @impl Prima.WorkerAPI
  def kill(execution_id) when is_binary(execution_id),
    do: GenServer.call(__MODULE__, {:kill, execution_id})

  @impl Prima.WorkerAPI
  def status, do: {:ok, GenServer.call(__MODULE__, :status)}

  # The lost answer of a start the worker service acted on: answered once
  # the runner attached, so a test sees the reconciliation and not a race.
  defp lose_once_attached(execution_id) do
    Prima.Test.Wait.wait_until(
      fn -> Enum.any?(calls(), &(&1.execution_id == execution_id)) end,
      @attach_wait_ms,
      "the runner of #{execution_id} attached"
    )

    {:error, :lost}
  end

  # ---------------------------------------------------------------------------
  # Server
  # ---------------------------------------------------------------------------

  @impl true
  def init(opts) do
    # Trapped, so a runner's exit arrives as a message and the runners go
    # with this process.
    Process.flag(:trap_exit, true)

    refs = names(Keyword.fetch!(opts, :ref))
    {:ok, listener} = ScriptedWorkerListener.start_link(worker: __MODULE__, service: @service)
    url = ScriptedWorkerListener.url(listener)

    # The host listener its runners reach CYFR at: the real one, on a port
    # of its own. Its drain is short, since the runners go first.
    %{start: {module, function, args}} =
      HostListener.child_spec(bind: {127, 0, 0, 1}, port: 0, drain_ms: 1_000)

    {:ok, host_listener} = apply(module, function, args)

    # Route the scripted references here and everything else to the worker
    # services configured before; `terminate/2` takes the entry out again.
    Application.put_env(
      :cyfr,
      :locus_runtime_workers,
      entries(refs, Application.get_env(:cyfr, :locus_runtime_workers), url)
    )

    {:ok,
     %{
       boot: "#{node()}#" <> Prima.UUID7.generate_id("boot"),
       listener: listener,
       url: url,
       host_listener: host_listener,
       host_url: "http://127.0.0.1:#{HostListener.port(host_listener)}",
       refs: refs,
       script: Keyword.get(opts, :script, []),
       window: Keyword.get(opts, :window, 200_000),
       media_types: Keyword.get(opts, :media_types, ["image/png", "application/pdf"]),
       provider_tools: Keyword.get(opts, :provider_tools, []),
       describe: Keyword.get(opts, :describe, :answer),
       lose_start_answer: Keyword.get(opts, :lose_start_answer, false) == true,
       watchdog_grace_ms: Keyword.get(opts, :watchdog_grace_ms, @watchdog_grace_ms),
       calls: [],
       kills: [],
       expired: [],
       runners: %{},
       # The reports in flight, by monitor, and who waits for none to be.
       reports: MapSet.new(),
       report_waiters: [],
       # The executions whose runner has ended on this boot: a kill of one
       # is `:ok` again, as a real worker service answers it.
       ended: MapSet.new(),
       tainted: MapSet.new()
     }}
  end

  @impl true
  def handle_call({:start, token, input, sealed_keys}, _from, state) do
    with {:ok, assignment} <- Assignment.read(token),
         true <- scripted?(state, assignment.reagent.ref),
         true <- assignment.service == @service and assignment.boot == state.boot,
         # A second start of an execution a runner here still holds is
         # refused, as the runtime's worker service refuses it.
         false <- holds?(state, local(assignment.execution_id)),
         true <- Prima.Digest.sha256(input) == assignment.input_digest,
         {:ok, worker_key} <- Keys.locus_runtime_key(@service),
         {:ok, %{attempt: attempt} = keys} <-
           WorkerAuth.open_attempt_keys(WorkerAuth.dispatch_seal_key(worker_key), sealed_keys),
         true <- attempt == assignment |> Map.take(@attempt_fields) |> Map.put(:service, @service),
         {:ok, decoded} <- Prima.Call.decode(input) do
      waiter = waiter_of(local(assignment.execution_id))

      runner = %{
        token: token,
        assignment: assignment,
        input: decoded,
        keys: keys,
        boot: state.boot,
        runner: Prima.UUID7.generate_id("runner"),
        host_url: assignment.host_url || state.host_url,
        waiter: waiter
      }

      pid = spawn_link(fn -> run(runner) end)

      # Ended at its deadline plus the grace, as the runtime's runner is.
      Process.send_after(
        self(),
        {:expire, pid},
        max(assignment.deadline + state.watchdog_grace_ms - System.system_time(:millisecond), 0)
      )

      runners =
        Map.put(state.runners, pid, %{
          execution_id: local(assignment.execution_id),
          attempt: assignment.attempt,
          boot: state.boot,
          member: assignment.member,
          runner: runner.runner,
          host_url: runner.host_url
        })

      answer =
        if state.lose_start_answer,
          do: {:lose_once_attached, local(assignment.execution_id)},
          else: :answered

      {:reply, {:ok, answer}, %{state | runners: runners}}
    else
      _refused -> {:reply, {:error, :malformed}, state}
    end
  end

  def handle_call({:kill, execution_id}, _from, state) do
    execution_id = local(execution_id)
    state = %{state | kills: [execution_id | state.kills]}

    case Enum.find(state.runners, fn {_pid, runner} -> runner.execution_id == execution_id end) do
      {pid, _runner} ->
        # Tainted until its exit arrives: never assigned again, and counted.
        Process.exit(pid, :kill)
        {:reply, :ok, %{state | tainted: MapSet.put(state.tainted, pid)}}

      nil ->
        # A runner of this boot that already ended, by a kill or on its own,
        # is `:ok` again; only an execution no runner of this boot ever held
        # is `:not_found`.
        if MapSet.member?(state.ended, execution_id),
          do: {:reply, :ok, state},
          else: {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call(:status, _from, state) do
    attempts = for {_pid, runner} <- state.runners, do: runner.attempt
    tainted = MapSet.size(state.tainted)

    {:reply,
     %{
       service: @service,
       boot: state.boot,
       runners: %{
         fresh: 0,
         idle: 0,
         busy: map_size(state.runners) - tainted,
         tainted: tainted
       },
       attempts: attempts,
       memory_bytes: nil,
       refusal: nil
     }, state}
  end

  def handle_call(:url, _from, state), do: {:reply, state.url, state}
  def handle_call(:host_url, _from, state), do: {:reply, state.host_url, state}
  def handle_call({:script, items}, _from, state), do: {:reply, :ok, %{state | script: items}}
  def handle_call(:calls, _from, state), do: {:reply, Enum.reverse(state.calls), state}
  def handle_call(:kills, _from, state), do: {:reply, Enum.reverse(state.kills), state}
  def handle_call(:expired, _from, state), do: {:reply, Enum.reverse(state.expired), state}

  def handle_call(:await_reports, from, state),
    do: {:noreply, reported(%{state | report_waiters: [from | state.report_waiters]})}

  def handle_call(:settings, _from, state),
    do: {:reply, Map.take(state, [:window, :media_types, :provider_tools, :describe]), state}

  # The one description held: taken once, every later one answered.
  def handle_call(:take_describe_hold, _from, %{describe: {:hold, pid}} = state),
    do: {:reply, pid, %{state | describe: :answer}}

  def handle_call(:take_describe_hold, _from, state), do: {:reply, nil, state}

  def handle_call(:take, _from, %{script: []} = state), do: {:reply, nil, state}

  def handle_call(:take, _from, %{script: [item | rest]} = state),
    do: {:reply, item, %{state | script: rest}}

  def handle_call({:called, call}, _from, state),
    do: {:reply, :ok, %{state | calls: [call | state.calls]}}

  @impl true
  def handle_info({:EXIT, listener, reason}, %{listener: listener} = state),
    do: {:stop, {:listener_exited, reason}, state}

  def handle_info({:EXIT, listener, reason}, %{host_listener: listener} = state),
    do: {:stop, {:host_listener_exited, reason}, state}

  def handle_info({:EXIT, pid, reason}, state) do
    case Map.pop(state.runners, pid) do
      {nil, _runners} ->
        {:noreply, state}

      {runner, runners} ->
        state = if reason != :normal, do: report(state, runner), else: state

        {:noreply,
         %{
           state
           | runners: runners,
             ended: MapSet.put(state.ended, runner.execution_id),
             tainted: MapSet.delete(state.tainted, pid)
         }}
    end
  end

  # A report in flight has been answered, or given up on.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    if MapSet.member?(state.reports, ref),
      do: {:noreply, reported(%{state | reports: MapSet.delete(state.reports, ref)})},
      else: {:noreply, state}
  end

  # A runner still running at its deadline plus the grace is ended, as the
  # runtime's watchdog ends one; its exit is reported like any other that
  # was not `:normal`. No kill was asked of it, so it is not tainted.
  def handle_info({:expire, pid}, state) do
    case Map.fetch(state.runners, pid) do
      {:ok, runner} ->
        Process.exit(pid, :kill)
        {:noreply, %{state | expired: [runner.execution_id | state.expired]}}

      :error ->
        {:noreply, state}
    end
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    for {pid, _runner} <- state.runners, do: Process.exit(pid, :kill)

    # Every report made is answered before this worker service and its host
    # listener go: stopped at a test's end, before the test's `on_exit`
    # callbacks, it has the reports land while the sandbox owner still holds
    # the connection.
    await_in_flight(state.reports, System.monotonic_time(:millisecond) + @report_wait_ms)

    # The host listener is stopped here rather than left to the link, so
    # no call a runner had in flight is still reaching the store once this
    # worker service is gone. The worker listener, linked, goes with this
    # process.
    stop_host_listener(state.host_listener)
    configured = Application.get_env(:cyfr, :locus_runtime_workers, [])

    Application.put_env(
      :cyfr,
      :locus_runtime_workers,
      Enum.reject(configured, &(&1[:id] == @service))
    )

    :ok
  end

  defp await_in_flight(reports, deadline) do
    if MapSet.size(reports) == 0 do
      :ok
    else
      receive do
        {:DOWN, ref, :process, _pid, _reason} ->
          await_in_flight(MapSet.delete(reports, ref), deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> :ok
      end
    end
  end

  # Whoever waits for the reports in flight is answered once none is.
  defp reported(state) do
    if MapSet.size(state.reports) == 0 do
      for from <- state.report_waiters, do: GenServer.reply(from, :ok)
      %{state | report_waiters: []}
    else
      state
    end
  end

  defp stop_host_listener(listener) do
    Supervisor.stop(listener)
  catch
    :exit, _gone -> :ok
  end

  # A run as the test names it: by the id its CYFR's file holds. What the
  # worker sends CYFR names it as it was sent (`Prima.Instance.Wire`).
  defp local(execution_id) do
    case Wire.decode(execution_id) do
      {:ok, {_cyfr, local}} -> local
      :error -> execution_id
    end
  end

  defp holds?(state, execution_id),
    do: Enum.any?(state.runners, fn {_pid, runner} -> runner.execution_id == execution_id end)

  defp scripted?(state, reference) do
    case Prima.EntryRef.to_name_ref(reference) do
      {:ok, name} -> name in state.refs
      {:error, _} -> false
    end
  end

  # The process waiting on the run: dispatch registers it under the
  # execution's id, in the suite's CYFR whose runs this worker serves,
  # before it starts the run.
  defp waiter_of(execution_id) do
    key = Opus.Attempt.registry_key(Arca.Test.SuiteBoot.instance(), execution_id)

    case Registry.lookup(Opus.Registry, key) do
      [{waiter, _value}] -> waiter
      [] -> nil
    end
  end

  # A runner's exit is reported from a process of its own, over HTTP to
  # the host listener the runner reached, plain and signed with this worker
  # service's dispatch key, as the runtime's worker service reports one. It is
  # watched until it ends, so `await_reports/1` and `terminate/2` can wait
  # for it.
  defp report(state, runner) do
    {_pid, ref} =
      spawn_monitor(fn ->
        body =
          :runner_exited
          |> WorkerWire.request_body(%{
            "member" => runner.member,
            "runner" => runner.runner,
            "attempts" => [runner.attempt]
          })
          |> Jason.encode!()

        fields = %{
          service: @service,
          boot: runner.boot,
          ts: System.system_time(:millisecond),
          nonce: nonce()
        }

        with {:ok, worker_key} <- Keys.locus_runtime_key(@service),
             {:ok, header} <-
               WorkerAuth.report_header(WorkerAuth.dispatch_key(worker_key), fields, body),
             {:ok, 200, raw} <- post(runner.host_url, :runner_exited, header, body),
             {:ok, true} <- read_answer(raw) do
          :ok
        else
          refused ->
            Logger.error(
              "[Cyfr.Test.ScriptedWorker] the exit of #{runner.execution_id}'s runner was not " <>
                "reported: #{Prima.LoggerContext.shape(refused)}"
            )
        end
      end)

    %{state | reports: MapSet.put(state.reports, ref)}
  end

  # ---------------------------------------------------------------------------
  # The runner
  # ---------------------------------------------------------------------------

  defp run(runner) do
    Prima.LoggerContext.set_execution_id(runner.assignment.execution_id)

    case attached(runner) do
      :normal -> :ok
      reason -> exit(reason)
    end
  end

  defp attached(runner) do
    case host(runner, :attach, %{"assignment" => runner.token}) do
      %{"ok" => %{}} ->
        case Prima.Authority.from_wire(runner.assignment.authority) do
          {:ok, authority} ->
            call = %{
              execution_id: local(runner.assignment.execution_id),
              input: runner.input,
              authority: authority
            }

            :ok = GenServer.call(__MODULE__, {:called, call})
            close(runner, played(runner, budget_ms(runner.assignment)))

          {:error, _refusal} ->
            {:shutdown, :attempt_open}
        end

      _refused ->
        {:shutdown, :attempt_open}
    end
  end

  # The run's budget from its attach: its timeout, and no more than what is
  # left of its subtree's deadline, as the runtime's attempt bounds it.
  defp budget_ms(assignment) do
    remaining = assignment.deadline - System.system_time(:millisecond)
    max(min(assignment.timeout_ms, remaining), 0)
  end

  # The script is played in a process linked to the runner, which waits for
  # its answer no longer than the budget and then stops it unlinked, as the
  # runtime's attempt stops a reagent that outran its timeout. A player
  # that is killed takes its runner with it.
  defp played(runner, budget_ms) do
    owner = self()
    ref = make_ref()
    player = spawn_link(fn -> send(owner, {ref, answer(runner, runner.input)}) end)

    receive do
      {^ref, ending} -> ending
    after
      budget_ms ->
        Process.unlink(player)
        Process.exit(player, :kill)
        {:abandoned, "Execution timeout after #{budget_ms}ms"}
    end
  end

  defp answer(runner, %{"function" => @describe, "args" => args}) do
    case GenServer.call(__MODULE__, :take_describe_hold) do
      nil ->
        :ok

      pid ->
        send(pid, {:scripted_probe, self(), local(runner.assignment.execution_id)})

        receive do
          :continue -> :ok
        end
    end

    case GenServer.call(__MODULE__, :settings) do
      %{describe: {:declined, declined}} ->
        {:complete, %{"err" => declined(declined)}}

      %{describe: :answer, window: window, media_types: types, provider_tools: tools} ->
        {:complete, %{"ok" => description(args, window, types, tools)}}
    end
  end

  defp answer(_runner, %{"function" => @models}), do: {:complete, %{"ok" => []}}

  defp answer(runner, _input), do: next(runner, false)

  defp next(runner, crash_after?) do
    case GenServer.call(__MODULE__, :take) do
      nil ->
        {:fail, "script exhausted"}

      {:emit, events} ->
        _ = host(runner, :push_deltas, %{"deltas" => Enum.map(events, &delta(runner, &1))})
        next(runner, crash_after?)

      {:ask, %{"ask_no" => _} = ask} ->
        case host(runner, :question_ask, ask) do
          %{"error" => "asked"} -> :ended_by_host
          _answered -> next(runner, crash_after?)
        end

      {:storage, args} ->
        _answered = host(runner, :storage, args)
        next(runner, crash_after?)

      {:sleep, ms} ->
        # sleep-ok: the {:sleep, ms} step a test's script asks for: the worker's own delay
        Process.sleep(ms)
        next(runner, crash_after?)

      {:probe, pid} ->
        send(pid, {:scripted_probe, self(), local(runner.assignment.execution_id)})

        receive do
          :continue -> :ok
        after
          @probe_wait_ms -> :ok
        end

        next(runner, crash_after?)

      {:hold, pid} ->
        send(pid, {:scripted_probe, self(), local(runner.assignment.execution_id)})

        receive do
          :continue -> :ok
        end

        next(runner, crash_after?)

      {:crash, :before_response} ->
        kill_waiter(runner)
        Process.sleep(:infinity)

      {:crash, :after_persist} ->
        next(runner, true)

      :hang ->
        Process.sleep(:infinity)

      {:error, message} ->
        {:fail, message}

      {:call_refused, message} ->
        {:call_refused, message}

      {:declined, %{"kind" => _} = declined} ->
        completed(%{"err" => declined(declined)}, crash_after?)

      {:ok, value} ->
        completed(%{"ok" => value}, crash_after?)

      {:output, value} ->
        completed(value, crash_after?)

      %{} = scripted ->
        completed(scripted(runner, scripted), crash_after?)
    end
  end

  # A completing item after `{:crash, :after_persist}` kills the waiter once
  # its answer is written, whatever the item's form.
  defp completed(output, true = _crash_after?), do: {:complete_then_kill_waiter, output}
  defp completed(output, false), do: {:complete, output}

  defp close(runner, {:complete, output}), do: complete(runner, output)
  defp close(runner, {:fail, message}), do: fail(runner, message, %{"abandoned" => false})
  defp close(runner, {:abandoned, message}), do: fail(runner, message, %{"abandoned" => true})

  defp close(runner, {:call_refused, message}),
    do: fail(runner, message, %{"abandoned" => false, "call_refused" => true})

  defp close(_runner, :ended_by_host), do: :normal

  defp close(runner, {:complete_then_kill_waiter, output}) do
    # Suspended, the waiter cannot return the answer the close sends it.
    if is_pid(runner.waiter), do: :erlang.suspend_process(runner.waiter)
    closed = complete(runner, output)
    kill_waiter(runner)
    closed
  end

  defp kill_waiter(%{waiter: waiter}) when is_pid(waiter), do: Process.exit(waiter, :kill)
  defp kill_waiter(_runner), do: :ok

  # `describe`'s result value, in the interface's JSON form: the brain,
  # and the model asked about with the window.
  defp description(args, window, media_types, provider_tools) do
    model =
      case args do
        %{"model" => model} when is_binary(model) ->
          %{
            "id" => model,
            "context-window" => window,
            "max-output-tokens" => nil,
            "max-input-tokens" => nil
          }

        _ ->
          nil
      end

    %{
      "provider" => "scripted",
      "tools" => true,
      "provider-tools" => provider_tools,
      "media-types" => media_types,
      "streaming" => true,
      "default-max-tokens" => nil,
      "options" => nil,
      "model" => model
    }
  end

  defp declined(declined), do: Map.put_new(declined, "provider", nil)

  # A scripted map is a chat response for a `chat` call, and the result
  # itself for any other function.
  defp scripted(%{input: %{"function" => @chat}}, response), do: chat_result(response)
  defp scripted(_runner, result), do: result

  @stop_reasons %{
    "end_turn" => "end-turn",
    "tool_call" => "tool-call",
    "max_tokens" => "max-tokens",
    "content_filter" => "content-filter",
    "other" => "other"
  }

  @doc """
  A chat response in Prima.Model's grammar as `chat`'s result in the
  interface's JSON form, as a model reagent answers it: `text` and
  `tool_call` blocks (a call's arguments and provider data as their JSON
  text), the stop reason and the usage counts spelt as WIT spells them.
  A response that names no stop reason ends its turn; a member it leaves
  out stays out.
  """
  @spec chat_result(map()) :: map()
  def chat_result(response) when is_map(response) do
    ok =
      %{
        "content" => Enum.flat_map(List.wrap(response["content"]), &answer_block/1),
        "stop-reason" => Map.get(@stop_reasons, response["stop_reason"] || "end_turn", "other")
      }
      |> put("model", response["model"])
      |> put("usage", usage(response["usage"]))

    %{"ok" => ok}
  end

  defp answer_block(%{"type" => "text", "text" => text}), do: [%{"text" => text}]

  defp answer_block(%{"type" => "tool_call"} = call) do
    [
      %{
        "tool-call" => %{
          "id" => call["id"],
          "name" => call["name"],
          "arguments" => json_text(call["arguments"] || %{}),
          "provider-data" => call["provider_data"] && json_text(call["provider_data"])
        }
      }
    ]
  end

  defp answer_block(_other), do: []

  defp usage(%{} = usage),
    do: Map.new(usage, fn {member, n} -> {String.replace(member, "_", "-"), n} end)

  defp usage(_none), do: nil

  defp json_text(text) when is_binary(text), do: text
  defp json_text(value), do: Jason.encode!(value)

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp complete(runner, output) do
    case host(runner, :complete, %{
           "outcome" => outcome(runner, "completed", %{"output" => output})
         }) do
      %{"ok" => _recorded} -> :normal
      %{"error" => "failed"} -> :normal
      _refused -> {:shutdown, :attempt_open}
    end
  end

  defp fail(runner, message, marks) do
    fields = Map.put(marks, "error", to_string(message))

    case host(runner, :fail, %{"outcome" => outcome(runner, "failed", fields)}) do
      %{"ok" => message} when is_binary(message) -> :normal
      _refused -> {:shutdown, :attempt_open}
    end
  end

  # A runner's close always names its uncertain posts: a scripted one has
  # none unless `fields` names them.
  defp outcome(runner, status, fields) do
    %{"uncertain" => []}
    |> Map.merge(fields)
    |> Map.merge(%{
      "execution_id" => runner.assignment.execution_id,
      "attempt" => runner.assignment.attempt,
      "fence" => runner.assignment.fence,
      "status" => status
    })
  end

  defp delta(runner, event) do
    %{
      "execution_id" => runner.assignment.execution_id,
      "attempt" => runner.assignment.attempt,
      "fence" => runner.assignment.fence,
      "event" => Jason.encode!(event)
    }
  end

  # One host call of the runner's attempt, as the runtime's host client makes it:
  # the versioned body sealed for the call, the header signed over the
  # sealed bytes, and the answer opened as the call's. A listener's own
  # refusal crosses plain. Answers the decoded answer, or a `lost` one for
  # anything that is no answer at this wire's version.
  defp host(runner, op, args) do
    fields =
      Map.merge(runner.keys.attempt, %{
        boot: runner.boot,
        runner: runner.runner,
        member: runner.assignment.member,
        ts: System.system_time(:millisecond),
        nonce: nonce()
      })

    json = op |> WorkerWire.request_body(args) |> Jason.encode!()
    {:ok, sealed} = WorkerAuth.seal_call(runner.keys.seal, :body, fields, json)
    {:ok, header} = WorkerAuth.host_call_header(runner.keys.call, fields, sealed)

    answer =
      case post(runner.host_url, op, header, sealed) do
        {:ok, 200, raw} -> WorkerAuth.open_call(runner.keys.seal, :answer, fields, raw)
        {:ok, _refused, raw} -> {:ok, raw}
        :error -> :error
      end

    with {:ok, raw} <- answer,
         {:ok, decoded} <- Jason.decode(raw),
         read when read != :lost <- WorkerWire.read_answer(decoded) do
      decoded
    else
      _lost -> %{"error" => "lost"}
    end
  end

  defp post(host_url, op, header, body) do
    case Req.request(
           method: :post,
           url: host_url <> WorkerWire.host_route(op),
           headers: [{WorkerWire.auth_header(), header}, {"content-type", "application/json"}],
           body: body,
           receive_timeout: HostAPI.request_timeout_ms(op),
           retry: false,
           redirect: false,
           decode_body: false
         ) do
      {:ok, %Req.Response{status: status, body: raw}} when is_binary(raw) -> {:ok, status, raw}
      _failed -> :error
    end
  end

  defp read_answer(raw) do
    case Jason.decode(raw) do
      {:ok, decoded} -> WorkerWire.read_answer(decoded)
      {:error, _not_json} -> :lost
    end
  end

  defp nonce, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
end
