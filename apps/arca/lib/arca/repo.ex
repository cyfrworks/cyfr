# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Repo do
  @moduledoc """
  The one repository, on SQLite.

  Every write takes the one write lock through the lock step
  (`prepare_transaction/2`): a transaction as it starts, and a write run
  outside a transaction (`insert`, `update`, `delete` and their bang
  forms, `insert_or_update`, `insert_all`, `update_all`, `delete_all`) as
  a transaction of its one statement. Such a write that cannot take the
  lock in time raises `Arca.Repo.BusyTimeoutError`, as the transaction
  does, within its own `timeout:` where it names one. One whose connection
  the pool closed under it raises `DBConnection.ConnectionError`, and so
  does an `insert_all`, `update_all` or `delete_all` inside a transaction,
  rather than answering a count of `nil`.

  A write Ecto answers without a statement (an invalid changeset, an
  update with no change and no `force: true`, an `insert_all` of no
  entries) answers as Ecto answers it, taking no lock.

  ## No file without its CYFR

  Nothing is started under this module's name, and a process's default
  repository is `:arca_unbound`, which names nothing: a call made outside
  a binding (`Arca.Instance.bind/3`) raises before any checkout, so no
  query reaches a file without naming the CYFR it belongs to. Every pool
  is started under no name and reached by its pid, which its opening
  registers (`Arca.Instance`), and `Arca.Instance` is the one module that
  selects one for a process.
  """

  use Ecto.Repo,
    otp_app: :arca,
    adapter: Arca.Repo.Adapter,
    default_dynamic_repo: :arca_unbound

  # The writes a caller can run outside a transaction, each redefined below
  # to take SQLite's write lock through the lock step (`standalone/4`), and
  # the transaction test, which answers for an unbound process too.
  defoverridable in_transaction?: 0,
                 insert: 2,
                 insert!: 2,
                 update: 2,
                 update!: 2,
                 delete: 2,
                 delete!: 2,
                 insert_or_update: 2,
                 insert_or_update!: 2,
                 insert_all: 3,
                 update_all: 3,
                 delete_all: 2

  # Every start of the repository, the boot's migration pool, the pool, the
  # control plane's own and an offline task's among them: one
  # connection opens the file first, creating it, sets its journal mode and
  # closes, before the pool opens its connections side by side. A file's
  # first change of journal mode takes an exclusive lock, which two
  # connections opening a fresh file at once contend for and SQLite may
  # refuse at once, past any busy timeout; a file already in WAL takes no
  # such lock, so the pool's connections, and this one when another pool of
  # the node holds the file, open without one. A file that cannot be opened
  # refuses the start, naming it. Two OS processes opening one fresh file at
  # once are not ordered here.
  #
  # A pool of an opening (`:instance` and `:role` in its options, which
  # go no further) registers its supervisor, the pid Ecto addresses it by,
  # under its CYFR and role (`Arca.Instance.register_pool/2`), from this
  # process, so the registration ends with the pool however it stops.
  @impl true
  def init(:supervisor, config) do
    {instance, config} = Keyword.pop(config, :instance)
    {role, config} = Keyword.pop(config, :role)
    initialized!(config)
    if instance, do: registered!(instance, role)
    {:ok, config}
  end

  def init(:runtime, config), do: {:ok, config}

  defp registered!(%Prima.Instance{id: id} = instance, role) do
    case Arca.Instance.register_pool(instance, role) do
      :ok ->
        :ok

      {:error, {:already_open, _pid}} ->
        raise "[Arca] the CYFR #{id} already has a #{role} pool open in this BEAM"
    end
  end

  # A busy answer to a statement, in the driver's two spellings, and the
  # jitter between attempts at the file: the start's opening and the
  # write lock's.
  @busy ["Database busy", "database is locked"]
  @pause_ms 5..25
  # How long the start's opening waits for a file another connection holds.
  @opening_wait_ms 2_000

  # The pool's `:before_disconnect` hook is for the pool's connections: this
  # one closes before any of them opens. It runs in a task of its own:
  # exqlite's connect reads pragmas through statements it leaves to the
  # garbage collector, so the handle's close completes only when they are
  # collected, which a process's exit does at once and the repo's
  # supervisor, idle for the pool's life, would not. The task is linked to
  # the supervisor, so a supervisor that ends while the start waits takes
  # the task with it.
  #
  # A kill ends the process, not a native call it is inside, so no attempt
  # of the opening waits inside the driver: `PRAGMA busy_timeout = 0`,
  # before any other statement, removes the driver's busy handler, an
  # attempt on a file another connection holds answers busy at once, and
  # the wait between attempts, up to `@opening_wait_ms`, is in Elixir,
  # where the kill ends it. Each attempt makes the folder and opens the
  # file again. A start killed while an attempt runs still finishes the
  # driver call it is in, which waits for nothing: that call may make the
  # folder, create the file, or, on a file that came free, set its journal
  # mode. Nothing of the start runs after that call.
  defp initialized!(config) do
    config =
      config
      |> Keyword.delete(:before_disconnect)
      |> Keyword.update(:custom_pragmas, [busy_timeout: 0], &[{:busy_timeout, 0} | &1])

    deadline = System.monotonic_time(:millisecond) + @opening_wait_ms
    opened = Task.async(fn -> opened(config, deadline) end)

    case Task.await(opened, :infinity) do
      :ok ->
        :ok

      {:error, message} ->
        raise "[Arca] Cannot open the database #{config[:database]}: #{message}"
    end
  end

  # A busy attempt leaves its handle to the collector, which closes it
  # before the next one opens another.
  defp opened(config, deadline) do
    case Exqlite.Connection.connect(config) do
      {:ok, connection} ->
        Exqlite.Connection.disconnect(:normal, connection)

      {:error, %Exqlite.Error{message: message}} when message in @busy ->
        if System.monotonic_time(:millisecond) < deadline do
          :erlang.garbage_collect()
          Process.sleep(Enum.random(@pause_ms))
          opened(config, deadline)
        else
          {:error, message}
        end

      {:error, %Exqlite.Error{message: message}} ->
        {:error, message}
    end
  end

  @doc """
  Run `fun` with a read-only connection of its own to the file at
  `database`, outside every pool, and close it after: how a file is read
  before any pool opens it, since a pool's first connection turns its
  journal to WAL and so rewrites its header (`Arca.Instance` judging a
  file it may refuse). Answers what `fun` answers, or `{:error, reason}`
  for a file that could not be opened.
  """
  @spec read_unopened(Path.t(), (Exqlite.Sqlite3.db() -> result)) :: result | {:error, term()}
        when result: term()
  def read_unopened(database, fun) when is_binary(database) and is_function(fun, 1) do
    case Exqlite.Sqlite3.open(database, mode: :readonly) do
      {:ok, conn} ->
        try do
          fun.(conn)
        after
          Exqlite.Sqlite3.close(conn)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  One statement on a connection outside the pools, as `read_unopened/2`
  lends one, its `args` bound in order: the rows it answers, each a list
  of column values as SQLite holds them, or `{:error, reason}`.
  """
  @spec select_unopened(Exqlite.Sqlite3.db(), String.t(), list()) ::
          {:ok, [list()]} | {:error, term()}
  def select_unopened(conn, sql, args) when is_binary(sql) and is_list(args) do
    with {:ok, statement} <- Exqlite.Sqlite3.prepare(conn, sql) do
      try do
        with :ok <- Exqlite.Sqlite3.bind(statement, args),
             do: Exqlite.Sqlite3.fetch_all(conn, statement)
      after
        Exqlite.Sqlite3.release(conn, statement)
      end
    end
  end

  @doc """
  Write the file at `database` anew from its live rows (`VACUUM`), then
  fold its write-ahead log in and empty it, so no byte of a row deleted
  before is left in the file, its `-wal` or its `-shm`. A delete alone
  leaves them: SQLite reuses a deleted row's pages, and erases none.

  It runs on a connection of its own and holds the file's one write lock
  throughout. It needs about the file's size again free twice: in SQLite's
  temporary folder (`SQLITE_TMPDIR`, `TMPDIR`, else `/var/tmp`), since a
  copy held in memory, the pools' own setting, could end the server, and
  beside the file, for the log. A rebuild not done within `limit_ms` is
  interrupted. When it could not finish, the rows are as they were and
  the log is emptied where it can be: `{:error, :interrupted}` at the
  limit, `{:error, :log_in_use}` when a reader or a writer kept the log
  from being emptied, or the driver's own reason.
  """
  @spec rebuild(Path.t(), non_neg_integer()) ::
          :ok | {:error, :interrupted | :log_in_use | term()}
  def rebuild(database, limit_ms) when is_binary(database) and is_integer(limit_ms) do
    with {:ok, conn} <- Exqlite.Sqlite3.open(database, mode: :readwrite) do
      try do
        with :ok <- Exqlite.Sqlite3.execute(conn, "PRAGMA busy_timeout = 1000"),
             :ok <- Exqlite.Sqlite3.execute(conn, "PRAGMA temp_store = FILE") do
          vacuumed = vacuum(conn, limit_ms)
          emptied = empty_log(conn)
          with :ok <- vacuumed, do: emptied
        end
      after
        Exqlite.Sqlite3.close(conn)
      end
    end
  end

  # The statement runs in a process of its own, so the caller can interrupt
  # it at the limit; not linked, since a caller that traps exits (the
  # lease's) would be sent its end. The interrupt is sent while its answer
  # is awaited, so none can reach the statement after it.
  defp vacuum(conn, limit_ms) do
    caller = self()
    tag = make_ref()

    {_pid, monitor} =
      spawn_monitor(fn -> send(caller, {tag, Exqlite.Sqlite3.execute(conn, "VACUUM")}) end)

    answer =
      with :none <- answer(tag, monitor, limit_ms),
           {:error, _interrupted} <- interrupted(conn, tag, monitor),
           do: {:error, :interrupted}

    Process.demonitor(monitor, [:flush])
    answer
  end

  # Asked again until it answers: an interrupt that comes before the
  # statement has started is lost.
  defp interrupted(conn, tag, monitor) do
    :ok = Exqlite.Sqlite3.cancel(conn)
    with :none <- answer(tag, monitor, 50), do: interrupted(conn, tag, monitor)
  end

  defp answer(tag, monitor, wait) do
    receive do
      {^tag, answer} -> answer
      {:DOWN, ^monitor, :process, _pid, _killed} -> {:error, :killed}
    after
      wait -> :none
    end
  end

  # The checkpoint answers a row whose first column is 1 when it was kept
  # from emptying the log.
  defp empty_log(conn) do
    case select_unopened(conn, "PRAGMA wal_checkpoint(TRUNCATE)", []) do
      {:ok, [[0 | _frames]]} -> :ok
      {:ok, _busy} -> {:error, :log_in_use}
      {:error, _reason} = refused -> refused
    end
  end

  # The write lock: how long one lock-taking statement may wait inside
  # the driver, the option that marks a read transaction for
  # `prepare_transaction/2`, and the one that carries a writer's kind to
  # the lock step (`Arca.WriteTurn`).
  @quantum_ms 100
  @read_only :arca_read_transaction
  @write_turn :arca_write_turn
  @turn_kinds [:audit, :control_plane]
  @pool_deadline :pool_deadline
  # The stack of `after_commit/2`'s frames, one an outermost transaction.
  @after_commit :arca_after_commit
  # What must still fit inside a pool deadline once the lock is taken: the
  # last quantum, the pause before it, the caller's writes and the commit.
  # At most half the caller's own `timeout:` (`commit_slack_ms/1`).
  @commit_slack_ms 500
  @default_busy_timeout_ms 5_000

  @doc """
  Run `fun_or_multi` as a transaction that reads rows it is about to
  change under a lock. It is `transaction/2`, named for the locking
  contracts that cite it.

  Every transaction takes the one write lock at its start
  (`prepare_transaction/2`), so a second one waits there and then reads
  what the first committed.

  `write_turn: :audit | :control_plane` names a writer the bound
  opening's `Arca.WriteTurn` orders: the lock step asks for its turn once the connection
  is held and before the lock, within the same deadline, and the turn is
  given back here once the transaction has committed or rolled back,
  whatever it answered or raised. A process that already holds a turn
  keeps it for its outer transaction. A store where turns are off
  (`Arca.WriteTurn.enabled?/0`) asks for none.
  """
  @spec locking_transaction((-> term()) | (module() -> term()) | Ecto.Multi.t(), keyword()) ::
          {:ok, term()} | {:error, term()} | {:error, term(), term(), map()}
  def locking_transaction(fun_or_multi, opts \\ []) when is_list(opts) do
    case Keyword.pop(opts, :write_turn) do
      {nil, opts} ->
        transaction(fun_or_multi, opts)

      {kind, opts} when kind in @turn_kinds ->
        held? = Arca.WriteTurn.holding?()

        try do
          transaction(fun_or_multi, [{@write_turn, kind} | opts])
        after
          unless held?, do: Arca.WriteTurn.release()
        end
    end
  end

  @doc """
  Whether the calling process is inside a transaction of the repository
  it is bound to. A process bound to no CYFR (`Arca.Instance.binding/0`)
  is inside none, and neither is one whose binding's pool has stopped
  since: no transaction of it can still be open.
  """
  @impl true
  @spec in_transaction?() :: boolean()
  def in_transaction? do
    case get_dynamic_repo() do
      :arca_unbound -> false
      _bound -> super()
    end
  rescue
    # The bound pool is gone: what the registry's lookup raises for it.
    _gone in [ArgumentError, RuntimeError] -> false
  end

  @doc """
  Run `fun` once what the calling process wrote is committed: when the
  outermost transaction open on its bound CYFR commits, or at once when
  none is open, the write it follows having committed by itself. A
  transaction that rolls back or raises drops it, so a retried one runs
  its committed attempt's alone. `key` runs once a transaction: a `fun`
  given under a key already given there is dropped. They run in the
  order of their keys, in the writer's process, outside the transaction,
  so one that writes opens a transaction of its own. They run after the
  commit and before the transaction's call returns, so one that raises
  makes a committed write look failed: `fun` must not raise.

  This is how a write deep inside its transaction says what it moved,
  however its writer reached it (`Arca.Cards.note/2`).
  """
  @spec after_commit(term(), (-> term())) :: :ok
  def after_commit(key, fun) when is_function(fun, 0) do
    case Process.get(@after_commit) do
      [frame | outer] ->
        if in_transaction?(),
          do: Process.put(@after_commit, [Map.put_new(frame, key, fun) | outer]),
          else: fun.()

      _none ->
        fun.()
    end

    :ok
  end

  @doc false
  # The outermost transaction of a CYFR (`Arca.Repo.Adapter.transaction/3`):
  # `fun` runs with a frame of its own for `after_commit/2`, whose
  # functions run once it has committed. A transaction of another CYFR
  # opened inside it stacks its own frame over this one.
  @spec committing((-> result)) :: result when result: term()
  def committing(fun) when is_function(fun, 0) do
    stack = Process.get(@after_commit, [])
    Process.put(@after_commit, [%{} | stack])

    {result, frame} =
      try do
        result = fun.()
        {result, hd(Process.get(@after_commit))}
      after
        if stack == [],
          do: Process.delete(@after_commit),
          else: Process.put(@after_commit, stack)
      end

    with {:ok, _} <- result, do: frame |> Enum.sort() |> Enum.each(fn {_key, run} -> run.() end)
    result
  end

  @doc """
  Run `write` on `instance`'s file as a write only its control plane's
  holder makes: one locking transaction whose first step checks that
  opening's slot on the database's clock, so a takeover that committed
  first refuses it with `{:error, :not_owner}` and one that starts later
  waits for it.

  `write` answers `{:ok, value}` or `{:error, reason}`, and an error
  rolls the transaction back (`committed/1`). An opening that holds no
  slot, a closed one among them, is refused `{:error, :not_owner}` before
  the transaction opens; one that closes after that check is
  `{:error, :instance_closed}`. A store that
  cannot answer is `{:error, :database_error}`, logged under `tag`; the
  answer is projected through `Arca.Data.project/1`.

  This is the one fence of a holder-only write: every Arca module whose
  write must not outlive its opening's slot runs it here.
  """
  @spec owned(Prima.Instance.t(), String.t(), (-> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def owned(%Prima.Instance{} = instance, tag, write)
      when is_binary(tag) and is_function(write, 0) do
    with {:ok, slot} <- Arca.ControlPlane.member_slot(instance),
         do: owned(instance, tag, slot, write)
  end

  @doc """
  `owned/3` under `slot`, the slot the caller read earlier, such as the
  one a claimant read when it claimed the sequence number the write is
  for: the write is refused when that slot no longer stands. A slot of
  another opening than `instance` never stands on its file.
  """
  @spec owned(
          Prima.Instance.t(),
          String.t(),
          Arca.ControlPlane.slot() | :none,
          (-> {:ok, term()} | {:error, term()})
        ) :: {:ok, term()} | {:error, term()}
  def owned(%Prima.Instance{} = instance, tag, slot, write)
      when is_binary(tag) and is_function(write, 0) do
    Arca.Instance.bind(instance, fn ->
      Arca.Repo.Errors.with_db_rescue(tag, fn ->
        locking_transaction(fn ->
          case Arca.ControlPlane.verify_held(slot) do
            :ok -> write.() |> committed()
            :lost -> rollback(:not_owner)
          end
        end)
      end)
      |> Arca.Data.project()
    end)
  end

  @doc """
  Inside a transaction, the value of a write's `{:ok, value}`, or the
  rollback of the transaction with its `{:error, reason}`.
  """
  @spec committed({:ok, value} | {:error, term()}) :: value when value: term()
  def committed({:ok, value}), do: value
  def committed({:error, reason}), do: rollback(reason)

  @doc """
  Run `fun` as a transaction for reads that must see one consistent state
  and write nothing, beside `locking_transaction/2` for the writes.

  It is the one transaction that takes no write lock: it waits behind no
  writer and reads a snapshot. Answers `{:ok, value}`, or
  `{:error, reason}` for a rollback. Nested inside another transaction it
  runs in that transaction.
  """
  @spec read_transaction((-> term())) :: {:ok, term()} | {:error, term()}
  def read_transaction(fun) when is_function(fun, 0),
    do: transaction(fun, [{@read_only, true}])

  @doc """
  Assert that the caller runs inside a transaction, naming by `key` what
  writers that hold no row in common must not run at once
  (`Arca.AthanorCensus`). It takes no lock and no statement: a
  `locking_transaction/2` already holds the database's one write lock from
  its start (`prepare_transaction/2`), and that lock is what keeps such
  writers apart. Inside a `read_transaction/1` it answers `:ok` and holds
  nothing. Raises outside a transaction.
  """
  @spec transaction_lock(integer()) :: :ok
  # arca:db-raise-ok raises outside a transaction, as its doc says; its caller holds one
  def transaction_lock(key) when is_integer(key) do
    unless in_transaction?() do
      raise "Arca.Repo.transaction_lock/1 called outside a transaction"
    end

    :ok
  end

  # ---- standalone writes -------------------------------------------------------
  #
  # A write run outside a transaction would wait for the write lock
  # inside the driver for the whole busy timeout, holding a dirty I/O
  # scheduler while it waits. Enough such waiters hold every one of them,
  # and a transaction that already holds the lock then cannot step its next
  # statement until their waits run out, however long the waiters keep
  # coming: a renewal's among them. So each runs as a transaction
  # of its one statement, whose lock step waits inside the driver a quantum
  # at a time (`prepare_transaction/2`). It takes no write turn. Inside a
  # transaction, which already holds the lock, the write is Ecto's own, and
  # so is a write Ecto answers without a statement (`no_statement?/3`).
  #
  # The driver reads a statement's row count off the connection once the
  # statement is done, and reads `nil` from a connection the pool closed
  # meanwhile at its timeout: the close waits for the running statement,
  # then the count is read. So a count of `nil` from
  # `insert_all`, `update_all` or `delete_all`, inside a transaction or
  # not, raises the closed connection it is (`counted/2`), which
  # `Arca.Repo.Errors.db_errors/0` names, and is never answered as a count.
  # A connection closed after the count was read leaves the write's own
  # transaction uncommitted, and that raises the same.

  @impl true
  def insert(struct, opts),
    do: standalone(:answer, {:insert, struct}, opts, fn -> super(struct, opts) end)

  @impl true
  def insert!(struct, opts),
    do: standalone(:value, {:insert, struct}, opts, fn -> super(struct, opts) end)

  @impl true
  def update(changeset, opts),
    do: standalone(:answer, {:update, changeset}, opts, fn -> super(changeset, opts) end)

  @impl true
  def update!(changeset, opts),
    do: standalone(:value, {:update, changeset}, opts, fn -> super(changeset, opts) end)

  @impl true
  def delete(struct, opts),
    do: standalone(:answer, {:delete, struct}, opts, fn -> super(struct, opts) end)

  @impl true
  def delete!(struct, opts),
    do: standalone(:value, {:delete, struct}, opts, fn -> super(struct, opts) end)

  @impl true
  def insert_or_update(changeset, opts),
    do:
      standalone(:answer, {:insert_or_update, changeset}, opts, fn -> super(changeset, opts) end)

  @impl true
  def insert_or_update!(changeset, opts),
    do: standalone(:value, {:insert_or_update, changeset}, opts, fn -> super(changeset, opts) end)

  @impl true
  def insert_all(source, entries, opts),
    do: standalone(:count, {:insert_all, entries}, opts, fn -> super(source, entries, opts) end)

  @impl true
  def update_all(queryable, updates, opts),
    do:
      standalone(:count, {:update_all, queryable}, opts, fn -> super(queryable, updates, opts) end)

  @impl true
  def delete_all(queryable, opts),
    do: standalone(:count, {:delete_all, queryable}, opts, fn -> super(queryable, opts) end)

  # `:answer` for a write that answers `{:ok, _}` or `{:error, _}`, which the
  # transaction answers in its place, rolled back on an error; `:value` for
  # one that returns its value or raises; `:count` for one that returns its
  # row count and rows, or raises.
  defp standalone(kind, {operation, subject}, opts, write) do
    cond do
      no_statement?(operation, subject, opts) -> write.()
      in_transaction?() -> counted(kind, write.())
      true -> one_statement(kind, fn -> counted(kind, write.()) end, one_statement_opts(opts))
    end
  end

  # What Ecto answers without sending a statement, as it answers it: an
  # invalid changeset, refused; an update with no change and no `force:`,
  # answered with its data, whether it comes as an update or as an
  # `insert_or_update` of loaded data; and an `insert_all` of no entries.
  defp no_statement?(_operation, %Ecto.Changeset{valid?: false}, _opts), do: true

  defp no_statement?(:update, %Ecto.Changeset{} = changeset, opts),
    do: unchanged?(changeset, opts)

  defp no_statement?(
         :insert_or_update,
         %Ecto.Changeset{data: %{__meta__: %{state: :loaded}}} = changeset,
         opts
       ),
       do: unchanged?(changeset, opts)

  defp no_statement?(:insert_all, [], _opts), do: true
  defp no_statement?(_operation, _subject, _opts), do: false

  # Ecto reads `force` from the changeset's own repo options under the
  # call's.
  defp unchanged?(%Ecto.Changeset{changes: changes, repo_opts: repo_opts}, opts),
    do: changes == %{} and !Keyword.merge(repo_opts, opts)[:force]

  # The write never asks for a rollback, so `{:error, :rollback}` is the
  # transaction's own: the pool closed its connection after the statement
  # answered, and nothing committed.
  defp one_statement(:answer, write, opts) do
    case transact(write, opts) do
      {:error, :rollback} -> closed!()
      answer -> answer
    end
  end

  defp one_statement(_value_or_count, write, opts) do
    case transaction(write, opts) do
      {:ok, value} -> value
      {:error, :rollback} -> closed!()
    end
  end

  # Raised inside the write's transaction, so it rolls back with it.
  defp counted(:count, {nil, _rows}), do: closed!()
  defp counted(_kind, answer), do: answer

  @spec closed!() :: no_return()
  defp closed!, do: raise(DBConnection.ConnectionError, "connection closed")

  # What the transaction keeps of the write's options: its log level, so
  # the transaction logs nothing the caller silenced, and its pool timeout,
  # which bounds the whole transaction. The pool closes a connection
  # held past it, so the lock step is told the instant (`:pool_deadline`).
  defp one_statement_opts(opts) do
    kept = Keyword.take(opts, [:log, :timeout])

    case Keyword.get(kept, :timeout) do
      ms when is_integer(ms) ->
        [{@pool_deadline, System.monotonic_time(:millisecond) + ms} | kept]

      _default_or_infinity ->
        kept
    end
  end

  @doc """
  The one place a transaction takes the write lock.

  SQLite's driver waits out a busy lock inside the NIF with the
  connection's mutex held, on a dirty scheduler, for as long as the
  connection's busy timeout allows; a statement of that connection freed
  by another process meanwhile is finalized later, once the wait ends. So
  the wait inside the driver is bounded to a quantum: a transaction that
  is neither nested nor a `read_transaction/1` opens deferred and its
  first step takes the lock with a write that touches no row, waiting
  inside the driver at most #{@quantum_ms} ms at a time and between
  attempts in Elixir, until `busy_timeout_ms/0` has passed. The
  connection's busy timeout is back to the pool's before the caller's
  work runs. An `Ecto.Multi` gets the step as its first operation,
  `:arca_lock`. A write run outside a transaction is a transaction of its
  one statement here, so it waits the same way.

  A writer `locking_transaction/2` names (`write_turn:`) first asks
  `Arca.WriteTurn` for its turn, holding its connection and within the
  same deadline, so its lock wait begins only once its turn is issued;
  the turn is asked for before any statement, the step's own included.

  Out of time, the step raises `Arca.Repo.BusyTimeoutError` before any of
  the caller's work, which `Arca.Repo.Errors.db_errors/0` names, whether
  the time went waiting for the turn or for the lock; an audit request
  past the turn queue's capacity raises `Arca.WriteTurn.CapacityError`. A
  nested transaction already holds the lock, and a read transaction takes
  none.
  """
  @impl true
  def prepare_transaction(fun_or_multi, opts) do
    {read_only?, opts} = Keyword.pop(opts, @read_only, false)
    {pool_deadline, opts} = Keyword.pop(opts, @pool_deadline)
    {turn, opts} = Keyword.pop(opts, @write_turn)

    step = {pool_deadline, commit_slack_ms(opts[:timeout]), turn}

    cond do
      in_transaction?() -> {fun_or_multi, opts}
      read_only? -> {fun_or_multi, Keyword.put(opts, :mode, :deferred)}
      true -> {locking(fun_or_multi, step), Keyword.put(opts, :mode, :deferred)}
    end
  end

  # A short pool timeout keeps half of itself for the commit and gives the
  # lock wait the rest, so it still gets its attempt; past twice the fixed
  # slack the slack is the fixed one.
  defp commit_slack_ms(timeout) when is_integer(timeout),
    do: min(@commit_slack_ms, div(timeout, 2))

  defp commit_slack_ms(_default_or_infinity), do: @commit_slack_ms

  defp locking(fun, step) when is_function(fun, 0) do
    fn ->
      take_write_lock!(step)
      fun.()
    end
  end

  defp locking(fun, step) when is_function(fun, 1) do
    fn repo ->
      take_write_lock!(step)
      fun.(repo)
    end
  end

  # Ecto's transaction accepts a fun or a Multi and nothing else, so what is
  # not a fun is the Multi; matching its struct would break its opaque type.
  defp locking(multi, step) do
    Ecto.Multi.new()
    |> Ecto.Multi.run(:arca_lock, fn _repo, _changes -> {:ok, take_write_lock!(step)} end)
    |> Ecto.Multi.append(multi)
  end

  # The write lands on Ecto's migrations table: the migrator creates it
  # before it opens the first migration's transaction, so it is there for
  # every transaction this hook sees, the baseline migration's included.
  # `WHERE 0` touches no row, and SQLite takes the lock before planning it.
  #
  # A caller whose connection the pool will close at an absolute deadline
  # (`:pool_deadline`, in `System.monotonic_time(:millisecond)`) names it,
  # and the wait is cut so that it ends, with the caller's own writes and
  # the commit, before the pool acts: a lock quantum, the pause and the
  # commit's fsync all fit inside `@commit_slack_ms`. A caller whose own
  # `timeout:` is under twice that keeps half of it instead, so its attempt
  # still comes. No attempt outlasts the wait: each one's wait inside the
  # driver, and each pause between them, is cut to the time left, so the
  # step has left the driver before the pool can act: the caller is
  # answered its own busy timeout and the pool keeps its connection. A pool
  # that acts first closes the connection, which it then opens again, and
  # the caller is answered `DBConnection.ConnectionError` instead. The close
  # does not land under the statement: the driver's close takes the
  # connection's lock, which a statement holds while it steps or waits, so
  # it waits for the statement to return. Nor does the pool's disconnect
  # cut this wait short: its cancel ends a wait in the driver's own busy
  # handler, and the `PRAGMA busy_timeout` here puts SQLite's own in its
  # place on this connection, which sleeps out the quantum. So the step
  # leaves the driver one slack before the pool's deadline, and a stall
  # longer than the slack, in the caller's own statements or the commit,
  # lets the pool act first, which closes the connection once the statement
  # returns and opens it again. Out of the
  # slack before the first attempt — a wait for the connection itself took
  # the time — the step raises at once and touches no lock. The pool's
  # deadline counts from the checkout request, so no fixed margin above the
  # busy timeout could promise this on its own.
  #
  # The turn and the lock share one absolute deadline: time spent waiting
  # for the turn is time the lock wait no longer has.
  defp take_write_lock!({pool_deadline, slack_ms, turn}) do
    config = config()
    deadline_ms = lock_wait_ms(busy_timeout_ms(config), pool_deadline, slack_ms)

    if deadline_ms <= 0,
      do: raise(Arca.Repo.BusyTimeoutError, deadline_ms: 0)

    deadline = System.monotonic_time(:millisecond) + deadline_ms
    take_turn!(turn, deadline, deadline_ms)

    source = config[:migration_source] || "schema_migrations"
    statement = ~s(UPDATE "#{source}" SET version = version WHERE 0)
    query!("PRAGMA busy_timeout = #{@quantum_ms}", [], log: false)

    try do
      attempt_write_lock(statement, deadline, deadline_ms, @quantum_ms)
    after
      query!("PRAGMA busy_timeout = #{busy_timeout_ms(config)}", [], log: false)
    end
  end

  defp take_turn!(nil, _deadline, _deadline_ms), do: :ok

  defp take_turn!(kind, deadline, deadline_ms) do
    if Arca.WriteTurn.enabled?(), do: turn!(kind, deadline, deadline_ms), else: :ok
  end

  defp turn!(kind, deadline, deadline_ms) do
    case write_order() do
      nil -> :ok
      server -> turn!(server, kind, deadline, deadline_ms)
    end
  end

  defp turn!(server, kind, deadline, deadline_ms) do
    case Arca.WriteTurn.acquire(kind, deadline, server) do
      {:ok, _turn} ->
        :ok

      {:error, :timeout} ->
        raise Arca.Repo.BusyTimeoutError, deadline_ms: deadline_ms

      {:error, :capacity} ->
        raise Arca.WriteTurn.CapacityError
    end
  end

  # The write order of the bound instance's opening. A binding of a file
  # no opening here holds (a maintenance command's, `Arca.Instance.bound/3`)
  # has none: no writer of an opening runs on that file to be ordered.
  defp write_order do
    with {:ok, %Prima.Instance{} = instance, _role} <- Arca.Instance.binding(),
         true <- Arca.Instance.open?(instance) do
      Arca.Instance.via(instance, Arca.WriteTurn)
    else
      _no_opening -> nil
    end
  end

  defp lock_wait_ms(busy_ms, nil, _slack_ms), do: busy_ms

  defp lock_wait_ms(busy_ms, pool_deadline, slack_ms) do
    min(busy_ms, pool_deadline - System.monotonic_time(:millisecond) - slack_ms)
  end

  # `quantum` is the connection's busy timeout as this step last set it.
  defp attempt_write_lock(statement, deadline, deadline_ms, quantum) do
    quantum = within_deadline!(quantum, deadline, deadline_ms)

    case query(statement, [], log: false) do
      {:ok, _result} ->
        :acquired

      {:error, %Exqlite.Error{message: message}} when message in @busy ->
        left = time_left!(deadline, deadline_ms)
        Process.sleep(min(Enum.random(@pause_ms), left))
        attempt_write_lock(statement, deadline, deadline_ms, quantum)

      {:error, error} ->
        raise error
    end
  end

  # The attempt's wait inside the driver, cut to the time left when a whole
  # quantum would outlast it, so the attempt has answered before the
  # deadline.
  defp within_deadline!(quantum, deadline, deadline_ms) do
    case time_left!(deadline, deadline_ms) do
      left when left >= quantum ->
        quantum

      left ->
        query!("PRAGMA busy_timeout = #{left}", [], log: false)
        left
    end
  end

  defp time_left!(deadline, deadline_ms) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left > 0 -> left
      _gone -> raise Arca.Repo.BusyTimeoutError, deadline_ms: deadline_ms
    end
  end

  @doc """
  How long a transaction waits for the write lock before it
  raises: the pool's configured `:busy_timeout`, which is also each
  connection's own wait for a statement outside a transaction.
  """
  @spec busy_timeout_ms() :: pos_integer()
  def busy_timeout_ms, do: busy_timeout_ms(config())

  defp busy_timeout_ms(config), do: config[:busy_timeout] || @default_busy_timeout_ms

  @doc "Where this application's migrations live."
  @spec migrations_path() :: String.t()
  def migrations_path, do: Application.app_dir(:arca, "priv/repo/migrations")
end
