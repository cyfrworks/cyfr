# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# The configuration a standalone Locus build and test run boot with (`cd
# apps/locus`). Builds and backends need none: every setting has its
# default in `Locus.Config`. Umbrella builds supply the root application's
# config, and the `locus` release reads every role's environment through
# `config/locus_runtime.exs`.
import Config

if config_env() == :test do
  # The umbrella's test level (`config/test.exs`). A test that restores the
  # level it found writes that level into the `:logger` application
  # environment (`Logger.configure/1` does), and a locus test can run before a
  # cyfr test in one VM, so the level it restores must be the umbrella's.
  config :logger, level: :warning
end
