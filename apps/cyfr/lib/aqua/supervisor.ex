# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Supervisor do
  @moduledoc """
  The assistant's processes: the schedule notes, the schedules' turns, the crew's delivery,
  the turns' slots (`Aqua.Slots`), the loop worker with the task supervisor its steps run
  on, the thread runners with their recovery, and the status watch. `rest_for_one`,
  because the loops run their steps on `Aqua.TaskSupervisor`: a fresh worker tree
  restarts the runners whose loops held the old one.

  Options, given by the composition root, which reads the configuration:
  `thread_recovery` (whether the runners of the threads holding an open
  turn are started at each opening of the CYFR, `Aqua.RunnerRecovery`)
  and `status_watch` (whether the
  status watch, `Aqua.Status`, starts).
  """

  use Supervisor

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Supervisor.init(
      [
        # Keeps a completed schedule's outcome as a note when the schedule
        # asked for it, from the outbox records the finishes committed:
        # subscribed to the completions as wake-ups before the scheduler
        # can fire, and draining at its start and at each opening. 5 s: a
        # drain cut short rolls its publication and receipt back together,
        # and its claim lapses for the next opening.
        Supervisor.child_spec(Aqua.ScheduleNotes, shutdown: 5_000),
        # Starts the turns of the Aqua lines the open activation's scheduler
        # claimed (`Aqua.ScheduleTurns`): woken by each claim, draining at
        # each opening and on a tick. 5 s: a send cut short leaves the
        # claim for the next drain, and the occurrence's message id keeps
        # it to one turn.
        Supervisor.child_spec(Aqua.ScheduleTurns, shutdown: 5_000),
        # Delivers the crew's requests and replies from the outbox records
        # their transactions committed (`Aqua.Crew`): woken by each commit,
        # draining at each opening and on a tick. 5 s for the same reason: a
        # delivery cut short rolls its row and receipt back together.
        Supervisor.child_spec(Aqua.Crew, shutdown: 5_000),
        # Nudges quiet workspace threads (`Aqua.Nudge`), on a tick from the
        # rows. 5 s: an
        # acceptance cut short rolls back whole, and the next tick asks
        # again.
        Supervisor.child_spec(Aqua.Nudge, shutdown: 5_000),
        # The harnesses of turns on programs (`Aqua.Harness.Program`), one
        # per turn while a loop holds it, started on demand: before the
        # loops, so a loop stops before the harness it is told by. A
        # harness's end ends the session it attends (`Opus.Brain`). Each is
        # found by its turn for its program's questions to its person
        # (`Aqua.Harness.Program.reply/4`); a turn may have two for a moment,
        # one taking over from one that ends, so a key holds every one. A
        # reply goes to the one that holds the question, and the other
        # refuses it as gone.
        {Registry, keys: :duplicate, name: Aqua.Harness.Attending},
        {DynamicSupervisor, name: Aqua.Harness.Sessions, strategy: :one_for_one},
        # The turns' slots, held in no row: 5 s, its terminate reporting
        # the holdings it drops.
        Supervisor.child_spec(Aqua.Slots, shutdown: 5_000),
        # The loop worker's 5 s is its stop, which holds no work in flight;
        # the task supervisor's 30 s the longest loop step it lets finish.
        group(Aqua.WorkerTree, [
          Supervisor.child_spec(Aqua.Loop.Worker, shutdown: 5_000),
          Supervisor.child_spec({Task.Supervisor, name: Aqua.TaskSupervisor}, shutdown: 30_000)
        ]),
        # Thread runners: one process per thread with open turns, started on
        # demand; the recovery starts one for every thread holding an open
        # turn at each opening (`Aqua.RunnerRecovery`), and again whenever
        # the group restarts over a fresh, empty runner supervisor. The
        # registry names each runner by its thread and each loop by the root
        # turn it holds (`Aqua.Loop.holder/2`). Registry and the supervisor
        # whose children register in it restart together; a runner's loop
        # dies with the runner.
        group(Aqua.RunnerTree, [
          {Registry, keys: :unique, name: Aqua.RunnerRegistry},
          {DynamicSupervisor, name: Aqua.RunnerSupervisor, strategy: :one_for_one}
          | thread_recovery(Keyword.fetch!(opts, :thread_recovery))
        ]),
        # Hands each call a page in Aqua's browser makes to its thread's
        # runner (`Aqua.PageCalls`), so after the runners. 5 s: its stop
        # holds no work in flight; a call it held is answered unavailable
        # by the browser once it is gone.
        Supervisor.child_spec(Aqua.PageCalls, shutdown: 5_000),
        # The status watch reads on the task supervisor above. Last, so its
        # restart restarts no runner. 5 s: its stop, which holds no work in
        # flight.
        Supervisor.child_spec({Aqua.Status, enabled: Keyword.fetch!(opts, :status_watch)},
          shutdown: 5_000
        )
      ],
      strategy: :rest_for_one,
      max_restarts: 10,
      max_seconds: 60
    )
  end

  # Off in the test env: suites drive runners directly.
  defp thread_recovery(true), do: [Supervisor.child_spec(Aqua.RunnerRecovery, shutdown: 5_000)]

  defp thread_recovery(false), do: []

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
