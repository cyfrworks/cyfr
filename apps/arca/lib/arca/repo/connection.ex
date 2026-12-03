# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Repo.Connection do
  @moduledoc """
  The connection of every pool of `Arca.Repo` (`Arca.Repo.Adapter`):
  `Exqlite.Connection`, whose every callback this answers, with one
  difference. When a pool stops with no client of it in the middle of a
  query, no handle of this BEAM holds the file or its WAL once the stop
  has returned, so the caller may delete or overwrite the file at once.
  That is every `Arca.Instance.Offline` operation (one caller, finished)
  and every close that counted its tickets to none before it stopped the
  owner.

  A client cut off in the middle of a query by its pool's stop may keep
  the file open until that client ends or collects: SQLite defers the
  close of a handle while a statement of it lives (`sqlite3_close_v2`),
  and that statement is the client's, freed with its memory.

  As shipped, a stopping pool kills its connections, and the handle is
  closed later, by exqlite's resource destructor when the dead process's
  memory is reclaimed, and later still while any statement of it lives in
  a living process, which exqlite leaves to the garbage collector. So:

    * the connection traps exits, so the pool's shutdown runs
      `disconnect/2` in its own process, which closes the handle before it
      exits; the pool waits for that exit before its stop returns;
    * a statement is released as soon as the callback that prepared it
      has answered; a stream's statement is released when the stream
      ends, and `disconnect/2` releases those of streams still open;
    * a query that fails, one the stop cut short among them, leaves its
      statement in its caller's memory alone: the caller collects its
      garbage before the failure is answered.

  It leans on three things of the libraries (db_connection 2.10.3,
  ecto_sqlite3 0.26.0 and exqlite 0.43.0), any of which an upgrade can
  change:

    * the pool runs `disconnect/2` from `terminate` when it stops a
      connection that trapped exits in `connect/1`, a documented
      behaviour (`c:DBConnection.disconnect/2`: "To have the same happen
      on unexpected shutdowns, you may trap exits from the `connect`
      callback");
    * ecto_sqlite3's pool child spec names `Exqlite.Connection` once in
      its start arguments, where `Arca.Repo.Adapter` puts this module, an
      internal shape;
    * exqlite prepares a new statement at every execute and never steps
      one it answered before, so a statement may be released once its
      callback has answered, an internal behaviour.

  `Arca.Repo.ConnectionTest` is what catches an upgrade that reopens the
  gap.
  """

  @behaviour DBConnection

  alias Exqlite.Connection, as: Sqlite

  @enforce_keys [:sqlite]
  defstruct [:sqlite, cursors: []]

  @typedoc "Exqlite's state, and the statements of the streams still open."
  @type t :: %__MODULE__{sqlite: Sqlite.t(), cursors: [reference()]}

  @impl true
  def connect(options) do
    Process.flag(:trap_exit, true)

    with {:ok, sqlite} <- Sqlite.connect(options), do: {:ok, %__MODULE__{sqlite: sqlite}}
  end

  @impl true
  def disconnect(error, %__MODULE__{sqlite: sqlite, cursors: cursors}) do
    Enum.each(cursors, &Exqlite.Sqlite3.release(sqlite.db, &1))
    Sqlite.disconnect(error, sqlite)
  end

  @impl true
  def checkout(state), do: inner(state, &Sqlite.checkout/1)

  @impl true
  def ping(state), do: inner(state, &Sqlite.ping/1)

  @impl true
  def handle_begin(options, state), do: inner(state, &Sqlite.handle_begin(options, &1))

  @impl true
  def handle_commit(options, state), do: inner(state, &Sqlite.handle_commit(options, &1))

  @impl true
  def handle_rollback(options, state), do: inner(state, &Sqlite.handle_rollback(options, &1))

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
    |> collected()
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
        collected(other)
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

  # A statement exqlite prepared and then failed on (a query the close cut
  # short among them) is answered to no one and held only by this, the
  # caller's, process: collected now, so it is finalized now and a close
  # deferred on it completes.
  defp collected({:ok, _query, _result, _state} = answer), do: answer

  defp collected(answer) do
    :erlang.garbage_collect()
    answer
  end
end
