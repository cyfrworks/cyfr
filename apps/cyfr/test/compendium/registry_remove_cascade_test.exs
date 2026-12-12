# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.RegistryRemoveCascadeTest do
  # A person's uninstall of a name's last version (`Compendium.Registry.delete/5`)
  # removes its schedules and feeds and disables its webhooks, while
  # retaining vault entries; what it takes is read before the confirm and
  # answered after it. An entry that only stops registering is
  # `Compendium.RegistryRemoveTest`'s.
  use ExUnit.Case, async: false

  @wasm Cyfr.Test.Guests.wasm(:reagent)

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "remove_cascade_#{:rand.uniform(1_000_000)}")
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)
    end)

    {:ok, ctx: Sanctum.TestContext.local(:api)}
  end

  # A local reagent `name` at `version`: the test guest and its WIT folder.
  defp publish!(ctx, name, version) do
    wit = Cyfr.Test.Guests.unit_files(:reagent)

    {:ok, entry} =
      Compendium.Registry.publish_bytes(ctx, @wasm, %{name: name, version: version},
        unit_files: wit
      )

    entry
  end

  test "removing the last version keeps the person's vault entries", %{ctx: ctx} do
    publish!(ctx, "cascade-target", "1.0.0")

    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "survivor",
        kind: "api_key",
        fields: %{"k" => "v"},
        destination: %{"hosts" => ["api.example.com"]}
      })

    {:ok, _} = Compendium.Registry.delete(ctx, "cascade-target", "1.0.0", "local", "r")

    # Vault entries are the operator's and outlive the reagent.
    assert {:ok, %{status: "active"}} =
             Arca.VaultStorage.get(Sanctum.Context.actor(ctx), entry.id)
  end

  test "a webhook pointed at the removed reagent is disabled", %{ctx: ctx} do
    publish!(ctx, "cascade-hooked", "1.0.0")
    hook!(ctx, "cascade-hook", "r:local.cascade-hooked:1.0.0")

    {:ok, _} = Compendium.Registry.delete(ctx, "cascade-hooked", "1.0.0", "local", "r")

    {:ok, live} = Arca.WebhookStorage.list_webhooks(Sanctum.Context.actor(ctx))

    refute Enum.any?(live, &(&1.name == "cascade-hook"))
  end

  test "a schedule of the removed reagent is removed and announced as removed, once",
       %{ctx: ctx} do
    publish!(ctx, "cascade-timed", "1.0.0")
    actor = Sanctum.Context.actor(ctx)

    {:ok, schedule} =
      Arca.CronSchedule.create(actor, %{
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        name: "cascade-nightly",
        cron_expression: "0 3 * * *",
        reference: "r:local.cascade-timed",
        resolved_reference: "r:local.cascade-timed:1.0.0",
        next_run_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
        cap: 0
      })

    id = schedule.id
    :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.schedules(actor))

    {:ok, _} = Compendium.Registry.delete(ctx, "cascade-timed", "1.0.0", "local", "r")

    assert {:ok, %{status: "deleted"}} = Arca.CronSchedule.get(actor, id)

    assert_receive %Cyfr.Bus.Schedules{kind: :removed, schedule_id: ^id} = removed
    assert {removed.name, removed.status, removed.run_count} == {"cascade-nightly", "active", 0}

    {:ok, {_provider, stream}} = Sanctum.Catalog.lookup_stream("schedules.changes")

    grant = %Prima.StreamGrant{
      topic: stream.topic,
      projection: stream.projection,
      subject: nil,
      deadline: DateTime.utc_now(),
      grant_id: "sgr_cascade"
    }

    data = grant |> Prima.StreamGrant.project(removed) |> Jason.encode!() |> Jason.decode!()
    assert :ok = Prima.Canvas.Shape.check(stream.shape, data)
    refute_received %Cyfr.Bus.Schedules{schedule_id: ^id}
  end

  test "what the uninstall takes is named before it, and the entry tool's delete answers it",
       %{ctx: ctx} do
    publish!(ctx, "cascade-told", "1.0.0")
    publish!(ctx, "cascade-other", "1.0.0")
    actor = Sanctum.Context.actor(ctx)

    {:ok, schedule} =
      Arca.CronSchedule.create(actor, %{
        user_id: ctx.user_id,
        athanor_id: ctx.athanor_id,
        name: "told-nightly",
        cron_expression: "0 3 * * *",
        reference: "r:local.cascade-told",
        resolved_reference: "r:local.cascade-told:1.0.0",
        next_run_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
        cap: 0
      })

    feed = feed!(ctx, "cascade-told")
    hook!(ctx, "told-hook", "r:local.cascade-told")
    hook!(ctx, "elsewhere-hook", "r:local.cascade-other")

    related = [
      %{kind: "feed", name: "cascade-told"},
      %{kind: "schedule", name: "told-nightly"},
      %{kind: "webhook", name: "told-hook"}
    ]

    ref = "r:local.cascade-told:1.0.0"
    assert {:ok, %{last: true, related: before}} = Compendium.removed_with(ctx, ref)
    assert Enum.sort(before) == related

    assert {:ok, %{status: "deleted", reference: ^ref, removed_with: removed}} =
             Compendium.Providers.Entry.handle(ctx, %{"action" => "delete", "reference" => ref})

    assert Enum.sort(removed) == related
    assert {:ok, %{status: "deleted"}} = Arca.CronSchedule.get(actor, schedule.id)
    assert {:error, :not_found} = Arca.CronSchedule.get_feed(actor, feed.id)
    {:ok, live} = Arca.WebhookStorage.list_webhooks(actor)
    assert Enum.map(live, & &1.name) == ["elsewhere-hook"]
  end

  test "an uninstall with nothing of its name's is told so, and answers nothing", %{ctx: ctx} do
    publish!(ctx, "cascade-alone", "1.0.0")
    ref = "r:local.cascade-alone:1.0.0"

    assert {:ok, %{last: true, related: []}} = Compendium.removed_with(ctx, ref)

    assert {:ok, %{removed_with: []}} =
             Compendium.Providers.Entry.handle(ctx, %{"action" => "delete", "reference" => ref})
  end

  test "removing one of several versions is named as taking nothing, and takes nothing",
       %{ctx: ctx} do
    publish!(ctx, "cascade-multi", "1.0.0")
    publish!(ctx, "cascade-multi", "1.0.1")
    hook!(ctx, "cascade-multi-hook", "r:local.cascade-multi:1.0.1")

    assert {:ok, %{last: false, related: []}} =
             Compendium.removed_with(ctx, "r:local.cascade-multi:1.0.0")

    assert {:ok, %{removed_with: []}} =
             Compendium.Registry.delete(ctx, "cascade-multi", "1.0.0", "local", "r")

    {:ok, live} = Arca.WebhookStorage.list_webhooks(Sanctum.Context.actor(ctx))
    assert Enum.any?(live, &(&1.name == "cascade-multi-hook"))
  end

  describe "a feed of the removed reagent" do
    test "is removed with it", %{ctx: ctx} do
      publish!(ctx, "cascade-feed", "1.0.0")

      feed = feed!(ctx, "cascade-feed")
      {:ok, _} = Compendium.Registry.delete(ctx, "cascade-feed", "1.0.0", "local", "r")

      assert {:error, :not_found} =
               Arca.CronSchedule.get_feed(Sanctum.Context.actor(ctx), feed.id)
    end

    test "whose removal is refused is logged by its id and reason, and the uninstall completes",
         %{ctx: ctx} do
      publish!(ctx, "cascade-fenced", "1.0.0")

      slot = claimant!()
      feed = feed!(ctx, "cascade-fenced")

      # A successor takes the slot over once the version's bytes are
      # removed, under the live slot as every unit removal is, and as its
      # row goes: this member still believes it holds the slot, so only
      # the feed row's own fenced write refuses.
      take_over_at_row_delete!(slot)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, _} =
                   Compendium.Registry.delete(ctx, "cascade-fenced", "1.0.0", "local", "r")
        end)

      assert log =~ "registration #{feed.id} was not removed: not_owner"
      refute log =~ "cascade-secret-arg"
      refute log =~ "Cascade feed label"

      # The reagent is gone; the feed outlives it, and is said.
      assert {:error, _} = Compendium.Registry.get(ctx, "cascade-fenced", "1.0.0", "local", "r")

      assert {:ok, %{status: "active"}} =
               Arca.CronSchedule.get_feed(Sanctum.Context.actor(ctx), feed.id)
    end
  end

  defp feed!(ctx, name) do
    {:ok, binding} =
      Prima.Feed.Binding.validate(%{
        "name" => name,
        "label" => "Cascade feed label",
        "reference" => "r:local.#{name}",
        "function" => "api#run",
        "args" => %{"key" => "cascade-secret-arg"},
        "interval_minutes" => 60,
        "result_shape" => %{"type" => "json"},
        "actions" => []
      })

    {:ok, feed} =
      Arca.CronSchedule.create_feed(Sanctum.Context.actor(ctx), %{
        binding: binding,
        resolved_reference: "r:local.#{name}:1.0.0",
        cap: 1_000
      })

    feed
  end

  # A claimant runs, as a deployment's does, and this member holds its
  # slot: the umbrella's test configuration runs none, which would leave a
  # write's live check nothing to check. Restored when the case ends.
  defp claimant! do
    instance = Arca.Test.SuiteBoot.instance()
    Cyfr.Test.Lease.keep!(instance)
    claim = Application.get_env(:arca, :control_plane_claim_enabled)

    on_exit(fn ->
      if is_nil(claim),
        do: Application.delete_env(:arca, :control_plane_claim_enabled),
        else: Application.put_env(:arca, :control_plane_claim_enabled, claim)
    end)

    Application.put_env(:arca, :control_plane_claim_enabled, true)
    node = "node-cascade-#{System.unique_integer([:positive])}"
    {:ok, slot} = Arca.ControlPlane.take(instance, node, 60_000)
    slot
  end

  # The slot taken over the moment the reagent's row is deleted, in the
  # deleting process: after the version's bytes are removed, before the
  # removal reaches the reagent's registrations.
  defp take_over_at_row_delete!(slot) do
    test = self()
    handler = "cascade-takeover-#{System.unique_integer([:positive])}"
    on_exit(fn -> :telemetry.detach(handler) end)

    :telemetry.attach(
      handler,
      [:arca, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test and meta[:source] == "entries" and is_binary(meta[:query]) and
             String.starts_with?(meta[:query], "DELETE") do
          :telemetry.detach(handler)
          take_over!(slot)
        end
      end,
      nil
    )
  end

  defp take_over!(%{node: node, generation: generation}) do
    {1, _} =
      Arca.Repo.update_all(
        Arca.Schemas.Lease,
        set: [owner: node <> "#boot_b", generation: generation + 1]
      )

    :ok
  end

  test "an unrelated reagent's webhook is untouched", %{ctx: ctx} do
    publish!(ctx, "cascade-a", "1.0.0")
    publish!(ctx, "cascade-b", "1.0.0")
    hook!(ctx, "cascade-b-hook", "r:local.cascade-b:1.0.0")

    {:ok, _} = Compendium.Registry.delete(ctx, "cascade-a", "1.0.0", "local", "r")

    {:ok, live} = Arca.WebhookStorage.list_webhooks(Sanctum.Context.actor(ctx))
    assert Enum.any?(live, &(&1.name == "cascade-b-hook"))
  end

  # A webhook `name` aimed at `target_ref`, as its creator makes it.
  defp hook!(ctx, name, target_ref) do
    {:ok, _} =
      Sanctum.TestContext.create_webhook(ctx, %{
        name: name,
        replay_protection: "none",
        target_ref: target_ref,
        function: "api#run"
      })

    :ok
  end

  test "deleting a reagent leaves the tincture of its name and version", %{ctx: ctx} do
    publish!(ctx, "cascade-twin", "1.0.0")

    tincture =
      Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", "cascade-twin", "1.0.0",
        manifest: %{"name" => "cascade-twin", "version" => "1.0.0", "tincture" => %{}},
        files: [{"index.html", "<p>twin</p>"}]
      )

    {:ok, _} = Compendium.Registry.register_from_arca(ctx, tincture)

    {:ok, _} = Compendium.Registry.delete(ctx, "cascade-twin", "1.0.0", "local", "r")

    assert {:error, :not_found} =
             Compendium.Registry.get(ctx, "cascade-twin", "1.0.0", "local", "r")

    assert {:ok, %{kind: "t"}} =
             Compendium.Registry.get(ctx, "cascade-twin", "1.0.0", "local", "t")

    assert Arca.Test.UnitFixtures.unit_exists?(ctx, tincture, "index.html")
  end
end
