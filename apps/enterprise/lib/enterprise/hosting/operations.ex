# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

# arca:bypass-ok=D — entire module: a hosted CYFR's places are the hosting
# application's own, made before any file of the CYFR exists and deleted
# after its last opening.
defmodule Enterprise.Hosting.Operations do
  @moduledoc """
  The operator's operations that outlive one call: a create and a
  removal, each persisted in its CYFR's row before anything is touched
  (`Enterprise.Hosting.Index`, "An operation is persisted before anything
  is touched"), and each finished or undone from that row alone at the
  next start (`recover/1`), before the CYFR serves.

  The manifest is the operation's kind, its CYFR's places
  (`Enterprise.Hosting.Layout.places/1`) as they were when it began, and
  when it began. Recovery reads the manifest's places, never the
  layout's, so a changed configuration never sends it elsewhere.

  **A removal**, once its row is `:removing`, runs these steps, each safe
  to run twice:

    1. the CYFR's opening, if any, is closed as an operator's close, whose
       `persist` keeps the row `:removing` and stores the wake time the
       close computed. A close that answers `:busy`, or fails before it
       commits, leaves the CYFR serving as before: the row turns `:open`
       and the removal is refused with that answer. A close that committed
       with a wake time already due when it was stored left outbox or
       recovery work: the row turns `:closed` with that wake time, so the
       next due-time opening finishes the work, and the removal is refused
       `:pending_work`;
    2. every disk the host's athanor ledger names for the CYFR
       (`Cyfr.HostState.athanors/2`) is retired through the programs
       controller (`Opus.Programs.retire_disk/1`), a person's whose row the
       CYFR's file no longer holds among them; an entry goes only once the
       keeper has answered its disk removed, and the CYFR's ledger folder
       once it holds none. Any disk not yet removed refuses the removal,
       which stays `:removing` for the next ask or start;
    3. its storage, a local root or an object-store prefix alike
       (`Arca.Instance.Offline.delete_storage/2`), then its folder: its
       database and its secrets;
    4. its row and its address.

  **A create** interrupted before its file was built is undone (its folder
  and its row deleted); one whose file was built is finished: its storage
  root made, and its row turned `:closed`.

  Nothing here logs or answers a key or a token.
  """

  require Logger

  alias Enterprise.Hosting.{Index, Layout, Row, Step}

  @typedoc "A removal's refusal; the row says where it stands."
  @type refusal ::
          :pending_work
          | :busy
          | {:close_failed, atom()}
          | {:disks, [term()]}
          | {:places, File.posix()}
          | :not_its_place
          | :held_elsewhere
          | term()

  @doc """
  The manifest of an operation of `kind` on the CYFR `id`, string keys,
  as the row holds it.
  """
  @spec manifest(String.t(), Prima.Instance.id()) :: map()
  def manifest(kind, id) when kind in ["create", "remove"] do
    places = Layout.places(id)

    %{
      "kind" => kind,
      "places" => %{
        "folder" => places.folder,
        "database" => places.database,
        "storage" => storage_place(places.storage),
        "secrets" => places.secrets
      },
      "started_at" => DateTime.to_iso8601(DateTime.utc_now())
    }
  end

  defp storage_place({:s3, options}),
    do: "s3:" <> Keyword.fetch!(options, :bucket) <> "/" <> Keyword.fetch!(options, :prefix)

  defp storage_place(root) when is_binary(root), do: root

  @doc """
  Finish or undo the operation `row` holds, at the hosting application's
  start (`Enterprise.Hosting.Recovery`), before its CYFR serves: a create
  whose file was built is finished, and one whose file was not is undone;
  a removal runs its steps again from the first. `:ok` once the row
  stands outside its operation (or is gone), a removal its close refused
  (`:pending_work`, `:busy`) among them, its row `:closed` or `:open`
  again; a refusal otherwise, the row left where it stands. A row left
  `open` or `closing` by a crash has no operation: the index's start has
  already turned it `:closed` and due.
  """
  @spec recover(Row.t()) :: :ok | {:error, term()}
  def recover(%Row{id: id, operation: %{"kind" => "create", "places" => places}}) do
    case Arca.Instance.built(places["database"]) do
      :ok ->
        finish_create(id, places)

      {:error, not_built} when not_built in [:missing, :unbuilt] ->
        undo_create(id, places)

      {:error, {:half_made, _sentence}} ->
        undo_create(id, places)

      {:error, _refused} = refused ->
        refused
    end
  end

  # A removal its close refused (work left, or busy) stands outside its
  # operation again, `:closed` with its wake time or `:open`: recovered,
  # and the operator asks for the removal again.
  def recover(%Row{id: id, operation: %{"kind" => "remove"} = manifest}) do
    case remove(id, manifest) do
      {:error, refused} when refused in [:pending_work, :busy] ->
        Logger.warning(
          "[Enterprise.Hosting] the removal of #{id} was not finished at this start " <>
            "(#{refused}); the CYFR stands as before, and its removal is asked again"
        )

        :ok

      answer ->
        answer
    end
  end

  def recover(%Row{}), do: {:error, :no_operation}

  @doc false
  # The create's last steps, once its file is built: the storage root,
  # then the row turned `:closed`, its operation done.
  @spec finish_create(Prima.Instance.id(), map()) :: :ok | {:error, term()}
  def finish_create(id, places) do
    with :ok <- make_storage(places["storage"]),
         {:ok, _row} <- Index.transition(id, :closed, operation: nil) do
      :ok
    end
  end

  @doc false
  # A create stopped before its file was built: its folder, secrets and
  # any half-made file, and then its row. No object was written for it.
  @spec undo_create(Prima.Instance.id(), map()) :: :ok | {:error, term()}
  def undo_create(id, places) do
    with :ok <- delete_folder(places["folder"]) do
      case Index.delete(id) do
        :ok -> :ok
        {:error, :not_found} -> :ok
        {:error, _refused} = refused -> refused
      end
    end
  end

  defp make_storage("s3:" <> _bucket_prefix), do: :ok

  defp make_storage(root) do
    case File.mkdir_p(root) do
      :ok -> :ok
      {:error, reason} -> {:error, {:places, reason}}
    end
  end

  @doc """
  Run a removal's steps (the module's "A removal") for the CYFR `id`,
  whose row is `:removing` with `manifest`. `:ok` once its row is gone.
  """
  @spec remove(Prima.Instance.id(), map()) :: :ok | {:error, refusal()}
  def remove(id, %{"kind" => "remove", "places" => places}) do
    with :ok <- close_for_removal(id),
         :ok <- Step.reached(:remove_closed),
         :ok <- retire_disks(id),
         :ok <- Step.reached(:remove_disks),
         :ok <- delete_places(id, places),
         :ok <- Step.reached(:remove_places) do
      case Index.delete(id) do
        :ok -> :ok
        {:error, :not_found} -> :ok
        {:error, _refused} = refused -> refused
      end
    end
  end

  # ── the close ────────────────────────────────────────────────────────

  defp close_for_removal(id) do
    case Cyfr.Instances.close(id, :operator, removing_persist(id)) do
      {:ok, _wake_at} -> left_work(id)
      {:error, :not_open} -> left_work(id)
      {:error, :busy} -> serves_on(id, :busy)
      {:error, {:failed, step, _reason}} -> failed_close(id, step)
    end
  end

  # The close's `persist`: the row stays `:removing` and holds the wake
  # time the close computed, written before the lease is released.
  defp removing_persist(id) do
    fn %{state: :closing, wake_at: wake_at} ->
      case Index.transition(id, :removing, wake_at: wake_at) do
        {:ok, _row} ->
          Step.reached(:close_persisted)

        {:error, _refused} = refused ->
          refused
      end
    end
  end

  # The removal cleared the row's wake time as it began, so a wake time
  # the row holds now is the one its close stored. One already due when
  # it was stored is outbox or recovery work the close could not wait
  # out: the CYFR goes back to `:closed` with it, and its next opening
  # does that work before a removal is asked again.
  defp left_work(id) do
    case Index.fetch(id) do
      {:ok, %Row{state: :removing, wake_at: %DateTime{} = wake_at, updated_at: stored}} ->
        if DateTime.compare(wake_at, stored) == :gt do
          :ok
        else
          with {:ok, _row} <- Index.transition(id, :closed), do: {:error, :pending_work}
        end

      {:ok, %Row{state: :removing}} ->
        :ok

      {:ok, %Row{state: state}} ->
        {:error, {:not_allowed, state, :removing}}

      # A removal finished before: the steps left find nothing to do.
      :error ->
        :ok
    end
  end

  # Phase 1 is reversible: after it the CYFR serves as before, and its row
  # says so again.
  defp serves_on(id, answer) do
    with {:ok, _row} <- Index.transition(id, :open), do: {:error, answer}
  end

  # A close that failed before its commit left the CYFR serving; one that
  # failed after it ended the opening all the same, and the removal stays
  # `:removing`, asked again by the operator or the next start.
  defp failed_close(id, step) do
    case Cyfr.Instances.fetch(id) do
      {:ok, _live} -> serves_on(id, {:close_failed, step})
      :error -> {:error, {:close_failed, step}}
    end
  end

  # ── the disks ────────────────────────────────────────────────────────

  # Every disk is asked, so one slow disk holds no other back; the ledger
  # folder goes only once every entry has.
  defp retire_disks(id) do
    root = Cyfr.HostState.root()

    with {:ok, athanors} <- Cyfr.HostState.athanors(root, id) do
      case athanors |> Enum.map(&Opus.Programs.retire_disk/1) |> Enum.reject(&(&1 == :ok)) do
        [] ->
          Cyfr.HostState.forget_cyfr(root, id)

        refused ->
          reasons = refused |> Enum.map(fn {:error, reason} -> reason end) |> Enum.uniq()
          {:error, {:disks, reasons}}
      end
    end
  end

  # ── the places ───────────────────────────────────────────────────────

  # The storage first, by the one call for a local root and an object
  # store prefix alike, which refuses a place that does not end in the
  # CYFR's id and a file whose lease is held; then the folder, its
  # database and secrets with it. The manifest names no credential, so an
  # object store is reached with the host's own options for that prefix.
  defp delete_places(id, %{"folder" => folder} = places) do
    with :ok <- Arca.Instance.Offline.delete_storage(target(id, places), id),
         do: delete_folder(folder)
  end

  @doc false
  # The CYFR's file and storage as Arca reaches them offline, from a
  # manifest's places.
  @spec target(Prima.Instance.id(), map()) :: Arca.Instance.Target.t()
  def target(id, %{"database" => database, "storage" => storage}),
    do: %Arca.Instance.Target{database: database, storage: target_storage(id, storage)}

  defp target_storage(id, "s3:" <> _bucket_prefix), do: Layout.places(id).storage
  defp target_storage(_id, root), do: {:local, root}

  defp delete_folder(folder) do
    case File.rm_rf(folder) do
      {:ok, _removed} -> :ok
      {:error, reason, _file} -> {:error, {:places, reason}}
    end
  end
end
