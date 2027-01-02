# CYFR Architecture

This document defines subsystem ownership, trust boundaries, inter-module channels, and system-wide invariants in the present tense of CYFR's target state. A *(Not built yet)* note marks capabilities scheduled for later hardening; everything else holds as part of the core architecture. Internal details owned by a single module live once, in that module's specification under `modules/`.

> **Related:** [README.md](README.md) (overview, principles, and glossary) · [SECURITY.md](SECURITY.md) (trust, authority, and threat model) · [VERIFICATION.md](VERIFICATION.md) (proof layers, CI lanes, and speed budgets)

## 1. Purpose and principles

### 1.1 What CYFR is for

CYFR is a personal workspace for working with AI and collaborating with other people—combining an assistant, custom reagents, files, schedules, and credentials on infrastructure you control. **Models propose; CYFR decides.** Every action executes through a declared operation admitted by a single Gate. Guarded calls from a run execute only within the run's declared manifest and, where policy requires, only once their person said yes on a card. Models never see stored credentials.

### 1.2 Principles

1. **One owner per fact.** Every schema, policy, operation, table, wire format, and setting has one authoritative source. Everything else is generated from it or checked against it.
2. **One contract per operation.** An operation behaves identically across every surface: Prism, chat channels, Aqua, and reagent runs.
3. **Vertical domains own their data.** Each domain owns its own SQLite tables, migrations, prepared statements, and rules. Shared layers provide infrastructure primitives, never product schemas.
4. **Enforce invariants in the compiler wherever possible.** Ungated handlers, unfenced writes, unseated shared-thread access, and printable secrets fail compilation. Tests cover only what types cannot prove.
5. **The journal is the source of truth.** Durable state lives in ordered database rows. In-memory signals only tell readers to re-query; they never carry facts or grant authority.
6. **Rely on the OS for isolation.** One home is one process, one directory, and one keyring. Stored secrets decrypt only in a separate process under a separate OS user ID. Untrusted code runs on a separate execution island.
7. **Fail closed and fail visibly.** Missing required ports fail compilation. Invalid configuration refuses startup. Refusals and read errors are never silently rendered as empty state.
8. **Feedback speed is a design constraint.** The budgets in [VERIFICATION.md](VERIFICATION.md) bind the architecture: any boundary that makes routine product edits slow is a boundary defect.

### 1.3 Runtime, clients, and shared contracts

Alongside the Rust control plane (`cyfrd` and `cyfr-teller`), the one client (`Prism`), and the multi-home host daemon (`cyfr-hostd`), CYFR integrates several standalone components across signed, versioned wire boundaries:

- **Execution island (`apps/locus/`):** `cyfr-locus` (keeper, build and backend roles, VM manager, brain drivers), `locus-guard` (sole holder of `NET_ADMIN`), and `cyfr-runner` (Wasmtime reagent host with no network access).
- **Client (`apps/prism/`, `web/prism/`):** Prism is one TypeScript application and canvas renderer (`web/prism/app/`) run by one of two trusted hosts through the `HostBridge` seam: the Tauri 2 native host (`apps/prism/`, a Cargo workspace of its own; mobile targets are *(Not built yet)*), and the thin static browser host a home serves at its own origin (`web/prism/kernel/`). Both hosts run the same application bundle, and one application realm serves one home ([prism.md](modules/prism.md)).
- **Server-operations CLI and tunnel (`apps/codex/`):** the headless `cyfr` CLI (`up`, `down`, `update`, `backup`, `restore`, `access`, `link`), the `cyfr-link` tunnel service, and `cyfr-dial`, the app's end of that tunnel. It has no window and holds no device key.
- **Shared contracts and assets:** the immutable reagent WIT world (`wit/host.wit`, `cyfr:host@1.0.0`), the language-neutral operation catalog and wire vectors (`contracts/`), the shipped seed entries and what Aqua is told (`seed/`), and the standalone account pages (`web/account/`).
- **Compact, clear operation surface:** Each crate owns an explicit set of catalog families, kept compact and unambiguous around what users and programs actually do rather than capped by an artificial numeric operation limit ([contracts.md](modules/contracts.md) §4.6).

## 2. System shape

### 2.1 Processes

Each open home runs as an isolated `cyfrd` + `cyfr-teller` pair under dedicated OS user IDs. Untrusted code runs inside Locus, never inside `cyfrd` or `cyfr-teller`.

```text
 DEVICE            Prism: native host or browser host   external channels   chat apps
                        │ HTTPS / WSS                      │ channel token     │ webhook / outbound
 ───────────────────────┼──────────────────────────────────┼───────────────────┼──────────
 MACHINE                ▼                                  ▼                   ▼
   [cyfr-hostd]  hosting only: Host → a home's socket, TLS, wake, sleep. Reads no content
        │ Unix socket per home
   ┌────▼──────────────────────── one HOME (its own uids, cgroup and folder) ──────────┐
   │  cyfrd            gate, athanors, threads, runs, assistant, API, /sync, files      │
   │   │  Unix socket, peer uid checked                                                 │
   │  cyfr-teller      ANOTHER uid: the home keyring; decrypts, attaches, seals, masks  │
   └───┼───────────────────────────────────────────────────────────────────────────────┘
       │ signed, sealed, versioned protocols (the island network only)
   ┌───▼──────────────────────── LOCUS (container, network owned by its guard) ─────────┐
   │  cyfr-locus keeper · roles runtime, builds, backends · locus-guard (NET_ADMIN alone)│
   │  cyfr-runner per run (Wasmtime, no network) · program sessions · person VMs         │
   └─────────────────────────────────────────────────────────────────────────────────────┘
   cyfr-link   the tunnel: carries traffic, holds no home data, admits nothing by itself
 OUTSIDE        the account directory (cyfr.run by default), registries, S3, model providers
```

| Process | Language | Trust level | Holds |
|---|---|---|---|
| `cyfrd` | Rust, static | Trusted | One home's SQLite database, sessions, and Locus credential; never plaintext vault secrets |
| `cyfr-teller` | Rust, static | Trusted, minimal TCB | One home's keyring; makes no authorization decisions about people |
| `cyfr-hostd` | Go, Fair Source | Trusted infrastructure | Hostname routing and home lifecycle; the operator's key to the group's object storage, which it relays to each home without reading what passes. Never a home's keys, vault secrets, or sessions |
| `cyfr-locus`, `locus-guard` | Go | Contains untrusted code | Kept program folders only; no other user data |
| `cyfr-runner` | Rust | Untrusted once a guest loads | A single reagent run |
| `cyfr-link` | Go | Network carrier; the first `cyfr up` at a terminal turns it on | Tunnel key only |
| `cyfr-dial` | Go | Network carrier beside the app, one for each CYFR reached by its link | That link and this installation's tunnel key, in memory |
| `cyfr` CLI (`apps/codex/`) | Go | Operator's headless tool | Host access |
| Prism native host (`prism`, `apps/prism/`) *(mobile targets: Not built yet)* | Rust, thin Swift *(Kotlin: Not built yet)* | Trusted client host | `prism-host` implements state machines for each enrolled home's session, `/sync`, `system.cards`, and the system surface; `prism-net` carries their traffic; `prism-platform` brings each desktop's key store, lock watch, and prompt (§9) |
| Prism browser host (the kernel document, `web/prism/kernel/`) | TypeScript, no runtime dependency | Trusted client host | Its home's session cookie origin, `/sync`, secret sealing, the system surface |
| Prism application (`web/prism/app/`) | TypeScript | Constrained renderer, untrusted for authority | One `HostBridge` port to its host, for one home; no credential |

**One process per open home.** Self-hosted and hosted setups run the identical `cyfrd` binary. A closed home is just a directory on disk consuming zero memory. Because no API inside `cyfrd` accepts a home identifier, cross-home leaks have no surface to occur on.

### 2.2 Layers

Dependencies flow strictly downward from `cyfrd` to `prima`, with `teller` and external components decoupled behind wire contracts.

```text
        contracts/   language-neutral: catalog, WIT, vectors. No layer; every language reads it

 root   cyfrd        composition: wiring, listeners, supervision, shutdown
 L3     emissary     every external protocol: API, /sync, webhooks, OAuth, device channel, static client files, chat
 L2     aqua         →  aqua-core, canvas, opus  →  compendium   acyclic vertical domains; aqua-core depends on prima alone
        canvas       →  sanctum                          each thread's canvas; names no Aqua crate, not compendium, and not opus
        aqua-memory  →  aqua-core, opus                  Memory vertical; independent of aqua, canvas, and compendium
 L1     sanctum  →  arca                    decisions over persistence
 L0     prima        types, grammars, codecs, pure rules. No I/O

 apart  teller       depends on prima alone; its own process and user id
 apart  cyfr-runner  depends on prima alone; a process of Locus's for each run
 apart  prism-host   depends on prima alone; the native client's host crate, in apps/prism's own workspace
 apart  the rest of Locus and of Prism, the cyfr CLI, link, and hostd     share no code with the above, only contracts/
```

The workspace check ([VERIFICATION.md](VERIFICATION.md) §5) rejects any Cargo dependency edge missing from this table:

| Crate | Allowed workspace dependencies |
|---|---|
| `prima` | None |
| `arca` | `prima` |
| `sanctum` | `arca`, `prima` |
| `compendium` | `sanctum`, `arca`, `prima` |
| `opus` | `compendium`, `sanctum`, `arca`, `prima` |
| `aqua-core` | `prima` |
| `canvas` | `sanctum`, `arca`, `prima` (**never `opus`, `compendium`, `aqua-core`, `aqua`, or `aqua-memory`**) |
| `aqua` | `aqua-core`, `canvas`, `opus`, `compendium`, `sanctum`, `arca`, `prima` (**never `aqua-memory`**) |
| `aqua-memory` | `aqua-core`, `opus`, `sanctum`, `arca`, `prima` (**never `aqua`, `canvas`, or `compendium`**) |
| `emissary` | `opus`, `sanctum`, `arca`, `prima` (**never `compendium`, `canvas`, `aqua-core`, `aqua`, or `aqua-memory`**) |
| `bridges/*` | `prima` |
| `cyfrd` | All of the above |
| `teller` | `prima` |
| `cyfr-runner` (`apps/locus/runner`) | `prima` |
| `prism-host` (`apps/prism/host`, outside this workspace) | `prima`, by path, and nothing else here |
| *Never shipped:* `contracts-gen`, `workspace-check` | None |
| *Never shipped:* `cyfr-fixture` | Every crate `cyfrd` may depend on, plus their `testkit` features |

**Development-only tools.** The final two rows are workspace members so `workspace-check` recognizes them by name, not so production crates can depend on them. No shipped crate may depend on them, no release artifact or container image may include them, and the release check verifies both. `cyfr-fixture` (`crates/cyfr-fixture`) seeds home directories for real-stack proofs ([VERIFICATION.md](VERIFICATION.md) §4.7).

`emissary` invokes Compendium, Aqua, Memory, and Canvas exclusively through declared operations and streams, so it names none of those crates: it has no canvas route and no canvas code, and an edit in an Aqua crate or in Canvas never rebuilds it. Likewise, `aqua` recalls Memory during a turn via `CallTool` through `Gate::admit` on the `turn` plane (dispatched by `cyfrd`'s roster to `aqua-memory`), preserving zero Cargo dependency between `aqua` and `aqua-memory`. Because Cargo rejects cyclic or undeclared edges at compile time, layer direction is enforced by the build rather than code review.

**`aqua` → `canvas`.** The edge exists for two things: Aqua implements the `canvas::OwnThreads` port (§4.2), and `aqua.wake` takes what a person pressed on a canvas of their own thread. A turn reads and draws through the Gate like any other tool, never through that edge. Editing Aqua never rebuilds Canvas; editing Canvas rebuilds only Aqua's shell and `cyfrd` ([canvas.md](modules/canvas.md) §2).

**`cyfr-runner` → `prima`.** The runner is a member of this workspace, under its one lockfile and `deny.toml`, so it reads an assignment, opens its keys, and signs and seals its calls with the code `cyfrd` writes and checks them with. It alone may link Wasmtime's runtime and `seccompiler`. It is compiled apart from the other members (`scripts/runner.sh`): it needs `serde_json` with exact numbers, a feature Cargo would otherwise turn on for every crate of the same build. Its lints are its own: it denies unsafe code but for one block ([VERIFICATION.md](VERIFICATION.md) §5), and nothing in it may print to the control channel. Its release profile is its own too: a panic aborts, and nothing unwinds.

**`prism-host` → `prima`.** The native client's Cargo workspace (`apps/prism/`) stands apart, with its own lockfile, because Tauri's dependency tree, mobile targets, and platform code have no place in `cyfrd`'s. Its one edge into this workspace is `prism-host` on `prima`, so Sanctum and the host read one implementation of the device codecs. The edge is an entry of the workspace check's roster, which also compares that workspace's lint table and `rust-version` with this one's, and a change to `prima` runs its tests ([prism.md](modules/prism.md) §2).

### 2.3 Where a change lands

Each category of change should touch only its owning layer:

| Change | Touches | Must not touch |
|---|---|---|
| New pure turn rule | `crates/aqua-core` | `aqua`, `aqua-memory`, `canvas`, `arca`, `sanctum`, `opus`, the `cyfr` CLI |
| New thread field, crew rule, or note feature | `crates/aqua`, plus that family's file in `contracts/catalog/` if responses change | `aqua-memory`, `canvas`, `arca`, `sanctum`, `opus`, the `cyfr` CLI |
| New Memory capture, indexing, or recall feature | `crates/aqua-memory`, plus `contracts/catalog/memory.yaml` if responses change | `aqua`, `canvas`, `compendium`, `arca`, `sanctum`, `opus`, the `cyfr` CLI |
| New canvas kind, bound, or layout rule | `crates/canvas`, `contracts/catalog/canvas.yaml`, and the renderer in `web/prism/app` | `aqua-core`, `aqua-memory`, `compendium`, `emissary`, `arca`, `sanctum`, either Prism host |
| New screen or UI panel | `web/prism/app` | Any Rust crate; `web/prism/kernel` |
| New chat platform | A new crate in `crates/bridges/` | `aqua-core`, `aqua`, `aqua-memory`, `sanctum`, Emissary's gateway |
| New domain operation | Owning domain crate and its catalog family file | Other domains |
| New authority rule | `sanctum`, its catalog family file, `authority.json`, [SECURITY.md](SECURITY.md) | Downstream domains (domains never invent authority) |
| New persistence guarantee | `arca` | Domain schemas |

If a change requires editing a file in the third column, the boundary is wrong—fix the boundary rather than bypassing the check.

## 3. Modules

Each module has an authoritative specification under `modules/`:

- **[Contracts](modules/contracts.md)** — Language-neutral spine: operation and stream catalog, WIT world, and wire vectors. Drives code generation for Rust types and dispatch, both Prism hosts and the application, and the conformance suite.
- **[Prima](modules/prima.md)** — Pure shared types and rules: IDs, `Actor`, `Refusal`, `Secret<T>`, canonical JSON, network/destination policies, signing domains, and wire codecs. Zero I/O.
- **[Arca](modules/arca.md)** — Persistence toolkit: lease and fence, single-writer SQLite engine, scoped transactions (`AthanorTx`, `SharedTx`), outbox and signals, immutable blobs, storage reserve, and migrations. Owns infrastructure tables and no product table.
- **[Sanctum](modules/sanctum.md)** — Authority and policy engine: identity, sessions, athanors, shared threads and seats, standings, vault metadata, shares, every card, paired channels, the Gate, and decision records.
- **[Teller](modules/teller.md)** — Isolated credential-custody process (`cyfr-teller`); the sole process permitted to decrypt stored credentials.
- **[Compendium](modules/compendium.md)** — Package owner: entries, which are reagents, tinctures, and scrolls, with their manifests, versions and activation, sources, build orders, and the OCI registry.
- **[Opus](modules/opus.md)** — Execution owner: runs, attempts, budgets, schedules, webhooks, feeds, external tool servers, programs, files and file offers, and the Locus client wires.
- **[Canvas](modules/canvas.md)** — Owner of what a thread draws on (`crates/canvas`): the scene document of every own and shared thread, the closed catalog of node kinds with its bounds and layout, revisions, conflicts, undo, the change and presence streams, inspected assets, what people did with a canvas's controls, and what a person pointed at.
- **[Aqua](modules/aqua.md)** — Personal assistant vertical split across three independent crates: pure `state + event -> decision` core (`crates/aqua-core`), execution shell and thread/crew store (`crates/aqua`), and Memory capture, publication, and recall (`crates/aqua-memory`).
- **[Emissary](modules/emissary.md)** — External protocol layer: HTTP API, `/sync`, webhooks, the OAuth return, the browser host's static files, device channel, link control, and chat gateway.
- **[Locus](modules/locus.md)** — The untrusted execution island (`apps/locus`): the keeper, its roles for runs, builds, and programs, the runner, and the egress guard.
- **[cyfr-host](modules/cyfr-host.md)** — Composition root (`crates/cyfrd`): home description, startup/shutdown lifecycle, dependency wiring, listeners, supervision, and `cyfrd admin`.
- **[Enterprise](modules/enterprise.md)** — Multi-home host daemon (`cyfr-hostd`): hostname routing, home wake/eviction, operator CLI, replication, transfer, and placement.
- **[Prism](modules/prism.md)** — The one client: the Tauri 2 native host (`apps/prism/`), the browser host (`web/prism/kernel/`), and the application and canvas renderer both run (`web/prism/app/`).

## 4. How modules talk

### 4.1 Channels

All inter-module and inter-process communication uses one of these defined channels:

| Between | Channel |
|---|---|
| Higher crate → lower crate | Direct Rust call into a public facade, passing the caller's witness first |
| Lower crate → higher crate | Port trait declared in the lower crate, implemented above, and passed at construction (§4.2) |
| Two owners in one commit | Single Arca transaction opened by the higher owner and joined by the lower owner (§4.4) |
| Post-commit durable reaction | Outbox record delivered at least once to each declared consumer (§4.3) |
| External surface acting | Declared operation routed through the Gate, or a listed `AdmissionEntry` (§5.3) |
| External surface reading live | Declared stream opened through the Gate under a revocable grant |
| `cyfrd` ↔ `cyfr-teller` | `cyfr-teller/v1` over Unix socket ([teller.md](modules/teller.md) §3.1) |
| `cyfrd` ↔ Locus | One TLS 1.3 stream the home dials, pinned to its Locus's key and opened under the home's own credential, which carries both ends' calls; the home listens for nothing from Locus. Builds and program sessions are asked over TLS, each role by a certificate the Locus made for it, each request signed for the home that asks, under a key each role has of that home ([opus.md](modules/opus.md) §4.11) |
| `cyfrd` ↔ `cyfr-hostd` | HTTP over the home's Unix socket plus the compact home-control protocol ([cyfr-host.md](modules/cyfr-host.md) §3.2–§3.4) |
| `cyfrd` ↔ `cyfr-link` | `cyfr-link-control/v1` over the tunnel Unix socket |
| Prism native host ↔ `cyfr-dial` | One line each way, then HTTP/2, over its standard input and output alone (`apps/codex/internal/dial/carry.go`) |
| Prism trusted host ↔ application | `HostBridge`: one `MessagePort` in the browser host, one command and one channel in the native host, the same messages on both, pinned by `host_bridge.json` ([prism.md](modules/prism.md) §3.1) |
| Prism native host ↔ its system document | The system port, pinned by `system_port.json` ([prism.md](modules/prism.md) §3.2) |

### 4.2 The ports

Every upward dependency is inverted through an explicit trait port:

| Upward need | Declared by | Adapter and owner | Built over |
|---|---|---|---|
| Storage quota per person (athanor or shared thread) | `arca::Quota` | `sanctum::Foundation::quota` | Store |
| Outbox consumer declarations and cursors | `arca::ConsumerSpec` | Constant in each consuming domain | Stateless |
| Entry facts needed by the Gate (which version of an entry is in use, and whose tool it is) | `sanctum::EntryFacts` | `compendium::ports::Facts` | Stateless (uses caller's transaction) |
| External tool-server schemas during admission | `sanctum::ToolProxy` | `opus::ports::ToolTable` | Stateless (uses caller's transaction) |
| What a change to a person's definition adds, for its confirmation | `sanctum::Definitions` | `opus::ports::DefinitionTable` | Stateless (uses caller's transaction) |
| Live run/turn execution-fence verification, with a turn's `read_scopes` and the place it may act in (`place`) | `sanctum::ExecutionFences` | `cyfrd::OwnersFences` over the `ports::Fences` of `opus`, `compendium`, and `aqua` | Stateless (uses caller's `AthanorRead` inside the transaction) |
| Dispatching an admitted call or stream by name | `sanctum::Handlers` (and stream subscription) | `cyfrd` dispatch mailbox | Bounded channel |
| Keeping, outside the home's file, how far the home has come | `sanctum::Witness` | `cyfrd`, over Teller or whoever hosts the home | Teller's socket or the host's |
| Looking up where a host may be dialed | `sanctum::Addresses` | `cyfrd` | The machine's lookup under Prima's address policy |
| Fetching account-directory log bytes and an account's name | `sanctum::DirectoryTransport` | `cyfrd` | Pinned HTTP client |
| Sending an outbound HTTP request that carries no credential, to a registry or an external tool server | `sanctum::OutwardHttp` | `cyfrd` | Pinned HTTP client under Prima's address policy |
| Whether a person has this thread of their own, and whether it is archived | `canvas::OwnThreads` | `aqua::ports::Threads` | Stateless (uses caller's `AthanorRead`) |
| Reading one person's file as it stands when bringing a canvas asset | `canvas::Files` | `cyfrd` adapter over `opus::Files::at` | Stateless (uses caller's `AthanorRead`) |
| Dialing the home's Locus | `opus::ports::LocusDial` | `cyfrd` | TLS client |
| Getting a place on a node that runs virtual machines | `opus::ports::LocusPlaces` | `cyfrd` | The socket of whoever hosts the home |
| Whether anything still waits for how a run ended | `opus::ports::RunReaders` | `aqua::ports::Readers` | Stateless (uses caller's `AthanorRead`) |
| Opening a chat socket at an address its platform made for it alone | `emissary::Dials` | `cyfrd` | TLS client under Prima's address policy |
| Executing a build order on Locus | `compendium::BuildRunner` | `opus::ports::BuildClient` | Locus client |
| Reading committed Aqua messages and turns for Memory capture | `aqua_memory::CaptureSource` | `cyfrd::CaptureBridge` forwarding to `aqua::ports::Capture` | Stateless (uses caller's `WriteTx<'x>` and `CaptureScope<'_, 'x>`, preserving zero Cargo dependency between `aqua` and `aqua-memory`) |
| Speaking a chat platform protocol | `prima::chat::ChatBridge` | Each crate under `crates/bridges/` | Attach orders via Sanctum |
| Spawning supervised background tasks | `prima::task::Tasks` | `cyfrd`'s `Scope` | Tokio runtimes |

**Adapters are thin and stateless with respect to higher domains.** Each adapter holds only a store handle, a client, or nothing—never a reference to the higher domain itself. As a result, every adapter exists before any domain is constructed, keeping startup strictly linear:

```text
 store ─► Foundation (Sanctum's first stage: quota, restore)
   ─► clients: teller, Locus, pinned HTTP
   ─► every adapter above
   ─► Sanctum ─► Compendium ─► Opus ─► Canvas ─► {Aqua, AquaMemory} ─► roster (every handler) ─► Emissary
```

Port rules:

- **Ports are required constructor arguments.** Missing a required port fails compilation; there are no setters, globals, runtime registrations, or silent defaults.
- **Deferred dispatch via `Handlers`.** Because one operation can invoke another by name, `Handlers` wraps the sending half of a bounded mailbox constructed up front. The roster—built last with all handlers and the receiving half—spawns a task per incoming call so nested operations never deadlock on a full queue. Nothing sends before the Gate opens: execution starts after boot, while channel wiring is fixed at construction.
- **Data-reading ports take a transaction-branded witness, never a bare ID.** `EntryFacts`, `ToolProxy`, `Definitions`, `CaptureSource`, and `OwnThreads` are synchronous, execute inside the caller's transaction, and hold no store handle of their own. Access scope comes solely from Sanctum's witness minted in that same transaction; a bare `PersonId` authorizes nothing:

  ```rust
  pub trait CaptureSource: Send + Sync {
      fn message<'x>(&self, tx: &WriteTx<'x>, scope: CaptureScope<'_, 'x>, id: MessageId) -> Result<Option<CapturedMessage>, Refusal>;
  }
  ```

  Sharing the invariant lifetime `'x` ensures that a grant from another transaction fails compilation.
- **Async ports are object-safe.** Async trait methods used behind `dyn` return `prima::task::BoxFuture` rather than `async fn`.

### 4.3 Events

CYFR separates durable side effects, live wake-ups, atomic revocations, and ephemeral streams:

- **Durable reactions use the outbox.** Records commit atomically with the state change that produced them. Each consumer tracks its cursor in its own table and advances it inside the transaction performing the reaction, guaranteeing effectively-once execution. A record that nobody consumes, and a consumer of one that nobody emits, fail a test of the program's ([arca.md](modules/arca.md) §4.4).
- **Reader notifications use in-memory signals.** A signal indicates only that a table's head sequence advanced. Dropping a signal adds latency, never data loss.
- **Atomic cancellations happen in-transaction.** State that must end atomically with its cause is updated inside the same transaction via a direct call to the lower owner (§4.4).
- **Ephemeral streams stay off the journal.** LLM token deltas and terminal bytes ride bounded delta/byte lanes over `/sync` and may coalesce or drop under backpressure. Only the completed output is persisted as a row.

The authoritative registry of every outbox record, producer, consumer, and signal lives in [arca.md](modules/arca.md) §4.4.

### 4.4 Transactions across owners

When two domains must commit atomically, the higher owner opens one Arca transaction and passes `&WriteTx` into an exported function on the lower owner. The lower function touches only its own tables, performs no network I/O, and publishes nothing externally. Cross-process calls (Teller or Locus) never execute inside an open transaction: they run either before the transaction (with results verified inside it) or after it (driven by an outbox record).

### 4.5 Errors and words

Domain failures use `prima::Refusal { class, reason, message }` drawn from a closed set of error classes, projected onto `types.error` in `wit/host.wit` for guests. Programmer errors panic the failing task; repeated panics terminate `cyfrd` (§7). Internal refusals (`internal`) never expose raw debug formatting of values.

### 4.6 Adding a capability

To add a new operation: declare it in its family's catalog file under `contracts/catalog/`, implement the handler and any tables in the owning crate, regenerate fragments via `contracts-gen`, and add a pure rule test. If the capability introduces a new kind of authority, define it first in Sanctum and [SECURITY.md](SECURITY.md).

## 5. Tenancy, authority, and isolation

The user decides; Sanctum validates, records, and checks; and the component releasing data or executing an effect enforces the admitted decision. Full security rules live in [SECURITY.md](SECURITY.md); this section defines the structural model.

### 5.1 One person, one athanor, one Aqua

```text
Home               one installation, one directory, one keyring
 ├ Person          an account admitted here, by its identifier; some are administrators
 │   └ Athanor     exactly one, theirs permanently: threads, entries, vault, files, schedules, Memory, Aqua
 │       ├ Standing    what acts for them when they are away: channel, schedule, webhook, feed
 │       └ Share       one thing of theirs others may use: an owner, an audience, caps
 └ Shared thread   a place people talk and work in: a pair, or a group
     └ Seat        (thread, person). Every seat is equal
```

- **The athanor is the sole personal tenancy boundary.** Created with the person, it belongs solely to them permanently. No operation takes an athanor ID as an argument—it is derived exclusively from the caller. Administrators can archive and erase an athanor unread, never inspect it.
- **Every caller resolves to exactly one person**—either directly or as the owner of a channel, schedule, webhook, feed, run, or turn. Accountability always has a single answer.
- **Opaque denial for outsiders.** Outsiders receive `not_found` for anything inside an athanor or shared thread they do not belong to, indistinguishable from a missing resource.
- **No group principals.** Why this rule is non-negotiable is detailed in §5.9.

### 5.2 Shared threads

Shared threads are the collaboration unit in CYFR. Beyond chat messages, every shared thread holds copied files, tiles, and its own **canvas**: one persistent document of addressable nodes that every seated person, and each person's Aqua, reads, points at, and changes through the same operations ([canvas.md](modules/canvas.md)).

- **A place, not an actor.** A shared thread has no athanor, vault, schedule, run, or assistant of its own. Every action inside it is performed by a seated person or that person's personal Aqua.
- **Equal seats.** Any seated member can rename the thread or draw on its canvas. In a group each can add or remove members; a pair stays the two of them. Whoever is added reads everything in the thread, also what was said before they came. No member owns the thread or its canvas, and one member leaving a group does not close it for the remaining members. A pair closes for both when the home removes one of them.
- **In-transaction seat verification.** Every read, write, canvas act, presence message, and asset piece verifies live membership inside the same snapshot or transaction via `SeatCheck`. Administrators have no bypass.
- **Personal Aqua acting on a seat.** A person's Aqua reads seated threads, speaks aloud, posts tiles, and draws on the canvas strictly under that person's live seat, standing, vault, shares, and consent cards—prompting only that person. A turn acts in its own thread or in the one shared thread it was asked beside, and nowhere else its person sits: Sanctum reads that place under the turn's live fence, in the transaction that reads the rows.
- **A press starts nobody's Aqua.** Using a canvas control in a shared thread records an attributed act on its node and wakes no assistant; a person who wants their Aqua to act on it asks it beside the thread. In a person's own thread a press reaches their own Aqua.
- **Immutable shared copies.** Work executes inside personal athanors and publishes results into the thread. Once placed in a shared thread, a copy belongs to the thread: it cannot be retroactively retracted and remains readable independently of the author's athanor.

| Shared-thread component | Owner |
|---|---|
| Existence, title, and seat membership | `sanctum` |
| Messages, tiles, and attachments | `aqua` |
| The canvas: document, assets, acts, and presence | `canvas` |

### 5.3 One gate, one place that asks

Every caller invokes the same catalog operations through one Gate across three execution planes:

| Plane | Caller | Bounded by |
|---|---|---|
| `external` | User session, device, or paired/external chat channel | Person's standing plus the channel's Aqua-only ceiling |
| `run` | Active reagent attempt | Attempt fence, declared manifest, and what its person allowed |
| `turn` | Active Aqua turn step | Turn fence, person's rights, declarative `turn_card` (`none \| scoped \| once_only`), and the soul's tool list (an offer, never a grant) |

The Gate returns `Admitted<Op>`, the sole capability accepted by handlers. Inside its write transaction, the handler converts `Admitted<Op>` into an `AthanorTx` (or a `SeatCheck` for a shared thread), re-verifying live standing at commit time.

**Pre-gate admission (`AdmissionEntry`).** Every HTTP/WebSocket route must either declare an entry from the closed `AdmissionEntry` enum below or be one of the two operation doors (`POST /api/v2/call/<name>`, `GET /sync`), with `contracts/admission.json` as the machine-checked single source of truth. Any undeclared route fails compilation. An operation the catalog gives `door: http`, as `canvas.asset`, is served by the HTTP door alone and refused on `/sync`.

| Entry | Routes | Decided by | Origin rule |
|---|---|---|---|
| `ShellAssets` | `GET /`, `/login`, `/setup`, `/invite`, `/_k/<hash>.js`, `/_app/<hash>/*` | Public static bytes identical for all clients; first four serve the single kernel document (setup/invite codes stay in URL fragments, never sent in HTTP requests) | — |
| `SignIn` | `POST /auth/sign-in` | Account key signature over this home's challenge | Browser |
| `Setup` | `POST /auth/setup` | Home's one-use setup token, posted by the kernel from `/setup#…` | Browser |
| `Invite` | `POST /auth/invite` | One-use invitation code from `/invite#…` | Browser |
| `HomeProof` | `GET /auth/whose` | Nothing: it lets nobody in. Whoever asks is shown which home this is, by a signature over what they drew and how they came | — |
| `DeviceUnlock` | `POST /auth/device/complete` | One-use ticket that `session.unlock` issued over the device channel, posted by the native host itself | Browser |
| `DeviceChannel` | `GET /device/websocket` | Per-connection proof of the device's key, under the certificate it has or for a new one. On a device's first connection its hello carries its public key, its `holder_kind`, and any setup token or invitation code; the device signs the home's challenge, waits for its person's passkey to let it in, and admission issues its first certificate, under which the same connection continues | Machine |
| `OAuthCallback` | `GET` / `POST /auth/oauth/callback` | `GET` serves the kernel document, static and reading no cookie; `POST` submits the one-use `state` and `code` of one pending grant, accepted only under the session that asked for it | `GET`: — · `POST`: browser |
| `WebhookSignature` | `POST /hooks/<slug>` | Shared-secret signature over the raw body, verified by Teller | Machine |
| `ChatSignature` | `GET` / `POST /chat/<platform>/<channel_id>`, plus polled bridge messages | Platform signature, verify-token challenge handshake (`GET`), or authenticated outbound bridge connection | Machine |
| `ChannelPairing` | *(no dedicated route)* Verified chat message from an unpaired sender | One-use pairing code; all other messages receive a single fixed response | — |
| `LinkAdmit` | `GET /link/control` and tunneled requests (tunnel listener only) | Link secret, followed by each peer's own authentication | Machine |
| `Health` | `GET /api/health`, `/api/health/ready` | Process liveness/readiness only | — |
| `Telemetry` | `GET /api/health/metrics` (loopback listener only) | Listener binding; counts and timings only, no identifiers | — |

**Non-HTTP admin socket.** `cyfrd`'s admin socket is a local Unix socket inside the home's runtime directory restricted to the home's OS user. It answers three fixed queries (`roster`, `dump`, `link-text`), does two things about an outbox record that a consumer gave up on, by its number (`retry`, `dismiss`), and two about the link, which let nobody in (`expect`, `link-moves`), for `cyfrd admin` without HTTP, the Gate, or an `AdmissionEntry` ([cyfr-host.md](modules/cyfr-host.md) §3.1).

*Browser* and *machine* `Origin` rules are defined in [SECURITY.md](SECURITY.md) §8.1. The two operation doors enforce the rule matching whichever credential is presented. Emissary's route table ([emissary.md](modules/emissary.md) §3.2) and `prima::AdmissionEntry` bind directly to `contracts/admission.json`, and a test holds both to it. This table says the same for a reader, and no check reads it.

**Cards.** Whenever an action needs its person's yes, `sanctum::cards`—and nothing else—raises a card:

| Card | Raised by | Purpose |
|---|---|---|
| `Line`, `Ask` | Opus, Aqua, and Compendium; Canvas, for an `aloud` line | Guarded call not covered by a standing answer, a turn's write that would reach a wider audience, or an explicit reagent `ask` |
| `FreshConfirmation` | The Gate | High-impact change requiring a signature by a passkey of its person's, or by a device of theirs that is let in ([SECURITY.md](SECURITY.md) §6.2) |
| `News` | Declared restore, or a device let in | What happened, told solely to the affected person |

These four kinds are the whole set. Every card is persisted as a database row, streamed via `system.cards`, settled via one operation (`system.settle`), and validated against a single surface-verdict table. Prism's two hosts and chat channels only render cards and relay answers—none decides which verdicts are legal. A host's own pages for entering a secret or picking share recipients are ordinary calls submitted through the Gate (which raises a `FreshConfirmation` if required). Nothing a canvas draws is a card: pressing anything on one makes a `canvas.act`, which settles nothing.

### 5.4 Shares

A share is a single owner's explicit grant of one credential of their vault to a named person, a shared thread's seated members, or everyone on the home, bounded by explicit caps. Shared credentials are strictly attach-only and never disclosed to code. Revoking the owner's standing ends all of their shares, and taking their seat in a thread away ends those with that thread. Shares are the sole mechanism for cross-athanor usage; sending a file uses an explicit file-offer snapshot instead.

### 5.5 Speaking where others can read

Every run and turn accumulates `read_scopes`: the scope it started in and every scope it has read since. A run and a turn start with their person's athanor. A run that a turn or another run asks for starts with all that one has read as well, and a turn asked beside a shared thread with that thread and all that was drawn on by what was last said there. Before writing into a shared thread, a pure function checks whether all currently seated members could have read every scope in `read_scopes`. If not, an `aloud` line prompts the acting person with the exact proposed text and source names. A turn's canvas batch follows the same rule through `canvas.apply`: its card shows everything the batch would put in front of others, and a batch too long to show whole is refused as `disclosure_too_long`, never summarized ([canvas.md](modules/canvas.md) §4.6). Persisted content carries its `source_scopes` forward—a note created from one thread still tags that source when loaded into a later turn.

### 5.6 Credentials

Stored credentials are HPKE-sealed by Prism's trusted host—the browser kernel or the native host, byte for byte alike—directly to Teller's intake key, persisted by `cyfrd` as opaque ciphertext, and decrypted only inside `cyfr-teller` to attach to pinned requests matching the sealed destination, in the one place of a request it was sealed to go in. A secret that its person allowed a run to be shown is sealed by Teller to a key that run's own runner drew and its Locus signed for: `cyfrd` carries it, and can neither open it nor put a key of its own in that place. A key a coding program asks its provider with attaches through Teller's `send` too: the program's driver passes on what it asks, and the key never enters the program's sandbox ([opus.md](modules/opus.md) §4.10). Exact guarantees and limits are specified in [SECURITY.md](SECURITY.md) §5.

### 5.7 Untrusted code

Untrusted code never runs inside `cyfrd` or `cyfr-teller`—neither process embeds a WASM runtime, template engine, or plugin loader. All untrusted execution runs inside Locus, isolated in namespaces, seccomp filters, `locus-guard` egress rules that hold a program or build with named hosts to those hosts by TLS SNI, splicing without terminating TLS, and, where the Locus has what they need ([SECURITY.md](SECURITY.md) §1.3), per-person Firecracker VMs that give idle memory back through a balloon and sleep where the machine has an encrypted volume for them. On a hosting group `cyfr-hostd` finds a home a KVM node with room ([enterprise.md](modules/enterprise.md) §4.9). An athanor's programs then run on the node that has its disk or on none, and one that waited goes on only in a VM that its Locus signs is the same ([opus.md](modules/opus.md) §4.16).

**Many homes, one Locus, a credential each.** A self-hosted machine has one home and its Locus; a hosting node has one Locus for all its homes. Locus knows each home by a file of that home's, `homes/<home id>.json`, which whoever makes the home writes, and a home knows its Locus by the public key in `public/locus.json`, which the Locus alone writes. The home dials; Locus never opens a connection to a home, and its egress guard refuses every address of `cyfrd`'s.

Everything in Locus belongs to one home by the credential it was asked for with, never by what a message says. Each role is given one key made from a home's secret, and none of another role's. A run, a build, a program session, a kept disk, a UID, and a VM are of one `(home, person)`, and what one home asks for lists, ends, and counts its own alone. Removing the file, or writing another secret in it, ends everything the home runs there within 5 seconds, its programs, builds, and VMs among it, and nothing of any other home's; a file that cannot be read for 15 seconds is as good as gone ([locus.md](modules/locus.md), [opus.md](modules/opus.md) §4.11, [enterprise.md](modules/enterprise.md) §4.6).

### 5.8 Separate meanings

How much may be held at once and how deep calls may nest are types of their own in Prima with no conversion between them, and each says what zero means. What a manifest's limits may ask for is held to the platform's ceiling where the manifest is read, and what a run's tree may spend is counted where it spends it. Security bounds are never exposed as capacity knobs.

### 5.9 One person answers for every act

This invariant is settled and changeable only by the user.

**Every act in CYFR has one accountable person.** When a credential is used, one person owns it. When an assistant asks for permission, one person answers. When instructions conflict, the assistant obeys its owner. When someone leaves a home, the exact scope of their authority is unambiguous. Group-owned assistants or shared vaults eliminate single accountability, requiring role hierarchies and chains of sign-offs that make assistant behavior unpredictable.

Accordingly, every athanor belongs to one person, every person has one Aqua, and nothing else in a home owns credentials, runs code, or answers cards.

**Collaboration patterns without group ownership:**

| Goal | Mechanism |
|---|---|
| Shared workspace | Shared thread with its canvas |
| Shared tool or dashboard | Controls, tables, charts, and scenes on the thread's canvas |
| Shared API credential | Attach-only vault share to the thread's members, with caps and no disclosure |
| Recurring team automation | One member's schedule whose Aqua posts to the thread under that member's seat |
| Membership, limits, and billing | Home-level door, invitations, administrators, caps, and content-free usage totals |
| External collaborators | Hub: an ordinary home kept online |

**Explicit trade-off:** Schedules, automations, and shared credentials owned by a departing member stop when they leave, and another member sets up replacements. This is deliberate: the alternative is autonomous execution with no accountable owner.

## 6. Ownership, state, and reliability

### 6.1 Three numbers that keep the past out

CYFR uses three monotonic counters to prevent split-brain writes, stale callbacks, and replayed authority:

| Counter | Identifies | Incremented when | Verified by |
|---|---|---|---|
| **Lease generation** | One process opening of a home | Every home open | Arca on every write; Teller on every job; CYFR on every host call |
| **Attempt generation** | One execution attempt of a run | Every new attempt | Opus inside the transaction applying a host call's effect |
| **Authority revision** | Cumulative revocations | Every commit removing authority | In-home transactions reading the row; externally via the rollback witness |

The lease row also stores an **activation** (unique ID for the current opening) and a **fence** (an internal write token never transmitted externally).

A stale process cannot admit work, dispense credentials, emit results, or overwrite a successor's state. Because every write transaction checks the lease first, a paused process waking late fails its next write, and Teller rejects its older generation.

**Late host calls.** A stream to Locus is of one opening: a later generation's hello ends everything the earlier one runs before it is welcomed, an earlier generation's is refused, and 15 seconds of silence, the length of the home's lease, end what a home runs. Opus also verifies member identity and attempt generation inside every transaction applying a host call's effect. Full mechanics live in [arca.md](modules/arca.md) §4.1.

### 6.2 One writer

Each home uses one SQLite database file served by one dedicated writer thread. Lease renewal comes before everything that waits. Three priority lanes follow: **control** (revocation, shutdown), **normal**, and **audit**. Every write closure runs to completion under a bounded deadline, so lease renewal waits for what is running and for no queue. There is no secondary database engine and no client-server SQL database.

### 6.3 Publication

Published blobs and documents are staged immutably, then committed only while both the writer's lease and the revision it read still hold. Revisions, generations, and fences are separate types and never compared across domains.

### 6.4 Runs, turns, and uncertain effects

Runs and turns are persisted state machines. A pure step function computes the next decision; a driver commits the state transition before executing any external effect. After a crash, any in-flight effect not explicitly marked replay-safe transitions to **`uncertain`**—reported to the user, never silently retried. Ending a run settles all child runs; ending a turn terminates all runs it spawned; every exit releases its resource holds.

### 6.5 Revocation

Any transaction removing authority increments that row's revision, but for the administrator's role: that a person administers the home, or does no more, raises none and ends nothing of their own, and each transaction of a call for what is the home's own reads it anew. New admissions observe the change immediately at commit. Open streams and sockets hold a grant listing their watched revisions and end on their cancellation signal: a session-backed `/sync` socket also closes at session expiry, a device channel (`/device/websocket`) closes on revocation signal or device-certificate expiry, and a sessionless external-channel `/sync` socket has no expiry timer and relies on its cancellation signal alone; a periodic 5 s revocation sweep is *(Not built yet)* ([SECURITY.md](SECURITY.md) §14).

### 6.6 The storage reserve

Every home reserves preallocated disk headroom. Below the low-water mark, the Gate admits only reads, authority-revoking operations (cards are judged by their verdict), and deletions that give room back, which leave half of the headroom to the revoking ones. Lease renewals, shutdown writes, and declared restores are never blocked. Reserve state is evaluated at startup and maintained in memory so entering the depleted latch requires no disk write.

### 6.7 Schema

Each domain ships ordered SQL migrations. Arca executes pending migrations under the lease in dependency order before opening the Gate. Databases stamped with an unknown future release fail closed at open time. Shipped migrations are immutable.

### 6.8 Backup and restore

- **Full home snapshots.** Update, backup, and restore run through `cyfr` CLI commands. Snapshots include the entire home directory: SQLite database, blobs, Teller's keyring, and kept program folders from Locus's volume, and the stack's own configuration files with their permissions. Snapshots carry full home sensitivity, and their folder is private to the operator.
- **What is put back is what was checked.** A restore works from a private copy of the snapshot, made and checked whole before anything stops. The stack's folder ends with exactly the snapshot's configuration; a refused restore undoes what it changed there, and leaves what somebody saved meanwhile. Until it is declared, a record of its own bars every start, whoever saves `.env`. The compose file of a release before that record reads the bar from `.env`, where the restore keeps it too: once somebody saves over that line, `cyfr` alone holds such a snapshot back, not `docker compose`.
- **Declared restores revoke autonomous authority.** On startup, a declared restore consumes its marker under the lease before the Gate opens and executes one atomic transaction that ends all sessions, device certificates, and shares; suspends all standings (including paired channels) and vault entries; drops all standing answers; and creates a personal `News` for each person who has something to review ([sanctum.md](modules/sanctum.md) §4.13). If that transaction fails, the home refuses to open. Restored authority never re-enables itself.
- **Membership stays at snapshot state.** Restores preserve the snapshot's people, shared threads, and seats. Anyone removed after the snapshot was taken can sign in again until re-removed by an administrator, since nothing outside the snapshot records removals ([sanctum.md](modules/sanctum.md) §4.13).
- **Undeclared rollback detection.** Teller tracks the highest lease generation it has served, rejecting any database older than the previous opening. The home's rollback witness—Teller, or `cyfr-hostd` over `witness.sock` for a home it hosts—records every opening and every acknowledged authority-reducing commit, and a file behind either is refused; its coverage and acknowledgment boundary are tabulated in [arca.md](modules/arca.md) §4.8–§4.9.
- **Replication.** A hosted home can be kept in object storage as well: it is claimed there by a conditional write before it opens, ships each commit within about a second, and stops when nothing is acknowledged for 15 seconds ([arca.md](modules/arca.md) §4.10). A home moves to another node by the same claim, handed over by its owner, and a node that stands by can take it over once that claim has stood unchanged for 20 seconds, by an operator's word; automatic promotion is *(Not built yet)* ([enterprise.md](modules/enterprise.md) §4.8).

### 6.9 Configuration

Each home boots from a single description file written by `cyfr` or `cyfr-hostd` specifying its directory, listeners, addresses, Teller socket, and Locus endpoint. Unknown or contradictory settings refuse startup. Home-level policies live in Sanctum's administrator settings tables. Security-sensitive settings never fall back to silent defaults.

## 7. Running inside `cyfrd`

Because Tokio shares one address space across tasks, five rules enforced via lints and constructors prevent concurrency bugs ([cyfr-host.md](modules/cyfr-host.md) §4.3):

1. **No bare `tokio::spawn`.** Every task spawns through a `Scope` with a name, restart policy, and ordered shutdown.
2. **Never execute side effects inside a request future.** Dropping an HTTP future cancels it at any `.await`. Requests await an owned background task so client disconnects cancel only the wait, not the effect.
3. **Never hold locks across `.await`.** Shared state uses immutable swapped snapshots or single-task ownership.
4. **Dedicated control runtime.** Lease renewal, the stall watchdog, signals, and shutdown run on a reserved single-threaded runtime isolated from ordinary request load; a periodic revocation sweep is *(Not built yet)*.
5. **Fail fast rather than limp.** A lost lease, exhausted restart budget, or control-loop stall past the lease margin terminates the process immediately so the supervisor can start a clean replacement.

## 8. The screen and the other surfaces

### 8.1 Trusted host and constrained application

Prism is one TypeScript application and canvas renderer, run by one of two trusted hosts ([prism.md](modules/prism.md)). Client isolation has two layers:

| Layer | Implementation | Holds | Cannot do |
|---|---|---|---|
| **Trusted host** | The native Rust host (`apps/prism/`), or the browser's kernel document (`web/prism/kernel/`) | The credential (a session; natively also the device key), the `/sync` socket, secret sealing, asset reads, the system surface | Parse a canvas document, decode an asset, or run anything a thread carries |
| **Application** | `web/prism/app/`: threads, the canvas renderer, settings | One `HostBridge` port to its host | Read a session, certificate, device key, or typed secret; open a socket; draw over, script, or send input to the system surface; settle a card; call a `kernel_only` operation |

- **The system surface is the host's.** Every card, every host page (entering a secret, pairing a chat, choosing a share's audience, security, homes, sign-in), and every host question shows in a container the application cannot reach: the browser's top-layer dialog, a second modal window on a desktop, or a full-screen host view on a handheld *(Not built yet — mobile builds are refused at compile time)*. Card copy is Sanctum's stored record, verbatim, under the host's own line naming the home that asks.
- **The canvas is data.** What a thread shows is its canvas document ([canvas.md](modules/canvas.md)), drawn by the application. No node runs code, loads an address, compiles a shader, or takes a secret, and CYFR runs no page that an entry ships.
- **One realm, one home.** An application realm serves exactly one home on every host, as a browser page serves its origin. `prism-host` tracks per-home state and `apps/prism/shell` shows one home at a time in a non-persistent `main` WebView, waiting for window destruction (`WindowEvent::Destroyed`) before raising the generation and creating the next window; `tests/prism-app-proof` finds nothing of the one before in the next. Independent verification that the underlying web-content process has terminated, and mobile restart, are *(Not built yet)*.
- **One catalog or nothing.** Every `ready` carries the home's catalog digest and release. A host sends nothing to a home whose digest differs from its own.
- **A home supplies no code to a native client.** The native package embeds the application bundle and the system document in its signed binary *(the packages for handhelds: Not built yet)*. For browsers, `cyfrd` reads the static assets and checks the kernel script and application hashes before serving them.

Prism speaks only the home's declared contracts: `/sync`, `POST /api/v2/call/<name>`, `/device/websocket`, the `/auth/*` admissions of §5.3, and `system.cards`.

### 8.2 One API

Every external client—Prism (native or browser), first-party chat bridges, and third-party external channel bridges—invokes the exact same catalog operations and streams over HTTP and `/sync`. Surfaces differ only in authentication method and authority ceiling, never in handler behavior. Headless server operations (`up`, `down`, `update`, `backup`, `restore`, `access`, `link`) stay in the `cyfr` CLI (`apps/codex/`) rather than duplicating resource APIs.

### 8.3 Chat channels

A paired or external chat channel is a user's private 1:1 chat with their own Aqua over an external messaging platform or custom bridge, tracked as a personal standing (`channel.pair` for first-party bridges or `channel.create` for external channel tokens). Messages sent there target the user's athanor; any action their Aqua takes in a shared thread executes under their live seat just as if requested from Prism. Channels can reach only the Aqua chat surface and relay `deny` (plus `allow_once` on eligible non-secret, non-`once_only` lines if explicitly enabled by the user). Standing answers, a yes to a `once_only` line, secret entry/disclosure, and fresh confirmations never occur in chat—the bridge sends a link to Prism, whose system surface can.

## 9. Homes, people, and devices

- **Homes and hubs.** A home governs its local athanors and shared threads via one open `cyfrd` instance. A hub is simply an always-on home admitting external accounts—not a separate entity type—where every user still has a personal athanor.
- **Single account identity.** Each person holds one account identifier backed by an append-only public-key log ordered by the account directory. Homes admit accounts and manage local membership without storing users' private keys ([sanctum.md](modules/sanctum.md) §4.7).
- **One app, one account**. A native client holds one account for every home it enrolls. It signs in through the account pages in the operating system's own browser, or by the system's own window for a passkey, and connects to a home once a passkey that the account's verified log lists has signed that this computer is let in there ([prism.md](modules/prism.md) §4.2).
- **Device keys** *(on iOS and Android: Not built yet)*. A native client holds one Ed25519 device key for its account. Signing is software: the host opens the seed into its own memory for one signature. At rest the seed is sealed by a Secure Enclave key on iOS and macOS, by a hardware-backed Keystore key on Android 12 (API 31) or later, where a software-level key is refused, and by a TPM on Windows, always under the user's own data-protection key (DPAPI). A Windows machine without a TPM has that key alone, and Linux keeps it in the desktop's keyring, and both tell the home `holder_kind: software`. No key store is trusted to refuse while the screen is locked: the host watches the device's lock state itself and opens the seed and signs only while it is unlocked. Account pages (passkeys) and Prism's native host (the device key, after the host's own user-presence check) sign fresh confirmations; a browser session cookie alone cannot. Malware running as the person on an unlocked device can use the key or copy it. No account lists it. Removing the device at a home, or the passkey that let it in from the account, erases no copy; it makes the key and every copy useless there, the passkey's once the home reads it ([SECURITY.md](SECURITY.md) §1.3).
- **Hosting isolation.** `cyfr-hostd` maps hostnames to homes and manages wake/eviction with zero content access and no keyrings. Because `cyfr-hostd` terminates TLS for hosted homes, credentials are sealed by the trusted host before transmission (§5.6).

## 10. Languages

| Language | Owns | Rationale |
|---|---|---|
| **Rust** | `cyfrd`, `cyfr-teller`, `cyfr-runner`, Prism's native host | Compiler-enforced authority, fencing, and tenancy; deterministic memory handling without GC copies of secrets; native Wasmtime component model; one implementation of the device codecs for the home and the client |
| **Go** | Locus, the `cyfr` CLI, `cyfr-link`, `cyfr-dial`, `cyfr-hostd` | Battle-tested Tailscale, Sigstore, Linux namespaces, and replication ecosystem |
| **TypeScript** | Prism's browser host, system document, and application | The runtime of every engine that hosts them |
| **Swift, Kotlin** *(Kotlin, and Swift for iOS: Not built yet)* | The native client's thin platform code: key stores, user presence, and the handheld system surface | The operating systems' own frameworks |

No runtime library crosses language boundaries; any protocol shared by two languages is pinned by a vector file in `contracts/vectors/`.

## 11. Seams kept open

These architectural seams exist for current needs and naturally accommodate planned capabilities without premature abstraction:

| Capability | Enabling seam |
|---|---|
| A Locus of a person's own *(Not built yet)* | `opus::Loci` chooses a Locus by athanor and kind of work, and a home dials any number of them, each by its own pinned key |
| Home transfer and standby hubs; automatic promotion *(Not built yet)* | Single SQLite file, single lease, single generation; WAL ships under an exclusive conditional claim |
| Containerless laptop homes | Static `cyfrd` and `cyfr-teller` binaries boot without Locus and refuse only reagent/program runs |
| Cross-home collaboration *(Not built yet)* | Account identity lives in the directory, and runs already carry their single owner and `read_scopes` |

## 12. How the architecture is held

Every architectural invariant maps to a concrete enforcement mechanism:

| Invariant | Enforced by |
|---|---|
| Layer dependency direction | Cargo edges plus `workspace-check` verifying §2.2 |
| No ungated handlers | Private `Admitted<Op>` constructor plus compile-fail tests |
| No unfenced writes | Private `WriteTx` constructor, compile-fail tests, and crash simulation |
| Domain statement isolation | Crate-private domain markers on statements plus SQLite authorizer at prepare time |
| No cross-athanor reads | Tenant tables readable only through scope-filtered views (including joins and subqueries), with writes composed by Arca |
| Single-transaction grant lifetime | Invariant `'x` lifetime brand on transactions and grants plus compile-fail tests |
| No unseated shared-thread access | `SharedTx` and `SharedRead` require a same-transaction `SeatCheck` |
| Single card owner | `Allowed` and `Confirmed` constructed exclusively inside `sanctum::cards` |
| No printable secrets | `Secret<T>` omits `Display`/`Debug`/`Serialize` plus compile-fail tests |
| Complete route admission | Every route declares an `AdmissionEntry` or one of the two doors; parity test checks both tables |
| Canvas writes only where the caller may act | Canvas's one `open` door over the turn's place, `SeatCheck`, and a same-transaction `Cleared<'x>`, plus compile-fail tests |
| No authority in the application | Generated `kernel_only` and `door: http` lists in each host, the native client's two capability files, and the trusted-path and packaged-program proofs |
| Client and home on one catalog | Catalog digest in every `ready`; a host fails closed on a mismatch |
| Cross-surface operation parity | Generated conformance suite executed across every surface |
| Cross-language wire parity | Shared JSON vector files tested by every participating language |
| Untrusted code containment | Locus image and VM test suites |
| End-to-end user correctness | Real-stack proofs plus pre-release stranger walks |

Any change to a principle, layer edge, port, channel, or cross-module invariant must update this document in the same pull request.
