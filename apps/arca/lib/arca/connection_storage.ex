# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ConnectionStorage do
  @moduledoc """
  Storage of an athanor's connections (`connections`,
  `Arca.Schemas.Connection`), each a remote MCP server reached at its URL,
  owned by `Opus.ToolServers`.

  Every query is scoped by `where_tenant(actor)`.

  An athanor's programs (`Arca.ProgramStorage`) and connections hold one
  name space and one cap: `insert/2` refuses a name a program holds
  `:exists`, and counts both tables (`Arca.Definitions`).

  Every write that changes a row raises its epoch and its revision in the
  same statement. `bump_epoch/3` is the one host-owned write, published
  under this server's live ownership of its slot and the revision it read
  (`Arca.FencedPublication`). The others (`insert/2`, `update/4`,
  `delete/3`) are a person's writes, made without the slot check, and
  answer the written row as the database returned it.
  """

  import Ecto.Query
  import Arca.QueryHelpers, only: [where_tenant: 2]

  alias Arca.Definitions
  alias Arca.Schemas.Connection

  @typedoc "The row a write expects to find under its name: its id and epoch."
  @type expected :: Definitions.expected()

  # What `update/4` writes, as named (nil clears one). `name` is set at
  # create and written by no update.
  @updatable [:url, :headers, :timeout_ms, :tool_patterns, :console, :enabled]

  @doc "The athanor's connections, by name."
  @spec list(Prima.Actor.t()) :: {:ok, [map()]} | {:error, term()}
  def list(%Prima.Actor{athanor_id: athanor_id} = actor)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.ConnectionStorage.list", fn ->
      {:ok,
       from(c in Connection, order_by: [asc: c.name]) |> where_tenant(actor) |> Arca.Repo.all()}
    end)
    |> Arca.Data.project()
  end

  def list(%Prima.Actor{}), do: {:error, :no_athanor}

  @doc "The athanor's connection named `name`."
  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def get(%Prima.Actor{athanor_id: athanor_id} = actor, name)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(name) do
    Arca.Repo.Errors.on_file(actor, "Arca.ConnectionStorage.get", fn ->
      case from(c in Connection, where: c.name == ^name)
           |> where_tenant(actor)
           |> Arca.Repo.one() do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{}, _name), do: {:error, :no_athanor}

  @doc "The athanor's connection whose id is `id`."
  @spec get_by_id(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def get_by_id(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.ConnectionStorage.get_by_id", fn ->
      case from(c in Connection, where: c.id == ^id) |> where_tenant(actor) |> Arca.Repo.one() do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  def get_by_id(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc """
  Create a connection in the actor's athanor at epoch 1, and answer the
  stored row. Attrs name its `:name`, its `:url` and `:cap`, and may name
  its `:headers`, `:timeout_ms`, `:tool_patterns`, `:console` and
  `:enabled`. The cap, the name space and the refusals are
  `Arca.Definitions.insert/4`'s: a name a program or a connection of the
  athanor holds is `{:error, :exists}`, and both tables count against the
  cap.
  """
  @spec insert(Prima.Actor.t(), map()) :: {:ok, map()} | {:error, Definitions.insert_error()}
  def insert(%Prima.Actor{athanor_id: athanor_id, user_id: user_id} = actor, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and is_map(attrs),
      do: Definitions.insert(actor, Connection, attrs, "Arca.ConnectionStorage.insert")

  def insert(%Prima.Actor{}, attrs) when is_map(attrs), do: {:error, :no_athanor}

  @doc """
  Delete the connection named `name` and answer the row that was deleted,
  in one locking transaction that reads the row and deletes it.

  With `expected` (`%{id, epoch}`, the row a person confirmed removing),
  the row under `name` must still be that row at that epoch, compared in
  that transaction: another row made under the name, or the row written
  since, is `{:error, :stale_epoch}` and nothing is written.
  """
  @spec delete(Prima.Actor.t(), String.t(), expected() | nil) ::
          {:ok, map()}
          | {:error, :no_athanor | :not_found | :stale_epoch | :database_error | :instance_closed}
  def delete(actor, name, expected \\ nil)

  def delete(%Prima.Actor{athanor_id: athanor_id} = actor, name, expected)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(name) do
    Arca.Repo.Errors.on_file(actor, "Arca.ConnectionStorage.delete", fn ->
      Arca.Repo.locking_transaction(fn ->
        with %Connection{id: id} = row <- locked(actor, name) || {:error, :not_found},
             :ok <- Definitions.as_expected(row, expected),
             {1, [deleted]} <-
               Arca.Repo.delete_all(
                 from(c in Connection, where: c.id == ^id, select: c)
                 |> where_tenant(actor)
               ) do
          deleted
        else
          {:error, reason} -> Arca.Repo.rollback(reason)
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def delete(%Prima.Actor{}, _name, _expected), do: {:error, :no_athanor}

  @doc """
  Write a connection's `url`, `headers`, `timeout_ms`, `tool_patterns`,
  `console` and `enabled`, as named (nil clears one), and raise its epoch,
  in one locking transaction. Any other key is not written.

  With `expected` (`%{id, epoch}`, the row the caller read and a person
  confirmed changing), the write happens only while the row under `name`
  is still that row at that epoch, in the one statement: another row made
  under the name, or the row written since, answers
  `{:error, :stale_epoch}`.
  """
  @spec update(Prima.Actor.t(), String.t(), map(), expected() | nil) ::
          {:ok, map()}
          | {:error, :no_athanor | :not_found | :stale_epoch | :database_error | :instance_closed}
  def update(actor, name, updates, expected \\ nil)

  def update(%Prima.Actor{athanor_id: athanor_id} = actor, name, updates, expected)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(name) and is_map(updates) do
    Arca.Repo.Errors.on_file(actor, "Arca.ConnectionStorage.update", fn ->
      set =
        updates
        |> Map.take(@updatable)
        |> Map.put(:updated_at, Definitions.now())
        |> Enum.to_list()

      Arca.Repo.locking_transaction(fn ->
        with %Connection{id: id} = row <- locked(actor, name) || {:error, :not_found},
             :ok <- Definitions.as_expected(row, expected),
             {1, [updated]} <-
               Arca.Repo.update_all(
                 from(c in Connection, where: c.id == ^id, select: c) |> where_tenant(actor),
                 set: set,
                 inc: [epoch: 1, revision: 1]
               ) do
          updated
        else
          {:error, reason} -> Arca.Repo.rollback(reason)
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def update(%Prima.Actor{}, _name, _updates, _expected), do: {:error, :no_athanor}

  @doc """
  Turn the connection named `name` on (`enabled` true) or off
  (`Arca.Definitions.set_enabled/5`): `{:ok, {row, true}}` with its epoch
  raised when its state moved, and `{:ok, {row, false}}` with nothing
  written when it already was so.
  """
  @spec set_enabled(Prima.Actor.t(), String.t(), boolean()) ::
          {:ok, {map(), boolean()}}
          | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def set_enabled(%Prima.Actor{athanor_id: athanor_id} = actor, name, enabled)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(name) and
             is_boolean(enabled) do
    actor
    |> Definitions.set_enabled(Connection, name, enabled, "Arca.ConnectionStorage.set_enabled")
    |> Arca.Data.project()
  end

  def set_enabled(%Prima.Actor{}, _name, _enabled), do: {:error, :no_athanor}

  defp locked(actor, name) do
    from(c in Connection, where: c.name == ^name)
    |> where_tenant(actor)
    |> Arca.Repo.one()
  end

  @doc """
  Raise a connection's epoch, found by id in the actor's athanor, with
  nothing else changed, and answer the row as the publication wrote it:
  the host-owned write `Arca.ProgramStorage.bump_epoch/3` makes of a
  program, with its answers.
  """
  @spec bump_epoch(Prima.Actor.t(), String.t(), pos_integer() | nil) ::
          {:ok, map()}
          | {:error,
             :no_athanor
             | :not_found
             | :stale_epoch
             | :stale
             | :not_owner
             | :budget
             | :database_error
             | :instance_closed}
  def bump_epoch(actor, id, expected_epoch \\ nil)

  def bump_epoch(%Prima.Actor{athanor_id: athanor_id} = actor, id, expected_epoch)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    with {:ok, slot} <- Arca.ControlPlane.member_slot(actor.instance),
         {:ok, row} <- get_by_id(actor, id),
         :ok <- Definitions.at_epoch(row, expected_epoch) do
      Definitions.publish_epoch(actor, __MODULE__, Connection, row, expected_epoch, slot)
    end
  end

  def bump_epoch(%Prima.Actor{}, _id, _expected_epoch), do: {:error, :no_athanor}
end
