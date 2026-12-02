# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.StorageReserve do
  @moduledoc """
  The storage-reserve latch, `ok` or `depleted`, as the layers that
  admit and write read it for a CYFR (`ARCHITECTURE.md` §6.9).

  The host's monitor (`Cyfr.StorageReserve`, one an opening) is the one
  writer: it reads the free space of the filesystems its CYFR writes to,
  keeps the reserve file, and sets that CYFR's latch here. While it reads `depleted`,
  Arca's write gate refuses every new byte of an athanor's tree
  (`refusal/0`), the decision log refuses its appends rather than spend
  the freed reserve, and Sanctum's gate admits only reads, the operations
  declared `reduces_authority` and the confirmations they need. Deletes
  still reclaim space, and the server's own lease, claim and shutdown
  writes are never refused.

  The latch is each opening's own: a row of the opening's table
  (`Arca.Instance.standing_table/1`), set by that opening's monitor from
  the filesystems its CYFR writes to, and gone with the opening. So one
  CYFR's full filesystem latches that CYFR and no other, and a later
  opening of it derives its latch afresh. Every write reads it, and it
  changes only when the monitor's reading crosses the mark. Before the
  monitor first derives it at an opening it reads `ok`, so the steps
  before the gate, which admit no work, are never refused; the monitor
  derives it before the gate opens. An opening that is not open here
  reads `ok`: its writes are refused by its binding, not by the reserve.
  """

  use Prima.InstanceParticipant

  @key __MODULE__

  @typedoc "The latch's two states."
  @type state :: :ok | :depleted

  @doc "The latch as `instance`'s monitor last set it, `ok` before any setting."
  @spec state(Prima.Instance.t()) :: state()
  def state(%Prima.Instance{} = instance) do
    with {:ok, table} <- Arca.Instance.standing_table(instance),
         [{@key, state}] <- :ets.lookup(table, @key) do
      state
    else
      _unset_or_closed -> :ok
    end
  rescue
    # The table went with its opening between the lookup and the read.
    ArgumentError -> :ok
  end

  @doc "Whether the latch reads `depleted` for `instance`'s writes."
  @spec depleted?(Prima.Instance.t()) :: boolean()
  def depleted?(%Prima.Instance{} = instance), do: state(instance) == :depleted

  @doc """
  Set `instance`'s latch: its opening's monitor's alone
  (`Cyfr.StorageReserve`). `{:error, :instance_closed}` once that opening
  has ended.
  """
  @spec put(Prima.Instance.t(), state()) :: :ok | {:error, :instance_closed}
  def put(%Prima.Instance{} = instance, state) when state in [:ok, :depleted] do
    case Arca.Instance.standing_table(instance) do
      {:ok, table} ->
        true = :ets.insert(table, {@key, state})
        :ok

      :none ->
        {:error, :instance_closed}
    end
  rescue
    ArgumentError -> {:error, :instance_closed}
  end

  @doc "The refusal of a write the depleted latch stops."
  @spec refusal() :: {:unavailable, :storage_reserve}
  def refusal, do: {:unavailable, :storage_reserve}

  @doc """
  The local filesystem roots `instance`'s storage writes: its storage root
  where it is local, none where it is the object store, which is outside
  the reserve, and none for an opening that is not open here.
  """
  @spec local_roots(Prima.Instance.t()) :: [Path.t()]
  def local_roots(%Prima.Instance{} = instance) do
    case Arca.Instance.target(instance) do
      {:ok, %Arca.Instance.Target{storage: {:local, root}}} -> [root]
      _object_store_or_closed -> []
    end
  end
end
