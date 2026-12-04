# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Instance do
  @moduledoc """
  The supervisor of one opening's file: started by its owner with the
  opening (`%Prima.Instance{}`) and where its data lives
  (`Arca.Instance.Target`), and stopped by it when the opening ends.

  ## Opening the file

  Before anything starts, `start_link/1` opens the file at
  `target.database` on a repo of one connection of its own, started under
  no name and stopped before it returns, so no connection of the real
  pools is held while the schema moves, and two openings never share one:

    1. the file's directory is made, and probed for writing with a file
       of the probe's own, created where no file stands and removed after;
    2. a file that holds no table (one just made, or an empty one) is
       built by the baseline migration; a file that holds tables is
       migrated by nothing. One that holds only the migrations' ledger,
       which a creation or an opening stopped mid-migration leaves, is
       refused as half-made, and one whose tables carry no record of the
       baseline as another schema, each left byte for byte as it was: an
       unrelated SQLite file is never adopted as a CYFR's;
    3. the schema fingerprint is compared with this release's
       (`Arca.SchemaFingerprint`), and the tenant tables with their roster
       (`Arca.TenantTables`);
    4. the CYFR's id is recorded in `server_meta` under `"instance_id"`
       when the file records none, and compared with it when it does.

  A file that fails a step is refused, and nothing has started:
  `{:error, {:half_made, sentence}}`, `{:error, {:wrong_schema,
  sentence}}`, `{:error, {:tenant_tables, sentence}}`, `{:error, :wrong_instance}` with the file unchanged, or
  `{:error, {:unopenable, sentence}}` for a file that could not be made,
  written or migrated.

  ## What it supervises

  Then, in this order, so they stop in reverse and every writer drains
  while the pools are still open: the main pool (`Arca.Repo`), the control
  plane's reserved pool of one connection (`Arca.ControlPlane.children/2`),
  the file's write order (`Arca.WriteTurn`), the decision log's writers
  (`Arca.DecisionLog`) and the bookkeeping write-behind
  (`Arca.RecordSink`), each started with the opening. No pool or
  process of an opening runs under a name of its own: each pool registers
  itself in `Arca.Instance.Registry` under its CYFR's id and its role,
  holding the activation (`Arca.Repo`'s start), and each process under
  `via/2`, the supervisor itself as `Arca.Instance` (`whereis/2`). Keys
  are unique per CYFR, so a second opening of a CYFR starts nothing while
  a process of the first still runs: its start is `{:error,
  {:already_open, pid}}`.

  ## The open openings

  While its supervisor runs, an opening is open in Arca: its main pool's
  registration (`open?/1`) is what every binding reads, and its
  supervisor's registers where its data lives (`target/1`) and the table
  of its lease's cached standing (`Arca.ControlPlane`). Before it starts
  and once it has stopped, however it went, the registry holds nothing of
  it: a registration ends with the process that made it, and one whose
  process has died is never answered. Two CYFRs open in one BEAM are two
  openings, each with its own pools, registered under its own id. The
  lease's cached standing lives in a table this supervisor owns and makes
  in its `init/1`, before any child starts, so nothing an ended opening
  cached is read as this one's, and the table goes with the opening.

  ## Binding

  Nothing reaches a file but through its opening: `bind/3` selects the
  pool of an open instance for the length of a function, and, in the
  test build alone, `enter/2` for the rest of a test's process's life. A
  process bound to no instance reaches no file (`Arca.Repo`'s default
  names nothing), a public Arca function binds from its actor's instance
  before its first query, and an instance whose opening is not open here
  is answered
  `{:error, :instance_closed}` before any checkout. This module is the
  one place a process's repository is selected
  (`Arca.Repo.put_dynamic_repo/1`).

  Arca's notion of a live opening is its own: an activation whose pools
  are not registered here (`open?/1`) is closed to Arca, whatever its
  owner believes.
  """

  use Supervisor

  # The registry entry of an opening's supervisor: where its data lives
  # and the table of its lease's cached standing, beside the activation.
  @opening :opening

  # The calling process's binding: the instance, the role and the repo it
  # selected, or nothing.
  @binding_key {__MODULE__, :binding}

  @roles [:main, :control_plane]

  @typedoc """
  Which pool of an opening a binding selects: `:main`, the pool every
  facade uses, or `:control_plane`, the reserved connection of the
  lease's writes (`Arca.ControlPlane`).
  """
  @type role :: :main | :control_plane

  @instance_key "instance_id"

  # The baseline's version, as its migration's file name carries it and
  # `schema_migrations` records it once it has run.
  # arca:bypass-ok=C — compile-time read of the tracked migration names.
  @baseline Path.expand("../../priv/repo/migrations", __DIR__)
            |> Path.join("*_baseline.exs")
            |> Path.wildcard()
            |> then(fn [path] -> path end)
            |> Path.basename()
            |> String.split("_", parts: 2)
            |> hd()
            |> String.to_integer()

  # The file's own tables, SQLite's internal ones aside.
  @tables_sql "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"

  @doc """
  Open `instance`'s file at `target` and start its supervisor. Answers
  the supervisor, or the file's refusal with nothing started (see the
  module doc).
  """
  @spec start_link({Prima.Instance.t(), Arca.Instance.Target.t()}) ::
          Supervisor.on_start()
          | {:error,
             :wrong_instance
             | {:half_made | :wrong_schema | :tenant_tables | :unopenable, String.t()}}
  def start_link({%Prima.Instance{} = instance, %Arca.Instance.Target{} = target}) do
    with :ok <- check_file(instance.id, target.database, :open) do
      Supervisor.start_link(__MODULE__, {instance, target})
    end
  end

  @doc false
  def child_spec(arg) do
    # A supervisor of pools and writers: its owner waits for the whole
    # tree to drain.
    %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}, type: :supervisor}
  end

  # ---- binding -------------------------------------------------------------

  @doc """
  Run `fun` with the calling process bound to `instance`'s pool of `role`
  (`t:role/0`), and the binding it had before put back afterwards,
  whatever `fun` did. Answers what `fun` answers, or
  `{:error, :instance_closed}` before any checkout when that opening is
  not open here (`open?/1`): another activation of the same CYFR is
  another opening, and is not this one.

  Inside a binding of the same instance and role it runs `fun` in that
  binding, a transaction open there included. Inside one of the same
  instance and another role it selects that role's pool for `fun`'s
  length. Inside a binding of another instance, or a private one
  (`bound/3`) of none, it raises `ArgumentError`: one CYFR's work never
  reaches another's file from inside its own. A test's process entered
  to one CYFR (`enter/2`) is inside no binding of a call: there it
  selects `instance`'s pool for `fun`'s length, as for a process bound
  to nothing, and `fun` runs in a call's binding, inside which a binding
  of another CYFR raises.
  """
  @spec bind(Prima.Instance.t(), role(), (-> result)) :: result | {:error, :instance_closed}
        when result: term()
  def bind(instance, role \\ :main, fun)

  def bind(%Prima.Instance{} = instance, role, fun) when role in @roles and is_function(fun, 0) do
    case Process.get(@binding_key) do
      nil ->
        bind_pool(instance, role, fun)

      %{instance: bound, role: bound_role} = binding ->
        entered? = Map.get(binding, :entered, false)

        cond do
          # A call's binding inside an entered process: from here a
          # binding of another CYFR raises, as it does in a release.
          same_instance?(bound, instance) and bound_role == role and entered? ->
            with_binding(%{binding | entered: false}, fun)

          same_instance?(bound, instance) and bound_role == role ->
            fun.()

          same_instance?(bound, instance) or entered? ->
            bind_pool(instance, role, fun)

          true ->
            cross!(bound, instance)
        end
    end
  end

  # The test build's binding of a test's process, compiled only with the
  # test permission (`:prima, :test_seams_permitted`, the test
  # configurations alone): every other build, a release among them, holds
  # no such function, so nothing in it can bind a process for its life.
  if Application.compile_env(:prima, :test_seams_permitted, false) do
    @doc """
    Bind the calling process to `instance`'s pool of `role` for the rest
    of its life: the SQL sandbox's, for a test's process, whose own
    queries go straight to `Arca.Repo`. Defined only in a build compiled
    with the test permission: work binds for the length of a call
    (`bind/3`), from the instance its actor names, and a call's binding of
    another CYFR selects that CYFR's pool for its length, so a test of two
    CYFRs reaches each through its actors. `:ok`, also when the process is
    already entered so; `{:error, :instance_closed}` when that opening is
    not open here, with nothing selected. A process bound otherwise raises
    `ArgumentError`. Once that opening's pool has stopped, every query the
    process makes outside a binding raises: it never reaches another
    opening's pool.
    """
    @spec enter(Prima.Instance.t(), role()) :: :ok | {:error, :instance_closed}
    def enter(%Prima.Instance{} = instance, role \\ :main) when role in @roles do
      case Process.get(@binding_key) do
        nil ->
          with {:ok, repo} <- pool(instance, role) do
            _previous =
              put_binding(%{instance: instance, role: role, repo: repo, entered: true})

            :ok
          end

        %{instance: bound, role: bound_role} ->
          if same_instance?(bound, instance) and bound_role == role,
            do: :ok,
            else: cross!(bound, instance)
      end
    end
  end

  @doc """
  The calling process's binding: the instance and the role it selected,
  or `:none` for a process bound to nothing. A private binding
  (`bound/3`) of no instance answers `nil` as its instance.
  """
  @spec binding() :: {:ok, Prima.Instance.t() | nil, role()} | :none
  def binding do
    case Process.get(@binding_key) do
      %{instance: instance, role: role} -> {:ok, instance, role}
      nil -> :none
    end
  end

  @doc """
  The pool of `role` of `instance`'s opening, as the SQL sandbox and Ecto
  address it, or `{:error, :instance_closed}` when that opening is not
  open here. A registry read, never a call.
  """
  @spec pool(Prima.Instance.t(), role()) :: {:ok, pid()} | {:error, :instance_closed}
  def pool(%Prima.Instance{} = instance, role \\ :main) when role in @roles do
    case registered(instance, pool_role(role)) do
      {:ok, pid, _activation} -> {:ok, pid}
      :none -> {:error, :instance_closed}
    end
  end

  @doc """
  Whether `instance`'s opening, that activation of that CYFR, is open
  here: its pools run and are registered under it. A registry read.
  """
  @spec open?(Prima.Instance.t()) :: boolean()
  def open?(%Prima.Instance{} = instance), do: match?({:ok, _pid, _}, registered(instance, :main))

  @doc """
  The opening of the CYFR `id` that is open here, or `:none`. For a
  caller that names a CYFR and holds no opening of it: a test, the
  suite's boot, and a close asking whether a later opening holds the CYFR
  (`Arca.Cache.close/1`). Work never takes the opening it acts for from
  here: it carries the one it started or claimed under.
  """
  @spec lookup(Prima.Instance.id()) :: {:ok, Prima.Instance.t()} | :none
  def lookup(id) when is_binary(id) do
    with {:ok, _pid, activation} <- live({id, :main}),
         true <- is_binary(activation) do
      {:ok, %Prima.Instance{id: id, activation: activation}}
    else
      _none -> :none
    end
  end

  @doc """
  Where `instance`'s data lives (`Arca.Instance.Target`), while its
  opening is open here; `{:error, :instance_closed}` otherwise.
  """
  @spec target(Prima.Instance.t()) ::
          {:ok, Arca.Instance.Target.t()} | {:error, :instance_closed}
  def target(%Prima.Instance{} = instance) do
    case opening(instance) do
      {:ok, target, _table} -> {:ok, target}
      :none -> {:error, :instance_closed}
    end
  end

  @doc false
  # The table of `instance`'s lease's cached standing, which its
  # supervisor owns (`Arca.ControlPlane`), or `:none` once that opening
  # has ended.
  @spec standing_table(Prima.Instance.t()) :: {:ok, :ets.tid()} | :none
  def standing_table(%Prima.Instance{} = instance) do
    case opening(instance) do
      {:ok, _target, table} -> {:ok, table}
      :none -> :none
    end
  end

  defp opening(%Prima.Instance{id: id, activation: activation}) do
    case live({id, @opening}) do
      {:ok, _pid, {^activation, target, table}} -> {:ok, target, table}
      _none -> :none
    end
  end

  # The process registered under `key` for `instance`'s CYFR, while it is
  # that activation's.
  defp registered(%Prima.Instance{id: id, activation: activation}, key) do
    case live({id, key}) do
      {:ok, pid, ^activation} -> {:ok, pid, activation}
      _none -> :none
    end
  end

  # Every read of the registry, for whether an opening or a piece of one
  # runs here: an entry counts only while its holder is alive. The
  # registry drops a dead holder's entry when its partition has handled
  # the exit, which can be after the stop that ended the opening has
  # returned; until then the entry would name an opening that has ended,
  # and its pool's pid would be a dead one. The holders are this node's.
  defp live(key) do
    case Registry.lookup(Arca.Instance.Registry, key) do
      [{pid, value}] -> if Process.alive?(pid), do: {:ok, pid, value}, else: :none
      [] -> :none
    end
  end

  # Where the control plane has no pool of its own (a test build under the
  # SQL sandbox), its writes run on the main pool.
  defp pool_role(:control_plane),
    do: if(Arca.ControlPlane.own_pool?(), do: :control_plane, else: :main)

  defp pool_role(:main), do: :main

  @doc false
  # What a pool of an opening registers under, from its own start
  # (`Arca.Repo`): its CYFR's id and its role, holding the activation.
  @spec register_pool(Prima.Instance.t(), role()) :: :ok | {:error, {:already_open, pid()}}
  def register_pool(%Prima.Instance{id: id, activation: activation}, role) when role in @roles do
    case Registry.register(Arca.Instance.Registry, {id, role}, activation) do
      {:ok, _owner} -> :ok
      {:error, {:already_registered, pid}} -> {:error, {:already_open, pid}}
    end
  end

  @doc """
  The name a process of `instance`'s opening registers under, one of
  `name` an opening (its write order, its decision log, its record sink):
  unique for the CYFR, so a second opening of it starts none while the
  first one's runs, and holding the activation. For `start_link/1`'s
  `:name`.
  """
  @spec via(Prima.Instance.t(), term()) :: GenServer.name()
  def via(%Prima.Instance{id: id, activation: activation}, name),
    do: {:via, Registry, {Arca.Instance.Registry, {id, name}, activation}}

  @doc """
  The process `name` of `instance`'s opening (`via/2`), or nil when that
  opening runs none: a process of another activation of the same CYFR is
  not this opening's. A registry read.
  """
  @spec whereis(Prima.Instance.t(), term()) :: pid() | nil
  def whereis(%Prima.Instance{id: id, activation: activation}, name) do
    case live({id, name}) do
      {:ok, pid, ^activation} -> pid
      _none -> nil
    end
  end

  defp bind_pool(instance, role, fun) do
    case pool(instance, role) do
      {:ok, repo} -> with_binding(%{instance: instance, role: role, repo: repo}, fun)
      {:error, :instance_closed} = closed -> closed
    end
  end

  defp with_binding(binding, fun) do
    previous = Process.get(@binding_key)
    previous_repo = put_binding(binding)

    try do
      fun.()
    after
      restore(previous, previous_repo)
    end
  end

  defp put_binding(%{repo: repo} = binding) do
    Process.put(@binding_key, binding)
    Arca.Repo.put_dynamic_repo(repo)
  end

  defp restore(nil, repo) do
    Process.delete(@binding_key)
    Arca.Repo.put_dynamic_repo(repo)
  end

  defp restore(binding, repo) do
    Process.put(@binding_key, binding)
    Arca.Repo.put_dynamic_repo(repo)
  end

  defp same_instance?(%Prima.Instance{} = a, %Prima.Instance{} = b),
    do: Prima.Instance.same?(a, b)

  defp same_instance?(_a, _b), do: false

  @spec cross!(Prima.Instance.t() | nil, Prima.Instance.t() | nil) :: no_return()
  defp cross!(bound, instance) do
    raise ArgumentError,
          "Arca.Instance: a binding of #{describe(instance)} was asked for inside one of " <>
            "#{describe(bound)}; one CYFR's work never reaches another's file from inside its own"
  end

  defp describe(%Prima.Instance{id: id}), do: "the CYFR " <> id
  defp describe(nil), do: "a file of no CYFR"

  @doc "The `server_meta` key a file records its CYFR's id under."
  @spec instance_key() :: String.t()
  def instance_key, do: @instance_key

  @impl true
  def init({%Prima.Instance{id: id, activation: activation} = instance, target}) do
    # The opening's own table, owned by this supervisor and gone with it,
    # so each row is this activation's: the lease's cached standing
    # (`Arca.ControlPlane`), the platform settings' cached values
    # (`Arca.PlatformSettings`) and the storage reserve's latch
    # (`Arca.StorageReserve`). It is registered with where the data lives
    # before any child starts. A second opening of the CYFR while this
    # one's supervisor runs is refused here.
    table = :ets.new(Arca.ControlPlane, [:set, :public, read_concurrency: true])

    with {:ok, _owner} <-
           Registry.register(Arca.Instance.Registry, {id, @opening}, {activation, target, table}),
         {:ok, _owner} <- Registry.register(Arca.Instance.Registry, {id, __MODULE__}, activation) do
      :ok = Arca.ControlPlane.reset(instance)

      pool = [database: target.database]

      children =
        [{Arca.Repo, Keyword.merge(pool, name: nil, instance: instance, role: :main)}] ++
          Arca.ControlPlane.children(instance, pool) ++
          [{Arca.WriteTurn, instance}, {Arca.DecisionLog, instance}, {Arca.RecordSink, instance}]

      Supervisor.init(children, strategy: :one_for_one, max_restarts: 10, max_seconds: 60)
    else
      # A supervisor's init can only start or ignore: its exit is how it
      # refuses, and `start_link/1` answers `{:error, {:already_open, pid}}`.
      {:error, {:already_registered, pid}} -> exit({:already_open, pid})
    end
  end

  # ---- opening the file --------------------------------------------------

  @doc """
  The one check of a CYFR's file, before anything of it runs: the steps
  of the module doc, for the CYFR `instance_id`, on a repo of the check's
  own (`on_own_repo/2`), with nothing running afterwards. `how` says
  what the file is for:

    * `:open`, an opening's (`start_link/1`) or a creation's
      (`Arca.Instance.Offline.create/2`): a file that does not exist or
      holds no table is migrated, and the id is recorded or compared.
    * `:held`, a maintenance command's on a file it holds
      (`Arca.Instance.Offline.with_file/3`): the file must be built
      (`built/1`, whose refusals it answers, no directory made for a
      file that is not there); nothing is migrated or recorded, and the
      id is compared.

  `:ok`, or the refusal the module doc lists, the file left as it was.
  """
  @spec check_file(Prima.Instance.id(), Path.t(), :open | :held) ::
          :ok
          | {:error,
             :missing
             | :unbuilt
             | :wrong_instance
             | {:half_made | :wrong_schema | :tenant_tables | :unopenable, String.t()}}
  def check_file(instance_id, database, :open) do
    with :ok <- prepare_directory(database),
         {:ok, state} <- judge(database) do
      on_own_repo(database, fn _repo ->
        check(instance_id, database, state == :built, :open)
      end)
    end
  end

  def check_file(instance_id, database, :held) do
    with :ok <- built(database),
         :ok <- prepare_directory(database) do
      on_own_repo(database, fn _repo -> check(instance_id, database, true, :held) end)
    end
  end

  @doc """
  Whether the file at `database` is a built CYFR's file, judged on a
  read-only connection before any repo opens it, writing nothing:
  `:ok` for one whose tables record this schema's baseline,
  `{:error, :missing}` for no file, `{:error, :unbuilt}` for one that
  holds no table (made and not yet migrated: an opening builds it), and
  `{:error, {kind, sentence}}` for a half-made file, another schema's, or
  one that cannot be read (the module doc's step 2).
  """
  @spec built(Path.t()) ::
          :ok
          | {:error, :missing | :unbuilt | {:half_made | :wrong_schema | :unopenable, String.t()}}
  def built(database) when is_binary(database) do
    case judge(database) do
      {:ok, :built} -> :ok
      {:ok, :absent} -> {:error, :missing}
      {:ok, :empty} -> {:error, :unbuilt}
      {:error, _refusal} = refused -> refused
    end
  end

  # The directory the file needs, and a writability probe that says what a
  # Docker bind mount got wrong, before any repo opens the file.
  defp prepare_directory(database) do
    dir = Path.dirname(database)

    # arca:bypass-ok=B — the file's directory, before any repo opens it.
    with :ok <- File.mkdir_p(dir),
         :ok <- probe(dir, 3) do
      :ok
    else
      {:error, reason} -> {:error, {:unopenable, unwritable(dir, reason)}}
    end
  end

  # A file of the probe's own: a random name, created only where nothing
  # stands under it (`:exclusive`), so no existing file — the database
  # among them, whatever its name — is ever opened, written or removed;
  # only the file the probe created is removed. A name some file already
  # holds is passed over for another.
  defp probe(_dir, 0), do: {:error, :eexist}

  defp probe(dir, tries) do
    path = Path.join(dir, ".cyfr-write-probe-" <> Base.encode16(:crypto.strong_rand_bytes(8)))

    # arca:bypass-ok=B — a writability probe, before any repo opens the file.
    case File.open(path, [:write, :exclusive]) do
      {:ok, device} ->
        :ok = File.close(device)
        # arca:bypass-ok=B — the probe this opening created, removed.
        _ = File.rm(path)
        :ok

      {:error, :eexist} ->
        probe(dir, tries - 1)

      {:error, _reason} = refused ->
        refused
    end
  end

  @doc """
  Run `fun` on a repo of its own on the file at `database`: started under
  no name, with a plain pool of two connections (the migrator runs its
  migration in a task of its own beside the caller's), selected for `fun`
  alone, which is handed the repo's pid, and
  stopped before this returns, whatever `fun` did. No connection of an
  opening's pools is held, and two callers never share one. The
  applications the repo needs are started first, as a cold `bin/cyfr
  eval` has none of them. A repo that cannot start is
  `{:error, {:unopenable, sentence}}`.
  """
  @spec on_own_repo(Path.t(), (pid() -> result)) ::
          result | {:error, {:unopenable, String.t()}}
        when result: term()
  def on_own_repo(database, fun) when is_binary(database) and is_function(fun, 1) do
    # The repo's configuration under it, with a plain pool: a sandboxed
    # suite's pool hands connections only to a test's owner, and these
    # connections are no test's.
    config = [name: nil, database: database, pool: DBConnection.ConnectionPool, pool_size: 2]

    case start_repo(config) do
      {:ok, repo} ->
        try do
          bound(repo, fn -> fun.(repo) end)
        after
          Supervisor.stop(repo)
        end

      {:error, sentence} ->
        {:error, {:unopenable, sentence}}
    end
  end

  @doc """
  Run `fun` in the calling process with `repo`, one `on_own_repo/2` started,
  selected as a private binding of `instance`, and the previous selection
  put back whatever `fun` did: how a process the repo's caller started,
  such as a lease's renewer, writes on the same file, and how a
  maintenance command's callback (`Arca.Instance.Offline.with_file/3`)
  reaches its file through the facades: inside it, `bind/3` of
  `instance`'s `:main` role is this binding. `instance` is nil for a check
  of a file that acts for no opening, inside which every `bind/3` raises.
  """
  @spec bound(pid(), Prima.Instance.t() | nil, (-> result)) :: result when result: term()
  def bound(repo, instance \\ nil, fun)

  def bound(repo, instance, fun)
      when is_pid(repo) and (is_nil(instance) or is_struct(instance, Prima.Instance)) and
             is_function(fun, 0) do
    with_binding(%{instance: instance, role: :main, repo: repo}, fun)
  end

  defp start_repo(config) do
    # What Ecto's migrator starts before it opens a repo: Ecto's own
    # applications and the adapter's.
    {:ok, _started} = Application.ensure_all_started(:ecto_sql, :temporary)
    {:ok, _started} = Arca.Repo.__adapter__().ensure_all_started(Arca.Repo.config(), :temporary)

    case Arca.Repo.start_link(config) do
      {:ok, repo} -> {:ok, repo}
      {:error, reason} -> {:error, "the database could not be opened: #{inspect_reason(reason)}"}
    end
  rescue
    # `Arca.Repo.init/2` raises naming the file it cannot open.
    e in RuntimeError -> {:error, Exception.message(e)}
  end

  # The steps in order, each refusing with nothing after it run. The
  # migration is DDL on this repo alone, and runs only on a file that
  # holds no table.
  defp check(instance_id, database, built?, how) do
    with :ok <- if(built?, do: :ok, else: migrate()),
         :ok <- fingerprint(database),
         :ok <- tenant_tables() do
      if how == :open, do: record_id(instance_id), else: compare_id(instance_id)
    end
  end

  # Whether the file is already built, judged on a read-only connection
  # of its own before any repo opens it, since a repo's first connection
  # turns the file's journal to WAL and so rewrites its header: `:absent`
  # for no file and `:empty` for one that holds no table, which the
  # baseline migration builds; `:built` for one whose tables record the
  # baseline; refused, untouched, for one holding only the migrations'
  # ledger and for one with other tables and no such record.
  defp judge(database) do
    # arca:bypass-ok=B — whether the file is there, before any repo opens it.
    if File.exists?(database), do: judge_tables(database), else: {:ok, :absent}
  end

  defp judge_tables(database) do
    Arca.Repo.read_unopened(database, fn conn ->
      with {:ok, rows} <- read(conn, @tables_sql, []) do
        tables = List.flatten(rows)

        cond do
          tables == [] -> {:ok, :empty}
          "schema_migrations" in tables and baseline_recorded?(conn) -> {:ok, :built}
          tables == ["schema_migrations"] -> {:error, {:half_made, half_made(database)}}
          true -> {:error, {:wrong_schema, foreign(database)}}
        end
      end
    end)
    |> case do
      {:error, {_refusal, sentence}} = refused when is_binary(sentence) ->
        refused

      {:error, reason} ->
        {:error, {:unopenable, "the database could not be opened: #{inspect_reason(reason)}"}}

      judged ->
        judged
    end
  end

  defp baseline_recorded?(conn) do
    match?(
      {:ok, [_ | _]},
      read(conn, "SELECT 1 FROM schema_migrations WHERE version = ?1", [@baseline])
    )
  end

  defp read(conn, sql, args) do
    case Arca.Repo.select_unopened(conn, sql, args) do
      {:ok, rows} ->
        {:ok, rows}

      {:error, reason} ->
        {:error, {:unopenable, "the database could not be read: #{inspect_reason(reason)}"}}
    end
  end

  # The migrator writes its ledger before the baseline, and the baseline
  # runs in one transaction, so a migration stopped part-way leaves the
  # ledger alone.
  defp half_made(database) do
    "[Arca] FATAL: #{database} holds no CYFR: it holds only the record of its migrations, " <>
      "left when the making of the file stopped before it finished. It was left as it was. " <>
      "Remove it: the next start of CYFR makes the file afresh."
  end

  defp foreign(database) do
    "[Arca] FATAL: #{database} is not a CYFR's database: it holds tables and no record of " <>
      "this schema's baseline. It was left as it was. Name a file of this CYFR's, or a new one."
  end

  # A fresh file's migration compiles the baseline's source, and a BEAM
  # that already compiled it once (an earlier fresh file, the release's
  # own migrate) would otherwise warn that it redefines the module: the
  # same source, by the fingerprint the next step checks. One migration
  # at a time in the BEAM: two fresh files made at once would compile the
  # one module together, and the second compile is refused while the
  # first defines it; the compiler option is the BEAM's too.
  defp migrate do
    :global.trans({{__MODULE__, :migrate}, self()}, &migrate_alone/0, [node()])
  end

  defp migrate_alone do
    conflicts = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      _ =
        Ecto.Migrator.run(Arca.Repo, Arca.Repo.migrations_path(), :up,
          all: true,
          dynamic_repo: Arca.Repo.get_dynamic_repo(),
          log: false
        )

      :ok
    after
      Code.put_compiler_option(:ignore_module_conflict, conflicts)
    end
  rescue
    e ->
      {:error,
       {:unopenable,
        "the database could not be migrated: #{Prima.LogFilter.exception_message(e)}"}}
  end

  defp fingerprint(database) do
    case Arca.SchemaFingerprint.verify(database) do
      :ok -> :ok
      {:error, sentence} -> {:error, {:wrong_schema, sentence}}
    end
  end

  defp tenant_tables do
    Arca.TenantTables.verify_roster!()
  rescue
    e in RuntimeError -> {:error, {:tenant_tables, Exception.message(e)}}
  end

  # Recorded once, by the first opening of a fresh file, and compared by
  # every later one: a file opened under another CYFR's id is refused and
  # left unchanged.
  defp record_id(id) do
    case Arca.ServerMetaStorage.put_new(@instance_key, id) do
      {:ok, :recorded} -> :ok
      {:error, :exists} -> compare_id(id)
      {:error, reason} -> {:error, {:unopenable, unreadable(reason)}}
    end
  end

  # A built file records its CYFR's id from its first opening on: one that
  # records none, or another, is not this CYFR's.
  defp compare_id(id) do
    case Arca.ServerMetaStorage.get(@instance_key) do
      {:ok, ^id} -> :ok
      {:ok, _other} -> {:error, :wrong_instance}
      {:error, :not_found} -> {:error, :wrong_instance}
      {:error, reason} -> {:error, {:unopenable, unreadable(reason)}}
    end
  end

  defp unreadable(reason),
    do: "the database's record of its CYFR could not be read (#{inspect_reason(reason)})"

  defp unwritable(dir, reason) do
    # `id` reads nothing from the environment, so it inherits none of the
    # boot's, which carries the operator's secrets.
    unset_all = Enum.map(System.get_env(), fn {name, _value} -> {name, nil} end)
    {uid, 0} = System.cmd("id", ["-u"], env: unset_all)
    uid = String.trim(uid)

    """
    Cannot write to database directory: #{dir} (#{reason})

    If running in Docker with bind mounts (e.g. ./data:/app/data),
    the host directory must be writable by the container user (UID #{uid}).

    Fix: on the host, run:
      sudo chown -R #{uid} #{dir}
    """
  end

  defp inspect_reason(reason), do: Prima.LoggerContext.shape(reason)
end
