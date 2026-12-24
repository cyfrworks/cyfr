# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.RegistryRemoveCascadeTest do
  # A person's uninstall of a name's last version (`Compendium.Registry.delete/6`)
  # removes its schedules and feeds and revokes its webhooks, while
  # retaining vault entries; what it takes is read before the confirm
  # (`entry.removal`), worded there, sent back by the delete, which takes
  # only that, and answered after it. An entry that only stops registering is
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

    {:ok, _} =
      Compendium.Registry.delete(
        ctx,
        "cascade-target",
        "1.0.0",
        "local",
        "r",
        registry_shown(ctx, "r:local.cascade-target:1.0.0")
      )

    # Vault entries are the operator's and outlive the reagent.
    assert {:ok, %{status: "active"}} =
             Arca.VaultStorage.get(Sanctum.Context.actor(ctx), entry.id)
  end

  test "a webhook pointed at the removed reagent is disabled", %{ctx: ctx} do
    publish!(ctx, "cascade-hooked", "1.0.0")
    hook!(ctx, "cascade-hook", "r:local.cascade-hooked:1.0.0")

    {:ok, _} =
      Compendium.Registry.delete(
        ctx,
        "cascade-hooked",
        "1.0.0",
        "local",
        "r",
        registry_shown(ctx, "r:local.cascade-hooked:1.0.0")
      )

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
        set_by: "person",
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

    {:ok, _} =
      Compendium.Registry.delete(
        ctx,
        "cascade-timed",
        "1.0.0",
        "local",
        "r",
        registry_shown(ctx, "r:local.cascade-timed:1.0.0")
      )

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
        set_by: "person",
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
    assert {:ok, %{last: true, related: before}} = Compendium.removal_preview(ctx, ref)
    assert before |> Enum.map(&Map.delete(&1, :id)) |> Enum.sort() == related

    assert Enum.sort(Enum.map(before, & &1.id)) ==
             Enum.sort([schedule.id, feed.id, hook_id(ctx, "told-hook")])

    assert {:ok, %{status: "deleted", reference: ^ref, removed_with: removed}} =
             delete(ctx, ref, shown(ctx, ref))

    assert Enum.sort(removed) == related
    assert {:ok, %{status: "deleted"}} = Arca.CronSchedule.get(actor, schedule.id)
    assert {:error, :not_found} = Arca.CronSchedule.get_feed(actor, feed.id)
    {:ok, live} = Arca.WebhookStorage.list_webhooks(actor)
    assert Enum.map(live, & &1.name) == ["elsewhere-hook"]
  end

  test "an uninstall with nothing of its name's is told so, and answers nothing", %{ctx: ctx} do
    publish!(ctx, "cascade-alone", "1.0.0")
    ref = "r:local.cascade-alone:1.0.0"

    assert {:ok, %{last: true, related: []}} = Compendium.removal_preview(ctx, ref)
    assert {:ok, %{removed_with: []}} = delete(ctx, ref, shown(ctx, ref))
  end

  test "removing one of several versions is named as taking nothing, and takes nothing",
       %{ctx: ctx} do
    publish!(ctx, "cascade-multi", "1.0.0")
    publish!(ctx, "cascade-multi", "1.0.1")
    hook!(ctx, "cascade-multi-hook", "r:local.cascade-multi:1.0.1")

    assert {:ok, %{last: false, related: []}} =
             Compendium.removal_preview(ctx, "r:local.cascade-multi:1.0.0")

    assert {:ok, %{removed_with: []}} =
             Compendium.Registry.delete(
               ctx,
               "cascade-multi",
               "1.0.0",
               "local",
               "r",
               registry_shown(ctx, "r:local.cascade-multi:1.0.0")
             )

    {:ok, live} = Arca.WebhookStorage.list_webhooks(Sanctum.Context.actor(ctx))
    assert Enum.any?(live, &(&1.name == "cascade-multi-hook"))
  end

  describe "a feed of the removed reagent" do
    test "is removed with it", %{ctx: ctx} do
      publish!(ctx, "cascade-feed", "1.0.0")

      feed = feed!(ctx, "cascade-feed")

      {:ok, _} =
        Compendium.Registry.delete(
          ctx,
          "cascade-feed",
          "1.0.0",
          "local",
          "r",
          registry_shown(ctx, "r:local.cascade-feed:1.0.0")
        )

      assert {:error, :not_found} =
               Arca.CronSchedule.get_feed(Sanctum.Context.actor(ctx), feed.id)
    end

    # The entry stays until what goes with it is gone: a feed whose
    # removal is refused is named with why, the reagent stays, and a
    # second press finds it.
    test "whose removal is refused is named with why, and the reagent stays for a second press",
         %{ctx: ctx} do
      publish!(ctx, "cascade-fenced", "1.0.0")

      slot = claimant!()
      feed = feed!(ctx, "cascade-fenced")
      shown = registry_shown(ctx, "r:local.cascade-fenced:1.0.0")

      # A successor holds the slot before the press: every fenced write of
      # this member is refused, the feed's first.
      take_over!(slot)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:registrations_kept, [], [%{what: what, why: "not_owner"}]}} =
                   Compendium.Registry.delete(
                     ctx,
                     "cascade-fenced",
                     "1.0.0",
                     "local",
                     "r",
                     shown
                   )

          assert what == "its feed cascade-fenced"
        end)

      assert log =~ "registration #{feed.id} was not removed: not_owner"
      refute log =~ "cascade-secret-arg"
      refute log =~ "Cascade feed label"

      assert {:ok, _} = Compendium.Registry.get(ctx, "cascade-fenced", "1.0.0", "local", "r")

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

  # The slot taken over as the shares' revocation commits, in the deleting
  # process: the removal of the version's bytes, next, verifies the slot
  # and finds it another member's.
  defp take_over_after_revocation!(slot) do
    test = self()
    handler = "cascade-takeover-#{System.unique_integer([:positive])}"
    on_exit(fn -> :telemetry.detach(handler) end)

    :telemetry.attach(
      handler,
      [:arca, :repo, :query],
      fn _event, _measurements, meta, _config ->
        query = meta[:query]

        cond do
          self() != test or not is_binary(query) ->
            :ok

          meta[:source] == "shares" and String.starts_with?(query, "UPDATE") ->
            Process.put(handler, :revoked)

          Process.get(handler) == :revoked and query == "commit" ->
            :telemetry.detach(handler)
            take_over!(slot)

          true ->
            :ok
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

    {:ok, _} =
      Compendium.Registry.delete(
        ctx,
        "cascade-a",
        "1.0.0",
        "local",
        "r",
        registry_shown(ctx, "r:local.cascade-a:1.0.0")
      )

    {:ok, live} = Arca.WebhookStorage.list_webhooks(Sanctum.Context.actor(ctx))
    assert Enum.any?(live, &(&1.name == "cascade-b-hook"))
  end

  # A webhook `name` aimed at `target_ref`, as its creator makes it.
  defp hook_id(ctx, name) do
    {:ok, hooks} = Arca.WebhookStorage.list_webhooks(Sanctum.Context.actor(ctx))
    Enum.find(hooks, &(&1.name == name)).id
  end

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

    {:ok, _} =
      Compendium.Registry.delete(
        ctx,
        "cascade-twin",
        "1.0.0",
        "local",
        "r",
        registry_shown(ctx, "r:local.cascade-twin:1.0.0")
      )

    assert {:error, :not_found} =
             Compendium.Registry.get(ctx, "cascade-twin", "1.0.0", "local", "r")

    assert {:ok, %{kind: "t"}} =
             Compendium.Registry.get(ctx, "cascade-twin", "1.0.0", "local", "t")

    assert Arca.Test.UnitFixtures.unit_exists?(ctx, tincture, "index.html")
  end

  # What an app asked for runs a reagent, so its reference never names the
  # app, but its answers reach nobody else.
  test "removing an app names the schedules it set and removes them, and no other's", %{ctx: ctx} do
    publish!(ctx, "looked", "1.0.0")

    for name <- ["lookout", "lookout-two"] do
      app =
        Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, "1.0.0",
          manifest: %{"name" => name, "version" => "1.0.0", "tincture" => %{}},
          files: [{"index.html", "<p>#{name}</p>"}]
        )

      {:ok, _} = Compendium.Registry.register_from_arca(ctx, app)
    end

    for name <- ["look", "late-look", "last-look"],
        do: schedule!(ctx, name, "r:local.looked", "tincture:local.lookout")

    schedule!(ctx, "look-two", "r:local.looked", "tincture:local.lookout-two")
    schedule!(ctx, "by-hand", "r:local.looked")

    ref = "t:local.lookout:1.0.0"
    assert {:ok, preview} = Compendium.removal_preview(ctx, ref)
    assert [sentence] = preview.sentences
    assert sentence =~ ~r/\AIts schedules .+, .+ and .+ go with it\.\z/
    for name <- ["look", "late-look", "last-look"], do: assert(sentence =~ " #{name}")

    assert {:ok, %{removed_with: removed}} = delete(ctx, ref, shown(ctx, ref))
    assert removed |> Enum.map(& &1.name) |> Enum.sort() == ["last-look", "late-look", "look"]

    {:ok, left} = Arca.CronSchedule.list(Sanctum.Context.actor(ctx), [])
    assert left |> Enum.map(& &1.name) |> Enum.sort() == ["by-hand", "look-two"]
  end

  @shelf "t:local.shared-shelf:1.0.0"

  # A tincture shared and then uninstalled takes its shares with it: the
  # removal names each before the person confirms, and the uninstall
  # revokes them, so a person it was shared with no longer has it listed.
  test "uninstalling a tincture's last version names its share and revokes it: Shared with you no longer lists it" do
    %{owner: owner, visitor: visitor} = shelf!()
    share_id = share_shelf!(owner)
    assert {:ok, [%{id: ^share_id}]} = Sanctum.Shares.offered(visitor)

    ref = @shelf
    {:ok, preview} = Compendium.removal_preview(owner, ref)
    assert %{id: share_id, kind: "share", name: "with everyone"} in preview.related

    assert preview.sentences == ["The people you shared it with can no longer open it."]

    assert {:ok, %{removed_with: removed}} = delete(owner, ref, shown(owner, ref))
    assert %{kind: "share", name: "with everyone"} in removed

    assert {:ok, []} = Sanctum.Shares.offered(visitor)
  end

  # The press binds what the card showed: a share made between the card
  # and the press would outlive the tincture as an offer of nothing, so
  # the removal is refused as changed with nothing taken, and the card
  # read again names the share.
  test "a share made after the card refuses the removal as changed, and the card read again names it" do
    %{owner: owner, visitor: visitor} = shelf!()
    card = shown(owner, @shelf)
    assert card["registrations"] == []
    late = share_shelf!(owner)

    assert {:error, {:conflict, message}} = delete(owner, @shelf, card)
    assert message =~ "changed since"
    assert {:ok, _} = Compendium.Registry.get(owner, "shared-shelf", "1.0.0", "local", "t")
    assert {:ok, [%{id: ^late}]} = Sanctum.Shares.offered(visitor)

    again = shown(owner, @shelf)
    assert again["registrations"] == [late]
    assert {:ok, %{removed_with: [%{kind: "share"}]}} = delete(owner, @shelf, again)
    assert {:ok, []} = Sanctum.Shares.offered(visitor)
  end

  # The shares go before the entry: a revocation the store refuses
  # refuses the removal, and the entry and its share stay as they were.
  test "a share revocation that fails refuses the removal, and the entry and its share stay" do
    %{owner: owner, visitor: visitor} = shelf!()
    id = share_shelf!(owner)
    card = shown(owner, @shelf)

    result =
      try do
        Arca.Repo.query!("ALTER TABLE shares RENAME TO shares_away")
        delete(owner, @shelf, card)
      after
        Arca.Repo.query!("ALTER TABLE shares_away RENAME TO shares")
      end

    assert {:error, message} = result
    assert message =~ "was not removed"
    assert message =~ "could not be revoked"
    assert {:ok, _} = Compendium.Registry.get(owner, "shared-shelf", "1.0.0", "local", "t")
    assert {:ok, [%{id: ^id}]} = Sanctum.Shares.offered(visitor)
  end

  # A delete that fails once the shares went says both: the shares it
  # took, and that the entry stays.
  test "a delete that fails after the shares went names the shares taken and the entry kept" do
    %{owner: owner, visitor: visitor} = shelf!()
    share_shelf!(owner)
    card = shown(owner, @shelf)
    slot = claimant!()

    # The slot taken over once the shares' revocation has run, before the
    # version's bytes are deleted: the delete is refused as not this
    # member's, with the shares already gone.
    take_over_after_revocation!(slot)
    result = delete(owner, @shelf, card)

    assert {:error, message} = result
    assert message =~ "was not removed"
    assert message =~ "Already taken: its share with everyone."
    assert message =~ "ask again to finish"
    assert {:ok, _} = Compendium.Registry.get(owner, "shared-shelf", "1.0.0", "local", "t")
    assert {:ok, []} = Sanctum.Shares.offered(visitor)
  end

  # A share confirmed in the moment after the card's shares were revoked
  # and before the entry goes is revoked with the entry's row: nothing is
  # left that a tincture of that reference installed again could wake.
  test "a share confirmed after the revocation goes with the row, and a reinstall wakes none" do
    %{owner: owner, visitor: visitor} = shelf!()
    share_shelf!(owner)
    card = shown(owner, @shelf)
    after_commit_of("shares", "UPDATE", fn -> send(self(), {:late, share_shelf!(owner)}) end)

    assert {:ok, %{removed_with: removed}} = delete(owner, @shelf, card)
    assert_received {:late, late}
    assert Enum.count(removed, &(&1 == %{kind: "share", name: "with everyone"})) == 2
    assert {:ok, []} = Sanctum.Shares.offered(visitor)

    reinstall!(owner, "2.0.0")
    assert {:ok, []} = Sanctum.Shares.offered(visitor)
    assert {:error, _} = Sanctum.TinctureAccess.get_shared(visitor, late, :active)
  end

  # The other order: a share confirmed once the entry's row is gone finds
  # no tincture standing, read in its own transaction, and is refused.
  test "a share confirmed after the row is gone is refused, and nothing is offered" do
    %{owner: owner, visitor: visitor} = shelf!()
    card = shown(owner, @shelf)

    after_commit_of("entries", "DELETE", fn ->
      send(
        self(),
        {:late,
         Sanctum.TestContext.confirming(
           owner,
           &Sanctum.Shares.create(&1, %{tincture: "t:local.shared-shelf", audience: "everyone"})
         )}
      )
    end)

    assert {:ok, %{removed_with: []}} = delete(owner, @shelf, card)
    assert_received {:late, {:error, _refused}}
    assert {:ok, []} = Sanctum.Shares.offered(visitor)
  end

  # The press binds the whole list shown: a share revoked since the card,
  # or one whose audience moved, refuses it as changed, and nothing goes.
  test "a share revoked since the card refuses the press as changed" do
    %{owner: owner} = shelf!()
    id = share_shelf!(owner)
    card = shown(owner, @shelf)

    assert {:ok, _took} =
             Sanctum.Shares.revoke(owner, id, %{audience: "everyone", thread_id: nil})

    assert {:error, {:conflict, message}} = delete(owner, @shelf, card)
    assert message =~ "changed since"
    assert {:ok, _} = Compendium.Registry.get(owner, "shared-shelf", "1.0.0", "local", "t")
  end

  test "a share whose audience moved since the card refuses the press as changed" do
    %{owner: owner, visitor: visitor} = shelf!()
    {:ok, thread} = Sanctum.SharedThreads.create(owner.instance, owner.user_id, "Shared")

    {:ok, :added} =
      Sanctum.SharedThreads.add(owner.instance, owner.user_id, thread.id,
        user_id: visitor.user_id
      )

    chat = %{audience: "thread", thread_id: thread.id}

    {:ok, share} =
      Sanctum.TestContext.confirming(
        owner,
        &Sanctum.Shares.create(&1, Map.put(chat, :tincture, "t:local.shared-shelf"))
      )

    card = shown(owner, @shelf)

    assert {:ok, _} =
             Sanctum.TestContext.confirming(
               owner,
               &Sanctum.Shares.set_audience(&1, %{
                 share_id: share.id,
                 expected: chat,
                 audience: "everyone",
                 thread_id: nil
               })
             )

    assert {:error, {:conflict, _}} = delete(owner, @shelf, card)
    assert {:ok, _} = Compendium.Registry.get(owner, "shared-shelf", "1.0.0", "local", "t")
    assert {:ok, [%{id: id}]} = Sanctum.Shares.offered(visitor)
    assert id == share.id
  end

  # The row refused once the files went: the answer says the files and the
  # share went and the row did not; a second press, finding the release
  # gone, finishes, and its answers are forgotten then.
  test "a row refused after the files went says what went, and a second press finishes" do
    %{owner: owner, visitor: visitor} = shelf!()
    share_shelf!(owner)
    remember!(owner, "shared-shelf")
    card = shown(owner, @shelf)

    result =
      refused_by_trigger("entries", "DELETE", fn -> delete(owner, @shelf, card) end)

    assert {:error, message} = result
    assert message =~ "files were deleted, so it no longer runs"
    assert message =~ "its row in the registry could not be deleted"
    assert message =~ "Already taken: its share with everyone."
    assert {:ok, []} = Sanctum.Shares.offered(visitor)

    assert {:error, {:not_found, "Entry", @shelf}} = removal(owner, @shelf)
    assert {:error, {:not_found, "Entry", @shelf}} = delete(owner, @shelf, card)
    assert kept_answers(owner, "shared-shelf") == []
  end

  # A schedule, feed or webhook refused: each is named with why, the
  # reagent stays, and a second press, reading again, takes what is left.
  test "registrations refused are named, the reagent stays, and a second press finishes",
       %{ctx: ctx} do
    publish!(ctx, "latefail", "1.0.0")
    ref = "r:local.latefail:1.0.0"
    schedule!(ctx, "stay", "r:local.latefail")
    feed!(ctx, "latefail")
    hook!(ctx, "stayhook", "r:local.latefail")
    card = shown(ctx, ref)

    result =
      refused_by_trigger("cron_schedules", "UPDATE", fn ->
        refused_by_trigger("webhooks", "UPDATE", fn -> delete(ctx, ref, card) end)
      end)

    assert {:error, message} = result
    assert message =~ "its schedule stay could not be removed"
    assert message =~ "its feed latefail could not be removed"
    assert message =~ "its webhook stayhook could not be removed"
    assert message =~ "It stays, with what is left; ask again to finish."
    assert {:ok, _} = Compendium.Registry.get(ctx, "latefail", "1.0.0", "local", "r")

    assert {:ok, %{removed_with: removed}} = delete(ctx, ref, shown(ctx, ref))

    assert Enum.sort(removed) ==
             Enum.sort([
               %{kind: "schedule", name: "stay"},
               %{kind: "feed", name: "latefail"},
               %{kind: "webhook", name: "stayhook"}
             ])

    assert {:error, :not_found} = Compendium.Registry.get(ctx, "latefail", "1.0.0", "local", "r")
  end

  # `fun` run in the deleting process once the first `verb` on `table`
  # has committed.
  defp after_commit_of(table, verb, fun) do
    here = self()
    handler = make_ref()
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measured, meta, _config ->
          if self() == here do
            cond do
              meta[:source] == table and String.starts_with?(meta.query, verb) ->
                Process.put(handler, true)

              Process.get(handler) == true and meta.query == "commit" ->
                :telemetry.detach(handler)
                fun.()

              true ->
                :ok
            end
          end
        end,
        nil
      )
  end

  # `fun` run while every `verb` on `table` is refused by the database.
  defp refused_by_trigger(table, verb, fun) do
    trigger = "refuse_#{table}_#{String.downcase(verb)}"

    Arca.Repo.query!(
      "CREATE TEMP TRIGGER #{trigger} BEFORE #{verb} ON #{table} " <>
        "BEGIN SELECT RAISE(ABORT, 'refused'); END"
    )

    try do
      fun.()
    after
      Arca.Repo.query!("DROP TRIGGER #{trigger}")
    end
  end

  defp reinstall!(owner, version) do
    unit =
      Arca.Test.UnitFixtures.tenant_entry!(owner, "t", "local", "shared-shelf", version,
        manifest: %{"name" => "shared-shelf", "version" => version, "tincture" => %{}},
        files: [{"index.html", "<p>shelf</p>"}]
      )

    {:ok, _} = Compendium.Registry.register_from_arca(owner, unit)
  end

  # A standing answer of the person's for the tincture `name`'s line, and
  # the answers kept for it.
  defp remember!(ctx, name) do
    actor = Sanctum.Context.actor(ctx)

    {:ok, _} =
      Arca.Questions.put_standing(
        actor,
        %{
          publisher: "local",
          kind: "t",
          name: name,
          line: "ask open_door",
          declaration_digest:
            Prima.Manifest.Asks.digest(%{name: "open_door", title: "open the door"}),
          caller: "any",
          effect: "allow",
          until: nil
        },
        verify: fn -> :ok end
      )

    assert kept_answers(ctx, name) == ["allow"]
  end

  defp kept_answers(ctx, name) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, rows} = Arca.Questions.standing(actor, actor.user_id, "local", "t", name)
    Enum.map(rows, & &1.effect)
  end

  # A tincture shared-shelf 1.0.0 in a person's own athanor, and another
  # person a share of it may be offered to.
  defp shelf! do
    n = System.unique_integer([:positive])
    {owner, owner_user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    owner = %{owner | athanor_id: Sanctum.Test.People.athanor!(owner_user).id}

    {visitor, visitor_user} =
      Sanctum.TestContext.person!(%{
        Sanctum.TestContext.local(:prism)
        | user_id: "local|local|visitor-#{n}",
          namespace: "visitor#{n}"
      })

    visitor = %{visitor | athanor_id: Sanctum.Test.People.athanor!(visitor_user).id}

    tincture =
      Arca.Test.UnitFixtures.tenant_entry!(owner, "t", "local", "shared-shelf", "1.0.0",
        manifest: %{"name" => "shared-shelf", "version" => "1.0.0", "tincture" => %{}},
        files: [{"index.html", "<p>shelf</p>"}]
      )

    {:ok, _} = Compendium.Registry.register_from_arca(owner, tincture)
    %{owner: owner, visitor: visitor}
  end

  # The shelf shared with everyone, as its person confirms it: the share's id.
  defp share_shelf!(owner) do
    {:ok, share} =
      Sanctum.TestContext.confirming(
        owner,
        &Sanctum.Shares.create(&1, %{tincture: "t:local.shared-shelf", audience: "everyone"})
      )

    share.id
  end

  # The uninstall reaches every registration of its component, however
  # many the athanor holds.
  test "a feed behind a thousand other schedules is named and removed too", %{ctx: ctx} do
    publish!(ctx, "early", "1.0.0")
    publish!(ctx, "later", "1.0.0")
    actor = Sanctum.Context.actor(ctx)
    first = feed!(ctx, "early")
    for i <- 1..1000, do: schedule!(ctx, "s-#{i}", "r:local.later")
    {:ok, all} = Arca.CronSchedule.list(actor, limit: :infinity)
    assert List.last(all).id == first.id
    ref = "r:local.early:1.0.0"
    expected = [%{kind: "feed", name: "early"}]

    assert {:ok, %{last: true, related: [%{id: id, kind: "feed", name: "early"}]}} =
             Compendium.removal_preview(ctx, ref)

    assert id == first.id

    assert {:ok, %{removed_with: ^expected}} = delete(ctx, ref, shown(ctx, ref))

    assert {:error, :not_found} = Arca.CronSchedule.get_feed(actor, first.id)
  end

  # Each removal holds only while its registration still points at the
  # component, read in the write's own transaction; the answer names what
  # the write did.
  for change <- [:rename, :retarget] do
    test "a schedule's #{change} while the uninstall runs is what it answers", %{ctx: ctx} do
      publish!(ctx, "first", "1.0.0")
      publish!(ctx, "second", "1.0.0")
      row = schedule!(ctx, "before", "r:local.first")
      card = shown(ctx, "r:local.first:1.0.0")
      assert card["registrations"] == [row.id]

      {late, worker} =
        held_at_first_read("cron_schedules", fn -> delete(ctx, "r:local.first:1.0.0", card) end)

      attrs =
        case unquote(change) do
          :rename ->
            %{"name" => "after"}

          :retarget ->
            %{
              "reference" => "r:local.second:1.0.0",
              "input" => %{"function" => "api#run", "args" => %{}}
            }
        end

      assert {:ok, _} =
               Opus.Schedules.Provider.handle(
                 "schedule",
                 ctx,
                 Map.merge(
                   %{
                     "action" => "update",
                     "schedule_id" => row.id,
                     "definition" => definition!(ctx, row.id)
                   },
                   attrs
                 )
               )

      send(worker, :continue)
      assert {:ok, %{removed_with: said}} = Task.await(late, 10_000)
      {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), row.id)

      case unquote(change) do
        :rename ->
          assert {now.name, now.status, said} ==
                   {"after", "deleted", [%{kind: "schedule", name: "after"}]}

        :retarget ->
          assert {now.resolved_reference, now.status, said} ==
                   {"r:local.second:1.0.0", "active", []}
      end
    end
  end

  test "a webhook aimed at another component while the uninstall runs stays on",
       %{ctx: ctx} do
    publish!(ctx, "first", "1.0.0")
    publish!(ctx, "second", "1.0.0")
    hook!(ctx, "moving", "r:local.first")
    card = shown(ctx, "r:local.first:1.0.0")
    assert card["registrations"] == [hook_id(ctx, "moving")]

    {late, worker} =
      held_at_first_read("webhooks", fn -> delete(ctx, "r:local.first:1.0.0", card) end)

    assert {:ok, %{target_ref: "r:local.second"}} =
             Sanctum.Webhook.update(ctx, "moving", %{target_ref: "r:local.second"})

    send(worker, :continue)
    assert {:ok, %{removed_with: []}} = Task.await(late, 10_000)
    {:ok, enabled} = Arca.WebhookStorage.list_webhooks(Sanctum.Context.actor(ctx))
    assert Enum.map(enabled, & &1.name) == ["moving"]
  end

  # What the person's card showed, as its confirm sends it: each related
  # registration by its id, and whether the answers are forgotten.
  defp shown(ctx, ref) do
    {:ok, %{last: last, related: related} = preview} = Compendium.removal_preview(ctx, ref)

    Map.reject(
      %{
        "registrations" => Enum.map(related, & &1.id),
        "answers" => last,
        "shares" => Map.get(preview, :shares)
      },
      fn {_key, value} -> is_nil(value) end
    )
  end

  # The same, as the registry's delete takes it.
  defp registry_shown(ctx, ref) do
    %{"registrations" => ids, "answers" => answers} = sent = shown(ctx, ref)
    %{registrations: ids, answers: answers, shares: sent["shares"]}
  end

  defp delete(ctx, ref, shown) do
    Compendium.Providers.Entry.handle(ctx, %{
      "action" => "delete",
      "reference" => ref,
      "shown" => shown
    })
  end

  # One contract for every caller: a delete names what it was shown, and
  # one that names nothing is refused before anything goes.
  test "a delete that sends no shown is refused, and nothing goes", %{ctx: ctx} do
    publish!(ctx, "first", "1.0.0")
    row = schedule!(ctx, "nightly", "r:local.first")

    assert {:error, %Prima.Refusal{reason: {:invalid_argument, message}}} =
             Sanctum.Gate.call_external("entry", ctx, %{
               "action" => "delete",
               "reference" => "r:local.first:1.0.0"
             })

    assert message =~ "shown"
    assert {:ok, _} = Compendium.Registry.get(ctx, "first", "1.0.0", "local", "r")

    assert {:ok, %{status: "active"}} =
             Arca.CronSchedule.get(Sanctum.Context.actor(ctx), row.id)
  end

  # What the page and `cyfr remove` show is the removal read's own
  # one sentence: each registration by its name, and none at all when only
  # the release and its files go.
  test "the removal read says what else goes, in one sentence or none",
       %{ctx: ctx} do
    publish!(ctx, "first", "1.0.0")
    row = schedule!(ctx, "nightly", "r:local.first")
    hook!(ctx, "on-push", "r:local.first")
    hook!(ctx, "on-pull", "r:local.first")

    assert {:ok, %{last: true, related: related, sentences: sentences}} =
             Sanctum.Gate.call_external("entry", ctx, %{
               "action" => "removal",
               "reference" => "r:local.first:1.0.0"
             })

    assert Enum.sort(Enum.map(related, & &1.id)) ==
             Enum.sort([row.id, hook_id(ctx, "on-push"), hook_id(ctx, "on-pull")])

    assert [sentence] = sentences
    assert sentence =~ ~r/\AIts schedule nightly and webhooks \S+ and \S+ go with it\.\z/

    said = fn reference ->
      {:ok, %{sentences: sentences}} =
        Sanctum.Gate.call_external("entry", ctx, %{
          "action" => "removal",
          "reference" => reference
        })

      sentences
    end

    publish!(ctx, "second", "1.0.0")
    assert said.("r:local.second:1.0.0") == []
    hook!(ctx, "lone", "r:local.second")
    assert said.("r:local.second:1.0.0") == ["Its webhook lone goes with it."]
    publish!(ctx, "second", "2.0.0")
    assert said.("r:local.second:1.0.0") == []
  end

  # The preview asks the delete's own question first: a release that is
  # not here, or one CYFR ships and will not delete, is refused as the
  # delete refuses it, and nothing is promised as going.
  test "the removal read of a release that is not here is refused as not found", %{ctx: ctx} do
    assert {:error, {:not_found, "Entry", "r:local.absent:1.0.0"}} =
             removal(ctx, "r:local.absent:1.0.0")
  end

  test "the removal read of a shipped release is the delete's refusal, and its webhook stays",
       %{ctx: ctx} do
    seed = Path.join(System.tmp_dir!(), "uninstall_seed_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(seed) end)
    Prima.Test.Env.put_app_env(:arca, :seed_path, seed)

    Arca.Test.UnitFixtures.seed_entry!("r", "local", "bundled-tool", "1.0.0",
      manifest: %{"version" => "1.0.0", "description" => "shipped"},
      wasm: @wasm
    )

    dir = ["entries", "local", "r", "bundled-tool", "1.0.0"]
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.Overlay.pull_shipped(actor, dir)
    {:ok, _} = Compendium.Registry.register_from_arca(ctx, dir)
    hook!(ctx, "on-push", "r:local.bundled-tool")
    ref = "r:local.bundled-tool:1.0.0"

    assert {:error, refused} = removal(ctx, ref)

    assert {:error, ^refused} =
             Sanctum.Gate.call_external("entry", ctx, %{
               "action" => "delete",
               "reference" => ref,
               "shown" => %{"registrations" => [], "answers" => true}
             })

    assert Sanctum.Refusals.render(refused) =~ "comes with CYFR and cannot be deleted"
    assert {:ok, [%{name: "on-push"}]} = Arca.WebhookStorage.list_webhooks(actor)
  end

  defp removal(ctx, ref),
    do: Sanctum.Gate.call_external("entry", ctx, %{"action" => "removal", "reference" => ref})

  # A confirm takes only the registrations its card showed: one made
  # between the card and the confirm stays.
  test "a schedule, feed and webhook made after the card are not taken", %{ctx: ctx} do
    publish!(ctx, "first", "1.0.0")
    actor = Sanctum.Context.actor(ctx)
    ref = "r:local.first:1.0.0"
    card = shown(ctx, ref)
    assert card["registrations"] == []

    late = schedule!(ctx, "late", "r:local.first")
    feed = feed!(ctx, "first")
    hook!(ctx, "push", "r:local.first")

    assert {:ok, %{removed_with: []}} = delete(ctx, ref, card)
    assert {:error, :not_found} = Compendium.Registry.get(ctx, "first", "1.0.0", "local", "r")

    for row <- [late, feed],
        do: assert({:ok, %{status: "active"}} = Arca.CronSchedule.get(actor, row.id))

    assert {:ok, [%{name: "push"}]} = Arca.WebhookStorage.list_webhooks(actor)
  end

  # An id the card could not have shown (another component's
  # registration, or another athanor's) takes nothing.
  test "ids of another component's or another athanor's registrations take nothing",
       %{ctx: ctx} do
    publish!(ctx, "first", "1.0.0")
    publish!(ctx, "second", "1.0.0")
    actor = Sanctum.Context.actor(ctx)
    {other, person} = Sanctum.TestContext.person!(ctx, %{id: "elsewhere-cascade"})
    home = Sanctum.Test.People.athanor!(person)
    Sanctum.TestContext.ready!(home.id)
    other = %{other | athanor_id: home.id}
    publish!(other, "first", "1.0.0")

    mine = schedule!(ctx, "mine", "r:local.first")
    unrelated = schedule!(ctx, "unrelated", "r:local.second")
    foreign = schedule!(other, "theirs", "r:local.first")
    ref = "r:local.first:1.0.0"

    card = %{
      "registrations" => [mine.id, unrelated.id, foreign.id],
      "answers" => true
    }

    assert {:ok, %{removed_with: [%{kind: "schedule", name: "mine"}]}} = delete(ctx, ref, card)
    assert {:ok, %{status: "deleted"}} = Arca.CronSchedule.get(actor, mine.id)
    assert {:ok, %{status: "active"}} = Arca.CronSchedule.get(actor, unrelated.id)

    assert {:ok, %{status: "active"}} =
             Arca.CronSchedule.get(Sanctum.Context.actor(other), foreign.id)
  end

  # The registration shown is the one removed, whatever its name by the
  # write, and the answer names it as the write found it.
  test "a shown schedule renamed while the uninstall runs is removed by its new name",
       %{ctx: ctx} do
    publish!(ctx, "first", "1.0.0")
    row = schedule!(ctx, "before", "r:local.first")
    ref = "r:local.first:1.0.0"
    card = shown(ctx, ref)
    assert card["registrations"] == [row.id]

    {late, worker} = held_at_first_read("cron_schedules", fn -> delete(ctx, ref, card) end)

    assert {:ok, _} =
             Opus.Schedules.Provider.handle("schedule", ctx, %{
               "action" => "update",
               "schedule_id" => row.id,
               "definition" => definition!(ctx, row.id),
               "name" => "after"
             })

    send(worker, :continue)
    assert {:ok, %{removed_with: said}} = Task.await(late, 10_000)
    {:ok, now} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), row.id)

    assert {now.name, now.status, said} ==
             {"after", "deleted", [%{kind: "schedule", name: "after"}]}
  end

  # The webhooks are read once: one aimed at the component after that
  # read stays on, and the answer names what the write turned off.
  test "a webhook moved onto the component after the uninstall read them is neither taken nor said",
       %{ctx: ctx} do
    publish!(ctx, "first", "1.0.0")
    publish!(ctx, "second", "1.0.0")
    actor = Sanctum.Context.actor(ctx)
    hook!(ctx, "late", "r:local.second")
    card = shown(ctx, "r:local.first:1.0.0")

    {moving, writer} =
      held_at_first_read(~s(FROM "entries"), fn ->
        Sanctum.Webhook.update(ctx, "late", %{target_ref: "r:local.first:1.0.0"})
      end)

    {deletion, worker} =
      held_at_first_read("webhooks", fn -> delete(ctx, "r:local.first:1.0.0", card) end)

    # The entry stays until what goes with it is gone.
    assert {:ok, _} = Compendium.Registry.get(ctx, "first", "1.0.0", "local", "r")
    send(writer, :continue)
    assert {:ok, %{target_ref: "r:local.first:1.0.0"}} = Task.await(moving, 10_000)
    send(worker, :continue)
    assert {:ok, %{removed_with: said}} = Task.await(deletion, 10_000)
    assert {:ok, [%{name: "late"}]} = Arca.WebhookStorage.list_webhooks(actor)
    assert said == []
    assert {:error, :not_found} = Compendium.Registry.get(ctx, "first", "1.0.0", "local", "r")
  end

  # `fun` in a task, held at its `nth` read of `table` until the case
  # sends `:continue` to the answered worker; another held task's reads
  # are its own.
  defp held_at_first_read(table, nth \\ 1, fun) do
    parent = self()
    handler = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measured, meta, _config ->
          seen = Process.get(:held_reads)

          if seen && Process.get(:holding_handler) == handler &&
               String.starts_with?(meta.query, "SELECT") &&
               String.contains?(meta.query, table) do
            Process.put(:held_reads, seen + 1)

            if seen + 1 == nth do
              Process.delete(:held_reads)
              send(parent, {:held, self()})

              receive do
                :continue -> :ok
              after
                10_000 -> raise "the held read was never released"
              end
            end
          end
        end,
        nil
      )

    task =
      Task.async(fn ->
        Process.put(:holding_handler, handler)
        Process.put(:held_reads, 0)
        fun.()
      end)

    assert_receive {:held, worker}, 5_000
    {task, worker}
  end

  defp schedule!(ctx, name, reference, set_by \\ "person") do
    {:ok, row} =
      Arca.CronSchedule.create(Sanctum.Context.actor(ctx), %{
        user_id: ctx.user_id,
        set_by: set_by,
        athanor_id: ctx.athanor_id,
        name: name,
        cron_expression: "0 3 * * *",
        reference: reference,
        resolved_reference: reference <> ":1.0.0",
        next_run_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
        cap: 0
      })

    row
  end

  # The definition the schedule `id` holds now, as a caller reads it
  # (`schedule.get` answers it) before it updates.
  defp definition!(ctx, id) do
    {:ok, row} = Arca.CronSchedule.get(Sanctum.Context.actor(ctx), id)
    Arca.CronSchedule.definition(row)
  end
end
