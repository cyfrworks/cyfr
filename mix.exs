# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Cyfr.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      apps: [:prima, :arca, :sanctum, :cyfr, :enterprise],
      version: "0.6.0-alpha.24",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      releases: releases(),
      dialyzer: dialyzer(),
      # The code reloader's compile listener serves the dev server alone.
      listeners: if(Mix.env() == :dev, do: [Phoenix.CodeReloader], else: [])
    ]
  end

  # The step bench builds its athanor from test fixtures in the test database.
  def cli do
    [preferred_envs: ["cyfr.bench.step": :test]]
  end

  defp deps do
    [
      {:mix_audit, "~> 2.1", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  # Cache Dialyzer PLTs under _build and check for specs that contradict the code.
  defp dialyzer do
    [
      plt_local_path: "_build/plts",
      plt_core_path: "_build/plts",
      plt_add_apps: [:mix, :ex_unit, :eex],
      flags: [:error_handling, :extra_return, :missing_return],
      # Apply reviewed warning filters and fail on unused entries.
      ignore_warnings: ".dialyzer_ignore.exs",
      list_unused_filters: true
    ]
  end

  defp aliases do
    [
      test: [&test_after_database/1],
      "cyfr.bench.step": [&create_database/1, "cyfr.bench.step"],
      "assets.deploy": [
        "tailwind prism --minify",
        &bundle/1,
        "phx.digest"
      ],
      esbuild: [&install_esbuild/1, "esbuild"],
      "phx.server": [&install_esbuild/1, "phx.server"]
    ]
  end

  # The page's bundles, one after the other. Mix runs an alias once, so of two
  # `esbuild` steps it would skip the second without a word.
  defp bundle(_args),
    do: Enum.each(~w(prism novnc), &Mix.Task.rerun("esbuild", [&1, "--minify"]))

  # esbuild's own install unpacks through one directory of the user's cache,
  # which it empties first, so two worktrees installing at once can leave
  # one a truncated binary. Before `mix esbuild` or the dev server's watcher
  # would install it, a missing binary is installed through a directory
  # under this worktree's _build.
  defp install_esbuild(_args) do
    Mix.Task.run("loadpaths")

    unless File.exists?(Esbuild.bin_path()) do
      cache = Path.join(Path.dirname(Mix.Project.build_path()), "esbuild-install")
      names = ~w(MIX_XDG XDG_CACHE_HOME)
      before = Map.new(names, &{&1, System.get_env(&1)})
      System.put_env(%{"MIX_XDG" => "1", "XDG_CACHE_HOME" => cache})

      try do
        Mix.Task.run("esbuild.install")
      after
        Enum.each(before, fn
          {name, nil} -> System.delete_env(name)
          {name, value} -> System.put_env(name, value)
        end)

        File.rm_rf!(cache)
      end
    end
  end

  # `mix test` makes the partition's database when it does not exist, then
  # tests. The database step takes the compile switches from the same
  # arguments, because a string alias hands its arguments to the last step
  # only: a root `compile` inside one partition of
  # `scripts/test-partitioned.sh` deletes and rebuilds the umbrella's shared
  # protocol consolidation (every child compiles with consolidation off and
  # cleans the shared path first) while the other partitions are loading
  # from it.
  defp test_after_database(args) do
    create_database(args)
    Mix.Task.run("test", args)
  end

  # The database by its target (`mix arca.instance.create`), for the
  # suite's CYFR: the id the suite's opening checks
  # (`Arca.Test.SuiteBoot.instance_id/0`), read once the build is
  # configured.
  defp create_database(args) do
    switches = Enum.filter(args, &(&1 in ["--no-compile", "--no-deps-check"]))
    Mix.Task.run("app.config", switches)
    instance = apply(Arca.Test.SuiteBoot, :instance_id, [])
    Mix.Task.run("arca.instance.create", ["--quiet", "--instance", instance | switches])
  end

  defp releases do
    [
      # The control plane. Locus's roles are cyfr-locus's own Go roles, each
      # reached over its wire; the control plane starts none of them.
      cyfr: [
        applications: [
          prima: :permanent,
          arca: :permanent,
          sanctum: :permanent,
          cyfr: :permanent
        ]
      ],
      # The hosting application, source available (FSL-1.1-Apache-2.0,
      # `apps/enterprise`): many CYFRs in one BEAM. Its provider runs after
      # `config/runtime.exs` and installs the hosting resolver, the data
      # root and the host's storage (`Enterprise.Hosting.ConfigProvider`).
      # The ordinary build's tree holds no `apps/enterprise`, and Mix skips
      # an umbrella app that is absent.
      cyfr_enterprise: [
        applications: [
          prima: :permanent,
          arca: :permanent,
          sanctum: :permanent,
          cyfr: :permanent,
          enterprise: :permanent
        ],
        config_providers: [{Enterprise.Hosting.ConfigProvider, []}],
        steps: [:assemble, &licence_notices/1]
      ]
    ]
  end

  # Both licences' notices beside the release that carries code under each
  # (`LICENSE`, `FAIR_SOURCE.md` and the texts in `LICENSES/`), as the
  # image's last stage copies them beside the ordinary release.
  defp licence_notices(%Mix.Release{path: path} = release) do
    for file <- ["LICENSE", "FAIR_SOURCE.md"], do: File.cp!(file, Path.join(path, file))
    File.cp_r!("LICENSES", Path.join(path, "LICENSES"))
    release
  end
end
