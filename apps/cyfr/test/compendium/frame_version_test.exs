# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.FrameVersionTest do
  @moduledoc """
  The one reading of a frame's release (`Compendium.frame_version/2`): an
  own thread's frame stands on the registry's release, a shared thread's
  on the thread's copy of its page, read through the viewer's own seat and
  never through what the viewer installed.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.ShareFixtures

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    base = Path.join(System.tmp_dir!(), "frame_version_#{System.unique_integer([:positive])}")
    # The restore is registered before the change.
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, base})
    on_exit(fn -> File.rm_rf(base) end)

    ada = ShareFixtures.person!("Ada")
    bob = ShareFixtures.person!("Bob")
    {:ok, ada: ada, bob: bob}
  end

  # A canvas `name` installed in the athanor of `person`, at the release
  # `seed` makes: its manifest and release digest.
  defp install!(%{ctx: ctx, actor: actor}, name, seed) do
    version = "1.0.0"

    manifest = %{
      "name" => name,
      "version" => version,
      "publisher" => "local",
      "description" => seed,
      "tincture" => %{"entry" => "index.html", "canvas" => %{"data" => []}}
    }

    Arca.Test.UnitFixtures.tenant_entry!(ctx, "t", "local", name, version,
      manifest: manifest,
      files: [{"index.html", "<html><head></head><body>#{seed}</body></html>"}]
    )

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, seed), case: :lower)
    {:ok, release} = Compendium.ReleaseDigest.compute(digest, manifest)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, _} =
      Arca.EntryStorage.put_entry(actor, %{
        id: "cmp_#{name}_#{System.unique_integer([:positive])}",
        name: name,
        version: version,
        kind: "t",
        description: name,
        tags: "[]",
        digest: digest,
        release_digest: release,
        size: 100,
        exports: "[]",
        manifest: Jason.encode!(manifest),
        publisher: "local",
        publisher_id: "local|local|#{ctx.namespace}",
        source: Compendium.Source.filesystem(),
        signature_verified: false,
        inserted_at: now,
        updated_at: now
      })

    {:ok, token} = Arca.StorageProjectionChanges.snapshot(actor, "entries")

    {:ok, :acknowledged} =
      Arca.StorageProjectionChanges.replace(actor, "entries", token, fn -> :acknowledged end)

    Prism.TinctureRegistry.reload_athanor(Arca.Test.SuiteBoot.instance(), ctx.athanor_id)

    {manifest, release}
  end

  # The thread's page as a placement leaves it: its copy's declaration
  # where the thread keeps the copy (`copy_manifest!/2`) and the row
  # naming that digest.
  defp place!(thread, by, manifest, digest) do
    :ok = place_copy_only!(thread, manifest, digest)

    {1, _} =
      Arca.Repo.update_all(
        from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
        set: [page_ref: "t:local.board:1.0.0", page_digest: digest, page_by: by]
      )

    :ok
  end

  defp binding(thread, digest),
    do: %{
      thread: thread,
      reference: %{publisher: "local", name: "board", version: "1.0.0"},
      version_digest: digest
    }

  defp moved?({:error, %Prima.Refusal{class: :forbidden, reason: :frame_moved}}), do: true
  defp moved?(_answer), do: false

  describe "an own thread's frame" do
    test "reads its release from the registry, and a viewer's own install of another release is refused",
         %{ada: ada} do
      {manifest, release} = install!(ada, "board", "first")

      assert {:ok, ^manifest} = Compendium.frame_version(ada.ctx, binding("daily", release))
      assert {:ok, ^manifest} = Compendium.frame_version(ada.ctx, binding(nil, release))

      # The person installs another release of the same version: the frame
      # minted for the first no longer stands.
      :ok = rerelease!(ada)
      assert moved?(Compendium.frame_version(ada.ctx, binding("daily", release)))
    end
  end

  describe "a shared thread's frame" do
    test "reads the thread's copy whatever the viewer installed or removed, through the viewer's own seat",
         %{ada: ada, bob: bob} do
      thread = ShareFixtures.thread!([ada.user.id, bob.user.id], "Board")
      {manifest, release} = install!(ada, "board", "first")
      :ok = place!(thread, ada.user.id, manifest, release)

      # Bob installed nothing: the copy answers.
      assert {:ok, ^manifest} = Compendium.frame_version(bob.ctx, binding(thread.id, release))

      # Bob installs another release of the same reference, and Ada one of
      # her own: neither is read.
      {_bobs, _bobs_release} = install!(bob, "board", "bobs")
      :ok = rerelease!(ada)
      assert {:ok, ^manifest} = Compendium.frame_version(bob.ctx, binding(thread.id, release))
      assert {:ok, ^manifest} = Compendium.frame_version(ada.ctx, binding(thread.id, release))
    end

    test "a digest other than the page's, a page replaced and a seat no longer held are refused frame_moved",
         %{ada: ada, bob: bob} do
      thread = ShareFixtures.thread!([ada.user.id, bob.user.id], "Board")
      {manifest, release} = install!(ada, "board", "first")
      :ok = place!(thread, ada.user.id, manifest, release)
      other = "sha256:" <> String.duplicate("0", 64)

      # A binding naming another digest, though a copy lies under it.
      :ok = place_copy_only!(thread, manifest, other)
      assert moved?(Compendium.frame_version(bob.ctx, binding(thread.id, other)))

      # The page replaced: the frame minted for the page before is moved.
      :ok = place!(thread, ada.user.id, manifest, other)
      assert moved?(Compendium.frame_version(bob.ctx, binding(thread.id, release)))
      assert {:ok, ^manifest} = Compendium.frame_version(bob.ctx, binding(thread.id, other))

      # Bob leaves: his frame stands on no seat.
      :ok = ShareFixtures.leave!(thread, bob)
      assert moved?(Compendium.frame_version(bob.ctx, binding(thread.id, other)))
    end

    test "the viewer's own registry never stands for the thread's copy", %{ada: ada, bob: bob} do
      thread = ShareFixtures.thread!([ada.user.id, bob.user.id], "Board")
      {manifest, release} = install!(bob, "board", "first")

      # The thread names the page, but no copy lies under it: Bob's own
      # install of that very release is not read.
      {1, _} =
        Arca.Repo.update_all(
          from(t in Arca.Schemas.Thread, where: t.id == ^thread.id),
          set: [page_ref: "t:local.board:1.0.0", page_digest: release, page_by: ada.user.id]
        )

      assert moved?(Compendium.frame_version(bob.ctx, binding(thread.id, release)))
      assert {:ok, ^manifest} = Compendium.frame_version(bob.ctx, binding("daily", release))
    end
  end

  defp place_copy_only!(thread, manifest, digest) do
    server = Prima.Actor.system(Arca.Test.SuiteBoot.instance())

    :ok =
      Arca.put(
        server,
        copy_manifest!(thread, digest),
        Jason.encode!(manifest)
      )
  end

  # The person's installed version given another release, as a reinstall
  # under another digest leaves its row.
  defp rerelease!(%{ctx: ctx}) do
    {1, _} =
      Arca.Repo.update_all(
        from(e in Arca.Schemas.Entry,
          where:
            e.athanor_id == ^ctx.athanor_id and e.publisher == "local" and e.kind == "t" and
              e.name == "board" and e.version == "1.0.0"
        ),
        set: [release_digest: "sha256:" <> String.duplicate("f", 64)]
      )

    :ok
  end

  # Where the thread's copy of the page at `digest` keeps its manifest
  # (`Arca.SharedThreads.page_dir/2`).
  defp copy_manifest!(thread, digest) do
    {:ok, dir} = Arca.SharedThreads.page_dir(thread.id, digest)
    dir ++ ["manifest.json"]
  end
end
