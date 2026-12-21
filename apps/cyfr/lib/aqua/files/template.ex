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
  until a reset pulls it. A copy still holding a text an earlier release
  shipped, unchanged, follows the release (`follow/2`); one the person
  changed is kept, with its difference and Reset. The seed ships no crew member: every member is
  one the athanor made. The packs under `aqua/scrolls/` are no part of a
  reset or of this status: `cyfr` follows the release at each boot and
  every other pack is the person's (`Aqua.Files.Packs`).

  This module is the seed-side surface: `follow/2` (shipped copies
  nobody changed brought to the release), `seed_check/1` (is the
  install's template well-formed — provisioning fails loud on a mount
  with no soul), `files/1` (what the seed ships), `status/1` (each unit's
  provenance, from the overlay), `reset/3` (restore edited copies of
  shipped units and pull shipped units the athanor lacks; athanor-made
  crew members are kept unless `all: true` deletes them too)
  and `shipped_agent/2` (a seed agent as it runs, which the consent
  bootstrap vouches for).
  """

  require Logger

  alias Aqua.Files.Agent, as: AquaAgent
  alias Aqua.Files.Path, as: AquaPath
  alias Aqua.Files.Shipped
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
           {:ok, shipped} <- seed_bytes(ctx, unit) do
        held = Shipped.digest(unit, held)
        {:ok, is_nil(held) or held != Shipped.digest(unit, shipped)}
      end
    else
      Arca.Overlay.edited?(actor, unit)
    end
  end

  @doc """
  Bring the athanor's copies of Aqua's shipped files, the soul and the
  rules file, to what this release ships where each still holds a text
  an earlier release shipped, unchanged (`Aqua.Files.Shipped`). The soul
  goes back as a reset takes it back: its prompt is the release's, and
  every other field of the file stays (its title and description, the
  crew member it runs on, whether it is off, and the tools it may use and
  how they are chosen). Which souls follow at all is `Aqua.Files.Shipped`'s
  list: only those whose tools are the release's. The rules file is the
  release's whole. A copy the person changed, one already the release's
  and one that does not parse are left as they are.

  Each copy is decided again as it commits (`Arca.Overlay.commit_unit/4`'s
  `verify:`): one changed since it was read is left. `opts` carries
  the caller's `claim:`, under which each commit lands. Answers the files
  that followed; stops at the first that could not be read or written,
  each commit being whole, so the next call finishes what is left.
  """
  @spec follow(Context.t(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def follow(%Context{} = ctx, opts \\ []) when is_list(opts) do
    Context.require_tenant!(ctx)

    with :ok <- seed_check(ctx.instance),
         {:ok, statuses} <- agent_statuses(ctx) do
      for(
        {unit, :shipped} <- statuses,
        unit in [AquaPath.soul_file(), AquaPath.rules_file()],
        do: unit
      )
      |> Enum.sort()
      |> Enum.reduce_while({:ok, []}, fn unit, {:ok, followed} ->
        case follow_unit(ctx, unit, Keyword.take(opts, [:claim])) do
          :followed -> {:cont, {:ok, followed ++ [Enum.join(unit, "/")]}}
          :kept -> {:cont, {:ok, followed}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  # The unit's change mark is read before its bytes, and must be served:
  # an edit under way leaves the copy for the next call. The same mark is
  # asked again as the commit lands, from its row alone, so an edit begun
  # since the bytes were read keeps the copy as the person made it.
  defp follow_unit(ctx, unit, opts) do
    actor = Sanctum.Context.actor(ctx)

    with {:ok, %{ready: true} = mark} <- Arca.Overlay.change_mark(actor, unit),
         {:ok, held} <- Arca.get(actor, unit),
         {:ok, shipped} <- seed_bytes(ctx, unit) do
      digest = Shipped.digest(unit, held)

      if digest != Shipped.digest(unit, shipped) and Shipped.shipped?(unit, digest) do
        unchanged = fn ->
          case Arca.Overlay.change_mark(actor, unit) do
            {:ok, ^mark} -> :ok
            {:ok, _moved} -> {:error, :changed}
            {:error, _} = error -> error
          end
        end

        case revert(ctx, unit, false, [verify: unchanged] ++ opts) do
          :ok -> :followed
          {:error, :changed} -> :kept
          {:error, _} = error -> error
        end
      else
        :kept
      end
    else
      {:ok, %{ready: false}} -> :kept
      {:error, _} = error -> error
    end
  end

  # What the seed ships at `unit`, read as the install.
  defp seed_bytes(ctx, unit),
    do: Arca.get(Prima.Actor.system(ctx.instance), @seed_prefix ++ tl(unit))

  @doc """
  Reset the soul, the rules file and the crew to what ships: every edited
  copy of a shipped one (edited as `status/1` reads it) is restored to
  what ships (Aqua's own file: its prompt, the person's choices in it
  kept), and every
  shipped one the athanor does not hold is copied in. The packs of
  `aqua/scrolls/` are no part of it: `cyfr` follows CYFR's release (`Aqua.Files.Packs`), and
  every other pack is the person's. With `all` false athanor-made agents
  are KEPT and reported, the crew member Aqua runs on among them; with
  `all` true they are deleted too, so the tree is exactly the shipped
  set, and Aqua's own file, when it runs on a member that goes, names
  none, so no deleted member is left named.
  Either way the template's presence is checked before anything
  changes: a broken install refuses rather than destroys. What it does is
  what `plan/2` reads for the same `all`: one resolve for both.

  `shown` is the fingerprint `plan/2` answered for the card the person
  pressed: the reset is compared with it before it takes anything, and
  any unit edited, added or removed since refuses the whole reset as
  `{:error, :changed}` with nothing taken.
  """
  @spec reset(Context.t(), boolean(), String.t()) ::
          {:ok, %{reverted: [String.t()], kept: [String.t()]}} | {:error, :changed | term()}
  def reset(%Context{} = ctx, all?, shown) when is_boolean(all?) and is_binary(shown) do
    with {:ok, steps} <- steps(ctx, all?),
         :ok <- as_shown(ctx, steps, shown) do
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
  What `reset/3` with the same `all` would do, read before it: the units
  it restores to what ships (an edited copy, or a shipped unit the
  athanor lacks), the athanor-made units it deletes (with `all` true) and
  those it keeps (with `all` false), each as its path under the athanor;
  `edited`, how many of the restores put back a copy the person changed;
  `unseats`, the member Aqua runs on when the reset deletes it, else nil;
  and `shown`, one fingerprint of that set as it stands, each unit with
  its step and its content's digest, which `reset/3` compares.
  """
  @spec plan(Context.t(), boolean()) ::
          {:ok,
           %{
             restores: [String.t()],
             edited: non_neg_integer(),
             deletes: [String.t()],
             keeps: [String.t()],
             unseats: String.t() | nil,
             shown: String.t()
           }}
          | {:error, term()}
  def plan(%Context{} = ctx, all?) when is_boolean(all?) do
    with {:ok, steps} <- steps(ctx, all?),
         {:ok, member} <- held_member(ctx),
         {:ok, shown} <- fingerprint(ctx, steps) do
      by = fn kind -> for {unit, ^kind} <- steps, do: Enum.join(unit, "/") end
      unseats = if member && {AquaPath.crew_file(member), :drop} in steps, do: member

      {:ok,
       %{
         restores: by.(:revert) ++ by.(:pull),
         edited: length(by.(:revert)),
         deletes: by.(:drop),
         keeps: by.(:keep),
         unseats: unseats,
         shown: shown
       }}
    end
  end

  # The one resolve of a reset, unit by unit in path order: an edited
  # copy is reverted, a shipped unit the athanor lacks is pulled, and the
  # athanor's own work is kept, or with `all` dropped. An unedited copy
  # and a unit no one holds take no step, but Aqua's own file that runs on
  # a member `all` drops goes back to what ships with it.
  defp steps(ctx, all?) do
    Context.require_tenant!(ctx)

    with :ok <- seed_check(ctx.instance),
         {:ok, statuses} <- agent_statuses(ctx),
         {:ok, steps} <- unit_steps(ctx, statuses, all?) do
      unseat(ctx, statuses, steps, all?)
    end
  end

  defp unit_steps(ctx, statuses, all?) do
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

  defp unseat(ctx, statuses, steps, true) do
    soul = AquaPath.soul_file()

    with {:ok, member} <- held_member(ctx) do
      dropped? = is_binary(member) and {AquaPath.crew_file(member), :drop} in steps

      if dropped? and statuses[soul] == :shipped and not List.keymember?(steps, soul, 0),
        do: {:ok, Enum.sort_by([{soul, :revert} | steps], fn {unit, _step} -> unit end)},
        else: {:ok, steps}
    end
  end

  defp unseat(_ctx, _statuses, steps, false), do: {:ok, steps}

  # The crew member Aqua's own file names, nil when it names none, is not
  # held or does not parse.
  defp held_member(ctx) do
    case Arca.get(Sanctum.Context.actor(ctx), AquaPath.soul_file()) do
      {:ok, held} ->
        case AquaAgent.parse(AquaPath.soul_name(), held) do
          {:ok, %{member: member}} when is_binary(member) -> {:ok, member}
          _none_or_unparsed -> {:ok, nil}
        end

      {:error, :not_found} ->
        {:ok, nil}

      {:error, _} = error ->
        error
    end
  end

  # One fingerprint of what a reset takes: each unit's path, its step and
  # the digest of what it holds (nil for a unit not held), so any unit
  # edited, added or removed between the card and the press changes it.
  defp fingerprint(ctx, steps) do
    actor = Sanctum.Context.actor(ctx)

    steps
    |> Enum.reduce_while({:ok, []}, fn {unit, step}, {:ok, acc} ->
      case Arca.get(actor, unit) do
        {:ok, bytes} -> {:cont, {:ok, [[unit, step, Prima.Digest.sha256(bytes)] | acc]}}
        {:error, :not_found} -> {:cont, {:ok, [[unit, step, nil] | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} ->
        {:ok, rows |> Enum.sort() |> :erlang.term_to_binary() |> Prima.Digest.sha256()}

      error ->
        error
    end
  end

  # The reset compared with what its card showed, read in the act.
  defp as_shown(ctx, steps, shown) do
    case fingerprint(ctx, steps) do
      {:ok, ^shown} -> :ok
      {:ok, _other} -> {:error, :changed}
      {:error, _} = error -> error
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
  Restore one shipped unit — the soul or a crew member — to what ships,
  as a reset does (Aqua's own file: its prompt, the person's choices
  kept); a shipped unit the athanor lacks is copied in. `{:error, :not_a_copy}` when the
  athanor made the unit itself, `{:error, :not_found}` when neither the
  athanor nor the seed has it: `restorable/2`'s reading, which it acts on.
  `shown` is `restore_plan/2`'s fingerprint, compared as `reset/3`
  compares its own: `{:error, :changed}` when the unit's copy changed
  since, with nothing restored.
  """
  @spec restore(Context.t(), Arca.Storage.path(), String.t()) ::
          :ok | {:error, :not_a_copy | :not_found | :changed | term()}
  def restore(%Context{} = ctx, unit, shown) when is_binary(shown) do
    with :ok <- restorable(ctx, unit),
         :ok <- as_shown(ctx, [{unit, :restore}], shown) do
      # A copy held goes back as a reset's does; one not held is copied in.
      case revert(ctx, unit, false, []) do
        {:error, :not_found} -> Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), unit)
        reverted -> reverted
      end
    end
  end

  @doc """
  What `restore/3` of `unit` would take, read before it: `shown`, the
  fingerprint of the unit's copy as it stands, or `restorable/2`'s refusal.
  """
  @spec restore_plan(Context.t(), Arca.Storage.path()) ::
          {:ok, %{shown: String.t()}} | {:error, :not_a_copy | :not_found | term()}
  def restore_plan(%Context{} = ctx, unit) do
    with :ok <- restorable(ctx, unit),
         {:ok, shown} <- fingerprint(ctx, [{unit, :restore}]),
         do: {:ok, %{shown: shown}}
  end

  @doc """
  Whether `restore/3` would restore `unit`: `:ok` for a shipped unit, held
  or not, and the refusal `restore/3` answers otherwise.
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
  defp take(ctx, unit, :revert, all?), do: outcome(revert(ctx, unit, all?, []))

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

  # An edited copy back to what ships. Aqua's own file is edited by its
  # prompt alone (`edited?/2`): its prompt goes back to what ships and the
  # person's choices in it stay, what Aqua may use among them. The crew
  # member it runs on stays too, but with `all`, which deletes every
  # member the athanor made and names none. A copy that does not parse
  # goes back whole. It is committed as a restore of what ships is
  # (`Arca.Overlay.commit_unit/4`, held to this server's slot, or to the
  # `claim:` in `opts`, and asked its `verify:` as it commits),
  # replacing what stands, which the card's fingerprint was compared with;
  # a copy not held answers `{:error, :not_found}`.
  defp revert(ctx, unit, all?, opts) do
    actor = Sanctum.Context.actor(ctx)

    if unit == AquaPath.soul_file() do
      with {:ok, shipped} <- seed_soul(Sanctum.system_context(ctx.instance)),
           {:ok, held} <- Arca.get(actor, unit),
           {:ok, bytes} <- prompt_shipped(held, shipped, all?),
           {:ok, _written} <-
             Arca.Overlay.commit_unit(
               actor,
               unit,
               {:files, [{[], bytes}]},
               [cap: :exempt] ++ opts
             ),
           do: :ok
    else
      Arca.Overlay.pull_shipped(actor, unit, opts)
    end
  end

  defp prompt_shipped(held, shipped, all?) do
    case AquaAgent.parse(AquaPath.soul_name(), held) do
      {:ok, soul} ->
        member = if all?, do: shipped.member, else: soul.member
        {:ok, AquaAgent.serialize(%{soul | prompt: shipped.prompt, member: member})}

      {:error, _unparsed} ->
        {:ok, AquaAgent.serialize(shipped)}
    end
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
