# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Slots do
  @moduledoc """
  The turns' slots: a `Prima.Slots` of Aqua's own, apart from the
  execution slots (`Opus.Slots`), on `Prima.Slots`' defaults but for the
  child reserve: every holder is a turn, so all of the slots are the
  turns'. A turn holds one `:root` slot on its loop's process from its
  start to its end, keyed `{CYFR id, athanor id}` as a run's is, so Opus's
  key counts runs alone. A loop that dies gives its slot back with it.
  """

  @wait_ms 30_000

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(_opts), do: Prima.Slots.child_spec(name: __MODULE__, child_reserve: 0)

  @doc """
  Take the turn's slot on the calling process for `ctx`'s athanor,
  waiting up to 30 s. A refusal is the sentence it means to the person
  whose turn it holds back: a turn is no execution, so none reads
  `Prima.Slots.refusal/1`'s.
  """
  @spec take(Sanctum.Context.t()) :: {:ok, reference()} | {:error, String.t()}
  def take(%Sanctum.Context{instance: %Prima.Instance{id: id}, athanor_id: athanor_id})
      when is_binary(athanor_id) do
    case Prima.Slots.acquire(__MODULE__, {id, athanor_id}, :root, wait_ms: @wait_ms) do
      {:ok, ref} -> {:ok, ref}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  defp refusal(:key_cap),
    do: "This athanor is running as many turns as it can at once — send again once one ends"

  defp refusal(reason) when reason in [:capacity, :timeout],
    do: "This CYFR is running as many turns as it can at once — send again shortly"

  defp refusal(_unavailable), do: "Turns cannot start on this CYFR right now — send again shortly"

  @doc "Give a taken slot back, from the process that holds it."
  @spec give_back(reference() | nil) :: :ok
  def give_back(ref) when is_reference(ref), do: Prima.Slots.release(__MODULE__, ref)
  def give_back(nil), do: :ok
end
