# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

# Register the SSE MIME type. This dependency configuration is compiled;
# run `mix deps.clean mime --build` after changing it.
config :mime, :types, %{
  "text/event-stream" => ["event-stream"]
}

# The operation providers - each service registers its tools
# Order doesn't matter, tools are indexed by name
config :sanctum,
  tool_providers: [
    # Each provider answers its namespace's service label (`service/0`),
    # and a namespace with several providers is one service. Identity and
    # authority, `sanctum`:
    Sanctum.Provider,
    # `sanctum`: the decision record, the call log and the policy log,
    # security rows read under the caller's actor alone.
    Sanctum.Providers.Decision,
    Sanctum.Providers.CallLog,
    Sanctum.Providers.PolicyLog,
    # `arca`: the execution records the storage layer keeps and its
    # retention policy, handed the caller's actor alone.
    Arca.Providers.Records,
    # `aqua`: chat on the wire, so Prism is a client of the agent runtime
    # rather than the only way to reach it.
    Aqua.Providers.Thread,
    # Workspace threads: opened from a daily thread for one piece of work,
    # reporting back to it.
    Aqua.Providers.Workspace,
    # A thread's cards: Aqua's to write and read, the person's and a
    # canvas's to act on.
    Aqua.Providers.Card,
    # What was kept out of a thread — a separate object from the tape,
    # which is what lets a thread be erased honestly.
    Aqua.Providers.Notes,
    # Aqua's browser, a Chrome that is the person's alone, and the
    # person's setting that says whether Aqua may use it.
    Aqua.Providers.Browser,
    # `arca`: the athanor's files as the Files page shows them, one tier
    # per folder.
    Arca.Providers.Files,
    # `compendium`: an entry's own source, for the agent authoring it —
    # host-side and scoped, because the files reagent's grant is `data/`
    # and widening it would widen it for every agent.
    Compendium.Providers.Source,
    # `opus`: executions, schedules and a tincture's invocations.
    Opus.Provider,
    Opus.Schedules.Provider,
    # `opus`: an athanor's feeds, and the streams a canvas reads.
    Opus.Providers.Feed,
    Opus.Providers.Tincture,
    # `opus`: Aqua's own runs of the athanor's programs, in a turn's chain
    # alone (`Opus.Programs`).
    Opus.Programs.Provider,
    # `compendium`: builds and entries.
    Compendium.Builds.Provider,
    Compendium.Provider,
    # `aqua`: Aqua's files, the soul, its crew and the scrolls.
    Aqua.Providers.Aqua,
    # `compendium`: a person's layout document, which Prism reads to place
    # the canvases. Its `edit` is the layout's one publisher, called for the
    # person by the CLI, the API, a paired glass or an agent whose policy
    # and grant name it; no Prism page calls it.
    Compendium.Providers.Layout,
    # `compendium`: a person's canvases, their versions and what a canvas
    # may read, beside the declaration a canvas version is held to.
    Compendium.Providers.Canvas,
    # `opus`: an athanor's programs, each with how CYFR talks to it.
    Opus.Programs.Operations,
    # `opus`: an athanor's connections, the remote MCP servers.
    # `Opus.ToolServers.Proxy` is not here: it owns no tool of its own —
    # the tools it discovers are the connections' and the MCP programs',
    # reached through `Sanctum.Catalog` on a lookup miss.
    Opus.ToolServers.Provider,
    # `sanctum`: the gate's own `system` tool.
    Sanctum.Providers.System,
    # `cyfr`: the platform settings, for the server's operators.
    Cyfr.Providers.Settings,
    # `cyfr`: what waits for a person, the stream a canvas reads; no tool.
    Cyfr.Providers.Attention,
    # `cyfr`: the records that wait on a person, the stream the system
    # layer and a paired device hear; no tool.
    Cyfr.Providers.Prompts,
    # `cyfr`: a person's recent files and the offers waiting for them, the
    # stream a canvas reads; no tool (the files are `Arca.Providers.Files`').
    Cyfr.Providers.Files,
    # `cyfr`: the cards of the thread a canvas draws, the stream a canvas
    # reads; no tool (the cards are `Aqua.Providers.Card`'s).
    Cyfr.Providers.Cards,
    # `cyfr`: a frame's state and tells, the streams a canvas reads, and
    # `state.put`, which the frame socket alone calls.
    Cyfr.Providers.FrameState,
    # `aqua`: how the person's CYFR stands, the stream a canvas reads; no tool.
    Aqua.Providers.Status
  ]

# The proxies whose forwarded headers the proxy listener trusts
# (`Sanctum.ClientIp`): none, as a server with no browser address has no
# proxy listener.
# `config/runtime.exs` writes the access settings'.
config :sanctum, :proxy_trust, :none

# The browser address's kind (`Sanctum.browser/0`): none, as every boot
# that resolves no browser address has. `config/runtime.exs` writes the
# access settings'.
config :sanctum, :browser, :none

# The link service's key to the control channel (`Sanctum.Link`):
# `config/runtime.exs` sets it while the link is on, and with none the
# channel opens to no one.
config :sanctum, :link_secret, nil

# Whose HSTS a response carries (`CyfrWeb.Plugs.ApiSecurityHeaders.maybe_hsts/1`):
# none, as with no browser address. `config/runtime.exs` writes the access
# settings': the endpoint's on the proxy listener with `tailnet` and
# `proxy`, Caddy's with `domain`.
config :cyfr, :hsts, :none

# The longest request line a listener reads, its CRLF included: a longer
# one is refused before routing. An address Aqua offers the person is held
# to it (`Aqua.Loop`), so it is set here once for both.
max_request_line_length = 10_000
config :cyfr, :max_request_line_length, max_request_line_length

# Configures the endpoint
# The one endpoint: the API, the MCP transport, tinctures, and the Prism
# LiveViews all answer on it — one origin, one cookie, one login — on its
# loopback listener (`http:`) and, with a browser address, the proxy
# listener (`proxy:`), each started and tagged by `CyfrWeb.Ingress`.
config :cyfr, CyfrWeb.Endpoint,
  url: [host: "localhost"],
  adapter: CyfrWeb.Ingress,
  # A socket's Origin is compared with the address of the listener that
  # accepted it, before socket dispatch (`CyfrWeb.Ingress`): Phoenix's own
  # check sees no listener, so it is off in every environment.
  check_origin: false,
  render_errors: [
    formats: [html: PrismWeb.ErrorHTML, json: CyfrWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Cyfr.PubSub,
  live_view: [signing_salt: "cyfrLVdev"],
  # The drain, in every environment: on shutdown each listener stops
  # accepting and lets the connections already open finish for this long
  # before it closes them. Each environment's `http:` merges over it, and
  # the proxy listener takes every option here but the address and port.
  http: [
    thousand_island_options: [shutdown_timeout: 30_000],
    # HTTP/1.1 alone, in every environment, as the release's `http:` in
    # config/runtime.exs says too, so dev and test serve what the release
    # serves. A WebSocket upgrades from HTTP/1.1 and SSE streams as an
    # HTTP/1.1 response, so neither needs HTTP/2.
    http_2_options: [enabled: false],
    http_1_options: [max_request_line_length: max_request_line_length]
  ]

# Include module metadata in Logger output for filtering by emitter.
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:module, :request_id, :user_id, :athanor_id, :auth_method, :execution_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Inbound request-param redaction (:filter_parameters) is set at boot by
# Cyfr.Application from Prima.Sanitizer.filter_parameters/0 — the one
# redaction vocabulary. It is not spelled here so it cannot drift from it.
# Outbound response bodies are redacted at their call sites with
# Prima.Sanitizer.sanitize/1.

# Every transaction takes the write lock at its start. A transaction that
# reads and then takes the lock fails with SQLITE_BUSY_SNAPSHOT when
# another write committed in between, which would surface as a lost
# write. `Arca.Repo.prepare_transaction/2` takes it for every transaction
# the repo opens, waiting at most `busy_timeout` (the lock-wait deadline);
# the immediate mode is also the one a transaction opened with no mode
# takes. The database file, the pool and the journal mode are
# `config/runtime.exs`'s.
config :arca, Arca.Repo,
  busy_timeout: 5_000,
  default_transaction_mode: :immediate

config :arca, ecto_repos: [Arca.Repo]

# Which CYFRs this release holds and how a route reaches one
# (`Cyfr.Instances.Resolver`): the ordinary release's one CYFR, the one its
# environment describes. A hosting release names its own through a config
# provider; no setting chooses a mode.
config :cyfr, :instance_resolver, Cyfr.Instances.Configured

# The deadline, in milliseconds, for one provisioning attempt's required
# dependency pulls: the closure of every entry the bundle cannot run
# without, pulled when an athanor is first filled and at the seed sync
# after a release. A pull past it stops where it is; what landed stays
# registered, the athanor is left unprovisioned with the timeout recorded,
# and the next attempt resumes from what is installed. The OCI transport
# waits up to two minutes per request and retries twice, so one stalled
# blob can hold an attempt for several minutes within this bound.
config :cyfr, :provisioning_required_pull_budget_ms, :timer.minutes(10)

# CORS allowlist: empty, no cross-origin browser caller, which a
# same-origin deployment needs. `config/runtime.exs` writes
# CYFR_CORS_ALLOWED_ORIGINS's list over it. The boot guard in
# Cyfr.Application refuses a wildcard once authentication is configured.
config :cyfr, :cors_allowed_origins, []

# Prometheus metrics: off, because the /metrics endpoint is
# unauthenticated; CYFR_PROMETHEUS_METRICS=on turns them on (dev.exs turns
# them on for local development).
config :cyfr, :prometheus_metrics_enabled, false

# Prism esbuild configuration
config :esbuild,
  version: "0.28.2",
  prism: [
    args:
      ~w(js/app.js --bundle --target=es2017 --outdir=../priv/static/assets --external:/fonts/* --external:/images/*),
    cd: Path.expand("../apps/cyfr/assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ],
  # noVNC, a module of its own that a page showing Aqua's browser loads
  # (js/novnc.js). Its banner is its notice: where its source is.
  novnc: [
    args:
      ~w(js/novnc.js --bundle --format=esm --target=es2022 --outdir=../priv/static/assets) ++
        [
          "--banner:js=// noVNC 1.7.0, Copyright (C) The noVNC authors, MPL-2.0 (https://mozilla.org/MPL/2.0/).\n// Its source, unmodified: https://github.com/novnc/noVNC/tree/v1.7.0"
        ],
    cd: Path.expand("../apps/cyfr/assets", __DIR__)
  ],
  # The tincture SDK: one self-contained script, injected into a tincture's
  # entry page and served at /sdk/cyfr.js. `mix esbuild sdk` rebuilds it;
  # the built file is tracked, since the entry page embeds it at compile
  # time.
  sdk: [
    args:
      ~w(js/sdk/index.js --bundle --format=iife --target=es2017 --outfile=../priv/static/sdk/cyfr.js) ++
        [
          "--banner:js=// SPDX-License-Identifier: Apache-2.0\n// Copyright 2026 CYFR Works Inc.\n// Built from apps/cyfr/assets/js/sdk by `mix esbuild sdk`."
        ],
    cd: Path.expand("../apps/cyfr/assets", __DIR__)
  ],
  # The account pages: one script, its service worker, five pages and a
  # stylesheet, served at /account/* by an account service, never by a
  # CYFR: vendored built by cyfr.run, and served by the proofs' stand-in
  # (tests/registry-stand-in). `mix esbuild account` rebuilds them; the
  # built files are tracked, so a checkout carries what an account
  # service serves.
  account: [
    args:
      ~w(account=account/main.js sw=account/sw.js account/new.html account/sign.html account/add.html
         account/recover.html account/devices.html account/account.css
         --bundle --format=iife --target=es2020 --entry-names=[name]
         --loader:.html=copy --loader:.css=copy --outdir=../priv/static/account) ++
        [
          "--banner:js=// SPDX-License-Identifier: Apache-2.0\n// Copyright 2026 CYFR Works Inc.\n// Built from apps/cyfr/assets/account by `mix esbuild account`."
        ],
    cd: Path.expand("../apps/cyfr/assets", __DIR__)
  ]

# Prism tailwind configuration. A version bump adds the CLI's sha256 pins
# for it to scripts/fetch-prebuilt-binaries.sh, which lays the CLI down and
# refuses a version it holds no pin for.
config :tailwind,
  version: "4.3.5",
  prism: [
    args: ~w(
      --input=css/app.css
      --output=../priv/static/assets/app.css
    ),
    cd: Path.expand("../apps/cyfr/assets", __DIR__)
  ]

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
