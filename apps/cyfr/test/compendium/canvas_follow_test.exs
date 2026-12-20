# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.CanvasFollowTest do
  @moduledoc """
  A shipped canvas nobody changed follows the release
  (`Compendium.Canvas.follows/2`, `Compendium.Provisioning.sync_seeds/1`):
  the boot's seed sync pulls its newest shipped version as Update pulls
  it, and the shell's trial moves the person onto it; until then it is
  offered as a plain Update. One the person changed, a version written
  (`allocated`) or a restore standing, is kept and offered as changed
  (`Compendium.Canvas.offers/2`), across every start; one whose versions
  cannot be read neither follows nor is said to be changed; a newer
  own version is neither offered nor followed; a canvas the athanor lacks
  is offered to install as before. A write or a restore landing between
  the decision and the copy's commit keeps the copy out; a second start
  pulls nothing again; a followed version whose trial fails leaves the
  person on the working one.
  """

  # Writes the storage and seed paths and the platform settings, each put
  # back when the case ends; the seed sync walks every filled athanor.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.CanvasVersions
  alias Arca.Schemas.StorageCommit
  alias Compendium.Canvas

  @repo_tinctures Path.expand("../../../../seed/entries/local/t", __DIR__)
  @shipped "0.15.5"
  @next "0.15.6"
  @key Prima.EntryRef.canvas_key("local", "canvas")

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Arca.Cache.init()

    base = Path.join(System.tmp_dir!(), "canvas_follow_#{System.unique_integer([:positive])}")
    seed = Path.join(base, "seed")
    File.mkdir_p!(Path.join(seed, "entries/local/t"))
    on_exit(fn -> File.rm_rf!(base) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Prima.Test.Env.put_app_env(:arca, :seed_path, seed)
    # No registry answers here: the sync's dependency pulls find nothing missing.
    Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:19")
    Cyfr.Test.Sandbox.stop_work_on_exit()

    settings!()
    ctx = person_ctx!()
    _filled = Sanctum.TestContext.ready!(ctx.athanor_id)

    {:ok, seed: seed, ctx: ctx, actor: Sanctum.Context.actor(ctx)}
  end

  describe "a canvas never changed" do
    test "follows the release at the next start, as Update pulls it, and is no offer once held",
         %{seed: seed, ctx: ctx, actor: actor} do
      ship!(seed, "canvas", @shipped)
      fill!(ctx)
      versions!(ctx, %{working: @shipped})

      next_release!(seed, "canvas", @shipped, @next)

      # Before the start the canvas follows, and Preferences still offers
      # it as a plain Update, in case its copy is refused there.
      assert [%{name: "canvas", version: @next, held: @shipped, changed: false}] =
               Canvas.offers(ctx, rows!(ctx))

      assert {:ok, %{follow: [{%{name: "canvas", version: @next, held: @shipped}, _rev}]}} =
               Canvas.follows(ctx, rows!(ctx))

      %{document: before, revision: revision} = versions_now!(ctx)

      assert :ok = Compendium.Provisioning.sync_seeds(Arca.Test.SuiteBoot.instance())

      # The release's version is installed and registered beside the one
      # the person stands on; which version opens is still the trial's.
      assert {:ok, :shipped} = Arca.Overlay.unit_status(actor, version_dir(@next))
      assert Enum.any?(rows!(ctx), &(&1.name == "canvas" and &1.version == @next))
      assert {:ok, :own} = Arca.Overlay.unit_status(actor, version_dir(@shipped))
      assert %{document: ^before, revision: ^revision} = versions_now!(ctx)
      assert Prism.CanvasValidation.needed?(before, @next)

      assert Canvas.offers(ctx, rows!(ctx)) == []
      assert {:ok, %{follow: []}} = Canvas.follows(ctx, rows!(ctx))
    end

    test "a second start pulls nothing again", %{seed: seed, ctx: ctx} do
      ship!(seed, "canvas", @shipped)
      fill!(ctx)
      next_release!(seed, "canvas", @shipped, @next)

      assert :ok = Compendium.Provisioning.sync_seeds(Arca.Test.SuiteBoot.instance())
      assert commits!(ctx, @next) == 1

      assert :ok = Compendium.Provisioning.sync_seeds(Arca.Test.SuiteBoot.instance())
      assert commits!(ctx, @next) == 1
    end

    test "a followed version whose trial fails leaves the person on the working one",
         %{seed: seed, ctx: ctx} do
      ship!(seed, "canvas", @shipped)
      fill!(ctx)
      {:ok, _} = activate(ctx, @shipped, "ready")
      next_release!(seed, "canvas", @shipped, @next)
      assert :ok = Compendium.Provisioning.sync_seeds(Arca.Test.SuiteBoot.instance())

      assert {:ok, %{activated: false, document: document}} = activate(ctx, @next, "died")
      assert %{working: @shipped, failed: %{version: @next, outcome: "died"}} = document
      refute Prism.CanvasValidation.needed?(document, @next)
    end
  end

  describe "a canvas the person changed is kept and offered" do
    test "a version written of it", %{seed: seed, ctx: ctx, actor: actor} do
      ship!(seed, "canvas", @shipped)
      fill!(ctx)
      versions!(ctx, %{working: @shipped, allocated: "0.15.50"})
      next_release!(seed, "canvas", @shipped, @next)

      assert :ok = Compendium.Provisioning.sync_seeds(Arca.Test.SuiteBoot.instance())

      assert {:ok, :available} = Arca.Overlay.unit_status(actor, version_dir(@next))

      assert [%{name: "canvas", version: @next, held: @shipped, changed: true}] =
               Canvas.offers(ctx, rows!(ctx))
    end

    test "a restore standing, across every later start", %{seed: seed, ctx: ctx, actor: actor} do
      ship!(seed, "canvas", "0.15.3")
      ship!(seed, "canvas", @shipped)
      fill!(ctx)
      # The person went back from 0.15.5 to 0.15.3 on purpose.
      versions!(ctx, %{working: "0.15.3", kept: @shipped})
      File.rm_rf!(Path.join([seed, "entries/local/t/canvas/0.15.3"]))
      next_release!(seed, "canvas", @shipped, @next)

      for _start <- 1..2 do
        assert :ok = Compendium.Provisioning.sync_seeds(Arca.Test.SuiteBoot.instance())
        assert {:ok, :available} = Arca.Overlay.unit_status(actor, version_dir(@next))
      end

      assert [%{name: "canvas", version: @next, changed: true}] = Canvas.offers(ctx, rows!(ctx))
      assert %{document: %{working: "0.15.3", kept: @shipped}} = versions_now!(ctx)
    end

    test "a write or a restore landing as the copy commits keeps the copy out",
         %{seed: seed, ctx: ctx, actor: actor} do
      ship!(seed, "canvas", @shipped)
      fill!(ctx)
      versions!(ctx, %{working: @shipped})
      next_release!(seed, "canvas", @shipped, @next)

      {:ok, %{follow: [{%{ref: ref}, revision}]}} = Canvas.follows(ctx, rows!(ctx))

      # The decision is made; then the person restores before the copy lands.
      versions!(ctx, %{working: "0.15.3", kept: @shipped})

      assert {:error, :changed} =
               Compendium.Pull.pull_shipped(ctx, ref,
                 verify: fn -> Canvas.unchanged(ctx, "canvas", revision) end
               )

      assert {:ok, :available} = Arca.Overlay.unit_status(actor, version_dir(@next))
    end
  end

  test "a canvas whose versions cannot be read neither follows nor is said to be changed",
       %{seed: seed, ctx: ctx, actor: actor} do
    ship!(seed, "canvas", @shipped)
    fill!(ctx)
    versions!(ctx, %{working: @shipped})
    next_release!(seed, "canvas", @shipped, @next)

    # Its stored bytes no longer hold the digest their row records.
    {1, _} =
      Arca.Repo.update_all(
        from(d in Arca.Schemas.FencedDocument,
          where: d.athanor_id == ^ctx.athanor_id and d.key == ^CanvasVersions.key(@key)
        ),
        set: [digest: "sha256:" <> String.duplicate("0", 64)]
      )

    assert [%{name: "canvas", held: @shipped, changed: false}] = Canvas.offers(ctx, rows!(ctx))

    assert {:ok, %{follow: [], unread: [{%{name: "canvas"}, _corrupt}]}} =
             Canvas.follows(ctx, rows!(ctx))

    assert :ok = Compendium.Provisioning.sync_seeds(Arca.Test.SuiteBoot.instance())
    assert {:ok, :available} = Arca.Overlay.unit_status(actor, version_dir(@next))
  end

  test "a newer own version is neither offered nor followed", %{
    seed: seed,
    ctx: ctx,
    actor: actor
  } do
    ship!(seed, "canvas", @shipped)
    ship!(seed, "canvas", "9.0.0")
    fill!(ctx)
    # The seed stops shipping 9.0.0: the athanor's copy is its own.
    File.rm_rf!(Path.join([seed, "entries/local/t/canvas/9.0.0"]))
    next_release!(seed, "canvas", @shipped, @next)
    assert {:ok, :own} = Arca.Overlay.unit_status(actor, version_dir("9.0.0"))

    assert Canvas.offers(ctx, rows!(ctx)) == []
    assert {:ok, %{follow: [], unread: []}} = Canvas.follows(ctx, rows!(ctx))
    assert :ok = Compendium.Provisioning.sync_seeds(Arca.Test.SuiteBoot.instance())
    assert {:ok, :available} = Arca.Overlay.unit_status(actor, version_dir(@next))
  end

  test "a shipped canvas the athanor lacks is offered to install, as before, and not pulled",
       %{seed: seed, ctx: ctx, actor: actor} do
    ship!(seed, "canvas", @shipped)
    fill!(ctx)
    ship!(seed, "kanban", "1.4.1", from: "kanban")

    assert [%{name: "kanban", held: nil, changed: false}] = Canvas.offers(ctx, rows!(ctx))
    assert {:ok, %{follow: []}} = Canvas.follows(ctx, rows!(ctx))
    assert :ok = Compendium.Provisioning.sync_seeds(Arca.Test.SuiteBoot.instance())

    assert {:ok, :available} =
             Arca.Overlay.unit_status(actor, ["entries", "local", "t", "kanban", "1.4.1"])
  end

  test "changed?/1 reads a written version and a standing restore, nothing else" do
    empty = CanvasVersions.empty()
    refute Canvas.changed?(empty)
    refute Canvas.changed?(%{empty | working: "1.0.1", kept: "1.0.0"})
    refute Canvas.changed?(%{empty | working: "1.0.1", failed: %{version: "1.0.2"}})
    assert Canvas.changed?(%{empty | allocated: "1.0.2", working: "1.0.1"})
    assert Canvas.changed?(%{empty | working: "1.0.0", kept: "1.0.1"})
  end

  # ---------------------------------------------------------------------------

  # The repository's shipped tincture `from` laid in the seed as `name` at
  # `version`, its manifest naming that version.
  defp ship!(seed, name, version, opts \\ []) do
    from = Keyword.get(opts, :from, "canvas")
    [source] = Path.wildcard(Path.join([@repo_tinctures, from, "*"]))
    target = Path.join([seed, "entries/local/t", name, version])
    File.mkdir_p!(target)
    File.cp_r!(source, target)
    manifest = Path.join(target, "cyfr-manifest.json")

    File.write!(
      manifest,
      manifest
      |> File.read!()
      |> Jason.decode!()
      |> Map.put("version", version)
      |> Jason.encode!()
    )
  end

  # The next release ships `next` in the place of `version`.
  defp next_release!(seed, name, version, next) do
    ship!(seed, name, next)
    File.rm_rf!(Path.join([seed, "entries/local/t", name, version]))
  end

  defp fill!(ctx) do
    {:ok, _copied} = Arca.Overlay.materialize_shipped(Sanctum.Context.actor(ctx), "entries")
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
  end

  defp rows!(ctx) do
    {:ok, rows} =
      Arca.EntryStorage.list_entries(Sanctum.Context.actor(ctx), kind: "t", limit: :none)

    rows
  end

  defp version_dir(version), do: ["entries", "local", "t", "canvas", version]

  # The canvas's versions published as `fields` say, over what stands.
  defp versions!(ctx, fields) do
    %{document: document, revision: revision} = versions_now!(ctx)
    document = Map.merge(%{document | working: nil, kept: nil, allocated: nil}, fields)

    {:ok, _published} =
      CanvasVersions.publish(Sanctum.Context.actor(ctx), @key, document, revision)
  end

  defp versions_now!(ctx) do
    case CanvasVersions.get(Sanctum.Context.actor(ctx), @key) do
      {:ok, %{document: document, revision: revision}} ->
        %{document: document, revision: revision}

      {:error, :not_found} ->
        %{document: CanvasVersions.empty(), revision: 0}
    end
  end

  # How many commits the athanor's copy of `version` took.
  defp commits!(ctx, version) do
    {"entries", key} = Arca.Storage.UnitLocator.unit_key(version_dir(version))

    Arca.Repo.one(
      from(c in StorageCommit,
        join: u in Arca.Schemas.StorageUnit,
        on: u.id == c.storage_unit_id,
        where: u.athanor_id == ^ctx.athanor_id and u.root == "entries" and u.unit_key == ^key,
        select: count(c.id)
      )
    )
  end

  # A glass's trial of `version`, reported with `outcome`.
  defp activate(ctx, version, outcome) do
    {:ok, %{"release_digest" => digest}} =
      Compendium.inspect_entry(ctx, "t:local.canvas:#{version}")

    frame = "frm_#{System.unique_integer([:positive])}_trial"

    {:ok, _minted} =
      Sanctum.TinctureAuth.mint_validation_credential(
        ctx,
        %{publisher: "local", name: "canvas", version: version},
        digest,
        frame
      )

    Canvas.activate(ctx, %{
      "canvas" => "t:local.canvas",
      "version" => version,
      "frame" => frame,
      "outcome" => outcome
    })
  end

  defp person_ctx! do
    {local, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
    athanor_id = Sanctum.Test.People.athanor!(user).id
    {:ok, session} = Sanctum.TestContext.create_session(%{local | athanor_id: athanor_id})

    {:ok, established} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: athanor_id,
        entry: :loopback,
        via: :screen
      )

    %{established | client_ip: "127.0.0.1"}
  end

  defp settings! do
    previous = Arca.PlatformSettings.installed()

    on_exit(fn ->
      if previous,
        do: Arca.PlatformSettings.install_defaults!(previous),
        else: Arca.PlatformSettings.uninstall()
    end)

    Arca.PlatformSettings.install_defaults!(
      Map.merge(previous || %{}, %{
        "asset_credential_window_s" => %{default: 3_600, stale: :serve},
        "frame_credential_deadline_s" => %{default: 900, stale: :serve}
      })
    )
  end
end
