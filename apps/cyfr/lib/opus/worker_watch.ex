# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.WorkerWatch do
  @moduledoc """
  Hears from each configured worker service, and lapses what a boot the
  server stopped hearing from, or saw replaced, was running.

  Every poll interval (the operator's `CYFR_LOCUS_RUNTIME_WATCH_POLL_MS`, 5 s by
  default) the watch asks each worker service of `config :cyfr, :locus_runtime_workers`
  for its status (`Opus.WorkerClient.status/1`), every entry at
  once, each poll bounded by the client. A status of the contract's shape
  (`Prima.WorkerAPI.valid_status?/1`) that names the entry's configured id
  is heard. Anything else is a miss for the entry: an answer the transport
  lost, a worker service it could not reach, a refusal, a status of
  another shape or one naming another service.

  ## Writing is claimed

  The watch polls every worker service, and writes only under a claim:
  the `job_claims` row `(kind: "worker_watch", key: <service id>)`
  (`Arca.JobClaims`), leased for twice the poll interval — 10 s at the
  default 5 s poll. One server runs on a database, so the row's other
  holder is an earlier boot of this server, whose row a restart takes
  over once its lease has run out, inheriting its count.

  Three rules:

    1. **A heard status takes and renews the claim.** The watch takes the
       row when it is free — no row, or a row whose lease ran out — and
       renews it, writing `misses: 0`. Hearing the worker is what resets
       the count.
    2. **A miss does not renew.** It writes `misses: n + 1` through
       `Arca.JobClaims.record/3`, which lands while the row still names
       this watch at this fence — lease or no lease, because evidence a
       takeover throws away is evidence never worth writing — and leaves
       the lease exactly where it was.
    3. **A miss raises the count only under a live lease.** Past it, the
       watch stops counting and waits out a whole further lease before
       taking its own row back.

  A worker that stays unreachable is still lapsed: after the grace the
  watch takes its own row back, inherits the count and goes on raising
  it until the threshold.

  ## What a lapse is, and what it is narrowed to

  A boot is gone in one of two ways. Misses in a row up to the configured
  count (`misses`, three by default) mean the service is not answering:
  the running attempts of the boot the claim records are lapsed
  (`Opus.Lapse.boot/3`), and the attempt process open for each
  is stopped without closing its run
  (`Opus.Attempt.stop_unclosed/3`), so its waiter answers the
  lapsed row. Further misses lapse nothing more until a status names a
  boot again. A status naming a boot other than the one the claim records
  means the service restarted: the old boot's running attempts are lapsed
  once, and then the new boot is recorded; the same status again lapses
  nothing.

  The attempts a lapse is asked over are those the watch's own last
  status reported together with those open on this server
  (`Opus.Attempt`); the lapse narrows them to the ones
  dispatched to that service on that boot and still running, whichever
  runner claimed them, so an attempt started since the last status is
  covered and an attempt of another boot is never touched. A lapse the store could not perform is tried again on the
  next miss, or on the next status naming the new boot.

  ## What the claim carries

  `detail` is JSON: the boot the watch records, the consecutive misses
  against it, whether they were already lapsed, and when a status was
  last heard. A takeover leaves `detail` as it found it, so a successor
  inherits the count rather than starting it again and never reaching the
  threshold.

  ## The two clocks

  Whether a lease stands is decided on the database's clock
  (`Arca.ServerMetaStorage.now!/0`), the one every lease is decided on.
  The poll interval is a bounded local timer on `System.monotonic_time/1`,
  because it only decides how long the watch waits before asking again.

  One watch serves the BEAM. A tick polls while an opening of some CYFR
  acts (`Arca.ControlPlane.owner/1`), and each answer lands in every open
  CYFR whose opening acts, each under its own claims in its own file; in
  a CYFR none acts for it counts for nothing: the rows are the holder's to
  settle. The watch lives across openings and keeps what it knows of each
  CYFR keyed by the CYFR's id, beside the opening it was learnt under:
  each landing names its claims for the opening that acts then, and what
  it held for an ended one is not its own any more. The row an ended opening of this
  CYFR left is a predecessor's like any other: its count and its grace
  stand, so a worker that stays down across a reopening is lapsed when it
  would have been.

  Started by `Cyfr.Application` with no options, the watch reads its
  worker services from `config :cyfr, :locus_runtime_workers` and its bounds from
  the machine's environment, read at boot (`Cyfr.RuntimeConfig.worker_watch_poll_ms/0`,
  `worker_watch_misses/0`). It starts only when
  `config :cyfr, :worker_watch_enabled` is true (the default). Started with
  `:workers`, as a test starts it, the watch polls those endpoints
  whatever the gate says; `:poll_ms`, `:misses`, `:lease_ms`, `:owner`
  (the owner the claim is taken for; by default the activation that acts
  for the CYFR, `Arca.ControlPlane.owner/1`, read as each poll lands) and `:name`
  (an atom, the process's) override the rest.
  """

  use Prima.InstanceParticipant
  use GenServer

  require Logger
  require Prima.TestSeam

  alias Arca.JobClaims
  alias Opus.{Attempt, Lapse, WorkerClient}
  alias Prima.Instance.Wire
  alias Prima.WorkerAPI

  @kind "worker_watch"

  @typedoc """
  The watch's view of one worker service.

    * `boot`, `misses` and `lapsed` are the CLAIM'S, read from its
      `detail`: the boot the watch records (nil before any status was
      heard), the consecutive misses against it, and whether they were
      already lapsed. They are what the threshold is measured on.
    * `attempts` and `unheard` are THIS WATCH'S: the attempts its last
      heard status reported, and how many answers in a row it did not
      hear. `unheard` decides nothing — a watch that holds no claim
      counts its own misses and writes none of them.
    * `claimed` is whether this watch holds the claim.
  """
  @type seen :: %{
          boot: String.t() | nil,
          attempts: [String.t()],
          misses: non_neg_integer(),
          lapsed: boolean(),
          unheard: non_neg_integer(),
          claimed: boolean()
        }

  @doc """
  Start the watch. `opts`: `:workers` (the endpoints to poll; default
  `config :cyfr, :locus_runtime_workers`, and then only when the watch is enabled),
  `:poll_ms` and `:misses` (positive integers that fix the bound, the
  operator's when absent), `:lease_ms`
  (default twice the poll interval), `:owner` (default the open activation,
  read as each poll lands) and `:name` (default
  this module). `{:error, reason}` names the option that refused the
  start.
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
    # The claims this watch holds are given up at a clean stop, so a
    # successor takes them at once rather than waiting out a lease.
    Process.flag(:trap_exit, true)
    send(self(), :poll)

    {:ok, Map.merge(settings, %{cyfrs: %{}, polls: %{}})}
  end

  @impl true
  def handle_info(:poll, state) do
    state = if acting() != [], do: poll(state), else: state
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

  # A clean stop gives up every watch this BEAM holds, so a successor
  # takes it at once instead of waiting a lease out. `detail` is left
  # exactly as it stands, which is what the successor inherits.
  @impl true
  def terminate(_reason, state) do
    for {_id, cyfr} <- state.cyfrs, {id, seen} <- cyfr.seen, seen.claimed do
      with {:ok, %{owner: owner} = claim} <- JobClaims.read(cyfr.instance, @kind, id),
           true <- owner == cyfr.owner do
        JobClaims.release(cyfr.instance, claim)
      end
    end

    :ok
  end

  # The open CYFRs an opening acts for now.
  defp acting do
    Enum.filter(
      Cyfr.Instances.open_instances(),
      &match?({:ok, _activation}, Arca.ControlPlane.owner(&1))
    )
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

  # An answer lands in each CYFR an opening acts for; what the watch knows
  # of a CYFR that is no longer open goes.
  defp landed(state, id, answer) do
    open = acting()
    kept = Map.take(state.cyfrs, Enum.map(open, & &1.id))
    Enum.reduce(open, %{state | cyfrs: kept}, &landed(&2, &1, id, answer))
  end

  # Each landing names the claims it takes and compares for the opening
  # that acts for the CYFR now: the watch lives across openings, and a new
  # one never takes an ended one's claim for its own.
  defp landed(state, instance, id, answer) do
    with {:ok, _acting} <- Arca.ControlPlane.owner(instance),
         {:ok, owner} <- owner(state, instance) do
      cyfr = state |> view(instance) |> named_for(owner)

      cyfr =
        if heard?(answer, id),
          do: heard(cyfr, id, own(elem(answer, 1), instance)),
          else: missed(cyfr, id)

      keep(state, cyfr)
    else
      _none_acts -> state
    end
  end

  # A status names its attempts as the worker was sent them, each naming
  # its CYFR (`Prima.Instance.Wire`): a CYFR hears its own, by their local
  # ids, and none of another's.
  defp own(%{attempts: attempts} = status, %Prima.Instance{id: id}),
    do: %{
      status
      | attempts: for(wire <- attempts, {:ok, {^id, local}} <- [Wire.decode(wire)], do: local)
    }

  # The watch's state as one CYFR's landing reads it: the settings and
  # what it knows of that CYFR, fresh for an opening it has not seen.
  defp view(state, instance) do
    cyfr =
      case Map.fetch(state.cyfrs, instance.id) do
        {:ok, %{instance: known} = cyfr} ->
          if Prima.Instance.same?(known, instance), do: cyfr, else: fresh(state, instance)

        :error ->
          fresh(state, instance)
      end

    Map.merge(state, cyfr)
  end

  defp fresh(state, instance) do
    %{
      instance: instance,
      owner: nil,
      seen: Map.new(state.workers, fn {id, _endpoint} -> {id, unheard()} end)
    }
  end

  defp keep(state, cyfr) do
    known = Map.take(cyfr, [:instance, :owner, :seen])
    %{state | cyfrs: Map.put(state.cyfrs, cyfr.instance.id, known)}
  end

  # A new owner holds none of the claims the last one did.
  defp named_for(%{owner: owner} = state, owner), do: state

  defp named_for(state, owner) do
    seen = Map.new(state.seen, fn {id, seen} -> {id, %{seen | claimed: false}} end)
    %{state | owner: owner, seen: seen}
  end

  defp owner(%{fixed_owner: nil}, instance), do: Arca.ControlPlane.owner(instance)
  defp owner(%{fixed_owner: owner}, _instance), do: {:ok, owner}

  defp heard?({:ok, status}, id), do: WorkerAPI.valid_status?(status) and status.service == id
  defp heard?(_answer, _id), do: false

  # ---------------------------------------------------------------------------
  # A status this BEAM heard
  # ---------------------------------------------------------------------------

  defp heard(state, id, %{boot: boot, attempts: attempts}) do
    state = put_seen(state, id, %{seen(state, id) | unheard: 0})

    with {:ok, now} <- store_now(),
         {:ok, row} <- row(state.instance, id) do
      case take(state, row, id, now) do
        {:ok, claim} -> write_heard(state, id, claim, boot, attempts, now, 1)
        {:busy, claim} -> state |> adopt(id, claim) |> put_attempts(id, attempts)
        _unavailable -> state
      end
    else
      # The store could not answer: nothing is written.
      _unavailable -> state
    end
  end

  # The claim to write this status under: the one this BEAM already
  # holds, or a row that is free — no row, or one whose lease ran out.
  # A live claim of another BEAM is not taken.
  defp take(state, nil, id, _now),
    do: JobClaims.claim(state.instance, @kind, id, state.owner, state.lease_ms)

  defp take(state, %{owner: owner} = row, id, now) do
    cond do
      owner == state.owner and live?(row, now) -> {:ok, row}
      live?(row, now) -> {:busy, row}
      true -> JobClaims.claim(state.instance, @kind, id, state.owner, state.lease_ms)
    end
  end

  # Under the claim, with `retries` attempts left at a lease that ran out
  # between the read and the write (`:lapsed` — nobody took the row, so it
  # is asked for again rather than extended).
  defp write_heard(state, id, claim, boot, attempts, now, retries) do
    recorded = %{detail(claim) | heard_at: DateTime.to_iso8601(now)}

    detail =
      if recorded.boot == nil or recorded.boot == boot,
        do: %{recorded | boot: boot, misses: 0, lapsed: false},
        else: %{recorded | misses: 0}

    case JobClaims.renew(state.instance, claim, state.lease_ms, detail: encode(detail)) do
      {:ok, held} ->
        state
        |> adopt(id, held)
        |> settle_boot(id, held, recorded, boot, attempts)

      :lapsed when retries > 0 ->
        case JobClaims.claim(state.instance, @kind, id, state.owner, state.lease_ms) do
          {:ok, again} -> write_heard(state, id, again, boot, attempts, now, retries - 1)
          {:busy, peer} -> state |> adopt(id, peer) |> put_attempts(id, attempts)
          _unavailable -> state
        end

      # Another BEAM holds the row. Nothing issued under the old claim may land,
      # and asking again would take it from a live holder.
      _taken_or_unavailable ->
        state |> drop(id) |> put_attempts(id, attempts)
    end
  end

  # The status is recorded. What is left is the boot change: a status
  # naming a boot other than the one the claim recorded means the service
  # restarted, and the old boot's running attempts lapse once before the
  # new boot is recorded. A lapse the store refused leaves the old boot
  # recorded, so the next status tries again.
  defp settle_boot(state, id, held, recorded, boot, attempts) do
    replaced? =
      recorded.boot != nil and recorded.boot != boot and
        (recorded.lapsed or
           lapse_boot(
             state,
             id,
             recorded.boot,
             seen(state, id).attempts,
             "was replaced by #{boot}"
           ))

    state =
      with true <- replaced?,
           {:ok, done} <-
             JobClaims.record(
               state.instance,
               held,
               encode(%{recorded | boot: boot, misses: 0, lapsed: false})
             ) do
        adopt(state, id, done)
      else
        _same_unlapsed_or_taken -> state
      end

    put_attempts(state, id, attempts)
  end

  # ---------------------------------------------------------------------------
  # An answer this BEAM did not hear
  # ---------------------------------------------------------------------------

  defp missed(state, id) do
    seen = seen(state, id)
    state = put_seen(state, id, %{seen | unheard: seen.unheard + 1})

    with {:ok, now} <- store_now(),
         {:ok, row} <- row(state.instance, id) do
      count(state, id, row, now)
    else
      _unavailable -> state
    end
  end

  # A miss never takes a live watch, nor one inside its grace: taking one
  # is what a BEAM that CAN hear the worker does, and a BEAM that took
  # the watch on a miss could count against another BEAM that is hearing the
  # worker perfectly well. Nor does it open a watch no status ever opened.
  defp count(state, id, nil, _now), do: drop(state, id)

  defp count(state, id, %{owner: owner} = row, now) do
    cond do
      owner == state.owner and live?(row, now) ->
        bump(state, id, row)

      live?(row, now) ->
        # The watch is another BEAM's, live. Its count is the store's; this
        # BEAM's own unheard answers are its own business.
        adopt(state, id, row)

      # Past the lease, and past a whole further lease of grace. No other BEAM
      # that can hear this worker has taken the row in two poll intervals,
      # so there is none: this BEAM takes the row back, its own or the
      # one an earlier opening of this CYFR left, inherits the count from
      # `detail` and goes on raising it. Without this a worker nobody can
      # reach would never be lapsed.
      past_grace?(row, now, state.lease_ms) ->
        case JobClaims.claim(state.instance, @kind, id, state.owner, state.lease_ms) do
          {:ok, again} -> bump(state, id, again)
          {:busy, peer} -> adopt(state, id, peer)
          _unavailable -> state
        end

      # Past the lease, inside the grace: the count stands still. This is
      # what another BEAM that can hear the worker uses to take the row over and
      # reset it, and it is why a partitioned BEAM cannot reach the
      # threshold.
      true ->
        adopt(state, id, row)
    end
  end

  # One more consecutive miss against the recorded boot, written without
  # renewing: `record/3` lands while the row still names this BEAM at
  # this fence, so the count survives a takeover, and the lease stays
  # where it was, so the watch moves away from a BEAM that misses.
  defp bump(state, id, claim) do
    recorded = detail(claim)
    misses = recorded.misses + 1
    counted = %{recorded | misses: misses}

    case JobClaims.record(state.instance, claim, encode(counted)) do
      {:ok, held} ->
        state = adopt(state, id, held)

        if misses >= state.misses and not recorded.lapsed and is_binary(recorded.boot) do
          lapse_recorded(state, id, held, counted)
        else
          state
        end

      _taken_or_unavailable ->
        drop(state, id)
    end
  end

  defp lapse_recorded(state, id, held, counted) do
    why = "answered no status in #{counted.misses} polls"

    if lapse_boot(state, id, counted.boot, seen(state, id).attempts, why) do
      case JobClaims.record(state.instance, held, encode(%{counted | lapsed: true})) do
        {:ok, done} -> adopt(state, id, done)
        _taken_or_unavailable -> state
      end
    else
      state
    end
  end

  # ---------------------------------------------------------------------------
  # The lapse
  # ---------------------------------------------------------------------------

  # Lapse the CYFR's running attempts of `boot` on the service `id`, and
  # stop the attempt process open for each. Answers whether they were
  # lapsed.
  defp lapse_boot(%{instance: instance}, id, boot, reported, why) do
    case Lapse.boot(instance, id, boot, Enum.uniq(reported ++ open_attempts(instance))) do
      {:ok, lapsed} ->
        holder = %{service_id: id, boot_id: boot, runner: nil}
        Enum.each(lapsed, &Attempt.stop_unclosed(instance, &1.attempt, holder))

        Logger.warning(
          "[Opus.WorkerWatch] #{id}: boot #{boot} #{why}; " <>
            "#{length(lapsed)} running attempt(s) lapsed"
        )

        true

      {:error, :unavailable} ->
        Logger.error(
          "[Opus.WorkerWatch] #{id}: boot #{boot} #{why}; its running attempts " <>
            "could not be lapsed"
        )

        false
    end
  end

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
  # The claim row
  # ---------------------------------------------------------------------------

  defp row(instance, id) do
    case JobClaims.read(instance, @kind, id) do
      {:ok, claim} -> {:ok, claim}
      {:error, :not_found} -> {:ok, nil}
      # Closed since its owner was read: nothing is written for it.
      {:error, :instance_closed} -> :unavailable
      {:error, :database_error} -> :unavailable
    end
  end

  # The store's clock, which decides whose lease stands. A store that
  # cannot answer it stops this tick: a lease decision taken on a clock
  # that could not be read is the one thing that must not happen quietly.
  defp store_now do
    {:ok, Arca.ServerMetaStorage.now!()}
  rescue
    _exception -> :unavailable
  catch
    :exit, _reason -> :unavailable
  end

  defp live?(%{lease_until: until}, now), do: DateTime.compare(until, now) == :gt

  defp past_grace?(%{lease_until: until}, now, lease_ms),
    do: DateTime.compare(now, DateTime.add(until, lease_ms, :millisecond)) == :gt

  defp detail(%{detail: nil}), do: recorded()

  defp detail(%{detail: json}) do
    case Jason.decode(json) do
      {:ok, %{"misses" => misses} = map} when is_integer(misses) and misses >= 0 ->
        %{
          boot: boot_of(map),
          misses: misses,
          lapsed: Map.get(map, "lapsed") == true,
          heard_at: Map.get(map, "heard_at")
        }

      _other ->
        recorded()
    end
  end

  defp boot_of(%{"boot" => boot}) when is_binary(boot), do: boot
  defp boot_of(_map), do: nil

  defp recorded, do: %{boot: nil, misses: 0, lapsed: false, heard_at: nil}

  # `heard_at` is evidence for whoever reads the row — an operator, or a
  # successor deciding how old the count it inherited is. Nothing compares
  # it, so it is not a lease decision and carries no clock rule of its own.
  defp encode(%{boot: boot, misses: misses, lapsed: lapsed, heard_at: heard_at}) do
    Jason.encode!(%{
      "boot" => boot,
      "misses" => misses,
      "lapsed" => lapsed,
      "heard_at" => heard_at
    })
  end

  # ---------------------------------------------------------------------------
  # This BEAM's view
  # ---------------------------------------------------------------------------

  defp seen(state, id), do: Map.fetch!(state.seen, id)

  defp put_seen(state, id, seen), do: %{state | seen: Map.put(state.seen, id, seen)}

  defp put_attempts(state, id, attempts),
    do: put_seen(state, id, %{seen(state, id) | attempts: attempts})

  # The store's record of this service, as the row reads now.
  defp adopt(state, id, claim) do
    recorded = detail(claim)

    put_seen(state, id, %{
      seen(state, id)
      | boot: recorded.boot,
        misses: recorded.misses,
        lapsed: recorded.lapsed,
        claimed: claim.owner == state.owner
    })
  end

  # This BEAM holds no claim, and knows nothing of the store's record.
  defp drop(state, id), do: put_seen(state, id, %{seen(state, id) | claimed: false})

  defp unheard,
    do: %{boot: nil, attempts: [], misses: 0, lapsed: false, unheard: 0, claimed: false}

  # ---------------------------------------------------------------------------
  # Settings
  # ---------------------------------------------------------------------------

  defp enabled? do
    Prima.TestSeam.value(true, fn -> Application.get_env(:cyfr, :worker_watch_enabled, true) end)
  end

  defp settings(opts) do
    fixed = Keyword.take(opts, [:poll_ms, :misses, :lease_ms])

    with {:ok, name} <- name(Keyword.fetch!(opts, :name)),
         :ok <- fixed(fixed),
         {:ok, workers} <-
           workers(
             Keyword.get_lazy(opts, :workers, fn ->
               Application.get_env(:cyfr, :locus_runtime_workers, [])
             end)
           ) do
      {:ok,
       bounded(fixed, %{
         name: name,
         fixed_owner: Keyword.get(opts, :owner),
         workers: workers
       })}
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
  # caller fixed, else the operator's, which the boot read. The lease is
  # twice the poll interval unless fixed, so a BEAM that hears the worker
  # renews with a whole poll of headroom and a BEAM that stops hearing
  # loses the watch after two polls at the most. See the module doc.
  defp bounded(fixed, state) do
    poll_ms = Keyword.get_lazy(fixed, :poll_ms, &Cyfr.RuntimeConfig.worker_watch_poll_ms/0)
    misses = Keyword.get_lazy(fixed, :misses, &Cyfr.RuntimeConfig.worker_watch_misses/0)
    lease_ms = Keyword.get(fixed, :lease_ms, poll_ms * 2)
    Map.merge(state, %{poll_ms: poll_ms, misses: misses, lease_ms: lease_ms})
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
