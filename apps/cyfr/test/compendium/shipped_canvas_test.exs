# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ShippedCanvasTest do
  @moduledoc """
  The shipped canvas, the one CYFR ships, at its one version. An athanor
  filled from the seed holds it as the entry list reads it; once a newer
  version ships, the installed one shows an update, and a fill then holds
  both, the earlier marked so.
  """
  use ExUnit.Case, async: false

  alias Compendium.Providers.Entry

  @repo_tinctures Path.expand("../../../../seed/entries/local/t", __DIR__)
  # The canvas and the one version the seed ships of it.
  @shipped [{"canvas", "0.11.0"}]
  @names Enum.map(@shipped, &elem(&1, 0))

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir =
      Path.join(System.tmp_dir!(), "cyfr_shipped_canvas_#{System.unique_integer([:positive])}")

    seed = Path.join(test_dir, "seed")
    File.mkdir_p!(Path.join(seed, "entries/local/t"))
    on_exit(fn -> File.rm_rf!(test_dir) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(test_dir, "data")})
    Prima.Test.Env.put_app_env(:arca, :seed_path, seed)

    {:ok, seed: seed, ctx: Sanctum.TestContext.local()}
  end

  # The seed ships the canvas's repository version at `version_of`'s
  # version: its own, or a later one, as a next release's seed would
  # carry it, its manifest naming that version.
  defp ship!(seed, version_of) do
    for {name, version} <- @shipped do
      shipped = version_of.(version)
      target = Path.join([seed, "entries/local/t", name, shipped])
      File.mkdir_p!(target)
      File.cp_r!(Path.join([@repo_tinctures, name, version]), target)
      manifest = Path.join(target, "cyfr-manifest.json")

      File.write!(
        manifest,
        manifest
        |> File.read!()
        |> Jason.decode!()
        |> Map.put("version", shipped)
        |> Jason.encode!()
      )
    end
  end

  # The patch after `version`.
  defp next(version) do
    {:ok, parsed} = Version.parse(version)
    to_string(%{parsed | patch: parsed.patch + 1})
  end

  # The athanor filled as a fill fills it: what the seed ships copied in
  # and the scan minting its rows.
  defp fill!(ctx) do
    actor = Sanctum.Context.actor(ctx)
    {:ok, _copied} = Arca.Overlay.materialize_shipped(actor, "entries")
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
  end

  # The canvas's installed versions as `entries.changes` reads them:
  # {name, version, update_available}.
  defp canvases!(ctx) do
    {:ok, items} = Entry.installed(ctx, nil)

    for %{ref: "t:" <> _, name: name} = item <- items, name in @names do
      {name, item.version, item.update_available}
    end
    |> Enum.sort()
  end

  test "an installed version shows an update once a newer one ships, and a fill lists both",
       %{seed: seed, ctx: ctx} do
    ship!(seed, & &1)
    fill!(ctx)
    assert canvases!(ctx) == for({name, version} <- @shipped, do: {name, version, false})

    # The next release's seed carries a newer version beside it.
    ship!(seed, &next/1)

    for {name, version} <- @shipped do
      assert Compendium.Provenance.shipped_versions(Arca.Test.SuiteBoot.instance(), "t", name) ==
               {:ok, [next(version), version]}
    end

    assert canvases!(ctx) == for({name, version} <- @shipped, do: {name, version, true})

    # Once the athanor holds the newer version, nothing waits to be taken
    # for either.
    fill!(ctx)

    assert canvases!(ctx) ==
             for(
               {name, version} <- @shipped,
               shipped <- [version, next(version)],
               do: {name, shipped, false}
             )
  end
end
