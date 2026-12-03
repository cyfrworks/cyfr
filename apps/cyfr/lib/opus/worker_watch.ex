# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.WorkerWatch do
  @moduledoc """
  Hears from each configured worker service, and lapses what a boot the
  BEAM stopped hearing from, or saw replaced, was running, in each CYFR
  open here.

  One watch serves the BEAM, started with it whether or not a CYFR is
  open. Every poll interval (the operator's
  `CYFR_LOCUS_RUNTIME_WATCH_POLL_MS`, 5 s by default) it asks each worker
  service of `config :cyfr, :locus_runtime_workers` for its status
  (`Opus.WorkerClient.status/1`), every entry at once, each poll bounded
  by the client. A status of the contract's shape
  (`Prima.WorkerAPI.valid_status?/1`) that names the entry's configured id
  is heard. Anything else is a miss for the entry: an answer the transport
  lost, a worker service it could not reach, a refusal, a status of
  another shape or one naming another service.

  ## What the watch keeps

  Its view of each worker service, keyed by the service, in its own state
  alone: the boot it records (nil before any status was heard), the
  consecutive misses against it, whether they were already lapsed, the
  attempts the last heard status named and when it last heard one. No
  CYFR's file holds any of it, and a CYFR that opens or closes changes
  none of it: a worker's boot is the BEAM's to watch, whichever CYFRs its
  attempts belong to.

  ## What a lapse is, and what it is narrowed to

  A boot is gone in one of two ways. Misses in a row up to the configured
  count (`misses`, three by default) mean the service is not answering:
  the recorded boot's running attempts are lapsed, and further misses
  lapse nothing more until a status names a boot again. A status naming a
  boot other than the recorded one means the service restarted: the old
  boot's running attempts are lapsed once, and then the new boot is
  recorded; the same status again lapses nothing.

  A lapse is asked in each open CYFR whose opening acts
  (`Arca.ControlPlane.owner/1`), over that CYFR's own attempts: those the
  last heard status named, as the worker names them, each naming its CYFR
  (`Prima.Instance.Wire`), together with those open on this BEAM for it
  (`Opus.Attempt`). `Opus.Lapse.boot/4` narrows them in that CYFR's file
  to the ones dispatched to that service on that boot and still running,
  whichever runner claimed them, so an attempt started since the last
  status is covered and an attempt of another boot is never touched; the
  attempt process open for each is stopped without closing its run
  (`Opus.Attempt.stop_unclosed/3`), so its waiter answers the lapsed row.
  An attempt that names no CYFR open here, or no CYFR at all, is left for
  its CYFR's next opening to recover, and so are the attempts of a CYFR
  whose opening does not act: they are its holder's to settle. Each
  CYFR's lapse runs under a ticket of its opening
  (`Cyfr.Instances.Gate.held/2`). A lapse the store could not perform in
  some CYFR, or one its gate refused while the CYFR closes, is tried again
  on the next miss, or on the next status naming the new boot; where it
  already landed, the second finds nothing still running.

  Started by `Cyfr.Application` with no options, the watch reads its
  worker services from `config :cyfr, :locus_runtime_workers` and its bounds from
  the machine's environment, read at boot (`Cyfr.RuntimeConfig.worker_watch_poll_ms/0`,
  `worker_watch_misses/0`). It starts only when
  `config :cyfr, :worker_watch_enabled` is true (the default). Started with
  `:workers`, as a test starts it, the watch polls those endpoints
  whatever the gate says; `:poll_ms`, `:misses` and `:name` (an atom, the
  process's) override the rest.
  """

  use Prima.InstanceParticipant
  use GenServer

  require Logger
  require Prima.TestSeam

  alias Opus.{Attempt, Lapse, WorkerClient}
  alias Prima.Instance.Wire
  alias Prima.WorkerAPI

  @typedoc """
  The watch's view of one worker service: the boot it records (nil before
  any status was heard), the consecutive misses against it, whether they
  were already lapsed, the attempts its last heard status named, as the
  worker names them (`Prima.Instance.Wire`), and when it last heard one.
  """
  @type seen :: %{
          boot: String.t() | nil,
          misses: non_neg_integer(),
          lapsed: boolean(),
          attempts: [String.t()],
          heard_at: DateTime.t() | nil
        }

  @doc """
  Start the watch. `opts`: `:workers` (the endpoints to poll; default
  `config :cyfr, :locus_runtime_workers`, and then only when the watch is enabled),
  `:poll_ms` and `:misses` (positive integers that fix the bound, the
  operator's when absent) and `:name` (default this module).
  `{:error, reason}` names the option that refused the start.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    opts = Keyword.put_new(opts, :name, __MODULE__)

    # Timer-driven DB writes from a permanent process poison the test
    # sandbox, the sweeper's reason for its gate; a test starts the watch
    # with the endpoints it serves.
    if Keyword.has_key?(opts, :workers) or enabled?() do
      case settings(opts) do
        {:ok, settings} -> GenServer.start_link(__MODULE__, settings, name: settings.name)
        {:error, _reason} = refused -> refused
      end
    else
      :ignore
    end
  end

  # ---------------------------------------------------------------------------
  # Server
  # ---------------------------------------------------------------------------

  @impl true
  def init(settings) do
    send(self(), :poll)
    seen = Map.new(settings.workers, fn {id, _endpoint} -> {id, unheard()} end)
    {:ok, Map.merge(settings, %{seen: seen, polls: %{}})}
  end

  @impl true
  def handle_info(:poll, state) do
    state = poll(state)
    Process.send_after(self(), :poll, state.poll_ms)
    {:noreply, state}
  end

  def handle_info({:polled, poller, answer}, state) do
    case Map.pop(state.polls, poller) do
      {nil, _polls} -> {:noreply, state}
      {id, polls} -> {:noreply, landed(%{state | polls: polls}, id, answer)}
    end
  end

  # A poller's exit follows its answer; one still in flight crashed.
  def handle_info({:DOWN, _ref, :process, poller, reason}, state) do
    case Map.pop(state.polls, poller) do
      {nil, _polls} ->
        {:noreply, state}

      {id, polls} ->
        Logger.error(
          "[Opus.WorkerWatch] the poll of #{id} crashed: #{Prima.LogFilter.inspect_reason(reason)}"
        )

        {:noreply, landed(%{state | polls: polls}, id, {:error, :crashed})}
    end
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  # ---------------------------------------------------------------------------
  # Polling
  # ---------------------------------------------------------------------------

  # One poller per worker service, in a process of its own so a service
  # that answers slowly delays no other; none for a service whose last poll
  # is still in flight, since the client bounds it and it lands on its own.
  defp poll(state) do
    in_flight = state.polls |> Map.values() |> MapSet.new()
    watch = self()

    Enum.reduce(state.workers, state, fn {id, endpoint}, acc ->
      if MapSet.member?(in_flight, id) do
        acc
      else
        {poller, _monitor} =
          spawn_monitor(fn -> send(watch, {:polled, self(), WorkerClient.status(endpoint)}) end)

        %{acc | polls: Map.put(acc.polls, poller, id)}
      end
    end)
  end

  defp landed(state, id, answer) do
    if heard?(answer, id), do: heard(state, id, elem(answer, 1)), else: missed(state, id)
  end

  defp heard?({:ok, status}, id), do: WorkerAPI.valid_status?(status) and status.service == id
  defp heard?(_answer, _id), do: false

  # A status naming a boot other than the recorded one means the service
  # restarted: the recorded boot's running attempts lapse once before the
  # new boot is recorded. A lapse that did not land everywhere leaves the
  # old boot recorded, so the next status tries again.
  defp heard(state, id, %{boot: boot, attempts: attempts}) do
    seen = seen(state, id)

    settled? =
      seen.boot in [nil, boot] or seen.lapsed or
        lapse_boot(id, seen.boot, seen.attempts, "was replaced by #{boot}")

    seen = %{seen | misses: 0, attempts: attempts, heard_at: DateTime.utc_now()}
    put_seen(state, id, if(settled?, do: %{seen | boot: boot, lapsed: false}, else: seen))
  end

  # One more consecutive miss against the recorded boot. At the threshold
  # its running attempts lapse, once; a lapse that did not land everywhere
  # is tried again on the next miss.
  defp missed(state, id) do
    seen = seen(state, id)
    misses = seen.misses + 1

    lapsed? =
      seen.lapsed or
        (misses >= state.misses and is_binary(seen.boot) and
           lapse_boot(id, seen.boot, seen.attempts, "answered no status in #{misses} polls"))

    put_seen(state, id, %{seen | misses: misses, lapsed: lapsed?})
  end

  # ---------------------------------------------------------------------------
  # The lapse
  # ---------------------------------------------------------------------------

  # Lapse the running attempts of `boot` on the service `id` in each open
  # CYFR an opening acts for, and stop the attempt process open for each.
  # Answers whether the lapse landed in every one of them.
  defp lapse_boot(id, boot, reported, why) do
    {lapsed, failed, closing} =
      Enum.reduce(acting(), {0, 0, 0}, fn instance, {lapsed, failed, closing} ->
        case Cyfr.Instances.Gate.held(instance, fn -> lapse_in(instance, id, boot, reported) end) do
          {:ok, {:ok, count}} -> {lapsed + count, failed, closing}
          {:ok, :error} -> {lapsed, failed + 1, closing}
          {:error, _closing_or_closed} -> {lapsed, failed, closing + 1}
        end
      end)

    if failed == 0 do
      Logger.warning(
        "[Opus.WorkerWatch] #{id}: boot #{boot} #{why}; " <>
          "#{lapsed} running attempt(s) lapsed"
      )
    else
      Logger.error(
        "[Opus.WorkerWatch] #{id}: boot #{boot} #{why}; the running attempts of " <>
          "#{failed} CYFR(s) could not be lapsed"
      )
    end

    # A CYFR whose gate refused the lapse is tried again, as one whose
    # store failed is, without the error.
    failed == 0 and closing == 0
  end

  # The CYFR's own attempts: those the status named that name it, by their
  # local ids, and those open for it on this BEAM.
  defp lapse_in(instance, id, boot, reported) do
    attempts = Enum.uniq(own(reported, instance) ++ open_attempts(instance))

    case Lapse.boot(instance, id, boot, attempts) do
      {:ok, lapsed} ->
        holder = %{service_id: id, boot_id: boot, runner: nil}
        Enum.each(lapsed, &Attempt.stop_unclosed(instance, &1.attempt, holder))
        {:ok, length(lapsed)}

      {:error, :unavailable} ->
        :error
    end
  end

  # The open CYFRs an opening acts for now.
  defp acting do
    Enum.filter(
      Cyfr.Instances.open_instances(),
      &match?({:ok, _activation}, Arca.ControlPlane.owner(&1))
    )
  end

  defp own(attempts, %Prima.Instance{id: id}),
    do: for(wire <- attempts, {:ok, {^id, local}} <- [Wire.decode(wire)], do: local)

  # The attempts of `instance` open on this BEAM: `Opus.Attempt`
  # registers each under its execution's id, with its CYFR and the
  # attempt's id as the value.
  defp open_attempts(instance) do
    Attempt.Registry
    |> Registry.select([{{:_, :_, {:"$1", :"$2"}}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.filter(fn {registered, attempt} ->
      is_binary(attempt) and Prima.Instance.same?(registered, instance)
    end)
    |> Enum.map(&elem(&1, 1))
  end

  # ---------------------------------------------------------------------------
  # The view
  # ---------------------------------------------------------------------------

  defp seen(state, id), do: Map.fetch!(state.seen, id)

  defp put_seen(state, id, seen), do: %{state | seen: Map.put(state.seen, id, seen)}

  defp unheard, do: %{boot: nil, misses: 0, lapsed: false, attempts: [], heard_at: nil}

  # ---------------------------------------------------------------------------
  # Settings
  # ---------------------------------------------------------------------------

  defp enabled? do
    Prima.TestSeam.value(true, fn -> Application.get_env(:cyfr, :worker_watch_enabled, true) end)
  end

  defp settings(opts) do
    fixed = Keyword.take(opts, [:poll_ms, :misses])

    with {:ok, name} <- name(Keyword.fetch!(opts, :name)),
         :ok <- fixed(fixed),
         {:ok, workers} <-
           workers(
             Keyword.get_lazy(opts, :workers, fn ->
               Application.get_env(:cyfr, :locus_runtime_workers, [])
             end)
           ) do
      {:ok, bounded(fixed, %{name: name, workers: workers})}
    end
  end

  defp name(name) when is_atom(name) and not is_nil(name), do: {:ok, name}
  defp name(_other), do: {:error, "worker watch: the name must be an atom"}

  # A bound the caller fixed is a positive integer.
  defp fixed(fixed) do
    case Enum.find(fixed, fn {_key, value} -> not (is_integer(value) and value > 0) end) do
      nil -> :ok
      {key, _value} -> {:error, "worker watch: #{key} must be a positive integer"}
    end
  end

  # The bounds the watch runs on, read once as it starts: each one the
  # caller fixed, else the operator's, which the boot read.
  defp bounded(fixed, state) do
    poll_ms = Keyword.get_lazy(fixed, :poll_ms, &Cyfr.RuntimeConfig.worker_watch_poll_ms/0)
    misses = Keyword.get_lazy(fixed, :misses, &Cyfr.RuntimeConfig.worker_watch_misses/0)
    Map.merge(state, %{poll_ms: poll_ms, misses: misses})
  end

  # The endpoints by id, each as `Opus.Dispatch` reads it.
  defp workers(entries) when is_list(entries) do
    Enum.reduce_while(entries, {:ok, %{}}, fn
      %{id: id, url: url} = entry, {:ok, acc} when is_binary(id) and is_binary(url) ->
        if Map.has_key?(acc, id),
          do: {:halt, {:error, "worker watch: two worker entries name the service #{id}"}},
          else: {:cont, {:ok, Map.put(acc, id, Map.put_new(entry, :reagents, nil))}}

      _other, _acc ->
        {:halt, {:error, "worker watch: a worker entry is not an endpoint"}}
    end)
  end

  defp workers(_other),
    do: {:error, "worker watch: the worker list must be a list"}
end
