# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances do
  @moduledoc """
  The open CYFRs of this BEAM: opening one from its description, and
  which openings are live.

  `open/1` starts the CYFR's owner (`Cyfr.Instances.Owner`) under
  `Cyfr.Instances.Supervisor`; a caller in this BEAM asking for the same
  id while it opens joins that one opening and gets its answer. A claimant
  anywhere else, another BEAM or an offline command, finds the file's
  lease live and is refused `:held_elsewhere`.

  `fetch/1`, `open_instances/0` and `live?/1` read the openings' registry
  (`Cyfr.Instances.Registry`), an ETS table, and never call a process. An
  opening is live while its gate is `:open` or `:closing`.

  The owners announce `opened`, `closing` and `closed` on the host topic
  `Cyfr.Bus.instances/0` (`Cyfr.Bus.InstanceEvent`).
  """

  alias Cyfr.Instances.{Description, Gate, Owner}
  alias Cyfr.Instances.Registry, as: Openings
  alias Prima.Instance

  @doc """
  Open `description`'s CYFR, or join its opening already under way, and
  answer its instance or the refusal that ended the opening.

  A description that shares its database, its storage or its browser
  address's host with an open CYFR's is refused `{:error, {:shared,
  field}}` before anything starts: a removal of one must never reach
  another.
  """
  @spec open(Description.t()) :: {:ok, Instance.t()} | {:error, term()}
  def open(%Description{id: id} = description) do
    # An owner registers its name before its opening runs, so a caller
    # that finds one waits for that opening's own answer, refusal included,
    # rather than queueing behind it at the supervisor to start another.
    case Openings.lookup({:owner, id}) do
      {:ok, owner, _footprint} -> Owner.instance(owner)
      :error -> start(description)
    end
  end

  defp start(description) do
    with :ok <- exclusive(description) do
      case DynamicSupervisor.start_child(Cyfr.Instances.Supervisor, {Owner, description}) do
        {:ok, owner} -> Owner.instance(owner)
        {:error, {:already_started, owner}} -> Owner.instance(owner)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "The live opening of the CYFR `id`."
  @spec fetch(Instance.id()) :: {:ok, Instance.t()} | :error
  def fetch(id) when is_binary(id) do
    case Openings.lookup({:gate, id}) do
      {:ok, _gate, {activation, state}} when state in [:open, :closing] ->
        {:ok, %Instance{id: id, activation: activation}}

      _none ->
        :error
    end
  end

  @doc "Every live opening."
  @spec open_instances() :: [Instance.t()]
  def open_instances do
    Registry.select(Openings, [
      {{{:gate, :"$1"}, :"$4", {:"$2", :"$3"}},
       [{:orelse, {:==, :"$3", :open}, {:==, :"$3", :closing}}], [{{:"$1", :"$2", :"$4"}}]}
    ])
    # A gate that died is listed until the registry handles its exit.
    |> Enum.filter(fn {_id, _activation, gate} -> Process.alive?(gate) end)
    |> Enum.map(fn {id, activation, _gate} -> %Instance{id: id, activation: activation} end)
    |> Enum.sort_by(& &1.id)
  end

  @doc "Whether `instance`'s opening is live: its gate `:open` or `:closing`."
  @spec live?(Instance.t()) :: boolean()
  def live?(%Instance{} = instance), do: Gate.state(instance) in [:open, :closing]

  # Exclusive by database, storage and browser host against every CYFR this
  # BEAM holds an owner for, read from the registry's table. An owner of the
  # same id is its own opening, which the caller joins.
  defp exclusive(%Description{id: id} = description) do
    mine = Owner.footprint(description)

    Registry.select(Openings, [{{{:owner, :"$1"}, :_, :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.reject(fn {other, _footprint} -> other == id end)
    |> Enum.find_value(:ok, fn {_other, theirs} ->
      cond do
        overlaps?(mine.database, theirs.database) -> {:error, {:shared, :database}}
        storage_overlaps?(mine.storage, theirs.storage) -> {:error, {:shared, :storage}}
        mine.host != nil and mine.host == theirs.host -> {:error, {:shared, :addresses}}
        true -> nil
      end
    end)
  end

  defp storage_overlaps?({:local, a}, {:local, b}), do: overlaps?(a, b)

  defp storage_overlaps?({:s3, bucket, a}, {:s3, bucket, b}),
    do: overlaps?("/" <> (a || ""), "/" <> (b || ""))

  defp storage_overlaps?(_a, _b), do: false

  # Equal, or one inside the other.
  defp overlaps?(a, b) do
    a = Path.expand(a)
    b = Path.expand(b)
    a == b or String.starts_with?(a, b <> "/") or String.starts_with?(b, a <> "/")
  end
end
