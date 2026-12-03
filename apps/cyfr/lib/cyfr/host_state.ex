# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# arca:bypass-ok=D — entire module: the host's state folder is the host's
# own, outside every athanor's tree and every adapter.
defmodule Cyfr.HostState do
  @moduledoc """
  The host's state: a folder the host's configuration names
  (`config :cyfr, :host_state_path`; in the release `host` under the data
  root, a name Arca's layout never uses), which no CYFR's file holds any of.
  The machine's backup carries it beside the keeper's volume, so the two
  roll back together.

  It holds what the programs controller (`Opus.Programs.Box`) needs to
  outlive one BEAM:

    * **the generation**, `controller.generation`: one number per boot of
      the BEAM, minted once at its start (`mint_generation/0`). The backends
      role refuses a control message below the highest `(generation, seq)`
      it has taken, so a boot's generation is above every earlier boot's,
      and a controller restarted inside one boot keeps it;
    * **the athanor ledger**, `controller/athanors/<instance id>/<sha256 hex
      of the encoded athanor>`, holding that athanor: the inventory of the
      disks the keeper may hold for a CYFR, readable whatever state that
      CYFR's file is in. An entry is made durable before the role hears of
      any work that can make the athanor's disk, and deleted only once the
      role has confirmed that disk's retirement.

  Every write is made durable as the keeper makes its own records: a
  temporary file synced and renamed into place, then its folder synced.
  """

  alias Prima.Instance.Wire

  @generation_file "controller.generation"
  @ledger ["controller", "athanors"]

  @doc """
  Mint this boot's generation: read the folder's `controller.generation`
  (none: 0), write the next number durably and keep it for `generation/0`.
  A folder that is not configured mints none. A file that does not hold a
  generation, or a write that fails, raises: no program may run under a
  generation the role could already have seen.
  """
  @spec mint_generation() :: :ok
  def mint_generation do
    case root() do
      nil ->
        :ok

      root ->
        generation =
          case next_generation(root) do
            {:ok, generation} ->
              generation

            {:error, reason} ->
              raise "the programs controller's generation could not be minted in " <>
                      "#{Path.join(root, @generation_file)}: #{Prima.LoggerContext.shape(reason)}"
          end

        :persistent_term.put({__MODULE__, :generation}, generation)
    end
  end

  @doc "This boot's generation, or nil where no folder is configured."
  @spec generation() :: pos_integer() | nil
  def generation, do: :persistent_term.get({__MODULE__, :generation}, nil)

  @doc "The configured folder, or nil."
  @spec root() :: Path.t() | nil
  def root, do: Application.get_env(:cyfr, :host_state_path)

  @doc """
  The generation after the one `root`'s file holds, written durably in its
  place: 1 where there is no file.
  """
  @spec next_generation(Path.t()) :: {:ok, pos_integer()} | {:error, term()}
  def next_generation(root) when is_binary(root) do
    file = Path.join(root, @generation_file)

    with {:ok, current} <- read_generation(file),
         next = current + 1,
         :ok <- write_durably(root, file, Integer.to_string(next)) do
      {:ok, next}
    end
  end

  defp read_generation(file) do
    case File.read(file) do
      {:ok, text} ->
        case Integer.parse(String.trim(text)) do
          {generation, ""} when generation > 0 -> {:ok, generation}
          _other -> {:error, :malformed}
        end

      {:error, :enoent} ->
        {:ok, 0}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Record `athanor`, an athanor as the backends role is sent it
  (`Prima.Instance.Wire.encode/2`), in `root`'s ledger, durably. Recording
  one already there makes it durable again and changes nothing.
  """
  @spec record_athanor(Path.t(), String.t()) :: :ok | {:error, term()}
  def record_athanor(root, athanor) when is_binary(root) and is_binary(athanor) do
    with {:ok, file} <- ledger_file(root, athanor),
         do: write_durably(root, file, athanor)
  end

  @doc """
  Delete `athanor`'s ledger entry: the role has confirmed its disk's
  retirement. An entry that is not there is already gone.
  """
  @spec forget_athanor(Path.t(), String.t()) :: :ok | {:error, term()}
  def forget_athanor(root, athanor) when is_binary(root) and is_binary(athanor) do
    with {:ok, file} <- ledger_file(root, athanor) do
      case File.rm(file) do
        :ok -> sync_folder(Path.dirname(file))
        {:error, :enoent} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  The athanors `root`'s ledger holds for the CYFR `instance_id`, each as
  it was recorded: every disk the keeper may hold for that CYFR, read
  whatever state its file is in. A temporary file of a write that never
  landed is no entry. An entry whose name is not the digest of an athanor
  of that CYFR is refused, never skipped: a removal that went on past it
  could leave its disk.
  """
  @spec athanors(Path.t(), String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def athanors(root, instance_id) when is_binary(root) and is_binary(instance_id) do
    with {:ok, folder} <- cyfr_folder(root, instance_id) do
      case File.ls(folder) do
        {:ok, names} ->
          names
          |> Enum.reject(&String.ends_with?(&1, ".tmp"))
          |> Enum.sort()
          |> Enum.reduce_while({:ok, []}, fn name, {:ok, acc} ->
            case read_entry(folder, name, instance_id) do
              {:ok, athanor} -> {:cont, {:ok, [athanor | acc]}}
              {:error, _reason} = refused -> {:halt, refused}
            end
          end)
          |> then(fn
            {:ok, athanors} -> {:ok, Enum.reverse(athanors)}
            refused -> refused
          end)

        {:error, :enoent} ->
          {:ok, []}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Delete the CYFR `instance_id`'s ledger folder once it holds no entry,
  with any temporary file of a write that never landed: the CYFR is
  removed and every disk of it retired. A folder that still holds an
  entry is refused `:not_empty` and left as it is; one that is not there
  is already gone.
  """
  @spec forget_cyfr(Path.t(), String.t()) :: :ok | {:error, term()}
  def forget_cyfr(root, instance_id) when is_binary(root) and is_binary(instance_id) do
    with {:ok, folder} <- cyfr_folder(root, instance_id),
         {:ok, []} <- athanors(root, instance_id) do
      case File.rm_rf(folder) do
        # A host whose ledger was never written has no folder to sync.
        {:ok, []} -> :ok
        {:ok, _removed} -> sync_folder(Path.dirname(folder))
        {:error, reason, _file} -> {:error, reason}
      end
    else
      {:ok, [_ | _]} -> {:error, :not_empty}
      {:error, _reason} = refused -> refused
    end
  end

  defp cyfr_folder(root, instance_id) do
    if Prima.Instance.valid_id?(instance_id),
      do: {:ok, Path.join([root | @ledger] ++ [instance_id])},
      else: {:error, :not_an_instance}
  end

  defp read_entry(folder, name, instance_id) do
    with {:ok, athanor} <- File.read(Path.join(folder, name)) do
      case Wire.decode(athanor) do
        {:ok, {^instance_id, _local}} ->
          if Prima.Digest.sha256_hex(athanor) == name,
            do: {:ok, athanor},
            else: {:error, {:malformed_entry, name}}

        _other ->
          {:error, {:malformed_entry, name}}
      end
    end
  end

  # An athanor that names no CYFR has no place in the ledger.
  defp ledger_file(root, athanor) do
    case Wire.decode(athanor) do
      {:ok, {instance_id, _local}} ->
        digest = Prima.Digest.sha256_hex(athanor)
        {:ok, Path.join([root | @ledger] ++ [instance_id, digest])}

      :error ->
        {:error, :not_an_athanor}
    end
  end

  # The bytes in a temporary file beside `file`, synced and renamed over
  # it, then every folder from the file's up to the one holding `root`
  # synced, so a crash leaves the old content or the new, and a folder
  # made for it stays made. Each write has a temporary file of its own:
  # two writes of one entry at once each land whole.
  defp write_durably(root, file, content) do
    folder = Path.dirname(file)
    temporary = "#{file}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.mkdir_p(folder),
         :ok <- write_synced(temporary, content),
         :ok <- File.rename(temporary, file),
         do: sync_up(folder, Path.dirname(root))
  end

  defp sync_up(folder, stop) do
    with :ok <- sync_folder(folder) do
      if folder == stop or Path.dirname(folder) == folder,
        do: :ok,
        else: sync_up(Path.dirname(folder), stop)
    end
  end

  defp write_synced(file, content) do
    with {:ok, fd} <- :file.open(file, [:write, :raw, :binary]) do
      try do
        with :ok <- :file.write(fd, content), do: :file.sync(fd)
      after
        :file.close(fd)
      end
    end
  end

  defp sync_folder(folder) do
    with {:ok, fd} <- :file.open(folder, [:read, :raw, :directory]) do
      try do
        :file.sync(fd)
      after
        :file.close(fd)
      end
    end
  end
end
