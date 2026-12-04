# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Index do
  @moduledoc """
  The CYFRs this machine hosts: `index.db` in the host's state, through
  `Enterprise.Hosting.Repo`, written by this one process and read by any
  process from two ETS tables it owns, so a read never calls it.

  ## The file

  Table `cyfrs` holds a row a CYFR (`Enterprise.Hosting.Row`); table
  `addresses` the routing key of each row's address
  (`Cyfr.Instances.Route.routing_host/1` of its host, no port), as its
  primary key, so two addresses that reduce to one host are never both
  held, ports apart or not. An address goes with its row.

  At its start the index runs its one migration, subscribes to the host
  topic `Cyfr.Bus.instances/0`, then loads every row into its tables:
  an event published while the rows load waits in its mailbox and is
  applied to the loaded rows. `ready?/0` answers once they are loaded.

  ## States and transitions

  `:creating`, `:open`, `:closing`, `:closed`, `:failed`, `:removing`.
  A caller asks for a transition (`transition/3`) along one of the edges
  of `@asked`; the index makes the edges of `@heard` itself from the
  instances topic. Any other pair is refused `{:not_allowed, from, to}`,
  the row unchanged, and an event never moves a row out of `:removing`,
  `:creating` or `:failed`. An edge may force a change over the caller's:
  reaching `:closed` or `:open` from `:creating` or `:removing` clears
  the operation.

  An operation is persisted before anything is touched:
  `insert_creating/3` and `transition(id, :removing, operation: manifest)`
  each write the state with its manifest in one transaction, and the
  operation's work runs after that commit.

  ## Open claims

  An opener claims a row before it opens it (`claim_open/1`) and releases
  it after (`release_open/1`); its death releases it.
  `transition(id, :removing, _)` from any other state is refused
  `:opening` while a claim on the id is held, and `await_openings/2`
  answers once every claim held at its call is released. A claim is the
  claimant's entry in a registry the application starts outside the
  hosting tree (`registries/0`), so it outlives a restart of the index:
  an opening a request began under the index before is still held, and
  waited for, under the index after.

  ## Command claims

  An operator's command holds its CYFR's command claim while it runs
  (`claim_command/1`), the running process's entry in a registry of one
  entry an id: one command of `Enterprise.Hosting.Operator` runs on a CYFR
  at a time, and a second is refused `:command_under_way`. The claim
  ends with its process, which the hosting tree owns
  (`Enterprise.Hosting.Commands`).

  ## Published

  After each commit every subscriber (`subscribe/0`) is sent
  `{Enterprise.Hosting.Index, :changed, row}` or
  `{Enterprise.Hosting.Index, :deleted, id}`. The index never calls an
  owner or `Cyfr.Instances.close/3`, so a close's `persist`, which runs
  in the owner's process, can call it without a cycle.
  """

  use GenServer

  alias Cyfr.Bus.InstanceEvent
  alias Cyfr.Instances.Route
  alias Enterprise.Hosting.{Repo, Row}

  @rows Enterprise.Hosting.Index.Rows
  @hosts Enterprise.Hosting.Index.Hosts
  @subscribers Enterprise.Hosting.Index.Subscribers
  @claims Enterprise.Hosting.Index.Claims
  @command_claims Enterprise.Hosting.Index.CommandClaims

  # The edges a caller asks for, each with the changes it forces over the
  # caller's.
  @asked %{
    {:creating, :closed} => %{operation: nil},
    {:open, :closing} => %{},
    {:closed, :removing} => %{},
    {:open, :removing} => %{},
    {:closing, :removing} => %{},
    {:failed, :removing} => %{},
    {:removing, :removing} => %{},
    {:removing, :closed} => %{operation: nil},
    {:removing, :open} => %{operation: nil, wake_at: nil},
    {:open, :failed} => %{},
    {:closing, :failed} => %{},
    {:closed, :failed} => %{},
    {:failed, :failed} => %{},
    {:failed, :closed} => %{}
  }

  # The edges an event of the instances topic makes: `:now` stores the
  # time it is heard, `:keep` the wake time stored.
  @heard %{
    {:opened, :closed} => {:open, nil},
    {:opened, :closing} => {:open, nil},
    {:closed, :open} => {:closed, :now},
    {:closed, :closing} => {:closed, :keep}
  }

  # The states no opener may claim.
  @unclaimable [:creating, :removing, :failed]

  @typedoc "What a transition may change beside the state."
  @type changes :: [wake_at: DateTime.t() | nil, operation: map() | nil]

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc "Start the index; `Enterprise.Hosting.Repo` runs before it."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The child specs of the index's registries, started by the application
  outside the hosting tree, so each outlives every restart of the tree:
  the subscribers' (`subscribe/0`), the open claims' (`claim_open/1`) and
  the command claims' (`claim_command/1`). An entry ends with its process.
  """
  @spec registries() :: [Supervisor.child_spec()]
  def registries,
    do: [
      Supervisor.child_spec({Registry, keys: :duplicate, name: @subscribers}, id: @subscribers),
      Supervisor.child_spec({Registry, keys: :duplicate, name: @claims}, id: @claims),
      Supervisor.child_spec({Registry, keys: :unique, name: @command_claims},
        id: @command_claims
      )
    ]

  # ── reads ────────────────────────────────────────────────────────────

  @doc "The row of `id`."
  @spec fetch(Prima.Instance.id()) :: {:ok, Row.t()} | :error
  def fetch(id) when is_binary(id) do
    case lookup(@rows, id) do
      [{^id, row, _recovered?}] -> {:ok, row}
      [] -> :error
    end
  end

  @doc "The row whose address has the routing key `routing_host`."
  @spec by_host(String.t()) :: {:ok, Row.t()} | :error
  def by_host(routing_host) when is_binary(routing_host) do
    case lookup(@hosts, routing_host) do
      [{^routing_host, id}] -> fetch(id)
      [] -> :error
    end
  end

  @doc "Every row, by id."
  @spec rows() :: [Row.t()]
  def rows do
    @rows
    |> :ets.select([{{:"$1", :"$2", :_}, [{:is_binary, :"$1"}], [:"$2"]}])
    |> Enum.sort_by(& &1.id)
  rescue
    ArgumentError -> []
  end

  @doc "Whether the row of `id` has been through recovery at this start."
  @spec recovered?(Prima.Instance.id()) :: boolean()
  def recovered?(id) when is_binary(id), do: match?([{^id, _row, true}], lookup(@rows, id))

  @doc "Whether the index has started and loaded its rows."
  @spec ready?() :: boolean()
  def ready?, do: lookup(@rows, :ready) != []

  # Before the index starts, and after it stops, its tables are absent.
  defp lookup(table, key) do
    :ets.lookup(table, key)
  rescue
    ArgumentError -> []
  end

  @doc """
  The rows of the `index.db` at `path`, read cold: no index is started and
  nothing is written, for a command run without the application
  (`bin/cyfr eval`). `{:error, :missing}` when no file is there.
  """
  @spec rows_from_file(Path.t()) :: {:ok, [Row.t()]} | {:error, term()}
  def rows_from_file(path) when is_binary(path) do
    # arca:bypass-ok=D — the index is the host's own file, outside every CYFR's.
    if File.regular?(path), do: read_cold(path), else: {:error, :missing}
  end

  defp read_cold(path) do
    # What a cold `bin/cyfr eval` has not started: Ecto's applications and
    # the adapter's.
    {:ok, _started} = Application.ensure_all_started(:ecto_sql, :temporary)
    {:ok, _started} = Repo.__adapter__().ensure_all_started(Repo.config(), :temporary)

    case Repo.start_link(name: nil, database: path, pool_size: 1, mode: :readonly) do
      {:ok, repo} ->
        previous = Repo.put_dynamic_repo(repo)

        try do
          {:ok, Enum.sort_by(Repo.all(Row), & &1.id)}
        rescue
          e in [Exqlite.Error, DBConnection.ConnectionError] -> {:error, {:unreadable, e.message}}
        after
          Repo.put_dynamic_repo(previous)
          Supervisor.stop(repo)
        end

      {:error, reason} ->
        {:error, {:unreadable, reason}}
    end
  end

  # ── writes ───────────────────────────────────────────────────────────

  @doc """
  Write the row of a CYFR being made, `:creating` with its address and
  the create's manifest, in one transaction with its address's routing
  key. A row made at this start counts as recovered.
  """
  @spec insert_creating(Prima.Instance.id(), String.t(), map()) ::
          {:ok, Row.t()} | {:error, {:address_taken, String.t()} | :exists}
  def insert_creating(id, address, manifest)
      when is_binary(id) and is_binary(address) and is_map(manifest) do
    unless Prima.Instance.valid_id?(id), do: raise(ArgumentError, "not a CYFR's id")
    host = routing_host!(address)
    GenServer.call(__MODULE__, {:insert_creating, id, address, host, manifest})
  end

  @doc """
  Move the row of `id` to `to` along an edge a caller may ask for, with
  `changes` (`wake_at:`, `operation:`), each unchanged where not given.
  """
  @spec transition(Prima.Instance.id(), Row.state(), changes()) ::
          {:ok, Row.t()}
          | {:error, :not_found | {:not_allowed, Row.state(), Row.state()} | :opening}
  def transition(id, to, changes \\ []) when is_binary(id) and is_list(changes) do
    unless to in Row.states(),
      do: raise(ArgumentError, "#{Prima.LoggerContext.shape(to)} is not a row's state")

    GenServer.call(__MODULE__, {:transition, id, to, changes(changes)})
  end

  @doc "Delete the row of `id`, a `:creating` or `:removing` one, and its address."
  @spec delete(Prima.Instance.id()) :: :ok | {:error, :not_found | {:not_allowed, Row.state()}}
  def delete(id) when is_binary(id), do: GenServer.call(__MODULE__, {:delete, id})

  @doc """
  Bring every row to the live openings, as the index's start does: an
  opening that ended with no `:closed` heard (its owner killed outright)
  leaves its row `open`, and this turns it `closed` and due now.
  `Enterprise.Hosting.Idle` asks it at each tick.
  """
  @spec reconcile() :: :ok
  def reconcile, do: GenServer.call(__MODULE__, :reconcile)

  @doc """
  Record that the row of `id` has been through recovery at this start,
  published as a change so the Waker opens a row that is due.
  """
  @spec mark_recovered(Prima.Instance.id()) :: :ok
  def mark_recovered(id) when is_binary(id), do: GenServer.call(__MODULE__, {:mark_recovered, id})

  @doc """
  Claim the row of `id` for an opening by the calling process, until it
  releases the claim or exits: `:unknown` with no row, `:unavailable` for
  a row in `:creating`, `:removing` or `:failed` or not yet recovered.

  The claim is entered before the index judges the row, so a removal the
  index commits after this call's judgement finds it held, and one it
  committed before is the row this call judges.
  """
  @spec claim_open(Prima.Instance.id()) :: {:ok, Row.t()} | {:error, :unknown | :unavailable}
  def claim_open(id) when is_binary(id) do
    {:ok, _registry} = Registry.register(@claims, id, nil)

    case GenServer.call(__MODULE__, {:claim_open, id}) do
      {:ok, row} ->
        {:ok, row}

      {:error, _refused} = refused ->
        :ok = Registry.unregister(@claims, id)
        refused
    end
  end

  @doc """
  Release the calling process's claim on `id`. The index has applied
  every event published before this call when it answers, so an opening
  that has returned finds its row as its events left it.
  """
  @spec release_open(Prima.Instance.id()) :: :ok
  def release_open(id) when is_binary(id) do
    :ok = Registry.unregister(@claims, id)
    GenServer.call(__MODULE__, {:released, id, self()})
  end

  @doc """
  Hold the command claim of `id` for the calling process until it exits:
  `{:error, :command_under_way}` while another process holds it.
  """
  @spec claim_command(Prima.Instance.id()) :: :ok | {:error, :command_under_way}
  def claim_command(id) when is_binary(id) do
    case Registry.register(@command_claims, id, nil) do
      {:ok, _registry} -> :ok
      {:error, {:already_registered, _holder}} -> {:error, :command_under_way}
    end
  end

  @doc "Give back the calling process's command claim of `id`, held or not."
  @spec release_command(Prima.Instance.id()) :: :ok
  def release_command(id) when is_binary(id), do: Registry.unregister(@command_claims, id)

  @doc "Answer once every claim on `id` held at this call is released, or after `timeout` ms."
  @spec await_openings(Prima.Instance.id(), non_neg_integer()) :: :ok | {:error, :timeout}
  def await_openings(id, timeout) when is_binary(id) and is_integer(timeout) and timeout >= 0,
    do: GenServer.call(__MODULE__, {:await_openings, id, timeout}, :infinity)

  @doc """
  Subscribe the calling process to the index's commits, until it exits:
  `{Enterprise.Hosting.Index, :changed, row}` and
  `{Enterprise.Hosting.Index, :deleted, id}`.
  """
  @spec subscribe() :: :ok
  def subscribe do
    {:ok, _owner} = Registry.register(@subscribers, :changes, nil)
    :ok
  end

  defp routing_host!(address) do
    case URI.new(address) do
      {:ok, %URI{host: host}} when is_binary(host) and host != "" ->
        case Route.routing_host(host) do
          "" -> raise ArgumentError, "the address has no routing host"
          routing_host -> routing_host
        end

      _other ->
        raise ArgumentError, "the address is not an origin"
    end
  end

  defp changes(changes) do
    Map.new(changes, fn
      {:wake_at, nil} ->
        {:wake_at, nil}

      {:wake_at, %DateTime{} = at} ->
        {:wake_at, usec(at)}

      {:operation, operation} when is_map(operation) or is_nil(operation) ->
        {:operation, operation}

      other ->
        raise ArgumentError,
              "not a change a transition takes: #{Prima.LoggerContext.shape(other)}"
    end)
  end

  # A stored time is UTC at microsecond precision, as the column holds it.
  defp usec(%DateTime{} = at) do
    at = DateTime.shift_zone!(at, "Etc/UTC")
    {value, _precision} = at.microsecond
    %{at | microsecond: {value, 6}}
  end

  # ── the process ──────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    migrate!()
    :ok = Cyfr.Bus.subscribe_host(Cyfr.Bus.instances())

    :ets.new(@rows, [:named_table, :protected, :set, read_concurrency: true])
    :ets.new(@hosts, [:named_table, :protected, :set, read_concurrency: true])

    for row <- Repo.all(Row), do: :ets.insert(@rows, {row.id, row, false})

    for [host, id] <- Repo.query!("SELECT host, cyfr_id FROM addresses").rows,
        do: :ets.insert(@hosts, {host, id})

    bring_to_live()
    :ets.insert(@rows, {:ready})
    {:ok, %{waiters: %{}, watched: %{}}}
  end

  # An index that starts again while the BEAM runs has missed the events
  # of its downtime, and an owner killed outright publishes no `:closed`,
  # so the rows are brought to the live openings, at the start and at
  # each of Idle's ticks, as those events would have brought them: a live
  # CYFR's `closed` or `closing` row whose gate is open is `open`, an
  # `open` row with no live opening ended on its own and is due now, and a
  # `closing` row with none closed with the wake its `persist` stored. A
  # close still under way is left to its own events. Events queued since
  # the subscription are applied after this, along the same edges.
  defp bring_to_live do
    gates = Map.new(Cyfr.Instances.open_instances(), &{&1.id, Cyfr.Instances.Gate.state(&1)})

    for {id, %Row{state: from} = row, _recovered?} <- :ets.tab2list(@rows),
        kind = heard_now(Map.get(gates, id)),
        {:ok, {to, wake}} <- [Map.fetch(@heard, {kind, from})] do
      write!(row, to, %{wake_at: wake_at(wake, row)})
    end

    :ok
  end

  defp heard_now(:open), do: :opened
  defp heard_now(nil), do: :closed
  defp heard_now(_closing_or_ended), do: :under_way

  defp wake_at(nil, _row), do: nil
  defp wake_at(:now, _row), do: now()
  defp wake_at(:keep, row), do: row.wake_at

  # The migration's file is compiled at every start; its module from the
  # start before is the same source.
  defp migrate! do
    path = Application.app_dir(:enterprise, "priv/repo/migrations")
    conflicts = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      _versions = Ecto.Migrator.run(Repo, path, :up, all: true, log: false)
      :ok
    after
      Code.put_compiler_option(:ignore_module_conflict, conflicts)
    end
  end

  @impl true
  def handle_call({:insert_creating, id, address, host, manifest}, _from, state) do
    reply =
      cond do
        lookup(@rows, id) != [] ->
          {:error, :exists}

        lookup(@hosts, host) != [] ->
          {:error, {:address_taken, host}}

        true ->
          row = %Row{
            id: id,
            state: :creating,
            address: address,
            wake_at: nil,
            operation: manifest,
            updated_at: now()
          }

          {:ok, row} =
            Repo.transaction(fn ->
              row = Repo.insert!(row)
              {1, _} = Repo.insert_all("addresses", [%{host: host, cyfr_id: id}])
              row
            end)

          :ets.insert(@hosts, {host, id})
          put(row, true)
          {:ok, row}
      end

    {:reply, reply, state}
  end

  def handle_call({:transition, id, to, changes}, _from, state) do
    reply =
      case lookup(@rows, id) do
        [] ->
          {:error, :not_found}

        [{^id, %Row{state: from} = row, _recovered?}] ->
          cond do
            not Map.has_key?(@asked, {from, to}) ->
              {:error, {:not_allowed, from, to}}

            to == :removing and from != :removing and claimed?(id) ->
              {:error, :opening}

            true ->
              {:ok, write!(row, to, Map.merge(changes, Map.fetch!(@asked, {from, to})))}
          end
      end

    {:reply, reply, state}
  end

  def handle_call({:delete, id}, _from, state) do
    reply =
      case lookup(@rows, id) do
        [] ->
          {:error, :not_found}

        [{^id, %Row{state: from} = row, _recovered?}] when from in [:creating, :removing] ->
          _deleted = Repo.delete!(row)
          :ets.match_delete(@hosts, {:_, id})
          :ets.delete(@rows, id)
          publish({__MODULE__, :deleted, id})
          :ok

        [{^id, %Row{state: from}, _recovered?}] ->
          {:error, {:not_allowed, from}}
      end

    {:reply, reply, state}
  end

  def handle_call({:mark_recovered, id}, _from, state) do
    case lookup(@rows, id) do
      [{^id, row, _recovered?}] -> put(row, true)
      [] -> :ok
    end

    {:reply, :ok, state}
  end

  def handle_call(:reconcile, _from, state), do: {:reply, bring_to_live(), state}

  def handle_call({:claim_open, id}, _from, state) do
    case lookup(@rows, id) do
      [] ->
        {:reply, {:error, :unknown}, state}

      [{^id, %Row{state: row_state}, recovered?}]
      when row_state in @unclaimable or not recovered? ->
        {:reply, {:error, :unavailable}, state}

      [{^id, row, true}] ->
        {:reply, {:ok, row}, state}
    end
  end

  # Each claimant of `id` at this call is watched until it releases its
  # claim or exits.
  def handle_call({:await_openings, id, timeout}, from, state) do
    pending = id |> claimants() |> MapSet.new()

    if MapSet.size(pending) == 0 do
      {:reply, :ok, state}
    else
      waiter = make_ref()
      timer = Process.send_after(self(), {:await_timeout, waiter}, timeout)
      state = Enum.reduce(pending, state, &watch(&2, &1))
      {:noreply, put_in(state.waiters[waiter], {from, id, pending, timer})}
    end
  end

  def handle_call({:released, id, claimant}, _from, state) do
    if claimant in claimants(id),
      do: {:reply, :ok, state},
      else: {:reply, :ok, released(state, id, claimant)}
  end

  @impl true
  def handle_info(%InstanceEvent{kind: kind, instance: %Prima.Instance{id: id}}, state) do
    with [{^id, %Row{state: from} = row, _recovered?}] <- lookup(@rows, id),
         {:ok, {to, wake}} <- Map.fetch(@heard, {kind, from}) do
      _row = write!(row, to, %{wake_at: wake_at(wake, row)})
    end

    {:noreply, state}
  end

  def handle_info({:DOWN, _monitor, :process, claimant, _reason}, state) do
    state = %{state | watched: Map.delete(state.watched, claimant)}
    {:noreply, released(state, :any, claimant)}
  end

  def handle_info({:await_timeout, waiter}, state) do
    case Map.pop(state.waiters, waiter) do
      {{from, _id, _pending, _timer}, waiters} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, unwatch_idle(%{state | waiters: waiters})}

      {nil, _waiters} ->
        {:noreply, state}
    end
  end

  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  # The live claimants of `id`: the registry forgets a dead claimant's
  # entry in a process of its own, after the death, so its lookup may
  # still list one.
  defp claimants(id),
    do:
      for(
        {claimant, _value} <- Registry.lookup(@claims, id),
        Process.alive?(claimant),
        do: claimant
      )

  defp claimed?(id), do: claimants(id) != []

  defp watch(state, claimant) do
    if Map.has_key?(state.watched, claimant),
      do: state,
      else: put_in(state.watched[claimant], Process.monitor(claimant))
  end

  # A claimant no waiter waits for any more is no longer watched.
  defp unwatch_idle(state) do
    waited = for {_waiter, {_from, _id, pending, _timer}} <- state.waiters, c <- pending, do: c

    {idle, watched} = Map.split(state.watched, Map.keys(state.watched) -- waited)
    for {_claimant, monitor} <- idle, do: Process.demonitor(monitor, [:flush])
    %{state | watched: watched}
  end

  # `claimant`'s claim on `id` (on every id, for `:any`) gone: every
  # waiter that waited for it and no other is answered.
  defp released(state, id, claimant) do
    waiters =
      Enum.reduce(state.waiters, %{}, fn {waiter, {from, of, pending, timer}}, waiters ->
        pending = if id in [:any, of], do: MapSet.delete(pending, claimant), else: pending

        if MapSet.size(pending) == 0 do
          Process.cancel_timer(timer)
          GenServer.reply(from, :ok)
          waiters
        else
          Map.put(waiters, waiter, {from, of, pending, timer})
        end
      end)

    unwatch_idle(%{state | waiters: waiters})
  end

  # The row moved to `to` with `changes` over what it holds, committed,
  # then mirrored and published.
  defp write!(%Row{} = row, to, changes) do
    fields = %{
      state: to,
      wake_at: Map.get(changes, :wake_at, row.wake_at),
      operation: Map.get(changes, :operation, row.operation),
      updated_at: now()
    }

    row = row |> Ecto.Changeset.change(fields) |> Repo.update!(force: true)
    [{_id, _row, recovered?}] = :ets.lookup(@rows, row.id)
    put(row, recovered?)
    row
  end

  defp put(%Row{} = row, recovered?) do
    :ets.insert(@rows, {row.id, row, recovered?})
    publish({__MODULE__, :changed, row})
  end

  defp publish(message) do
    Registry.dispatch(@subscribers, :changes, fn entries ->
      for {subscriber, _value} <- entries, do: send(subscriber, message)
    end)
  end

  defp now, do: DateTime.utc_now()
end
