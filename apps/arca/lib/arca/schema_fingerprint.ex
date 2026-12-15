# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SchemaFingerprint do
  @moduledoc """
  Which schema this database was built from.

  The schema is one baseline migration that every schema change edits, so
  a database created from an earlier version of it still records the
  baseline as applied and would otherwise run stale. The fingerprint is the
  digest of the migration sources this release carries. The baseline
  records it in `server_meta` as it builds the schema; `verify!/0` compares
  that record with this release's and refuses a database built from any
  other version. There is no upgrade path: the refusal says nothing in the
  database was changed, how the version that made it is put back, then how to
  start a new one.

  Verified at every opening of a file, whether the opening migrated it or
  an operator did, as its first read of a row (`Arca.Instance`, with the
  tenant-table roster), and by `Cyfr.Release.migrate/0`.
  """

  require Logger

  @key "schema_fingerprint"
  @migrations_dir Path.expand("../../priv/repo/migrations", __DIR__)
  # arca:bypass-ok=C — compile-time read of the tracked migration sources.
  @migrations @migrations_dir |> Path.join("*.exs") |> Path.wildcard() |> Enum.sort()

  for path <- @migrations, do: @external_resource(path)

  # arca:bypass-ok=C — compile-time read of the tracked migration sources.
  @fingerprint @migrations
               |> Enum.map_join(fn path -> Path.basename(path) <> "\n" <> File.read!(path) end)
               |> Prima.Digest.sha256_hex()

  @doc "The `server_meta` key the fingerprint is recorded under."
  @spec key() :: String.t()
  def key, do: @key

  @doc "The fingerprint of the migrations this release carries."
  @spec current() :: String.t()
  def current, do: @fingerprint

  @doc """
  Compare the database's recorded fingerprint with this release's.

  `:ok` when they agree; `{:error, message}` when the database was built
  from a different schema, records none, or cannot be read. The message
  is the refusal, naming `database`, the file read: by default the one
  `Arca.Repo`'s configuration names. Only a schema that differs, or no
  record of one, says how to start a new file: a fingerprint
  that could not be read shows no mismatch, so that refusal says the file
  could not be read and nothing more.
  """
  @spec verify(Path.t()) :: :ok | {:error, String.t()}
  def verify(database \\ configured()) do
    case Arca.ServerMetaStorage.get(@key) do
      {:ok, @fingerprint} ->
        :ok

      {:ok, recorded} ->
        {:error,
         "[Arca] FATAL: #{database} was made by another version of CYFR: it was built from a " <>
           "different schema (#{recorded}), and this release's schema is #{@fingerprint}. " <>
           "Nothing in it was changed, and running that version again opens it: put its cyfr " <>
           "back with 'cyfr update --version <its release>', then run 'cyfr up --force'. " <>
           "There is no upgrade path between them. " <> start_anew()}

      {:error, :not_found} ->
        {:error,
         "[Arca] FATAL: #{database} records no schema fingerprint, so this release cannot tell " <>
           "which version of CYFR made it and does not open it; this release's schema is " <>
           "#{@fingerprint}. Nothing in it was changed. " <> start_anew()}

      {:error, reason} ->
        Logger.error("[Arca.SchemaFingerprint] the fingerprint read failed: #{inspect(reason)}")

        {:error,
         "[Arca] FATAL: the schema fingerprint of #{database} could not be read. " <>
           "Check that the file is readable and not held by another program, then restart."}
    end
  end

  @doc "`verify/1`, raising the refusal."
  @spec verify!(Path.t()) :: :ok
  def verify!(database \\ configured()) do
    case verify(database) do
      :ok -> :ok
      {:error, message} -> raise message
    end
  end

  defp configured, do: Application.get_env(:arca, Arca.Repo, [])[:database] || "the database"

  defp start_anew do
    "To start with a new database instead, move this file and its -wal and -shm files away " <>
      "and restart: the new one holds nothing of what is in them."
  end
end
