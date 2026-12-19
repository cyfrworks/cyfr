# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Memory do
  @moduledoc """
  Who used what: CYFR's record of the memory and processor time each
  person's work used on each machine, asked of every Locus endpoint it
  reaches, and its one read (`read/2`).

  ## The endpoints

  Each worker service of `config :cyfr, :locus_runtime_workers`, under
  its service id; the builds service, under `builds`, when this CYFR has
  one; and the backends service its programs box speaks to, under
  `Opus.Programs.local/0`, when it has one. Each
  answers its own role's report over the pool wire (`Prima.LocusPool`),
  under a key of its own: `Opus.WorkerClient.pool/2`,
  `Compendium.builds_pool/1` and `Opus.Programs.Box.pool/3`. A failed ask
  is asked again at the next poll; an endpoint that starts failing is
  logged once, by its name and reason alone: no key, header or answer
  reaches a log.

  ## The poller

  Every `Prima.LocusPool.poll_ms/0` the server polls each open CYFR whose
  opening acts (`Arca.ControlPlane.owner/1`) and holds that CYFR's
  `memory` claim (`Arca.JobClaims`), leased for three polls, and stores
  what it hears in that CYFR's file. An endpoint's report is the whole
  machine's whichever CYFR asks, so one poll asks each endpoint once
  after each rev its CYFRs ask after, failed or not, and every CYFR whose
  cursor is at that rev reads that answer: on a machine of many CYFRs at
  one cursor, one ask of each endpoint a poll. Each CYFR's poll runs under
  a ticket of its opening (`Cyfr.Instances.Gate.held/2`), and its asks
  inside it: refused, while the CYFR closes or once it has, the CYFR is
  not polled and asks nothing, so nothing is stored after its close's
  final read. It
  asks after the rev the endpoint's row last stored and pages by rev, at
  most `Prima.LocusPool.max_counters/0` counters of one endpoint in one
  poll, and stores each page under the claim and its slot
  (`Arca.MemoryRecord.store/8`): a lost claim or slot stores and advances
  nothing, and the poll stops there. A page of another boot asked with an
  old cursor stores nothing and starts the endpoint's boot again from 0.
  A counter of a day outside the `memory_retention_days` setting's window
  (before its first day, or after tomorrow) is dropped, and so is one
  whose athanor names another CYFR (`Prima.Instance.Wire`): each CYFR's
  file keeps its own counters, by their local athanor, at its own cursor.
  Each poll first
  forgets the endpoints it no longer asks (`Arca.MemoryRecord.forget/4`),
  so one taken out of the configuration is no machine of the read.

  ## The final read

  `read_now/2` is a CYFR's close's last read of its use, made once the
  backends service has confirmed closed every session the CYFR's owners
  were given (`Opus.Programs.drain/2`). The poller makes it between its
  polls, under the same claim and slot: every endpoint's report is read
  from the CYFR's cursor to its end, held in hand, then stored in one
  transaction (`Arca.MemoryRecord.store_all/5`), so either every endpoint's
  cursor moves to its report's end or none moves. A report it cannot read
  to its end (an ask that fails, or one still running on past the poll's
  page bound) answers an error and stores nothing, and the close fails.
  A counter the keeper evicted at its capacity before the read is not in
  the report, and the read succeeds without it.

  Before a page is stored the names of its programs and terminals are
  read from their rows, each in its own athanor's scope
  (`Arca.ProgramStorage.list/1` under `Prima.Actor.in_athanor/2`): a
  row's name, and whether a person reads it as a program, the browser
  (`Opus.Programs.Definition.browser?/1`) or a tool. A counter whose row
  is gone keeps what was read of it before.

  ## The read

  `read(ctx, :mine)` is the person's, for a context scoped to their
  athanor alone: their own athanor's holders and days, and every other
  person's current use on each machine only as one sum, `others`.
  `read(ctx, :everyone)` is the platform administrator's, for a person's
  own context, never a key's, their standing read again from their row
  (`Sanctum.Tenancy.revalidate/1`): every person's holders and days, each
  by the athanor's owner, kind and program name, never a thread or
  content, and `others` 0. These two are the widening across athanors
  ARCHITECTURE.md §5.1 names beside a share. A machine is the endpoints
  that answered within `Prima.LocusPool.fresh_ms/0` on one keeper boot, named by its
  worker service's id, else by the backends service's name, else
  `builds`; that boot's holders are what it holds now, by person, kind and
  subject, never by size. An endpoint that
  has not answered within it holds nothing now and joins no machine: the
  read names it under `unanswered` with when it last answered, and a
  machine's `others` is then the others' use at the services that did
  answer. A machine's wall is its keeper's (`Prima.LocusPool.t:wall/0`),
  and `programs_wall` is the one of the machine the programs service
  (`Opus.Programs.local/0`) answered for within the bound: the record's
  alone, which only the keeper's report writes, never a setting. While
  that service has not answered within it, or ever, the wall is
  `:unknown`, whatever it last said: its keeper may since have started
  without one. With no programs service on this boot it is nil. A person's
  computer, their VM where the machine gives each person one, is a holder
  of kind `:computer` with no name: what it holds beyond its programs'
  own use (`Prima.LocusPool.counter_kinds/0`). A counter of
  no athanor (the warm floor's fresh runners) was never stored, so a
  machine's holders need not add up to its `used`. A day is a UTC day,
  counted at the keeper.
  """

  use Prima.InstanceParticipant
  use GenServer

  require Logger
  require Prima.TestSeam

  alias Arca.{JobClaims, MemoryRecord}
  alias Prima.Instance.Wire

  @kind "memory"
  @lease_ms Prima.LocusPool.fresh_ms()
  # This tick's answers, by endpoint and the rev asked after (`tick/1`).
  @asked {__MODULE__, :asked}

  # The close's whole wait for its final read (`flush/1`): the backends
  # service's confirmed closes, then the read.
  @final_read_ms 60_000
  @kinds %{
    "run" => :run,
    "build" => :build,
    "program" => :program,
    "terminal" => :terminal,
    "browser" => :browser,
    "tool" => :tool,
    "computer" => :computer
  }

  @typedoc "One endpoint: its name, its service and how it is asked for a page."
  @type endpoint :: %{
          name: String.t(),
          service: Prima.LocusPool.service(),
          ask: (non_neg_integer() -> {:ok, Prima.LocusPool.report()} | {:error, term()})
        }

  @typedoc "Whose a holder or a day is: the athanor and the name its person goes by here."
  @type person :: %{athanor: String.t(), name: String.t() | nil}

  @typedoc "What a person reads a holder as."
  @type kind :: :run | :build | :program | :terminal | :browser | :tool | :computer

  @type holder :: %{
          person: person(),
          kind: kind(),
          name: String.t() | nil,
          bytes: non_neg_integer()
        }

  @type machine :: %{
          machine: String.t(),
          boot: String.t(),
          budget: non_neg_integer(),
          work: non_neg_integer(),
          floor: non_neg_integer(),
          used: non_neg_integer(),
          others: non_neg_integer(),
          heard_at: DateTime.t(),
          holders: [holder()]
        }

  @typedoc "An endpoint that has not answered within `Prima.LocusPool.fresh_ms/0`, and when it last did."
  @type unanswered :: %{endpoint: String.t(), heard_at: DateTime.t()}

  @typedoc """
  What `read/2` answers: the machines, the days, the endpoints that have
  not answered, and the wall of the machine the programs run on.
  """
  @type read :: %{
          machines: [machine()],
          days: [day()],
          unanswered: [unanswered()],
          programs_wall: Prima.LocusPool.wall() | :unknown | nil
        }

  @type day :: %{
          day: Date.t(),
          person: person(),
          kind: kind(),
          name: String.t() | nil,
          mib_ms: non_neg_integer(),
          measured_ms: non_neg_integer(),
          cpu_ms: non_neg_integer(),
          peak_bytes: non_neg_integer(),
          ended: %{cap: non_neg_integer(), machine: non_neg_integer(), either: non_neg_integer()}
        }

  @doc """
  The record as `ctx` may read it: `:mine`, the person's own with
  everyone else's as one sum, or `:everyone`, the platform
  administrator's. `machines` are the endpoints that answered within
  `Prima.LocusPool.fresh_ms/0`, joined by keeper boot; `unanswered` the others, each by
  its name and when it last answered, holding nothing now; `programs_wall`
  the wall of the machine people's programs run on (below).

  `:mine` reads only a context scoped to one athanor, and only that
  athanor's rows: any other is `{:error, :forbidden}`. `:everyone` reads
  only a person's own context, never one bound to a key, and reads the
  person's standing from their row at the call
  (`Sanctum.Tenancy.revalidate/1`): `{:error, :forbidden}` for anyone not
  the platform administrator, `{:error, :unavailable}` when the store
  cannot say.
  """
  @spec read(Sanctum.Context.t(), :mine | :everyone) :: {:ok, read()} | {:error, term()}
  def read(%Sanctum.Context{scope: :athanor, athanor_id: athanor_id} = ctx, :mine)
      when is_binary(athanor_id) and athanor_id != "" do
    actor = Prima.Actor.in_athanor(ctx.instance, athanor_id)

    with {:ok, endpoints} <- MemoryRecord.endpoints(actor, Prima.LocusPool.fresh_ms()),
         {:ok, counters} <- MemoryRecord.counters(actor),
         {:ok, others} <- MemoryRecord.others_bytes(actor) do
      {:ok, shape(ctx.instance, endpoints, counters, others)}
    end
  end

  def read(%Sanctum.Context{}, :mine), do: {:error, :forbidden}

  def read(%Sanctum.Context{user_id: user_id} = ctx, :everyone)
      when is_binary(user_id) and user_id != "" do
    with false <- Sanctum.Context.key_bound?(ctx),
         {:ok, %Sanctum.Context{platform_admin: true}} <- Sanctum.Tenancy.revalidate(ctx) do
      system = Prima.Actor.system(ctx.instance)

      with {:ok, endpoints} <- MemoryRecord.endpoints(system, Prima.LocusPool.fresh_ms()),
           {:ok, counters} <- MemoryRecord.counters(system) do
        {:ok, shape(ctx.instance, endpoints, counters, %{})}
      end
    else
      {:error, :unavailable} -> {:error, :unavailable}
      _not_the_administrator -> {:error, :forbidden}
    end
  end

  def read(%Sanctum.Context{}, :everyone), do: {:error, :forbidden}

  # ---------------------------------------------------------------------------
  # The read's shape
  # ---------------------------------------------------------------------------

  defp shape(instance, endpoints, counters, others) do
    people = people(instance, counters)
    # Whether each answered is the store's judgement, on its own clock.
    {answering, silent} = Enum.split_with(endpoints, & &1.answering)

    %{
      machines: machines(answering, counters, others, people),
      days: days(counters, people),
      unanswered: for(e <- silent, do: %{endpoint: e.endpoint, heard_at: e.heard_at}),
      programs_wall: programs_wall(answering, silent)
    }
  end

  # The wall of the machine the programs run on, as its keeper's last
  # answer within the bound said it; `:unknown` while the programs service
  # has not answered within it, and nil where this boot has none.
  defp programs_wall(answering, silent) do
    local = Opus.Programs.local()

    cond do
      programs = Enum.find(answering, &(&1.endpoint == local)) -> programs.wall
      Enum.any?(silent, &(&1.endpoint == local)) or Opus.Programs.running?() -> :unknown
      true -> nil
    end
  end

  defp people(instance, counters) do
    ids = counters |> Enum.map(& &1.athanor_id) |> Enum.uniq()

    # A record holds a handful of people; each athanor is read once.
    Map.new(ids, fn id ->
      name =
        case Sanctum.Tenancy.Athanors.get(instance, id) do
          {:ok, athanor} -> Map.get(athanor, :slug)
          {:error, _reason} -> nil
        end

      {id, %{athanor: id, name: name}}
    end)
  end

  # The answering endpoints of one keeper boot are one machine.
  defp machines(endpoints, counters, others, people) do
    endpoints
    |> Enum.group_by(& &1.boot)
    |> Enum.map(fn {boot, group} ->
      names = Enum.map(group, & &1.endpoint)
      latest = Enum.max_by(group, & &1.heard_at, DateTime)

      %{
        machine: machine_name(names),
        boot: boot,
        budget: latest.budget,
        work: latest.work,
        floor: latest.floor,
        used: latest.used,
        others: names |> Enum.map(&Map.get(others, &1, 0)) |> Enum.sum(),
        heard_at: latest.heard_at,
        holders: holders(counters, names, boot, people)
      }
    end)
    |> Enum.sort_by(& &1.machine)
  end

  defp machine_name(names) do
    Enum.find(names, &(&1 not in [Opus.Programs.local(), Prima.LocusPool.builds_endpoint()])) ||
      Enum.find(names, &(&1 == Opus.Programs.local())) || Prima.LocusPool.builds_endpoint()
  end

  # A machine's holders by person, kind and subject, then the counter's own
  # kind, endpoint and day, never by size: no two counters of one boot tie,
  # so a page that orders them keeps their places whatever the database's
  # order or their sizes.
  defp holders(counters, names, boot, people) do
    counters
    |> Enum.filter(&(&1.endpoint in names and &1.boot == boot and &1.bytes > 0))
    |> Enum.sort_by(
      &{&1.athanor_id, &1.shown, &1.subject || "", &1.kind, &1.endpoint, Date.to_erl(&1.day)}
    )
    |> Enum.map(fn c ->
      %{
        person: Map.fetch!(people, c.athanor_id),
        kind: Map.fetch!(@kinds, c.shown),
        name: c.name,
        bytes: c.bytes
      }
    end)
  end

  # A day's counters of one person, kind and subject, across machines and
  # boots, as one: what they used, were measured and ran summed, the most
  # any one held, and the kills for memory by cause.
  defp days(counters, people) do
    counters
    |> Enum.group_by(&{&1.day, &1.athanor_id, &1.shown, &1.subject})
    |> Enum.map(fn {{day, athanor, shown, _subject}, group} ->
      %{
        day: day,
        person: Map.fetch!(people, athanor),
        kind: Map.fetch!(@kinds, shown),
        name: Enum.find_value(Enum.sort_by(group, & &1.rev, :desc), & &1.name),
        mib_ms: sum(group, :mib_ms),
        measured_ms: sum(group, :measured_ms),
        cpu_ms: sum(group, :cpu_ms),
        peak_bytes: group |> Enum.map(& &1.peak_bytes) |> Enum.max(),
        ended: %{
          cap: sum(group, :cap),
          machine: sum(group, :machine),
          either: sum(group, :either)
        }
      }
    end)
    |> Enum.sort_by(
      &{Date.to_gregorian_days(&1.day) * -1, &1.person.athanor, &1.kind, &1.name || ""}
    )
  end

  defp sum(group, field), do: group |> Enum.map(&Map.fetch!(&1, field)) |> Enum.sum()

  # ---------------------------------------------------------------------------
  # The poller
  # ---------------------------------------------------------------------------

  @doc """
  The final read of `instance` (see the moduledoc): `:ok` once every
  endpoint's report was read from its cursor to its end and stored whole.
  `{:error, reason}`: `{:unasked, endpoint, why}` for an ask that failed,
  `{:unfinished, endpoint}` for a report still running on past the page
  bound, or why the claim, the slot or the store refused, each having
  stored nothing; `:unanswered` when the poller is gone, or has not
  answered within `deadline_ms` milliseconds. With no poller on a boot
  whose record is off there is nothing to read, and the answer is `:ok`.
  The poller makes the read after a poll in progress, its asks each
  bounded by `Prima.LocusPool.ask_ms/0`.

  A read the deadline passed is not stopped: the poller makes it to its
  end and stores every report whole or none, as any read, under the
  claim and slot of the opening that still acts, and its answer goes to
  no one. Its caller's close has failed and the opening serves on, so
  the stored cursors are that opening's own, and the next poll reads on
  from them.
  """
  @spec read_now(Prima.Instance.t(), timeout()) :: :ok | {:error, term()}
  def read_now(%Prima.Instance{} = instance, deadline_ms)
      when is_integer(deadline_ms) and deadline_ms >= 0 do
    case GenServer.whereis(__MODULE__) do
      nil -> if enabled?(), do: {:error, :unanswered}, else: :ok
      poller -> GenServer.call(poller, {:read_now, instance}, deadline_ms)
    end
  catch
    :exit, _gone_or_late -> {:error, :unanswered}
  end

  @doc """
  The close's final usage read of `instance` (the moduledoc's "The final
  read"), within one budget of #{@final_read_ms} ms: every owner of the
  CYFR let go and each of its sessions confirmed closed by the backends
  service (`Opus.Programs.drain/2`), then `read_now/2` with what is left.
  `:ok`, or the first error: the drain's `{:error, :unanswered}`, which
  starts no read, or the read's, which stored nothing. Either fails the
  close's first phase, and the CYFR serves on.
  """
  @impl Prima.InstanceParticipant
  def flush(%Prima.Instance{} = instance) do
    began = System.monotonic_time(:millisecond)

    with :ok <- Opus.Programs.drain(instance, @final_read_ms) do
      case @final_read_ms - (System.monotonic_time(:millisecond) - began) do
        left when left > 0 -> read_now(instance, left)
        _spent -> {:error, :unanswered}
      end
    end
  end

  @doc """
  Start the poller. `opts`: `:programs` (`Opus.Programs.start_link/1`'s
  options, whose local box's URL and key it asks), `:endpoints` (the endpoints a test asks instead of the
  configured ones), `:owner` (the claim's owner; by default the activation
  that acts for each CYFR, `Arca.ControlPlane.owner/1`, read at each poll)
  and `:name`. It
  starts only when `:memory_enabled` (default true) or `:endpoints` is
  given.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    # Timer-driven writes from a permanent process poison the test
    # sandbox; a test starts the poller with the endpoints it serves.
    if Keyword.has_key?(opts, :endpoints) or enabled?() do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @doc """
  One poll of `instance`, as the poller makes it, under `claim` and the
  BEAM's `slot`: the endpoints it no longer asks forgotten, then every endpoint
  asked and its pages stored until its last, or until the claim or slot
  is lost. Answers each endpoint's outcome by name: the `after` it
  reached, or why it stopped.
  """
  @spec poll(Prima.Instance.t(), [endpoint()], JobClaims.held(), map() | :none) ::
          %{String.t() => term()}
  def poll(%Prima.Instance{} = instance, endpoints, %{} = claim, slot) when is_list(endpoints) do
    case MemoryRecord.forget(instance, claim, slot, Enum.map(endpoints, & &1.name)) do
      {:ok, _forgotten} ->
        keep_days = retention_days(instance)

        Enum.reduce_while(endpoints, %{}, fn endpoint, acc ->
          case poll_endpoint(instance, endpoint, claim, slot, keep_days) do
            {:lost, why} -> {:halt, Map.put(acc, endpoint.name, {:lost, why})}
            outcome -> {:cont, Map.put(acc, endpoint.name, outcome)}
          end
        end)

      lost ->
        Map.new(endpoints, &{&1.name, lost_as(lost)})
    end
  end

  defp lost_as(lost) when lost in [:taken, :lapsed], do: {:lost, lost}
  defp lost_as({:error, :not_owner}), do: {:lost, :not_owner}
  defp lost_as({:error, reason}), do: {:unstored, reason}

  defp retention_days(instance) do
    {:ok, days} = Arca.PlatformSettings.effective(instance, "memory_retention_days")
    days
  end

  @doc """
  The endpoints the poller asks, from the configuration: each worker
  service of `config :cyfr, :locus_runtime_workers` under its id; the
  builds service under `builds` when this CYFR has one
  (`Cyfr.RuntimeConfig.locus_builds_url/0` and `locus_builds_key/0`); and
  the backends service `programs` names (`Opus.Programs.start_link/1`'s
  options) under `Opus.Programs.local/0`.
  """
  @spec endpoints(keyword()) :: [endpoint()]
  def endpoints(programs) when is_list(programs) do
    workers =
      for %{id: id, url: url} = worker <- Application.get_env(:cyfr, :locus_runtime_workers, []),
          is_binary(id) and is_binary(url) do
        %{name: id, service: :runtime, ask: &Opus.WorkerClient.pool(worker, &1)}
      end

    workers ++ builds() ++ backends(programs)
  end

  defp builds do
    if Cyfr.RuntimeConfig.locus_builds_url() && Cyfr.RuntimeConfig.locus_builds_key(),
      do: [
        %{
          name: Prima.LocusPool.builds_endpoint(),
          service: :builds,
          ask: &Compendium.builds_pool/1
        }
      ],
      else: []
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    send(self(), :poll)

    {:ok,
     %{
       endpoints:
         Keyword.get_lazy(opts, :endpoints, fn -> endpoints(Keyword.get(opts, :programs, [])) end),
       owner: Keyword.get(opts, :owner),
       # Each open CYFR's claim, by its id, as the last tick held it.
       claims: %{},
       failing: %{}
     }}
  end

  @impl true
  def handle_call({:read_now, instance}, _from, state),
    do: {:reply, read_to_end(state, instance), state}

  @impl true
  def handle_info(:poll, state) do
    state = tick(state)
    Process.send_after(self(), :poll, Prima.LocusPool.poll_ms())
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # A clean stop gives the claim up, so a successor takes it at once. A
  # stop while an ask is open waits for it no longer than the supervisor's
  # bound: past it the poller is killed without this, and its opening's end,
  # which follows, deletes the claim. The give-back takes no ticket, which the
  # server's stop, having turned every gate closing, would refuse: the tree
  # stops the poller before any opening, so each CYFR's file is still open.
  # A CYFR whose close has committed deleted the claim with its others
  # (`Arca.JobClaims.close/1`), and the give-back finds none.
  @impl true
  def terminate(_reason, %{claims: claims}) do
    Enum.each(claims, fn {_id, {instance, claim}} -> _ = JobClaims.release(instance, claim) end)
    :ok
  end

  # One poll of each open CYFR, under its own claim and slot; a CYFR no
  # opening acts for holds no claim of this poller's. An endpoint's report
  # is the whole machine's, the same whichever CYFR asks after a rev, so
  # one tick asks each endpoint once for each rev its CYFRs ask after and
  # hands every one of them that answer, each CYFR then keeping its own
  # counters of it (`own/2`). The asks are made inside a CYFR's poll, under
  # its ticket: a CYFR that is closing or closed asks nothing.
  defp tick(state) do
    endpoints = Enum.map(state.endpoints, &asked_once/1)

    state =
      Enum.reduce(
        Cyfr.Instances.open_instances(),
        %{state | claims: %{}},
        &tick(&2, &1, endpoints)
      )

    _asked = Process.delete(@asked)
    state
  end

  defp tick(state, instance, endpoints) do
    case Cyfr.Instances.Gate.held(instance, fn -> polled(state, instance, endpoints) end) do
      {:ok, state} -> state
      {:error, _closing_or_closed} -> state
    end
  end

  # The endpoint asked through this tick's answers: an answer after a rev
  # the tick already asked, failed or not, is the one it got then.
  defp asked_once(%{name: name, ask: ask} = endpoint) do
    %{
      endpoint
      | ask: fn after_rev ->
          asked = Process.get(@asked, %{})

          case Map.fetch(asked, {name, after_rev}) do
            {:ok, answer} ->
              answer

            :error ->
              answer = ask.(after_rev)
              Process.put(@asked, Map.put(asked, {name, after_rev}, answer))
              answer
          end
        end
    }
  end

  defp polled(state, instance, endpoints) do
    with {:ok, claim, slot} <- held(state, instance) do
      outcomes = poll(instance, endpoints, claim, slot)

      %{
        state
        | claims: Map.put(state.claims, instance.id, {instance, claim}),
          failing: failing(outcomes, state.failing)
      }
    else
      _not_held -> state
    end
  end

  # The CYFR's claim and the BEAM's slot, while its opening acts.
  defp held(state, instance) do
    with {:ok, _acting} <- Arca.ControlPlane.owner(instance),
         {:ok, owner} <- owner(state, instance),
         {:ok, claim} <- claim(instance, owner),
         {:ok, slot} <- Arca.ControlPlane.member_slot(instance),
         do: {:ok, claim, slot}
  end

  # An endpoint that stops answering is logged once, by its name and the
  # reason alone, and again only when the reason changes after it answered
  # or failed otherwise: a service that is down is asked every poll.
  defp failing(outcomes, before) do
    for {name, {:unasked, reason}} <- outcomes, into: %{} do
      if Map.get(before, name) != reason do
        Logger.warning(
          "[Opus.Memory] #{name} did not report who used what: " <>
            Prima.LoggerContext.shape(reason)
        )
      end

      {name, reason}
    end
  end

  # The claim's owner: a test's own, or the open activation, read at each
  # poll since the poller lives across openings.
  defp owner(%{owner: nil}, instance), do: Arca.ControlPlane.owner(instance)
  defp owner(%{owner: owner}, _instance), do: {:ok, owner}

  # The claim, its lease moved three polls on: a live claim of this owner
  # answers itself unchanged, so it is renewed here.
  defp claim(instance, owner) do
    with {:ok, claim} <-
           JobClaims.claim(instance, @kind, JobClaims.instance_key(), owner, @lease_ms) do
      JobClaims.renew(instance, claim, @lease_ms)
    end
  end

  defp poll_endpoint(instance, endpoint, claim, slot, keep_days) do
    {_boot, after_rev} = stored_cursor(instance, endpoint.name)

    page(
      %{instance: instance, endpoint: endpoint, claim: claim, slot: slot, keep_days: keep_days},
      after_rev,
      pages()
    )
  end

  # The most pages of one endpoint one poll, or the final read, asks for.
  defp pages, do: div(Prima.LocusPool.max_counters(), Prima.LocusPool.report_counters())

  defp page(_poll, after_rev, 0), do: {:ok, after_rev}

  defp page(poll, after_rev, pages) do
    with {:ok, report} <- ask(poll.endpoint, after_rev),
         {:ok, stored} <- store(poll, after_rev, report) do
      case stored do
        %{boot: :new} -> page(poll, 0, pages - 1)
        %{after: next} when report.next != nil -> page(poll, next, pages - 1)
        %{after: next} -> {:ok, next}
      end
    end
  end

  defp ask(endpoint, after_rev) do
    case endpoint.ask.(after_rev) do
      {:ok, report} -> {:ok, report}
      {:error, reason} -> {:unasked, reason}
    end
  end

  defp store(poll, after_rev, report) do
    %{instance: instance, endpoint: endpoint, claim: claim, slot: slot, keep_days: keep_days} =
      poll

    report = own(report, instance)

    case MemoryRecord.store(
           instance,
           claim,
           slot,
           endpoint.name,
           after_rev,
           report,
           names(instance, report),
           keep_days
         ) do
      {:ok, stored} -> {:ok, stored}
      lost when lost in [:taken, :lapsed] -> {:lost, lost}
      {:error, :not_owner} -> {:lost, :not_owner}
      {:error, reason} -> {:unstored, reason}
    end
  end

  # A report names each counter's athanor as the worker was sent it
  # (`Prima.Instance.Wire`). This CYFR's file keeps its own counters, by
  # their local athanor; another CYFR's is left with none, which the store
  # drops while its rev still moves this file's cursor past it.
  defp own(report, %Prima.Instance{id: id}) do
    counters =
      Enum.map(report.counters, fn counter ->
        case Wire.decode(counter.athanor) do
          {:ok, {^id, athanor}} -> %{counter | athanor: athanor}
          _another -> %{counter | athanor: nil}
        end
      end)

    %{report | counters: counters}
  end

  # The boot and rev the endpoint's row last stored; none, read from 0.
  defp stored_cursor(instance, name) do
    with {:ok, rows} <-
           MemoryRecord.endpoints(Prima.Actor.system(instance), Prima.LocusPool.fresh_ms()),
         %{boot: boot, after: after_rev} <- Enum.find(rows, &(&1.endpoint == name)) do
      {boot, after_rev}
    else
      _none -> {nil, 0}
    end
  end

  # ---------------------------------------------------------------------------
  # The final read
  # ---------------------------------------------------------------------------

  defp read_to_end(state, instance) do
    with {:ok, claim, slot} <- held(state, instance),
         keep_days = retention_days(instance),
         {:ok, pages} <- read_all(instance, state.endpoints),
         {:ok, _afters} <- MemoryRecord.store_all(instance, claim, slot, pages, keep_days) do
      :ok
    else
      :none -> {:error, :control_plane_lost}
      {:busy, _claim} -> {:error, :claimed_elsewhere}
      lost when lost in [:taken, :lapsed] -> {:error, lost}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_all(instance, endpoints) do
    Enum.reduce_while(endpoints, {:ok, []}, fn endpoint, {:ok, read} ->
      cursor = stored_cursor(instance, endpoint.name)

      case read_endpoint(instance, endpoint, cursor, pages(), []) do
        {:ok, pages} -> {:cont, {:ok, read ++ pages}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # Each page as the store will take it after the one before, so the
  # next ask is the one the store's cursor will then name: a page of
  # another boot asked after a rev of the old one starts that boot again
  # from 0 (`Arca.MemoryRecord`, "Storing a page").
  defp read_endpoint(_instance, endpoint, _cursor, 0, _read),
    do: {:error, {:unfinished, endpoint.name}}

  defp read_endpoint(instance, endpoint, {boot, after_rev}, left, read) do
    case endpoint.ask.(after_rev) do
      {:ok, report} ->
        report = own(report, instance)
        read = [{endpoint.name, after_rev, report, names(instance, report)} | read]
        last = report.counters |> Enum.map(& &1.rev) |> Enum.max(fn -> after_rev end)

        cond do
          after_rev != 0 and report.boot != boot ->
            read_endpoint(instance, endpoint, {report.boot, 0}, left - 1, read)

          report.next != nil ->
            read_endpoint(instance, endpoint, {report.boot, last}, left - 1, read)

          true ->
            {:ok, Enum.reverse(read)}
        end

      {:error, reason} ->
        {:error, {:unasked, endpoint.name, reason}}
    end
  end

  # The names of the page's programs and terminals, each read from its
  # row in its own athanor's scope.
  defp names(instance, report) do
    report.counters
    |> Enum.filter(
      &(&1.kind in ~w(program terminal) and is_binary(&1.athanor) and is_binary(&1.subject))
    )
    |> Enum.group_by(& &1.athanor, & &1.subject)
    |> Enum.flat_map(fn {athanor, subjects} ->
      case Arca.ProgramStorage.list(Prima.Actor.in_athanor(instance, athanor)) do
        {:ok, rows} ->
          for row <- rows, row.id in subjects do
            {{athanor, row.id}, %{name: row.name, shown: shown(row)}}
          end

        {:error, _reason} ->
          []
      end
    end)
    |> Map.new()
  end

  defp shown(row) do
    cond do
      Opus.Programs.Definition.browser?(row) -> "browser"
      row.talk == "mcp" -> "tool"
      true -> "program"
    end
  end

  defp backends(programs) do
    url = Keyword.get(programs, :url)
    root = Keyword.get(programs, :root)

    if is_binary(url) and url != "" and is_binary(root) and byte_size(root) == 32,
      do: [
        %{
          name: Opus.Programs.local(),
          service: :backends,
          ask: &Opus.Programs.Box.pool(url, root, &1)
        }
      ],
      else: []
  end

  defp enabled? do
    Prima.TestSeam.value(true, fn -> Application.get_env(:cyfr, :memory_enabled, true) end)
  end
end
