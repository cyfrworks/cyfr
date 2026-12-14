# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Files.Template do
  @moduledoc """
  The shipped Aqua tree — seed media under the reserved `seed/aqua` root
  (`Arca.Storage.seed_roots/0`), read in place from the seed tree: the
  repo's `seed/aqua/` on a checkout, the operator-editable `/app/seed/aqua`
  mount in Docker.

  Provisioning copies the shipped tree into the athanor's `aqua/`
  (`Arca.Overlay`); from then on the soul, the rules file and the crew are
  the athanor's own, and the seed is the default a reset copies in again.
  An athanor made before the seed shipped a unit sees it as available
  until a reset pulls it. The seed ships no crew member: every member is
  one the athanor made. The packs under `aqua/scrolls/` are no part of a
  reset or of this status: `cyfr` follows the release at each boot and
  every other pack is the person's (`Aqua.Files.Packs`).

  This module is the seed-side surface: `seed_check/1` (is the
  install's template well-formed — provisioning fails loud on a mount
  with no soul), `files/1` (what the seed ships), `status/1` (each unit's
  provenance, from the overlay), `reset/2` (restore edited copies of
  shipped units and pull shipped units the athanor lacks; athanor-made
  crew members are kept unless `all: true` deletes them too)
  and `shipped_agent/2` (a seed agent as it runs, which the consent
  bootstrap vouches for).
  """

  require Logger

  alias Aqua.Files.Agent, as: AquaAgent
  alias Aqua.Files.Path, as: AquaPath
  alias Sanctum.Context

  @seed_prefix Arca.Storage.seed_prefix("aqua")

  @doc """
  Whether the install ships a well-formed template: a soul file that
  parses, and crew members (optional) that each parse. Fails loud with a
  reason, so an operator who mounted a broken tree learns it at boot, not
  from an empty roster.
  """
  @spec seed_check(Prima.Instance.t()) :: :ok | {:error, term()}
  def seed_check(%Prima.Instance{} = instance) do
    ctx = Sanctum.system_context(instance)

    with {:ok, _soul} <- seed_soul(ctx),
         {:ok, _crew} <- seed_crew(ctx) do
      :ok
    end
  end

  @doc """
  The seed's agent `name` as it runs: the shipped file parsed, a crew
  member under the shipped soul's tools (`Aqua.Files.Agent.under_soul/2`),
  the soul seated on the shipped crew member it names, if any
  (`Aqua.Files.Agent.seated/2`). `{:error, :not_found}` when the seed
  ships no such agent.
  """
  @spec shipped_agent(Prima.Instance.t(), String.t()) :: {:ok, AquaAgent.t()} | {:error, term()}
  def shipped_agent(%Prima.Instance{} = instance, name) when is_binary(name) do
    ctx = Sanctum.system_context(instance)

    if AquaPath.soul?(name) do
      with {:ok, soul} <- seed_soul(ctx),
           do: {:ok, AquaAgent.seated(soul, seed_holder(ctx, soul))}
    else
      with {:ok, member} <- seed_member(ctx, name),
           {:ok, soul} <- seed_soul(ctx) do
        {:ok, AquaAgent.under_soul(member, if(soul.disabled, do: [], else: soul.tools))}
      end
    end
  end

  @doc """
  The files the seed ships, as paths relative to the aqua root — only what
  the tree's grammar recognises as a unit, the soul, the rules file and
  `crew/*.md`, the packs left out. A seed that cannot be listed answers
  nothing, and says so in the log — a silent empty list reads as "the
  install ships no files", which is never true.
  """
  @spec files(Prima.Instance.t()) :: [[String.t()]]
  def files(%Prima.Instance{} = instance) do
    case Arca.list_recursive(Prima.Actor.system(instance), @seed_prefix) do
      {:ok, leaves} ->
        leaves
        |> Enum.map(&Enum.drop(&1, length(@seed_prefix)))
        |> Enum.filter(&(AquaPath.locate(AquaPath.root() ++ &1) != :above_unit))
        |> Enum.reject(&pack?(AquaPath.root() ++ &1))

      {:error, reason} ->
        Logger.error(
          "[Aqua.Files.Template] the seed tree could not be listed: #{inspect(reason)}"
        )

        []
    end
  end

  @doc """
  Each aqua unit the athanor holds, in the entries' provenance words:
  `:bundled` (a copy of what ships),
  `:bundled_modified` (the athanor wrote into its copy), `:user`
  (athanor-made). A shipped unit the athanor does not hold is not the
  athanor's and is not listed. Aqua's own file is edited by its prompt's
  words alone: the settings the Aqua page writes into it, the crew
  member it runs on and what it may use, are the person's choices and
  leave it a copy; every other unit is edited by its bytes.
  """
  @spec status(Context.t()) ::
          {:ok, [%{path: String.t(), state: :bundled | :bundled_modified | :user}]}
          | {:error, term()}
  def status(%Context{} = ctx) do
    with {:ok, statuses} <- agent_statuses(ctx) do
      statuses
      |> Enum.sort_by(fn {unit, _state} -> unit end)
      |> Enum.reduce_while({:ok, []}, fn {unit, state}, {:ok, acc} ->
        case unit_provenance(ctx, unit, state) do
          {:ok, nil} -> {:cont, {:ok, acc}}
          {:ok, state} -> {:cont, {:ok, [%{path: Enum.join(unit, "/"), state: state} | acc]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, files} -> {:ok, Enum.reverse(files)}
        error -> error
      end
    end
  end

  # The soul's, the rules file's and the crew's units: a pack is no part of
  # the template.
  defp agent_statuses(ctx) do
    with {:ok, statuses} <- Arca.Overlay.unit_statuses(Sanctum.Context.actor(ctx), "aqua"),
         do: {:ok, Map.reject(statuses, fn {unit, _state} -> pack?(unit) end)}
  end

  defp pack?(path), do: List.starts_with?(path, AquaPath.scrolls_root())

  # A held copy is bundled or edited (`edited?/2`); the athanor's own is
  # the athanor's; what it does not hold is not listed.
  defp unit_provenance(ctx, unit, :shipped) do
    with {:ok, edited?} <- edited?(ctx, unit) do
      {:ok, if(edited?, do: :bundled_modified, else: :bundled)}
    end
  end

  defp unit_provenance(_ctx, _unit, :own), do: {:ok, :user}
  defp unit_provenance(_ctx, _unit, _available_or_absent), do: {:ok, nil}

  # Whether a held copy differs from what ships, for its provenance and
  # for a reset alike, so a reset reverts exactly what reads edited: Aqua's
  # own file by its prompt as a turn receives it (`Aqua.Prompt.compose/2`:
  # trailing space dropped, leading indentation kept; a copy that does not
  # parse differs), every other unit by its bytes. The seed is read as the
  # install.
  defp edited?(ctx, unit) do
    actor = Sanctum.Context.actor(ctx)

    if unit == AquaPath.soul_file() do
      with {:ok, held} <- Arca.get(actor, unit),
           {:ok, shipped} <- seed_soul(Sanctum.system_context(ctx.instance)) do
        {:ok, prompt(held) != {:ok, String.trim_trailing(shipped.prompt || "")}}
      end
    else
      Arca.Overlay.edited?(actor, unit)
    end
  end

  defp prompt(binary) do
    with {:ok, %{prompt: prompt}} <- AquaAgent.parse(AquaPath.soul_name(), binary),
         do: {:ok, String.trim_trailing(prompt || "")}
  end

  @doc """
  Reset the soul, the rules file and the crew to what ships: every edited
  copy of a shipped one (edited as `status/1` reads it) is restored to
  what ships, and every
  shipped one the athanor does not hold is copied in. The packs of
  `aqua/scrolls/` are no part of it: `cyfr` follows CYFR's release (`Aqua.Files.Packs`), and
  every other pack is the person's. With `all` false athanor-made agents
  are KEPT and reported, the crew member Aqua runs on among them; with
  `all` true they are deleted too, so the tree is exactly the shipped
  set. Either way the template's presence is checked before anything
  changes: a broken install refuses rather than destroys. What it does is
  what `plan/2` reads for the same `all`: one resolve for both.
  """
  @spec reset(Context.t(), boolean()) ::
          {:ok, %{reverted: [String.t()], kept: [String.t()]}} | {:error, term()}
  def reset(%Context{} = ctx, all?) when is_boolean(all?) do
    with {:ok, steps} <- steps(ctx, all?) do
      Enum.reduce_while(steps, {:ok, %{reverted: [], kept: []}}, fn {unit, step}, {:ok, acc} ->
        name = Enum.join(unit, "/")

        case take(ctx, unit, step, all?) do
          :reverted -> {:cont, {:ok, %{acc | reverted: acc.reverted ++ [name]}}}
          :kept -> {:cont, {:ok, %{acc | kept: acc.kept ++ [name]}}}
          :unchanged -> {:cont, {:ok, acc}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  @doc """
  What `reset/2` with the same `all` would do, read before it: the units
  it restores to what ships (an edited copy, or a shipped unit the
  athanor lacks), the athanor-made units it deletes (with `all` true) and
  those it keeps (with `all` false), each as its path under the athanor.
  """
  @spec plan(Context.t(), boolean()) ::
          {:ok, %{restores: [String.t()], deletes: [String.t()], keeps: [String.t()]}}
          | {:error, term()}
  def plan(%Context{} = ctx, all?) when is_boolean(all?) do
    with {:ok, steps} <- steps(ctx, all?) do
      by = fn kind -> for {unit, ^kind} <- steps, do: Enum.join(unit, "/") end
      {:ok, %{restores: by.(:revert) ++ by.(:pull), deletes: by.(:drop), keeps: by.(:keep)}}
    end
  end

  # The one resolve of a reset, unit by unit in path order: an edited
  # copy is reverted, a shipped unit the athanor lacks is pulled, and the
  # athanor's own work is kept, or with `all` dropped. An unedited copy
  # and a unit no one holds take no step.
  defp steps(ctx, all?) do
    Context.require_tenant!(ctx)

    with :ok <- seed_check(ctx.instance),
         {:ok, statuses} <- agent_statuses(ctx) do
      statuses
      |> Enum.sort_by(fn {unit, _state} -> unit end)
      |> Enum.reduce_while({:ok, []}, fn {unit, state}, {:ok, acc} ->
        case step(ctx, unit, state, all?) do
          {:ok, nil} -> {:cont, {:ok, acc}}
          {:ok, step} -> {:cont, {:ok, acc ++ [{unit, step}]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp step(ctx, unit, :shipped, _all?) do
    with {:ok, edited?} <- edited?(ctx, unit), do: {:ok, if(edited?, do: :revert)}
  end

  defp step(_ctx, _unit, :available, _all?), do: {:ok, :pull}
  defp step(_ctx, _unit, :own, true), do: {:ok, :drop}
  defp step(_ctx, _unit, :own, false), do: {:ok, :keep}
  defp step(_ctx, _unit, :absent, _all?), do: {:ok, nil}

  @doc """
  Restore one shipped unit — the soul or a crew member — to the
  shipped bytes, whatever the athanor wrote into its copy; a shipped unit
  the athanor lacks is copied in. `{:error, :not_a_copy}` when the
  athanor made the unit itself, `{:error, :not_found}` when neither the
  athanor nor the seed has it: `restorable/2`'s reading, which it acts on.
  """
  @spec restore(Context.t(), Arca.Storage.path()) ::
          :ok | {:error, :not_a_copy | :not_found | term()}
  def restore(%Context{} = ctx, unit) do
    with :ok <- restorable(ctx, unit),
         do: Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), unit)
  end

  @doc """
  Whether `restore/2` would restore `unit`: `:ok` for a shipped unit, held
  or not, and the refusal `restore/2` answers otherwise.
  """
  @spec restorable(Context.t(), Arca.Storage.path()) ::
          :ok | {:error, :not_a_copy | :not_found | term()}
  def restorable(%Context{} = ctx, unit) do
    Context.require_tenant!(ctx)

    with :ok <- seed_check(ctx.instance),
         {:ok, status} <- Arca.Overlay.unit_status(Sanctum.Context.actor(ctx), unit) do
      case status do
        held_or_offered when held_or_offered in [:shipped, :available] -> :ok
        :own -> {:error, :not_a_copy}
        :absent -> {:error, :not_found}
      end
    end
  end

  # One step of a reset taken.
  defp take(ctx, unit, :revert, all?), do: outcome(revert(ctx, unit, all?))

  defp take(ctx, unit, :pull, _all?),
    do: outcome(Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), unit))

  defp take(_ctx, _unit, :keep, _all?), do: :kept

  defp take(ctx, unit, :drop, _all?) do
    case Arca.Overlay.drop_unit(Sanctum.Context.actor(ctx), unit) do
      {:ok, :deleted} -> :reverted
      {:error, :not_found} -> :unchanged
      {:error, _} = error -> error
    end
  end

  defp outcome(:ok), do: :reverted
  defp outcome({:error, _} = error), do: error

  # An edited copy back to what ships. Aqua's own file keeps the crew
  # member it runs on, the athanor's choice as the crew is, read and
  # written in one update: the shipped file with the `member` its copy
  # names, none when the copy names none or does not parse.
  defp revert(ctx, unit, false) do
    if unit == AquaPath.soul_file() do
      with {:ok, shipped} <- seed_soul(Sanctum.system_context(ctx.instance)) do
        Arca.Overlay.update(Sanctum.Context.actor(ctx), unit, &seated(&1, shipped))
      end
    else
      Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), unit)
    end
  end

  defp revert(ctx, unit, true), do: Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), unit)

  defp seated(held, shipped) do
    member =
      case AquaAgent.parse(AquaPath.soul_name(), held) do
        {:ok, %{member: member}} -> member
        {:error, _unparsed} -> nil
      end

    {:ok, AquaAgent.serialize(%{shipped | member: member})}
  end

  # The seed's soul and crew, parsed with the same format module the
  # athanor's union reads them with. No roster rule beyond "each file
  # parses": there is one soul by construction, and a crew member names
  # only its own brain.
  defp seed_soul(ctx) do
    case Arca.get(Sanctum.Context.actor(ctx), @seed_prefix ++ [List.last(AquaPath.soul_file())]) do
      {:ok, binary} ->
        case AquaAgent.parse(AquaPath.soul_name(), binary) do
          {:ok, soul} -> {:ok, soul}
          {:error, reason} -> {:error, {:seed_soul_invalid, reason}}
        end

      {:error, :not_found} ->
        {:error, :template_missing}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp seed_crew(ctx) do
    case Arca.list_typed(Sanctum.Context.actor(ctx), @seed_prefix ++ [AquaPath.crew_dirname()]) do
      {:ok, entries} ->
        entries
        |> Enum.filter(fn {file, kind} -> kind == :file and String.ends_with?(file, ".md") end)
        |> Enum.map(fn {file, _kind} -> String.trim_trailing(file, ".md") end)
        |> Enum.filter(&AquaPath.valid_name?/1)
        |> Enum.reduce_while({:ok, []}, fn name, {:ok, acc} ->
          case seed_member(ctx, name) do
            {:ok, member} -> {:cont, {:ok, [member | acc]}}
            {:error, reason} -> {:halt, {:error, {:seed_crew_invalid, name, reason}}}
          end
        end)

      {:error, :not_found} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The shipped member the seed's soul names, read as an athanor's soul
  # reads its own (`Aqua.Files.Agent.resolve/3`).
  defp seed_holder(_ctx, %{member: nil}), do: :none

  defp seed_holder(ctx, %{member: member}) do
    if AquaAgent.member_name?(member), do: seed_named(ctx, member), else: :invalid
  end

  defp seed_named(ctx, member) do
    case seed_member(ctx, member) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, :not_found} -> :missing
      {:error, reason} -> {:refused, reason}
    end
  end

  defp seed_member(ctx, name) do
    path = @seed_prefix ++ [AquaPath.crew_dirname(), name <> ".md"]

    with {:ok, binary} <- Arca.get(Sanctum.Context.actor(ctx), path) do
      AquaAgent.parse(name, binary)
    end
  end
end
