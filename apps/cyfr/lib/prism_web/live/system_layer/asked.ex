# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.SystemLayer.Asked do
  @moduledoc """
  The changes this server's pages asked for that still wait on a fresh
  confirmation, by their record's ref: the page's process, its session
  (by the token's hash), the page's name, whether the change's values
  lived in the page's form, and the record's expiry. No argument, typed
  value or secret is held here.

  So a confirmation given after its page was left is never dropped in
  silence (`PrismWeb.SystemLayer`): a page of the same session that hears
  the record confirmed takes the entry, once and only while the page
  that asked is gone, cancels the record and says nothing was changed and
  where to ask again. An entry leaves when its page lets the ask go, when
  it is taken, or past its record's expiry. Nothing is stored: a restart
  leaves none.
  """

  use GenServer

  @table __MODULE__

  @typedoc "What a page left: its name, and whether the change's values lived in its form."
  @type left :: %{page: String.t() | nil, form: boolean()}

  @doc false
  def start_link(_arg), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    _table = :ets.new(@table, [:named_table, :public, :set])
    {:ok, nil}
  end

  @doc """
  The calling page asks for the change `ref` names, in the session whose
  token hashes to `session`, until `expires_at` (Unix milliseconds):
  `left` is what a page of that session needs once it is gone. Entries
  past their expiry leave as one is put.
  """
  @spec put(String.t(), binary(), non_neg_integer(), left()) :: :ok
  def put(ref, session, expires_at, %{} = left)
      when is_binary(ref) and is_binary(session) and is_integer(expires_at) do
    now = System.os_time(:millisecond)
    _gone = :ets.select_delete(@table, [{{:_, :_, :_, :"$1", :_}, [{:<, :"$1", now}], [true]}])
    true = :ets.insert(@table, {ref, session, self(), expires_at, left})
    :ok
  end

  @doc "The page let the ask `ref` go."
  @spec drop(String.t()) :: :ok
  def drop(ref) when is_binary(ref) do
    true = :ets.delete(@table, ref)
    :ok
  end

  @doc """
  What the page that asked for `ref` left, taken once by a page of the
  same `session`, only while the page that asked is gone and the record
  has not expired; `:none` otherwise.
  """
  @spec take_left(String.t(), binary() | nil) :: {:ok, left()} | :none
  def take_left(ref, session) when is_binary(ref) and is_binary(session) do
    now = System.os_time(:millisecond)

    with [{^ref, ^session, pid, expires_at, left}] <- :ets.lookup(@table, ref),
         false <- Process.alive?(pid),
         true <- expires_at > now,
         1 <- :ets.select_delete(@table, [{{ref, session, pid, :_, :_}, [], [true]}]) do
      {:ok, left}
    else
      _held_or_gone -> :none
    end
  end

  def take_left(_ref, _session), do: :none
end
