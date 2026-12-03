# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Test.Hosted do
  @moduledoc """
  Hosted CYFRs for the resolver's, the opener's, the waker's and the idle
  closer's tests, made as the operator's create makes them: the row
  `creating`, a keyring, the file, then the row `closed`. Each one's
  address is `https://<label>.hosting.test` (`Enterprise.Test.Hosting.route/1`).
  Run inside a test that started the tree (`Enterprise.Test.Hosting.start!/1`).
  """

  import ExUnit.Assertions

  alias Enterprise.Hosting.{Index, Layout, Opener, Row}

  @doc "A hosted CYFR at `label`'s address, its file made and its row `closed`."
  @spec closed!(String.t()) :: Row.t()
  def closed!(label) do
    row = creating!(label)
    places = Layout.places(row.id)
    :ok = Layout.write_keyring(row.id, keyring())

    :ok =
      Arca.Instance.Offline.create(
        %Arca.Instance.Target{database: places.database, storage: {:local, places.storage}},
        row.id
      )

    {:ok, row} = Index.transition(row.id, :closed)
    row
  end

  @doc "A row `creating` at `label`'s address, with no secret and no file."
  @spec creating!(String.t()) :: Row.t()
  def creating!(label) do
    id = Prima.Instance.new_id()
    manifest = %{"kind" => "create", "places" => %{}, "started_at" => "2026-12-03T00:00:00Z"}
    {:ok, row} = Index.insert_creating(id, "https://#{label}.hosting.test", manifest)
    row
  end

  @doc """
  A hosted CYFR at `label`'s address, opened by the opener and seeded with
  the suite's seed, so every CYFR made here holds the same local ids.
  """
  @spec opened!(String.t()) :: Prima.Instance.t()
  def opened!(label) do
    row = closed!(label)
    assert {:ok, instance} = Opener.open(row.id)
    :ok = Arca.Test.SuiteBoot.seed!(instance)
    instance
  end

  @doc "A ring of one fresh key, as the operator's create writes one."
  @spec keyring() :: %{primary: String.t(), keys: %{String.t() => binary()}}
  def keyring, do: %{primary: "k", keys: %{"k" => :crypto.strong_rand_bytes(32)}}

  @doc "`instance`'s file's value under `key` in `server_meta`, through its pool."
  @spec meta(Prima.Instance.t(), String.t()) :: String.t() | nil
  def meta(instance, key) do
    Arca.Instance.bind(instance, fn ->
      case Arca.Repo.query!("SELECT value FROM server_meta WHERE key = ?1", [key]) do
        %{rows: [[value]]} -> value
        %{rows: []} -> nil
      end
    end)
  end

  @doc "`value` written under `key` in `instance`'s file's `server_meta`."
  @spec put_meta!(Prima.Instance.t(), String.t(), String.t()) :: :ok
  def put_meta!(instance, key, value) do
    Arca.Instance.bind(instance, fn ->
      Arca.Repo.query!(
        "INSERT INTO server_meta (key, value, updated_at) VALUES (?1, ?2, ?3) " <>
          "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        [key, value, DateTime.to_iso8601(DateTime.utc_now())]
      )
    end)

    :ok
  end

  @doc "A manifest of a removal of `id`, as the operator's remove writes one."
  @spec removal(Prima.Instance.id()) :: map()
  def removal(id) do
    places = Layout.places(id)

    %{
      "kind" => "remove",
      "places" => %{
        "folder" => places.folder,
        "database" => places.database,
        "storage" => places.storage,
        "secrets" => places.secrets
      },
      "started_at" => DateTime.to_iso8601(DateTime.utc_now())
    }
  end
end
