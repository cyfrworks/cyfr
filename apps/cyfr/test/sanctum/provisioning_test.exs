# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ProvisioningTest do
  @moduledoc """
  Provisioning turns an athanor row into a working athanor: the bundle
  copied in and registered, the closure pulled, a baseline consent minted
  per executable local reagent — idempotent, loud on failure, retried.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Arca.ProvisioningClaims, as: Claims
  alias Compendium.Provisioning, as: Filler
  alias Cyfr.Test.Fill
  alias Sanctum.Provisioning
  alias Sanctum.Tenancy.{Athanors, Users}
  alias Sanctum.ProvisioningTest.ListingFails

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # Another attempt — another boot's — holding the athanor's claim.
  defp held_elsewhere!(athanor_id, entry_kind \\ "first_need") do
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor_id}
    {:ok, claim} = Claims.claim(actor, "boot_elsewhere/own_held", entry_kind, 60_000, :none)
    claim
  end

  # A claim another boot took where no claimant runs, as the attempt that
  # took it carries it: under no slot.
  defp claimed!(actor, owner) do
    {:ok, claim} = Claims.claim(actor, owner, "provision", 60_000, :none)
    Map.put(claim, :slot, :none)
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    # A folder no other case of this run has had: the shipped release
    # digest is cached by seed path for the node's life
    # (`Compendium.Provenance.shipped_release_digest/1`, a shipped version
    # being immutable), so a case writing other bytes at a path an earlier
    # case seeded would read that case's digest. A random draw repeats
    # across cases under some seeds (972117 gives two cases one folder).
    test_dir =
      Path.join(System.tmp_dir!(), "cyfr_provisioning_#{System.unique_integer([:positive])}")

    seed_dir = Path.join(test_dir, "seed")
    bundle_dir = Path.join(seed_dir, "entries")
    File.mkdir_p!(bundle_dir)
    # Provisioning also copies the Aqua template out of the seed tree.
    File.cp_r!(Path.expand("../../../../seed/aqua", __DIR__), Path.join(seed_dir, "aqua"))
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_dir})
    Prima.Test.Env.put_app_env(:arca, :seed_path, seed_dir)

    # The registry is unreachable in this suite: a bundle that needs a pull
    # cannot be provisioned, which is the failure path under test.
    prev_registry = Application.get_env(:cyfr, :registry_url)
    Application.put_env(:cyfr, :registry_url, "127.0.0.1:19")

    on_exit(fn ->
      if prev_registry,
        do: Application.put_env(:cyfr, :registry_url, prev_registry),
        else: Application.delete_env(:cyfr, :registry_url)

      File.rm_rf!(test_dir)
    end)

    # A fill a case starts runs in the background under the paths above: it
    # stops before they are put back.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, bundle_dir: bundle_dir}
  end

  # A bundled reagent with no published dependencies.
  defp write_bundle!(bundle_dir, opts \\ []) do
    src = Path.join([bundle_dir, "local", "r", "foo", "1.0.0"])
    Cyfr.Test.Guests.lay!(src, :reagent)

    manifest =
      %{
        "name" => "foo",
        "version" => "1.0.0",
        "caps" => %{"egress" => %{"domains" => []}}
      }
      |> maybe_deps(Keyword.get(opts, :deps))
      |> maybe_needs(Keyword.get(opts, :needs))

    File.write!(Path.join(src, "cyfr-manifest.json"), Jason.encode!(manifest))
    :ok
  end

  defp maybe_deps(manifest, nil), do: manifest
  defp maybe_deps(manifest, deps), do: Map.put(manifest, "dependencies", %{"static" => deps})

  defp maybe_needs(manifest, nil), do: manifest

  # The reagent's egress names the hosts its needs call.
  defp maybe_needs(manifest, needs) do
    hosts = needs |> Map.values() |> Enum.flat_map(& &1["hosts"]) |> Enum.uniq()

    manifest
    |> Map.put("needs", needs)
    |> put_in(["caps", "egress", "domains"], hosts)
  end

  defp person(n) do
    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|prov-#{n}",
        provider: "github",
        email: "prov#{n}@example.com",
        verified: true,
        name: "Prov #{n}"
      })

    user
  end

  test "an unfilled athanor is filled at first need: seeded, registered, consented, marked",
       %{bundle_dir: bundle_dir} do
    write_bundle!(bundle_dir)
    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|creator-#{n}"}

    # The mint is a row naming its person — no registry round trip.
    athanor = unfilled!(ctx.user_id, "Provisioned #{n}")
    refute athanor.provisioned_at
    assert athanor.owner_user_id == ctx.user_id

    in_athanor = %{ctx | athanor_id: athanor.id}

    assert {:ok, :ready} =
             Fill.settled!(athanor.id, fn -> Provisioning.start_provisioning(in_athanor) end)

    {:ok, athanor} = Athanors.get(instance(), athanor.id)
    assert athanor.provisioned_at

    {:ok, [row]} =
      Arca.EntryStorage.list_entries(Sanctum.Context.actor(in_athanor), publisher: "local")

    assert row.name == "foo"

    {:ok, [profile]} =
      Arca.ProfileStorage.list_for_source(
        Arca.Test.Actor.in_athanor(athanor.id),
        "r:local.foo"
      )

    assert profile.kind == "owner"

    # the mint is attributed to the athanor's person
    {:ok, consent, _refs} =
      Arca.ConsentStorage.get_head(Arca.Test.Actor.in_athanor(athanor.id), profile.id)

    assert consent.granted_by == ctx.user_id

    # provisioning again is a no-op
    assert {:ok, %{provisioned_at: at}} = Provisioning.provision(instance(), athanor, in_athanor)
    assert at == athanor.provisioned_at
  end

  # An unfilled athanor of `user_id`'s own: the row naming its owner, as an
  # admission's mint leaves it, under a slug derived from `name`.
  defp unfilled!(user_id, name) do
    {:ok, slugs} = Athanors.person_slugs(nil, name)

    {:ok, athanor} =
      Athanors.create_personal(
        instance(),
        %{name: name, owner_user_id: user_id, created_by: user_id},
        slugs
      )

    athanor
  end

  # A person with no athanor yet, as an admission holds them before its
  # mint of their own (`Provisioning.mint_personal/2`).
  defp unhoused(n) do
    now = DateTime.utc_now()

    {:ok, %{id: user_id}} =
      Arca.Test.People.mint(
        Prima.Actor.system(instance()),
        %{
          id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
          email: "prov#{n}@example.com",
          email_verified: true,
          display_name: "Prov #{n}",
          first_seen_at: now,
          last_seen_at: now,
          created_at: now,
          updated_at: now
        }
      )

    {:ok, user} = Users.get(instance(), user_id)
    user
  end

  test "a person's own athanor is minted once, under their namespace when it is free, and found by its owner",
       %{bundle_dir: bundle_dir} do
    write_bundle!(bundle_dir)
    n = System.unique_integer([:positive])
    {:ok, user} = Users.set_namespace(instance(), unhoused(n), "prov#{n}")

    assert {:ok, personal} = Provisioning.mint_personal(instance(), user)
    assert personal.slug == "prov#{n}"
    assert personal.owner_user_id == user.id
    assert personal.name == "Prov #{n}"
    assert {:ok, %{id: pid}} = Athanors.get_by_owner(instance(), user.id)
    assert pid == personal.id

    # The mint fills nothing; the sign-in after it asks for the fill.
    assert {:ok, %{provisioned_at: nil}} = Athanors.get(instance(), personal.id)

    assert {:ok, :ready} =
             Fill.settled!(personal.id, fn -> Provisioning.after_sign_in(instance(), user.id) end)

    assert {:ok, %{provisioned_at: %DateTime{}}} = Athanors.get(instance(), personal.id)

    # A person holds one: a second mint is refused, and a sign-in mints none.
    assert {:error, _} = Provisioning.mint_personal(instance(), user)
    assert :ok = Provisioning.after_sign_in(instance(), user.id)
    assert {:ok, %{id: ^pid}} = Athanors.get_by_owner(instance(), user.id)
  end

  test "a person without a namespace is minted one under a slug of their own", %{
    bundle_dir: bundle_dir
  } do
    write_bundle!(bundle_dir)
    n = System.unique_integer([:positive])
    user = unhoused(n)

    assert {:ok, personal} = Provisioning.mint_personal(instance(), user)
    assert personal.slug == "prov-#{n}"
    assert personal.owner_user_id == user.id
    assert {:ok, %{id: pid}} = Athanors.get_by_owner(instance(), user.id)
    assert pid == personal.id

    # A namespace recorded later is a credential, not a new address.
    {:ok, user} = Users.set_namespace(instance(), user, "late#{n}")
    assert :ok = Provisioning.after_sign_in(instance(), user.id)
    assert {:ok, %{id: same, slug: slug}} = Athanors.get_by_owner(instance(), user.id)
    assert same == personal.id
    assert slug == "prov-#{n}"
  end

  test "a namespace another person's athanor already holds is not a refusal, just not the address",
       %{bundle_dir: bundle_dir} do
    write_bundle!(bundle_dir)
    n = System.unique_integer([:positive])
    assert {:ok, %{slug: taken}} = Provisioning.mint_personal(instance(), unhoused(n))
    assert taken == "prov-#{n}"

    # The second person's namespace is the first person's address here.
    {:ok, second} = Users.set_namespace(instance(), unhoused(n + 1), "prov-#{n}")
    assert {:ok, other} = Provisioning.mint_personal(instance(), second)
    assert other.owner_user_id == second.id
    assert other.slug == "prov-#{n + 1}"
  end

  test "a fill lays every folder of the tree, and a boot sync lays a missing one again", %{
    bundle_dir: bundle_dir
  } do
    write_bundle!(bundle_dir)
    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|roots-#{n}"}

    athanor = unfilled!(ctx.user_id, "Roots #{n}")
    in_athanor = %{ctx | athanor_id: athanor.id}

    assert {:ok, :ready} =
             Fill.settled!(athanor.id, fn -> Provisioning.start_provisioning(in_athanor) end)

    {:ok, entries} = Arca.list_typed(Sanctum.Context.actor(in_athanor), [])

    assert Enum.sort(entries) ==
             Enum.sort(for root <- Arca.Storage.tenant_roots(), do: {root, :dir})

    :ok = Arca.delete_tree(Sanctum.Context.actor(in_athanor), ["notes"])
    assert :ok = Filler.sync_seeds(instance())
    assert {:ok, [_ | _] = healed} = Arca.list_typed(Sanctum.Context.actor(in_athanor), [])
    assert {"notes", :dir} in healed
  end

  test "sync_seeds leaves the athanor's copies alone; what a release adds is pulled, not pushed",
       %{bundle_dir: bundle_dir} do
    write_bundle!(bundle_dir)
    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|sync-#{n}"}

    athanor = unfilled!(ctx.user_id, "Sync #{n}")
    in_athanor = %{ctx | athanor_id: athanor.id}
    {:ok, _filled} = Provisioning.provision(instance(), athanor, in_athanor)

    # The athanor's person edited their copy of foo.
    version_dir = ["entries", "local", "r", "foo", "1.0.0"]
    :ok = Arca.put(Sanctum.Context.actor(in_athanor), version_dir ++ ["scratch.txt"], "x")
    assert {:ok, true} = Arca.Overlay.edited?(Sanctum.Context.actor(in_athanor), version_dir)

    # The next release ships a second bundled reagent.
    src = Path.join([bundle_dir, "local", "r", "fresh", "1.0.0"])
    Cyfr.Test.Guests.lay!(src, :reagent)

    File.write!(
      Path.join(src, "cyfr-manifest.json"),
      Jason.encode!(%{
        "name" => "fresh",
        "version" => "1.0.0",
        "caps" => %{"egress" => %{"domains" => []}}
      })
    )

    assert :ok = Filler.sync_seeds(instance())

    # The edit survives the release, and the new reagent is only offered.
    assert Arca.Overlay.unit_status(Sanctum.Context.actor(in_athanor), version_dir) ==
             {:ok, :shipped}

    assert {:ok, "x"} =
             Arca.get(Sanctum.Context.actor(in_athanor), version_dir ++ ["scratch.txt"])

    fresh_dir = ["entries", "local", "r", "fresh", "1.0.0"]

    assert Arca.Overlay.unit_status(Sanctum.Context.actor(in_athanor), fresh_dir) ==
             {:ok, :available}

    {:ok, rows} =
      Arca.EntryStorage.list_entries(Sanctum.Context.actor(in_athanor),
        publisher: "local",
        limit: :none
      )

    refute Enum.any?(rows, &(&1.name == "fresh"))

    # Pulling it gives the athanor a row AND a baseline profile — invocable
    # without a human walking the consent sheet.
    assert {:ok, %{entry_ref: "r:local.fresh:1.0.0"}} =
             Filler.install_shipped(in_athanor, "r:local.fresh")

    assert Arca.Overlay.unit_status(Sanctum.Context.actor(in_athanor), fresh_dir) ==
             {:ok, :shipped}

    {:ok, rows} =
      Arca.EntryStorage.list_entries(Sanctum.Context.actor(in_athanor),
        publisher: "local",
        limit: :none
      )

    assert Enum.any?(rows, &(&1.name == "fresh"))

    {:ok, [profile]} =
      Arca.ProfileStorage.list_for_source(
        Arca.Test.Actor.in_athanor(athanor.id),
        "r:local.fresh"
      )

    assert profile.kind == "owner"
  end

  test "a boot's seed sync passes over a stored canvas that names controls, which no longer " <>
         "reads, and provisions the rest",
       %{bundle_dir: bundle_dir} do
    import Ecto.Query, only: [from: 2]

    canvas = shipped_canvas!(bundle_dir)
    write_bundle!(bundle_dir)

    ship! = fn name ->
      src = Path.join([bundle_dir, "local", "r", name, "1.0.0"])
      Cyfr.Test.Guests.lay!(src, :reagent)

      manifest =
        Jason.encode!(%{
          "name" => name,
          "version" => "1.0.0",
          "caps" => %{"egress" => %{"domains" => []}}
        })

      File.write!(Path.join(src, "cyfr-manifest.json"), manifest)
      manifest
    end

    ship!.("baz")

    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|controls-#{n}"}

    athanor = unfilled!(ctx.user_id, "Controls #{n}")
    in_athanor = %{ctx | athanor_id: athanor.id}
    actor = Sanctum.Context.actor(in_athanor)
    {:ok, _filled} = Provisioning.provision(instance(), athanor, in_athanor)

    # The athanor's copy of the canvas declares controls, as every version
    # before 0.10.0 did (0.9.6's own), and so does its row, as the release
    # that registered it left it.
    "t:local.canvas:" <> version = canvas
    manifest_path = ["entries", "local", "t", "canvas", version, "cyfr-manifest.json"]
    {:ok, stored} = Arca.get(actor, manifest_path)

    controls = [
      %{
        "id" => "pause-schedule",
        "label" => "Pause",
        "operation" => "schedule.pause",
        "pick" => %{
          "stream" => "schedules.changes",
          "field" => "/schedule_id",
          "arg" => "schedule_id"
        }
      }
    ]

    old =
      stored
      |> Jason.decode!()
      |> put_in(["tincture", "canvas", "controls"], controls)
      |> Jason.encode!()

    :ok = Arca.put(actor, manifest_path, old)
    entry = &from(e in Arca.Schemas.Entry, where: e.athanor_id == ^athanor.id and e.name == ^&1)
    {1, _} = Arca.Repo.update_all(entry.("canvas"), set: [manifest: old])

    assert Compendium.tincture_declaration(Jason.decode!(old)) ==
             {:error, {:invalid_tincture, "tincture.canvas declares unknown key(s): controls"}}

    # Work only the sync's later stages do: foo's baseline consent
    # revoked by a removal, for the mint; a row naming bar, which the seed ships and the athanor
    # does not hold, as a lost copy leaves it, for the heal; baz's row gone
    # while its copy stays, for the scan.
    profiles = fn ref ->
      {:ok, profiles} =
        Arca.ProfileStorage.list_for_source(Arca.Test.Actor.in_athanor(athanor.id), ref)

      profiles
    end

    [%{kind: "owner"}] = profiles.("r:local.foo")
    {:ok, [_revoked]} = Arca.ProfileStorage.revoke_for_source(actor, "r:local.foo")
    assert profiles.("r:local.foo") == []

    bar_manifest = ship!.("bar")
    bar = ["entries", "local", "r", "bar", "1.0.0"]
    assert Arca.Overlay.unit_status(actor, bar) == {:ok, :available}
    {:ok, rows} = Arca.EntryStorage.list_entries(actor, limit: :none)

    {:ok, _} =
      Arca.EntryStorage.put_entry(
        actor,
        rows
        |> Enum.find(&(&1.name == "foo"))
        |> Map.take(~w(version kind tags digest release_digest size exports publisher source
                       inserted_at updated_at)a)
        |> Map.merge(%{id: "ent_bar_#{n}", name: "bar", manifest: bar_manifest})
      )

    {1, _} = Arca.Repo.delete_all(entry.("baz"))

    for _boot <- 1..2 do
      {synced, log} = with_log(fn -> Filler.sync_seeds(instance()) end)
      assert synced == :ok
      assert log =~ "tincture.canvas declares unknown key(s): controls"
    end

    assert Enum.count(profiles.("r:local.foo"), &(&1.kind == "owner")) == 1
    assert Arca.Overlay.unit_status(actor, bar) == {:ok, :shipped}
    assert {:ok, _manifest} = Arca.get(actor, bar ++ ["cyfr-manifest.json"])
    {:ok, rows} = Arca.EntryStorage.list_entries(actor, limit: :none)
    assert Enum.any?(rows, &(&1.name == "baz"))
    assert [%{kind: "owner"}] = profiles.("r:local.baz")

    # Nothing reads the old key, and nothing rewrites the person's copy,
    # its row or its grant.
    assert {:ok, ^old} = Arca.get(actor, manifest_path)
    assert [%{manifest: ^old}] = Enum.filter(rows, &(&1.kind == "t"))
    assert {:ok, _grant} = Sanctum.Consent.TinctureGrant.fetch(in_athanor, canvas)
  end

  test "installing a shipped entry twice succeeds: its consent is already minted",
       %{bundle_dir: bundle_dir} do
    write_bundle!(bundle_dir)
    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|twice-#{n}"}
    athanor = unfilled!(ctx.user_id, "Twice #{n}")
    in_athanor = %{ctx | athanor_id: athanor.id}
    {:ok, _filled} = Provisioning.provision(instance(), athanor, in_athanor)

    assert {:ok, %{entry_ref: ref}} =
             Filler.install_shipped(in_athanor, "r:local.foo")

    # The walk skips it as `:already_bootstrapped` the second time. That is
    # not this install failing — the consent it asked for is there.
    assert {:ok, %{entry_ref: ^ref}} =
             Filler.install_shipped(in_athanor, "r:local.foo")
  end

  # A grant the person revoked is theirs: no walk mints over it, on any
  # path that mints, until the person consents again. A grant a removal
  # revoked is not theirs, and the entry installed again is granted.
  describe "a grant its person revoked" do
    @foo "r:local.foo"

    defp provisioned!(bundle_dir, tag) do
      write_bundle!(bundle_dir)
      n = System.unique_integer([:positive])
      ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|#{tag}-#{n}"}
      athanor = unfilled!(ctx.user_id, "#{tag} #{n}")
      in_athanor = %{ctx | athanor_id: athanor.id}
      {:ok, _filled} = Provisioning.provision(instance(), athanor, in_athanor)
      in_athanor
    end

    # The person's revoke of the profile labelled `label`, as
    # `profile.revoke` takes it from them.
    defp person_revokes!(ctx, source_ref, label \\ "default") do
      {:ok, profiles} = Sanctum.Consent.profiles(ctx, source_ref)
      %{id: id} = Enum.find(profiles, &(&1.label == label))
      revoke_by_id!(ctx, id)
      id
    end

    defp revoke_by_id!(ctx, id) do
      {:ok, %{status: "revoked"}} =
        Sanctum.Provider.handle("profile", ctx, %{"action" => "revoke", "profile_id" => id})
    end

    # The person's own grant of foo under `label`, through the consent walk.
    defp person_grants!(ctx, label) do
      {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: @foo, label: label})
      decisions = %{ref: @foo, label: label}
      {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

      {:ok, _committed} =
        Sanctum.Consent.Commit.commit(ctx, %{
          decisions: decisions,
          plan_token: plan.plan_token,
          proof: preview.proof,
          commit_digest: preview.commit_digest,
          expected_consent_revision: plan.expected_consent_revision
        })
    end

    # Every version of foo gone from the athanor's tree, as a reset of the
    # tree takes them (a person cannot delete what ships), and the registry
    # reconciled: the name's last row is removed and its cascade runs.
    defp removed!(ctx) do
      :ok =
        Arca.Overlay.with_internal_writes(fn ->
          Arca.delete_tree(Sanctum.Context.actor(ctx), ["entries", "local", "r", "foo"])
        end)

      :ok = Compendium.ProjectionReconciler.await(ctx, "entries")
      assert {:ok, []} = Sanctum.Consent.profiles(ctx, @foo)
    end

    defp ship_foo!(bundle_dir, version) do
      src = Path.join([bundle_dir, "local", "r", "foo", version])
      Cyfr.Test.Guests.lay!(src, :reagent)

      File.write!(
        Path.join(src, "cyfr-manifest.json"),
        Jason.encode!(%{
          "name" => "foo",
          "version" => version,
          "caps" => %{"egress" => %{"domains" => []}}
        })
      )
    end

    # The person's no stands: nothing mints a default of foo again
    # (`Arca.ConsentStorage.revoked_by_person?/2`, the walk's question).
    defp stays_unminted!(ctx), do: assert({:ok, []} = Sanctum.Consent.profiles(ctx, @foo))

    # And the person is told it was revoked: the grant that ended last was
    # theirs to revoke (`Sanctum.Consent.ungranted/2`).
    defp stays_revoked!(ctx) do
      stays_unminted!(ctx)
      assert {:ok, :revoked} = Sanctum.Consent.ungranted(ctx, @foo)
    end

    # Unminted all the same, but the grant that ended last was the
    # removal's: the person is told it is not granted, never that they
    # revoked it.
    defp stays_unminted_removed!(ctx) do
      stays_unminted!(ctx)
      assert {:ok, :no_grant} = Sanctum.Consent.ungranted(ctx, @foo)
    end

    test "is not minted again by an update", %{bundle_dir: bundle_dir} do
      ctx = provisioned!(bundle_dir, "update")
      person_revokes!(ctx, @foo)
      ship_foo!(bundle_dir, "1.1.0")

      assert {:ok, %{entry_ref: "r:local.foo:1.1.0"}} =
               Filler.install_shipped(ctx, "r:local.foo:1.1.0")

      stays_revoked!(ctx)
    end

    test "is not minted again by the boot's seed sync", %{bundle_dir: bundle_dir} do
      ctx = provisioned!(bundle_dir, "sync")
      person_revokes!(ctx, @foo)

      assert :ok = Filler.sync_seeds(instance())

      stays_revoked!(ctx)
    end

    test "is not minted again by a fill tried again", %{bundle_dir: bundle_dir} do
      # foo is minted by the fill's local half; bar's closure cannot be
      # pulled, so the fill fails and is tried again.
      write_bundle!(bundle_dir)
      bar = Path.join([bundle_dir, "local", "r", "bar", "1.0.0"])
      Cyfr.Test.Guests.lay!(bar, :reagent)

      File.write!(
        Path.join(bar, "cyfr-manifest.json"),
        Jason.encode!(%{
          "name" => "bar",
          "version" => "1.0.0",
          "caps" => %{"egress" => %{"domains" => []}},
          "dependencies" => %{"static" => ["r:someone.elsewhere"]}
        })
      )

      n = System.unique_integer([:positive])
      ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|refill-#{n}"}
      athanor = unfilled!(ctx.user_id, "Refill #{n}")
      ctx = %{ctx | athanor_id: athanor.id}

      assert {:error, {:provisioning_failed, :closure, _}} =
               Provisioning.provision(instance(), athanor, ctx)

      person_revokes!(ctx, @foo)
      {:ok, athanor} = Athanors.get(instance(), athanor.id)

      assert {:error, {:provisioning_failed, :closure, _}} =
               Provisioning.provision(instance(), athanor, ctx)

      stays_revoked!(ctx)
    end

    test "stays revoked when the entry is removed and installed again",
         %{bundle_dir: bundle_dir} do
      ctx = provisioned!(bundle_dir, "revoked-removed")
      person_revokes!(ctx, @foo)
      removed!(ctx)

      assert {:ok, _} = Filler.install_shipped(ctx, @foo)

      stays_revoked!(ctx)
    end

    test "stays unminted when another label's grant stood and the entry is removed and " <>
           "installed again, told as the removal's",
         %{bundle_dir: bundle_dir} do
      ctx = provisioned!(bundle_dir, "revoked-work")
      person_grants!(ctx, "work")
      person_revokes!(ctx, @foo)
      removed!(ctx)

      assert {:ok, _} = Filler.install_shipped(ctx, @foo)

      stays_unminted_removed!(ctx)
    end

    # The person revoking again the grant they already revoked ends no
    # grant: the grant that ended last is still the removal's, so it is
    # told as not granted, and the person's old no still keeps it unminted.
    test "stays unminted once its person revoked a default, though a newer default was " <>
           "granted and removed, and the person revoked the older one again",
         %{bundle_dir: bundle_dir} do
      ctx = provisioned!(bundle_dir, "regranted")
      older = person_revokes!(ctx, @foo)
      person_grants!(ctx, "default")
      removed!(ctx)
      revoke_by_id!(ctx, older)

      assert {:ok, _} = Filler.install_shipped(ctx, @foo)

      stays_unminted_removed!(ctx)
    end

    # The person's no stands over every removal and install that follow:
    # nothing mints it again, and it is granted by the person's own consent
    # on the same path as before. What the entry says is the present
    # absence's cause: the grant that ended last was the removal's, so it
    # waits as one not granted, never as one the person revoked.
    test "stays unminted after its person consented again and the entry was removed and " <>
           "installed again, until the person consents again",
         %{bundle_dir: bundle_dir} do
      ctx = provisioned!(bundle_dir, "consented-again")
      person_revokes!(ctx, @foo)
      person_grants!(ctx, "default")
      assert {:ok, [%{label: "default", status: :active}]} = Sanctum.Consent.profiles(ctx, @foo)
      removed!(ctx)

      assert {:ok, _} = Filler.install_shipped(ctx, @foo)

      stays_unminted_removed!(ctx)

      assert {:ok, %{consent: %{head_state: "missing"}}} =
               Compendium.Entry.setup_plan(ctx, @foo)

      person_grants!(ctx, "default")
      assert {:ok, [%{label: "default", status: :active}]} = Sanctum.Consent.profiles(ctx, @foo)
    end

    test "a removal's revocation is not the person's, and an install grants it again",
         %{bundle_dir: bundle_dir} do
      ctx = provisioned!(bundle_dir, "removed")
      removed!(ctx)
      assert {:ok, :no_grant} = Sanctum.Consent.ungranted(ctx, @foo)

      assert {:ok, _} = Filler.install_shipped(ctx, @foo)

      assert {:ok, [%{kind: :owner, status: :active}]} = Sanctum.Consent.profiles(ctx, @foo)
    end
  end

  # A consent walk that cannot list the athanor's entries refuses
  # (`Sanctum.Consent.Bootstrap.run/2`), and each walk's caller says so: a
  # fill is recorded failed at bootstrap whichever walk refused, and an
  # install is refused. The athanor is then filled, or the entry
  # installed, once the listing answers.
  describe "a consent walk whose entry listing fails" do
    setup do
      start_supervised!(%{
        id: ListingFails,
        start:
          {Agent, :start_link,
           [fn -> %{walks: 0, fail_at: nil, away: false} end, [name: ListingFails]]}
      })

      real = Sanctum.Consent.Entries.impl!()
      on_exit(fn -> Sanctum.Consent.Entries.install!(real) end)
      Sanctum.Consent.Entries.install!(ListingFails)
      :ok
    end

    # A fill whose `fail_at`th walk could not list the entries: recorded
    # failed at bootstrap, not ready, with `minted_before` the reagent's
    # consent as the walks before it left it; the next fill makes it ready
    # with the consent minted.
    defp fill_failed!(fail_at, bundle_dir, minted_before) do
      write_bundle!(bundle_dir)
      n = System.unique_integer([:positive])
      ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|listing-#{n}"}
      athanor = unfilled!(ctx.user_id, "Listing #{n}")
      in_athanor = %{ctx | athanor_id: athanor.id}
      ListingFails.fail_at(fail_at)

      {settled, _log} =
        with_log(fn ->
          Fill.settled!(athanor.id, fn -> Provisioning.start_provisioning(in_athanor) end)
        end)

      ListingFails.back!()
      assert settled == {:ok, :failed}
      assert ListingFails.walks() == fail_at
      {:ok, failed} = Athanors.get(instance(), athanor.id)
      refute failed.provisioned_at

      assert Map.delete(Athanors.provisioning_failure(failed), :at) ==
               %{step: "bootstrap", detail: inspect({:entry_facts, :database_error})}

      assert {:ok, profiles} =
               Arca.ProfileStorage.list_for_source(
                 Arca.Test.Actor.in_athanor(athanor.id),
                 "r:local.foo"
               )

      assert length(profiles) == if(minted_before, do: 1, else: 0)

      assert {:ok, %{provisioned_at: %DateTime{}}} =
               Provisioning.provision(instance(), failed, in_athanor)

      assert {:ok, [%{kind: "owner"}]} =
               Arca.ProfileStorage.list_for_source(
                 Arca.Test.Actor.in_athanor(athanor.id),
                 "r:local.foo"
               )
    end

    test "in the fill's first walk fails the fill at bootstrap", %{bundle_dir: bundle_dir} do
      fill_failed!(1, bundle_dir, false)
    end

    test "in the fill's second walk fails the fill at bootstrap, not settling it ready",
         %{bundle_dir: bundle_dir} do
      fill_failed!(2, bundle_dir, true)
    end

    # A boot's sync is a heal: the athanor stays as it was and the boot goes
    # on, and the log names the athanor whose walk could not list its
    # entries.
    test "in a boot's seed sync leaves the boot whole and names the athanor in the log",
         %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir)
      n = System.unique_integer([:positive])
      ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|sync-#{n}"}
      athanor = unfilled!(ctx.user_id, "Sync #{n}")
      in_athanor = %{ctx | athanor_id: athanor.id}
      {:ok, filled} = Provisioning.provision(instance(), athanor, in_athanor)
      ListingFails.fail_at(ListingFails.walks() + 1)

      {synced, log} = with_log(fn -> Filler.sync_seeds(instance()) end)

      ListingFails.back!()
      assert synced == :ok

      assert log =~
               "[Provisioning] #{athanor.id}: baseline consents not walked: " <>
                 "{:entry_facts, :database_error}; the next sync tries again"

      assert {:ok, %{provisioned_at: provisioned_at}} = Athanors.get(instance(), athanor.id)
      assert provisioned_at == filled.provisioned_at
    end

    test "in an install refuses it, and an install once the listing answers mints its consent",
         %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir)
      n = System.unique_integer([:positive])
      ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|install-#{n}"}
      athanor = unfilled!(ctx.user_id, "Install #{n}")
      in_athanor = %{ctx | athanor_id: athanor.id}
      {:ok, _filled} = Provisioning.provision(instance(), athanor, in_athanor)

      # A reagent the release ships after the fill, which the athanor lacks.
      bar = Path.join([bundle_dir, "local", "r", "bar", "1.0.0"])
      Cyfr.Test.Guests.lay!(bar, :reagent)

      File.write!(
        Path.join(bar, "cyfr-manifest.json"),
        Jason.encode!(%{"name" => "bar", "version" => "1.0.0", "caps" => %{}})
      )

      ListingFails.fail_at(ListingFails.walks() + 1)

      {refused, _log} = with_log(fn -> Filler.install_shipped(in_athanor, "r:local.bar") end)

      ListingFails.back!()
      assert refused == {:error, {:entry_facts, :database_error}}
      actor = Arca.Test.Actor.in_athanor(athanor.id)
      assert {:ok, []} = Arca.ProfileStorage.list_for_source(actor, "r:local.bar")

      assert {:ok, %{entry_ref: _}} = Filler.install_shipped(in_athanor, "r:local.bar")
      assert {:ok, [%{kind: "owner"}]} = Arca.ProfileStorage.list_for_source(actor, "r:local.bar")
    end
  end

  test "an install refuses at once while another filler holds the claim, rather than queueing",
       %{bundle_dir: bundle_dir} do
    write_bundle!(bundle_dir)
    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|busy-#{n}"}
    athanor = unfilled!(ctx.user_id, "Busy #{n}")
    in_athanor = %{ctx | athanor_id: athanor.id}
    {:ok, _filled} = Provisioning.provision(instance(), athanor, in_athanor)

    held = held_elsewhere!(athanor.id, "seed_sync")

    # A boot's sync waits 30s for a held athanor. This must answer well inside it.
    {elapsed_us, result} =
      :timer.tc(fn -> Filler.install_shipped(in_athanor, "r:local.foo") end)

    assert result == {:error, :provisioning_busy}
    assert elapsed_us < 5_000_000

    # The holder's claim is as it was, and once it lets go the install runs
    # — and gives the claim back with no verdict on readiness.
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}
    assert {:ok, %{outcome: nil, fence: fence}} = Claims.current(actor)
    assert fence == held.fence
    :ok = Claims.release(actor, held.owner, held.fence)

    assert {:ok, _} = Filler.install_shipped(in_athanor, "r:local.foo")

    assert {:ok, %{entry_kind: "install_shipped", outcome: "released"}} = Claims.current(actor)
  end

  test "with a registry that does not answer, an OPTIONAL dependency is left out and the athanor still provisions",
       %{bundle_dir: bundle_dir} do
    # The suite's registry host is a closed port: named, unreachable.
    write_bundle!(bundle_dir,
      deps: [%{"ref" => "r:someone.elsewhere", "optional" => true}]
    )

    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|creator-#{n}"}

    athanor = unfilled!(ctx.user_id, "Unreachable #{n}")
    in_athanor = %{ctx | athanor_id: athanor.id}

    assert {:ok, :ready} =
             Fill.settled!(athanor.id, fn -> Provisioning.start_provisioning(in_athanor) end)

    {:ok, athanor} = Athanors.get(instance(), athanor.id)
    assert athanor.provisioned_at
    refute Athanors.provisioning_failure(athanor)

    {:ok, [profile]} =
      Arca.ProfileStorage.list_for_source(
        Arca.Test.Actor.in_athanor(athanor.id),
        "r:local.foo"
      )

    assert profile.kind == "owner"
  end

  test "a bundle whose closure cannot be pulled leaves the athanor unprovisioned, loudly, and retries",
       %{bundle_dir: bundle_dir} do
    write_bundle!(bundle_dir, deps: ["r:someone.elsewhere"])
    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|creator-#{n}"}

    parent = self()
    handler = "prov-test-#{n}"

    :telemetry.attach(
      handler,
      [:cyfr, :sanctum, :provisioning, :failed],
      fn _e, _m, meta, _c -> send(parent, {:failed, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    # The mint answers a bare row; the failure surfaces at first need.
    athanor = unfilled!(ctx.user_id, "Unpullable #{n}")
    in_athanor = %{ctx | athanor_id: athanor.id}

    assert {:ok, :failed} =
             Fill.settled!(athanor.id, fn -> Provisioning.start_provisioning(in_athanor) end)

    assert_receive {:failed, %{step: :closure, athanor_id: id}}
    assert id == athanor.id
    {:ok, athanor} = Athanors.get(instance(), athanor.id)
    assert athanor.provisioned_at == nil
    assert %{step: "closure"} = Athanors.provisioning_failure(athanor)

    # the seed itself landed; only the closure is missing, and a retry says so again
    {:ok, [_row]} =
      Arca.EntryStorage.list_entries(Sanctum.Context.actor(in_athanor), publisher: "local")

    assert {:error, {:provisioning_failed, :closure, _}} =
             Provisioning.provision(instance(), athanor, in_athanor)
  end

  # The shipped canvas, copied from the repository's seed into the
  # suite's: answers the reference of its newest version.
  defp shipped_canvas!(bundle_dir) do
    canvas = Path.join([bundle_dir, "local", "t", "canvas"])
    File.mkdir_p!(Path.dirname(canvas))
    File.cp_r!(Path.expand("../../../../seed/entries/local/t/canvas", __DIR__), canvas)
    "t:local.canvas:" <> Cyfr.Test.SeedBundle.local_unit!("t", "canvas").version
  end

  test "a sign-in mints the shipped canvas's grant in its own request, while the registry half " <>
         "still holds the claim and waits on a registry that never answers",
       %{bundle_dir: bundle_dir} do
    canvas = shipped_canvas!(bundle_dir)
    write_bundle!(bundle_dir, deps: ["r:someone.elsewhere"])

    # A registry that takes the connection and never answers, at both of
    # its endpoints: a pull dials the OCI one.
    {:ok, registry} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    on_exit(fn -> :gen_tcp.close(registry) end)
    {:ok, port} = :inet.port(registry)
    Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:#{port}")
    Prima.Test.Env.put_app_env(:cyfr, :oci_registry_url, "127.0.0.1:#{port}")

    # The whole fill is a task the sign-in does not await, stopped at the
    # test's end before the paths it fills under are put back. A fill the
    # sign-in waited on would wait here on the registry, bounded by the pull
    # budget, and the claim would be failed.
    Prima.Test.Env.put_app_env(:cyfr, :provisioning_required_pull_budget_ms, 10_000)
    Cyfr.Test.Sandbox.stop_work_on_exit()

    user = person(System.unique_integer([:positive]))
    athanor_id = Sanctum.Test.People.athanor!(user).id
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor_id}
    ctx = Provisioning.person_ctx(instance(), user.id, athanor_id)
    assert {:error, :ungranted} = Sanctum.Consent.TinctureGrant.fetch(ctx, canvas)

    assert :ok = Provisioning.after_sign_in(instance(), user.id)

    # Answered with the canvas's grant already minted, as the person's.
    assert {:ok, %{revision: 1, profile: %{id: profile_id}}} =
             Sanctum.Consent.TinctureGrant.fetch(ctx, canvas)

    assert {:ok, %{granted_via: "bootstrap", granted_by: granted_by}, _refs} =
             Arca.ConsentStorage.get_head(actor, profile_id)

    assert granted_by == user.id

    # The registry half has dialled the registry, and holds the claim
    # while it waits; the athanor is not filled.
    assert {:ok, waiting} = :gen_tcp.accept(registry, 30_000)
    on_exit(fn -> :gen_tcp.close(waiting) end)

    assert {:ok, %{entry_kind: "sign_in", outcome: nil} = claim} = Claims.current(actor)
    assert Claims.live?(instance(), claim)
    assert {:ok, %{provisioned_at: nil}} = Athanors.get(instance(), athanor_id)
  end

  test "a sign-in whose local half fails goes on, the failure on the row; the next sign-in " <>
         "runs the local half again and mints the shipped canvas's grant",
       %{bundle_dir: bundle_dir} do
    n = System.unique_integer([:positive])
    parent = self()
    handler = "prov-local-#{n}"

    :telemetry.attach(
      handler,
      [:cyfr, :sanctum, :provisioning, :failed],
      fn _e, _m, meta, _c -> send(parent, {:failed, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    # No bundle shipped: the local half stops where it copies the bundle in.
    user = person(n)
    athanor_id = Sanctum.Test.People.athanor!(user).id
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor_id}
    ctx = Provisioning.person_ctx(instance(), user.id, athanor_id)

    assert :ok = Provisioning.after_sign_in(instance(), user.id)

    {:ok, failed} = Athanors.get(instance(), athanor_id)
    refute failed.provisioned_at

    assert Map.delete(Athanors.provisioning_failure(failed), :at) ==
             %{step: "seed", detail: ":bundle_missing"}

    assert {:ok, %{entry_kind: "sign_in", outcome: "failed"}} = Claims.current(actor)

    # One failure, the local half's: a local half that failed starts no
    # whole fill after it.
    assert_receive {:failed, %{step: :seed, athanor_id: ^athanor_id}}
    refute_receive {:failed, _}, 100

    # The bundle shipped, the next sign-in runs the local half again at
    # once, with no backoff, and the shipped canvas opens under its grant.
    canvas = shipped_canvas!(bundle_dir)
    assert {:error, :ungranted} = Sanctum.Consent.TinctureGrant.fetch(ctx, canvas)

    assert {:ok, :ready} =
             Fill.settled!(athanor_id, fn -> Provisioning.after_sign_in(instance(), user.id) end)

    assert {:ok, %{revision: 1}} = Sanctum.Consent.TinctureGrant.fetch(ctx, canvas)

    {:ok, filled} = Athanors.get(instance(), athanor_id)
    assert %DateTime{} = filled.provisioned_at
    refute Athanors.provisioning_failure(filled)
  end

  test "two sign-ins to a new athanor at the same moment: one local half mints, the other " <>
         "finds the claim held and goes on, and one background fill makes the athanor ready",
       %{bundle_dir: bundle_dir} do
    canvas = shipped_canvas!(bundle_dir)
    write_bundle!(bundle_dir)

    user = person(System.unique_integer([:positive]))
    athanor_id = Sanctum.Test.People.athanor!(user).id
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor_id}
    ctx = Provisioning.person_ctx(instance(), user.id, athanor_id)
    test = self()

    # The first sign-in's local half is parked at its first commit, holding
    # the claim and having minted nothing, so the second sign-in comes in
    # beside it.
    at_first_commit!(athanor_id, fn ->
      send(test, {:parked, self()})

      receive do
        :go -> :ok
      end
    end)

    assert {:ok, :ready} =
             Fill.settled!(athanor_id, fn ->
               first = Task.async(fn -> Provisioning.after_sign_in(instance(), user.id) end)
               assert_receive {:parked, parked}, 30_000

               # The second sign-in finds the claim held: it answers, minting
               # nothing and starting nothing, while the first still holds it.
               assert :ok =
                        Fill.started!(fn -> Provisioning.after_sign_in(instance(), user.id) end)

               assert {:ok, %{entry_kind: "sign_in", fence: 1, outcome: nil} = held} =
                        Claims.current(actor)

               assert Claims.live?(instance(), held)
               assert {:error, :ungranted} = Sanctum.Consent.TinctureGrant.fetch(ctx, canvas)

               send(parked, :go)
               Task.await(first, 30_000)
             end)

    # The first local half minted the canvas's grant once, and one fill
    # after it took the claim and made the athanor ready: the local half's
    # claim and the fill's, and none for the second sign-in.
    assert {:ok, %{revision: 1}} = Sanctum.Consent.TinctureGrant.fetch(ctx, canvas)
    assert {:ok, %{entry_kind: "sign_in", fence: 2, outcome: "ready"}} = Claims.current(actor)
    assert {:ok, %{provisioned_at: %DateTime{}}} = Athanors.get(instance(), athanor_id)
  end

  # The whole shipped seed, where the other cases use reduced bundles: a
  # later seed one of whose entries declares an optional dependency the
  # seed does not ship holds the first walk back, and this goes red.
  test "with the real shipped seed, the shipped canvas is granted when the sign-in answers, " <>
         "before any background fill has walked",
       %{bundle_dir: bundle_dir} do
    File.cp_r!(Path.expand("../../../../seed/entries", __DIR__), bundle_dir)

    canvas =
      "t:local.canvas:" <> Cyfr.Test.SeedBundle.local_unit!("t", "canvas").version

    user = person(System.unique_integer([:positive]))
    athanor_id = Sanctum.Test.People.athanor!(user).id
    ctx = Provisioning.person_ctx(instance(), user.id, athanor_id)

    # The fill's supervisor is away for the sign-in, so no background fill
    # starts and what the sign-in answered with is its own local half's.
    supervisor = Process.whereis(Compendium.ProvisioningSupervisor)
    on_exit(fn -> registered!(Compendium.ProvisioningSupervisor, supervisor) end)
    Process.unregister(Compendium.ProvisioningSupervisor)

    {answer, log} =
      with_log(fn ->
        try do
          Provisioning.after_sign_in(instance(), user.id)
        after
          registered!(Compendium.ProvisioningSupervisor, supervisor)
        end
      end)

    assert answer == :ok
    assert log =~ "background provisioning not started"

    grant = Sanctum.Consent.TinctureGrant.fetch(ctx, canvas)

    assert match?({:ok, %{revision: 1}}, grant),
           "the shipped canvas is not granted when the sign-in answers (#{inspect(grant)}); " <>
             "shipped entries declaring an optional dependency the seed lacks: " <>
             inspect(optional_missing(ctx))

    assert {:ok, %{provisioned_at: nil}} = Athanors.get(instance(), athanor_id)
  end

  # Every installed entry that declares an optional dependency not
  # installed, with those dependencies.
  defp optional_missing(ctx) do
    {:ok, rows} = Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx), limit: :none)

    for row <- rows,
        {:ok, [_ | _] = refs} <- [Compendium.Pull.missing_deps(ctx, row, include: :optional)],
        do: {Prima.EntryRow.node_key(row), refs}
  end

  # `name` registered to `supervisor` again, unless something holds the
  # name already or the supervisor is gone.
  defp registered!(name, supervisor) do
    if Process.whereis(name) == nil and Process.alive?(supervisor),
      do: Process.register(supervisor, name)

    :ok
  end

  test "a first need never waits on the caller already filling the athanor" do
    # The fill is a task and the caller does not await it.
    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|creator-#{n}"}
    athanor = unfilled!(ctx.user_id, "Held #{n}")
    in_athanor = %{ctx | athanor_id: athanor.id}

    # Another caller is already filling this athanor — the shape of two
    # people opening a fresh one at once. A reader that finds the claim
    # held starts nothing, so no fill this test never awaits reaches the
    # database without the connection the test owns.
    held_elsewhere!(athanor.id)

    started = System.monotonic_time(:millisecond)
    assert :ok = Provisioning.start_provisioning(in_athanor)

    # Nothing waits: the fill is started, never awaited, so a page's mount
    # cannot be held open by whoever else is filling the athanor. Generous
    # for a loaded box, and still far below the lock's own 30 s.
    assert System.monotonic_time(:millisecond) - started < 5_000

    # Nothing was provisioned by this caller — the holder never let go.
    {:ok, athanor} = Athanors.get(instance(), athanor.id)
    refute athanor.provisioned_at
  end

  test "an install without a bundle cannot provision" do
    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|creator-#{n}"}

    athanor = unfilled!(ctx.user_id, "No bundle #{n}")

    assert {:ok, :failed} =
             Fill.settled!(athanor.id, fn ->
               Provisioning.start_provisioning(%{ctx | athanor_id: athanor.id})
             end)

    {:ok, athanor} = Athanors.get(instance(), athanor.id)
    assert athanor.provisioned_at == nil
    assert %{step: "seed"} = Athanors.provisioning_failure(athanor)

    assert {:error, {:provisioning_failed, :seed, :bundle_missing}} =
             Provisioning.provision(instance(), athanor, nil)
  end

  describe "the administrator's share at a person's first sign-in" do
    @foo "r:local.foo"
    @unanswered "#{@foo}: Shares is unavailable — retry shortly"

    # The bundled reagent's one need attaches an openai.com key, which a
    # shared key can meet.
    @needs %{
      "api_key" => %{
        "type" => "api_key:openai.com",
        "hosts" => ["api.openai.com"],
        "reason" => "to call the model",
        "fields" => ["OPENAI_API_KEY"],
        "attach" => %{"in" => "header", "name" => "Authorization", "template" => "Bearer {value}"}
      }
    }

    # The platform administrator's key for that need, shared with
    # everyone: `%{entry: _, share: _}`.
    defp share! do
      admin = Cyfr.Test.ShareFixtures.person!("Admin")
      {:ok, _admin} = Sanctum.TestContext.ensure_platform(admin.user.id)
      entry = Cyfr.Test.ShareFixtures.key!(admin)
      %{entry: entry, share: Arca.Test.Shares.share!(admin.actor, entry.id)}
    end

    defp away!(table),
      do: Arca.Repo.query!("ALTER TABLE #{table} RENAME TO #{table}_unavailable")

    defp back!(table),
      do: Arca.Repo.query!("ALTER TABLE #{table}_unavailable RENAME TO #{table}")

    # The reagent's head consent and its binding rows, as stored.
    defp foo_head(athanor_id) do
      actor = Arca.Test.Actor.in_athanor(athanor_id)
      {:ok, [profile]} = Arca.ProfileStorage.list_for_source(actor, @foo)
      {:ok, head, refs} = Arca.ConsentStorage.get_head(actor, profile.id)
      {head, refs}
    end

    # The first mint is the only one that binds the share: a fill that
    # minted without it over an outage would leave the person to connect
    # a key over one the administrator shares with them.
    @tag :capture_log
    test "a first sign-in that cannot read the administrator's shares fails at bootstrap, " <>
           "saying which source and why, and the next sign-in fills the athanor with the " <>
           "share bound",
         %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir, needs: @needs)
      %{entry: entry, share: share} = share!()
      user = person(System.unique_integer([:positive]))

      athanor_id = Sanctum.Test.People.athanor!(user).id

      away!("shares")

      {first, log} =
        with_log(fn ->
          Fill.settled!(athanor_id, fn -> Provisioning.after_sign_in(instance(), user.id) end)
        end)

      back!("shares")

      # The athanor the admission minted had its fill stopped at the
      # consent mint, with nothing minted for the reagent; the row, the
      # claim and the log name the source and the refusal's own sentence.
      assert {:ok, :failed} = first
      {:ok, failed} = Athanors.get(instance(), athanor_id)
      refute failed.provisioned_at

      assert Map.delete(Athanors.provisioning_failure(failed), :at) ==
               %{step: "bootstrap", detail: @unanswered}

      assert {:ok, %{entry_kind: "sign_in", outcome: "failed", outcome_detail: detail}} =
               Claims.current(%Prima.Actor{instance: instance(), athanor_id: athanor_id})

      assert detail == "bootstrap: " <> @unanswered
      assert log =~ "#{athanor_id} not provisioned at bootstrap: #{@unanswered}"

      assert {:ok, []} =
               Arca.ProfileStorage.list_for_source(Arca.Test.Actor.in_athanor(athanor_id), @foo)

      # The next sign-in tries the fill again at once, and with the store
      # answering the reagent is minted bound to the share.
      assert {:ok, :ready} =
               Fill.settled!(athanor_id, fn -> Provisioning.after_sign_in(instance(), user.id) end)

      {:ok, filled} = Athanors.get(instance(), athanor_id)
      assert %DateTime{} = filled.provisioned_at
      refute Athanors.provisioning_failure(filled)

      {head, refs} = foo_head(athanor_id)
      assert {head.revision, head.granted_via, head.granted_by} == {1, "bootstrap", user.id}

      assert refs == [
               %{
                 consent_id: head.id,
                 athanor_id: athanor_id,
                 binding_key: "#{@foo}|@ingress|default",
                 vault_entry_id: nil,
                 share_id: share.id,
                 via_label: nil,
                 binding_digest: entry.binding_digest,
                 lifetime_kind: "standing",
                 expires_at: nil,
                 consumed_by_root: nil
               }
             ]
    end

    # A boot's sync has no person and carries the head's binding as the
    # head holds it; a store that cannot answer for the share decides
    # nothing, and a sync is a heal, so nothing is recorded on the row.
    @tag :capture_log
    test "a boot's sync over a filled athanor that cannot read the share its reagent binds " <>
           "changes nothing, and says the next sync tries again",
         %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir, needs: @needs)
      %{share: share} = share!()
      user = person(System.unique_integer([:positive]))
      athanor = Sanctum.Test.People.athanor!(user)
      athanor_id = athanor.id

      {:ok, %{provisioned_at: %DateTime{} = filled_at}} =
        Provisioning.provision(
          instance(),
          athanor,
          Provisioning.person_ctx(instance(), user.id, athanor_id)
        )

      {_head, [%{share_id: bound}]} = held = foo_head(athanor_id)
      assert bound == share.id

      away!("shares")
      {synced, log} = with_log(fn -> Filler.sync_seeds(instance()) end)
      back!("shares")

      assert synced == :ok

      assert log =~
               ~s([Provisioning] #{athanor_id}: baseline consents not minted for ["#{@foo}"]; ) <>
                 "the next sync tries again"

      assert foo_head(athanor_id) == held
      {:ok, after_sync} = Athanors.get(instance(), athanor_id)
      assert after_sync.provisioned_at == filled_at
      refute Athanors.provisioning_failure(after_sync)
    end
  end

  # What a person reads on the row — the chat's provisioning note, the
  # athanor tool — names each source the consent mint skipped with its
  # refusal table's sentence, including its fallback for an unknown
  # reason. The claim and the provisioning log say the same.
  @tag :capture_log
  @tag :bootstrap_refusal_rendering
  test "a consent mint's skipped sources are recorded each with its refusal's sentence" do
    n = System.unique_integer([:positive])
    athanor = unfilled!("github|https://github.com|recorded-#{n}", "Rec #{n}")
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}

    skipped = [
      {"r:local.a", {:corrupt, {:manifest, "r:local.a"}}},
      {"r:local.b", {:corrupt, {:profile, "prof_b"}}},
      {"r:local.c", {:unavailable, "Shares"}},
      {"r:local.d", :shape_moved}
    ]

    detail =
      "r:local.a: The stored manifest is damaged.; " <>
        "r:local.b: The stored profile is damaged and cannot be used.; " <>
        "r:local.c: Shares is unavailable — retry shortly; " <>
        "r:local.d: The outcome could not be confirmed."

    claim = claimed!(actor, "boot_elsewhere/own_recorded")

    {answer, log} =
      with_log(fn ->
        Provisioning.record_failure(instance(), claim, athanor, :bootstrap, skipped)
      end)

    assert answer == {:error, {:provisioning_failed, :bootstrap, skipped}}

    {:ok, failed} = Athanors.get(instance(), athanor.id)

    assert Map.delete(Athanors.provisioning_failure(failed), :at) ==
             %{step: "bootstrap", detail: detail}

    assert {:ok, %{outcome: "failed", outcome_detail: settled}} = Claims.current(actor)
    assert settled == "bootstrap: " <> detail
    assert log =~ "[Provisioning] #{athanor.id} not provisioned at bootstrap: #{detail}"

    # The walk's own refusal at the same step is recorded as its term.
    again = claimed!(actor, "boot_elsewhere/own_again")
    unreadable = {:entry_facts, :entry_facts_unavailable}

    assert Provisioning.record_failure(instance(), again, athanor, :bootstrap, unreadable) ==
             {:error, {:provisioning_failed, :bootstrap, unreadable}}

    {:ok, refused} = Athanors.get(instance(), athanor.id)

    assert Map.delete(Athanors.provisioning_failure(refused), :at) ==
             %{step: "bootstrap", detail: inspect(unreadable)}

    # Empty or malformed bootstrap lists and lists at another step keep
    # their existing detail format; only skipped source/reason pairs use
    # the refusal table.
    for {step, other_detail} <- [
          {:bootstrap, []},
          {:bootstrap, [{:not_a_source_ref, :shape_moved}]},
          {:bootstrap, [{"r:local.d", :shape_moved}, :not_a_pair]},
          {:pull_bundle, skipped}
        ] do
      other_claim = claimed!(actor, "boot_elsewhere/own_other_detail")

      {other_answer, other_log} =
        with_log(fn ->
          Provisioning.record_failure(instance(), other_claim, athanor, step, other_detail)
        end)

      assert other_answer == {:error, {:provisioning_failed, step, other_detail}}
      said = inspect(other_detail)
      {:ok, other_row} = Athanors.get(instance(), athanor.id)

      assert Map.delete(Athanors.provisioning_failure(other_row), :at) ==
               %{step: to_string(step), detail: said}

      assert {:ok, %{outcome: "failed", outcome_detail: other_settled}} = Claims.current(actor)
      assert other_settled == "#{step}: #{said}"
      assert other_log =~ "[Provisioning] #{athanor.id} not provisioned at #{step}: #{said}"
    end
  end

  for {kind, reason} <- [
        {"atom", :unknown_provisioning_reason},
        {"structured term",
         {:unknown_provisioning_reason, %{detail: "UNRENDERED-PROVISIONING-SENTINEL"}}}
      ] do
    @tag :capture_log
    @tag :bootstrap_refusal_rendering
    @tag unknown_reason: reason
    test "an unknown #{kind} bootstrap reason uses the table fallback without its raw values",
         %{unknown_reason: reason} do
      refute Prima.Refusal.reason?(reason)
      n = System.unique_integer([:positive])

      athanor = unfilled!("github|https://github.com|unknown-#{n}", "Unknown #{n}")

      actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}
      skipped = [{"r:local.unknown", reason}]
      detail = "r:local.unknown: The outcome could not be confirmed."

      claim = claimed!(actor, "boot_elsewhere/own_unknown")

      {answer, log} =
        with_log(fn ->
          Provisioning.record_failure(instance(), claim, athanor, :bootstrap, skipped)
        end)

      assert answer == {:error, {:provisioning_failed, :bootstrap, skipped}}
      {:ok, failed} = Athanors.get(instance(), athanor.id)

      assert Map.delete(Athanors.provisioning_failure(failed), :at) ==
               %{step: "bootstrap", detail: detail}

      assert {:ok, %{outcome: "failed", outcome_detail: settled}} = Claims.current(actor)
      assert settled == "bootstrap: " <> detail

      # Prima may log a shape-only diagnostic for the unknown reason;
      # the provisioning failure line carries only the table sentence.
      [provisioning_line] =
        log |> String.split("\n") |> Enum.filter(&String.contains?(&1, "[Provisioning]"))

      assert provisioning_line =~
               "#{athanor.id} not provisioned at bootstrap: #{detail}"

      for rendering <- [detail, settled, provisioning_line] do
        refute rendering =~ inspect(reason)
        refute rendering =~ "UNRENDERED-PROVISIONING-SENTINEL"
      end

      refute log =~ "UNRENDERED-PROVISIONING-SENTINEL"
    end
  end

  describe "an attempt whose claim a later attempt took" do
    # A fill overtaken mid-way: `takeover` runs once, where the fill's first
    # commit for the athanor announces itself — its bundle's unit,
    # published under the claim the fill took — so every write the fill
    # makes after it is made under whatever `takeover` left of that claim.
    # The announcement comes in the filling process, after the commit's
    # transaction.
    defp at_first_commit!(athanor_id, takeover) do
      handler = {__MODULE__, make_ref()}
      once = :atomics.new(1, [])
      on_exit(fn -> :telemetry.detach(handler) end)

      :ok =
        :telemetry.attach(
          handler,
          Arca.StorageProjectionChanges.event(),
          fn _event, _measurements, metadata, _config ->
            if metadata.athanor_id == athanor_id and metadata.root == "entries" and
                 :atomics.compare_exchange(once, 1, 0, 1) == :ok,
               do: takeover.()
          end,
          nil
        )
    end

    # The attempt's lease runs out at its first commit, and a later attempt
    # — another boot's, taken where no claimant runs, so under no slot —
    # takes the athanor at the next fence and runs `holding` with it. The
    # test is told both claims as each attempt carries its own.
    defp overtaken_mid_fill!(athanor_id, holding \\ fn _successor -> :ok end) do
      import Ecto.Query, only: [from: 2]

      test = self()
      actor = %Prima.Actor{instance: instance(), athanor_id: athanor_id}

      at_first_commit!(athanor_id, fn ->
        {:ok, held} = Claims.current(actor)
        {:ok, slot} = Arca.ControlPlane.member_slot(instance())

        {1, _} =
          Arca.Repo.update_all(
            from(c in Arca.Schemas.ProvisioningClaim, where: c.athanor_id == ^athanor_id),
            set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
          )

        {:ok, successor} =
          Claims.claim(actor, "boot_elsewhere/own_successor", "provision", 60_000, :none)

        successor = Map.put(successor, :slot, :none)
        holding.(successor)
        send(test, {:overtaken, Map.put(held, :slot, slot), successor})
      end)
    end

    defp stale_athanor!(tag) do
      n = System.unique_integer([:positive])
      ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|#{tag}-#{n}"}
      athanor = unfilled!(ctx.user_id, "#{tag} #{n}")

      {athanor, %{ctx | athanor_id: athanor.id},
       %Prima.Actor{instance: instance(), athanor_id: athanor.id}}
    end

    # The successor gives the athanor back, and the next attempt fills it
    # from the same bundle.
    defp next_attempt_fills!(athanor, in_athanor, actor, successor) do
      :ok = Claims.release(actor, successor.owner, successor.fence)
      {:ok, row} = Athanors.get(instance(), athanor.id)
      assert {:ok, %{provisioned_at: %DateTime{}}} = Filler.provision(instance(), row, in_athanor)
    end

    # The four writes an attempt makes on the athanor's behalf — readiness,
    # failure, consent, agent index — each get a case of their own, because
    # each carries the claim's `(owner, fence)` by its own means and a
    # fence lost from one of them is not lost from the others.

    test "stamps no provisioned_at", %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir)
      {athanor, in_athanor, actor} = stale_athanor!("stale")
      overtaken_mid_fill!(athanor.id)

      # The whole fill would succeed — the same bundle fills an athanor in the
      # first test of this module. Overtaken after its first commit, it is
      # told the athanor is another attempt's, in progress.
      assert {:error, :provisioning_busy} = Filler.provision(instance(), athanor, in_athanor)
      assert_received {:overtaken, stale, successor}
      assert successor.fence == stale.fence + 1

      # The verdict that precedes the mark cannot land under the lost fence.
      assert {:error, :claim_lost} =
               Provisioning.settle(instance(), athanor.id, stale, "ready", nil)

      {:ok, row} = Athanors.get(instance(), athanor.id)
      refute row.provisioned_at

      # The successor's claim is as it took it.
      assert {:ok, %{owner: owner, fence: fence, outcome: nil}} = Claims.current(actor)
      assert {owner, fence} == {successor.owner, successor.fence}

      next_attempt_fills!(athanor, in_athanor, actor, successor)
      assert {:ok, %{outcome: "ready"}} = Claims.current(actor)

      # Settled, the late one is still stale: it cannot turn ready to failed.
      assert :stale = Claims.settle(actor, stale.owner, stale.fence, "failed", "late", :none)
      assert {:ok, %{outcome: "ready"}} = Claims.current(actor)
    end

    test "mints no consent", %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir)
      {athanor, in_athanor, actor} = stale_athanor!("stalemint")
      overtaken_mid_fill!(athanor.id)

      assert {:error, :provisioning_busy} = Filler.provision(instance(), athanor, in_athanor)
      assert_received {:overtaken, stale, successor}

      # The walk refuses the lost claim on its own, whoever calls it, and
      # it is the only door to a machine mint.
      assert {:error, :claim_lost} = Provisioning.bootstrap_consents(in_athanor, stale)
      assert {:error, :claim_lost} = Sanctum.Consent.Bootstrap.run(in_athanor, stale)

      assert {:ok, []} =
               Arca.ProfileStorage.list_for_source(
                 Arca.Test.Actor.in_athanor(athanor.id),
                 "r:local.foo"
               )

      # The next attempt's mint lands: nothing about the bundle stopped it.
      next_attempt_fills!(athanor, in_athanor, actor, successor)

      assert {:ok, [_profile]} =
               Arca.ProfileStorage.list_for_source(
                 Arca.Test.Actor.in_athanor(athanor.id),
                 "r:local.foo"
               )
    end

    test "publishes no agent index", %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir)
      {athanor, in_athanor, actor} = stale_athanor!("staleidx")
      overtaken_mid_fill!(athanor.id)

      assert {:error, :provisioning_busy} = Filler.provision(instance(), athanor, in_athanor)
      assert_received {:overtaken, stale, successor}

      # The index rewrites the athanor's rows wholesale, so it is asked for
      # the fence last thing before it runs.
      assert {:error, :claim_lost} = Provisioning.holding(instance(), athanor.id, stale)
      assert {:ok, []} = Arca.AgentStorage.list(Arca.Test.Actor.in_athanor(athanor.id))

      # The next attempt's index lands: the tree the seed lays is the same one.
      assert :ok = Provisioning.holding(instance(), athanor.id, successor)
      next_attempt_fills!(athanor, in_athanor, actor, successor)
      assert {:ok, [_ | _]} = Arca.AgentStorage.list(Arca.Test.Actor.in_athanor(athanor.id))
    end

    test "records no failure over its successor's", %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir)
      {athanor, in_athanor, actor} = stale_athanor!("stalefail")
      test = self()

      # The successor fails first, and says where.
      overtaken_mid_fill!(athanor.id, fn successor ->
        failed =
          Provisioning.record_failure(instance(), successor, athanor, :seed, :bundle_missing)

        {:ok, row} = Athanors.get(instance(), athanor.id)
        send(test, {:successor_failed, failed, Athanors.provisioning_failure(row)})
      end)

      # The late attempt fails at its next step, its Aqua copy refused under
      # the lost claim, and writes nothing over the successor's record.
      assert {:error, :provisioning_busy} = Filler.provision(instance(), athanor, in_athanor)
      assert_received {:overtaken, _stale, successor}

      assert_received {:successor_failed,
                       {:error, {:provisioning_failed, :seed, :bundle_missing}},
                       %{step: "seed"} = recorded}

      {:ok, after_late} = Athanors.get(instance(), athanor.id)
      assert Athanors.provisioning_failure(after_late) == recorded

      assert {:ok, %{owner: owner, fence: fence, outcome: "failed"}} = Claims.current(actor)
      assert {owner, fence} == {successor.owner, successor.fence}
    end
  end

  test "a boot's seed sync waits for a held athanor, then heals it once the holder settles",
       %{bundle_dir: bundle_dir} do
    write_bundle!(bundle_dir)
    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|syncwait-#{n}"}
    athanor = unfilled!(ctx.user_id, "Sync wait #{n}")
    in_athanor = %{ctx | athanor_id: athanor.id}

    assert {:ok, %{provisioned_at: %DateTime{}}} =
             Provisioning.provision(instance(), athanor, in_athanor)

    # Something for the sync to heal, and another attempt holding the athanor.
    :ok = Arca.delete_tree(Sanctum.Context.actor(in_athanor), ["notes"])
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}
    held = held_elsewhere!(athanor.id, "install_shipped")

    sync = Task.async(fn -> Filler.sync_seeds(instance()) end)

    # It waits rather than refusing or walking the athanor beside the holder.
    assert Task.yield(sync, 750) == nil
    assert {:ok, entries} = Arca.list_typed(Sanctum.Context.actor(in_athanor), [])
    refute {"notes", :dir} in entries
    assert {:ok, %{owner: owner, outcome: nil}} = Claims.current(actor)
    assert owner == held.owner

    # The holder settles; the sync takes the athanor and proceeds.
    :ok = Claims.release(actor, held.owner, held.fence)
    assert :ok = Task.await(sync, 30_000)

    assert {:ok, healed} = Arca.list_typed(Sanctum.Context.actor(in_athanor), [])
    assert {"notes", :dir} in healed

    assert {:ok, %{entry_kind: "seed_sync", outcome: "released", fence: fence}} =
             Claims.current(actor)

    assert fence == held.fence + 1
  end

  test "provisioned_at records the fill and nothing else: no claim's outcome stands in for it",
       %{bundle_dir: bundle_dir} do
    write_bundle!(bundle_dir)
    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|init-#{n}"}
    athanor = unfilled!(ctx.user_id, "Init #{n}")
    in_athanor = %{ctx | athanor_id: athanor.id}
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}

    # A claim that reads `ready` on an athanor the row does not mark filled
    # makes nothing ready.
    {:ok, claim} = Claims.claim(actor, "boot_elsewhere/own_said_so", "provision", 60_000, :none)
    :ok = Claims.settle(actor, claim.owner, claim.fence, "ready", nil, :none)
    refute Provisioning.provisioned?(in_athanor)
    assert Provisioning.status(in_athanor) == :unfilled

    # The fill marks it, once.
    assert {{:error, :not_provisioned}, :ready} =
             Fill.settled!(athanor.id, fn -> Provisioning.ready(in_athanor) end)

    assert {:ok, %{provisioned_at: %DateTime{} = at}} = Athanors.get(instance(), athanor.id)
    assert :ok = Provisioning.ready(in_athanor)
    assert Provisioning.status(in_athanor) == :ready

    # What follows on the claim — an install released, a sync released, a
    # claim settled failed — moves neither the mark nor the athanor's standing.
    assert {:ok, _} = Filler.install_shipped(in_athanor, "r:local.foo")
    assert :ok = Filler.sync_seeds(instance())
    {:ok, later} = Claims.claim(actor, "boot_elsewhere/own_later", "provision", 60_000, :none)
    :ok = Claims.settle(actor, later.owner, later.fence, "failed", "seed: :whatever", :none)

    assert {:ok, %{provisioned_at: ^at}} = Athanors.get(instance(), athanor.id)
    assert :ok = Provisioning.ready(in_athanor)
    assert Provisioning.status(in_athanor) == :ready
  end

  test "the athanor's half of provisioning names nothing above Sanctum" do
    # The split is the point: identity keeps the claim, the readiness and
    # failure writes, the consent bootstrap and the tenancy writes, and
    # asks for the fill through the entry-facts port; the Compendium
    # domain implements it and calls down. Sanctum declares neither the
    # host nor the Compendium domain as a dependency, so a name reaching up
    # here is an undefined module in the standalone Sanctum suite — and the
    # seam between the halves would be a direct call rather than the port.
    path = Path.expand("../../../sanctum/lib/sanctum/provisioning.ex", __DIR__)
    named = Prima.Test.SourceTree.aliases(path)
    file = Path.relative_to_cwd(path)

    # The scan read code before its answer is believed: a moved file would
    # otherwise pass by naming nothing at all.
    assert length(named) > 20

    contracts =
      :prima
      |> Application.app_dir("ebin")
      |> Path.join("*.beam")
      |> Path.wildcard()
      |> MapSet.new(&(&1 |> Path.basename(".beam") |> String.replace_prefix("Elixir.", "")))

    assert Cyfr.Boundaries.dependency_violations(:sanctum, [{file, named}], contracts) == []

    # And the check reports: the module that fills, planted in the same
    # scan, is named as the reach it would be.
    assert [reported] =
             Cyfr.Boundaries.dependency_violations(
               :sanctum,
               [{file, [{"Compendium.Provisioning", 1} | named]}],
               contracts
             )

    assert reported =~ "Compendium.Provisioning"

    # And the other half of the split: the Compendium domain is reached
    # through the port alone, which the host installed.
    assert {:fill, 4} in Sanctum.Consent.Entries.behaviour_info(:callbacks)
    assert Sanctum.Consent.Entries.impl!() == Compendium.ConsentFacts
  end

  describe "the member's slot" do
    setup do
      :ok = Cyfr.Test.Lease.keep!()
      node = "node-provisioning-#{System.unique_integer([:positive])}"
      {:ok, slot} = Arca.ControlPlane.take(instance(), node, 60_000)
      athanor_id = "ath_prov_slot_#{System.unique_integer([:positive])}"

      {:ok,
       slot: slot,
       athanor_id: athanor_id,
       actor: %Prima.Actor{instance: instance(), athanor_id: athanor_id}}
    end

    test "a claim is taken under the member's own slot", %{athanor_id: athanor_id, actor: actor} do
      assert {:ok, claim} = Provisioning.take_claim(instance(), athanor_id, "provision")
      assert {:ok, %{owner: owner}} = Claims.current(actor)
      assert owner == claim.owner
    end

    test "a slot taken over after the member last renewed takes no athanor", %{
      slot: slot,
      athanor_id: athanor_id,
      actor: actor
    } do
      # The row names a successor; this member still believes it holds.
      replace_lease!(slot, owner: slot.node <> "#boot_b", generation: slot.generation + 1)

      assert {:error, :not_owner} = Provisioning.take_claim(instance(), athanor_id, "provision")

      assert {:error, :not_owner} =
               Provisioning.under_claim(instance(), athanor_id, "install_shipped", &{:ran, &1})

      assert {:error, :not_owner} =
               Provisioning.await_claim(
                 instance(),
                 athanor_id,
                 "seed_sync",
                 1_000,
                 10,
                 &{:ran, &1}
               )

      assert {:error, :not_found} = Claims.current(actor)
    end

    test "a slot that ran out with no successor takes no athanor", %{
      slot: slot,
      athanor_id: athanor_id,
      actor: actor
    } do
      replace_lease!(slot,
        lease_until: DateTime.add(Arca.ServerMetaStorage.now!(), -1_000, :millisecond)
      )

      assert {:error, :not_owner} = Provisioning.take_claim(instance(), athanor_id, "provision")
      assert {:error, :not_found} = Claims.current(actor)
    end

    test "a member that holds no slot where a claimant runs asks nothing of the store", %{
      athanor_id: athanor_id,
      actor: actor
    } do
      Arca.ControlPlane.record(instance(), :lost)
      assert {:error, :not_owner} = Provisioning.take_claim(instance(), athanor_id, "provision")
      assert {:error, :not_found} = Claims.current(actor)
    end

    # Every write a fill makes for the athanor, made by a member whose slot
    # a successor took after the claim was taken under it: the claim still
    # reads this attempt's owner and fence with a standing lease, and the
    # member's cached standing still says it holds, so every check made
    # before the write passes and only the write's own transaction can
    # refuse.

    test "a fill whose member lost its slot publishes nothing more, and the next member fills it",
         %{bundle_dir: bundle_dir, slot: slot} do
      write_bundle!(bundle_dir)
      {athanor, in_athanor} = unfilled_for!("slotfill")
      test = self()

      # The slot goes to a successor at the fill's first commit, after the
      # claim was taken under it.
      at_first_commit!(athanor.id, fn ->
        {:ok, claim_slot} = Arca.ControlPlane.member_slot(instance())
        replace_lease!(slot, owner: slot.node <> "#boot_b", generation: slot.generation + 1)
        send(test, {:slot_lost, claim_slot, Arca.ControlPlane.held?(instance())})
      end)

      assert {:error, :provisioning_busy} = Filler.provision(instance(), athanor, in_athanor)
      assert_received {:slot_lost, ^slot, true}

      # Nothing published after it: no Aqua unit, no agent, no consent, no
      # mark and no failure recorded over the athanor.
      actor = Arca.Test.Actor.in_athanor(athanor.id)
      assert {:ok, %{}} == Arca.Overlay.unit_statuses(actor, "aqua") |> own_units()
      assert {:ok, []} = Arca.AgentStorage.list(actor)
      assert {:ok, []} = Arca.ProfileStorage.list_for_source(actor, "r:local.foo")
      {:ok, row} = Athanors.get(instance(), athanor.id)
      refute row.provisioned_at
      refute Athanors.provisioning_failure(row)

      # The attempt gave the athanor back, and a member holding its slot
      # fills it whole.
      assert {:ok, %{outcome: "released"}} =
               Claims.current(%Prima.Actor{instance: instance(), athanor_id: athanor.id})

      _successor = successor_slot!(slot)
      assert {:ok, %{provisioned_at: %DateTime{}}} = Filler.provision(instance(), row, in_athanor)
      assert {:ok, [_ | _]} = Arca.AgentStorage.list(actor)
      assert {:ok, [_profile]} = Arca.ProfileStorage.list_for_source(actor, "r:local.foo")
    end

    test "the agent index a member writes after losing its slot publishes nothing", %{
      slot: slot
    } do
      {athanor, in_athanor} = unfilled_for!("slotidx")
      actor = Arca.Test.Actor.in_athanor(athanor.id)
      {:ok, _copied} = Arca.Overlay.materialize_shipped(actor, "aqua")
      {:ok, claim} = Provisioning.take_claim(instance(), athanor.id, "provision")

      replace_lease!(slot, owner: slot.node <> "#boot_b", generation: slot.generation + 1)
      # The claim the index is about to write under still reads as this
      # attempt's: only the member's slot is gone.
      assert :ok = Provisioning.holding(instance(), athanor.id, claim)

      assert {:error, :claim_lost} = Compendium.AgentIndex.sync(in_athanor, claim: claim)
      assert {:ok, []} = Arca.AgentStorage.list(actor)

      assert {:ok, %{outcome: nil}} =
               Claims.current(%Prima.Actor{instance: instance(), athanor_id: athanor.id})

      :ok =
        Claims.release(
          %Prima.Actor{instance: instance(), athanor_id: athanor.id},
          claim.owner,
          claim.fence
        )

      _successor = successor_slot!(slot)
      {:ok, next} = Provisioning.take_claim(instance(), athanor.id, "provision")
      assert {:ok, _} = Compendium.AgentIndex.sync(in_athanor, claim: next)
      assert {:ok, [_ | _]} = Arca.AgentStorage.list(actor)
    end

    test "the consent a member mints after losing its slot is not minted", %{
      bundle_dir: bundle_dir,
      slot: slot
    } do
      write_bundle!(bundle_dir)
      {athanor, in_athanor} = unfilled_for!("slotmint")
      registered!(athanor.id)
      actor = Arca.Test.Actor.in_athanor(athanor.id)
      {:ok, claim} = Provisioning.take_claim(instance(), athanor.id, "provision")

      replace_lease!(slot, owner: slot.node <> "#boot_b", generation: slot.generation + 1)

      assert {:error, :claim_lost} = Provisioning.bootstrap_consents(in_athanor, claim)
      assert {:ok, []} = Arca.ProfileStorage.list_for_source(actor, "r:local.foo")

      assert {:ok, %{outcome: nil}} =
               Claims.current(%Prima.Actor{instance: instance(), athanor_id: athanor.id})

      :ok =
        Claims.release(
          %Prima.Actor{instance: instance(), athanor_id: athanor.id},
          claim.owner,
          claim.fence
        )

      _successor = successor_slot!(slot)
      {:ok, next} = Provisioning.take_claim(instance(), athanor.id, "provision")

      assert {:ok, %{minted: ["r:local.foo"]}} =
               Provisioning.bootstrap_consents(in_athanor, next)
    end

    test "the revision a member writes after losing its slot keeps the head", %{
      slot: slot
    } do
      {athanor, in_athanor} = unfilled_for!("slotrev")
      actor = Arca.Test.Actor.in_athanor(athanor.id)
      ref = "r:local.revised"
      ship_revisable!(in_athanor, "1.0.0", %{})
      assert {:ok, %{minted: [^ref]}} = Sanctum.Consent.Bootstrap.run(in_athanor)
      {:ok, [profile]} = Arca.ConsentStorage.profiles(actor, ref)

      # A release moves the shipped shape: the bootstrap-only head is due a
      # revision.
      ship_revisable!(in_athanor, "1.1.0", %{"limits" => %{"timeout" => "2m"}})
      {:ok, claim} = Provisioning.take_claim(instance(), athanor.id, "seed_sync")
      replace_lease!(slot, owner: slot.node <> "#boot_b", generation: slot.generation + 1)

      assert {:error, :claim_lost} = Sanctum.Consent.Bootstrap.run(in_athanor, claim)
      assert {:ok, %{revision: 1}} = Arca.ConsentStorage.head_consent(actor, profile.id)

      :ok =
        Claims.release(
          %Prima.Actor{instance: instance(), athanor_id: athanor.id},
          claim.owner,
          claim.fence
        )

      _successor = successor_slot!(slot)
      {:ok, next} = Provisioning.take_claim(instance(), athanor.id, "seed_sync")
      assert {:ok, %{revised: [^ref]}} = Sanctum.Consent.Bootstrap.run(in_athanor, next)
      assert {:ok, %{revision: 2}} = Arca.ConsentStorage.head_consent(actor, profile.id)
    end

    test "readiness a member marks after losing its slot is neither settled nor stamped", %{
      slot: slot
    } do
      {athanor, _in_athanor} = unfilled_for!("slotready")
      actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}
      {:ok, claim} = Provisioning.take_claim(instance(), athanor.id, "provision")

      replace_lease!(slot, owner: slot.node <> "#boot_b", generation: slot.generation + 1)

      assert {:error, :claim_lost} =
               Provisioning.settle(instance(), athanor.id, claim, "ready", nil)

      assert {:ok, %{outcome: nil}} = Claims.current(actor)
      {:ok, row} = Athanors.get(instance(), athanor.id)
      refute row.provisioned_at

      # Nor is a failure recorded by it.
      assert {:error, :provisioning_busy} =
               Provisioning.record_failure(instance(), claim, athanor, :seed, :bundle_missing)

      {:ok, row} = Athanors.get(instance(), athanor.id)
      refute Athanors.provisioning_failure(row)
      assert {:ok, %{outcome: nil}} = Claims.current(actor)

      # A member that holds its slot settles readiness, and the row is
      # marked by that same write — before anything is announced.
      :ok = Claims.release(actor, claim.owner, claim.fence)
      _successor = successor_slot!(slot)
      {:ok, next} = Provisioning.take_claim(instance(), athanor.id, "provision")
      assert :ok = Provisioning.settle(instance(), athanor.id, next, "ready", nil)
      assert {:ok, %{outcome: "ready"}} = Claims.current(actor)
      assert {:ok, %{provisioned_at: %DateTime{} = at}} = Athanors.get(instance(), athanor.id)
      assert {:ok, %{provisioned_at: ^at}} = Provisioning.mark_filled(instance(), athanor)
    end

    test "a renewal by a member that lost its slot keeps no lease", %{slot: slot} do
      {athanor, _in_athanor} = unfilled_for!("slotrenew")
      {:ok, claim} = Provisioning.take_claim(instance(), athanor.id, "provision")
      actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}

      replace_lease!(slot, owner: slot.node <> "#boot_b", generation: slot.generation + 1)

      assert {:error, :not_owner} =
               Claims.renew(actor, claim.owner, claim.fence, 60_000, claim.slot)

      assert {:ok, %{lease_until: lease_until}} = Claims.current(actor)
      assert lease_until == claim.lease_until
    end

    defp unfilled_for!(tag) do
      n = System.unique_integer([:positive])
      ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|#{tag}-#{n}"}
      athanor = unfilled!(ctx.user_id, "#{tag} #{n}")
      {athanor, %{ctx | athanor_id: athanor.id}}
    end

    # The bundle copied in and registered, as a fill's first steps leave it.
    defp registered!(athanor_id) do
      seed = Provisioning.seed_ctx(instance(), athanor_id)
      {:ok, _copied} = Arca.Overlay.materialize_shipped(Sanctum.Context.actor(seed), "entries")
      {:ok, %{registered: registered}} = Compendium.AutoIndexer.scan(ctx: seed)
      assert registered > 0
    end

    defp ship_revisable!(ctx, version, caps) do
      {:ok, _entry} =
        Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "revised", version,
          manifest: %{
            "name" => "revised",
            "version" => version,
            "publisher" => "local",
            "caps" => caps
          },
          wasm: Cyfr.Test.Guests.wasm(:reagent)
        )

      :ok
    end

    # The units the athanor holds of its own: a shipped copy that never
    # landed reads `:available`.
    defp own_units({:ok, statuses}),
      do: {:ok, Map.reject(statuses, fn {_unit, status} -> status == :available end)}

    # A member that holds its slot: the open opening, taking the row over
    # once the one that took it from the lost member has run out, since one
    # server holds the database, no other node takes a slot beside it, and
    # only the open opening's slot is a member's.
    defp successor_slot!(slot) do
      replace_lease!(slot, lease_until: DateTime.add(DateTime.utc_now(), -60, :second))

      {:ok, successor} =
        Arca.ControlPlane.take(instance(), slot.node, 60_000)

      successor
    end

    defp replace_lease!(%{node: node}, set) do
      import Ecto.Query, only: [from: 2]

      {1, _} =
        Arca.Repo.update_all(from(l in Arca.Schemas.Lease, where: l.node == ^node), set: set)

      :ok
    end
  end

  describe "the fill, asked through the entry-facts port" do
    test "an athanor nothing can fill raises: the port was never installed" do
      n = System.unique_integer([:positive])
      ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|creator-#{n}"}
      athanor = unfilled!(ctx.user_id, "Unfillable #{n}")

      real = Sanctum.Consent.Entries.impl!()
      on_exit(fn -> Sanctum.Consent.Entries.install!(real) end)
      Sanctum.TestContext.uninstall_port(Sanctum.Consent.Entries)

      assert_raise Sanctum.Consent.Entries.NotInstalledError, fn ->
        Provisioning.provision(instance(), athanor, nil)
      end

      assert_raise Sanctum.Consent.Entries.NotInstalledError, fn ->
        Provisioning.start_provisioning(%{ctx | athanor_id: athanor.id})
      end
    end

    test "athanor.provision asks the port with no transaction open, and answers its attempt",
         %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir)
      n = System.unique_integer([:positive])
      ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|creator-#{n}"}
      athanor = unfilled!(ctx.user_id, "Asked #{n}")
      Cyfr.Test.FillWatch.watch!(athanor.id)

      assert {:ok, %{id: id, provisioned: true}} =
               Sanctum.Providers.Athanor.handle(ctx, %{
                 "action" => "provision",
                 "athanor" => athanor.id
               })

      assert id == athanor.id
      # The fill calls back down into the identity domain for the claim
      # and the consents, so no lock of the caller's may be held across it.
      assert_received {:fill_requested, ^id, "provision", false}
    end

    test "athanor.provision refused for ownership answers the ownership refusal and fills nothing",
         %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir)
      n = System.unique_integer([:positive])
      ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|creator-#{n}"}
      athanor = unfilled!(ctx.user_id, "Unowned #{n}")
      :ok = Cyfr.Test.Lease.keep!()
      Arca.ControlPlane.record(instance(), :lost)

      assert {:error, :not_owner} =
               Sanctum.Providers.Athanor.handle(ctx, %{
                 "action" => "provision",
                 "athanor" => athanor.id
               })

      assert {:ok, %{provisioned_at: nil}} = Athanors.get(instance(), athanor.id)
    end

    # A step that raises stands in for any defect in a fill: the context
    # is no context, which the agent index refuses by raising.
    test "an attempt that raises is a failure on the row, for the verb and for a hook",
         %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir)
      n = System.unique_integer([:positive])
      ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|creator-#{n}"}

      asked = unfilled!(ctx.user_id, "Raised #{n}")

      {result, _log} = with_log(fn -> Filler.provision(instance(), asked, :no_context) end)

      assert {:error, {:provisioning_failed, :interrupted, {:raised, FunctionClauseError}}} =
               result

      {:ok, asked} = Athanors.get(instance(), asked.id)
      refute asked.provisioned_at
      assert %{step: "interrupted"} = Athanors.provisioning_failure(asked)
      assert Provisioning.status(%{ctx | athanor_id: asked.id}) == :failed

      # A hook's attempt, in the background, leaves the same record.
      hooked = unfilled!(ctx.user_id <> "-hook", "Raised hook #{n}")

      {answer, _log} =
        with_log(fn ->
          Fill.settled!(hooked.id, fn ->
            Filler.request(instance(), hooked, :no_context, "first_need")
          end)
        end)

      assert answer == {:ok, :failed}

      {:ok, hooked} = Athanors.get(instance(), hooked.id)
      refute hooked.provisioned_at
      assert %{step: "interrupted"} = Athanors.provisioning_failure(hooked)
    end

    # The keeper's supervisor away stands for every way it can be missing:
    # not yet started at boot, gone in a shutdown or in its own restart.
    test "a claim whose keeper cannot be started is given back and nothing runs under it: " <>
           "the sign-in goes on, and the verb, a hook, an install and a boot's sync are answered",
         %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir)

      # A filled athanor, for the boot's sync.
      synced = person(System.unique_integer([:positive]))

      {:ok, %{provisioned_at: %DateTime{}} = synced_athanor} =
        Provisioning.provision(instance(), Sanctum.Test.People.athanor!(synced), nil)

      user = person(System.unique_integer([:positive]))
      athanor = Sanctum.Test.People.athanor!(user)
      ctx = Provisioning.person_ctx(instance(), user.id, athanor.id)

      supervisor = Process.whereis(Sanctum.ProvisioningSupervisor)
      on_exit(fn -> registered!(Sanctum.ProvisioningSupervisor, supervisor) end)
      Process.unregister(Sanctum.ProvisioningSupervisor)

      {answers, log} =
        with_log(fn ->
          try do
            %{
              sign_in: Provisioning.after_sign_in(instance(), user.id),
              verb: Provisioning.provision(instance(), athanor, ctx),
              # The hook's task runs while the keeper's supervisor is away.
              hook: Fill.started!(fn -> Provisioning.start_provisioning(ctx) end),
              install: Filler.install_shipped(ctx, "r:local.foo"),
              sync: Filler.sync_seeds(instance())
            }
          after
            registered!(Sanctum.ProvisioningSupervisor, supervisor)
          end
        end)

      assert %{sign_in: :ok, hook: :ok, sync: :ok} = answers
      assert {:error, {:keeper_not_started, {:supervisor_down, {:noproc, _}}}} = answers.verb
      assert {:error, {:keeper_not_started, {:supervisor_down, {:noproc, _}}}} = answers.install
      assert log =~ "lease keeper not started"
      assert log =~ "#{synced_athanor.id}: seed sync skipped"

      # Each claim was given back as it was taken, and nothing ran under
      # one: no row registered, no failure recorded, nothing filled.
      for id <- [athanor.id, synced_athanor.id] do
        assert {:ok, %{outcome: "released"} = claim} =
                 Claims.current(%Prima.Actor{instance: instance(), athanor_id: id})

        refute Claims.live?(instance(), claim)
      end

      assert {:ok, []} = Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx))
      {:ok, unfilled} = Athanors.get(instance(), athanor.id)
      refute unfilled.provisioned_at
      refute Athanors.provisioning_failure(unfilled)

      # The supervisor back, the next sign-in fills the athanor.
      assert {:ok, :ready} =
               Fill.settled!(athanor.id, fn -> Provisioning.after_sign_in(instance(), user.id) end)

      assert {:ok, %{provisioned_at: %DateTime{}}} = Athanors.get(instance(), athanor.id)
    end
  end

  test "Compendium.Pull.oci_reference_for refuses local refs and resolves published ones" do
    ctx = Sanctum.TestContext.local()
    assert {:error, msg} = Compendium.Pull.oci_reference_for(ctx, "r:local.foo")
    assert msg =~ "local"

    assert {:ok, ref} = Compendium.Pull.oci_reference_for(ctx, "r:someone.thing:1.2.3")
    assert ref =~ "someone/r/thing:1.2.3"
    assert {:error, _} = Compendium.Pull.oci_reference_for(ctx, "nonsense")
  end
end

defmodule Sanctum.ProvisioningTest.ListingFails do
  @moduledoc """
  The entry-facts port of `Sanctum.ProvisioningTest`'s listing cases: the
  Compendium's, except that the consent walk whose read of its agents is
  the `fail_at`th takes the entries table away, so the walk's entry listing
  right after it fails. Any other fact read puts the table back, so a walk
  that goes on past a failed listing reads its facts as ever.
  """
  @behaviour Sanctum.Consent.Entries

  for {name, arity} <- Sanctum.Consent.Entries.behaviour_info(:callbacks), name != :agent_rows do
    args = Macro.generate_arguments(arity, __MODULE__)

    @impl true
    def unquote(name)(unquote_splicing(args)) do
      back!()
      Compendium.ConsentFacts.unquote(name)(unquote_splicing(args))
    end
  end

  @impl true
  def agent_rows(ctx) do
    if Process.whereis(__MODULE__) do
      away? =
        Agent.get_and_update(__MODULE__, fn %{walks: walks, fail_at: fail_at} = state ->
          {walks + 1 == fail_at, %{state | walks: walks + 1, away: walks + 1 == fail_at}}
        end)

      if away?, do: ddl!("ALTER TABLE entries RENAME TO entries_unavailable")
    end

    Compendium.ConsentFacts.agent_rows(ctx)
  end

  @doc "Fail the listing of the `walk`th walk counted from the start."
  def fail_at(walk), do: Agent.update(__MODULE__, &%{&1 | fail_at: walk})

  @doc "The consent walks that read their agents so far."
  def walks, do: Agent.get(__MODULE__, & &1.walks)

  @doc "Put the entries table back, when it is away."
  def back! do
    if Process.whereis(__MODULE__) &&
         Agent.get_and_update(__MODULE__, &{&1.away, %{&1 | away: false}}),
       do: ddl!("ALTER TABLE entries_unavailable RENAME TO entries")

    :ok
  end

  # The suite's CYFR, from whichever process reads the facts: a fill runs
  # in a process of its own.
  defp ddl!(sql),
    do: Arca.Instance.bind(Arca.Test.SuiteBoot.instance(), fn -> Arca.Repo.query!(sql) end)
end
