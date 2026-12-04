# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Telemetry.Catalog do
  @moduledoc """
  Every `[:cyfr, …]` telemetry event, and who consumes it.

  Classifies every emitted telemetry event and identifies its consumers
  or availability for operator-provided handlers.

  ## Consumers

  - `:audit` — `Arca.AuditHandler` → audit sinks. Its roster **derives**
    from this table (`consumed_by(:audit)`).
  - `:bridge` — `Cyfr.TelemetryBridge` → `Cyfr.Bus`. Its attach is this
    roster (`consumed_by(:bridge)`).
  - `:metrics` — `CyfrWeb.Telemetry` metric definitions. Pinned equal
    by test.
  - `:log` — a dedicated Logger attach (`Cyfr.Application`).
  - `:projection` — `Compendium.ProjectionReconciler`, which reconciles
    the athanor's entries and the agent index when a seeded root's unit
    changes. Its attach is this roster (`consumed_by(:projection)`), and
    it only hastens work every read's barrier and the periodic recovery
    would do anyway.
  - `:operator` — consciously unconsumed by shipped machinery: kept for an
    operator's own monitoring attach, or pinned by tests. The `note` says
    why it earns its place; no event is orphaned silently.

  ## Emitters

  Every consumer above attaches in the control plane's VM, and telemetry
  does not cross a process boundary, so every event is emitted by the
  control plane (`apps/cyfr/lib`). A runner, the OS process that runs a
  guest, emits none: what it does that the control plane must know, it
  learns from the runner's host calls and emits itself (a credential a
  runner is handed is audited where CYFR hands it over, and a guest
  refused one is audited when its runner reports the refusal), and the
  runner's own operator events, `[:cyfr, :locus, :runtime, …]`, are the
  roster of `Prima.RunnerControl`, which its worker service forwards in
  batches and the control plane emits as they arrive
  (`Opus.Host.RunnerEvents`), for the operator's own attach.

  A runner's event is its word, bounded by its worker service, which
  CYFR does not check again: the service forwards one only when every
  execution it names (`execution_id`, `parent_execution_id`) is of the
  subtree the runner holds or held last, one that names none
  (`http.request`, `storage.call`) only while the runner
  holds a subtree, and within the runner's budget
  (`Prima.RunnerControl.event_burst/0` at once, regaining
  `Prima.RunnerControl.events_per_second/0` a second), and drops the
  rest, logging the first as it drops it and how many as each subtree
  begins and ends and as the runner ends. Every other string
  in its metadata (a reference, a tool's action, a host name) is a
  guest's, cut to `Prima.RunnerControl.max_event_string_bytes/0` bytes,
  and may carry any byte. The forwarder sends them in batches of at most
  `Prima.HostAPI.max_report_events/0`, one in flight, and holds at most
  1,024 while CYFR cannot take them, the oldest dropped first; a batch
  whose answer was lost is not sent again, and one the answering member
  refused `unavailable`, because it does not hold the control plane, is
  kept and sent again. So an attach may miss events.
  """

  # What every note of a runner's operator event adds: the Emitters
  # paragraph says how the event is bounded.
  @runner_word "; the runner's word, bounded by its worker service (Emitters, above)"

  @listed %{
    # ——— audit plane ———
    [:cyfr, :audit, :recorded] => %{
      consumers: [:operator],
      note:
        "one entry of the audit trail, sanitized, as `Arca.Audit.Event`: where a " <>
          "deployment's own SIEM or object-store trail attaches. Deliberately " <>
          "OUTSIDE the audit roster — recording an entry must not produce another"
    },
    [:cyfr, :audit, :pipeline_failure] => %{
      consumers: [:operator],
      note:
        "the audit plane's own alarm — deliberately OUTSIDE its own pipeline: " <>
          "auditing it would recurse when the trail cannot be written"
    },
    [:cyfr, :opus, :audit_error] => %{
      consumers: [:audit],
      note: "an execution record failed to persist — the run happened, the trail did not"
    },
    [:cyfr, :sanctum, :policy, :audit_failure] => %{
      consumers: [:audit],
      note: "a policy consultation could not be logged"
    },

    # ——— identity, door, tenancy ———
    [:cyfr, :sanctum, :auth] => %{consumers: [:audit]},
    [:cyfr, :sanctum, :door, :refused] => %{consumers: [:audit]},
    [:cyfr, :sanctum, :door, :denied] => %{consumers: [:audit]},
    [:cyfr, :sanctum, :identity, :namespace_divergence] => %{
      consumers: [:audit],
      note: "a provider answered a different namespace than the stored identity"
    },
    [:cyfr, :sanctum, :identity, :not_descendant] => %{
      consumers: [:audit],
      note:
        "a directory served a log that does not contain the head this CYFR verified; " <>
          "the cache was left as it was, and the trail keeps the evidence"
    },
    [:cyfr, :sanctum, :identity, :stale] => %{
      consumers: [:operator],
      note:
        "a remote person's protected work paused past the identity freshness bound, " <>
          "naming the bound: for an operator's outage alarm, kept off the audit trail " <>
          "since an unreachable directory raises it on every paused request"
    },
    [:cyfr, :sanctum, :tenancy, :platform_admin_bootstrap] => %{consumers: [:audit]},
    [:cyfr, :sanctum, :platform_context] => %{
      consumers: [:audit],
      note:
        "a platform-scope context was built, sanctioned or refused, for a platform-scope " <>
          "operation: a person's platform capability never enters an athanor, and an " <>
          "internal system context that works in an athanor is built for its task or " <>
          "narrowed by Context.refocus/2 (auth_method :system); safe to audit, since " <>
          "the audit handler builds no context and the emit cannot recurse"
    },
    [:cyfr, :sanctum, :notify] => %{
      consumers: [:bridge],
      note: "the tray fan-in: what an athanor's person, or the operator, sees happened"
    },
    [:cyfr, :sanctum, :caller, :invalidated] => %{
      consumers: [:bridge],
      note:
        "an established-caller memo — a cached authorization decision — is no longer " <>
          "good; every server drops the memos it holds for that session row key"
    },
    [:cyfr, :sanctum, :session, :created] => %{
      consumers: [:bridge],
      note: "a session was minted; no token travels, a subscriber adopts its own"
    },
    [:cyfr, :sanctum, :sessions, :revoked] => %{
      consumers: [:bridge],
      note:
        "sessions of a person were retired, every one or only some; whatever holds a " <>
          "context of theirs establishes it again and lets go of one that no longer stands"
    },
    [:cyfr, :sanctum, :frame_credential, :changed] => %{
      consumers: [:bridge],
      note:
        "a person's frame credential was suspended or revoked; a stream held open " <>
          "under it ends at once on every server"
    },
    [:cyfr, :sanctum, :shared_thread, :changed] => %{
      consumers: [:bridge],
      note:
        "a shared thread's title, status or people changed: told to each person it names, " <>
          "and to the list of threads in each one's athanor"
    },
    [:cyfr, :sanctum, :shared_thread, :posted] => %{
      consumers: [:bridge],
      note:
        "a shared thread took a message: told to each of its people, and its last activity " <>
          "to the list of threads in each one's athanor"
    },
    [:cyfr, :sanctum, :shared_thread, :read] => %{
      consumers: [:bridge],
      note:
        "a person's own read mark in a shared thread moved: told to that person alone, and " <>
          "what is unread to them to the list of threads in their athanor"
    },
    [:cyfr, :sanctum, :consent, :changed] => %{
      consumers: [:bridge],
      note:
        "an entry's grant moved, committed or revoked: the entries topic tells its " <>
          "readers to read whether the grant is current again"
    },
    [:cyfr, :sanctum, :vault, :entry_changed] => %{
      consumers: [:bridge],
      note:
        "a credential changed: the athanor's own topic and the global one a " <>
          "server-wide reconciler reads"
    },
    [:cyfr, :sanctum, :athanor, :archived] => %{
      consumers: [:bridge],
      note: "what serves an archived athanor from outside any tenant topic must stop"
    },
    [:cyfr, :sanctum, :confirmation, :opened] => %{
      consumers: [:bridge],
      note:
        "a pending confirmation of a sensitive change was opened; its person's clients " <>
          "hear a prompt of kind confirmation, its ref, the fact and the expiry, never the " <>
          "operation, the secret the asking request holds, the arguments or the preview"
    },
    [:cyfr, :sanctum, :confirmation, :confirmed] => %{
      consumers: [:bridge],
      note: "a pending confirmation was proven; the asking client repeats its change"
    },
    [:cyfr, :sanctum, :confirmation, :consumed] => %{
      consumers: [:bridge],
      note: "a confirmed change was decided, consuming its confirmation"
    },
    [:cyfr, :sanctum, :confirmation, :cancelled] => %{
      consumers: [:bridge],
      note: "a pending confirmation was cancelled by its person"
    },
    [:cyfr, :sanctum, :confirmation, :voided] => %{
      consumers: [:bridge],
      note: "a pending confirmation was voided with the client or credential that confirmed it"
    },
    [:cyfr, :sanctum, :confirmation, :expired] => %{
      consumers: [:bridge],
      note: "a pending confirmation expired unconsumed"
    },
    [:cyfr, :sanctum, :question, :opened] => %{
      consumers: [:bridge],
      note:
        "a reagent's question opened for its person; their clients hear a prompt of " <>
          "kind question, its ref, the fact and the expiry, never the summary or the operation"
    },
    [:cyfr, :sanctum, :question, :answered] => %{
      consumers: [:bridge],
      note: "a reagent's question was answered by its person"
    },
    [:cyfr, :sanctum, :question, :expired] => %{
      consumers: [:bridge],
      note: "a reagent's question ended unanswered with its run's deadline"
    },
    [:cyfr, :sanctum, :question, :withdrawn] => %{
      consumers: [:bridge],
      note: "a reagent's question ended unanswered with its run, which ended another way"
    },
    [:cyfr, :sanctum, :api_keys, :changed] => %{consumers: [:bridge]},
    [:cyfr, :sanctum, :webhooks, :changed] => %{consumers: [:bridge]},
    [:cyfr, :sanctum, :provisioning, :failed] => %{
      consumers: [:operator],
      note: "athanor provisioning failed mid-way; the sign-in path logs and surfaces it"
    },

    # ——— consent, policy, credentials ———
    [:cyfr, :sanctum, :consent, :integrity_alarm] => %{consumers: [:audit]},
    [:cyfr, :sanctum, :policy, :decision] => %{consumers: [:bridge, :metrics]},
    [:cyfr, :sanctum, :tool_server, :description_drift] => %{
      consumers: [:audit],
      note: "an external tool's description changed under a standing consent (rug-pull signal)"
    },
    [:cyfr, :sanctum, :tool_server, :description_drift_check_failed] => %{
      consumers: [:audit],
      note: "the drift check itself failed — a broken check must be distinguishable from no drift"
    },
    [:cyfr, :sanctum, :provider_credentials, :fetch] => %{
      consumers: [:audit],
      note: "a stored provider credential was unsealed for use"
    },
    [:cyfr, :sanctum, :vault, :oauth_refresh] => %{
      consumers: [:audit],
      note: "a vault OAuth credential was refreshed (or failed to be)"
    },
    [:cyfr, :opus, :oauth, :token_request] => %{
      consumers: [:audit],
      note: "a reagent asked the host to dispense an OAuth token"
    },
    [:cyfr, :opus, :secret, :dispensed] => %{
      consumers: [:audit],
      note:
        "a vault field of the consented projection handed to a runner at the attach that " <>
          "claimed its attempt, by name, once per field and attempt; or a field CYFR " <>
          "attached to a request bound for its destination, by name, connection and " <>
          "scheme://host:port, once per attached request"
    },
    [:cyfr, :opus, :secret, :denied] => %{
      consumers: [:audit],
      note:
        "a runner reported its guest refused a vault field outside its projection, or an " <>
          "attach-only field it may not read (reason disclosure_refused), by the name the " <>
          "guest asked for, attributed to the attempt whose call key signed the report"
    },

    # ——— key rotation ———
    [:cyfr, :sanctum, :crypto_rotation, :run] => %{
      consumers: [:audit],
      note: "a keyring rotation ran — the audit trail records that sealed rows were rewritten"
    },
    [:cyfr, :sanctum, :crypto_rotation, :table] => %{
      consumers: [:operator],
      note: "per-table rotation progress; the :run summary is audited"
    },
    [:cyfr, :sanctum, :crypto_rotation, :row] => %{
      consumers: [:operator],
      note: "per-row rotation failures; the :run summary is audited"
    },

    # ——— executions ———
    [:cyfr, :opus, :execute, :start] => %{consumers: [:audit, :bridge]},
    [:cyfr, :opus, :execute, :stop] => %{consumers: [:audit, :bridge]},
    [:cyfr, :opus, :execute, :exception] => %{consumers: [:audit, :bridge]},
    [:cyfr, :opus, :fetch] => %{
      consumers: [:operator],
      note:
        "a reagent's bytes read by digest, at admission and for its runner's fetch_artifact; " <>
          "execute.start/stop carry the outcome"
    },
    [:cyfr, :locus, :runtime, :engine, :authority_entered] => %{
      consumers: [:operator],
      note:
        "every WASM entry in a runner names the execution and the reference it runs; the " <>
          "control plane holds the authority itself, by the execution, from the assignment " <>
          "it signed" <> @runner_word
    },
    [:cyfr, :opus, :execution_events, :broadcast_failure] => %{
      consumers: [:operator],
      note: "a guest event could not reach its subscribers; the execution itself continues"
    },
    [:cyfr, :storage_projection, :changed] => %{
      consumers: [:projection],
      note:
        "a unit under a seeded root changed, committed: the root's epoch, and whether the " <>
          "bytes the change names are served yet. The Compendium's reconciler " <>
          "re-derives its projection of the root from it; a lost one costs a read's barrier"
    },
    # ——— send a copy: one per file of an offer, after each durable
    # transition (`Arca.FileOffers`), and one per receipt that lands or
    # that the receipts sweep fails, with the offer id, the kind, the
    # sender's and recipient's ids and the filename, never content. The
    # bridge carries each to `Cyfr.Bus.file_offers/1` of the people it
    # concerns ———
    [:cyfr, :arca, :file_offer, :offered] => %{consumers: [:audit, :bridge]},
    [:cyfr, :arca, :file_offer, :accepted] => %{consumers: [:audit, :bridge]},
    [:cyfr, :arca, :file_offer, :declined] => %{consumers: [:audit, :bridge]},
    [:cyfr, :arca, :file_offer, :withdrawn] => %{consumers: [:audit, :bridge]},
    [:cyfr, :arca, :file_offer, :expired] => %{consumers: [:audit, :bridge]},
    [:cyfr, :arca, :file_offer, :failed] => %{consumers: [:audit, :bridge]},
    [:cyfr, :arca, :file_offer, :landed] => %{consumers: [:audit, :bridge]},
    # ——— a path under an athanor's data/ changed: after each committed
    # settlement or delete (`Arca.ObjectRevisions.announce/2`), with the
    # athanor and the path, never content. The bridge reads the file as it
    # stands and carries it to `Cyfr.Bus.files/1` ———
    [:cyfr, :arca, :file, :changed] => %{consumers: [:bridge]},
    # ——— a daily or a workspace thread was archived, by its person or by
    # the athanor's setting: after the commit (`Arca.ThreadStorage`'s
    # archive), with the athanor and the thread, never content. The bridge
    # reads the thread as it stands and carries it to its person's
    # `Cyfr.Bus.threads/2`, where the browser holding its window hears it ———
    [:cyfr, :arca, :thread, :archived] => %{consumers: [:bridge]},
    # ——— a workspace thread's canvas or title named by its Aqua: after the
    # commit (`Arca.ThreadStorage.name_workspace/4`), with the athanor and
    # the thread, never content. The bridge reads the thread as it stands
    # and carries it to its person's `Cyfr.Bus.threads/2` ———
    [:cyfr, :arca, :thread, :named] => %{consumers: [:bridge]},
    # ——— a card's rows changed: after the commit of Aqua's put, the
    # person's act or a canvas's send (`Arca.Cards.announce/3`), with the
    # athanor, the thread the rows landed in and the cards they name,
    # never content ———
    [:cyfr, :arca, :card, :changed] => %{
      consumers: [:operator],
      note:
        "a card's change, committed: the thread its rows landed in and the cards they name, " <>
          "kept for an operator's own attach until a bridge carries it to a stream"
    },
    [:cyfr, :storage_gc, :sweep] => %{
      consumers: [:operator],
      note:
        "one athanor's staged-revision sweep: prefixes examined, collected, kept and errors, " <>
          "so an operator sees staging that is not draining"
    },
    [:cyfr, :opus, :execution, :unreaped_kill] => %{
      consumers: [:operator],
      note:
        "a run was killed whose native work may still be running, counted against its " <>
          "tenant; the execution slots refuse the tenant past a threshold"
    },
    [:cyfr, :execution, :child, :admission] => %{
      consumers: [:operator],
      note:
        "a child run's step span (`Opus.StepSpans`): the call of run_child to the " <>
          "guest's start, kept for operator metrics of per-step latency"
    },
    [:cyfr, :execution, :child, :first_delta] => %{
      consumers: [:operator],
      note:
        "a child run's step span (`Opus.StepSpans`): the guest's start to its " <>
          "first streamed delta, kept for operator metrics of time to first delta"
    },
    [:cyfr, :execution, :child, :completion] => %{
      consumers: [:operator],
      note:
        "a child run's step span (`Opus.StepSpans`): the guest's start to its " <>
          "completed row, kept for operator metrics of per-step latency"
    },
    [:cyfr, :execution, :run_child] => %{
      consumers: [:operator],
      note:
        "a child run's whole call as its caller waits on it (`Opus.StepSpans`), " <>
          "kept for operator metrics of the per-step total"
    },
    [:cyfr, :opus, :execution, :unsigned] => %{
      consumers: [:operator],
      note:
        "code with no verified signature ran because CYFR_REQUIRE_SIGNED_PULLS is off — " <>
          "the operator's posture made visible at the moment it is exercised, so " <>
          "'we allow unsigned pulls' does not read the same as 'we have none'"
    },
    # A tincture invoking one of its dependencies (`Opus.invoke_tincture/3`),
    # whichever surface asked.
    [:cyfr, :opus, :tincture, :invoke, :start] => %{consumers: [:bridge, :metrics]},
    [:cyfr, :opus, :tincture, :invoke, :stop] => %{consumers: [:bridge, :metrics]},

    # ——— guest activity (high-frequency observability) ———
    [:cyfr, :locus, :runtime, :http, :request] => %{
      consumers: [:operator],
      note:
        "guest egress activity; bounded and consented elsewhere, kept for operator metrics" <>
          @runner_word
    },
    [:cyfr, :locus, :runtime, :storage, :call] => %{
      consumers: [:operator],
      note: "guest storage activity, kept for operator metrics" <> @runner_word
    },
    [:cyfr, :locus, :runtime, :invoke, :run] => %{
      consumers: [:operator],
      note:
        "a guest's child call, from its start to its end, awaited or dropped, kept for " <>
          "operator metrics" <> @runner_word
    },
    [:cyfr, :locus, :runtime, :invoke, :tool] => %{
      consumers: [:operator],
      note:
        "a guest's tool call, from its start to its end, awaited or dropped, kept for " <>
          "operator metrics" <> @runner_word
    },
    [:cyfr, :opus, :emit] => %{
      consumers: [:operator],
      note: "guest stream events, kept for operator metrics"
    },

    # ——— schedules ———
    [:cyfr, :schedules, :fired] => %{consumers: [:bridge]},
    [:cyfr, :schedules, :completed] => %{
      consumers: [:operator, :bridge],
      note:
        "a schedule's or a feed's occurrence completed, for operator metrics, and a " <>
          "schedule's run settling its failing for its person's attention stream; what " <>
          "keeps the outcome as a note is the committed `Cyfr.Bus.ScheduleCompleted` " <>
          "message, not this event"
    },
    [:cyfr, :schedules, :failed] => %{consumers: [:bridge]},
    [:cyfr, :schedules, :scheduler, :load_failed] => %{
      consumers: [:operator],
      note: "scheduler self-alarm: the schedule table could not be read; retried on a timer"
    },
    [:cyfr, :schedules, :scheduler, :fire_failed] => %{
      consumers: [:operator],
      note: "scheduler self-alarm: a due schedule could not be dispatched"
    },
    [:cyfr, :schedules, :scheduler, :timer_failed] => %{
      consumers: [:operator],
      note: "scheduler self-alarm: the tick timer could not be re-armed"
    },
    [:cyfr, :schedules, :scheduler, :record_error_failed] => %{
      consumers: [:operator],
      note: "scheduler self-alarm: a failure could not be recorded on the schedule row"
    },

    # ——— admission decisions ———
    [:cyfr, :sanctum, :decision, :admitted] => %{consumers: [:metrics]},
    [:cyfr, :sanctum, :decision, :refused] => %{consumers: [:metrics]},
    [:cyfr, :sanctum, :decision, :lost] => %{
      consumers: [:metrics, :operator],
      note:
        "an admission decision or its completion the decision log could not write within " <>
          "its budget: the operation's result stands and nothing is retried, so this is " <>
          "the one signal of a gap in the trail, counted for an operator to alert on"
    },

    # ——— MCP transport & webhooks ———
    [:cyfr, :emissary, :request] => %{consumers: [:bridge, :metrics]},
    [:cyfr, :emissary, :webhook, :invoke, :start] => %{consumers: [:metrics]},
    [:cyfr, :emissary, :webhook, :invoke, :stop] => %{consumers: [:metrics]},
    [:cyfr, :emissary, :webhook, :verify_succeeded] => %{consumers: [:metrics]},
    [:cyfr, :emissary, :webhook, :verify_failed] => %{consumers: [:metrics, :log]},
    [:cyfr, :emissary, :webhook, :dedup_unavailable] => %{consumers: [:metrics]},
    [:cyfr, :emissary, :webhook, :dedup_release_failed] => %{
      consumers: [:operator],
      note:
        "a failed delivery's idempotency claim could not be given back, so the sender's " <>
          "retry will read as a duplicate and the target will never run for that key"
    },
    [:cyfr, :emissary, :webhook, :dedup_settle_failed] => %{
      consumers: [:operator],
      note:
        "a delivery finished but its idempotency claim could not be marked succeeded or " <>
          "failed, so a retry may read as a duplicate (or re-run) against a stale claim"
    },
    [:cyfr, :emissary, :external_server, :reconciled] => %{
      consumers: [:operator],
      note: "external-server reconciler outcome; the reconciler logs the same fact"
    },
    [:cyfr, :emissary, :external_server, :reconcile_failed] => %{
      consumers: [:operator],
      note: "external-server reconciler outcome; the reconciler logs the same fact"
    },

    # ——— entries & builds ———
    [:cyfr, :compendium, :entry, :install] => %{consumers: [:bridge]},
    [:cyfr, :compendium, :entry, :remove] => %{consumers: [:bridge]},
    [:cyfr, :compendium, :entry, :push] => %{consumers: [:bridge]},
    [:cyfr, :compendium, :activation, :resolve] => %{
      consumers: [:operator],
      note:
        "an activation-graph node resolved, counted, with whether its graph came " <>
          "from the cache, kept for operator metrics"
    },
    [:cyfr, :locus, :build, :start] => %{consumers: [:bridge]},
    [:cyfr, :locus, :build, :progress] => %{consumers: [:bridge]},
    [:cyfr, :locus, :build, :stop] => %{consumers: [:bridge]},
    [:cyfr, :mcp, :progress, :dropped] => %{
      consumers: [:operator],
      note:
        "a progress notification dropped because the listening connection's " <>
          "mailbox is backed up (a stalled socket) — the bound that keeps a " <>
          "chatty tool from growing the conn process without limit"
    },

    # ——— agents ———
    [:cyfr, :aqua, :recovery, :abandoned] => %{
      consumers: [:operator],
      note:
        "the boot's scan for open turns could not read the database after its last " <>
          "retry, so no runner was recovered on this boot: an open turn waits until its " <>
          "thread's runner next starts, and this is where an operator learns it"
    },
    # ——— packs of scrolls ———
    [:cyfr, :packs, :sheet, :destination] => %{
      consumers: [:operator],
      note:
        "a bring-in's sheet has read its destination, once, the reading its \"this " <>
          "replaces\" and the digest it carries both come from (`Compendium.Packs.sheet/4`): " <>
          "pinned by the test that brings a pack in under the sheet's name right then"
    },

    # ——— the boot's seed offer ———
    [:cyfr, :seed_offer, :completed] => %{
      consumers: [:operator],
      note:
        "the boot's seed offer ran to its end under the server's seed_release claim: " <>
          "readiness does not wait for it, so this is where an operator learns it finished"
    },
    [:cyfr, :seed_offer, :aborted] => %{
      consumers: [:operator],
      note:
        "the boot's seed offer ended without finishing — the claim unreadable, the " <>
          "work raised or died, a renewal lost, or a stop — by its reason alone: " <>
          "the next boot or sign-in tries again, so it is an alarm and not a failure"
    },

    # ——— the bus ———
    [:cyfr, :bus, :publish_refused] => %{
      consumers: [:operator],
      note:
        "a tenant publish whose topic, actor and payload disagreed on the athanor, or whose " <>
          "payload is not the topic's struct, was refused: a bug above the bus and possibly " <>
          "a leak, counted by the payload's type and never its content"
    },
    [:cyfr, :bus, :bridge_dropped] => %{
      consumers: [:operator],
      note:
        "a bridged event that named no athanor, or lacked what its message needs, had " <>
          "nowhere to go and was dropped: counted, so a producer that stops naming its " <>
          "tenant shows up as a rising count rather than a quiet console"
    },

    # ——— platform settings ———
    [:cyfr, :platform_settings, :stale_served] => %{
      consumers: [:operator],
      note:
        "a `serve` setting answered its last value because its cache had expired " <>
          "and the store could not answer (`Arca.PlatformSettings.effective/1`): " <>
          "counted, so a store outage that settings rode through is still seen"
    },

    # ——— record sink ———
    [:cyfr, :record_sink, :dropped] => %{
      consumers: [:operator],
      note:
        "the async record sink shed a write — mailbox backpressure, or a row " <>
          "still failing after a batch-rollback retry; the drop is counted, not hidden"
    }
  }

  # A share's events: one per durable change (`Sanctum.Shares`), with the
  # share id, the kind and the acting person, never an entry, an audience
  # or a value. One event per kind of `Prima.ShareKinds.all/0`, the one
  # list, so a kind is spelled where it is emitted and nowhere here. The
  # bridge carries the share id and the kind to `Cyfr.Bus.shares/0`.
  @share_events Map.new(
                  Prima.ShareKinds.all(),
                  &{[:cyfr, :sanctum, :share, &1], %{consumers: [:audit, :bridge]}}
                )

  @catalog Map.merge(@listed, @share_events)

  @doc "The full catalog: event name → %{consumers: [...], note: ...}."
  @spec all() :: %{[atom(), ...] => map()}
  def all, do: @catalog

  @doc "Every catalogued event name, sorted."
  @spec events() :: [[atom(), ...]]
  def events, do: @catalog |> Map.keys() |> Enum.sort()

  @doc "The events a given consumer attaches to, sorted."
  @spec consumed_by(atom()) :: [[atom(), ...]]
  def consumed_by(consumer) do
    for {event, %{consumers: consumers}} <- @catalog, consumer in consumers do
      event
    end
    |> Enum.sort()
  end

  @doc "The note for an event, or nil."
  @spec note([atom(), ...]) :: String.t() | nil
  def note(event), do: @catalog |> Map.get(event, %{}) |> Map.get(:note)
end
