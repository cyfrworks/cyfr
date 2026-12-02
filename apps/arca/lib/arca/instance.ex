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

    1. the file's directory is made, and probed for writing;
    2. the baseline migration runs: a fresh file is built, and one already
       at the baseline is left as it is;
    3. the schema fingerprint is compared with this release's
       (`Arca.SchemaFingerprint`), and the tenant tables with their roster
       (`Arca.TenantTables`);
    4. the CYFR's id is recorded in `server_meta` under `"instance_id"`
       when the file records none, and compared with it when it does.

  A file that fails a step is refused, and nothing has started:
  `{:error, {:wrong_schema, sentence}}`, `{:error, {:tenant_tables,
  sentence}}`, `{:error, :wrong_instance}` with the file unchanged, or
  `{:error, {:unopenable, sentence}}` for a file that could not be made,
  written or migrated.

  ## What it supervises

  Then, in this order, so they stop in reverse and every writer drains
  while the pools are still open: the main pool (`Arca.Repo`), the control
  plane's reserved pool of one connection (`Arca.ControlPlane.children/0`),
  the file's write order (`Arca.WriteTurn`), the decision log's writers
  (`Arca.DecisionLog`) and the bookkeeping write-behind
  (`Arca.RecordSink`). The pools keep the names they have always had: one
  opening runs in a BEAM until a second CYFR shares one.

  ## The open instance

  While it runs, the opening it was started with is Arca's open instance
  (`current/0`), whose activation is the lease's owner
  (`Arca.ControlPlane.owner/0`). Before it starts and once it has stopped
  there is none. It is recorded in this supervisor's own `init/1`, before
  any child starts, beside this supervisor's pid, so a supervisor that is
  gone, however it went, leaves no instance behind: `current/0` answers
  one only while the pid it was recorded with is alive.
  """

  use Supervisor

  @current_key {__MODULE__, :current}

  @instance_key "instance_id"

  @doc """
  Open `instance`'s file at `target` and start its supervisor. Answers
  the supervisor, or the file's refusal with nothing started (see the
  module doc).
  """
  @spec start_link({Prima.Instance.t(), Arca.Instance.Target.t()}) ::
          Supervisor.on_start()
          | {:error,
             :wrong_instance
             | {:wrong_schema | :tenant_tables | :unopenable, String.t()}}
  def start_link({%Prima.Instance{} = instance, %Arca.Instance.Target{} = target}) do
    with :ok <- check_file(instance.id, target.database) do
      Supervisor.start_link(__MODULE__, {instance, target}, name: __MODULE__)
    end
  end

  @doc false
  def child_spec(arg) do
    # A supervisor of pools and writers: its owner waits for the whole
    # tree to drain.
    %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}, type: :supervisor}
  end

  @doc """
  The opening whose supervisor runs now, and where its data lives; `:none`
  before any opening and after it has stopped. A term read and a
  liveness check of a local pid, never a call.
  """
  @spec current() :: {:ok, Prima.Instance.t(), Arca.Instance.Target.t()} | :none
  def current do
    case :persistent_term.get(@current_key, nil) do
      {pid, instance, target} -> if Process.alive?(pid), do: {:ok, instance, target}, else: :none
      nil -> :none
    end
  end

  @doc "The `server_meta` key a file records its CYFR's id under."
  @spec instance_key() :: String.t()
  def instance_key, do: @instance_key

  @impl true
  def init({instance, target}) do
    :persistent_term.put(@current_key, {self(), instance, target})

    pool = [database: target.database]

    children =
      [{Arca.Repo, pool}] ++
        Arca.ControlPlane.children(pool) ++
        [Arca.WriteTurn, Arca.DecisionLog, Arca.RecordSink]

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 10, max_seconds: 60)
  end

  # ---- opening the file --------------------------------------------------

  @doc """
  The file at `database` made ready for the CYFR `instance_id`, on a repo of
  its own (`on_own_repo/3`), steps 1 to 4 of the module doc: its directory
  made and probed, the baseline migrated into a fresh file, the schema and
  tenant roster checked, and the id recorded or compared. `:ok`, or the
  refusal the module doc lists, with nothing of the file's running.
  `start_link/1` runs it before anything starts, and
  `Arca.Instance.Offline.create/2` on the file it has just made.
  """
  @spec check_file(Prima.Instance.id(), Path.t()) ::
          :ok
          | {:error,
             :wrong_instance
             | {:wrong_schema | :tenant_tables | :unopenable, String.t()}}
  def check_file(instance_id, database) do
    with :ok <- prepare_directory(database) do
      on_own_repo(database, [], fn _repo -> check(instance_id, database) end)
    end
  end

  # The directory the file needs, and a writability probe that says what a
  # Docker bind mount got wrong, before any repo opens the file.
  defp prepare_directory(database) do
    dir = Path.dirname(database)

    # arca:bypass-ok=B — the file's directory, before any repo opens it.
    with :ok <- File.mkdir_p(dir),
         probe = Path.join(dir, ".cyfr_write_test"),
         # arca:bypass-ok=B — a writability probe, before any repo opens the file.
         :ok <- File.touch(probe) do
      # arca:bypass-ok=B — the probe removed.
      _ = File.rm(probe)
      :ok
    else
      {:error, reason} -> {:error, {:unopenable, unwritable(dir, reason)}}
    end
  end

  @doc """
  Run `fun` on a repo of its own on the file at `database`: started under
  no name, with a plain pool of two connections (the migrator runs its
  migration in a task of its own beside the caller's) and `overrides` over
  that, selected for `fun` alone, which is handed the repo's pid, and
  stopped before this returns, whatever `fun` did. No connection of an
  opening's pools is held, and two callers never share one. The
  applications the repo's adapter needs are started first, as a cold
  `bin/cyfr eval` has none of them. A repo that cannot start is
  `{:error, {:unopenable, sentence}}`.
  """
  @spec on_own_repo(Path.t(), keyword(), (pid() -> result)) ::
          result | {:error, {:unopenable, String.t()}}
        when result: term()
  def on_own_repo(database, overrides, fun) when is_list(overrides) and is_function(fun, 1) do
    # The repo's configuration under it, with a plain pool: a sandboxed
    # suite's pool hands connections only to a test's owner, and these
    # connections are no test's.
    config =
      Keyword.merge(
        [name: nil, database: database, pool: DBConnection.ConnectionPool, pool_size: 2],
        overrides
      )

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
  Run `fun` in the calling process with `repo`, one `on_own_repo/3` started,
  selected, and the previous selection put back whatever `fun` did: how a
  process the repo's caller started, such as a lease's renewer, writes on
  the same file.
  """
  @spec bound(pid(), (-> result)) :: result when result: term()
  def bound(repo, fun) when is_pid(repo) and is_function(fun, 0) do
    previous = Arca.Repo.put_dynamic_repo(repo)

    try do
      fun.()
    after
      Arca.Repo.put_dynamic_repo(previous)
    end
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
  # migration is DDL on this repo alone; a file already at the baseline
  # records it as applied and is left as it is.
  defp check(instance_id, database) do
    with :ok <- migrate(),
         :ok <- fingerprint(database),
         :ok <- tenant_tables() do
      record_id(instance_id)
    end
  end

  # A fresh file's migration compiles the baseline's source, and a BEAM
  # that already compiled it once (an earlier fresh file, the release's
  # own migrate) would otherwise warn that it redefines the module: the
  # same source, by the fingerprint the next step checks.
  defp migrate do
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
      {:ok, :recorded} ->
        :ok

      {:error, :exists} ->
        case Arca.ServerMetaStorage.get(@instance_key) do
          {:ok, ^id} -> :ok
          {:ok, _other} -> {:error, :wrong_instance}
          {:error, reason} -> {:error, {:unopenable, unreadable(reason)}}
        end

      {:error, reason} ->
        {:error, {:unopenable, unreadable(reason)}}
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
