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

# The runtime's suites run with the contracts alone: no database and no
# control plane. Every host call a test makes goes to a scripted host
# (`Locus.Runtime.Test.ScriptedHost`) served on a loopback port. The worker
# service the application starts is given the key that host derives for
# it, so its reports verify there, and a host URL nothing listens on; a
# test that needs the running service to reach a host points it at its
# own. Its listener binds port 0: a test that needs one starts its own and
# asks which port it was given.
#
# The service runs its runners as OS processes of their own (the direct
# launcher's runner face), the warm floor's one kept ahead: each the
# runner program this checkout built (`scripts/runner.sh build`), whose
# pair the keeper refuses when it is missing or stale.
root = Locus.Runtime.Test.ScriptedHost.root()
{:ok, worker_key} = Prima.WorkerAuth.worker_key(root, Locus.Runtime.Test.ScriptedHost.service())

replaced =
  Locus.Runtime.Test.Env.merge(
    service_id: Locus.Runtime.Test.ScriptedHost.service(),
    service_key: Base.encode16(worker_key, case: :lower),
    host_url: "http://127.0.0.1:9",
    bind: "127.0.0.1",
    port: 0,
    keeper: :direct,
    direct_keeper: Locus.DirectLauncher.Runner
  )

# These settings are this suite's, not the VM's: once Locus's suite ends,
# the runtime role's keyword goes back to the value they replaced, so a
# later suite in this VM (cyfr's, whose runtime is the Go role) does not
# inherit this suite's host or keeper. `after_suite` callbacks accumulate across the
# apps of one VM, so the restore runs once, after this suite.
restore_key = {:locus_test_helper, :runtime_restored}
:persistent_term.erase(restore_key)

# The suite's node serves the runtime alone, so it starts the runtime's
# count alone (`Locus.Application`). The builds and backends suites serve
# those roles through listeners and sessions of their own, which find
# their role's count by its name: both counts run under `Locus.Supervisor`
# for this suite, as a node serving those roles runs them, and leave it
# with the restore, so a later suite in this VM finds the node as it
# started.
counts = [{Locus.Output, :builds}, {Locus.Output, :backends}]

# Until the runtime role's Elixir is deleted (the native Locus plan's N4b,
# which deletes these lines with it): the umbrella's test boot configures
# no runtime, since the core's suite runs the Go role, so an umbrella run
# serves the runtime for this suite alone, its count and its tree started
# here and stopped with the restore. A run of this app alone (the island)
# serves it from its boot, from apps/locus/config/config.exs.
runtime = [{Locus.Output, :runtime} | Locus.Runtime.children(:service)]

ExUnit.after_suite(fn _ ->
  unless :persistent_term.get(restore_key, false) do
    :persistent_term.put(restore_key, true)
    Locus.Runtime.Test.Env.restore(replaced)

    for count <- counts do
      _ = Supervisor.terminate_child(Locus.Supervisor, count)
      _ = Supervisor.delete_child(Locus.Supervisor, count)
    end

    # N4b deletes these lines (above).
    for %{id: id} <- Enum.reverse(Enum.map(runtime, &Supervisor.child_spec(&1, []))) do
      _ = Supervisor.terminate_child(Locus.Supervisor, id)
      _ = Supervisor.delete_child(Locus.Supervisor, id)
    end
  end
end)

# The umbrella starts the application before this helper runs, serving no
# runtime: the runtime's tree is started here, holding these settings.
case Application.ensure_all_started(:locus) do
  # N4b deletes this clause's body with the runtime (above).
  {:ok, []} ->
    for child <- runtime, do: {:ok, _pid} = Supervisor.start_child(Locus.Supervisor, child)

  {:ok, _started} ->
    :ok
end

for count <- counts, do: {:ok, _pid} = Supervisor.start_child(Locus.Supervisor, count)

ExUnit.start(assert_receive_timeout: Prima.Test.Wait.receive_ms())
