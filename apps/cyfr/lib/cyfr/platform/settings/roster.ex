# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Platform.Settings.Roster do
  @moduledoc """
  Every name the `cyfr` boot reads from its environment, declared once.

  Three planes. A **deployment variable** is read before the repo opens, or
  decides how the box is reachable, or is a security posture a stolen
  operator session must not change: `deployment/0` lists them, and they
  stay in the environment. A **machine setting** is a policy that acts on
  the whole machine (the log level, the execution slots, the worker
  watch's polling, the backends' periods and the programs' memory ceiling,
  the buckets that protect the machine from one client address):
  `machine/0` declares each with its variable, configuration key, type,
  default, validator and sentence; the operator sets it in the machine's
  environment, `config/runtime.exs` reads it at boot, and no administrator
  changes it. Everything else is a **platform setting**, a CYFR's own
  policy: `entries/0` declares each one with its store key, its
  application, its variable, type, default, validator, group and stale
  policy.

  A platform setting's precedence is the environment when its variable is
  set (the boot records that presence as a pin, `pinned/0`), then the
  stored row, then the default. Arca stores the rows and answers them
  through `Arca.PlatformSettings.effective/1`; the host hands it
  `defaults/0`, plain values with the pins, and keeps every validator
  here, so no function crosses downward.

  Two more classes complete the inventory. `compose_only/0` is the names
  a deployment's `.env` carries that no release reads: those
  `docker-compose.yml` interpolates, and the tunnel key's private half. `foreign/0` is
  the `CYFR_*` names other programs own (the CLI, the installer, the test
  harness), which a shell may export beside a server. `unknown/2` is the
  refusal: a `CYFR_*` name in the boot's `.env` files that none of the
  first four classes declares, or one in its process environment that
  none of the five declares, refuses the boot naming it: a name the server
  does not read is never set to no effect.

  Every declaration carries the sentence `configuration-guide.md` gives
  it, which `mix cyfr.gen.configuration_guide` renders from this module.

  `config/runtime.exs` reads this module only on the `cyfr` boot. Locus's
  roles declare their own prefixes (`tests/fixtures/locus_settings.json`).
  """

  defmodule Entry do
    @moduledoc """
    One platform setting.

      * `key` — the store key (`platform_settings.key`), a string.
      * `app` — the application whose reader reads it: `:sanctum` for the
        caps and Sanctum's windows, `:cyfr` for the rest. Every reader calls
        `Arca.PlatformSettings.effective/1` on each use.
      * `variable` — the `CYFR_*` name that pins it.
      * `type` — the value's shape: `:integer`, `:string` or `:duration_s`
        (whole seconds).
      * `default` — the value when neither the environment nor a row sets it;
        `nil` is a value where the reader reads it as "none" (an unset cap,
        the hostname for the device label).
      * `validator` — `(term() -> {:ok, term()} | {:error, form})`: takes the
        environment's text or a typed value and answers the typed value, or
        the form it must take (`"must be …"`), for a message that names the
        variable. Run at boot and by every later write; never installed
        into Arca.
      * `group` — the part of the Platform page it stands in, one of
        `Cyfr.Platform.Settings.Roster.groups/0`.
      * `stale` (`:refuse | :serve`).
      * `label` — its name as a person reads it.
      * `help` — one or two sentences in a person's words: what it bounds,
        and what zero and an empty field each do where they are a value.
      * `unit` — what the stored number counts (`:milliseconds`, `:seconds`,
        `:hours`, `:days`, `:bytes`), or `nil` for a count or text.
      * `shown` — the unit a person reads and types it in, `unit` itself
        where they are the same (`Cyfr.Platform.Settings.shown/2`,
        `stored/3`).
      * `doc` — one sentence saying what the setting bounds or chooses, for
        `configuration-guide.md` (`mix cyfr.gen.configuration_guide`).
    """

    @enforce_keys [:key, :app, :variable, :type, :default, :validator, :stale]
    defstruct [
      :key,
      :app,
      :variable,
      :type,
      :default,
      :validator,
      :group,
      :stale,
      :label,
      :help,
      :unit,
      :shown,
      doc: nil
    ]

    @type unit :: :milliseconds | :seconds | :minutes | :hours | :days | :bytes | :gigabytes

    @type t :: %__MODULE__{
            key: String.t(),
            app: :cyfr | :sanctum,
            variable: String.t(),
            type: :integer | :string | :duration_s,
            default: term(),
            validator: (term() -> {:ok, term()} | {:error, String.t()}),
            group: atom(),
            stale: :refuse | :serve,
            label: String.t() | nil,
            help: String.t() | nil,
            unit: unit() | nil,
            shown: unit() | nil,
            doc: String.t() | nil
          }
  end

  defmodule Machine do
    @moduledoc """
    One machine setting: the operator's, read from the machine's
    environment at boot and never stored.

      * `variable` — the `CYFR_*` name that sets it, its only source.
      * `app`, `key` — where `config/runtime.exs` writes a set value:
        `{:logger, :level}` for the log level, `{:cyfr, key}` for the rest,
        each read through its accessor in `Cyfr.RuntimeConfig`.
      * `type`, `default`, `validator`, `doc` — as a platform setting's
        (`Cyfr.Platform.Settings.Roster.Entry`); `nil` as a default is
        "none", the API bucket's pair reading the MCP pair's value then.
    """

    @enforce_keys [:variable, :app, :key, :type, :default, :validator, :doc]
    defstruct [:variable, :app, :key, :type, :default, :validator, :doc]

    @type t :: %__MODULE__{
            variable: String.t(),
            app: :cyfr | :logger,
            key: atom(),
            type: :integer | :atom,
            default: term(),
            validator: (term() -> {:ok, term()} | {:error, String.t()}),
            doc: String.t()
          }
  end

  @type getenv :: (String.t() -> String.t() | nil)

  # The Logger levels, most to least severe: the log level's closed set.
  @levels ~w(emergency alert critical error warning notice info debug)

  # The largest byte count a quota takes: 1 PiB.
  @max_bytes 1_125_899_906_842_624

  # Each deployment variable with the sentence `configuration-guide.md`
  # gives it, in name order.
  @deployment [
    {"CADDY_ACME_EMAIL",
     "The optional email address Let's Encrypt registers CYFR's Caddy certificate under with a `domain` browser address, which `cyfr access browser domain --acme-email` writes and compose hands Caddy; any other kind refuses it."},
    {"CYFR_BIND_ADDRESS",
     "The address the endpoint's loopback listener binds, whatever the browser address (default `127.0.0.1`): `127.0.0.1` or `::1`, since the boot refuses any other address without the compose file's `CYFR_LOCAL_INGRESS_ASSERTED`. The stack binds cyfr's fixed address on its `default` network, which no other container joins and Docker publishes on the host's loopback port alone."},
    {"CYFR_BROWSER",
     "The browser address CYFR has: `none` (only the computer that runs CYFR, at its private address), `tailnet` (your devices on Tailscale, through Tailscale Serve), `domain` (anyone on the internet, through Caddy on ports 80 and 443) or `proxy` (a domain your own proxy serves, forwarding to the proxy listener published at `CYFR_PROXY_PUBLISH`; it needs `CYFR_TRUSTED_PROXY_HOPS` or `CYFR_TRUSTED_PROXY_CIDRS`). On a hosting machine (`CYFR_ENTERPRISE=on`) `proxy` goes with `CYFR_HOST=localhost` and no `CYFR_PUBLIC_URL`: the machine has no browser address of its own, and the host each request names, as your proxy passes it on, chooses among the CYFRs it hosts; an ordinary CYFR refuses that at its start and names `cyfr access browser proxy --domain <your domain>`. `cyfr up` and `cyfr access browser <kind>` write it with every setting it implies, the boot refuses a setting that contradicts it and names the command that fixes it, and a release refuses to start without it; a development or test boot without it is `none`."},
    {"CYFR_CORS_ALLOWED_ORIGINS",
     "The browser CORS allowlist, comma-separated origins. Empty or unset (`cyfr up` writes it empty), it admits no cross-origin caller, which the shipped stack never needs. A release refuses to boot on a wildcard."},
    {"CYFR_COSIGN_IDENTITY",
     "Keyless OCI signature verification: the regular expression the signing certificate's identity must match, with `CYFR_COSIGN_ISSUER`; a missing keyless constraint refuses verification."},
    {"CYFR_COSIGN_ISSUER",
     "Keyless OCI signature verification: the regular expression the signing certificate's issuer must match, with `CYFR_COSIGN_IDENTITY`."},
    {"CYFR_COSIGN_KEY",
     "Key-based OCI signature verification: the path of a file holding the cosign public key, readable by the server; a value that names no readable file (a KMS URI among them) refuses verification as `unreadable_key`."},
    {"CYFR_CRYPTO_KEYRING",
     "The keyring sealing secrets at rest (vault entries, OAuth tokens, webhook secrets and registry tokens), from whose primary key this CYFR derives the key it signs its device certificates with, as JSON `{\"primary\":\"label\",\"keys\":{\"label\":\"<base64, at least 32 bytes>\"}}`. Required: `cyfr up` mints it into a new `.env`, 32 random bytes under their own label, nothing derives it, and a boot without it is refused naming it. A snapshot's key to its data is this setting alone. To rotate, keep the old labels listed, stop CYFR (`cyfr down`) and re-seal with `Cyfr.Release.rotate_cipher_keys/1`: it and `Cyfr.Release.cipher_audit/0` hold the database while they run, so a running CYFR refuses them; under a new primary key each device renews its certificate over its channel. Losing it loses every secret it sealed; it holds no key of anyone's account."},
    {"CYFR_CRYPTO_KEYRING_FINGERPRINT_ACCEPT",
     "The primary-key fingerprint the boot's refusal reports, set for one boot to accept a deliberate key change; re-seal, then unset it. It recovers nothing sealed with a key that is gone."},
    {"CYFR_DATABASE_PATH", "The SQLite file (default `cyfr.db` under `CYFR_DATA_PATH`)."},
    {"CYFR_DATA_PATH",
     "The one runtime storage root: every athanor's tree, the caches and the SQLite database (default `data`, under the working directory: `/app/data` in the image)."},
    {"CYFR_DB_POOL_SIZE",
     "Each CYFR's database connection pool's size, a positive whole number: 20 where it is unset, and 4 on a hosting machine (`CYFR_ENTERPRISE=on`), where each open CYFR's connections are most of what it holds (about 13 MiB and 43 open files at 20, 3.5 MiB and 11 at 4); anything else refuses the boot."},
    {"CYFR_DIRECTORY_URL",
     "The account service this deployment's people sign in through, whose account pages a browser is sent to and whose accounts this CYFR reads: an `https` URL, or an `http` one on this machine's loopback (`127.0.0.0/8` or `::1`), since loopback has no network path for TLS to protect and an account service is trusted only to order signed entries; the address is still reached only when `CYFR_PRIVATE_EGRESS_TARGETS` lists it, and accounts made there sign in at no CYFR on another machine. Default `https://cyfr.run` in every build, the account service cyfr.run hosts, whose registry takes requests only from the accounts it keeps; another is a registry its operator runs, since no CYFR keeps accounts itself. Choosing another is a choice about how long an account lasts. A malformed value, `http` on any other host, or one longer than 1,024 bytes refuses the boot."},
    {"CYFR_HOST",
     "CYFR's hostname, which `cyfr access browser` writes with the kind: `localhost` with none, the tailnet machine's name (`<machine>.<tailnet>.ts.net`) with `tailnet`, and the domain with `domain` (the name Caddy's certificate names) and `proxy` (the name your own proxy serves, with `:<port>` after it when that proxy serves another port than 443, as the browser's address shows it); `localhost` with `proxy` on a hosting machine, which has no browser address of its own. The boot refuses a host the kind does not allow."},
    {"CYFR_HOST_API_BIND",
     "The address the host API binds for the workers' host calls and exit reports (default `127.0.0.1` for a bare server; compose binds the server's own address on the locus network, so the host API is reachable from that network alone)."},
    {"CYFR_HOST_API_PORT", "The host API's port (default 4300)."},
    {"CYFR_HOST_API_URL",
     "The address a worker service reaches this server's host API at, carried by every assignment the server issues: an http or https URL with a host name or IPv4 address and no path, since a worker calls CYFR over IPv4 alone (an IPv6 literal refuses the boot); unset, a worker uses its own `LOCUS_RUNTIME_HOST_API_URL`."},
    {"CYFR_INSTANCE_ID",
     "The id of the CYFR this installation serves: 16 characters of `a`-`z` and `2`-`7`, 10 random bytes in base32. Required: `cyfr up` mints it into a new `.env`, and a boot without it, or with one of another form, is refused naming it. It names the CYFR for good: the database records it at its first opening and refuses to open under another, so a restore keeps it with the data."},
    {"CYFR_LINK",
     "Whether CYFR's link is on: `on` (`cyfr up` writes it) starts the link service, through which the CYFR app on the installations this CYFR's device list allows reaches it from any network with no browser address, over a relay; `off`, or unset, starts none. `cyfr access link on|off` writes it, and any other value refuses the boot."},
    {"CYFR_LINK_PUBLIC",
     "The public half of this CYFR's tunnel key, 64 lowercase hexadecimal digits, which `cyfr up` writes with the key it mints: its private address, `http://h-<16 characters>.localhost:<CYFR_PORT>`, the address the computer that runs CYFR reaches it at whatever its browser address, is derived from it. A release refuses to start without it or with a value of another form; a development or test boot without it takes a fixed development key's."},
    {"CYFR_LINK_SECRET",
     "The link service's key to the endpoint's control channel, 64 lowercase hexadecimal digits, which `cyfr up` mints and compose hands the link service: the endpoint opens the channel only to a request that carries it, on its tunnel listener. With the link on, a boot without it, or with a value of another form, is refused."},
    {"CYFR_LINK_SOCKET",
     "The tunnel listener's Unix socket, which the endpoint serves while the link is on and the link service reaches it through (default `/run/cyfr-link/endpoint.sock`): `docker-compose.yml` names it, in the volume only the two mount, and `.env` may not set it otherwise. A path that is not absolute and clean, or longer than 107 bytes, refuses the boot."},
    {"CYFR_LIVE_SALT",
     "The LiveView socket's signing salt; unset, derived from `CYFR_SECRET_KEY_BASE`. Set it only to keep sessions across a key-base rotation."},
    {"CYFR_LOCAL_INGRESS_ASSERTED",
     "The compose file's assertion that the loopback listener's own address on the stack's `default` network is reached from this machine's loopback alone, which lets `CYFR_BIND_ADDRESS` name it: `true`, its one value, set by `docker-compose.yml` in the cyfr service's environment. It counts only from the process environment, `.env` may not set it, and a bare release must not set it."},
    {"CYFR_LOCUS_BACKENDS_KEY",
     "The backends role's key, 32 random bytes as 64 hexadecimal digits (`openssl rand -hex 32`), which `cyfr up` mints and compose hands Locus as `LOCUS_BACKENDS_KEY`; without it, or without `CYFR_LOCUS_BACKENDS_URL`, stdio MCP servers are refused."},
    {"CYFR_LOCUS_BACKENDS_URL",
     "The base URL of Locus's backends role; compose sets `http://locus:4101`. Builds run in the same Locus, at this URL's host on the builds role's port. Set it for a Locus elsewhere, and name its host in `CYFR_PRIVATE_EGRESS_TARGETS`."},
    {"CYFR_LOCUS_BUILDS_KEY",
     "The key every build request is signed with, 64 hexadecimal digits, which `cyfr up` mints and compose hands Locus as `LOCUS_BUILDS_KEY`, which starts its builds role. Set, builds run in the Locus `CYFR_LOCUS_BACKENDS_URL` names, at its host on port 4100, and the boot refuses it without that URL; empty, builds are off and every build is refused."},
    {"CYFR_LOG_FORMAT", "`json` for structured logs; unset, plain text."},
    {"CYFR_API_ALLOWED_ORIGINS",
     "Extra origins, comma-separated, the API's Origin check, on `/mcp` and the run event route, accepts beside the address the request came in at: the private address on the computer that runs CYFR, the browser address through the proxy. A localhost origin without a port admits it on any port."},
    {"CYFR_METRICS_TOKEN",
     "The bearer token a `/metrics` scrape must present; unset, an enabled endpoint is unauthenticated, so bind it privately or allowlist it at the proxy."},
    {"CYFR_OCI_REGISTRY_URL",
     "The OCI registry entries are pulled from and pushed to: a host name, an IPv4 address or a bracketed IPv6 address, with an optional port and no path (default `registry.` before `CYFR_REGISTRY_URL`'s host and port); any other value, and `none` in any case, refuses the boot."},
    {"CYFR_LOCUS_RUNTIME_ROOT",
     "The worker root, 32 random bytes as 64 hexadecimal digits, read by cyfr alone; every worker service's key derives from it. `cyfr up` mints it, and without it no reagent runs."},
    {"CYFR_LOCUS_RUNTIME_WORKERS",
     "The worker services runs are dispatched to, comma-separated `<service_id>=<url>` entries tried in order; compose sets `wrk_locus=http://locus:4200`, and outside compose the default is a worker on this machine."},
    {"CYFR_OTEL_ENABLED",
     "OpenTelemetry traces over OTLP to `OTEL_EXPORTER_OTLP_ENDPOINT` (default off). Each span is scrubbed of tincture credentials before export, and the boot refuses an `OTEL_TRACES_EXPORTER` that would replace the scrubbing exporter."},
    {"CYFR_PORT",
     "The loopback listener's port (default 4000), which the stack publishes on this machine's loopback alone, and the port of CYFR's private address."},
    {"CYFR_PRIVATE_EGRESS_TARGETS",
     "The private hosts the server's own outbound calls may reach (MCP servers, OAuth token endpoints, registry pulls), comma-separated, each a name, an address written in full or a CIDR range; the stack names `locus`. Link-local addresses are always refused, and a run's egress never uses this list. The stack's builds reach public hosts and the hosts named here, and a program the hosts its row names or, with none, public hosts, and the hosts named here, and nothing else: Locus's egress guard (the `locus-guard` service) refuses every link-local and metadata address, the control plane, every other private address, and one space's reach into another's."},
    {"CYFR_PROMETHEUS_METRICS",
     "Prometheus metrics at `/metrics` on the API port (default off)."},
    {"CYFR_PROXY_BIND_ADDRESS",
     "The address the endpoint's proxy listener binds with a browser address (default `127.0.0.1`): the listener Tailscale Serve, Caddy or your own proxy forwards to, and the only one whose forwarded headers are trusted. The stack binds cyfr's fixed address on its `edge` network, and with `proxy` its address on the `default` network, where Docker publishes it; with no browser address there is no proxy listener."},
    {"CYFR_PROXY_PORT",
     "The proxy listener's port (default 4001), which the stack publishes only with `proxy`, at `CYFR_PROXY_PUBLISH`."},
    {"CYFR_PROXY_PUBLISH",
     "Where the stack publishes the proxy listener with a `proxy` browser address, for your own proxy to forward to: an IPv4 loopback address of this machine and a port (default `127.0.0.1:4001`), which `cyfr access browser proxy --publish` writes; on a hosting machine every hosted CYFR's requests arrive there, each chosen by the `Host` your proxy passes on, and your proxy passes on the client's address for the hops CYFR trusts. Any other kind refuses it, and so does an address off the IPv4 loopback (an IPv6 one included: Docker's IPv6 publication does not reach the listener) or the loopback listener's own `127.0.0.1` on `CYFR_PORT`. A stated limit: every program on this machine that can connect to the published port counts as your proxy: CYFR sees Docker's gateway as the peer and cannot tell one local program from another. With `CYFR_TRUSTED_PROXY_HOPS=0` no forwarded address is believed, and every caller counts as one address. With one hop or more, or a `CYFR_TRUSTED_PROXY_CIDRS` that covers Docker's gateway, any such program chooses the client address CYFR uses for its per-address limits and for an API key's address allowlist. Credentials are still required either way, and the scheme is the listener's, not a header's."},
    {"CYFR_PUBLIC_URL",
     "CYFR's browser address, exactly `https://<CYFR_HOST>`, which `cyfr access browser` writes with the kind; with none CYFR has no such setting and no browser address, nor with `proxy` on a hosting machine, where each hosted CYFR has its own. A webhook's URL, a copied address and an invitation's link are at it when it is set, and at the private address when it is not."},
    {"CYFR_REGISTRY_URL",
     "The registry: a host name or IPv4 address, with an optional port and an optional path a proxy serves it under, whose segments are not empty and which does not end in `/` (default `cyfr.run` in every build), which a person's registry requests are signed for and names resolve at. Every CYFR names one and calls it: cyfr.run, or a registry its operator runs. A registry it cannot reach is answered as unavailable, and an athanor fills from what CYFR ships without it. An IPv6 address is not one, since a signed registry request names its registry by a host name's grammar; any other value, and `none` in any case, refuses the boot."},
    {"CYFR_REQUIRE_SIGNED_PULLS",
     "Refuse an entry pull whose OCI signature cannot be verified (default off: the entry is stored as unverified)."},
    {"CYFR_S3_ACCESS_KEY_ID", "The object store's access key ID, with `CYFR_STORAGE=s3`."},
    {"CYFR_S3_BUCKET", "The object store's bucket, with `CYFR_STORAGE=s3`."},
    {"CYFR_S3_ENDPOINT",
     "The endpoint of a non-AWS object store (MinIO and the like), usually with `CYFR_S3_PATH_STYLE=on`."},
    {"CYFR_S3_PATH_STYLE", "Path-style bucket addressing (default off)."},
    {"CYFR_S3_PREFIX", "A key prefix every object is stored under (default none)."},
    {"CYFR_S3_RECEIVE_TIMEOUT_MS",
     "The per-request timeout against the object store, in milliseconds (default 60000); a slower store reads as a storage outage."},
    {"CYFR_S3_REGION", "The object store's region, with `CYFR_STORAGE=s3`."},
    {"CYFR_S3_SECRET_ACCESS_KEY",
     "The object store's secret access key, with `CYFR_STORAGE=s3`."},
    {"CYFR_SECRET_KEY_BASE",
     "The key base that signs sessions (`openssl rand -base64 48`), which `cyfr up` mints. Production requires it, and a value that is blank or shorter than 64 bytes refuses the boot. No key to data at rest derives from it (that is `CYFR_CRYPTO_KEYRING`); it signs the session cookie, the LiveView socket and tinctures' asset and frame credentials, and keys Aqua's thread marks and frame tokens."},
    {"CYFR_SEED_PATH",
     "The seed tree read in place: the shipped entries under `entries/` and the Aqua template under `aqua/` (default `seed`; the image sets its own)."},
    {"CYFR_SESSION_SALT",
     "The session cookie's signing salt; unset, derived from `CYFR_SECRET_KEY_BASE`. Set it only to keep sessions across a key-base rotation."},
    {"CYFR_SETUP_TOKEN",
     "The installation's setup token, exactly 64 lowercase hexadecimal characters, which `cyfr up` and the CYFR app's setup write into `.env` and nothing removes. It admits the installation's first person, its administrator, with their account, through the setup link (`/setup#<token>`) or the box's own screen, binding the installation to that account, and from then on it opens nothing; unset, setup opens nothing. A malformed value refuses the boot, which never prints it."},
    {"CYFR_STORAGE",
     "`s3` for S3-compatible object storage, which needs the bucket, region and both keys; unset, the local filesystem under `CYFR_DATA_PATH`."},
    {"CYFR_STORAGE_RESERVE_BYTES",
     "The storage reserve, in bytes (default 67108864, 64 MiB; 1 to 1 TiB, and 0 refuses the boot): the file CYFR preallocates in `CYFR_STORAGE_RESERVE_PATH`, and the free space below which, on that filesystem or a local storage root, it latches `depleted` and frees the file, admitting only reads and changes that take authority away until the file is allocated again with that much free beside it."},
    {"CYFR_STORAGE_RESERVE_PATH",
     "The directory holding the storage reserve's file, whose filesystem the reserve guards; it must exist, be writable and report its free space, or the boot refuses. It defaults to the database's directory; an S3 store is outside it."},
    {"CYFR_TAILNET_NODE_ID",
     "The tailnet machine's stable node ID, 1 to 128 letters, digits, `.`, `_` and `-`, which `cyfr access browser tailnet` reads from Tailscale and writes, and against which every start checks the running machine before Tailscale Serve opens. A tailnet browser address requires it, and any other kind refuses it."},
    {"CYFR_TRUSTED_PROXY_CIDRS",
     "The proxies whose forwarded headers the proxy listener trusts, comma-separated addresses or CIDRs, which take precedence over `CYFR_TRUSTED_PROXY_HOPS`; the stack names Caddy's and Tailscale's addresses on its `edge` network, and with `proxy` only what `.env` states. The loopback listener trusts none, and an entry that is neither refuses the boot."},
    {"CYFR_TRUSTED_PROXY_HOPS",
     "The proxy hops in front of the proxy listener when `CYFR_TRUSTED_PROXY_CIDRS` is unset (default 1; 0 to 16). With `proxy` there is no default: the boot refuses to start until `.env` states this or `CYFR_TRUSTED_PROXY_CIDRS`, and since your proxy reaches the stack through Docker's published port, which CYFR sees as Docker's own address, the hops are the one to state. Too few resolves client addresses to a proxy, so API-key address allowlists fail closed."},
    {"CYFR_WASM_TOOLS",
     "The absolute path of the pinned `wasm-tools` every reagent is validated with before it is stored or compiled (default `/usr/local/bin/wasm-tools`, where the image installs it; `scripts/wasm-tools.sh` installs the pinned release). A path that names no executable refuses the boot."},
    {"OTEL_EXPORTER_OTLP_ENDPOINT",
     "The OTLP endpoint traces go to (default `http://localhost:4318`). Not under the prefix; listed so every name the boot reads is documented in one place."}
  ]

  # The names a deployment's `.env` carries that no release reads: the
  # `${…}` names docker-compose.yml interpolates (cyfr's CPU limit, the
  # Locus pool's numbers, each role's and each runner's processors, which
  # cyfr-locus writes into its groups, Locus's AppArmor profile, and the two devices a
  # person's VM needs, where the machine has them), the tunnel key's
  # private half, and the machine's kind, which the `cyfr` command reads
  # to choose its image, each with the sentence `configuration-guide.md`
  # gives it.
  @compose_only [
    {"CYFR_CPU_LIMIT",
     "The cyfr container's CPU limit (default 4): the control plane's own share of the host, since reagents run in Locus's runtime role under `LOCUS_RUNTIME_CPU_LIMIT`."},
    {"CYFR_ENTERPRISE",
     "`on` makes this machine a hosting machine: many CYFRs, each at an address of its own behind your proxy, run by the enterprise image `ghcr.io/cyfrworks/cyfr-enterprise`, which adds the hosting application (Fair Source) to the open-source core; unset or empty, the machine runs the ordinary image and one CYFR. `cyfr up --enterprise` writes it in a new folder, and `cyfr up` and `cyfr update` pin the `cyfr` and `link` services to the image it chooses; the server reads nothing of it. A CYFR that exists does not become a hosting machine in place: set one up in a new folder. The `cyfr` command refuses any other value."},
    {"CYFR_LINK_KEY",
     "The private half of this CYFR's tunnel key and its pre-shared key, `privkey:<64 hex>,psk:<64 hex>`, which `cyfr up` mints beside `CYFR_LINK_PUBLIC` and compose hands the link service: a secret, which no release reads."},
    {"CYFR_LOCUS_APPARMOR",
     "The AppArmor profile the Locus container runs under on a host with AppArmor, by its name, `cyfr-locus-` and 12 hex digits of its content's hash: `cyfr up` and `cyfr update` write the profile built into `cyfr` here and load it, and a host without AppArmor ignores it."},
    {"CYFR_LOCUS_KVM",
     "The KVM device a person's VM runs on, `/dev/kvm`, or empty, written with `CYFR_LOCUS_TUN`: both set where this machine has both devices, both empty where it lacks either. No setting: `cyfr up` writes them for a CYFR it makes, `cyfr update` from what the machine has, saying first what giving them the first time removes, and `cyfr restore` as this machine ran them; `cyfr up`, `cyfr backup` and `cyfr access` refuse a device the machine does not have. Empty, the Locus container is given `/dev/null` at `/dev/kvm`, and each person's work runs in its own space."},
    {"CYFR_LOCUS_TUN",
     "The tun device of a person's VM's card, `/dev/net/tun`, or empty, written and checked with `CYFR_LOCUS_KVM`. Empty, the Locus and guard containers are given `/dev/null` at `/dev/net/tun`, and each person's work runs in its own space."},
    {"LOCUS_BUILDS_CPU_LIMIT",
     "The processor bound of Locus's builds role (default 2), split between its service, which takes the lesser of half a processor and half the bound, and its builds, which take the rest; neither lends to the other."},
    {"LOCUS_CORE_RESERVE_BYTES",
     "The memory kept beside Locus for CYFR itself (the cyfr container and the screen), in bytes (default 2415919104, 2304 MiB): all of Locus's work shares one memory bound, the machine's memory less this reserve, or the Locus container's own limit where that is less, less `LOCUS_SERVICE_BYTES`, never below 0, and at 0 no work starts. The default holds CYFR itself at about 1.7 GiB at its peak, the screen's app included; a machine where CYFR itself holds more needs a higher reserve, about 3072 MiB for 700 MiB more."},
    {"LOCUS_RUNTIME_CPU_LIMIT",
     "The processor bound of Locus's runtime role (default 4), split between its service, which takes the lesser of one processor and half the bound, and its runners, which take the rest; neither lends to the other. At the default the service takes 1 processor and the runners 3. With the builds' it may exceed the machine's processors: CYFR itself has no share set apart."},
    {"LOCUS_RUNTIME_RUNNER_PROCESSORS",
     "Each runner's processors (default 1), so one run's children use as many at once: a whole number from 1 to the lesser of the machine's processors and those `LOCUS_RUNTIME_CPU_LIMIT` leaves the runtime's runners, rounded down and never less than 1 (3 at its default of 4). The runners have the bound less their service's one processor from a bound of 2 up, and half the bound below 2, so a runner may have one processor fewer than when the service took half of one: an `.env` giving runners 2 at a bound of 2.5, or 3 at 3.5, now stops Locus at its start. Every runner takes them from that one share, and its children share its one memory bound. Anything else stops Locus at its start with a sentence saying what it may be, so an `.env` carried to a smaller machine needs it lowered there."},
    {"LOCUS_SERVICE_BYTES",
     "What Locus's three services hold beside their work, in bytes (default 838860800, 800 MiB): the services sit outside the work's shared memory bound, which leaves them this much of the budget. Each runner at work adds about 5 MiB to what they hold, which the work's admission does not count, and what they hold past this share comes out of `LOCUS_CORE_RESERVE_BYTES`: with the image's 96 runners at work at once, each streaming 1,000 deltas and a 600 KB answer, they held at most 540 MiB, and heavier work than that needs this raised."}
  ]

  # Names under the prefix that other programs own. A trailing `*` is a
  # prefix. Only the process environment may carry them: a `.env` file the
  # boot sources is the server's, and one of these in it is a mistake the
  # boot names. The restore's bar is spelled once, in
  # `tests/fixtures/restore_barrier.json`, which the roster's test holds
  # this row to.
  @foreign [
    {"CYFR_TOKEN", "the Codex CLI: the API key it calls with"},
    {"CYFR_NO_UPDATE_CHECK",
     "the Codex CLI, the CYFR app and the server: any value turns off the release checks each makes by itself, for its update notice"},
    {"CYFR_NO_INTERACTIVE", "the Codex CLI: turns off its prompts, as `--no-interactive` does"},
    {"CYFR_FOLDER",
     "the Codex CLI: CYFR's folder, an absolute path, which every command that acts on CYFR acts on from any directory; `cyfr` in the account's own folder when unset"},
    {"CYFR_INSECURE_SKIP_VERIFY",
     "the installer (scripts/install.sh): skips verifying the download's checksum and signature"},
    {"CYFR_INSTALL_DIR", "the installer (scripts/install.sh): where it puts the CLI"},
    {"CYFR_ALLOW_UNVERIFIED",
     "the installer: installs without cosign or the release's signature, on the checksum alone"},
    {"CYFR_VERSION", "the installer: the release it installs"},
    {"CYFR_IMAGE", "the test harness: the app image the backends image suite runs"},
    {"CYFR_PROOF_CACHE", "the test harness: where the install proof keeps its base image"},
    {"CYFR_RESTORE_INCOMPLETE",
     "the Codex CLI and the image's entrypoint: the restore's bar, which `cyfr restore` sets in the `.env` of CYFR's folder (the cyfr service's `env_file`) until the restore is declared and sets empty for its own offline evals; the entrypoint refuses to start anything while it is non-empty"},
    {"CYFR_TEST_*", "the test harness: its partition, run root and object-store fixtures"}
  ]

  # Each setting's sentence, by key: every entry's `doc`.
  @setting_docs %{
    "max_athanors" =>
      "Active athanors on this server, each a person's; an archived one frees its place. Unset, 10,000, and 0 removes the ceiling.",
    "max_pairs_per_person" =>
      "Pairs one person may hold open, a pair being a shared thread of two; a pair is made for two, so either person at the cap refuses it, and an ended pair frees its place. Unset, no ceiling, and 0 is the same.",
    "max_shared_threads_per_person" =>
      "Open shared threads one person has made, each counted while anyone sits in it, whether they archived it or left it (they may sit in more); unset, no ceiling, and 0 is the same.",
    "max_people_per_thread" =>
      "People in one shared thread, invitations included; unset, no ceiling, and 0 is the same.",
    "max_schedules_per_athanor" =>
      "Schedules one athanor may hold, a paused one included and a deleted one or a feed not; unset, 1,000, and 0 removes the ceiling.",
    "max_feeds_per_athanor" =>
      "Live feeds one athanor may hold, a deleted one or a schedule not; unset, 1,000, and 0 removes the ceiling.",
    "max_external_servers_per_athanor" =>
      "External MCP servers one athanor may register; unset, 1,000, and 0 removes the ceiling.",
    "mint_per_hour" =>
      "Personal athanors minted per hour: how fast strangers can arrive while sign-in is open to strangers. Unset, no bound; 0 is refused, so `CYFR_MINT_PER_HOUR=0` stops the boot rather than turning the bound off. A stored value outside 1 to 1,000,000 refuses every stranger's mint as unavailable, while operators still mint their own, until the setting is reset.",
    "athanor_storage_bytes" =>
      "Bytes one athanor may hold, its whole tree including its copies of the shipped bundle. Unset, no ceiling, and 0 is the same; an administrator who wants one sets it.",
    "mcp_subscription_max_concurrent" =>
      "Concurrent MCP subscription streams per caller (athanor and credential).",
    "mcp_subscription_max_ms" =>
      "How long one MCP subscription stream lives before the client reconnects, in milliseconds.",
    "opus_events_max_concurrent" =>
      "Concurrent execution-event streams per caller (athanor and credential).",
    "opus_events_max_ms" =>
      "How long one execution-event stream lives before the client reconnects, in milliseconds.",
    "session_ttl_hours" => "Hours a session may sit idle before it ends; 0 never ends one.",
    "webhook_max_skew_seconds" =>
      "How far a delivery's timestamp may sit from now before it is refused as a replay: how long a captured delivery stays replayable.",
    "webhook_idempotency_ttl_seconds" =>
      "How long delivered idempotency keys are kept: the window in which a retried delivery is recognised as a duplicate.",
    "device_label" =>
      "The label recorded against the registry push tokens this server mints. Unset, the hostname.",
    "health_ready_cache_ms" =>
      "How long `/api/health/ready` reuses its last probe, in milliseconds; on S3 every uncached probe is a billable write.",
    "decision_retention_days" =>
      "Days the server keeps the admission decisions it made before any athanor was resolved; each athanor keeps its own under its retention settings.",
    "memory_retention_days" =>
      "Days the server keeps its record of who used what memory, by person, kind, program name and UTC day; a day older than this is deleted.",
    "browser_idle_ms" =>
      "How long Aqua's browser runs with no action of Aqua's before it stops, in milliseconds; its profile stays in its folder, and Aqua's next action starts it again.",
    "program_silence_ms" =>
      "How long a program used as a brain may say nothing while it owes its work an answer before that work ends, in milliseconds; waits on a person or on CYFR are not counted, a command it runs or left running gives it four hours from its last word instead, and no work has a limit of its own.",
    "asset_credential_window_s" =>
      "How long a private tincture's asset credential stays one credential, in seconds.",
    "frame_credential_deadline_s" =>
      "How long one frame credential lives before it is refused, in seconds; the shell renews a running frame's before then.",
    "frame_invocation_max" => "The invocations one tincture frame may make per window.",
    "frame_invocation_window_ms" => "The frame invocation limit's window, in milliseconds.",
    "identity_freshness_seconds" =>
      "How long this CYFR acts on the keys it last read of an account before reading them again at its account service, in seconds: how long a removed key can still act here. Past it, with the account service unreachable, a public CYFR pauses that person's work and a local or tailnet one keeps the keys it last read.",
    "device_cert_seconds" =>
      "How long a device certificate this CYFR issues lives, in seconds; a device renews at half of it over its channel.",
    "clock_skew_seconds" =>
      "How far a certificate's not-before or a signed message's time may sit from this CYFR's clock, in seconds; it never extends a certificate's expiry.",
    "confirmation_seconds" =>
      "How long a pending confirmation of a sensitive change stays open, in seconds."
  }

  # The parts of the Platform page, in the order it draws them, each with
  # its heading.
  @groups [
    people: "People and chats",
    spaces: "Each person's space",
    sign_in: "Signing in and devices",
    programs: "Aqua and programs",
    tinctures: "Tinctures and webhooks",
    records: "Records kept",
    advanced: "Advanced"
  ]

  # Each setting as a person reads it, by key: its part, its name, the
  # unit its stored number counts, the unit a person reads and types, and
  # its sentence. The sentence says what an empty field does, and what 0
  # does wherever the validator takes it.
  @setting_words %{
    "max_athanors" =>
      {:people, "People on this CYFR", nil, nil,
       "The most people who can have a space here at once. 0 means no limit. Empty goes back to 10,000."},
    "mint_per_hour" =>
      {:people, "New people per hour", nil, nil,
       "How many new people can join in one hour, by an invitation or while anyone with the link can join. Empty means no limit. 0 is not accepted."},
    "max_pairs_per_person" =>
      {:people, "Chats of two per person", nil, nil,
       "The most chats with one other person that a person can have open. Empty means no limit, and so does 0."},
    "max_shared_threads_per_person" =>
      {:people, "Chats a person can start", nil, nil,
       "The most open chats one person has started, counted while anyone is still in them. Empty means no limit, and so does 0."},
    "max_people_per_thread" =>
      {:people, "People in one chat", nil, nil,
       "The most people in one chat, invitations included. Empty means no limit, and so does 0."},
    "athanor_storage_bytes" =>
      {:spaces, "Storage per person", :bytes, :gigabytes,
       "How much one person's space can hold, the files CYFR ships in it included. Empty means no limit, and so does 0."},
    "max_schedules_per_athanor" =>
      {:spaces, "Schedules per person", nil, nil,
       "The most schedules one person can have, paused ones included. 0 means no limit. Empty goes back to 1,000."},
    "max_feeds_per_athanor" =>
      {:spaces, "Live feeds per person", nil, nil,
       "The most live feeds one person can have. 0 means no limit. Empty goes back to 1,000."},
    "max_external_servers_per_athanor" =>
      {:spaces, "MCP servers per person", nil, nil,
       "The most MCP servers one person can connect. 0 means no limit. Empty goes back to 1,000."},
    "session_ttl_hours" =>
      {:sign_in, "Signed out after idle", :hours, :days,
       "How long a sign-in lasts with nobody using it. 0 never signs anyone out. Empty goes back to 30 days."},
    "identity_freshness_seconds" =>
      {:sign_in, "Account keys read again after", :seconds, :minutes,
       "How long this CYFR trusts the keys it last read of an account: how long a removed key can still act here. Empty goes back to 5 minutes."},
    "device_cert_seconds" =>
      {:sign_in, "A device's certificate lasts", :seconds, :minutes,
       "How long a device stays trusted before it renews, which it does by itself halfway through. Empty goes back to 60 minutes."},
    "clock_skew_seconds" =>
      {:sign_in, "Clock difference allowed", :seconds, :seconds,
       "How far a device's clock may differ from this CYFR's. Empty goes back to 60 seconds."},
    "confirmation_seconds" =>
      {:sign_in, "A confirmation waits for", :seconds, :minutes,
       "How long a sensitive change waits to be confirmed before it is dropped. Empty goes back to 5 minutes."},
    "browser_idle_ms" =>
      {:programs, "Aqua's browser stops after", :milliseconds, :minutes,
       "How long Aqua's browser runs with nothing to do before it stops. Aqua starts it again when needed. Empty goes back to 30 minutes."},
    "program_silence_ms" =>
      {:programs, "A silent program is ended after", :milliseconds, :minutes,
       "How long a program Aqua runs on may say nothing while it owes an answer. Time spent waiting for a person is not counted, and one with a command running has four hours. Empty goes back to 30 minutes."},
    "asset_credential_window_s" =>
      {:tinctures, "A tincture's file access lasts", :seconds, :minutes,
       "How long a private tincture's pass to its own files is kept before a new one is made. Empty goes back to 60 minutes."},
    "frame_credential_deadline_s" =>
      {:tinctures, "An open tincture's access lasts", :seconds, :minutes,
       "How long an open tincture's pass lasts. CYFR renews it while the tincture stays open. Empty goes back to 60 minutes."},
    "frame_invocation_max" =>
      {:tinctures, "Requests an open tincture may make", nil, nil,
       "How many requests one open tincture may make in the time set below. In a chat with people, a person's open tinctures also share one such allowance for what they keep in the chat and for a card's acts. Empty goes back to 120."},
    "frame_invocation_window_ms" =>
      {:tinctures, "Those requests are counted over", :milliseconds, :seconds,
       "The time over which an open tincture's requests are counted. Empty goes back to 60 seconds."},
    "webhook_max_skew_seconds" =>
      {:tinctures, "A webhook delivery's time may be off by", :seconds, :minutes,
       "A delivery stamped further from now is refused, so a captured one cannot be sent again later. Empty goes back to 5 minutes."},
    "webhook_idempotency_ttl_seconds" =>
      {:tinctures, "A repeated webhook delivery is recognised for", :seconds, :hours,
       "How long CYFR remembers a delivery, so the same one sent twice runs once. Empty goes back to 24 hours."},
    "decision_retention_days" =>
      {:records, "Decisions about the host kept for", :days, :days,
       "How long the decisions listed at the foot of this page are kept. Each person's own are kept under their own settings. Empty goes back to 365 days."},
    "memory_retention_days" =>
      {:records, "Memory record kept for", :days, :days,
       "How long the Memory page's record of who used what is kept. Empty goes back to 90 days."},
    "mcp_subscription_max_concurrent" =>
      {:advanced, "MCP streams per caller", nil, nil,
       "How many MCP streams one caller may hold open at once. Empty goes back to 8."},
    "mcp_subscription_max_ms" =>
      {:advanced, "An MCP stream lasts", :milliseconds, :minutes,
       "How long one MCP stream stays open before the caller connects again. Empty goes back to 30 minutes."},
    "opus_events_max_concurrent" =>
      {:advanced, "Run streams per caller", nil, nil,
       "How many streams of a run's events one caller may hold open at once. Empty goes back to 8."},
    "opus_events_max_ms" =>
      {:advanced, "A run stream lasts", :milliseconds, :minutes,
       "How long one stream of a run's events stays open before the caller connects again. Empty goes back to 30 minutes."},
    "health_ready_cache_ms" =>
      {:advanced, "Readiness check reused for", :milliseconds, :seconds,
       "How long the readiness address answers from its last check. 0 checks every time, once an answer already kept has run out its time. Empty goes back to 5 seconds."},
    "device_label" =>
      {:advanced, "This server's name on what it publishes", nil, nil,
       "The name recorded with the publishing tokens this server makes. Empty uses the machine's own name."}
  }

  @doc "The parts of the Platform page in order, each with its heading."
  @spec groups() :: [{atom(), String.t()}]
  def groups, do: @groups

  @doc "Every platform setting, in the order the boot reads them."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      # ——— tenancy caps: each gates a creation, so each refuses stale ———
      cap(:max_athanors, "CYFR_MAX_ATHANORS", 10_000, "athanors"),
      cap(:max_pairs_per_person, "CYFR_MAX_PAIRS_PER_PERSON", nil, "pairs"),
      cap(:max_shared_threads_per_person, "CYFR_MAX_SHARED_THREADS_PER_PERSON", nil, "threads"),
      cap(:max_people_per_thread, "CYFR_MAX_PEOPLE_PER_THREAD", nil, "people"),
      cap(
        :max_schedules_per_athanor,
        "CYFR_MAX_SCHEDULES_PER_ATHANOR",
        1_000,
        "schedules",
        :cyfr
      ),
      cap(:max_feeds_per_athanor, "CYFR_MAX_FEEDS_PER_ATHANOR", 1_000, "feeds", :cyfr),
      cap(
        :max_external_servers_per_athanor,
        "CYFR_MAX_EXTERNAL_SERVERS_PER_ATHANOR",
        1_000,
        "servers",
        :cyfr
      ),
      %Entry{
        key: "athanor_storage_bytes",
        app: :sanctum,
        variable: "CYFR_ATHANOR_STORAGE_BYTES",
        type: :integer,
        default: nil,
        validator: byte_count(0..@max_bytes),
        stale: :refuse
      },

      # ——— the mint rate ———
      # A rate that refuses a stale value: it is the security bound on how fast strangers are minted an athanor, and a store that
      # cannot answer must not open the door. It is not a capacity cap, so
      # 0 is refused rather than read as off.
      %Entry{
        key: "mint_per_hour",
        app: :sanctum,
        variable: "CYFR_MINT_PER_HOUR",
        type: :integer,
        default: nil,
        validator: whole(Sanctum.Provisioning.mint_per_hour_range(), "athanors"),
        stale: :refuse
      },

      # ——— per-member stream limits ———
      limit(
        :mcp_subscription_max_concurrent,
        "CYFR_MCP_SUBSCRIPTION_MAX_CONCURRENT",
        8,
        whole(1..1_000_000, "streams")
      ),
      limit(
        :mcp_subscription_max_ms,
        "CYFR_MCP_SUBSCRIPTION_MAX_MS",
        1_800_000,
        window()
      ),
      limit(
        :opus_events_max_concurrent,
        "CYFR_OPUS_EVENTS_MAX_CONCURRENT",
        8,
        whole(1..1_000_000, "streams")
      ),
      limit(
        :opus_events_max_ms,
        "CYFR_OPUS_EVENTS_MAX_MS",
        1_800_000,
        window()
      ),

      # ——— sessions and webhooks: security windows, refused stale ———
      %Entry{
        key: "session_ttl_hours",
        app: :sanctum,
        variable: "CYFR_SESSION_TTL_HOURS",
        type: :integer,
        # 0 is a value: sessions that never idle out.
        default: 720,
        validator: whole(0..876_000, "hours"),
        stale: :refuse
      },
      %Entry{
        key: "webhook_max_skew_seconds",
        app: :sanctum,
        variable: "CYFR_WEBHOOK_MAX_SKEW_SECONDS",
        type: :duration_s,
        default: 300,
        validator: whole(1..86_400, "seconds"),
        stale: :refuse
      },
      %Entry{
        key: "webhook_idempotency_ttl_seconds",
        app: :cyfr,
        variable: "CYFR_WEBHOOK_IDEMPOTENCY_TTL_SECONDS",
        type: :duration_s,
        default: 86_400,
        validator: whole(1..31_536_000, "seconds"),
        stale: :refuse
      },

      # ——— the rest of the host's knobs ———
      %Entry{
        key: "device_label",
        app: :cyfr,
        variable: "CYFR_DEVICE_LABEL",
        type: :string,
        # Unset is the hostname, which the reader asks for itself.
        default: nil,
        validator: &label/1,
        stale: :serve
      },
      limit(
        :health_ready_cache_ms,
        "CYFR_HEALTH_READY_CACHE_MS",
        5_000,
        whole(0..86_400_000, "milliseconds")
      ),
      limit(
        :decision_retention_days,
        "CYFR_DECISION_RETENTION_DAYS",
        365,
        whole(1..36_500, "days")
      ),
      limit(
        :memory_retention_days,
        "CYFR_MEMORY_RETENTION_DAYS",
        90,
        whole(1..36_500, "days")
      ),
      # Read by `Opus.Browser` on each use.
      limit(
        :browser_idle_ms,
        "CYFR_BROWSER_IDLE_MS",
        1_800_000,
        whole(60_000..86_400_000, "milliseconds")
      ),
      # Read by `Opus.Brain` (`silence_ms/0`).
      limit(
        :program_silence_ms,
        "CYFR_PROGRAM_SILENCE_MS",
        1_800_000,
        whole(60_000..86_400_000, "milliseconds")
      ),
      # ——— the tincture credentials (read by Sanctum.TinctureAuth) and the per-frame rate (read by the tincture data routes) ———
      tincture(
        "asset_credential_window_s",
        "CYFR_ASSET_CREDENTIAL_WINDOW_S",
        :duration_s,
        3_600,
        whole(1..86_400, "seconds")
      ),
      tincture(
        "frame_credential_deadline_s",
        "CYFR_FRAME_CREDENTIAL_DEADLINE_S",
        :duration_s,
        3_600,
        whole(1..86_400, "seconds")
      ),
      tincture("frame_invocation_max", "CYFR_FRAME_INVOCATION_MAX", :integer, 120, requests()),
      tincture(
        "frame_invocation_window_ms",
        "CYFR_FRAME_INVOCATION_WINDOW_MS",
        :integer,
        60_000,
        window()
      ),

      # ——— identity, devices and confirmation: Sanctum's, refused stale ———
      identity(
        :identity_freshness_seconds,
        :duration_s,
        300,
        whole(1..86_400, "seconds")
      ),
      identity(:device_cert_seconds, :duration_s, 3_600, whole(1..86_400, "seconds")),
      identity(:clock_skew_seconds, :duration_s, 60, whole(1..3_600, "seconds")),
      identity(
        :confirmation_seconds,
        :duration_s,
        300,
        whole(1..3_600, "seconds")
      )
    ]
    |> Enum.map(&worded/1)
  end

  defp worded(%Entry{key: key} = entry) do
    {group, label, unit, shown, help} = Map.fetch!(@setting_words, key)

    %{
      entry
      | group: group,
        label: label,
        unit: unit,
        shown: shown,
        help: help,
        doc: Map.fetch!(@setting_docs, key)
    }
  end

  # A capacity cap: how many of one kind an owner may hold. `app` is the
  # reader's: Sanctum's caps, or the domain that counts the rows in the
  # transaction that writes one.
  defp cap(key, variable, default, unit, app \\ :sanctum) do
    %Entry{
      key: Atom.to_string(key),
      app: app,
      variable: variable,
      type: :integer,
      # 0 disables a defaulted cap, so it is a value, not "unset".
      default: default,
      validator: whole(0..1_000_000_000, unit),
      stale: :refuse
    }
  end

  defp limit(key, variable, default, validator) do
    %Entry{
      key: Atom.to_string(key),
      app: :cyfr,
      variable: variable,
      type: :integer,
      default: default,
      validator: validator,
      stale: :serve
    }
  end

  defp tincture(key, variable, type, default, validator) do
    %Entry{
      key: key,
      app: :cyfr,
      variable: variable,
      type: type,
      default: default,
      validator: validator,
      stale: :serve
    }
  end

  # A security window Sanctum reads through
  # `Arca.PlatformSettings.effective/1`. Each refuses a stale value, and
  # none is zero: a window of no time is a misconfiguration, not a way to
  # turn one off.
  defp identity(key, type, default, validator) do
    %Entry{
      key: Atom.to_string(key),
      app: :sanctum,
      variable: "CYFR_" <> String.upcase(Atom.to_string(key)),
      type: type,
      default: default,
      validator: validator,
      stale: :refuse
    }
  end

  @doc """
  Every machine setting, in the order the boot reads them: the operator's,
  read from the machine's environment at boot (`config/runtime.exs`) and
  never stored, so no administrator changes one.
  """
  @spec machine() :: [Machine.t()]
  def machine do
    [
      # The Logger level; a development boot without it logs at debug (`config/runtime.exs`).
      %Machine{
        variable: "CYFR_LOG_LEVEL",
        app: :logger,
        key: :level,
        type: :atom,
        default: :info,
        validator: &level/1,
        doc:
          "The Logger level, `emergency` to `debug`; debug output may include unredacted dependency messages."
      },
      # The execution slots (`Opus.Slots`). A quarter of the slots is the
      # chain children's reserve, which must hold a chain of the full
      # authority depth (8): below 32 a deep chain could wait on itself.
      %Machine{
        variable: "CYFR_OPUS_MAX_CONCURRENT",
        app: :cyfr,
        key: :opus_max_concurrent,
        type: :integer,
        default: Prima.Slots.default_max(),
        validator: whole(32..1_000_000, "executions"),
        doc:
          "Concurrent WASM executions on this machine, at least 32 so the chain children's reserve holds a chain of the full depth."
      },
      %Machine{
        variable: "CYFR_OPUS_MAX_CONCURRENT_PER_TENANT",
        app: :cyfr,
        key: :opus_max_concurrent_per_tenant,
        type: :integer,
        default: Prima.Slots.default_key_max(),
        validator: whole(1..1_000_000, "executions"),
        doc: "Concurrent WASM executions one athanor may hold on this machine."
      },
      # The worker watch (`Opus.WorkerWatch`).
      %Machine{
        variable: "CYFR_LOCUS_RUNTIME_WATCH_POLL_MS",
        app: :cyfr,
        key: :locus_runtime_watch_poll_ms,
        type: :integer,
        default: 5_000,
        validator: whole(1_000..60_000, "milliseconds"),
        doc: "How often cyfr asks each worker service for its status, in milliseconds."
      },
      %Machine{
        variable: "CYFR_LOCUS_RUNTIME_WATCH_MISSES",
        app: :cyfr,
        key: :locus_runtime_watch_misses,
        type: :integer,
        default: 3,
        validator: whole(1..100, "misses"),
        doc:
          "Status polls a worker service may miss in a row before cyfr ends the runs of the boot it last heard from."
      },
      # The backends' periods and the programs' memory ceiling
      # (`Opus.Programs.Box`), one value for every owner; the ceiling, unset,
      # names none on a sync, and the athanor has no ceiling but the
      # machine's memory.
      %Machine{
        variable: "CYFR_LOCUS_BACKENDS_LEASE_MS",
        app: :cyfr,
        key: :locus_backends_lease_ms,
        type: :integer,
        default: 30_000,
        validator: whole(1_000..60_000, "milliseconds"),
        doc:
          "How long the backends service runs a program's backends without a renewal from cyfr, in milliseconds; cyfr renews every third of it."
      },
      %Machine{
        variable: "CYFR_LOCUS_BACKENDS_IDLE_MS",
        app: :cyfr,
        key: :locus_backends_idle_ms,
        type: :integer,
        default: 900_000,
        validator: whole(1_000..86_400_000, "milliseconds"),
        doc:
          "How long a stdio backend runs without a tool call before it is stopped and its slot freed, in milliseconds; its next call starts it again."
      },
      %Machine{
        variable: "CYFR_ATHANOR_PROGRAM_MEMORY_BYTES",
        app: :cyfr,
        key: :athanor_program_memory_bytes,
        type: :integer,
        default: nil,
        validator: byte_count(1..@max_bytes),
        doc:
          "Bytes the program sessions of one athanor may hold on one machine together, as the memory all of Locus's work shares counts them: each at least 384 MiB for its first ten seconds, then what it uses, from its start until its process is gone. A start past it first ends the athanor's programs that have answered and wait for their thread's next message, the longest waiting first, then waits for room, up to 17 seconds, and is then refused. Where each person's programs run in a virtual machine of their own, that machine starts small and grows as they need memory, to this at most; a change reaches it at its next start. When many of them at once take memory they were already let hold and the machine has none left, the largest is ended, and its person's programs with it. Unset, a person's virtual machine grows to 8 GiB at most, and the machine's own memory is the only other limit; 0 is refused."
      },
      # The buckets keyed by a client address (`CyfrWeb.Plugs.ApiRateLimit`,
      # `CyfrWeb.Plugs.WebhookRateLimit`); the API pair, unset, reads the
      # MCP pair's value.
      %Machine{
        variable: "CYFR_MCP_RATE_LIMIT_MAX",
        app: :cyfr,
        key: :mcp_rate_limit_max,
        type: :integer,
        default: 120,
        validator: requests(),
        doc:
          "Requests and stream opens per client address per window on the MCP endpoint; streams already open are unaffected."
      },
      %Machine{
        variable: "CYFR_MCP_RATE_LIMIT_WINDOW_MS",
        app: :cyfr,
        key: :mcp_rate_limit_window_ms,
        type: :integer,
        default: 60_000,
        validator: window(),
        doc: "The MCP rate limit's window, in milliseconds."
      },
      %Machine{
        variable: "CYFR_API_RATE_LIMIT_MAX",
        app: :cyfr,
        key: :api_rate_limit_max,
        type: :integer,
        default: nil,
        validator: requests(),
        doc:
          "Requests per client address per window on the API bucket (execution-event stream reconnects); unset, the MCP pair's value, counted separately."
      },
      %Machine{
        variable: "CYFR_API_RATE_LIMIT_WINDOW_MS",
        app: :cyfr,
        key: :api_rate_limit_window_ms,
        type: :integer,
        default: nil,
        validator: window(),
        doc: "The API bucket's window, in milliseconds; unset, the MCP pair's."
      },
      %Machine{
        variable: "CYFR_WEBHOOK_PER_IP_RATE_LIMIT_MAX",
        app: :cyfr,
        key: :webhook_per_ip_rate_limit_max,
        type: :integer,
        default: 6_000,
        validator: requests(),
        doc:
          "Inbound webhook deliveries per client address per minute across every slug, checked before and so capping each webhook's own limit."
      }
    ]
  end

  @doc "The machine setting written under `{app, key}`."
  @spec machine(atom(), atom()) :: Machine.t()
  def machine(app, key) when is_atom(app) and is_atom(key),
    do:
      Enum.find(machine(), &(&1.app == app and &1.key == key)) ||
        raise(ArgumentError, "no machine setting is written under that application and key")

  defp requests, do: whole(1..1_000_000_000, "requests")
  defp window, do: whole(1..86_400_000, "milliseconds")

  # ---------------------------------------------------------------------------
  # Validators
  # ---------------------------------------------------------------------------

  # A whole number of `unit` in `range`, from the environment's text (read
  # by the boot's strict reader, `Prima.EnvValue`) or as an integer.
  defp whole(_first.._last//1 = range, unit) do
    bounded(range, unit, &Prima.EnvValue.whole_number(&1, "value", range, unit))
  end

  # A count of bytes, whose range reaches past what `whole/2` reads.
  defp byte_count(_first.._last//1 = range) do
    bounded(range, "bytes", &Prima.EnvValue.bytes(&1, "value", range))
  end

  defp bounded(first..last//1, unit, read) do
    form = "must be a whole number of #{unit} from #{first} to #{last}"

    fn
      value when is_integer(value) and value >= first and value <= last ->
        {:ok, value}

      text when is_binary(text) ->
        case read.(fn _name -> text end) do
          {:ok, value} when is_integer(value) -> {:ok, value}
          _blank_or_refused -> {:error, form}
        end

      _other ->
        {:error, form}
    end
  end

  defp level(value) when is_atom(value) and not is_nil(value), do: level(Atom.to_string(value))

  defp level(text) when is_binary(text) and text in @levels,
    do: {:ok, String.to_existing_atom(text)}

  defp level(_other), do: {:error, "must be a Logger level: #{Enum.join(@levels, ", ")}"}

  defp label(text) when is_binary(text) do
    trimmed = String.trim(text)

    if trimmed != "" and byte_size(trimmed) <= 255 and String.printable?(trimmed),
      do: {:ok, trimmed},
      else: {:error, "must be 1 to 255 bytes of printable text"}
  end

  defp label(_other), do: {:error, "must be 1 to 255 bytes of printable text"}

  # ---------------------------------------------------------------------------
  # The inventory
  # ---------------------------------------------------------------------------

  @doc "The entry stored under `key`."
  @spec fetch(String.t()) :: {:ok, Entry.t()} | :error
  def fetch(key) when is_binary(key) do
    case Enum.find(entries(), &(&1.key == key)) do
      nil -> :error
      entry -> {:ok, entry}
    end
  end

  @doc "Every rostered setting's variable."
  @spec variables() :: [String.t()]
  def variables, do: Enum.map(entries(), & &1.variable)

  @doc """
  The deployment variables: read before the repo opens, deciding how the
  box is reachable, or a security posture a stolen operator session must
  not change. `OTEL_EXPORTER_OTLP_ENDPOINT` is not under the prefix and is
  listed so every name the boot reads has one home.
  """
  @spec deployment() :: [String.t()]
  def deployment, do: Enum.map(@deployment, &elem(&1, 0))

  @doc "Each deployment variable with its one sentence, in name order."
  @spec deployment_docs() :: [{String.t(), String.t()}]
  def deployment_docs, do: @deployment

  @doc """
  The names a deployment's `.env` carries that no release reads: those
  `docker-compose.yml` interpolates (the containers' limits and devices)
  and the tunnel key's private half, `CYFR_LINK_KEY`.
  """
  @spec compose_only() :: [String.t()]
  def compose_only, do: Enum.map(@compose_only, &elem(&1, 0))

  @doc "Each compose-only name with its one sentence."
  @spec compose_only_docs() :: [{String.t(), String.t()}]
  def compose_only_docs, do: @compose_only

  @doc """
  The `CYFR_*` names other programs own, each with its owner; a name
  ending in `*` is a prefix. Tolerated in the process environment alone.
  """
  @spec foreign() :: [{String.t(), String.t()}]
  def foreign, do: @foreign

  @doc """
  The installed data Arca's accessor reads (`Arca.PlatformSettings.install_defaults!/1`):
  each key's default and stale policy, and the value this boot's
  environment pins it to (`pinned/0`), if any.
  """
  @spec defaults() :: Arca.PlatformSettings.installed()
  def defaults do
    pins = Map.new(pinned())

    Map.new(entries(), fn %Entry{key: key} = entry ->
      declared = %{default: entry.default, stale: entry.stale}

      case Map.fetch(pins, key) do
        {:ok, value} -> {key, Map.put(declared, :pinned, value)}
        :error -> {key, declared}
      end
    end)
  end

  @doc """
  The settings this boot's environment pinned, as `config/runtime.exs`
  recorded them: `{key, value}`, sorted by key.
  """
  @spec pinned() :: [{String.t(), term()}]
  def pinned, do: Application.get_env(:cyfr, :deployment_pinned, [])

  # ---------------------------------------------------------------------------
  # The boot
  # ---------------------------------------------------------------------------

  @doc """
  A platform or machine setting's value as `getenv` spells its variable: `{:ok, nil}` when unset
  or blank, the validated value when set, or the refusal naming the
  variable and the form it must take, never the value refused: a secret
  set in the wrong variable reaches no error and no log.
  """
  @spec read(Entry.t() | Machine.t(), getenv()) :: {:ok, term()} | {:error, String.t()}
  def read(%{variable: variable, validator: validator}, getenv)
      when is_function(getenv, 1) do
    case Prima.EnvValue.text(getenv, variable) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, text} ->
        case validator.(text) do
          {:ok, value} -> {:ok, value}
          {:error, form} -> {:error, "#{variable} #{form}."}
        end
    end
  end

  @doc """
  The `CYFR_*` names the boot must refuse: those in `file_names` (every
  name the `.env` files it sources assign) that no entry, machine setting, deployment
  variable or compose-only name declares, and those in `process_names`
  (its process environment) that none of those nor `foreign/0` declares.
  Sorted, each once.
  """
  @spec unknown([String.t()], [String.t()]) :: [String.t()]
  def unknown(file_names, process_names) when is_list(file_names) and is_list(process_names) do
    declared =
      MapSet.new(
        variables() ++ Enum.map(machine(), & &1.variable) ++ deployment() ++ compose_only()
      )

    from_files = Enum.filter(file_names, &undeclared?(&1, declared))

    from_process =
      Enum.filter(process_names, &(undeclared?(&1, declared) and not foreign?(&1)))

    Enum.sort(Enum.uniq(from_files ++ from_process))
  end

  @doc "The refusal the boot raises for `names`, as `unknown/2` answers them."
  @spec refusal([String.t(), ...]) :: String.t()
  def refusal([_ | _] = names) do
    "#{Enum.join(names, ", ")} #{if match?([_], names), do: "is", else: "are"} not a " <>
      "variable this server reads: no platform setting, machine setting, deployment " <>
      "variable or compose-only name declares it. Remove it, or use the name `.env.example` gives."
  end

  defp undeclared?(name, declared),
    do: String.starts_with?(name, "CYFR_") and not MapSet.member?(declared, name)

  defp foreign?(name) do
    Enum.any?(@foreign, fn {declared, _owner} ->
      case String.split_at(declared, -1) do
        {prefix, "*"} -> String.starts_with?(name, prefix)
        _exact -> name == declared
      end
    end)
  end
end
