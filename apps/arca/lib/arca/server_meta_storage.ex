# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ServerMetaStorage do
  @moduledoc """
  The server's own facts, one row per key (`Arca.Schemas.ServerMeta`), and
  the clock every lease in this database is compared against.

  No tenant and no cache: every reader wants the row as it is now, and
  the writers that matter — the schema and keyring fingerprints at boot —
  need the write to be conditional. `put_new/3` records a fact only if
  nobody has; `compare_and_put/4` replaces it only if it still reads what
  the caller saw. Both are one statement, so two boots racing the same row
  cannot both believe they wrote it.

  ## The lease clock

  `now!/0` is the one clock a lease decision in this database is taken
  on, and every stored instant a lease is compared against is written
  from it.
  """

  import Ecto.Query

  alias Arca.Schemas.ServerMeta

  @doc "The value under `key` in `instance`'s file, or `{:error, :not_found}`."
  @spec get(Prima.Instance.t(), String.t()) ::
          {:ok, String.t()} | {:error, :not_found | :database_error | :instance_closed}
  def get(%Prima.Instance{} = instance, key) when is_binary(key),
    do: Arca.Instance.bind(instance, fn -> get(key) end)

  # `get/2` as a step of a binding already open (the opening's schema and
  # keyring checks, an owned write): not an export; it asserts the binding.
  @doc false
  @spec get(String.t()) :: {:ok, String.t()} | {:error, :not_found | :database_error}
  def get(key) when is_binary(key) do
    Arca.Repo.Errors.bound!()

    Arca.Repo.Errors.with_db_rescue("Arca.ServerMetaStorage.get", fn ->
      case Arca.Repo.get(ServerMeta, key) do
        nil -> {:error, :not_found}
        %ServerMeta{value: value} -> {:ok, value}
      end
    end)
    |> Arca.Data.project()
  end

  @doc "When the value under `key` in `instance`'s file was written, or `{:error, :not_found}`."
  @spec written_at(Prima.Instance.t(), String.t()) ::
          {:ok, DateTime.t()} | {:error, :not_found | :database_error | :instance_closed}
  def written_at(%Prima.Instance{} = instance, key) when is_binary(key) do
    Arca.Repo.Errors.on_file(instance, "Arca.ServerMetaStorage.written_at", fn ->
      case Arca.Repo.get(ServerMeta, key) do
        nil -> {:error, :not_found}
        %ServerMeta{updated_at: at} -> {:ok, at}
      end
    end)
  end

  @doc "Record `value` under `key` in `instance`'s file only if no row exists yet."
  @spec put_new(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, :recorded} | {:error, :exists | :database_error | :instance_closed}
  def put_new(%Prima.Instance{} = instance, key, value) when is_binary(key) and is_binary(value),
    do: Arca.Instance.bind(instance, fn -> put_new(key, value) end)

  # `put_new/3` as a step of a binding already open (the opening's schema and
  # keyring checks, an owned write): not an export; it asserts the binding.
  @doc false
  @spec put_new(String.t(), String.t()) :: {:ok, :recorded} | {:error, :exists | :database_error}
  def put_new(key, value) when is_binary(key) and is_binary(value) do
    Arca.Repo.Errors.bound!()

    Arca.Repo.Errors.with_db_rescue("Arca.ServerMetaStorage.put_new", fn ->
      row = %{key: key, value: value, updated_at: DateTime.utc_now()}

      case Arca.Repo.insert_all(ServerMeta, [row], on_conflict: :nothing) do
        {1, _} -> {:ok, :recorded}
        {0, _} -> {:error, :exists}
      end
    end)
    |> Arca.Data.project()
  end

  @doc "Replace the value under `key` in `instance`'s file only if it still reads `expected`."
  @spec compare_and_put(Prima.Instance.t(), String.t(), String.t(), String.t()) ::
          :ok | {:error, :stale | :database_error | :instance_closed}
  def compare_and_put(%Prima.Instance{} = instance, key, expected, value)
      when is_binary(key) and is_binary(expected) and is_binary(value),
      do: Arca.Instance.bind(instance, fn -> compare_and_put(key, expected, value) end)

  # `compare_and_put/4` as a step of a binding already open (the opening's schema and
  # keyring checks, an owned write): not an export; it asserts the binding.
  @doc false
  @spec compare_and_put(String.t(), String.t(), String.t()) ::
          :ok | {:error, :stale | :database_error}
  def compare_and_put(key, expected, value)
      when is_binary(key) and is_binary(expected) and is_binary(value) do
    Arca.Repo.Errors.bound!()

    Arca.Repo.Errors.with_db_rescue("Arca.ServerMetaStorage.compare_and_put", fn ->
      now = DateTime.utc_now()

      {count, _} =
        from(m in ServerMeta, where: m.key == ^key and m.value == ^expected)
        |> Arca.Repo.update_all(set: [value: value, updated_at: now])

      if count == 1, do: :ok, else: {:error, :stale}
    end)
    |> Arca.Data.project()
  end

  @doc """
  The database's lease clock. The file has one writer, the BEAM that
  holds it, so the BEAM's clock is the database's and the answer costs
  nothing.
  """
  @spec now!() :: DateTime.t()
  def now!, do: DateTime.utc_now()
end
