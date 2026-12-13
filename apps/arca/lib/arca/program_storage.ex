# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.ProgramStorage do
  @moduledoc """
  Storage of an athanor's programs (`programs`, `Arca.Schemas.Program`),
  each a command CYFR runs on the backends service, with how CYFR talks to
  it (`talk`), owned by `Opus.Programs`.

  Every query is scoped by `where_tenant(actor)`, except `fenced/2` and
  `standing/2`, which read named rows across a CYFR's athanors for the
  backends controller and its sweep, each saying why.

  An athanor's programs and connections (`Arca.ConnectionStorage`) hold
  one name space and one cap: `insert/2` refuses a name a connection
  holds `:exists`, and counts both tables (`Arca.Definitions`).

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
  alias Arca.Schemas.Athanor
  alias Arca.Schemas.Program

  @typedoc "The row a write expects to find under its name: its id and epoch."
  @type expected :: Definitions.expected()

  # The brains' drivers, each a command's first word (`driver/1`), by its
  # name or by the path the box installs it at (`Dockerfile.locus`).
  @drivers ~w(cyfr-claude-code cyfr-codex cyfr-antigravity cyfr-opencode cyfr-cursor)
  @driver_dir "/opt/cyfr/bin"

  # What `update/4` writes, as named (nil clears one). `talk` and `name`
  # are set at create and written by no update.
  @updatable [
    :command,
    :env,
    :home,
    :home_max_bytes,
    :hosts,
    :timeout_ms,
    :tool_patterns,
    :console,
    :enabled
  ]

  @doc """
  The driver a program row's command names as its first word, one of the
  brains' drivers built into the box beside the harness each drives
  (`Dockerfile.locus`), by its name or by the path the box installs it
  at (`/opt/cyfr/bin/cyfr-codex` is `cyfr-codex`), or nil: a bare
  harness, another program, no command. The one answer to which driver a
  row runs: the holder (`Opus.Brain`) and a brain's status (`Aqua.Models`)
  read it. What a kept row's folder holds of a brain's sessions is laid
  out by that driver's harness, so the driver and the kept folder are
  fixed once the row names one (`update/4`).
  """
  @spec driver(map()) :: String.t() | nil
  def driver(%{command: command}) when is_binary(command) do
    case String.split(command) do
      [first | _args] -> Enum.find(@drivers, &(first in [&1, Path.join(@driver_dir, &1)]))
      [] -> nil
    end
  end

  def driver(_row), do: nil

  @doc """
  How CYFR talks to a program: the `talk` an insert names and the
  `programs_talk_known` check holds, `terminal`, `mcp`, `brain` or
  `browser`.
  """
  @spec talks() :: [String.t()]
  def talks, do: Program.talks()

  @doc "The athanor's programs, by name."
  @spec list(Prima.Actor.t()) :: {:ok, [map()]} | {:error, term()}
  def list(%Prima.Actor{athanor_id: athanor_id} = actor)
      when is_binary(athanor_id) and athanor_id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.ProgramStorage.list", fn ->
      {:ok, from(p in Program, order_by: [asc: p.name]) |> where_tenant(actor) |> Arca.Repo.all()}
    end)
    |> Arca.Data.project()
  end

  def list(%Prima.Actor{}), do: {:error, :no_athanor}

  @doc "The athanor's program named `name`."
  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def get(%Prima.Actor{athanor_id: athanor_id} = actor, name)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(name) do
    Arca.Repo.Errors.on_file(actor, "Arca.ProgramStorage.get", fn ->
      case from(p in Program, where: p.name == ^name) |> where_tenant(actor) |> Arca.Repo.one() do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{}, _name), do: {:error, :no_athanor}

  @doc "The athanor's program whose id is `id`."
  @spec get_by_id(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def get_by_id(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.ProgramStorage.get_by_id", fn ->
      case from(p in Program, where: p.id == ^id) |> where_tenant(actor) |> Arca.Repo.one() do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  def get_by_id(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc """
  Create a program in the actor's athanor at epoch 1, and answer the
  stored row. Attrs name its `:name`, its `:talk` (`Arca.Schemas.Program.talks/0`)
  and `:cap`, and may name its `:command`, `:env`, `:home`,
  `:home_max_bytes`, `:hosts`, `:timeout_ms`, `:tool_patterns`, `:console`
  and `:enabled`. The cap, the name space and the refusals are
  `Arca.Definitions.insert/4`'s: a name a program or a connection of the
  athanor holds is `{:error, :exists}`, and both tables count against the
  cap.
  """
  @spec insert(Prima.Actor.t(), map()) :: {:ok, map()} | {:error, Definitions.insert_error()}
  def insert(%Prima.Actor{athanor_id: athanor_id, user_id: user_id} = actor, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) and is_map(attrs),
      do: Definitions.insert(actor, Program, attrs, "Arca.ProgramStorage.insert")

  def insert(%Prima.Actor{}, attrs) when is_map(attrs), do: {:error, :no_athanor}

  @doc """
  Delete the program named `name` and answer the row that was deleted, in
  one locking transaction that reads the row and deletes it.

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
    Arca.Repo.Errors.on_file(actor, "Arca.ProgramStorage.delete", fn ->
      Arca.Repo.locking_transaction(fn ->
        with %Program{id: id} = row <- locked(actor, name) || {:error, :not_found},
             :ok <- Definitions.as_expected(row, expected),
             {1, [deleted]} <-
               Arca.Repo.delete_all(
                 from(p in Program, where: p.id == ^id, select: p)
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
  Write a program's `command`, `env`, `home`, `home_max_bytes`, `hosts`,
  `timeout_ms`, `tool_patterns`, `console` and `enabled`, as named (nil
  clears one), and raise its epoch, in one locking transaction. Any other
  key is not written: `talk` and `name` are set at create.

  With `expected` (`%{id, epoch}`, the row the caller read and a person
  confirmed changing), the write happens only while the row under `name`
  is still that row at that epoch, in the one statement: another row made
  under the name, or the row written since, answers
  `{:error, :stale_epoch}`.

  A kept row whose command names a driver (`driver/1`) keeps it, and
  keeps its folder: a write that names another driver or none is
  `{:error, :driver_fixed}`, and one that takes its home from kept is
  `{:error, :folder_kept}`; neither writes anything. The records the
  folder holds of the brain's sessions are that driver's harness's, which
  a removal owed for one of them asks that driver to remove
  (`Arca.ThreadStorage.forget_sessions/2`), and the folder goes only with
  the row's deletion or its home's reset. A bare command that gains a
  driver, and a change after the driver's word, write as any other.
  """
  @spec update(Prima.Actor.t(), String.t(), map(), expected() | nil) ::
          {:ok, map()}
          | {:error,
             :no_athanor
             | :not_found
             | :stale_epoch
             | :driver_fixed
             | :folder_kept
             | :database_error
             | :instance_closed}
  def update(actor, name, updates, expected \\ nil)

  def update(%Prima.Actor{athanor_id: athanor_id} = actor, name, updates, expected)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(name) and is_map(updates) do
    Arca.Repo.Errors.on_file(actor, "Arca.ProgramStorage.update", fn ->
      written = Map.take(updates, @updatable)
      set = written |> Map.put(:updated_at, Definitions.now()) |> Enum.to_list()

      Arca.Repo.locking_transaction(fn ->
        with %Program{id: id} = row <- locked(actor, name) || {:error, :not_found},
             :ok <- Definitions.as_expected(row, expected),
             :ok <- driver_kept(row, written),
             {1, [updated]} <-
               Arca.Repo.update_all(
                 from(p in Program, where: p.id == ^id, select: p) |> where_tenant(actor),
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
  Turn the program named `name` on (`enabled` true) or off, in one
  locking transaction that reads the row and writes it: `{:ok, {row,
  true}}` with its epoch raised when its state moved, and `{:ok, {row,
  false}}` with nothing written when it already was so, so an enable of
  an enabled program, or a disable of a disabled one, changes nothing.
  """
  @spec set_enabled(Prima.Actor.t(), String.t(), boolean()) ::
          {:ok, {map(), boolean()}}
          | {:error, :no_athanor | :not_found | :database_error | :instance_closed}
  def set_enabled(%Prima.Actor{athanor_id: athanor_id} = actor, name, enabled)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(name) and
             is_boolean(enabled) do
    Arca.Repo.Errors.on_file(actor, "Arca.ProgramStorage.set_enabled", fn ->
      Arca.Repo.locking_transaction(fn ->
        case locked(actor, name) do
          nil ->
            Arca.Repo.rollback(:not_found)

          %Program{enabled: ^enabled} = row ->
            {row, false}

          %Program{id: id} ->
            {1, [updated]} =
              Arca.Repo.update_all(
                from(p in Program, where: p.id == ^id, select: p) |> where_tenant(actor),
                set: [enabled: enabled, updated_at: Definitions.now()],
                inc: [epoch: 1, revision: 1]
              )

            {updated, true}
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def set_enabled(%Prima.Actor{}, _name, _enabled), do: {:error, :no_athanor}

  # Read in the writer's locking transaction, so every writer of a row is
  # held to it.
  defp driver_kept(%Program{home: "kept"} = row, written) do
    kept = driver(row)
    becomes = Map.merge(row, written)

    cond do
      kept == nil -> :ok
      driver(becomes) != kept -> {:error, :driver_fixed}
      becomes.home != "kept" -> {:error, :folder_kept}
      true -> :ok
    end
  end

  defp driver_kept(_row, _written), do: :ok

  defp locked(actor, name) do
    from(p in Program, where: p.name == ^name)
    |> where_tenant(actor)
    |> Arca.Repo.one()
  end

  @doc """
  Raise a program's epoch, found by id in the actor's athanor, with
  nothing else changed, and answer the row as the publication wrote it.

  A host-owned write: the row is read, and its raised epoch published
  under this server's slot (`Arca.ControlPlane.member_slot/1`) over the
  revision read (`Arca.FencedPublication.publish/5`). With
  `expected_epoch`, the row must also still be at that epoch; the
  revision compare-and-set carries that read to the publication.

    * `{:error, :stale_epoch}` — the row is not at `expected_epoch`.
    * `{:error, :stale}` — the row moved between the read and the
      publication (with no `expected_epoch`: nothing was raised by this
      call, and a caller that still needs the raise reads again).
    * `{:error, :not_owner}` — this server does not hold its slot, live;
      nothing is written.
    * `{:error, :budget}` — the publication outran its transaction budget.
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
      Definitions.publish_epoch(actor, __MODULE__, Program, row, expected_epoch, slot)
    end
  end

  def bump_epoch(%Prima.Actor{}, _id, _expected_epoch), do: {:error, :no_athanor}

  @doc """
  The named rows of `instance`'s file, read in one statement with the
  status of each row's athanor, for the backends controller's fence: each
  `{athanor_id, program_id}` pair maps to the row when the row exists in
  that athanor, along with whether that athanor is active (not archived).
  A pair with no such row is absent from the map.
  """
  @spec fenced(Prima.Instance.t(), [{String.t(), String.t()}]) ::
          {:ok, %{{String.t(), String.t()} => %{row: map(), athanor_active: boolean()}}}
          | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok each row read is matched to the athanor its pair names before it is answered.
  def fenced(%Prima.Instance{} = instance, pairs) when is_list(pairs) do
    Arca.Repo.Errors.on_file(instance, "Arca.ProgramStorage.fenced", fn ->
      ids = pairs |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
      wanted = MapSet.new(pairs)

      rows =
        Arca.Repo.all(
          from(p in Program,
            left_join: a in Athanor,
            on: a.id == p.athanor_id,
            where: p.id in ^ids,
            select: {p, a.status}
          )
        )

      fenced =
        for {row, status} <- rows,
            MapSet.member?(wanted, {row.athanor_id, row.id}),
            into: %{},
            do: {{row.athanor_id, row.id}, %{row: row, athanor_active: status != "archived"}}

      {:ok, fenced}
    end)
    |> Arca.Data.project()
  end

  @doc """
  Which of the rows `ids` of `instance`'s file stand as programs with a
  kept home, whatever athanor holds each, for the programs controller's
  sweep of the kept homes a box holds. An id that names no row, or a row
  that keeps no home, is absent. Nothing of a row's definition is read.
  """
  @spec standing(Prima.Instance.t(), [String.t()]) ::
          {:ok, [String.t()]} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok the sweep asks by row id alone, across the file's athanors: an id is one row, and a kept row in any athanor spares its folder.
  def standing(%Prima.Instance{} = instance, ids) when is_list(ids) do
    Arca.Repo.Errors.on_file(instance, "Arca.ProgramStorage.standing", fn ->
      {:ok,
       Arca.Repo.all(
         from(p in Program, where: p.id in ^Enum.uniq(ids) and p.home == "kept", select: p.id)
       )}
    end)
  end
end
