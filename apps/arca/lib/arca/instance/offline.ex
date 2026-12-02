# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Instance.Offline do
  @moduledoc """
  A maintenance command's hands on one CYFR's file, by its target
  (`Arca.Instance.Target`), with no opening of it running and no
  application started: each operation opens the file on a repo of its own
  (`Arca.Instance.on_own_repo/3`), under no name and reached by its pid
  alone, and stops it before it returns. Three operations, kept apart:

    * `holders/1`, the inspection: who holds the file's lease now, read
      through a read-only connection. It takes no lease, so it never counts
      itself, and it never makes a file.
    * `create/2`, the exclusive creation: a fresh file at a path where none
      exists, migrated, checked and recording the CYFR's id. Besides an
      opening of a fresh file, it is the only way a file comes to exist.
    * `with_file/3`, the fenced mutation: the file's lease taken for an
      activation of its own, renewed while the callback runs, and released
      before it returns, also when the callback raises.

  The lease is the row every opening takes (`Arca.ControlPlane`): while a
  fenced mutation holds it no opening starts on the file, and while an
  opening holds it the mutation is refused.
  """

  alias Arca.Instance.Target

  # The fenced mutation's lease and its renewal, in milliseconds of
  # database time: an opening's own (`Cyfr.Instances.Lease`), so a command
  # killed mid-run leaves a row the next opening waits out as it waits out
  # an opening's.
  @lease_ms 15_000
  @renew_ms 5_000

  @typedoc "One live holder of a file's lease."
  @type holder :: %{
          node: String.t(),
          owner: String.t(),
          generation: pos_integer(),
          lease_until: DateTime.t(),
          release: String.t()
        }

  @typedoc "Why a fenced mutation did not run."
  @type refusal ::
          :missing
          | :held_elsewhere
          | :wrong_instance
          | :database_error
          | {:wrong_schema | :unopenable, String.t()}

  @doc """
  The file's live holders: its lease row while the lease stands on the
  database's clock, `[]` once it has run out or was released, and `[]` for
  a file that does not exist, which no one holds. Read through a read-only
  connection of its own; nothing is written and no lease is taken.
  `{:error, :database_error}` when the file does not answer.
  """
  @spec holders(Target.t()) ::
          {:ok, [holder()]} | {:error, :database_error | {:unopenable, String.t()}}
  def holders(%Target{database: database}) do
    if exists?(database) do
      # Read-only, and no journal mode set: setting one is a write.
      Arca.Instance.on_own_repo(
        database,
        [mode: :readonly, journal_mode: nil, pool_size: 1],
        fn _repo ->
          with {:ok, rows} <- Arca.ControlPlane.roster(), do: {:ok, Enum.map(rows, &holder/1)}
        end
      )
    else
      {:ok, []}
    end
  end

  defp holder(row) do
    %{
      node: row.node,
      owner: row.owner,
      generation: row.generation,
      lease_until: row.lease_until,
      release: row.release
    }
  end

  @doc """
  Make the CYFR `instance_id`'s file at `target.database`, where none
  exists: the file is created exclusively, so of two creators one makes it
  and the other is refused `{:error, :exists}`; then it is migrated, its
  schema and tenant roster checked and the id recorded
  (`Arca.Instance.check_file/2`). A file this call made and could not
  finish is removed again, so the next call starts from nothing.
  """
  @spec create(Target.t(), Prima.Instance.id()) ::
          :ok
          | {:error,
             :exists
             | :wrong_instance
             | {:wrong_schema | :tenant_tables | :unopenable, String.t()}}
  def create(%Target{database: database}, instance_id) when is_binary(instance_id) do
    with :ok <- make(database) do
      case Arca.Instance.check_file(instance_id, database) do
        :ok ->
          :ok

        refused ->
          unmake(database)
          refused
      end
    end
  end

  defp make(database) do
    # arca:bypass-ok=B — the file's directory, before any repo opens it.
    with :ok <- File.mkdir_p(Path.dirname(database)),
         # arca:bypass-ok=B — the exclusive creation: O_EXCL, refused where a file is.
         {:ok, file} <- File.open(database, [:write, :exclusive]) do
      File.close(file)
    else
      {:error, :eexist} -> {:error, :exists}
      {:error, reason} -> {:error, {:unopenable, "#{database} could not be created (#{reason})"}}
    end
  end

  defp unmake(database) do
    for path <- [database, database <> "-wal", database <> "-shm"] do
      # arca:bypass-ok=B — a file this call made and did not finish.
      _ = File.rm(path)
    end

    :ok
  end

  @doc """
  Run `fun` as the CYFR `instance_id`'s holder of its file, while no opening
  of it runs: the file must exist, be of this release's schema and record
  `instance_id`; then its lease is taken for an activation of this call's
  own (`Prima.Instance.new_activation/0`), and `fun` is given the
  `%Prima.Instance{}` of that activation, with the file's repo bound in the
  calling process. The lease is renewed while `fun` runs, and released
  before this returns, whether `fun` answered or raised, so a snapshot
  taken afterwards carries no live lease. Answers `{:ok, fun's answer}`;
  `fun`'s raise is raised again once the lease is released.

  Refused with nothing written: `:missing` for no file, `:held_elsewhere`
  while another holder's lease stands, `:wrong_instance` for a file of
  another CYFR, `{:wrong_schema, sentence}` for one of another schema.

  A renewal that finds the row no longer this call's, or cannot write it,
  ends the call at once: the calling process exits `{:lease_lost, answer}`,
  since `fun` no longer holds the file.
  """
  @spec with_file(Target.t(), Prima.Instance.id(), (Prima.Instance.t() -> result)) ::
          {:ok, result} | {:error, refusal()}
        when result: term()
  def with_file(%Target{database: database}, instance_id, fun)
      when is_binary(instance_id) and is_function(fun, 1) do
    if exists?(database) do
      Arca.Instance.on_own_repo(database, [], fn repo ->
        with :ok <- this_file(database, instance_id) do
          held(
            repo,
            %Prima.Instance{id: instance_id, activation: Prima.Instance.new_activation()},
            fun
          )
        end
      end)
    else
      {:error, :missing}
    end
  end

  defp this_file(database, instance_id) do
    case Arca.SchemaFingerprint.verify(database) do
      :ok -> recorded(instance_id)
      {:error, sentence} -> {:error, {:wrong_schema, sentence}}
    end
  end

  defp recorded(instance_id) do
    case Arca.ServerMetaStorage.get(Arca.Instance.instance_key()) do
      {:ok, ^instance_id} -> :ok
      {:ok, _another} -> {:error, :wrong_instance}
      {:error, :not_found} -> {:error, :wrong_instance}
      {:error, _unanswered} -> {:error, :database_error}
    end
  end

  defp held(repo, instance, fun) do
    case Arca.ControlPlane.take_row(Atom.to_string(node()), instance.activation, @lease_ms) do
      {:ok, slot} ->
        renewer = renew(repo, slot)

        try do
          {:ok, fun.(instance)}
        after
          give_up(renewer)
        end

      {:busy, _row} ->
        {:error, :held_elsewhere}

      {:error, _unwritten} ->
        {:error, :database_error}
    end
  end

  # The lease's renewer: a process linked to the holder, on the same repo,
  # renewing the slot until it is told to give it up. It holds the slot's
  # latest fence, so it is the one that releases the row. Any renewal that
  # does not renew ends it, and through the link the holder.
  defp renew(repo, slot) do
    spawn_link(fn -> Arca.Instance.bound(repo, fn -> renewing(slot) end) end)
  end

  defp renewing(slot) do
    receive do
      {:give_up, from, ref} ->
        answer = Arca.ControlPlane.release_row(slot)
        send(from, {ref, answer})
    after
      @renew_ms ->
        case Arca.ControlPlane.renew_row(slot, @lease_ms) do
          {:ok, renewed} -> renewing(renewed)
          not_renewed -> exit({:lease_lost, not_renewed})
        end
    end
  end

  # The renewer answers once it has released the row and then ends
  # normally, which its link leaves this process alone for.
  defp give_up(renewer) do
    ref = Process.monitor(renewer)
    send(renewer, {:give_up, self(), ref})

    receive do
      {^ref, _released} -> Process.demonitor(ref, [:flush])
      {:DOWN, ^ref, :process, ^renewer, _reason} -> :ok
    end

    :ok
  end

  # arca:bypass-ok=B — whether the file exists, before any repo would make one.
  defp exists?(database), do: File.regular?(database)
end
