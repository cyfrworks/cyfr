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

  A description whose database or storage equals, holds or lies inside
  an open CYFR's database or storage, or whose browser address has an
  open CYFR's routing host, is refused `{:error, {:shared, field}}`,
  naming its own field, before anything starts: a removal of one must
  never reach another.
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
    for {id, _gate, {activation, state}} <- Openings.live(:gate),
        state in [:open, :closing] do
      %Instance{id: id, activation: activation}
    end
    |> Enum.sort_by(& &1.id)
  end

  @doc "Whether `instance`'s opening is live: its gate `:open` or `:closing`."
  @spec live?(Instance.t()) :: boolean()
  def live?(%Instance{} = instance), do: Gate.state(instance) in [:open, :closing]

  # Exclusive by its places and its browser host against every CYFR this
  # BEAM holds a live owner for, read from the registry's table: an owner
  # that has just ended holds nothing. An owner of the same id is its own
  # opening, which the caller joins.
  defp exclusive(%Description{id: id} = description) do
    mine = Owner.footprint(description)

    Openings.live(:owner)
    |> Enum.reject(fn {other, _owner, _footprint} -> other == id end)
    |> Enum.find_value(:ok, fn {_other, _owner, theirs} ->
      case shared(mine, theirs) do
        nil -> nil
        field -> {:error, {:shared, field}}
      end
    end)
  end

  # The field of the description being opened, the one its person can
  # change, that an open CYFR's footprint shares: the first of its places
  # that equals, holds or lies inside any of that CYFR's places, whichever
  # field that one is, then its browser host.
  defp shared(mine, theirs) do
    overlapping =
      for {field, place} <- mine.places,
          {_field, other} <- theirs.places,
          overlap?(place, other),
          do: field

    case overlapping do
      [field | _] -> field
      [] when mine.host != nil and mine.host == theirs.host -> :addresses
      [] -> nil
    end
  end

  # In one filesystem or one bucket, one place's segments begin with the
  # other's: `/` and a whole bucket hold every place in them, and `/a/b`
  # does not hold `/a/bc`.
  defp overlap?({space, a}, {space, b}), do: List.starts_with?(a, b) or List.starts_with?(b, a)
  defp overlap?(_a, _b), do: false
end
