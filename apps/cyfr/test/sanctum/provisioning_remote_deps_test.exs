# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ProvisioningRemoteDepsTest do
  @moduledoc """
  A bundle whose required closure reaches a registry. Required dependency
  work is bounded per attempt: a registry that accepts a connection and
  never answers cannot hold an athanor's fill open — the attempt stops
  within its budget, its claim settles failed with the timeout once it has
  stopped, the timeout is recorded on the row, and the next attempt
  resumes from what landed, a dependency below a partially installed
  remote reagent included. The seed sync heals a dependency an earlier
  attempt lost. An explicit retry or an install that meets an attempt in
  progress is told so, typed, without waiting; an attempt killed where it
  stands is released by its keeper.
  """
  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Arca.ProvisioningClaims, as: Claims
  alias Compendium.Provisioning, as: Filler
  alias Sanctum.Provisioning
  alias Sanctum.Tenancy.Athanors

  # A registry of two fixture reagents: `someone/r/elsewhere`, which the
  # bundle requires, and `someone/r/below`, which
  # `elsewhere` requires. Every manifest request tells the observer it
  # arrived, so a case can count who pulled. While the stall agent names a
  # repository, that repository's manifest request is accepted and held
  # until the agent stops naming it — a case that clears the stall lets
  # the pull it parked go on and finish.
  defmodule OCIRegistry do
    @behaviour Plug

    # The ceiling on a held request, well past any budget a case sets.
    @stall_ms :timer.minutes(2)
    @stall_poll_ms 25

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%Plug.Conn{request_path: path} = conn, opts) do
      case Regex.run(~r{^/v1/entries/([^/]+)/([a-z]+)/([^/]+)$}, path) do
        [_, namespace, kind, name] -> latest(conn, opts.fixtures, namespace, kind, name)
        _ -> oci(conn, path, opts)
      end
    end

    # The registry's answer for a ref with no version: the one release each
    # fixture holds is its newest eligible, and a ref with no fixture has
    # none.
    defp latest(conn, fixtures, namespace, kind, name) do
      if Map.has_key?(fixtures, "#{namespace}/#{kind}/#{name}") do
        json(conn, 200, %{
          "kind" => kind,
          "namespace_slug" => namespace,
          "name" => name,
          "version" => "1.0.0",
          "status" => "active"
        })
      else
        json(conn, 404, %{"errors" => [%{"code" => "ENTRY_NOT_FOUND"}]})
      end
    end

    defp oci(conn, path, %{fixtures: fixtures, stall: stall} = opts) do
      case Regex.run(~r{^/v2/(.+)/(manifests/[^/]+|blobs/[^/]+)$}, path) do
        [_, repo, "manifests/" <> _tag] when is_map_key(fixtures, repo) ->
          send(opts.observer, {:manifest, repo})

          if stalled?(stall, repo) do
            send(opts.observer, {:stalled, repo})
            hold(stall, repo, 0)
          end

          %{manifest: manifest, manifest_digest: digest} = fixtures[repo]

          conn
          |> Plug.Conn.put_resp_content_type(Compendium.OCI.Manifest.manifest_media_type())
          |> Plug.Conn.put_resp_header("docker-content-digest", digest)
          |> Plug.Conn.send_resp(200, manifest)

        [_, repo, "blobs/" <> digest] when is_map_key(fixtures, repo) ->
          case fixtures[repo].blobs[digest] do
            nil -> json(conn, 404, %{"errors" => [%{"code" => "BLOB_UNKNOWN"}]})
            bytes -> Plug.Conn.send_resp(conn, 200, bytes)
          end

        _ ->
          json(conn, 404, %{"errors" => [%{"code" => "NAME_UNKNOWN", "message" => path}]})
      end
    end

    defp hold(_stall, _repo, waited) when waited >= @stall_ms, do: :ok

    defp hold(stall, repo, waited) do
      if stalled?(stall, repo) do
        # sleep-ok: the registry stub's stall: it polls every 25 ms, for at most two minutes,
        # while the repo stays stalled
        Process.sleep(@stall_poll_ms)
        hold(stall, repo, waited + @stall_poll_ms)
      else
        :ok
      end
    end

    # A case that ends while a request is held takes its stall agent with
    # it; the hold ends with the case rather than outliving it.
    defp stalled?(stall, repo) do
      Agent.get(stall, & &1) == repo
    catch
      :exit, _gone -> false
    end

    defp json(conn, status, body) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(body))
    end
  end

  @repo_root Path.expand("../../../..", __DIR__)
  @wasm Cyfr.Test.Guests.wasm(:reagent)
  # The deadline a case exercising the CUT sets for itself. Every other
  # case here pulls for real against the fixture registry, so the setup
  # leaves a budget that cannot expire under suite load: a fill that
  # times out where the case expects it to finish is a flake, not a
  # finding, and the production budget is ten minutes
  # (`config/config.exs`) — nothing here may stand in for it.
  @cut_budget_ms 500
  @budget_ms 60_000

  setup tags do
    # The suite's sandbox, started once no other connection holds SQLite's
    # write lock: on a connection that has read, the first write answers
    # busy at once while another holds it, and the rollback of the case
    # before this one may still hold it.
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir = Path.join(System.tmp_dir!(), "cyfr_deadline_#{System.unique_integer([:positive])}")
    seed_dir = Path.join(test_dir, "seed")
    write_bundle!(Path.join(seed_dir, "entries"))
    File.cp_r!(Path.join(@repo_root, "seed/aqua"), Path.join(seed_dir, "aqua"))

    stall = start_supervised!({Agent, fn -> nil end})

    {:ok, server} =
      Bandit.start_link(
        plug: {OCIRegistry, %{fixtures: fixtures(), stall: stall, observer: self()}},
        ip: {127, 0, 0, 1},
        port: 0
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    keys = [
      cyfr: :oci_registry_url,
      cyfr: :registry_url,
      cyfr: :sigstore,
      cyfr: :provisioning_required_pull_budget_ms
    ]

    prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_dir})
    Prima.Test.Env.put_app_env(:arca, :seed_path, seed_dir)
    # `localhost:` is the one host the OCI reference layer maps to http.
    Application.put_env(:cyfr, :oci_registry_url, "localhost:#{port}")
    # The same stub answers the REST API, which names each ref's release.
    Application.put_env(:cyfr, :registry_url, "127.0.0.1:#{port}")
    # A cosign on PATH would try to verify; point it at nothing so it fails fast.
    Application.put_env(:cyfr, :sigstore, verification: :keyed, key_path: "/nonexistent")
    Application.put_env(:cyfr, :provisioning_required_pull_budget_ms, @budget_ms)

    on_exit(fn ->
      for {{app, key}, value} <- prev do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end

      File.rm_rf!(test_dir)
      Process.exit(server, :normal)
    end)

    # A fill a case starts runs in the background under the paths and the
    # registry above: it stops before they are put back.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    n = System.unique_integer([:positive])

    ctx =
      Sanctum.Context.build(
        instance: instance(),
        user_id: "github|https://github.com|deadline-#{n}",
        athanor_id: Sanctum.TestContext.athanor_id(),
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true
      )

    {:ok, slugs} = Athanors.person_slugs(nil, "Deadline #{n}")

    {:ok, athanor} =
      Athanors.create_personal(
        instance(),
        %{name: "Deadline #{n}", owner_user_id: ctx.user_id, created_by: ctx.user_id},
        slugs
      )

    {:ok, ctx: %{ctx | athanor_id: athanor.id}, athanor: athanor, stall: stall}
  end

  test "a remote dependency of a stale fill cannot overwrite its successor after slot regain",
       %{ctx: ctx, athanor: athanor, stall: stall} do
    :ok = Cyfr.Test.Lease.keep!()
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
    node = "remote-regain-#{System.unique_integer([:positive])}"
    {:ok, original} = Arca.ControlPlane.take(instance(), node, 60_000)
    :ok = Arca.ControlPlane.declare_open(instance())
    Agent.update(stall, fn _ -> "someone/r/elsewhere" end)
    old_fill = Task.async(fn -> Provisioning.provision(instance(), athanor, ctx) end)

    on_exit(fn ->
      if Process.alive?(old_fill.pid) do
        ref = Process.monitor(old_fill.pid)
        Process.exit(old_fill.pid, :kill)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        after
          5_000 -> :ok
        end
      end
    end)

    assert_receive {:stalled, "someone/r/elsewhere"}, 15_000
    actor = Sanctum.Context.actor(ctx)
    {:ok, held} = Claims.current(actor)

    import Ecto.Query, only: [from: 2]

    {1, _} =
      Arca.Repo.update_all(Arca.Schemas.Lease,
        set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

    {:ok, successor} = Arca.ControlPlane.take(instance(), node, 60_000)
    :ok = Arca.ControlPlane.declare_open(instance())
    assert successor.generation > original.generation

    {1, _} =
      Arca.Repo.update_all(
        from(c in Arca.Schemas.ProvisioningClaim, where: c.athanor_id == ^athanor.id),
        set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

    {:ok, next} = Provisioning.take_claim(instance(), athanor.id, "first_need")
    assert next.fence > held.fence
    unit = ["entries", "someone", "r", "elsewhere", "1.0.0"]

    assert {:ok, _} =
             Arca.Overlay.commit_unit(
               actor,
               unit,
               {:files,
                [
                  {["cyfr-manifest.json"], ~s({"customized":true})},
                  {["reagent.wasm"], "SUCCESSOR-BYTES"}
                ]},
               cap: :exempt
             )

    {root, key} = Arca.Storage.UnitLocator.unit_key(unit)
    {:ok, theirs} = Arca.StorageUnits.current(actor, root, key)

    {1, _} =
      Arca.Repo.update_all(Arca.Schemas.Lease,
        set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

    {:ok, regained} = Arca.ControlPlane.take(instance(), node, 60_000)
    :ok = Arca.ControlPlane.declare_open(instance())
    assert regained.generation > successor.generation
    Agent.update(stall, fn _ -> nil end)
    result = Task.await(old_fill, 30_000)
    {:ok, current} = Arca.StorageUnits.current(actor, root, key)
    {:ok, bytes} = Arca.get(actor, unit ++ ["reagent.wasm"])

    assert {current.current_revision, bytes} == {theirs.current_revision, "SUCCESSOR-BYTES"},
           "old fill returned #{inspect(result)}; revision changed: " <>
             "#{current.current_revision != theirs.current_revision}; " <>
             "served remote fixture bytes: #{bytes == @wasm}"

    # The old fill's pull commits nothing, and the fill then writes nothing
    # for the athanor: it answers as an attempt that lost it.
    assert result == {:error, :provisioning_busy}
  end

  test "a stale fill cannot replace its successor entry row after committing its unit",
       %{ctx: ctx, athanor: athanor, stall: stall} do
    :ok = Cyfr.Test.Lease.keep!()
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
    node = "remote-regain-#{System.unique_integer([:positive])}"
    {:ok, original} = Arca.ControlPlane.take(instance(), node, 60_000)
    :ok = Arca.ControlPlane.declare_open(instance())
    Agent.update(stall, fn _ -> "someone/r/elsewhere" end)
    actor = Sanctum.Context.actor(ctx)
    unit = ["entries", "someone", "r", "elsewhere", "1.0.0"]
    {root, key} = Arca.Storage.UnitLocator.unit_key(unit)
    observer = self()
    handler = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok =
      :telemetry.attach(
        handler,
        Arca.StorageProjectionChanges.event(),
        fn _, _, metadata, _ ->
          if metadata.athanor_id == athanor.id and metadata.root == "entries" and
               metadata.ready and
               match?({:ok, _}, Arca.StorageUnits.current(actor, root, key)) do
            send(observer, {:published_before_row, self()})

            receive do
              :continue_row -> :ok
            after
              15_000 -> raise "review barrier was not released"
            end
          end
        end,
        nil
      )

    old_fill = Task.async(fn -> Provisioning.provision(instance(), athanor, ctx) end)

    on_exit(fn ->
      if Process.alive?(old_fill.pid) do
        ref = Process.monitor(old_fill.pid)
        Process.exit(old_fill.pid, :kill)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        after
          5_000 -> :ok
        end
      end
    end)

    assert_receive {:stalled, "someone/r/elsewhere"}, 15_000
    actor = Sanctum.Context.actor(ctx)
    {:ok, held} = Claims.current(actor)
    Agent.update(stall, fn _ -> nil end)
    assert_receive {:published_before_row, old_pull}, 15_000
    :ok = :telemetry.detach(handler)

    import Ecto.Query, only: [from: 2]

    {1, _} =
      Arca.Repo.update_all(Arca.Schemas.Lease,
        set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

    {:ok, successor} = Arca.ControlPlane.take(instance(), node, 60_000)
    :ok = Arca.ControlPlane.declare_open(instance())
    assert successor.generation > original.generation

    {1, _} =
      Arca.Repo.update_all(
        from(c in Arca.Schemas.ProvisioningClaim, where: c.athanor_id == ^athanor.id),
        set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

    {:ok, next} = Provisioning.take_claim(instance(), athanor.id, "first_need")
    assert next.fence > held.fence
    {:ok, manifest} = Arca.get(actor, unit ++ ["cyfr-manifest.json"])

    metadata = %{
      name: "elsewhere",
      version: "1.0.0",
      publisher: "someone",
      description: "SUCCESSOR-ROW",
      manifest: manifest
    }

    assert {:ok, _} =
             Compendium.Registry.publish_bytes(ctx, @wasm, metadata,
               allow_overwrite: true,
               unit_files: Cyfr.Test.Guests.unit_files(:reagent),
               origin: :remote,
               source: "oci",
               claim: %{owner: next.owner, fence: next.fence, slot: next.slot}
             )

    {:ok, theirs} = Arca.StorageUnits.current(actor, root, key)

    {:ok, successor_row} =
      Arca.EntryStorage.get_entry(actor, "elsewhere", "1.0.0", "someone", "r")

    assert successor_row.description == "SUCCESSOR-ROW"

    {1, _} =
      Arca.Repo.update_all(Arca.Schemas.Lease,
        set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

    {:ok, regained} = Arca.ControlPlane.take(instance(), node, 60_000)
    :ok = Arca.ControlPlane.declare_open(instance())
    assert regained.generation > successor.generation
    send(old_pull, :continue_row)
    result = Task.await(old_fill, 30_000)
    {:ok, current} = Arca.StorageUnits.current(actor, root, key)
    assert current.current_revision == theirs.current_revision

    {:ok, current_row} =
      Arca.EntryStorage.get_entry(actor, "elsewhere", "1.0.0", "someone", "r")

    assert current_row.description == "SUCCESSOR-ROW",
           "old fill returned #{inspect(result)}; row now says #{inspect(current_row.description)}"
  end

  test "a stale fill's refused row cleans up nothing its successor published",
       %{ctx: ctx, athanor: athanor} do
    :ok = Cyfr.Test.Lease.keep!()
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
    node = "remote-cleanup-#{System.unique_integer([:positive])}"
    {:ok, original} = Arca.ControlPlane.take(instance(), node, 60_000)
    :ok = Arca.ControlPlane.declare_open(instance())
    {:ok, held} = Provisioning.take_claim(instance(), athanor.id, "first_need")
    actor = Sanctum.Context.actor(ctx)
    unit = ["entries", "someone", "r", "cleanup", "1.0.0"]
    {root, key} = Arca.Storage.UnitLocator.unit_key(unit)
    observer = self()
    handler = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(handler) end)

    # The old attempt's publish parks once its unit is committed and ready,
    # before its row is written. The row it then writes is refused — the
    # successor's row stands by then, and this publish may not overwrite
    # one — which is what sends it to clean its unit up.
    :ok =
      :telemetry.attach(
        handler,
        Arca.StorageProjectionChanges.event(),
        fn _, _, metadata, _ ->
          if metadata.athanor_id == athanor.id and metadata.root == "entries" and
               metadata.ready and self() != observer and
               match?({:ok, _}, Arca.StorageUnits.current(actor, root, key)) do
            :telemetry.detach(handler)
            send(observer, {:published_before_row, self()})

            receive do
              :continue_row -> :ok
            after
              15_000 -> raise "the barrier was not released"
            end
          end
        end,
        nil
      )

    metadata = fn description, manifest ->
      %{
        name: "cleanup",
        version: "1.0.0",
        publisher: "someone",
        description: description,
        manifest: Jason.encode!(manifest)
      }
    end

    manifest = %{"name" => "cleanup", "version" => "1.0.0"}

    old_publish =
      Task.async(fn ->
        Compendium.Registry.publish_bytes(ctx, @wasm, metadata.("STALE", manifest),
          allow_overwrite: false,
          unit_files: Cyfr.Test.Guests.unit_files(:reagent),
          origin: :remote,
          source: "oci",
          claim: %{owner: held.owner, fence: held.fence, slot: held.slot}
        )
      end)

    on_exit(fn ->
      if Process.alive?(old_publish.pid), do: Process.exit(old_publish.pid, :kill)
    end)

    assert_receive {:published_before_row, old_pid}, 15_000

    import Ecto.Query, only: [from: 2]

    lapse_slot = fn ->
      {1, _} =
        Arca.Repo.update_all(Arca.Schemas.Lease,
          set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
        )
    end

    # A successor takes the slot and the athanor and publishes the unit and
    # its row.
    lapse_slot.()
    {:ok, successor} = Arca.ControlPlane.take(instance(), node, 60_000)
    :ok = Arca.ControlPlane.declare_open(instance())
    assert successor.generation > original.generation

    {1, _} =
      Arca.Repo.update_all(
        from(c in Arca.Schemas.ProvisioningClaim, where: c.athanor_id == ^athanor.id),
        set: [lease_until: DateTime.add(DateTime.utc_now(), -60, :second)]
      )

    {:ok, next} = Provisioning.take_claim(instance(), athanor.id, "first_need")
    assert next.fence > held.fence

    assert {:ok, _} =
             Compendium.Registry.publish_bytes(ctx, @wasm, metadata.("SUCCESSOR-ROW", manifest),
               allow_overwrite: true,
               unit_files: Cyfr.Test.Guests.unit_files(:reagent),
               origin: :remote,
               source: "oci",
               claim: %{owner: next.owner, fence: next.fence, slot: next.slot}
             )

    {:ok, theirs} = Arca.StorageUnits.current(actor, root, key)

    # The old member wins a newer slot back, and its publish resumes.
    lapse_slot.()
    {:ok, regained} = Arca.ControlPlane.take(instance(), node, 60_000)
    :ok = Arca.ControlPlane.declare_open(instance())
    assert regained.generation > successor.generation
    send(old_pid, :continue_row)
    result = Task.await(old_publish, 30_000)

    assert {:ok, %{current_revision: revision}} = Arca.StorageUnits.current(actor, root, key)

    assert revision == theirs.current_revision,
           "old publish returned #{inspect(result)}; the successor's unit was retired"

    assert {:ok, @wasm} = Arca.get(actor, unit ++ ["reagent.wasm"])

    assert {:ok, %{description: "SUCCESSOR-ROW"}} =
             Arca.EntryStorage.get_entry(actor, "cleanup", "1.0.0", "someone", "r")

    assert {:error, _} = result
  end

  test "a stalled required pull ends within its budget, releases coordination, and the next attempt completes the closure",
       %{ctx: ctx, athanor: athanor, stall: stall} do
    Agent.update(stall, fn _ -> "someone/r/below" end)
    Application.put_env(:cyfr, :provisioning_required_pull_budget_ms, @cut_budget_ms)

    # The attempt runs in the background and settles failed: bounded by
    # the budget plus the seed scan and one answered pull, never by the
    # transport's own minutes-long patience.
    started = System.monotonic_time(:millisecond)

    assert {:ok, :failed} =
             Cyfr.Test.Fill.settled!(athanor.id, fn -> Provisioning.start_provisioning(ctx) end)

    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed < 10 * @cut_budget_ms

    {:ok, athanor} = Athanors.get(instance(), athanor.id)
    refute athanor.provisioned_at

    assert %{step: "closure", detail: detail} = Athanors.provisioning_failure(athanor)

    assert detail =~ "timeout"

    # What landed before the cut stays; what was cut is not there.
    assert {:ok, _} = Compendium.Registry.get_latest(ctx, "elsewhere", "someone", "r")

    assert {:error, :not_found} =
             Compendium.Registry.get_latest(ctx, "below", "someone", "r")

    # The deadline settled the claim: failed, saying where and why, and no
    # longer standing — the retry below takes the athanor at once.
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}
    assert {:ok, %{outcome: "failed", outcome_detail: settled} = claim} = Claims.current(actor)
    assert settled =~ "closure"
    assert settled =~ "timeout"
    refute Claims.live?(instance(), claim)

    # The registry answers again: the explicit retry reads the installed
    # remote reagent's manifest, finds the dependency below it, and
    # finishes the closure.
    Agent.update(stall, fn _ -> nil end)

    assert {:ok, %{provisioned_at: %DateTime{}}} =
             Provisioning.provision(instance(), athanor, ctx)

    assert {:ok, _} = Compendium.Registry.get_latest(ctx, "below", "someone", "r")
  end

  test "a sign-in mints nothing early while a shipped reagent's optional dependency is " <>
         "missing: the fill pulls it and mints that reagent's consent over its whole closure",
       %{ctx: ctx, athanor: athanor} do
    # A shipped reagent that declares the registry's `below` optional.
    # Minted before the pull, its consent would hold a closure without
    # `below`; the pull moves that shape, and a revision admits only nodes
    # the seed ships, so the fill's last walk could not mint it.
    opt =
      Path.join([Application.get_env(:arca, :seed_path), "entries", "local", "r"])
      |> Path.join("opt/1.0.0")

    Cyfr.Test.Guests.lay!(opt, :reagent)

    File.write!(
      Path.join(opt, "cyfr-manifest.json"),
      Jason.encode!(%{
        "name" => "opt",
        "version" => "1.0.0",
        "caps" => %{"egress" => %{"domains" => []}},
        "dependencies" => %{
          "static" => [%{"ref" => "r:someone.below", "optional" => true}]
        }
      })
    )

    assert {:ok, :ready} =
             Cyfr.Test.Fill.settled!(athanor.id, fn ->
               Provisioning.after_sign_in(instance(), ctx.user_id)
             end)

    {:ok, filled} = Athanors.get(instance(), athanor.id)
    assert %DateTime{} = filled.provisioned_at, inspect(Athanors.provisioning_failure(filled))

    actor = Sanctum.Context.actor(ctx)
    {:ok, [profile]} = Arca.ProfileStorage.list_for_source(actor, "r:local.opt")
    {:ok, head, _refs} = Arca.ConsentStorage.get_head(actor, profile.id)
    assert {head.revision, head.granted_via} == {1, "bootstrap"}

    assert head.resolved_policy
           |> Jason.decode!()
           |> Map.fetch!("nodes")
           |> Map.keys()
           |> Enum.sort() ==
             ["r:local.opt", "r:someone.below"]
  end

  describe "the registry half's consent walk" do
    # The bundle's `foo` declares no dependency, so the first walk mints
    # every source the seed ships.
    setup do
      [Application.get_env(:arca, :seed_path), "entries/local/r/foo/1.0.0/cyfr-manifest.json"]
      |> Path.join()
      |> File.write!(
        Jason.encode!(%{
          "name" => "foo",
          "version" => "1.0.0",
          "caps" => %{"egress" => %{"domains" => []}}
        })
      )

      :ok
    end

    test "stands on the first when the first minted every source and nothing was pulled",
         %{ctx: ctx, athanor: athanor} do
      {filled, walks} = walks(fn -> Provisioning.provision(instance(), athanor, ctx) end)

      assert {:ok, %{provisioned_at: %DateTime{}}} = filled
      assert walks == 1
      refute_received {:manifest, _repo}
      assert_minted(ctx, "r:local.foo")
    end

    test "runs again when a pull landed an entry, though the first minted every source",
         %{ctx: ctx, athanor: athanor} do
      # An entry the athanor already holds whose own dependency is missing,
      # as a closure cut short leaves it: the fill's required pull lands
      # `below`.
      :ok = Arca.ensure_roots(Sanctum.Context.actor(ctx))

      assert %{failed: [], pulled: [_, _]} =
               Compendium.Pull.ensure_published_deps(ctx, ["r:someone.elsewhere"])

      {:ok, below} = Compendium.Registry.get_latest(ctx, "below", "someone", "r")

      :ok =
        Arca.EntryStorage.delete_entry(
          Sanctum.Context.actor(ctx),
          "below",
          below.version,
          "someone",
          "r"
        )

      drain_manifests()
      {filled, walks} = walks(fn -> Provisioning.provision(instance(), athanor, ctx) end)

      assert {:ok, %{provisioned_at: %DateTime{}}} = filled
      assert_received {:manifest, "someone/r/below"}
      assert {:ok, _} = Compendium.Registry.get_latest(ctx, "below", "someone", "r")
      assert walks == 2
      assert_minted(ctx, "r:local.foo")
    end
  end

  # What `fun` answers, and how many consent walks it ran: each a call of
  # `Sanctum.Provisioning.bootstrap_consents/2`, traced. It runs in a task
  # of its own, since a process is never its own tracer.
  defp walks(fun) do
    mfa = {Provisioning, :bootstrap_consents, 2}
    task = Task.async(fn -> receive(do: (:go -> fun.())) end)
    1 = :erlang.trace_pattern(mfa, true, [])
    1 = :erlang.trace(task.pid, true, [:call])

    try do
      send(task.pid, :go)
      result = Task.await(task, 60_000)
      ref = :erlang.trace_delivered(:all)
      assert_receive {:trace_delivered, :all, ^ref}, 5_000
      {result, count_walks(0)}
    after
      :erlang.trace_pattern(mfa, false, [])
    end
  end

  defp count_walks(n) do
    receive do
      {:trace, _pid, :call, {Provisioning, :bootstrap_consents, _args}} -> count_walks(n + 1)
    after
      0 -> n
    end
  end

  defp assert_minted(ctx, source) do
    actor = Sanctum.Context.actor(ctx)
    assert {:ok, [profile]} = Arca.ProfileStorage.list_for_source(actor, source)

    assert {:ok, %{granted_via: "bootstrap"}, _refs} =
             Arca.ConsentStorage.get_head(actor, profile.id)
  end

  test "the seed sync heals a dependency an earlier attempt lost", %{ctx: ctx, athanor: athanor} do
    {:ok, athanor} = Provisioning.provision(instance(), athanor, ctx)
    assert %DateTime{} = athanor.provisioned_at, inspect(Athanors.settings(athanor))

    # A transient outage at an earlier sync leaves one dependency of the
    # closure unpulled; dropping its row is exactly that state. The next
    # boot registers no new bundle versions, and the closure still heals.
    {:ok, below} = Compendium.Registry.get_latest(ctx, "below", "someone", "r")

    :ok =
      Arca.EntryStorage.delete_entry(
        Sanctum.Context.actor(ctx),
        "below",
        below.version,
        "someone",
        "r"
      )

    assert {:error, :not_found} =
             Compendium.Registry.get_latest(ctx, "below", "someone", "r")

    assert :ok = Filler.sync_seeds(instance())
    assert {:ok, _} = Compendium.Registry.get_latest(ctx, "below", "someone", "r")
  end

  test "two members on one athanor's first touch: one fills it, the other pulls nothing and is told which case it is",
       %{ctx: ctx, athanor: athanor, stall: stall} do
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}

    # The first member's attempt holds the athanor's claim and is parked in
    # its required pull. It runs in a process of its own so the second
    # member's touch happens beside it, as two members' would.
    Agent.update(stall, fn _ -> "someone/r/elsewhere" end)
    first = Task.async(fn -> Provisioning.provision(instance(), athanor, ctx) end)
    assert_receive {:stalled, "someone/r/elsewhere"}, 10_000
    drain_manifests()

    # The second member's first touch of the same athanor. It is told the
    # athanor is being filled — not that it failed, and not silence — and
    # it asks the registry for nothing: one claim, one closure walk.
    assert {:error, :provisioning_busy} = Provisioning.provision(instance(), athanor, ctx)
    assert Provisioning.status(ctx) == :filling
    assert {:ok, %{fence: 1, outcome: nil}} = Claims.current(actor)
    refute_receive {:manifest, _repo}, 300

    # And the difference matters to the caller: busy is not the typed
    # failure a fill that ran and stopped would have answered.
    assert {:error, :not_provisioned} =
             Sanctum.Providers.Athanor.handle(ctx, %{"action" => "provision"})

    # The first member goes on and fills it, under the claim it never lost.
    Agent.update(stall, fn _ -> nil end)
    assert {:ok, %{provisioned_at: %DateTime{}}} = Task.await(first, 60_000)
    assert {:ok, %{fence: 1, outcome: "ready"}} = Claims.current(actor)
    assert {:ok, _} = Compendium.Registry.get_latest(ctx, "below", "someone", "r")
  end

  test "an explicit retry that meets a running attempt is told it is in progress, at once",
       %{ctx: ctx, athanor: athanor} do
    # Another caller's attempt holds the claim — a background fill in
    # flight. The explicit verb does not queue behind it.
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}
    {:ok, _held} = Claims.claim(actor, "boot_elsewhere/own_held", "first_need", 60_000, :none)

    started = System.monotonic_time(:millisecond)
    assert {:error, :provisioning_busy} = Provisioning.provision(instance(), athanor, ctx)
    assert System.monotonic_time(:millisecond) - started < 1_000

    # The verb renders it as the same typed answer a turn gives while the
    # athanor is being prepared — in progress, not a failure.
    assert {:error, :not_provisioned} =
             Sanctum.Providers.Athanor.handle(ctx, %{"action" => "provision"})
  end

  describe "a background fill in flight" do
    # The fill is a task here, as it is in a deployment, and its required
    # pull stalls on the registry until the attempt's deadline — long enough
    # to race it.
    setup %{stall: stall} do
      Application.put_env(:cyfr, :provisioning_required_pull_budget_ms, 3_000)

      # A fill or a pull still running when the paths are restored would
      # work against the repository's own trees.
      Cyfr.Test.Sandbox.stop_work_on_exit()

      Agent.update(stall, fn _ -> "someone/r/elsewhere" end)
      :ok
    end

    test "an explicit retry and an install are told busy at once; the deadline settles it failed, and readers back off",
         %{ctx: ctx, athanor: athanor} do
      actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}

      # The reader answers and the fill goes on without it: the fill it
      # started still stands after the answer, unsettled, where a reader
      # that waited for it would have come back only once its deadline
      # settled it failed.
      assert {:error, :not_provisioned} = Provisioning.ready(ctx)

      wait_until(fn -> Provisioning.status(ctx) == :filling end, 5_000, "the fill to claim")
      assert {:ok, %{entry_kind: "first_need", fence: 1, outcome: nil}} = Claims.current(actor)

      # Racing it: the explicit retry, the verb over it, and an install —
      # each refused without waiting, none of them touching the claim.
      started = System.monotonic_time(:millisecond)
      assert {:error, :provisioning_busy} = Provisioning.provision(instance(), athanor, ctx)

      assert {:error, :not_provisioned} =
               Sanctum.Providers.Athanor.handle(ctx, %{"action" => "provision"})

      assert {:error, :provisioning_busy} =
               Filler.install_shipped(ctx, "r:local.foo")

      assert System.monotonic_time(:millisecond) - started < 2_000

      # And more readers add nothing.
      for _ <- 1..5, do: assert({:error, :not_provisioned} = Provisioning.ready(ctx))
      assert {:ok, %{fence: 1, outcome: nil}} = Claims.current(actor)

      # The deadline expires: the attempt settles its claim failed, with
      # where and why, and records the same on the row.
      wait_until(
        fn -> match?({:ok, %{outcome: "failed"}}, Claims.current(actor)) end,
        15_000,
        "the deadline to settle the claim"
      )

      assert {:ok, %{fence: 1, outcome_detail: detail}} = Claims.current(actor)
      assert detail =~ "closure"
      assert detail =~ "timeout"

      wait_until(
        fn ->
          {:ok, row} = Athanors.get(instance(), athanor.id)
          Athanors.provisioning_failure(row) != nil
        end,
        5_000,
        "the failure to reach the row"
      )

      # The fill's task and its keeper end before this test, which owns their
      # database connection, does.
      wait_until(
        fn -> Task.Supervisor.children(Sanctum.ProvisioningSupervisor) == [] end,
        5_000,
        "the fill's task and its keeper to end"
      )

      # A reader sees the failure and starts nothing for a minute.
      assert Provisioning.status(ctx) == :failed
      for _ <- 1..3, do: assert({:error, :not_provisioned} = Provisioning.ready(ctx))
      assert {:ok, %{fence: 1, outcome: "failed"}} = Claims.current(actor)
    end

    test "an attempt killed where it stands is released by its keeper, once its pull has stopped",
         %{ctx: ctx, athanor: athanor} do
      actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}
      before = MapSet.new(Task.Supervisor.children(Compendium.ProvisioningSupervisor))

      # An explicit attempt, so the process to kill is known: it stalls in
      # its required pull, holding the claim.
      attempt = spawn(fn -> Provisioning.provision(instance(), athanor, ctx) end)

      wait_until(fn -> Provisioning.status(ctx) == :filling end, 5_000, "the attempt to claim")
      assert {:ok, %{entry_kind: "provision", fence: 1} = held} = Claims.current(actor)

      # Killed once it is parked in the pull, not before: the claim is
      # visible while the attempt still has queries to run, and a process
      # killed inside one takes the shared sandbox connection with it.
      assert_receive {:stalled, "someone/r/elsewhere"}, 5_000

      # The pull runs beside the attempt, not inside it — unlinked, so its
      # crash stays its own — which is exactly what could outlive the
      # attempt and go on writing into an athanor a successor holds.
      wait_until(fn -> started_beside(before) != nil end, 5_000, "the pull to be running")
      pull = started_beside(before)

      # Killed: no `after` runs, so nothing in the attempt lets go. What
      # gives the claim back as `released` is its keeper; a lease that ran
      # out would leave the row unsettled.
      Process.exit(attempt, :kill)

      wait_until(
        fn -> match?({:ok, %{outcome: "released"}}, Claims.current(actor)) end,
        10_000,
        "the keeper to release the dead attempt's claim"
      )

      # The claim came back only once the pull had stopped: a successor
      # taking the athanor now is not racing a predecessor still writing to
      # it.
      refute Process.alive?(pull)

      # Nothing was marked or recorded for it, and nothing half-landed:
      # the athanor is unfilled, not partly filled.
      {:ok, row} = Athanors.get(instance(), athanor.id)
      refute row.provisioned_at
      refute Athanors.provisioning_failure(row)
      assert Provisioning.status(ctx) == :unfilled

      assert {:ok, []} =
               Arca.ProfileStorage.list_for_source(
                 Arca.Test.Actor.in_athanor(athanor.id),
                 "r:local.foo"
               )

      # The athanor is free: the next claim is a new attempt at the next
      # fence, and the dead one's writes would be stale.
      assert {:ok, %{fence: 2}} =
               Claims.claim(actor, "boot_elsewhere/next", "provision", 1_000, :none)

      assert :stale = Claims.settle(actor, held.owner, held.fence, "ready", nil, :none)
    end

    # The one process the attempt started beside itself, measured as a
    # delta: the supervisor is shared, and an absolute reading would be
    # about whatever else the suite left running.
    defp started_beside(before) do
      Compendium.ProvisioningSupervisor
      |> Task.Supervisor.children()
      |> Enum.reject(&MapSet.member?(before, &1))
      |> case do
        [pid] -> pid
        _none_or_several -> nil
      end
    end
  end

  # Manifest requests the case has already accounted for. A `refute` about
  # who pulled next must not read a pull that has already been asserted.
  defp drain_manifests do
    receive do
      {:manifest, _repo} -> drain_manifests()
    after
      0 -> :ok
    end
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # ---- fixtures ---------------------------------------------------------------

  # The bundle: one local reagent that requires `r:someone.elsewhere`.
  defp write_bundle!(bundle_dir) do
    src = Path.join([bundle_dir, "local", "r", "foo", "1.0.0"])
    Cyfr.Test.Guests.lay!(src, :reagent)

    manifest = %{
      "name" => "foo",
      "version" => "1.0.0",
      "caps" => %{"egress" => %{"domains" => []}},
      "dependencies" => %{
        "static" => [%{"ref" => "r:someone.elsewhere", "optional" => false}]
      }
    }

    File.write!(Path.join(src, "cyfr-manifest.json"), Jason.encode!(manifest))
  end

  # `elsewhere` requires `below`; `below` requires nothing.
  defp fixtures do
    # The guest's WIT folder as an entry's WIT layer: its files relative to
    # the folder, in a tar+gzip archive.
    {:ok, wit} =
      Compendium.Archive.create_tar_gz(
        for {[_wit | rel], bytes} <- Cyfr.Test.Guests.unit_files(:reagent),
            do: {String.to_charlist(Path.join(rel)), bytes}
      )

    Map.new(["elsewhere", "below"], fn name ->
      static =
        if name == "elsewhere",
          do: [%{"ref" => "r:someone.below", "optional" => false}],
          else: []

      config =
        Jason.encode!(%{
          "name" => name,
          "version" => "1.0.0",
          "publisher" => "someone",
          "description" => "#{name} (fixture)",
          "dependencies" => %{"static" => static},
          "caps" => %{"egress" => %{"domains" => []}}
        })

      # A pull derives the functions from the WIT folder and the component
      # (`Compendium.Registry`); the functions layer is the registry's index,
      # which no pull reads.
      functions = Jason.encode!([])

      {:ok, manifest_json, config_digest, wasm_digest} =
        Compendium.OCI.Manifest.build(config, @wasm, "r", %{},
          functions_bytes: functions,
          wit_bytes: wit
        )

      {"someone/r/#{name}",
       %{
         manifest: manifest_json,
         manifest_digest: Prima.Digest.sha256(manifest_json),
         blobs: %{
           config_digest => config,
           wasm_digest => @wasm,
           Prima.Digest.sha256(functions) => functions,
           Prima.Digest.sha256(wit) => wit
         }
       }}
    end)
  end
end
