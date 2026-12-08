# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.MixProject do
  use Mix.Project

  def project do
    [
      app: :arca,
      version: "0.6.0-alpha.18",
      build_path: "../../_build",
      config_path: "config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      compilers: compilers(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps()
    ]
  end

  # The Boundary compiler checks every layer edge in dev and prod; the
  # forced dev compile with warnings as errors is the enforcement. Test
  # support reaches internals by design, because a test tests what it
  # tests, so the test environment compiles without it.
  defp compilers(:test), do: Mix.compilers()
  defp compilers(_env), do: [:boundary] ++ Mix.compilers()

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {Arca.Supervisor, []}
    ]
  end

  # Persistence and nothing above it: the schemas, the queries, the
  # transactions, the blob doors, the cache and the leases, over the
  # shapes the contracts own, on SQLite. The S3 object-store adapter ships
  # in every build, chosen by a CYFR's storage (`Arca.Instance.Target`).
  defp deps do
    [
      {:prima, in_umbrella: true},
      # The layer edges as compile errors: the Boundary compiler checks
      # every `use Boundary` declaration in this application.
      {:boundary, "~> 0.12.0", runtime: false},
      {:ecto_sql, "~> 3.15"},
      {:ecto_sqlite3, "~> 0.27.0"},
      {:exqlite, "~> 0.43.0"},
      {:jason, "~> 1.4"},
      # The S3 storage adapter: its transport and its SigV4 signing.
      {:req, "~> 0.5"},
      {:aws_signature, "~> 0.3"},
      # `Arca.Adapters.Local` serves a stored object straight onto a
      # `Plug.Conn`, which is where the file door ends.
      {:plug, "~> 1.14"},
      {:telemetry, "~> 1.0"}
    ]
  end

  defp aliases do
    [test: [&create_database/1, "test"]]
  end

  # The test database, made by its target when it does not exist
  # (`mix arca.instance.create`), for the suite's CYFR: the id the suite's
  # opening checks (`Arca.Test.SuiteBoot.instance_id/0`), read once the
  # build is compiled and configured.
  defp create_database(_args) do
    Mix.Task.run("app.config")
    instance = apply(Arca.Test.SuiteBoot, :instance_id, [])
    Mix.Task.run("arca.instance.create", ["--quiet", "--instance", instance])
  end
end
