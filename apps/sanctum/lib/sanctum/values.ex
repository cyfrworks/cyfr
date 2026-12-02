# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Values do
  @moduledoc """
  The values each open CYFR handed Sanctum at its opening (`Sanctum.open/2`):
  its addresses, its exposure, its keyring and its setup token, and the
  cipher keys derived from that keyring on first use.

  One row per CYFR, keyed by its id and holding the activation that handed
  it over; a read names the instance and answers only for that activation,
  so an ended opening's values are no one's. Both tables are created by
  `Sanctum.Supervisor`'s start and owned by the application master, so they
  outlive every process that reads them, as the invoke-budget slots do.

  Neither table is ever printed: a row holds key material, and nothing here
  logs, raises or inspects one.
  """

  @values __MODULE__
  @keys Module.concat(__MODULE__, Keys)

  @typedoc "What a CYFR hands over at its opening, validated by `Sanctum.open/2`."
  @type t :: %{
          addresses: %{
            private: String.t() | nil,
            browser: {:tailnet | :domain | :proxy, String.t()} | nil
          },
          exposure: :public | :private,
          keyring: %{primary: String.t(), keys: %{String.t() => binary()}},
          setup_token: String.t() | nil
        }

  @doc false
  @spec ensure_tables() :: :ok
  def ensure_tables do
    for table <- [@values, @keys], :ets.whereis(table) == :undefined do
      :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  end

  @doc false
  @spec put(Prima.Instance.t(), t()) :: :ok
  def put(%Prima.Instance{id: id, activation: activation}, values) do
    # A new activation of the same CYFR replaces the last one's values, and
    # no key derived under the last one survives it.
    :ets.match_delete(@keys, {{id, :_, :_, :_}, :_})
    :ets.insert(@values, {id, activation, values})
    :ok
  end

  @doc false
  @spec drop(Prima.Instance.t()) :: :ok
  def drop(%Prima.Instance{id: id, activation: activation}) do
    :ets.match_delete(@values, {id, activation, :_})
    :ets.match_delete(@keys, {{id, activation, :_, :_}, :_})
    :ok
  end

  @doc """
  The values `instance`'s opening handed over, or `:error` when none were,
  or the activation that did has ended.
  """
  @spec fetch(Prima.Instance.t()) :: {:ok, t()} | :error
  def fetch(%Prima.Instance{id: id, activation: activation}) do
    case :ets.lookup(@values, id) do
      [{^id, ^activation, values}] -> {:ok, values}
      _none -> :error
    end
  end

  @doc """
  The values of `instance`, raising `ArgumentError` naming the CYFR's id
  alone when it handed none over.
  """
  @spec fetch!(Prima.Instance.t()) :: t()
  def fetch!(%Prima.Instance{id: id} = instance) do
    case fetch(instance) do
      {:ok, values} ->
        values

      :error ->
        raise ArgumentError, "the CYFR #{id} handed Sanctum no values, or its opening ended"
    end
  end

  @doc false
  # A derived cipher key of `instance`, memoized for its activation.
  @spec derived(Prima.Instance.t(), String.t(), atom(), (-> binary())) :: binary()
  def derived(%Prima.Instance{id: id, activation: activation}, label, purpose, derive) do
    key = {id, activation, label, purpose}

    case :ets.lookup(@keys, key) do
      [{^key, dk}] ->
        dk

      [] ->
        dk = derive.()
        :ets.insert(@keys, {key, dk})
        dk
    end
  end
end
