# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.MixProject do
  use Mix.Project

  def project do
    [
      app: :sanctum,
      version: "0.6.0-alpha.15",
      build_path: "../../_build",
      config_path: "config/config.exs",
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
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => "https://github.com/cyfrworks/cyfr",
        "License Q&A" => "https://github.com/cyfrworks/cyfr/blob/main/FAIR_SOURCE.md"
      }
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
      mod: {Sanctum.Supervisor, []}
    ]
  end

  # Identity, tenancy, authority, consent, the vault and the caps, over
  # the contracts' shapes and Arca's rows. Zero Ecto: every query it
  # needs is a facade call downward.
  defp deps do
    [
      {:prima, in_umbrella: true},
      # The layer edges as compile errors: the Boundary compiler checks
      # every `use Boundary` declaration in this application.
      {:boundary, "~> 0.12.0", runtime: false},
      {:arca, in_umbrella: true},
      {:jason, "~> 1.4"},
      # Contexts are established at the authentication boundary, which is
      # a `Plug.Conn`.
      {:plug, "~> 1.14"},
      # The OAuth token exchange's HTTP.
      {:finch, "~> 0.19"},
      {:req, "~> 0.5"},
      {:telemetry, "~> 1.0"},
      # WebAuthn: passkey registration and assertion verification. Pinned,
      # and the only WebAuthn dependency; Ed25519 stays OTP's `:crypto`.
      {:wax_, "== 0.7.0"},
      {:stream_data, "~> 1.1", only: [:test, :dev]}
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
