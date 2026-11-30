# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# The four logger-level restores (`application_test.exs`, `config_test.exs`)
# capture the live level, not the application environment, and put it back
# with `Logger.configure/1`, which writes the environment too. In an umbrella
# run the live level is :debug when this suite starts, even though the
# environment says :warning (`config/test.exs`). A locus test can precede a
# cyfr test in one VM, so the level set here, before any test runs, is the
# one the four restores put back.
Logger.configure(level: :warning)

# The build tests shell out to a real toolchain: Cargo for Rust
# components, `npm`/`node` for tinctures and for every test that needs a
# build to run at all. Tagged tests are excluded where a prerequisite is
# missing, so a machine without the Rust or Node toolchain runs the rest of
# the suite instead of failing tests that were never about the code under
# test: :requires_rust where the builder answers that no Rust build can run
# (`Locus.Builder.toolchain_available?/1`) or no validator is configured
# for what the builds answer
# (`Prima.ComponentFeatures.validator_available?/0`), as in Locus alone;
# :requires_node where `node` is not on PATH. CI's test job has all
# three, so nothing is skipped there.
rust? =
  Locus.Builder.toolchain_available?(:rust) and Prima.ComponentFeatures.validator_available?()

excludes =
  Enum.concat(
    if(rust?, do: [], else: [:requires_rust]),
    if(System.find_executable("node"), do: [], else: [:requires_node])
  )

if excludes != [] do
  IO.puts("locus: skipping #{inspect(excludes)} — a prerequisite is missing")
  ExUnit.configure(exclude: excludes)
end

# The suite's node serves no role by its keys (`Locus.Application`). The
# builds and backends suites serve those roles through listeners and
# sessions of their own, which find their role's count by its name: both
# counts run under `Locus.Supervisor` for this suite, as a node serving
# those roles runs them, and leave it once Locus's suite ends, so a later
# suite in this VM finds the node as it started. `after_suite` callbacks
# accumulate across the apps of one VM, so the counts leave once, after
# this suite.
counts = [{Locus.Output, :builds}, {Locus.Output, :backends}]
restore_key = {:locus_test_helper, :counts_stopped}
:persistent_term.erase(restore_key)

ExUnit.after_suite(fn _ ->
  unless :persistent_term.get(restore_key, false) do
    :persistent_term.put(restore_key, true)

    for count <- counts do
      _ = Supervisor.terminate_child(Locus.Supervisor, count)
      _ = Supervisor.delete_child(Locus.Supervisor, count)
    end
  end
end)

for count <- counts, do: {:ok, _pid} = Supervisor.start_child(Locus.Supervisor, count)

ExUnit.start(assert_receive_timeout: Prima.Test.Wait.receive_ms())
