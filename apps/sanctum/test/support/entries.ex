# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Test.Entries do
  @moduledoc """
  The entry-facts port for a suite with no Compendium.

  The host installs `Compendium.ConsentFacts` at its boot. This suite
  boots Arca and Sanctum alone, and an uninstalled port raises where an
  athanor is filled (`Sanctum.Consent.Entries.fill/4`), which every
  sign-in asks for. So the suite installs this one when nothing is
  installed: it answers every fact unavailable, as an uninstalled port
  answers them, and fills nothing; but a default canvas, which a case
  that installs this port gives the process that makes a shared thread
  (`put_default_canvas/1`).
  """

  @behaviour Sanctum.Consent.Entries

  @doc "Install this port unless a boot already installed one."
  @spec install!() :: :ok
  def install! do
    Sanctum.Consent.Entries.impl!()
    :ok
  rescue
    Sanctum.Consent.Entries.NotInstalledError ->
      Sanctum.Consent.Entries.install!(__MODULE__)
      :ok
  end

  @impl true
  def get_entry(_ctx, _name, _version, _publisher, _type), do: unavailable()
  @impl true
  def frame_kind(_ctx), do: unavailable()

  @doc """
  The default canvas the calling process's makings read: `answer`, an
  answer of `c:Sanctum.Consent.Entries.default_canvas/1`, or a function
  of the maker's context that answers one. Unset, it is unavailable.
  """
  @spec put_default_canvas(term()) :: :ok
  def put_default_canvas(answer) do
    Process.put({__MODULE__, :default_canvas}, answer)
    :ok
  end

  @impl true
  def default_canvas(ctx) do
    case Process.get({__MODULE__, :default_canvas}) do
      nil -> unavailable()
      answer when is_function(answer, 1) -> answer.(ctx)
      answer -> answer
    end
  end

  @impl true
  def fill(_instance, _athanor, _ctx, "provision"), do: {:error, :unavailable}
  def fill(_instance, _athanor, _ctx, _entry_kind), do: :ok

  defp unavailable, do: {:error, :entry_facts_unavailable}
end
