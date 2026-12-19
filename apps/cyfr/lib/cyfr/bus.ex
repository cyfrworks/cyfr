# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Bus do
  @moduledoc """
  The one place a message crosses the PubSub server (`Cyfr.PubSub`): every
  topic named once, the struct each one carries, who puts it there, who
  hears it, and the checks every publish and subscribe passes.

  `topics/0` is the roster. Each topic has a scope and exactly one payload
  struct under `Cyfr.Bus.*`, whose closed `kinds/0` union says what
  happened; a publisher builds it with the struct's constructor and a
  subscriber matches it. Payloads carry plain values and never a schema,
  a context or a credential.

  ## Scopes

    * `:tenant` — prefixed `i:<instance_id>:tenant:<athanor_id>:`
      (`prefix/1`), built from an actor: its CYFR and its athanor.
      `broadcast/3` publishes only when the topic's prefix, the actor's
      CYFR and athanor and the payload's athanor agree and the payload is
      the struct declared for the topic; otherwise it answers
      `{:error, :cross_tenant}` and emits `[:cyfr, :bus, :publish_refused]`.
      `subscribe/2` refuses a topic outside the actor's own prefix.
    * `:global` — deliberately unscoped by athanor, each with the reason
      its row gives (`topics/0`). Only those topics pass
      `broadcast_global/3`, `subscribe_global/2` and
      `unsubscribe_global/2`.
    * `:host` — the host's own topics, which carry no CYFR (`instances`,
      `health_check:<nonce>`): `broadcast_host/2`, `subscribe_host/1` and
      `unsubscribe_host/1`.

  A tenant or global topic is one CYFR's, under `"i:" <> id <> ":"`, the
  id of the instance the actor or the call names, which this module alone
  puts: a tenant topic's builder takes it from the actor (`prefix/1`), and
  a global topic's caller names the topic without it, the bus putting it
  on as it reaches PubSub. The roster's templates name each topic within
  its CYFR. Two CYFRs that hold the same athanor id hold two topics, so a
  process subscribed to both hears each message once, on its CYFR's
  topic.

  ## The CYFR a message is about

  Every message of a tenant or global topic names the opening of the CYFR
  it is about: its payload's `instance`, which `broadcast/3` sets from the
  actor's and `broadcast_global/3` from the instance it is given; a
  payload that already names another is refused. The global functions
  take the instance whose topic they reach (`broadcast_global/3`,
  `subscribe_global/2`, `unsubscribe_global/2`, `subscribe_standing/1`,
  `unsubscribe_standing/1`). A subscriber receives the payload struct
  alone. The host's topics carry no CYFR.

  ## Who publishes

  Broadcast follows commit: the layer that owns a fact publishes it from
  the committed change. The foundations below the host emit `:telemetry`
  and never touch this module; the host's bridge (`Cyfr.TelemetryBridge`)
  is the one place an event becomes a message. Execution deltas are the
  documented exception: numbered for replay and broadcast as they are
  pushed, kept only in `Opus.Events`' bounded replay buffer and never
  persisted.
  """

  alias Prima.Actor

  alias Cyfr.Bus.{
    ApiKeys,
    AthanorArchived,
    BoundedDispatcher,
    Build,
    CallerInvalidated,
    Cards,
    AgentsChanged,
    Attention,
    Connections,
    Entries,
    CrewActivity,
    CrewPending,
    Execution,
    ExecutionEvent,
    FeedPublished,
    FeedRun,
    FileListed,
    FileOffer,
    FrameCredential,
    FrameState,
    FrameTold,
    InstanceEvent,
    LayoutPublished,
    Notify,
    PacksChanged,
    PageCall,
    Ping,
    PolicyDecision,
    Program,
    ProgramRows,
    Progress,
    Prompt,
    ReadingChanged,
    Request,
    ScheduleCompleted,
    ScheduleTurnDue,
    ScheduleRun,
    Schedules,
    Session,
    SettingsChanged,
    ShareChanged,
    SharedThreadChanged,
    SystemStatus,
    ThreadEvent,
    ThreadListed,
    Tinctures,
    VaultEntry,
    VaultEntryChanged,
    Webhooks
  }

  @pubsub Cyfr.PubSub
  @tenant "tenant:"

  # The roster. `match` is how a topic string is recognised (its whole
  # base, or a base followed by a subject id); `template` is how it reads.
  # A consumer spelt `stream:<name>` is the grant holder of that declared
  # stream, which hears the topic through the stream delivery.
  @topics [
    # --- tenant: the console's dashboards ---
    %{
      key: :executions,
      scope: :tenant,
      struct: Execution,
      match: {:exact, "bus:executions"},
      template: "tenant:<athanor_id>:bus:executions",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: [
        "PrismWeb.ExecutionsLive",
        "PrismWeb.SchedulesLive",
        "PrismWeb.SettingsLive.SystemLive",
        "stream:runs.changes"
      ],
      reason: "an execution's lifecycle, for the athanor's own dashboards and canvases"
    },
    %{
      key: :requests,
      scope: :tenant,
      struct: Request,
      match: {:exact, "bus:requests"},
      template: "tenant:<athanor_id>:bus:requests",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: [
        "PrismWeb.ActivitiesLive",
        "PrismWeb.SettingsLive.SystemLive"
      ],
      reason: "an /mcp request of the athanor was answered, so its call log grew"
    },
    %{
      key: :entries,
      scope: :tenant,
      struct: Entries,
      match: {:exact, "bus:entries"},
      template: "tenant:<athanor_id>:bus:entries",
      producers: [
        "Cyfr.TelemetryBridge",
        "Compendium.Providers.Entry",
        "Compendium.Providers.Registry"
      ],
      consumers: [
        "PrismWeb.CompendiumLive",
        "PrismWeb.EntryLive",
        "PrismWeb.RegistryLive",
        "PrismWeb.SchedulesLive",
        "PrismWeb.ThreadPaneLive",
        "PrismWeb.AquaLive",
        "Aqua.Status",
        "stream:entries.changes"
      ],
      reason:
        "the athanor's entries, or the push tokens its person publishes them under, " <>
          "changed after the change committed, for its dashboards and canvases"
    },
    %{
      key: :builds,
      scope: :tenant,
      struct: Build,
      match: {:exact, "bus:builds"},
      template: "tenant:<athanor_id>:bus:builds",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["PrismWeb.BuildsLive"],
      reason: "every build of the athanor, for the Builds page's line of those in flight"
    },
    %{
      key: :schedule_runs,
      scope: :tenant,
      struct: ScheduleRun,
      match: {:exact, "bus:schedule_runs"},
      template: "tenant:<athanor_id>:bus:schedule_runs",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: [
        "PrismWeb.ActivitiesLive",
        "PrismWeb.SettingsLive.SystemLive",
        "stream:schedule_runs.changes"
      ],
      reason: "a schedule of the athanor fired or failed, for its dashboards and canvases"
    },
    %{
      key: :feed_runs,
      scope: :tenant,
      struct: FeedRun,
      match: {:exact, "bus:feed_runs"},
      template: "tenant:<athanor_id>:bus:feed_runs",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["PrismWeb.ActivitiesLive", "PrismWeb.SettingsLive.SystemLive"],
      reason: "a feed of the athanor fired or failed, apart from its schedules' firings"
    },
    %{
      key: :tinctures,
      scope: :tenant,
      struct: Tinctures,
      match: {:exact, "bus:tinctures"},
      template: "tenant:<athanor_id>:bus:tinctures",
      producers: ["Cyfr.TelemetryBridge", "Compendium.ProjectionReconciler"],
      consumers: [
        "PrismWeb.ActivitiesLive",
        "PrismWeb.SettingsLive.SystemLive",
        "Prism.TinctureRegistry",
        "PrismWeb.ShellLive"
      ],
      reason: "a tincture of the athanor was invoked, or its tinctures changed"
    },
    %{
      key: :enforcement,
      scope: :tenant,
      struct: PolicyDecision,
      match: {:exact, "bus:enforcement"},
      template: "tenant:<athanor_id>:bus:enforcement",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["PrismWeb.EnforcementsLive"],
      reason: "the athanor's enforcement log recorded a decision"
    },
    %{
      key: :webhooks,
      scope: :tenant,
      struct: Webhooks,
      match: {:exact, "bus:webhooks"},
      template: "tenant:<athanor_id>:bus:webhooks",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["PrismWeb.WebhooksLive", "PrismWeb.SystemLayer.Listener"],
      reason: "the athanor's webhook rows changed"
    },
    %{
      key: :api_keys,
      scope: :tenant,
      struct: ApiKeys,
      match: {:exact, "bus:api_keys"},
      template: "tenant:<athanor_id>:bus:api_keys",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["PrismWeb.ApiKeysLive", "PrismWeb.SystemLayer.Listener"],
      reason: "the athanor's API key rows changed"
    },
    %{
      key: :program_rows,
      scope: :tenant,
      struct: ProgramRows,
      match: {:exact, "bus:program_rows"},
      template: "tenant:<athanor_id>:bus:program_rows",
      producers: ["Opus.Programs.Operations", "Opus.Programs.Mcp"],
      consumers: [
        "PrismWeb.ProgramsLive",
        "PrismWeb.McpServersLive",
        "PrismWeb.AquaLive",
        "PrismWeb.AquaToolsLive",
        "PrismWeb.ThreadPaneLive",
        "Emissary.MCP.Subscriptions"
      ],
      reason: "the athanor's programs, or the tool lists of those CYFR talks MCP to, changed"
    },
    %{
      key: :connections,
      scope: :tenant,
      struct: Connections,
      match: {:exact, "bus:connections"},
      template: "tenant:<athanor_id>:bus:connections",
      producers: ["Opus.ToolServers.Provider"],
      consumers: [
        "PrismWeb.McpServersLive",
        "PrismWeb.AquaToolsLive",
        "Emissary.MCP.Subscriptions"
      ],
      reason: "the athanor's connections changed"
    },
    %{
      key: :schedules,
      scope: :tenant,
      struct: Schedules,
      match: {:exact, "bus:schedules"},
      template: "tenant:<athanor_id>:bus:schedules",
      producers: ["Opus.Schedules.Changes", "Compendium.Cascade"],
      consumers: ["PrismWeb.SchedulesLive", "stream:schedules.changes"],
      reason: "a schedule row of the athanor changed or was removed, after the write committed"
    },
    %{
      key: :feeds,
      scope: :tenant,
      struct: FeedPublished,
      match: {:exact, "bus:feeds"},
      template: "tenant:<athanor_id>:bus:feeds",
      producers: ["Opus.Feeds", "Opus.Schedules.Scheduler"],
      consumers: ["stream:feed.results", "PrismWeb.SchedulesLive"],
      reason:
        "the athanor's feeds' accepted results, each after its accept committed, on one " <>
          "topic: a canvas's grant names a feed as its subject and its delivery drops every " <>
          "other feed's payload"
    },
    %{
      key: :vault_changed,
      scope: :tenant,
      struct: VaultEntryChanged,
      match: {:exact, "bus:vault_changed"},
      template: "tenant:<athanor_id>:bus:vault_changed",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: [
        "PrismWeb.AquaLive",
        "PrismWeb.VaultLive",
        "PrismWeb.ThreadPaneLive",
        "PrismWeb.SystemLayer.Listener"
      ],
      reason: "a vault entry of the athanor changed; no material travels"
    },
    %{
      key: :vault_entries,
      scope: :tenant,
      struct: VaultEntry,
      match: {:exact, "bus:vault_entries"},
      template: "tenant:<athanor_id>:bus:vault_entries",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["Aqua.Status", "stream:vault.changes"],
      reason:
        "a vault entry of the athanor as a committed write left it, for its canvases: its " <>
          "name, credential kind and standing, never material, fields or a last use"
    },
    %{
      key: :crew_activity,
      scope: :tenant,
      struct: CrewActivity,
      match: {:exact, "bus:crew_activity"},
      template: "tenant:<athanor_id>:bus:crew_activity",
      producers: ["Aqua.Crew.Activity"],
      consumers: ["stream:activity.changes"],
      reason:
        "a crew member's job began or ended in the athanor, for its canvases; never the " <>
          "task's text"
    },
    %{
      key: :files,
      scope: :tenant,
      struct: FileListed,
      match: {:exact, "bus:files"},
      template: "tenant:<athanor_id>:bus:files",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["stream:files.changes"],
      reason:
        "a file under the athanor's data/ as a committed write or delete left it, and an " <>
          "offer waiting for its person, for its canvases; never a file's contents"
    },
    %{
      key: :agents,
      scope: :tenant,
      struct: AgentsChanged,
      match: {:exact, "bus:agents"},
      template: "tenant:<athanor_id>:bus:agents",
      producers: ["Aqua.Files.Index"],
      consumers: ["Aqua.Status", "PrismWeb.ThreadPaneLive", "PrismWeb.AquaLive"],
      reason:
        "Aqua or a crew member of the athanor changed, after the agents index's rewrite " <>
          "committed, so an open thread and the status watch read again whether Aqua can " <>
          "answer; it names nothing"
    },
    %{
      key: :packs,
      scope: :tenant,
      struct: PacksChanged,
      match: {:exact, "bus:packs"},
      template: "tenant:<athanor_id>:bus:packs",
      producers: ["Aqua.Files.Packs"],
      consumers: ["PrismWeb.AquaToolsLive"],
      reason:
        "a pack of scrolls of the athanor changed, after its write committed, so the page " <>
          "of what Aqua may use reads its Scrolls again; it names nothing"
    },
    %{
      key: :system,
      scope: :tenant,
      struct: SystemStatus,
      match: {:exact, "bus:system"},
      template: "tenant:<athanor_id>:bus:system",
      producers: ["Aqua.Status"],
      consumers: ["stream:system.changes"],
      reason:
        "how the athanor's CYFR stands, its health, storage, brains and release, for its " <>
          "canvases, told when a fact of it moves"
    },
    %{
      key: :notify,
      scope: :tenant,
      struct: Notify,
      match: {:exact, "notify"},
      template: "tenant:<athanor_id>:notify",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: [
        "PrismWeb.ShellLive",
        "PrismWeb.AquaPanelLive",
        "PrismWeb.AquaLive",
        "PrismWeb.AquaToolsLive",
        "PrismWeb.ThreadPaneLive",
        "PrismWeb.WaitingPasskeys",
        "Aqua.Runner"
      ],
      reason: "the athanor's fan-in: what its person's open views hear happened"
    },
    # --- tenant: one subject at a time ---
    %{
      key: :progress,
      scope: :tenant,
      struct: Progress,
      match: {:prefix, "progress:"},
      template: "tenant:<athanor_id>:progress:<build|register|pull|request>:<id>",
      dispatcher: BoundedDispatcher,
      producers: ["Compendium.Builds.Provider", "Compendium.Providers.Entry"],
      consumers: ["PrismWeb.BuildsLive", "PrismWeb.CompendiumLive", "Emissary.Web.MCPController"],
      reason:
        "one build's, registration's or pull's progress, on its own topic and on the " <>
          "topic of the MCP request it runs for; bounded per subscriber"
    },
    %{
      key: :execution_events,
      scope: :tenant,
      struct: ExecutionEvent,
      match: {:prefix, "execution:events:"},
      template: "tenant:<athanor_id>:execution:events:<execution_id>",
      producers: ["Opus.Events"],
      consumers: [
        "Emissary.Web.ExecutionEventsController",
        "Emissary.Web.TinctureDataController",
        "Aqua.Loop.Stream"
      ],
      reason:
        "one execution's stream: durable rows after commit, and deltas numbered for " <>
          "replay, kept only in the bounded replay buffer and never persisted"
    },
    %{
      key: :layouts,
      scope: :tenant,
      struct: LayoutPublished,
      match: {:prefix, "bus:layouts:"},
      template: "tenant:<athanor_id>:bus:layouts:<user_id>",
      producers: ["Compendium.Providers.Layout", "PrismWeb.SettingsLive.PreferencesLive"],
      consumers: ["PrismWeb.SettingsLive.PreferencesLive", "PrismWeb.ShellLive"],
      reason:
        "one person's layout was published, or their preferences changed, on that person's own topic, so their open " <>
          "shells and Preferences pages read it again and no other person's hear it"
    },
    %{
      key: :thread,
      scope: :tenant,
      struct: ThreadEvent,
      match: {:prefix, "thread:"},
      template: "tenant:<athanor_id>:thread:<thread_id>",
      producers: ["Aqua.Tape"],
      # The panel reads a workspace thread's steps on it, and the shell's
      # browser view the thread's browser.
      consumers: [
        "Aqua.Runner",
        "PrismWeb.ThreadPaneLive",
        "PrismWeb.AquaPanelLive",
        "PrismWeb.ShellLive.BrowserLive"
      ],
      reason: "one thread's committed rows and its runner's live state"
    },
    %{
      key: :prompts,
      scope: :tenant,
      struct: Prompt,
      match: {:prefix, "bus:prompts:"},
      template: "tenant:<athanor_id>:bus:prompts:<user_id>",
      producers: ["Cyfr.TelemetryBridge"],
      # Heard through the stream's delivery: the system layer's listener in
      # Prism and the device channel's forwarder for a paired glass.
      consumers: ["stream:prompt.changes"],
      reason:
        "a record that waits on one person moved, on that person's own topic, so no other " <>
          "person learns of it; it carries the record's kind and ref, what happened to it " <>
          "(its fact) and its expiry, and a client reads the record from its owner under " <>
          "its own session"
    },
    %{
      key: :attention,
      scope: :tenant,
      struct: Attention,
      match: {:prefix, "bus:attention:"},
      template: "tenant:<athanor_id>:bus:attention:<user_id>",
      producers: ["Cyfr.TelemetryBridge", "Opus.Schedules.Changes"],
      consumers: ["stream:attention.changes"],
      reason:
        "what waits for one person, on that person's own topic, so no other person learns " <>
          "of it: a reference to a record its owner keeps, never a second record"
    },
    %{
      key: :cards,
      scope: :tenant,
      struct: Cards,
      match: {:prefix, "bus:cards:"},
      template: "tenant:<athanor_id>:bus:cards:<thread>",
      producers: ["Cyfr.TelemetryBridge", "Aqua.Reading"],
      consumers: ["stream:cards.changes", "PrismWeb.AquaPanelLive"],
      reason:
        "one thread's cards moved, on that thread's own topic (a workspace thread's id, or " <>
          "daily for every daily thread), so a frame bound to one thread hears no other " <>
          "thread's cards; Aqua's panel reads again whether a daily card waits; and the " <>
          "person's zone moved, which moves the day the daily picture names"
    },
    %{
      key: :frame_state,
      scope: :tenant,
      struct: FrameState,
      match: {:prefix, "bus:frame_state:"},
      template: "tenant:<athanor_id>:bus:frame_state:<scope>",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["stream:frame.state"],
      reason:
        "one key of a frame's state moved, on its scope's own topic (an own thread's id, or " <>
          "daily:<athanor_id> for the shelf), so a frame bound to one scope hears no other's"
    },
    %{
      key: :frame_told,
      scope: :tenant,
      struct: FrameTold,
      match: {:prefix, "bus:frame_told:"},
      template: "tenant:<athanor_id>:bus:frame_told:<scope>",
      producers: ["Emissary.Web.FrameSocket"],
      consumers: ["stream:frame.told"],
      reason:
        "a frame told the other open frames of its scope, on that scope's own topic, never " <>
          "stored: a frame bound to one scope hears no other's tells"
    },
    %{
      key: :threads,
      scope: :tenant,
      struct: ThreadListed,
      match: {:prefix, "bus:threads:"},
      template: "tenant:<athanor_id>:bus:threads:<user_id>",
      producers: ["Cyfr.Providers.Threads", "Cyfr.TelemetryBridge"],
      consumers: ["stream:threads.changes", "Opus.Browser"],
      reason:
        "one person's list of threads moved, on that person's own topic: a shared thread is " <>
          "told to each of its people in their own athanor, never a message"
    },
    %{
      key: :programs,
      scope: :tenant,
      struct: Program,
      match: {:prefix, "bus:programs:"},
      template: "tenant:<athanor_id>:bus:programs:<user_id>",
      producers: ["Opus.Programs.Terminal", "Opus.Programs.Box"],
      consumers: ["PrismWeb.ProgramsLive"],
      reason:
        "one person's running program sessions moved, on that person's own topic, so their " <>
          "pages list them and no other person learns what they run; it carries what " <>
          "`Opus.Programs.running/1` answers and nothing a program printed or was typed"
    },
    # --- global: unscoped on purpose ---
    %{
      key: :vault_changed_global,
      scope: :global,
      struct: VaultEntryChanged,
      match: {:exact, "sanctum:vault_changed"},
      template: "sanctum:vault_changed",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["Opus.ToolServers.Reconciler"],
      reason:
        "server-wide credential reconciliation: for a changed vault name, one " <>
          "reconciler releases the programs whose environment names it and stops the " <>
          "connections whose headers name it, and raises their epochs, whichever " <>
          "athanor owns them"
    },
    %{
      key: :athanor_archived_global,
      scope: :global,
      struct: AthanorArchived,
      match: {:exact, "sanctum:athanor_archived"},
      template: "sanctum:athanor_archived",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: [
        "Opus.ArchiveWatch",
        "Opus.ToolServers.Reconciler",
        "CyfrWeb.ContextGuard"
      ],
      reason: "stops the processes serving an archived athanor from outside any tenant topic"
    },
    %{
      key: :caller_invalidated_global,
      scope: :global,
      struct: CallerInvalidated,
      match: {:exact, "sanctum:caller_invalidated"},
      template: "sanctum:caller_invalidated",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["Cyfr.StandingWatch", "CyfrWeb.ContextGuard"],
      reason: "drops a session's cached authorization decision wherever its CYFR holds one"
    },
    %{
      key: :sessions,
      scope: :global,
      struct: Session,
      match: {:exact, "sanctum:sessions"},
      template: "sanctum:sessions",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["CyfrWeb.ContextGuard"],
      reason:
        "an internal auth signal keyed by person; a revocation reaches every socket, and " <>
          "a session begun goes on to the view, whose lists of people and devices follow it"
    },
    %{
      key: :frame_credentials,
      scope: :global,
      struct: FrameCredential,
      match: {:prefix, "sanctum:frame_credentials:"},
      template: "sanctum:frame_credentials:<user_id>",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: [
        "Emissary.Web.FrameSocket",
        "Emissary.Web.TinctureDataController",
        "PrismWeb.ShellLive"
      ],
      reason:
        "the subject is the person whose frame it is: a frame's stream connection " <>
          "ends its subscriptions, and a frame's invoke its run's events, at once " <>
          "when its frame credential is suspended or revoked, and the shell closes " <>
          "a visit's window when its credential is revoked"
    },
    %{
      key: :shared_threads,
      scope: :global,
      struct: SharedThreadChanged,
      match: {:prefix, "sanctum:shared_threads:"},
      template: "sanctum:shared_threads:<user_id>",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: [
        "PrismWeb.AquaPanelLive",
        "PrismWeb.SharedThreadLive",
        "PrismWeb.ShellLive",
        "PrismWeb.VaultLive"
      ],
      reason:
        "the subject is the person: a shared thread is no athanor's, so its change is told " <>
          "to each of its people on their own topic"
    },
    %{
      key: :reading,
      scope: :global,
      struct: ReadingChanged,
      match: {:prefix, "aqua:reading:"},
      template: "aqua:reading:<user_id>",
      producers: ["Aqua.Reading"],
      consumers: ["PrismWeb.ShellLive"],
      reason:
        "the subject is the person: their time zone reads their one day in every athanor " <>
          "they open, so each of their screens says the day it now reads"
    },
    # --- instance rows: a frame's grant names one, picked from its
    # credential row (`granted: true`); no declaration does
    # (`grantable?/2`) ---
    %{
      key: :shared_thread_cards,
      scope: :global,
      granted: true,
      struct: Cards,
      match: {:prefix, "shared_thread:"},
      template: "shared_thread:<thread>",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["Emissary.Web.FrameSocket"],
      reason:
        "a shared thread's cards moved: the thread is no athanor's, so its cards ride a row " <>
          "of its CYFR keyed by the thread, granted to a frame bound to it alone"
    },
    %{
      key: :shared_thread_state,
      scope: :global,
      granted: true,
      struct: FrameState,
      match: {:prefix, "shared_thread_state:"},
      template: "shared_thread_state:<thread>",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["Emissary.Web.FrameSocket"],
      reason:
        "one key of a shared thread's state moved: the thread is no athanor's, so its state " <>
          "rides a row of its CYFR keyed by the thread, granted to a frame bound to it alone"
    },
    %{
      key: :shared_thread_told,
      scope: :global,
      granted: true,
      struct: FrameTold,
      match: {:prefix, "shared_thread_told:"},
      template: "shared_thread_told:<thread>",
      producers: ["Emissary.Web.FrameSocket"],
      consumers: ["Emissary.Web.FrameSocket"],
      reason:
        "a frame of a shared thread told the others: the thread is no athanor's, so its tells " <>
          "ride a row of its CYFR keyed by the thread, granted to a frame bound to it alone"
    },
    %{
      key: :tincture_state,
      scope: :global,
      granted: true,
      struct: FrameState,
      match: {:prefix, "tincture_state:"},
      template: "tincture_state:<scope>",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["Emissary.Web.FrameSocket"],
      reason:
        "one key of a tincture's state moved: its owner's window and every visitor of a share " <>
          "read one state, so it rides a row of its CYFR keyed by the scope, never a tenant's"
    },
    %{
      key: :tincture_told,
      scope: :global,
      granted: true,
      struct: FrameTold,
      match: {:prefix, "tincture_told:"},
      template: "tincture_told:<scope>",
      producers: ["Emissary.Web.FrameSocket"],
      consumers: ["Emissary.Web.FrameSocket"],
      reason:
        "a frame of a tincture told the others: its owner's window and every visitor of a " <>
          "share hear one scope, so it rides a row of its CYFR keyed by the scope"
    },
    %{
      key: :platform_notify,
      scope: :global,
      struct: Notify,
      match: {:exact, "platform:notify"},
      template: "platform:notify",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["PrismWeb.SettingsLive.PeopleLive"],
      reason: "the audience is the operator, outside any athanor"
    },
    %{
      key: :instances,
      scope: :host,
      struct: InstanceEvent,
      match: {:exact, "instances"},
      template: "instances",
      producers: ["Cyfr.Instances.Owner"],
      consumers: [
        "Aqua.Crew",
        "Aqua.PageCalls",
        "Aqua.RunnerRecovery",
        "Aqua.ScheduleNotes",
        "Aqua.ScheduleTurns",
        "Cyfr.RetentionScheduler",
        "Cyfr.StandingWatch",
        "Opus.ToolServers.Reconciler",
        "Opus.ArchiveWatch",
        "Opus.Brain.Cleanup",
        "Opus.Schedules.Scheduler"
      ],
      reason:
        "the host's own topic: an opening of a CYFR opened, is closing or closed, " <>
          "named by its instance and carrying none of its data"
    },
    %{
      key: :health_check,
      scope: :host,
      struct: Ping,
      match: {:prefix, "health_check:"},
      template: "health_check:<nonce>",
      producers: ["Emissary.Web.HealthController"],
      consumers: ["Emissary.Web.HealthController"],
      reason: "a prober's round trip to itself; no tenant data crosses it"
    },
    %{
      key: :schedule_completions,
      scope: :global,
      struct: ScheduleCompleted,
      match: {:exact, "cyfr:schedule_completions"},
      template: "cyfr:schedule_completions",
      producers: ["Opus.Schedules.Scheduler"],
      consumers: ["Aqua.ScheduleNotes"],
      reason:
        "a committed completion of any athanor's schedule; it only wakes the consumer, " <>
          "which drains that athanor's notes"
    },
    %{
      key: :schedule_turns,
      scope: :global,
      struct: ScheduleTurnDue,
      match: {:exact, "aqua:schedule_turns"},
      template: "aqua:schedule_turns",
      producers: ["Opus.Schedules.Scheduler"],
      consumers: ["Aqua.ScheduleTurns"],
      reason:
        "a committed claim of an Aqua line of any athanor; it only wakes the " <>
          "consumer, which starts only the claims its own boot holds"
    },
    %{
      key: :page_calls,
      scope: :global,
      struct: PageCall,
      match: {:exact, "aqua:page_calls"},
      template: "aqua:page_calls",
      producers: ["Opus.Browser"],
      consumers: ["Aqua.PageCalls"],
      reason:
        "a page's call is held where the person's browser runs, and the runner of its " <>
          "thread hears it from outside that page: the thread's claim decides which " <>
          "runner takes it"
    },
    %{
      key: :crew_deliveries,
      scope: :global,
      struct: CrewPending,
      match: {:exact, "aqua:crew_deliveries"},
      template: "aqua:crew_deliveries",
      producers: ["Aqua.Tape"],
      consumers: ["Aqua.Crew"],
      reason:
        "a committed crew record of any athanor; it only wakes the consumer, " <>
          "whose job claim delivers it once"
    },
    %{
      key: :settings_changed,
      scope: :global,
      struct: SettingsChanged,
      match: {:exact, "cyfr:settings_changed"},
      template: "cyfr:settings_changed",
      producers: ["Cyfr.Platform.Settings"],
      consumers: ["PrismWeb.SettingsLive.PlatformLive"],
      reason:
        "the platform settings are a CYFR's, not an athanor's: a committed write, " <>
          "which Settings' Platform page lists again"
    },
    %{
      key: :shares,
      scope: :global,
      struct: ShareChanged,
      match: {:exact, "sanctum:shares"},
      template: "sanctum:shares",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: [
        "PrismWeb.VaultLive",
        "PrismWeb.SystemLayer.Listener",
        "PrismWeb.ShellLive",
        "PrismWeb.AquaLive"
      ],
      reason:
        "a share's recipients live in other athanors and must read again what they are " <>
          "offered: a change, by share id and kind alone, sends every page that shows a " <>
          "share back to the operations, which answer each under its own context"
    },
    %{
      key: :file_offers,
      scope: :global,
      struct: FileOffer,
      match: {:prefix, "arca:file_offers:"},
      template: "arca:file_offers:<user_id>",
      producers: ["Cyfr.TelemetryBridge"],
      consumers: ["PrismWeb.FilesLive", "PrismWeb.ShellLive.Waiting"],
      reason:
        "an offer crosses athanors and is addressed to a person, not an athanor: each " <>
          "person it concerns hears its transitions on their own topic, and a page reads " <>
          "the offers again under its own session"
    }
  ]

  @typedoc "A topic's scope."
  @type scope :: :tenant | :global | :host

  @typedoc "A row of the roster."
  @type row :: %{
          required(:key) => atom(),
          required(:scope) => scope(),
          required(:struct) => module(),
          required(:template) => String.t(),
          required(:producers) => [String.t()],
          required(:consumers) => [String.t()],
          required(:reason) => String.t(),
          optional(atom()) => term()
        }

  @typedoc "A subject whose progress rides `progress/2`."
  @type subject :: {:build | :register | :pull | :request, String.t()}

  # ---------------------------------------------------------------------------
  # The roster
  # ---------------------------------------------------------------------------

  @doc """
  Every topic: its key (the function that names it), scope, payload
  struct, the modules that publish and hear it, and why it is scoped as
  it is. The one roster; the tests read the tree against it.
  """
  @spec topics() :: [row()]
  def topics, do: Enum.map(@topics, &Map.delete(&1, :match))

  @doc """
  Whether the roster key `key` names a topic of the roster. A pure
  lookup: what a provider's stream declaration names
  (`Prima.Provider.Stream`) is checked against it at boot.
  """
  @spec topic?(atom()) :: boolean()
  def topic?(key) when is_atom(key), do: match?({:ok, _row}, row_by_key(key))

  @doc """
  Whether a stream on the roster key `key` can be granted with a subject
  (`subject?` true) or without one: the row is a tenant topic, so the
  tenant prefix scopes every grant to its holder's athanor, and a
  subject-taking stream rides a row whose topics end in a subject id
  while a subject-less one rides a row that is one topic. An instance row
  (`granted: true`) answers false: a grant names one only as its frame's
  credential row picks it, so no declaration may.
  """
  @spec grantable?(atom(), boolean()) :: boolean()
  def grantable?(key, subject?) when is_boolean(subject?) do
    case row_by_key(key) do
      {:ok, %{scope: :tenant, match: {:exact, _}}} -> not subject?
      {:ok, %{scope: :tenant, match: {:prefix, _}}} -> subject?
      _ -> false
    end
  end

  @doc """
  The concrete topic a stream grant (`Prima.StreamGrant`) admits for
  `actor`: the grant's roster key under the actor's tenant prefix,
  followed by the grant's subject for a row that takes one; or, for an
  instance row (`granted: true`), the row's topic of the actor's CYFR
  keyed by the grant's subject, which it always takes. A key that is
  neither, or a subject the row's shape does not take, raises: the gate
  admits only declared streams and picks an instance row from a frame's
  credential row alone, and the host checks every declaration against
  this roster at boot (`grantable?/2`).
  """
  @spec granted_topic(Actor.t(), Prima.StreamGrant.t()) :: String.t()
  def granted_topic(%Actor{} = actor, %Prima.StreamGrant{topic: key, subject: subject}) do
    case {row_by_key(key), subject} do
      {{:ok, %{scope: :tenant, match: {:exact, base}}}, nil} ->
        prefix(actor) <> base

      {{:ok, %{scope: :tenant, match: {:prefix, base}}}, subject}
      when is_binary(subject) and subject != "" ->
        prefix(actor) <> base <> subject

      {{:ok, %{scope: :global, granted: true, match: {:prefix, base}}}, subject}
      when is_binary(subject) and subject != "" ->
        of(instance!(actor), base <> subject)

      _ ->
        raise ArgumentError,
              "a stream grant names a tenant topic of Cyfr.Bus, or an instance row, and the " <>
                "subject its row takes, got #{Prima.LoggerContext.shape(key)}"
    end
  end

  # An instance row's topic is its CYFR's: an actor of none has none.
  defp instance!(%Actor{instance: %Prima.Instance{} = instance}), do: instance

  defp instance!(%Actor{instance: instance}) do
    raise ArgumentError,
          "an instance row requires an actor of a CYFR, got #{Prima.LoggerContext.shape(instance)}"
  end

  @doc """
  The tenant prefix of `actor`'s athanor in its CYFR:
  `i:<instance_id>:tenant:<athanor_id>:`. An actor with no instance, or
  with a nil or empty athanor, is a bug and raises; there is no default
  CYFR or tenant to route to.
  """
  @spec prefix(Actor.t()) :: String.t()
  def prefix(%Actor{instance: %Prima.Instance{} = instance, athanor_id: athanor_id})
      when is_binary(athanor_id) and athanor_id != "",
      do: of(instance, @tenant <> athanor_id <> ":")

  def prefix(%Actor{instance: %Prima.Instance{}, athanor_id: athanor_id}) do
    raise ArgumentError,
          "a tenant topic requires an actor with a non-empty athanor_id, " <>
            "got #{Prima.LoggerContext.shape(athanor_id)}"
  end

  def prefix(%Actor{instance: instance}) do
    raise ArgumentError,
          "a tenant topic requires an actor of a CYFR, " <>
            "got #{Prima.LoggerContext.shape(instance)}"
  end

  def prefix(other) do
    raise ArgumentError,
          "a tenant topic requires a Prima.Actor, got #{Prima.LoggerContext.shape(other)}"
  end

  # ---------------------------------------------------------------------------
  # Tenant topics
  # ---------------------------------------------------------------------------

  @doc "Execution lifecycle (`Cyfr.Bus.Execution`)."
  @spec executions(Actor.t()) :: String.t()
  def executions(actor), do: prefix(actor) <> "bus:executions"

  @doc "Each `/mcp` request answered (`Cyfr.Bus.Request`)."
  @spec requests(Actor.t()) :: String.t()
  def requests(actor), do: prefix(actor) <> "bus:requests"

  @doc "The athanor's entries (`Cyfr.Bus.Entries`)."
  @spec entries(Actor.t()) :: String.t()
  def entries(actor), do: prefix(actor) <> "bus:entries"

  @doc "Every build of the athanor (`Cyfr.Bus.Build`)."
  @spec builds(Actor.t()) :: String.t()
  def builds(actor), do: prefix(actor) <> "bus:builds"

  @doc "Schedule firings and failures (`Cyfr.Bus.ScheduleRun`)."
  @spec schedule_runs(Actor.t()) :: String.t()
  def schedule_runs(actor), do: prefix(actor) <> "bus:schedule_runs"

  @doc "Feed firings and failures (`Cyfr.Bus.FeedRun`)."
  @spec feed_runs(Actor.t()) :: String.t()
  def feed_runs(actor), do: prefix(actor) <> "bus:feed_runs"

  @doc "Tincture invocations and changes (`Cyfr.Bus.Tinctures`)."
  @spec tinctures(Actor.t()) :: String.t()
  def tinctures(actor), do: prefix(actor) <> "bus:tinctures"

  @doc "The enforcement log (`Cyfr.Bus.PolicyDecision`)."
  @spec enforcement(Actor.t()) :: String.t()
  def enforcement(actor), do: prefix(actor) <> "bus:enforcement"

  @doc "Webhook rows (`Cyfr.Bus.Webhooks`)."
  @spec webhooks(Actor.t()) :: String.t()
  def webhooks(actor), do: prefix(actor) <> "bus:webhooks"

  @doc "API key rows (`Cyfr.Bus.ApiKeys`)."
  @spec api_keys(Actor.t()) :: String.t()
  def api_keys(actor), do: prefix(actor) <> "bus:api_keys"

  @doc "Program rows (`Cyfr.Bus.ProgramRows`)."
  @spec program_rows(Actor.t()) :: String.t()
  def program_rows(actor), do: prefix(actor) <> "bus:program_rows"

  @doc "Connections, the remote MCP servers (`Cyfr.Bus.Connections`)."
  @spec connections(Actor.t()) :: String.t()
  def connections(actor), do: prefix(actor) <> "bus:connections"

  @doc "Schedule rows as their committed writes left them (`Cyfr.Bus.Schedules`)."
  @spec schedules(Actor.t()) :: String.t()
  def schedules(actor), do: prefix(actor) <> "bus:schedules"

  @doc """
  The athanor's accepted feed results (`Cyfr.Bus.FeedPublished`), every
  feed on one topic.
  """
  @spec feeds(Actor.t()) :: String.t()
  def feeds(actor), do: prefix(actor) <> "bus:feeds"

  @doc """
  The athanor's vault entries (`Cyfr.Bus.VaultEntryChanged`). The
  server-wide counterpart is `vault_changed_global/0`.
  """
  @spec vault_changed(Actor.t()) :: String.t()
  def vault_changed(actor), do: prefix(actor) <> "bus:vault_changed"

  @doc "The athanor's vault entries as a canvas reads them (`Cyfr.Bus.VaultEntry`)."
  @spec vault_entries(Actor.t()) :: String.t()
  def vault_entries(actor), do: prefix(actor) <> "bus:vault_entries"

  @doc "The athanor's crew jobs beginning and ending (`Cyfr.Bus.CrewActivity`)."
  @spec crew_activity(Actor.t()) :: String.t()
  def crew_activity(actor), do: prefix(actor) <> "bus:crew_activity"

  @doc "The athanor's recent files and waiting offers (`Cyfr.Bus.FileListed`)."
  @spec files(Actor.t()) :: String.t()
  def files(actor), do: prefix(actor) <> "bus:files"

  @doc "The athanor's Aqua or crew changed (`Cyfr.Bus.AgentsChanged`)."
  @spec agents(Actor.t()) :: String.t()
  def agents(actor), do: prefix(actor) <> "bus:agents"

  @doc "The athanor's packs of scrolls changed (`Cyfr.Bus.PacksChanged`)."
  @spec packs(Actor.t()) :: String.t()
  def packs(actor), do: prefix(actor) <> "bus:packs"

  @doc "How the athanor's CYFR stands (`Cyfr.Bus.SystemStatus`)."
  @spec system(Actor.t()) :: String.t()
  def system(actor), do: prefix(actor) <> "bus:system"

  @doc "The athanor's tray fan-in (`Cyfr.Bus.Notify`)."
  @spec notify(Actor.t()) :: String.t()
  def notify(actor), do: prefix(actor) <> "notify"

  @doc """
  One subject's progress (`Cyfr.Bus.Progress`): a build, a registration,
  a pull, or every progress step of one MCP request (`{:request, id}`).
  """
  @spec progress(Actor.t(), subject()) :: String.t()
  def progress(actor, {kind, id})
      when kind in [:build, :register, :pull, :request] and is_binary(id) and id != "",
      do: prefix(actor) <> "progress:#{kind}:" <> id

  @doc "One execution's event stream (`Cyfr.Bus.ExecutionEvent`)."
  @spec execution_events(Actor.t(), String.t()) :: String.t()
  def execution_events(actor, execution_id) when is_binary(execution_id),
    do: prefix(actor) <> "execution:events:" <> execution_id

  @doc """
  One person's layout (`Cyfr.Bus.LayoutPublished`): `user_id` is the
  person whose layout was published, and only that person's shells hear it.
  """
  @spec layouts(Actor.t(), String.t()) :: String.t()
  def layouts(actor, user_id) when is_binary(user_id) and user_id != "",
    do: prefix(actor) <> "bus:layouts:" <> user_id

  @doc "One thread's live events (`Cyfr.Bus.ThreadEvent`)."
  @spec thread(Actor.t(), String.t()) :: String.t()
  def thread(actor, thread_id) when is_binary(thread_id),
    do: prefix(actor) <> "thread:" <> thread_id

  @doc """
  The records that wait on one person (`Cyfr.Bus.Prompt`): `user_id` is
  that person, and only their clients hear it.
  """
  @spec prompts(Actor.t(), String.t()) :: String.t()
  def prompts(actor, user_id) when is_binary(user_id) and user_id != "",
    do: prefix(actor) <> "bus:prompts:" <> user_id

  @doc """
  What waits for one person (`Cyfr.Bus.Attention`): `user_id` is that
  person, and only their clients hear it.
  """
  @spec attention(Actor.t(), String.t()) :: String.t()
  def attention(actor, user_id) when is_binary(user_id) and user_id != "",
    do: prefix(actor) <> "bus:attention:" <> user_id

  @doc """
  One thread's cards (`Cyfr.Bus.Cards`): `thread` is a workspace thread's
  id, or `daily` for the cards of every daily thread, and only what is
  bound to that thread hears it.
  """
  @spec cards(Actor.t(), String.t()) :: String.t()
  def cards(actor, thread) when is_binary(thread) and thread != "",
    do: prefix(actor) <> "bus:cards:" <> thread

  @doc """
  One scope's state (`Cyfr.Bus.FrameState`): `scope` is an own workspace
  thread's id, or `daily:<athanor_id>` for the shelf, and only a frame
  bound to that scope hears it.
  """
  @spec frame_state(Actor.t(), String.t()) :: String.t()
  def frame_state(actor, scope) when is_binary(scope) and scope != "",
    do: prefix(actor) <> "bus:frame_state:" <> scope

  @doc """
  One scope's tells (`Cyfr.Bus.FrameTold`): `scope` as `frame_state/2`
  takes it, and only a frame bound to that scope hears them.
  """
  @spec frame_told(Actor.t(), String.t()) :: String.t()
  def frame_told(actor, scope) when is_binary(scope) and scope != "",
    do: prefix(actor) <> "bus:frame_told:" <> scope

  @doc """
  One person's list of threads (`Cyfr.Bus.ThreadListed`): `user_id` is
  that person, and only their clients hear it.
  """
  @spec threads(Actor.t(), String.t()) :: String.t()
  def threads(actor, user_id) when is_binary(user_id) and user_id != "",
    do: prefix(actor) <> "bus:threads:" <> user_id

  @doc """
  One person's running program sessions (`Cyfr.Bus.Program`): `user_id`
  is that person, whose sessions they are, and only their surfaces hear it.
  """
  @spec programs(Actor.t(), String.t()) :: String.t()
  def programs(actor, user_id) when is_binary(user_id) and user_id != "",
    do: prefix(actor) <> "bus:programs:" <> user_id

  # ---------------------------------------------------------------------------
  # Global topics
  # ---------------------------------------------------------------------------

  @doc "A vault entry changed anywhere on this server (`Cyfr.Bus.VaultEntryChanged`)."
  @spec vault_changed_global() :: String.t()
  def vault_changed_global, do: "sanctum:vault_changed"

  @doc "An athanor was archived (`Cyfr.Bus.AthanorArchived`)."
  @spec athanor_archived_global() :: String.t()
  def athanor_archived_global, do: "sanctum:athanor_archived"

  @doc "An established-caller memo is no longer good (`Cyfr.Bus.CallerInvalidated`)."
  @spec caller_invalidated_global() :: String.t()
  def caller_invalidated_global, do: "sanctum:caller_invalidated"

  @doc "Session lifecycle (`Cyfr.Bus.Session`)."
  @spec sessions() :: String.t()
  def sessions, do: "sanctum:sessions"

  @doc "The shared threads one person sits in (`Cyfr.Bus.SharedThreadChanged`)."
  @spec shared_threads(String.t()) :: String.t()
  def shared_threads(user_id) when is_binary(user_id) and user_id != "",
    do: "sanctum:shared_threads:" <> user_id

  @doc "One person's time zone moved (`Cyfr.Bus.ReadingChanged`)."
  @spec reading(String.t()) :: String.t()
  def reading(user_id) when is_binary(user_id) and user_id != "",
    do: "aqua:reading:" <> user_id

  @doc "One person's frame credentials suspended or revoked (`Cyfr.Bus.FrameCredential`)."
  @spec frame_credentials(String.t()) :: String.t()
  def frame_credentials(user_id) when is_binary(user_id) and user_id != "",
    do: "sanctum:frame_credentials:" <> user_id

  @doc "Server-level events for platform admins (`Cyfr.Bus.Notify`, `athanor_id: :platform`)."
  @spec platform_notify() :: String.t()
  def platform_notify, do: "platform:notify"

  @doc "The openings of CYFRs (`Cyfr.Bus.InstanceEvent`), the host's own topic."
  @spec instances() :: String.t()
  def instances, do: "instances"

  @doc "A health probe's round trip (`Cyfr.Bus.Ping`)."
  @spec health_check(term()) :: String.t()
  def health_check(nonce), do: "health_check:#{nonce}"

  @doc "A committed schedule completion (`Cyfr.Bus.ScheduleCompleted`)."
  @spec schedule_completions() :: String.t()
  def schedule_completions, do: "cyfr:schedule_completions"

  @doc "A committed claim of a schedule's Aqua line (`Cyfr.Bus.ScheduleTurnDue`)."
  @spec schedule_turns() :: String.t()
  def schedule_turns, do: "aqua:schedule_turns"

  @doc "A page's call in Aqua's browser, or its end (`Cyfr.Bus.PageCall`)."
  @spec page_calls() :: String.t()
  def page_calls, do: "aqua:page_calls"

  @doc "A committed crew record (`Cyfr.Bus.CrewPending`)."
  @spec crew_deliveries() :: String.t()
  def crew_deliveries, do: "aqua:crew_deliveries"

  @doc """
  A committed platform-settings write (`Cyfr.Bus.SettingsChanged`).
  """
  @spec settings_changed() :: String.t()
  def settings_changed, do: "cyfr:settings_changed"

  @doc "A share changed (`Cyfr.Bus.ShareChanged`)."
  @spec shares() :: String.t()
  def shares, do: "sanctum:shares"

  @doc """
  One person's file offers (`Cyfr.Bus.FileOffer`): `user_id` is a person
  an offer concerns, its sender or its recipient, and only that person's
  pages hear it.
  """
  @spec file_offers(String.t()) :: String.t()
  def file_offers(user_id) when is_binary(user_id) and user_id != "",
    do: "arca:file_offers:" <> user_id

  # ---------------------------------------------------------------------------
  # Instance rows: a frame's grant names one, picked from its credential row
  # ---------------------------------------------------------------------------

  @doc "A shared thread's cards (`Cyfr.Bus.Cards`), keyed by the thread."
  @spec shared_thread_cards(String.t()) :: String.t()
  def shared_thread_cards(thread) when is_binary(thread) and thread != "",
    do: "shared_thread:" <> thread

  @doc "A shared thread's state (`Cyfr.Bus.FrameState`), keyed by the thread."
  @spec shared_thread_state(String.t()) :: String.t()
  def shared_thread_state(thread) when is_binary(thread) and thread != "",
    do: "shared_thread_state:" <> thread

  @doc "A shared thread's tells (`Cyfr.Bus.FrameTold`), keyed by the thread."
  @spec shared_thread_told(String.t()) :: String.t()
  def shared_thread_told(thread) when is_binary(thread) and thread != "",
    do: "shared_thread_told:" <> thread

  @doc """
  A tincture's state (`Cyfr.Bus.FrameState`), keyed by its scope
  (`t:<athanor_id>:<canvas_key>`), which its owner's window and every
  visitor of a share read.
  """
  @spec tincture_state(String.t()) :: String.t()
  def tincture_state(scope) when is_binary(scope) and scope != "",
    do: "tincture_state:" <> scope

  @doc "A tincture's tells (`Cyfr.Bus.FrameTold`), keyed by its scope."
  @spec tincture_told(String.t()) :: String.t()
  def tincture_told(scope) when is_binary(scope) and scope != "",
    do: "tincture_told:" <> scope

  # ---------------------------------------------------------------------------
  # Publishing and subscribing
  # ---------------------------------------------------------------------------

  @doc """
  Publish `payload` on the tenant topic `topic` for `actor`.

  The topic must lie under the actor's prefix, the payload must be the
  struct the roster declares for it, and its `athanor_id` must be the
  actor's. Anything else answers `{:error, :cross_tenant}`, publishes
  nothing and emits `[:cyfr, :bus, :publish_refused]`.

  Raises `ArgumentError` inside a transaction, as every publish here does:
  broadcast follows the commit.
  """
  @spec broadcast(Actor.t(), String.t(), struct()) :: :ok | {:error, term()}
  def broadcast(%Actor{} = actor, topic, %module{} = payload) when is_binary(topic) do
    committed!("broadcast/3")

    with {:ok, athanor_id} <- tenant_of(actor),
         {:ok, row} <- tenant_row(topic, actor),
         true <- row.struct == module,
         true <- Map.get(payload, :athanor_id) == athanor_id,
         {:ok, payload} <- named(payload, actor.instance) do
      publish(row, topic, payload)
    else
      _ -> refuse(actor, topic, module)
    end
  end

  @doc """
  Publish a progress step on its subject's topic and, when it names the
  request it runs for, on that request's topic too — where the transport
  streaming the request's response hears it. Each publish passes
  `broadcast/3`'s checks; the first refusal is the answer.
  """
  @spec broadcast_progress(Actor.t(), Progress.t()) :: :ok | {:error, term()}
  def broadcast_progress(%Actor{} = actor, %Progress{subject: subject} = step) do
    committed!("broadcast_progress/2")

    topics =
      case step.request_id do
        request_id when is_binary(request_id) and request_id != "" ->
          [progress(actor, subject), progress(actor, {:request, request_id})]

        _none ->
          [progress(actor, subject)]
      end

    Enum.reduce(topics, :ok, fn topic, acc ->
      case broadcast(actor, topic, step) do
        :ok -> acc
        error -> if acc == :ok, do: error, else: acc
      end
    end)
  end

  @doc """
  Publish `payload` on `instance`'s global topic `topic`, naming
  `instance` as the CYFR it is about. Any other topic or struct raises,
  and so does a publish inside a transaction; a payload that already
  names another instance is refused `{:error, :cross_tenant}`.
  """
  @spec broadcast_global(Prima.Instance.t(), String.t(), struct()) :: :ok | {:error, term()}
  def broadcast_global(%Prima.Instance{} = instance, topic, %module{} = payload)
      when is_binary(topic) do
    committed!("broadcast_global/3")
    row = scoped_row!(:global, topic, payload)

    case named(payload, instance) do
      {:ok, payload} -> publish(row, of(instance, topic), payload)
      :error -> refuse(%{athanor_id: Map.get(payload, :athanor_id)}, topic, module)
    end
  end

  @doc """
  Publish `payload` on the host's topic `topic`, which carries no CYFR.
  Any other topic or struct raises, and so does a publish inside a
  transaction.
  """
  @spec broadcast_host(String.t(), struct()) :: :ok | {:error, term()}
  def broadcast_host(topic, %_{} = payload) when is_binary(topic) do
    committed!("broadcast_host/2")
    row = scoped_row!(:host, topic, payload)
    publish(row, topic, payload)
  end

  # A publish from inside a transaction would announce a write that may
  # still roll back, and holds the transaction's locks while it is
  # delivered (`ARCHITECTURE.md` §4.4): the caller publishes after the
  # commit. The check is the calling process's own transaction, on the
  # repository it uses.
  defp committed!(door) do
    if in_transaction?() do
      raise ArgumentError,
            "Cyfr.Bus.#{door} was called inside a transaction: publish after it commits"
    end

    :ok
  end

  # A process bound to no CYFR, or to an opening that has ended, is inside
  # no transaction (`Arca.in_transaction?/0`): an opening's end is
  # announced after its pools have stopped.
  defp in_transaction?, do: Arca.in_transaction?()

  # The payload naming `instance`: set where it names none, kept where it
  # already names that same opening, and refused where it names another.
  defp named(%{instance: nil} = payload, %Prima.Instance{} = instance),
    do: {:ok, %{payload | instance: instance}}

  defp named(%{instance: %Prima.Instance{} = named} = payload, %Prima.Instance{} = instance) do
    if Prima.Instance.same?(named, instance), do: {:ok, payload}, else: :error
  end

  defp named(_payload, _instance), do: :error

  @doc """
  Subscribe the calling process to the tenant topic `topic` of `actor`'s
  CYFR, which must lie under `actor`'s prefix, or to a topic of an
  instance row of that CYFR, as a grant names it (`granted_topic/2`):
  `{:error, :cross_tenant}` otherwise.
  """
  @spec subscribe(Actor.t(), String.t()) :: :ok | {:error, term()}
  def subscribe(%Actor{} = actor, topic) when is_binary(topic) do
    with {:ok, _row} <- own_topic(actor, topic), do: Phoenix.PubSub.subscribe(@pubsub, topic)
  end

  @doc "Unsubscribe the calling process from `actor`'s tenant or instance-row topic `topic`."
  @spec unsubscribe(Actor.t(), String.t()) :: :ok | {:error, term()}
  def unsubscribe(%Actor{} = actor, topic) when is_binary(topic) do
    with {:ok, _row} <- own_topic(actor, topic), do: Phoenix.PubSub.unsubscribe(@pubsub, topic)
  end

  @doc """
  Subscribe the calling process to `instance`'s global topic `topic`. Any
  other topic raises. The process is subscribed once however often it
  asks, so an opening seen twice delivers each message once.
  """
  @spec subscribe_global(Prima.Instance.t(), String.t()) :: :ok | {:error, term()}
  def subscribe_global(%Prima.Instance{} = instance, topic) when is_binary(topic) do
    _row = scoped_row!(:global, topic)
    subscribe_once(of(instance, topic))
  end

  @doc "Unsubscribe the calling process from `instance`'s global topic `topic`."
  @spec unsubscribe_global(Prima.Instance.t(), String.t()) :: :ok
  def unsubscribe_global(%Prima.Instance{} = instance, topic) when is_binary(topic) do
    _row = scoped_row!(:global, topic)
    Phoenix.PubSub.unsubscribe(@pubsub, of(instance, topic))
  end

  @doc "Subscribe the calling process to a host topic. Any other topic raises."
  @spec subscribe_host(String.t()) :: :ok | {:error, term()}
  def subscribe_host(topic) when is_binary(topic) do
    _row = scoped_row!(:host, topic)
    Phoenix.PubSub.subscribe(@pubsub, topic)
  end

  @doc "Unsubscribe the calling process from a host topic."
  @spec unsubscribe_host(String.t()) :: :ok
  def unsubscribe_host(topic) when is_binary(topic) do
    _row = scoped_row!(:host, topic)
    Phoenix.PubSub.unsubscribe(@pubsub, topic)
  end

  @doc """
  Subscribe the calling process to every announcement of `instance` that
  can end a held context's standing: sessions, caller invalidation and
  archives. Each holder filters for its own caller.
  """
  @spec subscribe_standing(Prima.Instance.t()) :: :ok
  def subscribe_standing(%Prima.Instance{} = instance) do
    Enum.each(standing_topics(), &(:ok = subscribe_once(of(instance, &1))))
  end

  @doc "Undo `subscribe_standing/1` for `instance`."
  @spec unsubscribe_standing(Prima.Instance.t()) :: :ok
  def unsubscribe_standing(%Prima.Instance{} = instance) do
    Enum.each(standing_topics(), &Phoenix.PubSub.unsubscribe(@pubsub, of(instance, &1)))
  end

  defp standing_topics, do: [sessions(), caller_invalidated_global(), athanor_archived_global()]

  # The PubSub topic of `instance`'s global topic `topic`, and the head of
  # each of its tenant topics (`prefix/1`): one per CYFR, so one CYFR's
  # subscribers hear only its facts and its close unsubscribes no other's.
  # The catalog and every caller of a global topic name it without the
  # head; this module alone builds it.
  defp of(%Prima.Instance{id: id}, topic) when is_binary(id), do: "i:" <> id <> ":" <> topic

  # A process's subscription to `topic`, once: PubSub keeps one entry of
  # its registry per subscribe and delivers a message once per entry, so
  # a process that holds one already is left as it is, with no moment
  # unsubscribed. An unsubscribe drops them all.
  defp subscribe_once(topic) do
    case Registry.values(@pubsub, topic, self()) do
      [] -> Phoenix.PubSub.subscribe(@pubsub, topic)
      [_subscribed | _] -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Classification
  # ---------------------------------------------------------------------------

  # A tenant topic is its CYFR's: an actor of no instance has none.
  defp tenant_of(%Actor{instance: %Prima.Instance{}, athanor_id: athanor_id})
       when is_binary(athanor_id) and athanor_id != "",
       do: {:ok, athanor_id}

  defp tenant_of(_actor), do: :error

  defp own_topic(actor, topic) do
    with {:ok, _athanor_id} <- tenant_of(actor),
         {:ok, row} <- tenant_row(topic, actor) do
      {:ok, row}
    else
      _ -> instance_row(actor, topic)
    end
  end

  # An instance row's topic of the actor's own CYFR, which only a grant
  # names: no global row but those, and no other CYFR's.
  defp instance_row(%Actor{instance: %Prima.Instance{} = instance}, topic) do
    head = of(instance, "")

    with true <- String.starts_with?(topic, head),
         rest = binary_part(topic, byte_size(head), byte_size(topic) - byte_size(head)),
         {:ok, %{granted: true} = row} <- find_row(:global, rest) do
      {:ok, row}
    else
      _ -> {:error, :cross_tenant}
    end
  end

  defp instance_row(_actor, _topic), do: {:error, :cross_tenant}

  # The tenant row `topic` names under `actor`'s own prefix, its CYFR's and
  # its athanor's.
  defp tenant_row(topic, actor) do
    own = prefix(actor)

    if String.starts_with?(topic, own),
      do:
        find_row(:tenant, binary_part(topic, byte_size(own), byte_size(topic) - byte_size(own))),
      else: :error
  end

  defp scoped_row!(scope, topic, payload \\ nil) do
    case find_row(scope, topic) do
      {:ok, row} when is_nil(payload) ->
        row

      {:ok, %{struct: module} = row} when is_struct(payload, module) ->
        row

      {:ok, row} ->
        raise ArgumentError,
              "the topic carries #{inspect(row.struct)}, not #{inspect(payload.__struct__)}"

      :error ->
        raise ArgumentError, "the topic is not a #{scope} topic of Cyfr.Bus"
    end
  end

  defp row_by_key(key) when is_atom(key) and key not in [nil, true, false],
    do: Enum.find_value(@topics, :error, &(&1.key == key && {:ok, &1}))

  defp row_by_key(_key), do: :error

  defp find_row(scope, topic) do
    Enum.find_value(@topics, :error, fn
      %{scope: ^scope, match: {:exact, ^topic}} = row ->
        {:ok, row}

      %{scope: ^scope, match: {:prefix, base}} = row ->
        if String.starts_with?(topic, base) and byte_size(topic) > byte_size(base),
          do: {:ok, row}

      _row ->
        nil
    end)
  end

  defp publish(%{dispatcher: dispatcher}, topic, payload),
    do: Phoenix.PubSub.broadcast(@pubsub, topic, payload, dispatcher)

  defp publish(_row, topic, payload), do: Phoenix.PubSub.broadcast(@pubsub, topic, payload)

  # A publish whose tenant or payload disagrees is a bug somewhere above
  # this module, and possibly a leak: it is refused and counted, and the
  # count names the payload's type and the actor's athanor, never the
  # payload.
  defp refuse(actor, topic, module) do
    :telemetry.execute([:cyfr, :bus, :publish_refused], %{count: 1}, %{
      athanor_id: Map.get(actor, :athanor_id),
      payload: module,
      topic_key: topic_key(topic)
    })

    {:error, :cross_tenant}
  end

  defp topic_key("i:" <> rest) do
    case String.split(rest, ":", parts: 2) do
      [_instance, @tenant <> _ = topic] -> topic_key(topic)
      _ -> nil
    end
  end

  defp topic_key(@tenant <> rest) do
    case String.split(rest, ":", parts: 2) do
      [_athanor, base] ->
        case find_row(:tenant, base) do
          {:ok, row} -> row.key
          :error -> nil
        end

      _ ->
        nil
    end
  end

  defp topic_key(topic) do
    Enum.find_value([:global, :host], fn scope ->
      case find_row(scope, topic) do
        {:ok, row} -> row.key
        :error -> nil
      end
    end)
  end
end
