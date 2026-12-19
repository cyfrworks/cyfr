# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Supervisor do
  @moduledoc """
  The execution domain's processes: the slots, the attempt tree, the
  background roots, the watches and sweeper, the node's pin table and the
  host API listener, the programs controller (`Opus.Programs`), the
  outside tool servers (`Opus.ToolServers`), each person's browser holder (`Opus.Browser`), each thread's brain holder
  (`Opus.Brain`) and the consumer of the removals forgetting owes
  (`Opus.Brain.Cleanup`), and last the record of who used what
  (`Opus.Memory`).
  `rest_for_one`, because the watches, the sweeper and the listener read
  the attempt registries and the slots before them, and the listener must
  never outlive a fresh attempt tree: a restart of either restarts every
  child after it.

  Options, given by the composition root, which reads the configuration:
  `slot_caps` (`{max, key_max}`, the execution slots' caps), `bind` and
  `port` (where the host API listener binds), and `drain_ms` (how long
  the listener lets an open host call finish once it stops accepting) and
  `programs` (`Opus.Programs.start_link/1`'s options: the local box's URL
  and key).
  """

  use Supervisor

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    {max, key_max} = Keyword.fetch!(opts, :slot_caps)

    Supervisor.init(
      [
        # Execution admission: the slots a member's own work holds, keyed
        # by athanor. The consented rate has no child here — its window is
        # a row of the CYFR's database (`Arca.RateWindows`), so
        # there is nothing in this boot to start, own or lose. 5 s: its
        # terminate reporting the holdings it drops.
        Supervisor.child_spec({Prima.Slots, name: Opus.Slots, max: max, key_max: key_max},
          shutdown: 5_000
        ),
        # Execution bookkeeping, after PubSub (the buffers broadcast on it):
        # the execution_id → driving-process registry, the per-execution
        # event-buffer registry, the emit counter, the buffers, and the open
        # attempts' registry and supervisor. The counter comes before the
        # buffers, so a restart of this group rebuilds the numbering source
        # first and then the buffers that read it; the attempts, which push
        # onto the buffers, come last; a dead registry restarts what
        # registers in it. The counter's 5 s is its stop, which holds no work
        # in flight.
        group(Opus.Tree, [
          {Registry, keys: :unique, name: Opus.Registry},
          {Registry, keys: :unique, name: Opus.Events.Registry},
          Supervisor.child_spec(Opus.Events.Sequence, shutdown: 5_000),
          {DynamicSupervisor, name: Opus.Events.Supervisor, strategy: :one_for_one},
          {Registry, keys: :unique, name: Opus.Attempt.Registry},
          {DynamicSupervisor, name: Opus.Attempt.Supervisor, strategy: :one_for_one}
        ]),
        # Roots run in the background (`execution.run_stream`,
        # `Opus.start_root/5`), after the
        # registry each one registers in. 30 s: the longest root it lets
        # finish.
        Supervisor.child_spec({Task.Supervisor, name: Opus.TaskSupervisor},
          shutdown: 30_000
        ),
        # Stops an archived athanor's running work. The archive announces and
        # this reacts: what is still running is the execution domain's, and
        # the identity domain must not name it. 5 s: its stop, which holds no
        # work in flight.
        Supervisor.child_spec(Opus.ArchiveWatch, shutdown: 5_000),
        # Periodic sweep that fails running executions whose lease lapsed;
        # started only when `:execution_sweeper_enabled`. 5 s: its stop,
        # which holds no work in flight.
        Supervisor.child_spec(Opus.Sweeper, shutdown: 5_000),
        # Hears from each configured worker service every poll interval and
        # lapses what a boot it stopped hearing from, or saw replaced, was
        # running; started only when `:worker_watch_enabled` (default
        # true). 5 s: its stop, which holds no work in flight.
        Supervisor.child_spec(Opus.WorkerWatch, shutdown: 5_000),
        # The node's table of the pins its attempts were answered
        # (`Opus.Host.Egress`), which a redirect is checked against. Before
        # the listener whose calls write it, so a restart of the table
        # restarts the listener with it. 5 s: its stop, which holds no work
        # in flight.
        Supervisor.child_spec(Opus.Host.Egress.Pins, shutdown: 5_000),
        # The host API: where the worker services post their runners' host
        # calls, which each service verifies and relays, and their exit
        # reports. After the attempt tree
        # it serves, so a shutdown stops taking calls before the attempts
        # they reach go, and drains the calls already open for `drain_ms`.
        {Opus.HostListener,
         bind: Keyword.fetch!(opts, :bind),
         port: Keyword.fetch!(opts, :port),
         drain_ms: Keyword.fetch!(opts, :drain_ms)},
        # What the backends service runs: owners, their sessions and kept
        # homes, before every holder of its owners, which stop first at
        # shutdown and still release through it.
        {Opus.Programs, Keyword.get(opts, :programs, [])},
        # The outside tool servers (`Opus.ToolServers`): the MCP clients of
        # the programs whose talk is mcp (`Opus.Programs.Mcp`), then the
        # connections' processes, each kind registered by CYFR, name and
        # athanor, then the tasks both kinds' calls run in, and last the
        # reconciler. After the programs controller whose owners the
        # program clients hold, so they stop first at shutdown and release
        # through it. The tasks' 30 s: the longest MCP call they let finish;
        # the reconciler's 5 s: its stop, which holds no work in flight.
        group(Opus.ToolServers.Tree, [
          {Registry, keys: :unique, name: Opus.Programs.Mcp.Registry},
          {DynamicSupervisor, name: Opus.Programs.Mcp.Supervisor, strategy: :one_for_one},
          {Registry, keys: :unique, name: Opus.ToolServers.ServerRegistry},
          {DynamicSupervisor, name: Opus.ToolServers.ServerSupervisor, strategy: :one_for_one},
          Supervisor.child_spec({Task.Supervisor, name: Opus.ToolServers.TaskSupervisor},
            shutdown: 30_000
          ),
          Supervisor.child_spec(Opus.ToolServers.Reconciler, shutdown: 5_000)
        ]),
        # Each person's browser holder (`Opus.Browser`), registered by
        # person, after the programs controller whose sessions they hold, so
        # they stop first at shutdown and close their sessions through it.
        group(Opus.Browser.Tree, [
          {Registry, keys: :unique, name: Opus.Browser.Registry},
          {DynamicSupervisor, name: Opus.Browser.Holders, strategy: :one_for_one}
        ]),
        # Each thread's and agent's brain holder (`Opus.Brain`), registered
        # by thread and agent, after the programs controller whose sessions
        # they hold, so they stop first at shutdown and close their sessions
        # through it.
        group(Opus.Brain.Tree, [
          {Registry, keys: :unique, name: Opus.Brain.Registry},
          {DynamicSupervisor, name: Opus.Brain.Holders, strategy: :one_for_one}
        ]),
        # The consumer of the removals a forgetting owes
        # (`Opus.Brain.Cleanup`), after the holders it removes through;
        # started only when `:brain_cleanup_enabled`. 5 s: its stop, which
        # holds no work a later drain does not take up again.
        Supervisor.child_spec(Opus.Brain.Cleanup, shutdown: 5_000),
        # Who used what: asks every Locus endpoint for its report and keeps
        # the record of it (`Opus.Memory`). Last, so its death restarts
        # nothing after it; it asks each service directly and needs no
        # child before it but the tree it runs in. Started only when
        # `:memory_enabled`. 5 s: its terminate giving up its claim, when no
        # ask is open; one open past the bound is killed with it, and the
        # claim goes with its opening, which ends after it.
        Supervisor.child_spec({Opus.Memory, programs: Keyword.get(opts, :programs, [])},
          shutdown: 5_000
        )
      ],
      strategy: :rest_for_one,
      max_restarts: 10,
      max_seconds: 60
    )
  end

  # A registry and the processes that hold references into it restart
  # together: :rest_for_one from the registry (or table owner) down, so a
  # restart never leaves dependents holding a name that resolves to
  # nothing.
  defp group(name, children) do
    %{
      id: name,
      start:
        {Supervisor, :start_link,
         [children, [strategy: :rest_for_one, name: name, max_restarts: 10, max_seconds: 60]]},
      type: :supervisor
    }
  end
end
