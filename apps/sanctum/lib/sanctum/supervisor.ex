# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Supervisor do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    Sanctum.Network.private_egress_targets()

    # The deployment's pinned enrollment directory, refused here whichever
    # configuration wrote it, and when none did.
    directory_url!(Application.get_env(:sanctum, :directory_url))

    # Each open CYFR's values and the keys derived from its keyring
    # (`Sanctum.Values`), owned by the application master so they outlive
    # every process that reads them.
    Sanctum.Values.ensure_tables()

    children =
      [
        # Advisory counters also serve identity flows before Host starts.
        Prima.RateLimiter,
        # The work of an opening that runs past its caller's ticket, which
        # its close waits for (`Sanctum.Outstanding`): before every process
        # that starts such work, so it outlives them all.
        Sanctum.Outstanding,
        # The invoke-budget slots: the table's keeper first, which holds it
        # while no guard runs, then the guard, which owns it while it runs,
        # holds every slot under its key and gives each back once: by its
        # key, or when its holder dies without running its `after` (the
        # brutal-kill cancel/timeout paths). Each restarts on its own: a
        # guard takes the table back and watches again every slot it holds,
        # and a keeper is named the table's heir again by the guard, so the
        # slots are lost only when the guard ends while no living keeper is
        # its heir: both ending together, or the guard ending before it read
        # a new keeper's request (`Sanctum.Authority.BudgetCounter`).
        Sanctum.Authority.BudgetCounter,
        Sanctum.Authority.BudgetGuard,
        # OAuth refresh single-flight (see `Sanctum.OAuth.RefreshLock`):
        # the registry and the task pool whose leaders register in it
        # restart together.
        group(Sanctum.OAuth.RefreshTree, [
          {Registry, keys: :unique, name: Sanctum.OAuth.RefreshRegistry},
          {Task.Supervisor, name: Sanctum.OAuth.RefreshTaskSupervisor}
        ]),
        # Provisioning retries that must not ride a sign-in (registry
        # pulls), and the keepers that renew their claims' leases.
        {Task.Supervisor, name: Sanctum.ProvisioningSupervisor},
        # The link's roster memo, its pending requests and the registries
        # of the tunnel peers' sockets and the control channels
        # (`Sanctum.Link`).
        Sanctum.Link,
        # This domain's own fire-and-forget writes off a caller's hot path:
        # the session slide an establish triggers (`Sanctum.Caller`), and a
        # dead waiting holder's charge (`Sanctum.Authority.BudgetGuard`). On
        # demand only — nothing is started here.
        {Task.Supervisor, name: Sanctum.TaskSupervisor}
      ]
      |> List.flatten()

    Supervisor.start_link(children,
      strategy: :one_for_one,
      name: __MODULE__,
      max_restarts: 10,
      max_seconds: 60
    )
  end

  defp directory_url!(url) do
    if Sanctum.enrollment_directory?(url),
      do: :ok,
      else:
        raise(
          "[Sanctum] FATAL: the enrollment directory (:sanctum, :directory_url, from " <>
            "CYFR_DIRECTORY_URL) must be an https directory URL, or an http one on " <>
            "this machine's loopback: an origin and an " <>
            "optional path, with no user, query or fragment, at most " <>
            "#{Prima.Confirmation.Preview.max_text()} bytes long"
        )
  end

  # A registry and the processes that hold references into it restart
  # together: :rest_for_one from the registry down, so a restart never
  # leaves dependents holding a name that resolves to nothing.
  defp group(name, children) do
    %{
      id: name,
      start:
        {Supervisor, :start_link,
         [
           List.flatten(children),
           [strategy: :rest_for_one, name: name, max_restarts: 10, max_seconds: 60]
         ]},
      type: :supervisor
    }
  end
end
