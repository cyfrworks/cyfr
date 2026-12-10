# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.AgentConfig do
  require Logger

  @moduledoc """
  The soul's and the crew's definitions as a turn reads them. A crew
  member's `"tools"` are the soul's (`Aqua.Files.Agent.under_soul/2`);
  the brain each names is resolved by `Aqua.Models.release/2`.

  `roster/1` reads the athanor's `aqua/` tree in-process
  (`Aqua.Files.Agent`) — the same files the `aqua` tool serves, without
  the tool's round trip — and answers string-keyed maps in the tool's own
  projection. Every write goes through the `aqua` tool.
  """

  alias Sanctum.Context

  # What a storage fault reads as on the tape: the adapter's term is for
  # the log, the person gets the one sentence every storage-backed answer
  # gives.
  @unavailable {:unavailable, "The athanor's Aqua tree"}

  @doc """
  The athanor's agents, read once: the soul first, then the crew by name,
  disabled ones dropped — each as the string-keyed map the `aqua` tool's
  `list` with `detail` answers (`"name"`, `"title"`, `"description"`,
  `"avoid"`, `"type"`, `"tools"`, `"brain_ref"`,
  `"program"`, `"model"`, `"options"`, and the soul's `"holder"`, who it
  runs on, `Aqua.Files.Agent.seated/2`); the soul's prompt, which no
  reader of the roster needs, is not in it.

  Fails as it reads: a tree that cannot be listed is
  `{:error, {:unavailable, _}}`, never an empty roster a turn would
  quietly run without a crew. A single file that fails to parse is skipped
  and logged — one broken crew member must not take the soul down
  (`Aqua.Files.Agent.list/1`).

  The read is also where an athanor gets its Aqua and its bundle on first
  need: Aqua's own files are seeded first (`Aqua.Files.Seed.ensure/1`,
  which answers at once once made, and leaves the read to what the
  athanor holds while the fill's claim keeps it out), and only then is a
  fill asked for (`Sanctum.Provisioning.start_provisioning/1`), so the two
  never race for the athanor's claim. The `aqua` tool hooks its own reads
  the same way for callers outside the harness.
  """
  @spec roster(Context.t()) :: {:ok, [map()]} | {:error, {:unavailable, String.t()}}
  def roster(%Context{} = ctx) do
    with {:ok, agents, _soul_refused} <- roster_and_soul(ctx), do: {:ok, agents}
  end

  @doc """
  `roster/1`, with why the soul's file was refused when it was (nil
  otherwise): the roster still names the soul then, since every post of
  the person's goes to it and its turn says why it cannot answer
  (`Aqua.Roster.roster/1`).
  """
  @spec roster_and_soul(Context.t()) ::
          {:ok, [map()], term() | nil} | {:error, {:unavailable, String.t()}}
  def roster_and_soul(%Context{} = ctx) do
    _seeded = Aqua.Files.Seed.ensure(ctx)
    Sanctum.Provisioning.start_provisioning(ctx)

    case Aqua.Files.Agent.list(ctx) do
      {:ok, agents, errors} ->
        Enum.each(errors, fn {name, reason} ->
          Logger.warning(
            "[Aqua.AgentConfig] agent #{inspect(name)} skipped — it does not parse: " <>
              inspect(reason)
          )
        end)

        soul_refused =
          Enum.find_value(errors, fn {name, reason} ->
            if Prima.AgentRef.soul?(name), do: reason
          end)

        {:ok, agents |> Enum.reject(& &1.disabled) |> Enum.map(&project/1), soul_refused}

      {:error, reason} ->
        Logger.error("[Aqua.AgentConfig] the aqua tree could not be listed: #{inspect(reason)}")
        {:error, @unavailable}
    end
  end

  # The tool's `list detail: true` / `get` projection, string-keyed — the
  # one spelling this module's consumers read.
  defp project(agent) do
    %{
      "name" => agent.name,
      "title" => agent.title,
      "description" => agent.description,
      "avoid" => agent.avoid,
      "type" => Aqua.Files.Agent.type_of(agent),
      "tools" => agent.tools,
      "brain_ref" => agent.brain_ref,
      "program" => agent.program,
      "model" => agent.model,
      "options" => agent.options,
      "disabled" => agent.disabled,
      "holder" => agent.holder
    }
  end

  @doc """
  Deep-convert a map's keys to strings: the options a turn row stores
  are read in the string-keyed spelling of their JSON form.
  """
  @spec stringify_deep(term()) :: term()
  def stringify_deep(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify_deep(v)} end)

  def stringify_deep(list) when is_list(list), do: Enum.map(list, &stringify_deep/1)
  def stringify_deep(other), do: other
end
