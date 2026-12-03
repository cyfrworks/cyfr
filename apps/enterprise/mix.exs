# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.MixProject do
  use Mix.Project

  def project do
    [
      app: :enterprise,
      version: "0.6.0-alpha.15",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      compilers: compilers(Mix.env()),
      start_permanent: Mix.env() == :prod,
      package: package(),
      aliases: aliases(),
      deps: deps()
    ]
  end

  defp package do
    [
      licenses: ["FSL-1.1-Apache-2.0"],
      links: %{"GitHub" => "https://github.com/cyfrworks/cyfr"}
    ]
  end

  # The Boundary compiler checks the layer edges in dev and prod; the test
  # environment compiles without it, as the other applications' do.
  defp compilers(:test), do: Mix.compilers()
  defp compilers(_env), do: [:boundary] ++ Mix.compilers()

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  def application do
    [
      extra_applications: [:logger],
      mod: {Enterprise.Application, []}
    ]
  end

  # The hosting application above every layer of the core, which names
  # it nowhere. Its index is a SQLite file of its own.
  defp deps do
    [
      {:cyfr, in_umbrella: true},
      {:boundary, "~> 0.12.0", runtime: false},
      {:ecto_sql, "~> 3.12"},
      {:ecto_sqlite3, "~> 0.26.0"},
      {:jason, "~> 1.4"}
    ]
  end

  defp aliases do
    [test: [&create_database/1, "test"]]
  end

  # The suite CYFR's database, made by its target when it does not exist
  # (`mix arca.instance.create`), as the core applications' suites make it.
  defp create_database(_args) do
    Mix.Task.run("app.config")
    instance = apply(Arca.Test.SuiteBoot, :instance_id, [])
    Mix.Task.run("arca.instance.create", ["--quiet", "--instance", instance])
  end
end
