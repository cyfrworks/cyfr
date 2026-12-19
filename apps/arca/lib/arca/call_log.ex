# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.CallLog do
  @moduledoc """
  The call log: the tenant-scoped readers and the retention
  primitives over `Arca.Schemas.CallLog`. Every row a function here
  answers is a plain map (`Arca.Data`).

  A row is written only as the projection of an admission decision, in
  the decision's own transaction (`Arca.DecisionLog.append/3` and
  `finish/4`, option `call_log:`); nothing here writes one.
  """

  import Ecto.Query

  require Logger

  alias Arca.Schemas.CallLog, as: Row

  @doc "Every status a log row can carry."
  @spec statuses() :: [String.t()]
  def statuses, do: Row.statuses()

  @doc """
  The actor's athanor's call logs, newest first, with optional filters.
  The athanor is the actor's: an `:athanor_id` among the options names
  nothing. An actor with no athanor is `{:error, :no_athanor}` before any
  row is read, whatever its scope.

  Options:
  - `:limit` - Maximum records to return (default: 20)
  - `:user_id` - Filter by user ID
  - `:status` - Filter by status
  - `:request_id` - Filter by ingress request (returns a whole chain)
  - `:tool` - Filter by tool name
  - `:since` - Filter logs after this DateTime
  """
  @spec list(Prima.Actor.t(), keyword()) ::
          {:ok, [map()]} | {:error, :no_athanor | :database_error | :instance_closed}
  def list(%Prima.Actor{athanor_id: athanor_id} = actor, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_list(opts) do
    Arca.Repo.Errors.on_file(actor, "CallLog.list", fn ->
      {:ok, athanor_id |> listed(opts) |> Arca.Repo.all()}
    end)
    |> Arca.Data.project()
  end

  def list(%Prima.Actor{}, opts) when is_list(opts), do: {:error, :no_athanor}

  @doc """
  The rows `list/2` answers, as `logs`, and when the athanor's whole log
  begins, as `begins_at`: its oldest row's timestamp whatever the options,
  nil for a log that holds none. One statement reads both, so a deletion
  beside it never leaves a row older than the beginning.
  """
  @spec list_from_beginning(Prima.Actor.t(), keyword()) ::
          {:ok, %{logs: [map()], begins_at: DateTime.t() | nil}}
          | {:error, :no_athanor | :database_error | :instance_closed}
  def list_from_beginning(%Prima.Actor{athanor_id: athanor_id} = actor, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_list(opts) do
    Arca.Repo.Errors.on_file(actor, "CallLog.list_from_beginning", fn ->
      begins =
        Row
        |> Arca.QueryHelpers.where_athanor(athanor_id)
        |> select([l], %{at: min(l.timestamp)})

      # The beginning is one row, so a list of none still answers it.
      read =
        from(b in subquery(begins),
          left_join: l in subquery(listed(athanor_id, opts)),
          on: true,
          order_by: [desc: l.timestamp],
          select: {b.at, l}
        )
        |> Arca.Repo.all()

      [{at, _newest} | _] = read
      {:ok, %{logs: for({_at, %Row{} = log} <- read, do: log), begins_at: at}}
    end)
    |> Arca.Data.project()
  end

  def list_from_beginning(%Prima.Actor{}, opts) when is_list(opts), do: {:error, :no_athanor}

  defp listed(athanor_id, opts) do
    limit = Keyword.get(opts, :limit, 20)
    user_id = Keyword.get(opts, :user_id)
    status = Keyword.get(opts, :status)
    request_id = Keyword.get(opts, :request_id)
    tool = Keyword.get(opts, :tool)
    since = Keyword.get(opts, :since)

    query =
      from(l in Row,
        order_by: [desc: l.timestamp],
        limit: ^limit
      )
      |> Arca.QueryHelpers.where_athanor(athanor_id)

    query = if user_id, do: where(query, [l], l.user_id == ^user_id), else: query
    query = if status, do: where(query, [l], l.status == ^status), else: query
    query = if request_id, do: where(query, [l], l.request_id == ^request_id), else: query
    query = if tool, do: where(query, [l], l.tool == ^tool), else: query
    if since, do: where(query, [l], l.timestamp >= ^since), else: query
  end

  @doc """
  Gets a call log by ID, scoped to the given tenant context.

  Platform scope bypasses tenant filtering.
  """
  @spec get_tenant(Prima.Actor.t(), String.t()) ::
          map() | nil | {:error, :database_error | :instance_closed}
  def get_tenant(%Prima.Actor{} = actor, id) do
    Arca.Repo.Errors.on_file(actor, "CallLog.get_tenant", fn -> row_of(actor, id) end)
    |> Arca.Data.project()
  end

  # arca:db-raise-ok inside the caller's rescue.
  defp row_of(actor, id) do
    from(l in Row, where: l.id == ^id)
    |> Arca.QueryHelpers.where_tenant_unless_platform(actor)
    |> Arca.Repo.one()
  end

  @doc """
  Deletes all call logs in `instance`'s file with timestamps before the
  given datetime.

  Requires `:athanor_id` — deletion is always scoped to one athanor.

  Returns `{:ok, count}` — or `{:error, :database_error}` when the store cannot answer.
  """
  @spec delete_before(Prima.Instance.t(), DateTime.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :database_error | :instance_closed}
  def delete_before(%Prima.Instance{} = instance, %DateTime{} = datetime, opts) do
    athanor_id = Keyword.fetch!(opts, :athanor_id)

    Arca.Repo.Errors.on_file(instance, "Arca.CallLog.delete_before", fn ->
      {count, _} =
        Row
        |> Arca.QueryHelpers.where_athanor(athanor_id)
        |> Arca.QueryHelpers.where_before(:timestamp, datetime)
        |> Arca.Repo.delete_all()

      {:ok, count}
    end)
  end

  # The `server_meta` record of `retire/1`: absent until the rows are
  # deleted, `@deleted` until the file is rebuilt, `@rebuilt` after.
  @retired_key "call_log_typed_values"
  @deleted "deleted"
  @rebuilt "rebuilt"

  @doc """
  Delete, once in the life of `instance`'s file, every row of the call
  log, and rebuild the file so nothing of them stays in it
  (`Arca.Repo.rebuild/1`). An opening's step: a row stored before
  `Prima.Arg`'s `bulk: :literal` can hold a value a person typed, and
  which of them do no list of operations can say, since a refused call is
  stored under whatever name it gave.

  The rows go in one transaction with the record that they went, under the
  opening's slot, so no later opening deletes a row written since. A
  delete that fails answers `{:undeleted, why}`, and the next opening
  begins again. The rebuild is tried after. One that fails is logged with
  the room it needs and answers `:ok` all the same, and every later
  opening tries the rebuild alone until one succeeds.
  """
  @spec retire(Prima.Instance.t()) ::
          :ok
          | {:error, {:undeleted, String.t()} | :database_error | :not_owner | :instance_closed}
  def retire(%Prima.Instance{} = instance) do
    with {:ok, slot} <- Arca.ControlPlane.member_slot(instance),
         {:ok, record} <- delete_once(instance, slot) do
      if record == @deleted, do: rebuild(instance), else: :ok
    end
  end

  # No bound: the delete reads every page of the table, which a slow disk
  # makes longer than the pool's own.
  defp delete_once(instance, slot) do
    Arca.Repo.owned(
      instance,
      "Arca.CallLog.retire",
      slot,
      fn ->
        case Arca.ServerMetaStorage.put_new(@retired_key, @deleted) do
          {:ok, :recorded} -> delete_all()
          {:error, :exists} -> Arca.ServerMetaStorage.get(@retired_key)
          {:error, _reason} = refused -> refused
        end
      end,
      timeout: :infinity
    )
  end

  # arca:unscoped-ok an opening's cleanup: every stored call of every athanor, an archived person's among them.
  # Its SQL by hand, since `query/2` answers the database's reason, which
  # a refused opening says.
  defp delete_all do
    case Arca.Repo.query("DELETE FROM call_logs", []) do
      {:ok, _deleted} -> {:ok, @deleted}
      {:error, refused} -> {:error, {:undeleted, Exception.message(refused)}}
    end
  end

  defp rebuild(instance) do
    with {:ok, %{database: database}} <- Arca.Instance.target(instance) do
      case Arca.Repo.rebuild(database) do
        :ok ->
          _recorded =
            Arca.ServerMetaStorage.compare_and_put(instance, @retired_key, @deleted, @rebuilt)

          :ok

        {:error, reason} ->
          Logger.warning(
            "[Arca.CallLog] the database was not rebuilt (#{why(reason)}), so its file may " <>
              "still hold what a deleted call was given. The CYFR opens, and its next opening " <>
              "tries again: the rebuild needs #{room(database)} free on the disk that holds " <>
              "CYFR's data, and as much in the server's temporary folder"
          )

          :ok
      end
    end
  end

  defp why(:log_in_use), do: "its write-ahead log is in use"
  defp why(reason), do: to_string(reason)

  defp room(database) do
    # arca:bypass-ok=B — the size of the opening's own database file.
    case File.stat(database) do
      {:ok, %{size: size}} -> "about #{div(size, 1_000_000) + 1} MB"
      {:error, _unread} -> "about the file's own size"
    end
  end

  @doc "How many rows `delete_before/3` would remove — the dry-run count."
  @spec count_before(Prima.Instance.t(), DateTime.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :database_error | :instance_closed}
  def count_before(%Prima.Instance{} = instance, %DateTime{} = datetime, opts) do
    athanor_id = Keyword.fetch!(opts, :athanor_id)

    Arca.Repo.Errors.on_file(instance, "Arca.CallLog.count_before", fn ->
      count =
        Row
        |> Arca.QueryHelpers.where_athanor(athanor_id)
        |> Arca.QueryHelpers.where_before(:timestamp, datetime)
        |> Arca.Repo.aggregate(:count)

      {:ok, count}
    end)
  end

  @doc """
  Aggregates the actor's athanor's log statistics. The athanor is the
  actor's: an `:athanor_id` among the options names nothing. An actor with
  no athanor is `{:error, :no_athanor}` before any row is read, whatever
  its scope.

  Options:
  - `:since` - Only include logs after this DateTime
  - `:user_id` - Scope stats to a specific user

  Returns a map with `:total`, `:errors`, and `:avg_duration_ms`.
  """
  @spec stats(Prima.Actor.t(), keyword()) ::
          {:ok, %{total: non_neg_integer(), errors: non_neg_integer(), avg_duration_ms: number()}}
          | {:error, :no_athanor | :database_error | :instance_closed}
  def stats(%Prima.Actor{athanor_id: athanor_id} = actor, opts)
      when is_binary(athanor_id) and athanor_id != "" and is_list(opts) do
    Arca.Repo.Errors.on_file(actor, "CallLog.stats", fn ->
      since = Keyword.get(opts, :since)
      user_id = Keyword.get(opts, :user_id)

      query = Arca.QueryHelpers.where_athanor(Row, athanor_id)

      query = if since, do: where(query, [l], l.timestamp >= ^since), else: query
      query = if user_id, do: where(query, [l], l.user_id == ^user_id), else: query

      row =
        query
        |> select([l], %{
          total: count(l.id),
          errors: fragment("SUM(CASE WHEN ? = 'error' THEN 1 ELSE 0 END)", l.status),
          avg_duration: avg(l.duration_ms)
        })
        |> Arca.Repo.one()

      avg_duration =
        case row.avg_duration do
          nil -> 0
          # SQLite returns a float for AVG().
          avg -> round(avg)
        end

      {:ok,
       %{total: row.total, errors: normalize_count(row.errors), avg_duration_ms: avg_duration}}
    end)
  end

  def stats(%Prima.Actor{}, opts) when is_list(opts), do: {:error, :no_athanor}

  defp normalize_count(nil), do: 0
  defp normalize_count(n) when is_integer(n), do: n
  defp normalize_count(n) when is_float(n), do: round(n)
end
