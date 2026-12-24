# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ProvisioningTest do
  @moduledoc """
  Provisioning turns an athanor row into a working athanor: the bundle
  copied in and registered, the closure pulled, the athanor marked ready —
  idempotent, loud on failure, retried.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Arca.ProvisioningClaims, as: Claims
  alias Compendium.Provisioning, as: Filler
  alias Cyfr.Test.Fill
  alias Sanctum.Provisioning
  alias Sanctum.Tenancy.{Athanors, Users}

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # Another attempt — another boot's — holding the athanor's claim.
  defp held_elsewhere!(athanor_id, entry_kind \\ "first_need") do
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor_id}
    {:ok, claim} = Claims.claim(actor, "boot_elsewhere/own_held", entry_kind, 60_000, :none)
    claim
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    # A folder no other case of this run has had: a random draw repeats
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

    File.write!(Path.join(src, "cyfr-manifest.json"), Jason.encode!(manifest))
    :ok
  end

  # A later release's bundle: foo 1.1.0 beside 1.0.0, which an athanor
  # filled before it does not hold.
  defp ship_newer!(bundle_dir) do
    src = Path.join([bundle_dir, "local", "r", "foo", "1.1.0"])
    Cyfr.Test.Guests.lay!(src, :reagent)

    File.write!(
      Path.join(src, "cyfr-manifest.json"),
      Jason.encode!(%{
        "name" => "foo",
        "version" => "1.1.0",
        "caps" => %{"egress" => %{"domains" => []}}
      })
    )
  end

  defp maybe_deps(manifest, nil), do: manifest
  defp maybe_deps(manifest, deps), do: Map.put(manifest, "dependencies", %{"static" => deps})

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

  test "an unfilled athanor is filled at first need: seeded, registered, marked",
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

    # provisioning again is a no-op
    assert {:ok, %{provisioned_at: at}} = Provisioning.provision(instance(), athanor, in_athanor)
    assert at == athanor.provisioned_at
  end

  # The fill is the Compendium's entries alone: an athanor whose shipped
  # Aqua is not well-formed is filled and ready all the same, so its
  # reagents run, and Aqua is refused at its own seed.
  test "an athanor whose Aqua does not seed is filled and ready", %{
    bundle_dir: bundle_dir
  } do
    write_bundle!(bundle_dir)
    seed_dir = Path.dirname(bundle_dir)
    File.rm!(Path.join([seed_dir, "aqua", "aqua.md"]))

    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|unseeded-#{n}"}
    athanor = unfilled!(ctx.user_id, "Unseeded #{n}")
    in_athanor = %{ctx | athanor_id: athanor.id}
    actor = Arca.Test.Actor.in_athanor(athanor.id)

    assert {:ok, %{provisioned_at: %DateTime{}}} =
             Filler.provision(instance(), athanor, in_athanor)

    assert :ok = Provisioning.ready(in_athanor)
    {:ok, row} = Athanors.get(instance(), athanor.id)
    refute Athanors.provisioning_failure(row)

    {seeded, _log} = with_log(fn -> Aqua.Files.Seed.ensure(in_athanor) end)
    assert seeded == {:error, {:aqua_template, :template_missing}}
    assert {:ok, []} = Arca.AgentStorage.list(actor)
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

  # A shipped canvas the athanor holds older and never changed follows the
  # release (`Compendium.CanvasFollowTest`); every other entry a release
  # adds is offered and pulled by a person.
  test "sync_seeds leaves the athanor's copies alone; an entry a release adds is offered, " <>
         "not pushed",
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

    # Pulling it gives the athanor its copy and a row.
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

    # Work only the sync's later stages do: a row naming bar, which the
    # seed ships and the athanor does not hold, as a lost copy leaves it,
    # for the heal; baz's row gone while its copy stays, for the scan.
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

    assert Arca.Overlay.unit_status(actor, bar) == {:ok, :shipped}
    assert {:ok, _manifest} = Arca.get(actor, bar ++ ["cyfr-manifest.json"])
    {:ok, rows} = Arca.EntryStorage.list_entries(actor, limit: :none)
    assert Enum.any?(rows, &(&1.name == "baz"))

    # Nothing reads the old key, and nothing rewrites the person's copy or
    # its row.
    assert {:ok, ^old} = Arca.get(actor, manifest_path)
    assert [%{manifest: ^old}] = Enum.filter(rows, &(&1.kind == "t"))
  end

  test "installing a shipped entry twice writes nothing over the first copy",
       %{bundle_dir: bundle_dir} do
    write_bundle!(bundle_dir)
    n = System.unique_integer([:positive])
    ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|twice-#{n}"}
    athanor = unfilled!(ctx.user_id, "Twice #{n}")
    in_athanor = %{ctx | athanor_id: athanor.id}
    {:ok, _filled} = Provisioning.provision(instance(), athanor, in_athanor)
    ship_newer!(bundle_dir)

    assert {:ok, %{entry_ref: "r:local.foo:1.1.0"}} =
             Filler.install_shipped(in_athanor, "r:local.foo")

    edit = ["entries", "local", "r", "foo", "1.1.0", "notes.txt"]
    :ok = Arca.put(Sanctum.Context.actor(in_athanor), edit, "mine")

    assert {:error, :exists} = Filler.install_shipped(in_athanor, "r:local.foo")
    assert {:ok, "mine"} = Arca.get(Sanctum.Context.actor(in_athanor), edit)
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
    ship_newer!(bundle_dir)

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

  test "a sign-in answers in its own request while the registry half still holds the claim " <>
         "and waits on a registry that never answers",
       %{bundle_dir: bundle_dir} do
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

    assert :ok = Provisioning.after_sign_in(instance(), user.id)

    # The registry half has dialled the registry, and holds the claim
    # while it waits; the athanor is not filled.
    assert {:ok, waiting} = :gen_tcp.accept(registry, 30_000)
    on_exit(fn -> :gen_tcp.close(waiting) end)

    assert {:ok, %{entry_kind: "sign_in", outcome: nil} = claim} = Claims.current(actor)
    assert Claims.live?(instance(), claim)
    assert {:ok, %{provisioned_at: nil}} = Athanors.get(instance(), athanor_id)
  end

  test "a sign-in whose local half fails goes on, the failure on the row; the next sign-in " <>
         "runs the local half again and the fill makes the athanor ready",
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
    # once, with no backoff, and the fill after it makes the athanor ready.
    shipped_canvas!(bundle_dir)

    assert {:ok, :ready} =
             Fill.settled!(athanor_id, fn -> Provisioning.after_sign_in(instance(), user.id) end)

    {:ok, filled} = Athanors.get(instance(), athanor_id)
    assert %DateTime{} = filled.provisioned_at
    refute Athanors.provisioning_failure(filled)
  end

  test "two sign-ins to a new athanor at the same moment: one local half runs, the other " <>
         "finds the claim held and goes on, and one background fill makes the athanor ready",
       %{bundle_dir: bundle_dir} do
    write_bundle!(bundle_dir)

    user = person(System.unique_integer([:positive]))
    athanor_id = Sanctum.Test.People.athanor!(user).id
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor_id}
    test = self()

    # The first sign-in's local half is parked at its first commit, holding
    # the claim, so the second sign-in comes in beside it.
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

               # The second sign-in finds the claim held: it answers, starting
               # nothing, while the first still holds it.
               assert :ok =
                        Fill.started!(fn -> Provisioning.after_sign_in(instance(), user.id) end)

               assert {:ok, %{entry_kind: "sign_in", fence: 1, outcome: nil} = held} =
                        Claims.current(actor)

               assert Claims.live?(instance(), held)

               send(parked, :go)
               Task.await(first, 30_000)
             end)

    # One fill after the first local half took the claim and made the
    # athanor ready: the local half's claim and the fill's, and none for
    # the second sign-in.
    assert {:ok, %{entry_kind: "sign_in", fence: 2, outcome: "ready"}} = Claims.current(actor)
    assert {:ok, %{provisioned_at: %DateTime{}}} = Athanors.get(instance(), athanor_id)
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

    # The two writes an attempt makes on the athanor's behalf — readiness
    # and failure — each get a case of their own, because each carries the
    # claim's `(owner, fence)` by its own means and a fence lost from one
    # of them is not lost from the other.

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

      # The late attempt fails at its next step, refused under the lost
      # claim, and writes nothing over the successor's record.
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
    ship_newer!(bundle_dir)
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
    # failure writes and the tenancy writes, and asks for the fill through
    # the entry-facts port; the Compendium domain implements it and calls
    # down. Sanctum declares neither the host nor the Compendium domain as
    # a dependency, so a name reaching up here is an undefined module in
    # the standalone Sanctum suite — and the seam between the halves would
    # be a direct call rather than the port.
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

      # Nothing published after it: no Aqua unit, no agent, no mark and no
      # failure recorded over the athanor.
      actor = Arca.Test.Actor.in_athanor(athanor.id)
      assert {:ok, %{}} == Arca.Overlay.unit_statuses(actor, "aqua") |> own_units()
      assert {:ok, []} = Arca.AgentStorage.list(actor)
      {:ok, row} = Athanors.get(instance(), athanor.id)
      refute row.provisioned_at
      refute Athanors.provisioning_failure(row)

      # The attempt gave the athanor back, and a member holding its slot
      # fills it whole.
      assert {:ok, %{outcome: "released"}} =
               Claims.current(%Prima.Actor{instance: instance(), athanor_id: athanor.id})

      _successor = successor_slot!(slot)
      assert {:ok, %{provisioned_at: %DateTime{}}} = Filler.provision(instance(), row, in_athanor)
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

      assert {:error, :claim_lost} = Aqua.Files.Index.sync(in_athanor, claim: claim)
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
      assert {:ok, _} = Aqua.Files.Index.sync(in_athanor, claim: next)
      assert {:ok, [_ | _]} = Arca.AgentStorage.list(actor)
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
      # The fill calls back down into the identity domain for the claim,
      # so no lock of the caller's may be held across it.
      assert_received {:fill_requested, ^id, "provision", false}
    end

    # Each success is held to the entry its action declares
    # (`Prima.Operation`'s `answers`), a failed fill's record included.
    test "athanor's successes are their declared entries", %{bundle_dir: bundle_dir} do
      write_bundle!(bundle_dir)
      n = System.unique_integer([:positive])
      ctx = %{Sanctum.TestContext.local() | user_id: "github|https://github.com|creator-#{n}"}
      held = &Prima.Test.Answers.assert_answer(Sanctum.Provider, "athanor", &1, "athanor", &2)
      call = &Sanctum.Providers.Athanor.handle(ctx, Map.put(&2, "action", &1))

      failed = unfilled!(ctx.user_id, "Failed #{n}")
      {_result, _log} = with_log(fn -> Filler.provision(instance(), failed, :no_context) end)

      assert %{provisioned: false, provisioning_failure: %{step: _}} =
               held.("get", call.("get", %{"athanor" => failed.id}))

      # A person holds one athanor: the second is another person's.
      ctx = %{ctx | user_id: "github|https://github.com|creator-#{n}-held"}
      call = &Sanctum.Providers.Athanor.handle(ctx, Map.put(&2, "action", &1))
      athanor = unfilled!(ctx.user_id, "Held #{n}")
      assert %{provisioning_failure: nil} = held.("get", call.("get", %{"athanor" => athanor.id}))

      held.(
        "settings",
        call.("settings", %{"athanor" => athanor.id, "settings" => %{"held" => %{"n" => 1}}})
      )

      assert %{provisioned: true, provisioning_failure: nil} =
               held.("provision", call.("provision", %{"athanor" => athanor.id}))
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
    # is no context, which the closure's dependency read refuses by raising.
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
    test "an athanor whose keeper cannot be started is not claimed and nothing runs under it: " <>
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
      assert log =~ "#{athanor.id}: no lease keeper"
      assert log =~ "#{synced_athanor.id}: seed sync skipped"

      # No claim was taken, the filled athanor's the one its fill settled,
      # and nothing ran: no row registered, no failure recorded, nothing
      # filled.
      assert Claims.current(%Prima.Actor{instance: instance(), athanor_id: athanor.id}) ==
               {:error, :not_found}

      assert {:ok, %{entry_kind: "provision", outcome: "ready"}} =
               Claims.current(%Prima.Actor{instance: instance(), athanor_id: synced_athanor.id})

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
    assert {:error, msg} = Compendium.Pull.oci_reference_for("r:local.foo")
    assert msg =~ "local"

    assert {:ok, ref} = Compendium.Pull.oci_reference_for("r:someone.thing:1.2.3")
    assert ref =~ "someone/r/thing:1.2.3"
    assert {:error, _} = Compendium.Pull.oci_reference_for("nonsense")
  end
end
