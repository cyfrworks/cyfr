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
       migrated by nothing, and one whose tables carry no record of the
       baseline is refused as another schema, left byte for byte as it
       was: an unrelated SQLite file is never adopted as a CYFR's;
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
  (`Arca.ControlPlane.owner/0`) once it holds the lease and its owner has
  declared it open. Before it starts and once it has stopped there is
  none. It is recorded in this supervisor's own `init/1`, before any child
  starts, beside this supervisor's pid, so a supervisor that is gone,
  however it went, leaves no instance behind: `current/0` answers one only
  while the pid it was recorded with is alive. The lease's cached standing
  is cleared there first (`Arca.ControlPlane.reset/0`), so nothing an
  ended opening cached is read as this one's.
  """

  use Supervisor

  @current_key {__MODULE__, :current}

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
             | {:wrong_schema | :tenant_tables | :unopenable, String.t()}}
  def start_link({%Prima.Instance{} = instance, %Arca.Instance.Target{} = target}) do
    with :ok <- open_file(instance, target) do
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
    :ok = Arca.ControlPlane.reset()
    :persistent_term.put(@current_key, {self(), instance, target})

    pool = [database: target.database]

    children =
      [{Arca.Repo, pool}] ++
        Arca.ControlPlane.children(pool) ++
        [Arca.WriteTurn, Arca.DecisionLog, Arca.RecordSink]

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 10, max_seconds: 60)
  end

  # ---- opening the file --------------------------------------------------

  defp open_file(instance, target) do
    with :ok <- prepare_directory(target.database),
         {:ok, built?} <- judge(target.database) do
      on_own_repo(target.database, fn -> check(instance, target.database, built?) end)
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

  # A repo of one connection, under no name, selected for `fun` alone and
  # stopped before this returns whatever `fun` did.
  defp on_own_repo(database, fun) do
    # The repo's configuration under it, with a plain pool: a sandboxed
    # suite's pool hands connections only to a test's owner, and the
    # opening's checks are no test's. Two connections, as the migrator
    # runs its migration in a task of its own beside the caller's.
    config = [
      name: nil,
      database: database,
      pool: DBConnection.ConnectionPool,
      pool_size: 2
    ]

    case start_repo(config) do
      {:ok, repo} ->
        previous = Arca.Repo.put_dynamic_repo(repo)

        try do
          fun.()
        after
          Arca.Repo.put_dynamic_repo(previous)
          Supervisor.stop(repo)
        end

      {:error, sentence} ->
        {:error, {:unopenable, sentence}}
    end
  end

  defp start_repo(config) do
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
  defp check(instance, database, built?) do
    with :ok <- if(built?, do: :ok, else: migrate()),
         :ok <- fingerprint(database),
         :ok <- tenant_tables() do
      record_id(instance)
    end
  end

  # Whether the file is already built, judged on a read-only connection
  # of its own before any repo opens it, since a repo's first connection
  # turns the file's journal to WAL and so rewrites its header: `false` for
  # a file that does not exist or holds no table, which the baseline
  # migration builds; `true` for one whose tables record the baseline;
  # refused, untouched, for one with tables and no such record.
  defp judge(database) do
    # arca:bypass-ok=B — whether the file is there, before any repo opens it.
    if File.exists?(database), do: judge_tables(database), else: {:ok, false}
  end

  defp judge_tables(database) do
    Arca.Repo.read_unopened(database, fn conn ->
      with {:ok, rows} <- read(conn, @tables_sql, []) do
        tables = List.flatten(rows)

        cond do
          tables == [] -> {:ok, false}
          "schema_migrations" in tables and baseline_recorded?(conn) -> {:ok, true}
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
    with {:ok, statement} <- Exqlite.Sqlite3.prepare(conn, sql) do
      try do
        with :ok <- Exqlite.Sqlite3.bind(statement, args),
             {:ok, rows} <- Exqlite.Sqlite3.fetch_all(conn, statement),
             do: {:ok, rows}
      after
        Exqlite.Sqlite3.release(conn, statement)
      end
    end
    |> case do
      {:ok, rows} ->
        {:ok, rows}

      {:error, reason} ->
        {:error, {:unopenable, "the database could not be read: #{inspect_reason(reason)}"}}
    end
  end

  defp foreign(database) do
    "[Arca] FATAL: #{database} is not a CYFR's database: it holds tables and no record of " <>
      "this schema's baseline. It was left as it was. Name a file of this CYFR's, or a new one."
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
  defp record_id(%Prima.Instance{id: id}) do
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
