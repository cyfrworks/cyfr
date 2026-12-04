# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Repo.Connection do
  @moduledoc """
  The connection of every pool of `Arca.Repo` (`Arca.Repo.Adapter`):
  `Exqlite.Connection`, whose every callback this answers, with one
  difference. When a pool stops with no client of it in the middle of a
  query, no handle of this pool holds the file or its WAL once the stop
  has returned. That is every `Arca.Instance.Offline` operation (one
  caller, finished) and every close that counted its tickets to none
  before it stopped the owner.

  The stop also folds the write-ahead log into the file and removes
  `-wal` and `-shm` when it can: when no client of the pool was in the
  middle of a query, the pool's connections were the file's only
  handles, and the checkpoint succeeded. It does not fold when another
  handle is open on the file across the stop: a read-only one
  (`Arca.Repo.read_unopened/2`, as `Arca.Instance.built/1` uses it)
  cannot fold when it closes, and a read-only open of a stopped file
  makes an empty `-wal` and a `-shm` again. Nor when the checkpoint
  fails (a full disk, an I/O error): `disconnect/2` drops its answer,
  since its own answer goes to the stopping pool and no caller of the
  stop could act on it. In every such case no commit is lost: the rows
  are in the log, and the last close of the file's next writable opening
  folds it; a read-only one leaves it.

  So a stopped CYFR's database is `cyfr.db` with whatever `-wal` and
  `-shm` lie beside it. Nothing copies, moves or overwrites `cyfr.db`
  alone: a caller that deletes or overwrites the file takes the other
  two with it, as `Arca.Instance.Offline` does with a file it did not
  finish making, and as the backup does.

  A client cut off in the middle of a query by its pool's stop may keep
  the file open after the stop: SQLite defers the close of a handle while
  a statement of it lives (`sqlite3_close_v2`), and that statement is the
  client's, freed with its memory. A client that still holds it, a
  parked stream's continuation among them, keeps the file open through
  any collection, until it ends, or lets the statement go and collects.
  Such a stop may also leave the log unfolded: a statement of the handle
  a client left part-way through, a stream's among them, keeps the
  interrupt set, and an interrupted checkpoint stops.

  As shipped, a stopping pool kills its connections, and the handle is
  closed later, by exqlite's resource destructor when the dead process's
  memory is reclaimed, and later still while any statement of it lives in
  a living process, which exqlite leaves to the garbage collector. So:

    * the connection traps exits, so the pool's shutdown runs
      `disconnect/2` in its own process, which closes the handle before it
      exits; the pool waits for that exit before its stop returns;
    * `disconnect/2` folds the log into the file with a checkpoint
      before exqlite's own disconnect interrupts the handle and closes
      it: SQLite's last close folds the log and removes `-wal` and
      `-shm` only by a checkpoint, which an interrupt stops; one that
      finds the log folded has nothing to copy, and removes them. The
      checkpoint comes after a cancel of its own, which wakes a client's
      running query as exqlite's does, so the stop waits on that client no
      longer than the close alone would;
    * a statement is released as soon as the callback that prepared it
      has answered; a stream's statement is released when the stream
      ends, or at the latest when the transaction it was read in ends,
      though the stream's caller keeps it; so `disconnect/2` has nothing
      to release but the streams of a transaction still open when the
      pool stops;
    * a query that fails after its statement was made, one the stop cut
      short among them, leaves that statement in its caller's memory
      alone, where only a collection finalizes it: the caller collects its
      garbage before the failure is answered. Whether a failed query had
      made its statement is told by preparing it again, and a prepare an
      interrupt refuses, as a stopping pool's can, cannot be told from a
      statement made: such a failure collects too, even when its own
      prepare was the one refused, so the check errs toward collecting.

  It leans on four things of the libraries (db_connection 2.10.3,
  ecto_sqlite3 0.26.0, exqlite 0.43.0 and the SQLite 3.54.1 it carries),
  any of which an upgrade can change:

    * the pool runs `disconnect/2` from `terminate` when it stops a
      connection that trapped exits in `connect/1`, a documented
      behaviour (`c:DBConnection.disconnect/2`: "To have the same happen
      on unexpected shutdowns, you may trap exits from the `connect`
      callback"), and the pool's supervisor stops its connections one
      after another, so the last of them to close is the file's only
      handle when no other is open on it, an internal shape;
    * ecto_sqlite3's pool child spec names `Exqlite.Connection` once in
      its start arguments, where `Arca.Repo.Adapter` puts this module, an
      internal shape;
    * exqlite prepares a new statement at every execute and declare,
      never steps one it answered before, answers a stream's statement as
      its cursor, and refuses every prepare on a closed connection with
      `:connection_closed`, so a statement may be released once its
      callback has answered and a stream's at its transaction's end, an
      internal behaviour;
    * exqlite's disconnect runs its `:before_disconnect` hook, then
      interrupts the handle (`Exqlite.Sqlite3.cancel/1`) before it closes
      it; SQLite's checkpoint stops on an interrupt and
      skips its copy when the log is folded already, and a statement
      prepared while no other of the handle runs clears an earlier
      interrupt, internal behaviours.

  `Arca.Repo.ConnectionTest` is what catches an upgrade that reopens the
  gap.
  """

  @behaviour DBConnection

  alias Exqlite.Connection, as: Sqlite

  @enforce_keys [:sqlite]
  defstruct [:sqlite, cursors: []]

  @typedoc "Exqlite's state, and the statements of the streams opened since a transaction last ended."
  @type t :: %__MODULE__{sqlite: Sqlite.t(), cursors: [reference()]}

  @impl true
  def connect(options) do
    Process.flag(:trap_exit, true)

    with {:ok, sqlite} <- Sqlite.connect(options), do: {:ok, %__MODULE__{sqlite: sqlite}}
  end

  @impl true
  def disconnect(error, %__MODULE__{sqlite: sqlite, cursors: cursors}) do
    Enum.each(cursors, &Exqlite.Sqlite3.release(sqlite.db, &1))
    # Exqlite's order kept: its `:before_disconnect` hook runs first, run
    # here and not again. Then the log is folded in before exqlite's
    # disconnect interrupts the handle and closes it, after a cancel that
    # wakes a client's running query (the moduledoc says why); the
    # checkpoint's statement clears that interrupt when no other statement
    # of the handle is part-way through.
    if sqlite.before_disconnect, do: apply(sqlite.before_disconnect, [error, sqlite])
    :ok = Exqlite.Sqlite3.cancel(sqlite.db)
    _ = Exqlite.Sqlite3.execute(sqlite.db, "PRAGMA wal_checkpoint(PASSIVE)")
    Sqlite.disconnect(error, %{sqlite | before_disconnect: nil})
  end

  @impl true
  def checkout(state), do: inner(state, &Sqlite.checkout/1)

  @impl true
  def ping(state), do: inner(state, &Sqlite.ping/1)

  @impl true
  def handle_begin(options, state), do: inner(state, &Sqlite.handle_begin(options, &1))

  @impl true
  def handle_commit(options, state) do
    state
    |> inner(&Sqlite.handle_commit(options, &1))
    |> ended()
  end

  @impl true
  def handle_rollback(options, state) do
    state
    |> inner(&Sqlite.handle_rollback(options, &1))
    |> ended()
  end

  @impl true
  def handle_status(options, state), do: inner(state, &Sqlite.handle_status(options, &1))

  @impl true
  def handle_prepare(query, options, state) do
    state
    |> inner(&Sqlite.handle_prepare(query, options, &1))
    |> released()
  end

  @impl true
  def handle_execute(query, params, options, state) do
    state
    |> inner(&Sqlite.handle_execute(query, params, options, &1))
    |> released()
    |> collected(query)
  end

  @impl true
  def handle_close(query, options, state),
    do: inner(state, &Sqlite.handle_close(query, options, &1))

  @impl true
  def handle_declare(query, params, options, state) do
    case inner(state, &Sqlite.handle_declare(query, params, options, &1)) do
      {:ok, query, cursor, state} ->
        {:ok, query, cursor, %{state | cursors: [cursor | state.cursors]}}

      other ->
        collected(other, query)
    end
  end

  @impl true
  def handle_fetch(query, cursor, options, state),
    do: inner(state, &Sqlite.handle_fetch(query, cursor, options, &1))

  @impl true
  def handle_deallocate(query, cursor, options, state) do
    case inner(state, &Sqlite.handle_deallocate(query, cursor, options, &1)) do
      {:ok, result, state} ->
        {:ok, result, %{state | cursors: List.delete(state.cursors, cursor)}}

      other ->
        other
    end
  end

  # Exqlite's answer with its state, the last element of every answer but
  # a refused connect's, put back in this one's.
  defp inner(%__MODULE__{sqlite: sqlite} = state, fun) do
    answer = fun.(sqlite)
    last = tuple_size(answer) - 1
    put_elem(answer, last, %{state | sqlite: elem(answer, last)})
  end

  # The statement exqlite answered with, released once it has answered:
  # its rows are read, and the next execute prepares its own.
  defp released({:ok, %Exqlite.Query{ref: ref}, %__MODULE__{sqlite: sqlite}} = answer) do
    :ok = Exqlite.Sqlite3.release(sqlite.db, ref)
    answer
  end

  defp released({:ok, %Exqlite.Query{ref: ref}, _result, %__MODULE__{sqlite: sqlite}} = answer) do
    :ok = Exqlite.Sqlite3.release(sqlite.db, ref)
    answer
  end

  defp released(answer), do: answer

  # Once no transaction is open, every stream statement opened in one is
  # released, though a stream's caller keeps it: a stream is read in its
  # transaction, and a savepoint's end leaves the transaction's streams.
  defp ended(answer) do
    last = tuple_size(answer) - 1

    case elem(answer, last) do
      %__MODULE__{sqlite: %{transaction_status: :idle} = sqlite, cursors: [_ | _] = cursors} =
          state ->
        Enum.each(cursors, &Exqlite.Sqlite3.release(sqlite.db, &1))
        put_elem(answer, last, %{state | cursors: []})

      _state ->
        answer
    end
  end

  # A statement exqlite prepared and then failed on (a query the close cut
  # short among them) is answered to no one and held only by this, the
  # caller's, process: collected now, so it is finalized now and a close
  # deferred on it completes. A failed prepare made no statement.
  defp collected({:ok, _prepared, _result, _state} = answer, _query), do: answer

  defp collected(answer, query) do
    if made?(answer, query), do: :erlang.garbage_collect()
    answer
  end

  # Whether the failed callback had made its statement. SQLite refuses a
  # statement it cannot compile with the same error every time, so one
  # that prepares now, or is refused otherwise, was made before the
  # failure; a closed connection refuses every prepare, and so does an
  # interrupt, which a stopping pool's `disconnect/2` sets twice, the
  # second time while this may be preparing: neither says anything of the
  # one that failed.
  defp made?(
         {:error, %Exqlite.Error{message: message}, %__MODULE__{sqlite: sqlite}},
         %Exqlite.Query{statement: statement}
       ) do
    case Exqlite.Sqlite3.prepare(sqlite.db, IO.iodata_to_binary(statement)) do
      {:ok, ref} ->
        :ok = Exqlite.Sqlite3.release(sqlite.db, ref)
        true

      {:error, :connection_closed} ->
        true

      {:error, "interrupted"} ->
        true

      {:error, reason} ->
        to_string(reason) != message
    end
  end

  defp made?(_answer, _query), do: true
end
