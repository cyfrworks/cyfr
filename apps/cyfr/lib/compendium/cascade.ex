# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Cascade do
  @moduledoc """
  What a person's uninstall of an entry's last version takes with it: the
  schedules and feeds of its kind, publisher and name are removed, its
  webhooks revoked and a tincture's shares revoked, so removing
  `t:alice.weather` leaves `r:alice.weather`'s registrations alone. A
  webhook targets a reagent (`r:`), so a tincture's removal disables none;
  a share offers a tincture, so a reagent's removal revokes none. Vault
  entries remain.

  Everything that goes with it goes before the entry (`take/3`), the
  shares first, so the entry stays until its dependents are gone: a share
  made, revoked or moved since the person was shown them, or a revocation
  that fails, refuses the removal with nothing taken, and a schedule, feed
  or webhook whose removal is refused is kept and named, the entry
  staying for a second press that takes what is left. The registry then
  deletes the entry's files and its row, whose transaction revokes a
  share confirmed while the uninstall ran (`Arca.EntryStorage.delete_entry/6`).

  Called by the registry's delete alone (`Compendium.Registry.delete/6`),
  which owns removal of the entry's bytes and row; `related/2`, the same
  rule read before the person confirms, names what it would take and
  words it: every caller (the Compendium page, `cyfr remove`) shows these
  sentences and composes none, and the delete takes only what they named. An
  entry that stops registering without its person uninstalling it (its
  manifest deleted or broken, its unit pruned) takes nothing with it.
  """

  require Logger

  alias Compendium.EntryPath
  alias Cyfr.Bus.Schedules
  alias Sanctum.Context

  @root hd(Prima.EntryPath.base_prefix())

  @source_goes "Its files leave the disk with it, its source folder among them, and CYFR " <>
                 "keeps no other copy."

  @typedoc "A schedule, feed, webhook or share, by its kind and its name."
  @type registration :: %{kind: String.t(), name: String.t()}

  @typedoc "A registration as the person is shown it: its id beside its kind and name."
  @type shown :: %{id: String.t(), kind: String.t(), name: String.t()}

  @typedoc """
  What an uninstall would take: `last` when no other version of the name
  remains, the registrations by id, kind and name, the sentences a person
  is shown before confirming, in order, and `shares`, the digest of a
  tincture's standing shares the card carries back (nil for none to
  bind: a reagent, or a version another remains beside).
  """
  @type preview :: %{
          last: boolean(),
          related: [shown()],
          sentences: [String.t()],
          shares: String.t() | nil
        }

  @doc """
  What uninstalling the release `reference` names would take with it:
  nothing while another version of its kind, publisher and name remains
  (`last: false`); otherwise its name's schedules, feeds, enabled
  webhooks and a tincture's active shares (named by their audience,
  `Sanctum.Shares.of_tincture/3`), each by its id, kind and name, and the
  shares' digest, which the delete takes before the release goes
  (`take/3`). A release the delete would refuse
  (`Compendium.Registry.removable/5`: not here, or shipped) is refused
  the same way, naming nothing. `sentences` says it, as the store will do it:
  a schedule or feed is deleted, a webhook is revoked and its name is not
  used again (`Arca.WebhookStorage`), a share is revoked so no one visits
  the tincture through it, a last version's standing answers are
  forgotten, and a local entry's files leave the disk with its source
  folder when it has one.
  """
  @spec related(Context.t(), String.t()) :: {:ok, preview()} | {:error, term()}
  def related(%Context{} = ctx, reference) when is_binary(reference) do
    actor = Sanctum.Context.actor(ctx)

    # The registry as the removal will read it: every pending change of
    # the tree reconciled first (`Compendium.Registry.delete/6` awaits it
    # too).
    with :ok <- Compendium.ProjectionReconciler.await(ctx, @root),
         {:ok, %{version: version} = ref} when is_binary(version) <-
           Prima.EntryRef.parse(reference),
         publisher = EntryPath.normalize_publisher(ref.namespace),
         # The delete's own question first: a release that is not here, or
         # one CYFR ships, is refused as the delete refuses it.
         {:ok, _entry} <-
           Compendium.Registry.removable(ctx, ref.name, version, publisher, ref.kind),
         {:ok, rows} <-
           Arca.EntryStorage.list_entries(actor, name: ref.name, kind: ref.kind, limit: :none),
         {:ok, source} <- source_goes(ctx, ref.kind, publisher, ref.name, version) do
      preview(ctx, ref, publisher, version, rows, source)
    else
      {:ok, %{version: nil}} -> {:error, {:invalid_argument, "a version is required"}}
      {:error, reason} when is_binary(reason) -> {:error, {:invalid_argument, reason}}
      {:error, _reason} = error -> error
    end
  end

  defp preview(ctx, ref, publisher, version, rows, source) do
    files = if source, do: [@source_goes], else: []

    if others_remain?(rows, publisher, version) do
      {:ok, %{last: false, related: [], sentences: sentences(false, [], files), shares: nil}}
    else
      name_ref = Prima.EntryRef.build(ref.kind, publisher, ref.name)

      with {:ok, schedules} <- schedules_of(ctx, name_ref),
           {:ok, hooks} <- Sanctum.Webhook.for_entry(ctx, name_ref),
           {:ok, %{shares: shares, digest: digest}} <-
             shares_of(ctx, ref.kind, publisher, ref.name) do
        related =
          Enum.map(schedules, &with_id/1) ++
            Enum.map(hooks, &with_id(&1, "webhook")) ++
            Enum.map(shares, &%{id: &1.id, kind: "share", name: &1.audience})

        {:ok,
         %{
           last: true,
           related: related,
           sentences: sentences(true, related, files),
           shares: digest
         }}
      end
    end
  end

  # The delete removes the release's whole folder from the disk
  # (`Compendium.Registry`'s cleanup). A local entry's source folder is
  # the only copy of what its person wrote, so the card says it goes, and
  # only for such an entry: a pulled one is pulled again. A folder that
  # could not be read refuses the preview, never shown as no source.
  defp source_goes(ctx, kind, publisher, name, version) do
    if EntryPath.local_publisher?(publisher) do
      case Arca.list(Context.actor(ctx), EntryPath.version_dir(kind, publisher, name, version)) do
        {:ok, names} -> {:ok, "src" in names}
        {:error, _reason} = unread -> unread
      end
    else
      {:ok, false}
    end
  end

  # A version removed while another remains takes nothing; a name's last
  # version takes its schedules and feeds, revokes its webhooks for good
  # and its shares, and forgets the standing answers given for it. Either
  # says its files leave the disk when its source goes with them (`files`).
  defp sentences(false, [], files),
    do:
      ["It is deleted from this athanor."] ++
        files ++ ["Its other versions stay, and nothing else goes with it."]

  defp sentences(true, related, files) do
    {hooks, rest} = Enum.split_with(related, &(&1.kind == "webhook"))
    {shares, schedules} = Enum.split_with(rest, &(&1.kind == "share"))

    deleted =
      case schedules do
        [] -> "It is deleted from this athanor."
        _ -> "It is deleted from this athanor with its " <> listed(schedules) <> "."
      end

    revoked =
      case hooks do
        [] -> []
        [_one] -> ["Its " <> listed(hooks) <> " is revoked, and its name is not used again."]
        _ -> ["Its " <> listed(hooks) <> " are revoked, and their names are not used again."]
      end

    unshared =
      case shares do
        [] -> []
        [_one] -> ["Its " <> listed(shares) <> " is revoked, so no one visits it through it."]
        _ -> ["Its " <> listed(shares) <> " are revoked, so no one visits it through them."]
      end

    nothing = if related == [], do: ["Nothing else goes with it."], else: []

    [deleted | files] ++
      revoked ++
      unshared ++
      nothing ++ ["The standing answers given for it in this athanor are forgotten."]
  end

  defp listed(registrations) do
    case Enum.map(registrations, &"#{&1.kind} #{&1.name}") do
      [one] -> one
      many -> Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)
    end
  end

  @typedoc "What an uninstall could not take, and why, in a person's words."
  @type kept :: %{what: String.t(), why: String.t()}

  @doc """
  Take what goes with the release `entry` before it is deleted: nothing
  while another version of its kind, publisher and name remains
  (`last: false`); otherwise, in order, a tincture's shares, when they are
  the shares the person was shown (`shown.shares`, their digest, nil for
  none: `Sanctum.Shares.revoke_tincture/4`), then the schedules, feeds and
  webhooks among `shown.registrations` that still point at the name.

  The shares refuse first, with nothing taken: `{:error, :changed}` when
  any share was made, revoked or moved since the card, the share store's
  refusal as `{:error, {:unshared, reason}}`. A schedule, feed or webhook
  whose removal is refused is kept and named with why, the rest still
  taken, and the answer is `{:error, {:kept, taken, kept}}`: the caller
  deletes nothing more, so the entry stays for a second press, which
  finds it and takes what is left. Answers `{:ok, %{last: last, taken:
  taken}}` otherwise, each taken by kind and name as the write found it.
  """
  @spec take(Context.t(), map(), %{
          required(:registrations) => [String.t()],
          optional(:shares) => String.t() | nil,
          optional(atom()) => term()
        }) ::
          {:ok, %{last: boolean(), taken: [registration()]}}
          | {:error, :changed | {:unshared, term()} | {:kept, [registration()], [kept()]}}
  def take(%Context{} = ctx, entry, %{registrations: ids} = shown) when is_list(ids) do
    shares = Map.get(shown, :shares)
    publisher = EntryPath.normalize_publisher(Map.get(entry, :publisher))

    with {:ok, rows} <-
           Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx),
             name: entry.name,
             kind: entry.kind,
             limit: :none
           ) do
      if others_remain?(rows, publisher, entry.version) do
        {:ok, %{last: false, taken: []}}
      else
        with {:ok, unshared} <- unshare(ctx, entry.kind, publisher, entry.name, shares) do
          name_ref = Prima.EntryRef.build(entry.kind, publisher, entry.name)
          {schedules, kept_schedules} = disable_schedules(ctx, name_ref, ids)
          {hooks, kept_hooks} = disable_webhooks(ctx, name_ref, ids)
          taken = unshared ++ schedules ++ hooks

          case kept_schedules ++ kept_hooks do
            [] -> {:ok, %{last: true, taken: taken}}
            kept -> {:error, {:kept, taken, kept}}
          end
        end
      end
    end
  end

  defp unshare(ctx, "t", publisher, name, shown) do
    case Sanctum.Shares.revoke_tincture(ctx, publisher, name, shown) do
      {:ok, revoked} -> {:ok, Enum.map(revoked, &%{kind: "share", name: &1.audience})}
      {:error, :changed} -> {:error, :changed}
      {:error, reason} -> {:error, {:unshared, reason}}
    end
  end

  defp unshare(_ctx, _reagent, _publisher, _name, _shown), do: {:ok, []}

  defp others_remain?(rows, publisher, version),
    do: Enum.any?(rows, &(&1.publisher == publisher and &1.version != version))

  # What the disabling write did is what is said; a write refused keeps
  # every shown webhook of the name, each named.
  defp disable_webhooks(ctx, name_ref, shown) do
    case Sanctum.Webhook.disable_for_entry(ctx, name_ref, shown) do
      {:ok, %{disabled: hooks}} ->
        {Enum.map(hooks, &%{kind: "webhook", name: &1.name}), []}

      {:error, reason} ->
        Logger.warning(
          "[Compendium.Cascade] webhooks of #{name_ref} were not revoked: #{refusal_word(reason)}"
        )

        {[], kept_webhooks(ctx, name_ref, shown, refusal_word(reason))}
    end
  end

  defp kept_webhooks(ctx, name_ref, shown, why) do
    case Sanctum.Webhook.for_entry(ctx, name_ref) do
      {:ok, hooks} ->
        for hook <- hooks, hook.id in shown, do: %{what: "its webhook #{hook.name}", why: why}

      {:error, _} ->
        [%{what: "its webhooks", why: why}]
    end
  end

  # A tincture's shares, as the share store reads them; a reagent has none.
  defp shares_of(ctx, "t", publisher, name), do: Sanctum.Shares.of_tincture(ctx, publisher, name)
  defp shares_of(_ctx, _kind, _publisher, _name), do: {:ok, %{shares: [], digest: nil}}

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
  defp with_id(row, kind \\ nil), do: %{id: row.id, kind: kind || row.kind, name: row.name}

  # The shown schedules and feeds of the name, each removed; one whose
  # removal is refused is kept and named with why. A sweep that cannot
  # read them keeps them all.
  defp disable_schedules(ctx, name_ref, shown) do
    case schedules_of(ctx, name_ref) do
      {:ok, schedules} ->
        results =
          for schedule <- schedules,
              schedule.id in shown,
              do: remove_registration(ctx, schedule, name_ref)

        {for({:removed, row} <- results, do: said(row)),
         for({:kept, row, why} <- results, do: %{what: "its #{row.kind} #{row.name}", why: why})}

      {:error, reason} ->
        Logger.warning("[Compendium.Cascade] schedule sweep failed: #{inspect(reason)}")
        {[], [%{what: "its schedules and feeds", why: "they could not be read"}]}
    end
  end

  # A schedule or feed of the removed entry. A refused removal (a feed's
  # on a member that lost its slot answers `:not_owner`) keeps the row,
  # said by the row's id and the reason in the log, never its content, and
  # by its kind and name in the answer. The delete holds only while the
  # row, as the delete's own locked read finds it, still points at the
  # entry.
  defp remove_registration(ctx, schedule, name_ref) do
    actor = Sanctum.Context.actor(ctx)

    case Arca.CronSchedule.soft_delete(actor, schedule.id, verify: &still_points(&1, name_ref)) do
      {:ok, removed} ->
        announce_removed(actor, removed)
        {:removed, removed}

      # Removed by another delete since the sweep listed it (that delete
      # removed it and announced it), or re-pointed at another entry.
      {:error, reason} when reason in [:not_found, :moved] ->
        :gone

      {:error, reason} ->
        Logger.warning(
          "[Compendium.Cascade] registration #{schedule.id} was not removed: " <>
            refusal_word(reason)
        )

        {:kept, schedule, refusal_word(reason)}
    end
  rescue
    error ->
      Logger.warning(
        "[Compendium.Cascade] registration #{schedule.id} was not removed: " <>
          Prima.LogFilter.exception_message(error)
      )

      {:kept, schedule, "it could not be written"}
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
