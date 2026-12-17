# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr do
  @moduledoc """
  The host: boot, the CYFRs it opens and the lease each holds, the bus,
  telemetry, runtime configuration and the release tasks.

  Every ordinary `Cyfr.*` module belongs to this boundary. It sits above
  the gate, the identity domain and persistence and names nothing above
  itself: a domain or a surface reaches the host downward, and the host
  reaches up only through a port or the bus. The composition root
  (`Cyfr.Application`), the Mix tasks that render from the gate's
  operation table or a shared contract (`Cyfr.Mix`) and the test support
  are boundaries of their own beside it.
  """

  use Boundary,
    deps: [Sanctum, Arca],
    exports: [
      Admission,
      Bus,
      Bus.ApiKeys,
      Bus.AthanorArchived,
      Bus.AgentsChanged,
      Bus.Attention,
      Bus.Build,
      Bus.CallerInvalidated,
      Bus.Cards,
      Bus.Entries,
      Bus.Connections,
      Bus.CrewActivity,
      Bus.CrewPending,
      Bus.Execution,
      Bus.ExecutionEvent,
      Bus.FeedPublished,
      Bus.FeedRun,
      Bus.FileListed,
      Bus.FileOffer,
      Bus.FrameCredential,
      Bus.FrameState,
      Bus.FrameTold,
      Bus.InstanceEvent,
      Bus.LayoutPublished,
      Bus.Notify,
      Bus.PacksChanged,
      Bus.PageCall,
      Bus.Ping,
      Bus.PolicyDecision,
      Bus.Program,
      Bus.ProgramRows,
      Bus.Progress,
      Bus.ReadingChanged,
      Bus.Request,
      Bus.ScheduleCompleted,
      Bus.ScheduleTurnDue,
      Bus.ScheduleRun,
      Bus.Schedules,
      Bus.Session,
      Bus.SettingsChanged,
      Bus.ShareChanged,
      Bus.SharedThreadChanged,
      Bus.SystemStatus,
      Bus.ThreadEvent,
      Bus.ThreadListed,
      Bus.Tinctures,
      Bus.VaultEntry,
      Bus.VaultEntryChanged,
      Bus.Webhooks,
      Day,
      HeldTask,
      HostState,
      Instances,
      Instances.Description,
      Instances.Gate,
      Instances.Lease,
      Instances.Opener,
      Instances.Owner,
      Instances.Registry,
      Instances.Resolver,
      Instances.Route,
      Instances.Supervisor,
      OtelTenantHandler,
      Platform.Settings,
      Platform.Settings.Roster,
      Providers.Files,
      Providers.Threads,
      ReleaseChannel,
      Requests,
      RetentionScheduler,
      RuntimeConfig,
      SeedOffer,
      StandingWatch,
      StorageReserve,
      StorageReserve.Readings,
      Telemetry.Catalog,
      TelemetryBridge
    ],
    check: [aliases: true]

  @doc """
  Every module of the host that holds work for a CYFR between requests or
  has a time its work is due (`Prima.InstanceParticipant`): the retention
  scheduler, the seed offer, the storage reserve's monitor, the requests
  waiting on a person and the standing watch, each with the behaviour's
  defaults until the slice that keys it overrides them. The composition
  root hands this list to the owner of the openings.
  """
  @spec participants() :: [module()]
  def participants do
    [
      Cyfr.RetentionScheduler,
      Cyfr.SeedOffer,
      Cyfr.StorageReserve,
      Cyfr.Requests,
      Cyfr.StandingWatch
    ]
  end
end
