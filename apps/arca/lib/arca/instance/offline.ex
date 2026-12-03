# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Instance.Offline do
  @moduledoc """
  A maintenance command's hands on one CYFR's file, by its target
  (`Arca.Instance.Target`), with no opening of it running and no
  application started: each operation opens the file on a repo of its own
  (`Arca.Instance.on_own_repo/2`), under no name and reached by its pid
  alone, and stops it before it returns, every handle of this BEAM on the
  file and its WAL closed with it (`Arca.Repo.Connection`), so the caller
  may overwrite or delete the file as soon as it has its answer. Three
  operations, kept apart:

    * `holders/1`, the inspection: who holds the file's lease now, read
      through a read-only connection. It takes no lease, so it never counts
      itself, and it never makes a file.
    * `create/2`, the exclusive creation: a fresh file at a path where none
      exists, migrated, checked and recording the CYFR's id. Besides an
      opening of a fresh file, it is the only way a file comes to exist.
    * `with_file/3`, the fenced mutation: the file's lease taken for an
      activation of its own, renewed while the callback runs, and released
      before it returns, also when the callback raises. Every write the
      callback makes verifies the slot it is handed in its own
      transaction, so a write after the row was taken writes nothing.

  The lease is the row every opening takes (`Arca.ControlPlane`): while a
  fenced mutation holds it no opening starts on the file, and while an
  opening holds it the mutation is refused.

  Its slot is no opening's: no claim is written under it, and it is never
  declared open (`Arca.ControlPlane.declare_open/1`).

  Beside them, `delete_storage/2` deletes a closed CYFR's storage, its
  local root or its object-store prefix, once no one holds its file.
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

  @typedoc "Why a file is not one a maintenance command acts on (`Arca.Instance.built/1`)."
  @type unbuilt ::
          :missing | :unbuilt | {:half_made | :wrong_schema | :unopenable, String.t()}

  @typedoc """
  Why a fenced mutation did not run, or, for `:not_released`, ran and
  could not give the lease up.
  """
  @type refusal ::
          unbuilt()
          | :held_elsewhere
          | :wrong_instance
          | :database_error
          | {:tenant_tables, String.t()}
          | {:not_released, term()}

  @doc """
  The file's live holders: its lease row while the lease stands on the
  database's clock, `[]` once it has run out or was released, and `[]` for
  a file that does not exist, which no one holds. Read before any pool
  opens the file (`Arca.ControlPlane.roster_unopened/1`); nothing is
  written and no lease is taken.
  A file that is not built is answered as `Arca.Instance.built/1` judges
  it (`:unbuilt`, a half-made file, another schema's), and
  `{:error, :database_error}` when the file does not answer.
  """
  @spec holders(Target.t()) :: {:ok, [holder()]} | {:error, unbuilt() | :database_error}
  def holders(%Target{database: database}) do
    case Arca.Instance.built(database) do
      :ok ->
        case Arca.ControlPlane.roster_unopened(database) do
          {:ok, rows} -> {:ok, Enum.map(rows, &holder/1)}
          {:error, _unanswered} -> {:error, :database_error}
        end

      {:error, :missing} ->
        {:ok, []}

      {:error, _unbuilt} = refused ->
        refused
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
  Delete the storage of the CYFR `instance_id`, `target.storage`, for good:
  its local root, or every object under its object-store prefix (by the
  adapter's own listing and batch delete, `Arca.Adapters.S3`). The CYFR is
  being removed and no opening of it runs.

  Refused, deleting nothing: `:not_its_place` unless the place ends in
  the CYFR's own id (a local root `…/<id>/storage`, a prefix `…/<id>`), so
  a wrong or empty place can never reach a bucket's root or another
  CYFR's objects; `:held_elsewhere` while the file's lease is held
  (`holders/1`), and `holders/1`'s own refusals. A file that no longer
  exists is held by no one. Safe to run twice: storage already gone is
  `:ok`.
  """
  @spec delete_storage(Target.t(), Prima.Instance.id()) ::
          :ok | {:error, :not_its_place | :held_elsewhere | unbuilt() | :database_error | term()}
  def delete_storage(%Target{storage: storage} = target, instance_id)
      when is_binary(instance_id) do
    with {:ok, place} <- own_place(storage, instance_id),
         {:ok, []} <- holders(target) do
      delete_place(place)
    else
      {:ok, [_holder | _]} -> {:error, :held_elsewhere}
      {:error, _refused} = refused -> refused
    end
  end

  defp own_place({:local, root}, id) when is_binary(root) do
    root = Path.expand(root)

    if Prima.Instance.valid_id?(id) and Enum.take(Path.split(root), -2) == [id, "storage"],
      do: {:ok, {:local, root}},
      else: {:error, :not_its_place}
  end

  defp own_place({:s3, options}, id) do
    prefix = String.trim(to_string(options[:prefix]), "/")

    if Prima.Instance.valid_id?(id) and List.last(String.split(prefix, "/")) == id,
      do: {:ok, {:s3, Keyword.put(options, :prefix, prefix)}},
      else: {:error, :not_its_place}
  end

  defp own_place(_storage, _id), do: {:error, :not_its_place}

  defp delete_place({:s3, options}), do: Arca.Adapters.S3.delete_prefix(options)

  defp delete_place({:local, root}) do
    # arca:bypass-ok=B — a closed CYFR's whole storage root, with no repo
    # open on it and no CYFR bound.
    case File.rm_rf(root) do
      {:ok, _removed} -> :ok
      {:error, reason, _file} -> {:error, reason}
    end
  end

  @doc """
  Make the CYFR `instance_id`'s file at `target.database`, where none
  exists: the file is created exclusively, so of two creators one makes it;
  then it is migrated, its schema and tenant roster checked and the id
  recorded (`Arca.Instance.check_file/3`, as an opening of a fresh file
  does). A file this call made and could not finish is removed again, so
  the next call starts from nothing.

  A file already at the path, the other creator's among them, is left as
  it is and refused as it stands when this call finds it
  (`Arca.Instance.built/1`): `:unbuilt` for one that holds no table yet,
  `{:half_made, sentence}` for one holding only the migrations' ledger,
  and `:exists` for any other.
  """
  @spec create(Target.t(), Prima.Instance.id()) ::
          :ok
          | {:error,
             :exists
             | :unbuilt
             | :wrong_instance
             | {:half_made | :wrong_schema | :tenant_tables | :unopenable, String.t()}}
  def create(%Target{database: database}, instance_id) when is_binary(instance_id) do
    case make(database) do
      :ok ->
        case Arca.Instance.check_file(instance_id, database, :open) do
          :ok ->
            :ok

          refused ->
            unmake(database)
            refused
        end

      {:error, :exists} ->
        existing(database)

      {:error, _unmade} = refused ->
        refused
    end
  end

  # What stands where the creation found a file: said as it is when it is
  # not a CYFR's yet, so the answer does not send its reader back here.
  defp existing(database) do
    case Arca.Instance.built(database) do
      {:error, :unbuilt} = unbuilt -> unbuilt
      {:error, {:half_made, _sentence}} = half_made -> half_made
      _other -> {:error, :exists}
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
  of it runs: the file must exist, be built, be of this release's schema
  and record `instance_id`, by the opening's own check
  (`Arca.Instance.check_file/3`, which migrates and records nothing here);
  then its lease is taken for an activation of this call's
  own (`Prima.Instance.new_activation/0`), and `fun` runs with the file's
  repo bound in the calling process. The lease is renewed while `fun`
  runs, and released before this returns, whether `fun` answered or
  raised, so a snapshot taken afterwards carries no live lease. Answers
  `{:ok, fun's answer}` once the lease is released; `fun`'s raise is
  raised again once the release was tried.

  Refused with nothing written: the refusals of `Arca.Instance.built/1`
  (`:missing`, `:unbuilt`, a half-made file, another schema's),
  `:held_elsewhere` while another holder's lease stands, `:wrong_instance`
  for a file of another CYFR.

  `fun` is handed the instance this call holds the file as, the CYFR
  `instance_id` under an activation of this call's own, and the slot it
  holds (`Arca.ControlPlane.slot/1`'s shape, its `owner` that
  activation). `fun` runs bound to the file under that instance
  (`Arca.Instance.bound/3`), so an Arca function given an actor of it, or
  it, reaches this file and no other; it is open nowhere else, so nothing
  outside `fun` reaches it as that instance. Every write `fun` makes names
  that slot to its transaction, which verifies it
  (`Arca.ControlPlane.verify_held/1`) and writes nothing once the row is
  another's or its lease has run out. The slot is the take's: a renewal
  moves its fence and keeps its node, owner and generation, which is
  what the verification compares.

  A renewal that finds the row no longer this call's, or cannot write it,
  ends the call at once: the calling process exits `{:lease_lost, answer}`,
  since `fun` no longer holds the file. A lease that could not be released
  once `fun` answered is `{:error, {:not_released, answer}}`, `answer` the
  release's, and `fun`'s answer is not returned: the row stands until its
  lease runs out (15 s), and a start before then is refused once.
  """
  @spec with_file(
          Target.t(),
          Prima.Instance.id(),
          (Prima.Instance.t(), Arca.ControlPlane.slot() -> result)
        ) ::
          {:ok, result} | {:error, refusal()}
        when result: term()
  def with_file(%Target{database: database}, instance_id, fun)
      when is_binary(instance_id) and is_function(fun, 2) do
    with :ok <- Arca.Instance.check_file(instance_id, database, :held) do
      instance = %Prima.Instance{id: instance_id, activation: Prima.Instance.new_activation()}
      Arca.Instance.on_own_repo(database, fn repo -> held(repo, instance, fun) end)
    end
  end

  defp held(repo, %Prima.Instance{activation: activation} = instance, fun) do
    case Arca.ControlPlane.take_row(Atom.to_string(node()), activation, @lease_ms) do
      {:ok, slot} ->
        renewer = renew(repo, slot)

        answer =
          try do
            Arca.Instance.bound(repo, instance, fn -> fun.(instance, slot) end)
          catch
            kind, reason ->
              _ = give_up(renewer)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end

        case give_up(renewer) do
          :ok -> {:ok, answer}
          not_released -> {:error, {:not_released, not_released}}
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

  # The renewer answers the release's own answer once it has written it,
  # and then ends normally, which its link leaves this process alone for.
  # A renewer that ended before it answered released nothing.
  defp give_up(renewer) do
    ref = Process.monitor(renewer)
    send(renewer, {:give_up, self(), ref})

    receive do
      {^ref, released} ->
        Process.demonitor(ref, [:flush])
        released

      {:DOWN, ^ref, :process, ^renewer, reason} ->
        {:renewer_ended, reason}
    end
  end
end
