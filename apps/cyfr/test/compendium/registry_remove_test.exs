# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.RegistryRemoveTest do
  # An entry that goes away takes nothing of its person's with it: its
  # schedules, feeds and webhooks stay as they were, each under its own
  # governance. While the entry is missing, the version each of them names
  # reads as the entry not found, which is what its fire, read or call is
  # refused with; when that version registers again they work, with nothing
  # done to them. A schedule and a feed keep the version they were pinned
  # to: a new version moves them only when their person moves them.
  use ExUnit.Case, async: false

  alias Arca.Test.UnitFixtures

  @version "1.0.0"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "registry_remove_#{:rand.uniform(1_000_000)}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)
    end)

    ctx = Sanctum.TestContext.local(:api)
    {:ok, ctx: ctx, actor: Sanctum.Context.actor(ctx)}
  end

  # The three ways an entry's last version goes: removed by the registry,
  # pruned by a scan that no longer finds its folder, and unregistered
  # because its manifest was deleted. Each answers how to bring the same
  # version back.
  @removals [deleted: "deleted", pruned: "pruned", manifest_deleted: "unregistered"]

  for {removal, said} <- @removals do
    describe "an entry whose last version is #{said}" do
      @removal removal

      test "keeps its schedule, its feed and its webhook as they were", %{ctx: ctx} = m do
        name = "gone-#{unquote(said)}-#{System.unique_integer([:positive])}"
        laid!(ctx, name, @version)
        held = registrations!(m, name)

        restore = remove!(ctx, name, @removal)
        assert {:error, :not_found} = Compendium.Registry.get(ctx, name, @version, "local", "r")

        assert states(m, held) == %{schedule: "active", feed: "active", hook: true}

        # Each names a version that is not there: its fire, read or call is
        # refused with the entry's own words, naming it.
        pinned = "r:local.#{name}:#{@version}"
        assert not_found(ctx, pinned) == "Entry not found: #{pinned}"
        assert not_found(ctx, "r:local.#{name}") == "Entry not found: r:local.#{name}"

        # The same version back: each resolves again, nothing done to it.
        restore.()
        assert {:ok, %{"version" => @version}} = Compendium.inspect_entry(ctx, pinned)

        assert {:ok, %{"version" => @version}} =
                 Compendium.inspect_entry(ctx, "r:local.#{name}")

        assert states(m, held) == %{schedule: "active", feed: "active", hook: true}
      end
    end
  end

  test "a new version leaves a pinned schedule refused until its person re-resolves it",
       %{ctx: ctx} = m do
    name = "gone-new-#{System.unique_integer([:positive])}"
    laid!(ctx, name, @version)
    held = registrations!(m, name)
    _restore = remove!(ctx, name, :deleted)

    laid!(ctx, name, "2.0.0")

    # The webhook aimed at the name runs the new version; the schedule and
    # the feed still name the old one, which is not there.
    assert {:ok, %{"version" => "2.0.0"}} = Compendium.inspect_entry(ctx, "r:local.#{name}")
    pinned = "r:local.#{name}:#{@version}"
    assert not_found(ctx, pinned) == "Entry not found: #{pinned}"
    assert {:ok, %{resolved_reference: ^pinned}} = Arca.CronSchedule.get(m.actor, held.schedule)

    assert %{resolved_reference: ^pinned} = feed_row!(m, held.feed)

    assert {:ok, %{resolved_reference: moved}} =
             Opus.Schedules.Provider.handle("schedule", ctx, %{
               "action" => "re_resolve",
               "schedule_id" => held.schedule
             })

    assert moved == "r:local.#{name}:2.0.0"
    assert {:ok, %{resolved_reference: ^moved}} = Arca.CronSchedule.get(m.actor, held.schedule)
  end

  test "removing the last version keeps the person's vault entries", %{ctx: ctx} do
    laid!(ctx, "gone-vault", @version)

    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "survivor",
        kind: "api_key",
        fields: %{"k" => "v"},
        destination: %{"hosts" => ["api.example.com"]}
      })

    {:ok, _} = Compendium.Registry.delete(ctx, "gone-vault", @version, "local", "r")

    # Vault entries are the operator's and outlive the reagent.
    assert {:ok, %{status: "active"}} =
             Arca.VaultStorage.get(Sanctum.Context.actor(ctx), entry.id)
  end

  test "deleting a reagent leaves the tincture of its name and version", %{ctx: ctx} do
    laid!(ctx, "gone-twin", @version)

    tincture =
      UnitFixtures.tenant_entry!(ctx, "t", "local", "gone-twin", @version,
        manifest: %{"name" => "gone-twin", "version" => @version, "tincture" => %{}},
        files: [{"index.html", "<p>twin</p>"}]
      )

    {:ok, _} = Compendium.Registry.register_from_arca(ctx, tincture)

    {:ok, _} = Compendium.Registry.delete(ctx, "gone-twin", @version, "local", "r")

    assert {:error, :not_found} =
             Compendium.Registry.get(ctx, "gone-twin", @version, "local", "r")

    assert {:ok, %{kind: "t"}} =
             Compendium.Registry.get(ctx, "gone-twin", @version, "local", "t")

    assert UnitFixtures.unit_exists?(ctx, tincture, "index.html")
  end

  # A local reagent laid in the tree and registered: the test guest.
  defp laid!(ctx, name, version) do
    unit =
      UnitFixtures.tenant_entry!(ctx, "r", "local", name, version,
        wasm: Cyfr.Test.Guests.wasm(:reagent)
      )

    {:ok, _} = Compendium.Registry.register_from_arca(ctx, unit, force: true)
    unit
  end

  # The entry's last version goes as `removal` says; answers the function
  # that brings the same version back.
  defp remove!(ctx, name, :deleted) do
    {:ok, _} = Compendium.Registry.delete(ctx, name, @version, "local", "r")
    fn -> laid!(ctx, name, @version) end
  end

  defp remove!(ctx, name, :pruned) do
    unit = Compendium.EntryPath.version_dir("r", "local", name, @version)
    :ok = Arca.delete_tree(Sanctum.Context.actor(ctx), unit)
    {:ok, %{pruned: pruned}} = Compendium.AutoIndexer.scan(ctx: ctx)
    assert pruned >= 1

    fn ->
      laid!(ctx, name, @version)
      {:ok, _} = Compendium.AutoIndexer.scan(ctx: ctx)
    end
  end

  defp remove!(ctx, name, :manifest_deleted) do
    unit = Compendium.EntryPath.version_dir("r", "local", name, @version)
    manifest = Compendium.EntryPath.manifest_name()
    bytes = UnitFixtures.unit_file!(ctx, unit, manifest)
    :ok = Arca.delete(Sanctum.Context.actor(ctx), unit ++ [manifest])

    fn ->
      UnitFixtures.unit_write!(ctx, unit, manifest, bytes)
      assert {:ok, _} = Compendium.Registry.get(ctx, name, @version, "local", "r")
    end
  end

  # A schedule and a feed pinned to the version, and a webhook aimed at it,
  # as their person makes each.
  defp registrations!(%{ctx: ctx, actor: actor}, name) do
    pinned = "r:local.#{name}:#{@version}"

    {:ok, schedule} =
      Arca.CronSchedule.create(actor, %{
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        name: "#{name}-nightly",
        cron_expression: "0 3 * * *",
        reference: "r:local.#{name}",
        resolved_reference: pinned,
        next_run_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
        cap: 0
      })

    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => name,
        "label" => "Feed of #{name}",
        "reference" => "r:local.#{name}",
        "function" => "api#run",
        "args" => %{},
        "interval_minutes" => 60,
        "result_shape" => %{"type" => "json"},
        "actions" => []
      })

    {:ok, feed} =
      Arca.CronSchedule.create_feed(actor, %{
        binding: binding,
        resolved_reference: pinned,
        cap: 1_000
      })

    hook = "#{name}-hook"

    {:ok, _} =
      Sanctum.TestContext.create_webhook(ctx, %{
        name: hook,
        replay_protection: "none",
        target_ref: "r:local.#{name}",
        function: "api#run"
      })

    %{schedule: schedule.id, feed: feed.id, hook: hook}
  end

  # How each stands: its status, or that it is not there at all.
  defp states(%{actor: actor}, held) do
    {:ok, hooks} = Arca.WebhookStorage.list_webhooks(actor)

    %{
      schedule: status(Arca.CronSchedule.get(actor, held.schedule)),
      feed: status(Arca.CronSchedule.get_feed(actor, held.feed)),
      hook: hooks |> Enum.find(&(&1.name == held.hook)) |> enabled()
    }
  end

  defp status({:ok, %{status: status}}), do: status
  defp status({:error, reason}), do: reason

  defp enabled(nil), do: :not_found
  defp enabled(hook), do: hook.enabled

  defp feed_row!(%{actor: actor}, id) do
    {:ok, feed} = Arca.CronSchedule.get_feed(actor, id)
    feed
  end

  defp not_found(ctx, reference) do
    assert {:error, reason} = Compendium.inspect_entry(ctx, reference)
    Sanctum.Refusals.render(reason)
  end
end
