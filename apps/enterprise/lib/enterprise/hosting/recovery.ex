# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Recovery do
  @moduledoc """
  The recovery of the index's rows at each start of the hosting tree, a
  task after the index (`Enterprise.Hosting.Supervisor`): it runs once
  and ends, and runs again whenever the index starts again.

  Each row is recovered on its own, under its command claim
  (`Enterprise.Hosting.Index.claim_command/1`), the one an operator's
  command holds while it runs (`Enterprise.Hosting.Commands`): recovery
  takes a row's claim before it recovers the row and gives it back once
  the row is done, one row at a time, so a command asked meanwhile on
  that CYFR is refused `:command_under_way`. Under the claim it reads the
  row again and acts on that reading, never on the list it read at its
  start, in which a command since ended may have left the row stale. A
  row whose claim a running command holds is left to that command:
  recovery neither finishes nor undoes it, and marks it recovered, so a
  request reaches it once the command has ended. A recovered row is
  judged as follows:

    * a row with an operation in progress is handed to the operations'
      recovery (`Enterprise.Hosting.Operations.recover/1`), which finishes
      or undoes it from its manifest;
    * a `closed` row whose description cannot be built
      (`Enterprise.Hosting.Layout.description/1`: an unreadable keyring,
      a malformed token), or whose database is not a built CYFR's file
      (`Arca.Instance.built/1`, read-only: missing, unbuilt, half-made,
      another schema's, unopenable), is marked `failed`;
    * any other row is left as it is: an `open` row has a live opening, a
      `closed` one is opened by its next request or due time, and a
      `failed` one waits for the operator.

  A row whose recovery raises or answers an error is marked `failed` where
  its state allows it (a `creating` or `removing` row stays as it is, its
  operation recorded), and logged with its id and the shape of the
  reason, never a secret; the other rows go on. Every row is then marked
  recovered (`Enterprise.Hosting.Index.mark_recovered/1`), a failed one
  included, so a request reaches it, and only then.
  """

  use Task, restart: :transient

  require Logger
  require Prima.TestSeam

  alias Enterprise.Hosting.{Index, Layout, Row}

  @operations Enterprise.Hosting.Operations

  @doc false
  @spec start_link(term()) :: {:ok, pid()}
  def start_link(_arg), do: Task.start_link(__MODULE__, :run, [])

  @doc "Recover every row of the index, each on its own."
  @spec run() :: :ok
  def run do
    Enum.each(Index.rows(), fn %Row{id: id} ->
      :ok = Enterprise.Hosting.Step.reached(:recover_row)
      _recovered_or_left = claimed(id)
      :ok = Index.mark_recovered(id)
    end)
  end

  # The row recovered under its command claim, as it reads now (one that
  # has gone is not); one whose claim a running command holds is left.
  @spec claimed(Prima.Instance.id()) :: :recovered | :left
  defp claimed(id) do
    case Index.claim_command(id) do
      :ok ->
        try do
          with {:ok, row} <- Index.fetch(id),
               {:error, reason} <- recovered(row),
               do: failed(row, reason)

          :recovered
        after
          :ok = Index.release_command(id)
        end

      {:error, :command_under_way} ->
        :left
    end
  end

  defp recovered(row) do
    recover(row)
  rescue
    e -> {:error, e}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp recover(%Row{operation: operation} = row) when is_map(operation) do
    case apply(operations(), :recover, [row]) do
      :ok -> :ok
      {:error, _reason} = refused -> refused
    end
  end

  defp recover(%Row{state: :closed} = row) do
    case Layout.description(row) do
      {:ok, description} -> file(description.database)
      {:error, {field, _sentence}} -> {:error, {:description, field}}
    end
  end

  defp recover(%Row{}), do: :ok

  # The file judged as its next opening would find it, writing nothing;
  # a refusal names its kind alone, since its sentence names the path.
  defp file(database) do
    case Arca.Instance.built(database) do
      :ok -> :ok
      {:error, kind} when is_atom(kind) -> {:error, {:file, kind}}
      {:error, {kind, _sentence}} -> {:error, {:file, kind}}
    end
  end

  # The operations' module, which a test build can stand in
  # (`:enterprise, :operations`); a release reads nothing.
  defp operations,
    do:
      Prima.TestSeam.value(@operations, fn ->
        Application.get_env(:enterprise, :operations, @operations)
      end)

  defp failed(%Row{id: id}, reason) do
    case Index.transition(id, :failed) do
      {:ok, _row} ->
        Logger.error(
          "[Enterprise.Hosting.Recovery] CYFR #{id} failed its recovery and is marked failed " <>
            "(#{why(reason)}); the others go on"
        )

      {:error, refused} ->
        Logger.error(
          "[Enterprise.Hosting.Recovery] CYFR #{id} failed its recovery " <>
            "(#{why(reason)}) and stays as it is " <>
            "(#{Prima.LoggerContext.shape(refused)}); the others go on"
        )
    end
  end

  # The refusals recovery makes itself carry no secret and are named;
  # any other reason is logged by its shape.
  defp why({:file, kind}), do: "its database: #{kind}"
  defp why({:description, field}), do: "its description: #{field}"
  defp why(reason), do: Prima.LoggerContext.shape(reason)
end
