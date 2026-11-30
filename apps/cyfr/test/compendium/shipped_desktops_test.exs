# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.ShippedDesktopsTest do
  @moduledoc """
  The shipped desktops each ship one version, the switch's: the shipped
  canvas at 0.7.0 and line, night, road, street and switchboard at 0.4.0,
  old versions retired whole. An athanor filled from the seed holds each
  as the entry list reads it; once a newer version ships, the installed
  one shows an update, and a fill then holds both, the earlier marked so.
  """
  use ExUnit.Case, async: false

  alias Compendium.Providers.Component

  @repo_desktops Path.expand("../../../../seed/entries/local/t", __DIR__)
  # Each desktop and the one version the seed ships of it.
  @shipped [
    {"canvas", "0.7.0"},
    {"line", "0.4.0"},
    {"night", "0.4.0"},
    {"road", "0.4.0"},
    {"street", "0.4.0"},
    {"switchboard", "0.4.0"}
  ]
  @names Enum.map(@shipped, &elem(&1, 0))

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir =
      Path.join(System.tmp_dir!(), "cyfr_shipped_desktops_#{System.unique_integer([:positive])}")

    seed = Path.join(test_dir, "seed")
    File.mkdir_p!(Path.join(seed, "entries/local/t"))
    on_exit(fn -> File.rm_rf!(test_dir) end)
    Prima.Test.Env.put_app_env(:arca, :base_path, Path.join(test_dir, "data"))
    Prima.Test.Env.put_app_env(:arca, :seed_path, seed)

    {:ok, seed: seed, ctx: Sanctum.TestContext.local()}
  end

  # The seed ships each desktop's repository version at `version_of`'s
  # version: its own, or a later one, as a next release's seed would
  # carry it, its manifest naming that version.
  defp ship!(seed, version_of) do
    for {name, version} <- @shipped do
      shipped = version_of.(version)
      target = Path.join([seed, "entries/local/t", name, shipped])
      File.mkdir_p!(target)
      File.cp_r!(Path.join([@repo_desktops, name, version]), target)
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

  # Each desktop's installed versions as `entries.changes` reads them:
  # {name, version, update_available}.
  defp desktops!(ctx) do
    {:ok, items} = Component.installed(ctx, nil)

    for %{ref: "t:" <> _, name: name} = item <- items, name in @names do
      {name, item.version, item.update_available}
    end
    |> Enum.sort()
  end

  test "the seed ships each desktop at one version, with its preview picture" do
    for {name, version} <- @shipped do
      assert File.ls!(Path.join(@repo_desktops, name)) == [version], name
      preview = Path.join([@repo_desktops, name, version, "public/media/preview-1.svg"])
      assert File.regular?(preview), name
    end
  end

  test "an installed version shows an update once a newer one ships, and a fill lists both",
       %{seed: seed, ctx: ctx} do
    ship!(seed, & &1)
    fill!(ctx)
    assert desktops!(ctx) == for({name, version} <- @shipped, do: {name, version, false})

    # The next release's seed carries a newer version beside it.
    ship!(seed, &next/1)

    for {name, version} <- @shipped do
      assert Compendium.Provenance.shipped_versions("t", name) == {:ok, [next(version), version]}
    end

    assert desktops!(ctx) == for({name, version} <- @shipped, do: {name, version, true})

    fill!(ctx)

    assert desktops!(ctx) ==
             for(
               {name, version} <- @shipped,
               shipped <- [version, next(version)],
               do: {name, shipped, shipped == version}
             )
  end
end
