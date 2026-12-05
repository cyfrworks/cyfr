# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Repo.Adapter do
  @moduledoc """
  `Arca.Repo`'s adapter: `Ecto.Adapters.SQLite3`, every function of which
  this answers by calling it, except that `init/1` starts each pool on
  `Arca.Repo.Connection` in place of `Exqlite.Connection`, so a stopped
  pool has closed its file (that module says when, and what it leans on),
  and that `transaction/3` runs an outermost transaction under
  `Arca.Repo.committing/1`, so what its writes gave `Arca.Repo.after_commit/2`
  runs once it commits. A child spec of another shape than the one it
  expects refuses the start, saying so, rather than starting a pool on
  exqlite's own connection.
  """

  @sqlite Ecto.Adapters.SQLite3

  @behaviours [
    Ecto.Adapter,
    Ecto.Adapter.Queryable,
    Ecto.Adapter.Schema,
    Ecto.Adapter.Transaction,
    Ecto.Adapter.Migration,
    Ecto.Adapter.Storage,
    Ecto.Adapter.Structure
  ]

  for behaviour <- @behaviours, do: @behaviour(behaviour)

  @callbacks Enum.flat_map(@behaviours, & &1.behaviour_info(:callbacks))

  # The repo's functions ecto_sqlite3 adds to it (`query/3` and the rest).
  # Its macro ignores the environment it is handed.
  @impl Ecto.Adapter
  defmacro __before_compile__(env) do
    quote do
      require Ecto.Adapters.SQLite3
      Ecto.Adapters.SQLite3.__before_compile__(unquote(Macro.escape(env)))
    end
  end

  for {name, arity} <- @sqlite.__info__(:functions),
      name not in [:init, :rollback, :transaction] do
    args = Macro.generate_arguments(arity, __MODULE__)
    if {name, arity} in @callbacks, do: @impl(true), else: @doc(false)
    defdelegate unquote(name)(unquote_splicing(args)), to: @sqlite
  end

  # It never returns: it throws to the transaction it ends, as the
  # callback says.
  @impl Ecto.Adapter.Transaction
  @spec rollback(Ecto.Adapter.adapter_meta(), term()) :: no_return()
  defdelegate rollback(adapter_meta, value), to: @sqlite

  @impl Ecto.Adapter.Transaction
  def transaction(adapter_meta, opts, fun) do
    if @sqlite.in_transaction?(adapter_meta),
      do: @sqlite.transaction(adapter_meta, opts, fun),
      else: Arca.Repo.committing(fn -> @sqlite.transaction(adapter_meta, opts, fun) end)
  end

  @impl Ecto.Adapter
  def init(config) do
    {:ok, child_spec, meta} = @sqlite.init(config)
    {:ok, closing(child_spec), meta}
  end

  defp closing(
         %{start: {module, fun, [{Exqlite.Connection, %DBConnection.SensitiveData{} = options}]}} =
           spec
       ),
       do: %{spec | start: {module, fun, [{Arca.Repo.Connection, options}]}}

  defp closing(_spec) do
    raise ArgumentError,
          "the SQLite pool's child spec does not name Exqlite.Connection where Arca.Repo.Adapter " <>
            "expects it, so its pools would not close their files when they stop"
  end
end
