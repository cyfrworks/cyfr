# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Repo.Errors do
  @moduledoc """
  The database's errors, named once for rescue clauses, so a call site
  names no driver, and the entry of a public function that queries
  (`on_file/3`): bound to its CYFR's file, those errors rescued.
  """

  @db_errors [
    Ecto.QueryError,
    DBConnection.ConnectionError,
    Exqlite.Error,
    Arca.Repo.BusyTimeoutError
  ]

  @doc """
  Returns the list of database error modules for use in rescue clauses:
  the driver's own, and `Arca.Repo.BusyTimeoutError` for a transaction
  that could not take SQLite's write lock in time.

  ## Example

      rescue
        e in Arca.Repo.Errors.db_errors() ->
          handle_db_error(e)
  """
  defmacro db_errors, do: Macro.escape(@db_errors)

  @doc """
  Run `fun`, mapping any database-adapter error to
  `{:error, :database_error}` — the one row-plane spelling of "the store
  could not answer" at a storage entry point. `tag` names the caller in
  the log line.
  """
  @spec with_db_rescue(String.t(), (-> result)) :: result | {:error, :database_error}
        when result: term()
  def with_db_rescue(tag, fun) when is_binary(tag) and is_function(fun, 0) do
    fun.()
  rescue
    e in db_errors() ->
      require Logger
      Logger.error("[#{tag}] database error: #{Exception.message(e)}")
      {:error, :database_error}
  end

  @doc """
  Like `with_db_rescue/2`, but answers `default` instead of
  `{:error, :database_error}` when the store cannot answer.

  Default-returning reads may produce an empty result during an outage.
  Document the effect of that fallback at the call site. Reads governing
  admission, caps, or archival must use `with_db_rescue/2` and refuse.
  """
  @spec with_db_rescue(String.t(), default, (-> result)) :: result | default
        when result: term(), default: term()
  def with_db_rescue(tag, default, fun) when is_binary(tag) and is_function(fun, 0) do
    fun.()
  rescue
    e in db_errors() ->
      require Logger
      Logger.error("[#{tag}] database error: #{Exception.message(e)}")
      default
  end

  @doc """
  `with_db_rescue/2` bound to the file of `subject`'s CYFR: an actor's
  instance, or the instance itself (`Arca.Instance.bind/2`). The one
  entry of a public Arca function that queries: `{:error,
  :instance_closed}` before any checkout when that opening is not open
  here.
  """
  @spec on_file(Prima.Actor.t() | Prima.Instance.t(), String.t(), (-> result)) ::
          result | {:error, :database_error | :instance_closed}
        when result: term()
  def on_file(subject, tag, fun) when is_binary(tag) and is_function(fun, 0),
    do: Arca.Instance.bind(instance!(subject), fn -> with_db_rescue(tag, fun) end)

  @doc """
  `with_db_rescue/3` bound to the file of `subject`'s CYFR: `default`
  also when that opening is not open here, as when its store cannot
  answer, with nothing checked out. For a read whose answer is a bare
  value; the same rule as `with_db_rescue/3`'s holds for which reads may
  fall back.
  """
  @spec on_file(Prima.Actor.t() | Prima.Instance.t(), String.t(), default, (-> result)) ::
          result | default
        when result: term(), default: term()
  def on_file(subject, tag, default, fun) when is_binary(tag) and is_function(fun, 0) do
    case Arca.Instance.bind(instance!(subject), fn ->
           {:bound, with_db_rescue(tag, default, fun)}
         end) do
      {:bound, answer} -> answer
      {:error, :instance_closed} -> default
    end
  end

  @doc """
  The CYFR `subject` names: an actor's instance, or the instance itself.
  Raises `FunctionClauseError` for anything else.
  """
  @spec instance!(Prima.Actor.t() | Prima.Instance.t()) :: Prima.Instance.t()
  def instance!(%Prima.Actor{instance: %Prima.Instance{} = instance}), do: instance
  def instance!(%Prima.Instance{} = instance), do: instance

  @doc """
  Returns true if the exception represents a unique constraint violation
  (SQLite's `UNIQUE constraint failed`).
  """
  @spec unique_constraint_violation?(Exception.t()) :: boolean()
  def unique_constraint_violation?(exception),
    do: String.contains?(Exception.message(exception), "UNIQUE constraint failed")
end

defmodule Arca.Repo.BusyTimeoutError do
  @moduledoc """
  A transaction that could not take the database's one write lock
  before the pool's busy timeout ran out.

  Raised at the transaction's start, before any of the caller's work
  runs, so it rolls back nothing but the attempt. The message names the
  deadline and never the statement.
  """

  defexception [:deadline_ms]

  @impl true
  def message(%__MODULE__{deadline_ms: deadline_ms}),
    do: "the database write lock was not acquired within #{deadline_ms} ms"
end
