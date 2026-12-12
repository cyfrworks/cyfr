# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Cascade do
  @moduledoc """
  What a person's uninstall of an entry's last version takes with it: the
  schedules and feeds of its kind, publisher and name are removed and its
  webhooks disabled, so removing `t:alice.weather` leaves
  `r:alice.weather`'s registrations alone. A webhook targets a reagent
  (`r:`), so a tincture's removal disables none. Vault entries remain. A
  registration whose removal is refused is logged by its id and the
  reason, and the uninstall still completes.

  Called by the registry's delete alone (`Compendium.Registry.delete/5`),
  which owns removal of the entry's bytes and row; `related/2`, the same
  rule read before the person confirms, names what it would take. An
  entry that stops registering without its person uninstalling it (its
  manifest deleted or broken, its unit pruned) takes nothing with it.
  """

  require Logger

  alias Compendium.EntryPath
  alias Cyfr.Bus.Schedules
  alias Sanctum.Context

  @root hd(Prima.EntryPath.base_prefix())

  @typedoc "A schedule, feed or webhook, by its kind and its name."
  @type registration :: %{kind: String.t(), name: String.t()}

  @doc """
  What uninstalling the release `reference` names would take with it:
  nothing while another version of its kind, publisher and name remains
  (`last: false`); otherwise its name's schedules, feeds and enabled
  webhooks, each by its kind and name, which `name_removed/2` removes once
  the release is gone.
  """
  @spec related(Context.t(), String.t()) ::
          {:ok, %{last: boolean(), related: [registration()]}} | {:error, term()}
  def related(%Context{} = ctx, reference) when is_binary(reference) do
    actor = Sanctum.Context.actor(ctx)

    # The registry as the removal will read it: every pending change of
    # the tree reconciled first (`Compendium.Registry.delete/6` awaits it
    # too).
    with :ok <- Compendium.ProjectionReconciler.await(ctx, @root),
         {:ok, %{version: version} = ref} when is_binary(version) <-
           Prima.EntryRef.parse(reference),
         publisher = EntryPath.normalize_publisher(ref.namespace),
         {:ok, rows} <-
           Arca.EntryStorage.list_entries(actor, name: ref.name, kind: ref.kind, limit: :none) do
      if Enum.any?(rows, &(&1.publisher == publisher and &1.version != version)) do
        {:ok, %{last: false, related: []}}
      else
        name_ref = Prima.EntryRef.build(ref.kind, publisher, ref.name)

        with {:ok, schedules} <- schedules_of(ctx, name_ref),
             {:ok, hooks} <- Sanctum.Webhook.for_entry(ctx, name_ref) do
          {:ok, %{last: true, related: Enum.map(schedules, &said/1) ++ Enum.map(hooks, &hook/1)}}
        end
      end
    else
      {:ok, %{version: nil}} -> {:error, {:invalid_argument, "a version is required"}}
      {:error, reason} when is_binary(reason) -> {:error, {:invalid_argument, reason}}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Run the name-level cascade for a just-deleted entry row: a no-op
  while other versions of its kind and name remain; when none do, remove
  the name's schedules and feeds and disable its webhooks. Answers what it
  removed and disabled, by kind and name, each as the write found it.
  `shown`, when given, is what the person was shown would go
  (`related/2`): only those are taken; one made since stays.
  """
  @spec name_removed(Context.t(), map(), [registration()] | nil) :: [registration()]
  def name_removed(%Context{} = ctx, entry, shown \\ nil) do
    publisher = EntryPath.normalize_publisher(Map.get(entry, :publisher))

    if Arca.EntryStorage.has_remaining_versions?(
         Sanctum.Context.actor(ctx),
         entry.name,
         publisher,
         entry.kind
       ) do
      []
    else
      name_ref = Prima.EntryRef.build(entry.kind, publisher, entry.name)

      removed =
        disable_schedules(ctx, name_ref, shown) ++ disable_webhooks(ctx, name_ref, shown)

      Logger.debug(
        "[Compendium.Cascade] Cleaned up name-level state for #{name_ref} (last version removed)"
      )

      removed
    end
  end

  # The webhooks are named before they are disabled; the ones another
  # caller disabled in between are not said.
  # A webhook's name does not change, so the one listed is the one
  # disabled. With `shown`, only the webhooks shown may be disabled.
  defp disable_webhooks(ctx, name_ref, shown) do
    with {:ok, hooks} <- Sanctum.Webhook.for_entry(ctx, name_ref),
         {:ok, %{disabled: ids}} <- disable_shown(ctx, name_ref, hooks, shown) do
      for hook <- hooks, hook.id in ids, do: hook(hook)
    else
      {:error, reason} ->
        Logger.warning(
          "[Compendium.Cascade] webhook cascade skipped for #{name_ref}: #{inspect(reason)}"
        )

        []
    end
  end

  defp disable_shown(ctx, name_ref, _hooks, shown) do
    only = if shown, do: for(%{kind: "webhook", name: name} <- shown, do: name)
    Sanctum.Webhook.disable_for_entry(ctx, name_ref, only)
  end

  # Every schedule and feed of the athanor whose reference or pinned
  # release names the entry's name, its kind included.
  defp schedules_of(ctx, name_ref) do
    with {:ok, schedules} <-
           Arca.CronSchedule.list(Sanctum.Context.actor(ctx), limit: :infinity) do
      {:ok, Enum.filter(schedules, &points_at?(&1, name_ref))}
    end
  end

  defp still_points(schedule, name_ref),
    do: if(points_at?(schedule, name_ref), do: :ok, else: {:error, :moved})

  defp points_at?(schedule, name_ref) do
    targets?(schedule.resolved_reference, name_ref) or
      targets?(Map.get(schedule, :reference), name_ref)
  end

  defp said(schedule), do: %{kind: schedule.kind, name: schedule.name}
  defp hook(hook), do: %{kind: "webhook", name: hook.name}

  defp disable_schedules(ctx, name_ref, shown) do
    case schedules_of(ctx, name_ref) do
      {:ok, schedules} ->
        for schedule <- schedules,
            shown == nil or said(schedule) in shown,
            removed = remove_registration(ctx, schedule, name_ref),
            do: said(removed)

      {:error, reason} ->
        Logger.warning("[Compendium.Cascade] schedule sweep skipped: #{inspect(reason)}")
        []
    end
  rescue
    error ->
      Logger.warning(
        "[Compendium.Cascade] schedule cascade failed for #{name_ref}: #{Prima.LogFilter.exception_message(error)}"
      )

      []
  end

  # A schedule or feed of the removed entry. A refused removal (a feed's
  # on a member that lost its slot answers `:not_owner`) leaves the row
  # behind, so it is said by the row's id and the reason, never its
  # content, and the uninstall goes on. The delete holds only while the
  # row, as the delete's own locked read finds it, still points at the
  # entry; answers that row, or nil when nothing was removed.
  defp remove_registration(ctx, schedule, name_ref) do
    actor = Sanctum.Context.actor(ctx)

    case Arca.CronSchedule.soft_delete(actor, schedule.id, verify: &still_points(&1, name_ref)) do
      {:ok, removed} ->
        announce_removed(actor, removed)
        removed

      # Removed by another delete since the sweep listed it (that delete
      # removed it and announced it), or re-pointed at another entry.
      {:error, reason} when reason in [:not_found, :moved] ->
        nil

      {:error, reason} ->
        Logger.warning(
          "[Compendium.Cascade] registration #{schedule.id} was not removed: " <>
            refusal_word(reason)
        )

        nil
    end
  end

  # A schedule's removal is announced as the schedule tool's delete
  # announces one (`Opus.Schedules.Changes`, which this layer cannot
  # reach): by the delete whose write removed the live row, after its
  # commit, with the row as that delete's locked read found it, under the
  # schedule's lock and only while this member holds its slot. A feed's
  # row is not a schedule's.
  defp announce_removed(actor, %{kind: "schedule"} = removed) do
    Schedules.serialized(actor.instance, removed.id, fn ->
      payload =
        Schedules.new(actor, :removed, Schedules.row_fields(removed))

      with {:ok, _held} <- Arca.CronSchedule.get_held(actor, removed.id),
           :ok <- Cyfr.Bus.broadcast(actor, Cyfr.Bus.schedules(actor), payload) do
        :ok
      else
        {:error, reason} ->
          Logger.warning(
            "[Compendium.Cascade] removal of #{removed.id} not announced: #{inspect(reason)}"
          )
      end
    end)
  end

  defp announce_removed(_actor, _feed), do: :ok

  # The reason's name alone: a validation's map would carry its messages.
  defp refusal_word({:validation, _errors}), do: "validation"
  defp refusal_word(reason) when is_atom(reason), do: Atom.to_string(reason)

  # Registrations may name a versioned or a name-level ref; both point at
  # the entry that just went away, its kind included.
  defp targets?(nil, _name_ref), do: false

  defp targets?(target_ref, name_ref) when is_binary(target_ref) do
    case Prima.EntryRef.to_name_ref(target_ref) do
      {:ok, ^name_ref} -> true
      _ -> false
    end
  end

  defp targets?(_target_ref, _name_ref), do: false
end
