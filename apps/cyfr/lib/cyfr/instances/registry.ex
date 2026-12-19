# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.Registry do
  @moduledoc """
  The host's registry of openings, unique keys: `{:owner, id}` names the
  owner of a CYFR's one opening, which callers in this BEAM asking for the
  same id join, and `{:gate, id}` its gate, whose value is
  `{activation, state}` so a gate's standing is read from the table and
  never by a call.
  """

  @doc false
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg), do: Registry.child_spec(keys: :unique, name: __MODULE__)

  @doc "The `:via` name of `key` in this registry, with `value` registered beside it."
  @spec via(term(), term()) :: {:via, Registry, {module(), term(), term()}}
  def via(key, value), do: {:via, Registry, {__MODULE__, key, value}}

  @doc """
  The live process registered under `key` and its value, or `:error`. The
  registry drops a dead process's key only once it has handled the exit,
  so a key whose process has already died is `:error` here too, and before
  the registry starts or after it stops every key is.
  """
  @spec lookup(term()) :: {:ok, pid(), term()} | :error
  def lookup(key) do
    case Registry.lookup(__MODULE__, key) do
      [{pid, value}] -> if Process.alive?(pid), do: {:ok, pid, value}, else: :error
      [] -> :error
    end
  rescue
    # Not started yet, or stopped with the tree.
    ArgumentError -> :error
  end

  @doc """
  Every live process registered under a key `{kind, id}`, as `{id, pid,
  value}`: a process that has already died is left out, as `lookup/1`
  leaves it out, and before the registry starts or after it stops there
  is none.
  """
  @spec live(:owner | :gate) :: [{term(), pid(), term()}]
  def live(kind) when kind in [:owner, :gate] do
    __MODULE__
    |> Registry.select([{{{kind, :"$1"}, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}])
    |> Enum.filter(fn {_id, pid, _value} -> Process.alive?(pid) end)
  rescue
    # Not started yet, or stopped with the tree: no opening is live.
    ArgumentError -> []
  end
end
