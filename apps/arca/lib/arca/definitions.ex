# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Definitions do
  @moduledoc """
  What `Arca.ProgramStorage` and `Arca.ConnectionStorage` share: an
  athanor's programs and connections hold one name space and one cap, and
  their rows are made and their epochs raised alike.

  `insert/4` is each storage's insert. In one locking transaction it reads
  the athanor's row, counts the rows of both tables in the actor's athanor
  against the caller's cap, refuses a name either table holds there
  `:exists`, and inserts, so creates racing for a name or for the last
  place leave one row each. Every read and write here is scoped to the
  actor's athanor.
  """

  import Ecto.Query
  import Arca.QueryHelpers, only: [where_tenant: 2]

  alias Arca.Schemas.{Athanor, Connection, Program}

  @typedoc "The row a write expects to find under its name: its id and epoch."
  @type expected :: %{id: String.t(), epoch: pos_integer()}

  @typedoc "What `insert/4` refuses."
  @type insert_error ::
          :exists
          | :server_cap
          | :not_found
          | :no_athanor
          | :database_error
          | :instance_closed
          | {:validation, %{atom() => [String.t()]}}

  @doc """
  Insert `attrs` as a row of `schema` (`Program` or `Connection`) in the
  actor's athanor at epoch 1, and answer the stored row; `tag` names the
  storage's function in a database error's log.

  `attrs` must include `:name` and `:cap`, the most rows the athanor's two
  tables may hold together, which the caller names, and 0 no ceiling; the
  cap is not stored. The id is minted, `prg_` for a program and `cnx_` for
  a connection, the row's `created_by` is the actor's user, and `enabled`
  is true unless named. Refused `:server_cap`
  at `cap`, `:exists` for a name either table holds in the athanor,
  `:not_found` when the athanor has no row, `{:validation, errors}` for a
  missing or malformed cap, and `:database_error`.
  """
  @spec insert(Prima.Actor.t(), Program | Connection, map(), String.t()) ::
          {:ok, map()} | {:error, insert_error()}
  def insert(%Prima.Actor{user_id: user_id} = actor, schema, attrs, tag)
      when schema in [Program, Connection] and is_binary(user_id) and is_map(attrs) do
    with {:ok, cap} <- cap(Map.get(attrs, :cap)) do
      now = now()

      row =
        attrs
        |> Map.delete(:cap)
        # Always minted: a program's id names its kept folder to Locus
        # under its CYFR's id (`Prima.Instance.Wire.encode_home/2`), whose
        # grammar a minted id always fits.
        |> Map.put(:id, Prima.UUID7.generate_id(id_prefix(schema)))
        |> Map.put_new(:enabled, true)
        |> Map.put(:epoch, 1)
        |> Map.put(:revision, 0)
        |> Map.put(:created_by, user_id)
        |> then(&Arca.QueryHelpers.stamp_tenant!(actor, &1))
        |> Map.put_new(:inserted_at, now)
        |> Map.put(:updated_at, now)

      Arca.Repo.Errors.on_file(actor, tag, fn -> capped_insert(actor, schema, row, cap) end)
      |> Arca.Data.project()
    end
  end

  # A program's id is `prg_`, a connection's `cnx_`.
  defp id_prefix(Program), do: "prg"
  defp id_prefix(Connection), do: "cnx"

  @doc """
  `:ok` when `row` is the row `expected` names (its id) at its epoch, or
  nothing is expected; `{:error, :stale_epoch}` otherwise.
  """
  @spec as_expected(map(), expected() | nil) :: :ok | {:error, :stale_epoch}
  def as_expected(_row, nil), do: :ok
  def as_expected(%{id: id, epoch: epoch}, %{id: id, epoch: epoch}), do: :ok
  def as_expected(_row, _expected), do: {:error, :stale_epoch}

  @doc """
  Raise the epoch of `row`, read through `storage` (its `get_by_id/2`),
  under this server's `slot` over the revision read
  (`Arca.FencedPublication.publish/5`), and answer the row as the
  publication wrote it. With `expected_epoch`, a row that moved is read
  again so the answer says which: gone, or `:stale_epoch`.
  """
  @spec publish_epoch(
          Prima.Actor.t(),
          module(),
          Program | Connection,
          map(),
          pos_integer() | nil,
          term()
        ) :: {:ok, map()} | {:error, term()}
  def publish_epoch(actor, storage, schema, row, expected_epoch, slot) do
    # What the publication set, not a later read: a read after the commit
    # could answer a successor's row.
    attrs = %{epoch: row.epoch + 1, updated_at: now()}
    change = %Arca.FencedPublication.Change{resource: {:row, schema, row.id}, attrs: attrs}

    case Arca.FencedPublication.publish(actor.instance, change, row.revision, slot) do
      {:ok, revision} ->
        {:ok, row |> Map.merge(attrs) |> Map.put(:revision, revision)}

      {:error, :stale} when is_integer(expected_epoch) ->
        case storage.get_by_id(actor, row.id) do
          {:ok, _moved_on} -> {:error, :stale_epoch}
          {:error, _} = error -> error
        end

      {:error, _} = refused ->
        refused
    end
  end

  @doc "`:ok` when `row` is at `expected_epoch`, or none is named."
  @spec at_epoch(map(), pos_integer() | nil) :: :ok | {:error, :stale_epoch}
  def at_epoch(_row, nil), do: :ok
  def at_epoch(%{epoch: epoch}, epoch), do: :ok
  def at_epoch(_row, _expected_epoch), do: {:error, :stale_epoch}

  @doc "The time a write stamps, to the microsecond."
  @spec now() :: DateTime.t()
  def now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)

  @doc """
  Each storage's `set_enabled/3`: turn the row of `schema` named `name`
  in the actor's athanor on (`enabled` true) or off, in one locking
  transaction that reads the row and writes it. `{:ok, {row, true}}`,
  its epoch and revision raised, when its state moved; `{:ok, {row,
  false}}`, nothing written, when it already was so: an enable of an
  enabled row, or a disable of a disabled one, changes nothing.
  """
  @spec set_enabled(Prima.Actor.t(), module(), String.t(), boolean(), String.t()) ::
          {:ok, {map(), boolean()}}
          | {:error, :not_found | :database_error | :instance_closed}
  def set_enabled(%Prima.Actor{} = actor, schema, name, enabled, tag)
      when schema in [Program, Connection] and is_binary(name) and is_boolean(enabled) do
    Arca.Repo.Errors.on_file(actor, tag, fn ->
      Arca.Repo.locking_transaction(fn ->
        case from(r in schema, where: r.name == ^name)
             |> where_tenant(actor)
             |> Arca.Repo.one() do
          nil ->
            Arca.Repo.rollback(:not_found)

          %{enabled: ^enabled} = row ->
            {row, false}

          %{id: id} ->
            {1, [updated]} =
              Arca.Repo.update_all(
                from(r in schema, where: r.id == ^id, select: r) |> where_tenant(actor),
                set: [enabled: enabled, updated_at: now()],
                inc: [epoch: 1, revision: 1]
              )

            {updated, true}
        end
      end)
    end)
  end

  defp cap(cap) when is_integer(cap) and cap >= 0, do: {:ok, cap}
  defp cap(_cap), do: {:error, {:validation, %{cap: ["must be a non-negative integer"]}}}

  # One locking transaction: the athanor's row is read before the count
  # and the name, and creates count, check and insert one at a time under
  # the write lock.
  defp capped_insert(actor, schema, row, cap) do
    Arca.Repo.locking_transaction(fn ->
      with {:ok, _athanor} <- lock_athanor(actor),
           :ok <- below_cap(actor, cap),
           :ok <- name_free(actor, row.name),
           {:ok, inserted} <- insert_row(schema, row) do
        inserted
      else
        {:error, reason} -> Arca.Repo.rollback(reason)
      end
    end)
  end

  defp lock_athanor(%Prima.Actor{athanor_id: athanor_id}) do
    case Arca.Repo.one(from(a in Athanor, where: a.id == ^athanor_id)) do
      nil -> {:error, :not_found}
      athanor -> {:ok, athanor}
    end
  end

  # Every program and connection of the athanor, read in the insert's
  # transaction. A cap of 0 is no ceiling, the meaning the operator's
  # setting gives it, and counts nothing.
  defp below_cap(_actor, 0), do: :ok

  defp below_cap(actor, cap) do
    programs = from(p in Program, select: count(p.id)) |> where_tenant(actor) |> Arca.Repo.one()

    connections =
      from(c in Connection, select: count(c.id)) |> where_tenant(actor) |> Arca.Repo.one()

    if (programs || 0) + (connections || 0) < cap, do: :ok, else: {:error, :server_cap}
  end

  # A name is held once across both tables of the athanor.
  defp name_free(actor, name) do
    program? = from(p in Program, where: p.name == ^name) |> where_tenant(actor)
    connection? = from(c in Connection, where: c.name == ^name) |> where_tenant(actor)

    if Arca.Repo.exists?(program?) or Arca.Repo.exists?(connection?),
      do: {:error, :exists},
      else: :ok
  end

  # arca:unscoped-ok insert/4 stamped the actor's athanor onto the row before the transaction.
  defp insert_row(schema, row) do
    case Arca.Repo.insert_all(schema, [row],
           on_conflict: :nothing,
           conflict_target: [:athanor_id, :name],
           returning: true
         ) do
      {1, [inserted]} -> {:ok, inserted}
      {0, _} -> {:error, :exists}
    end
  end
end
