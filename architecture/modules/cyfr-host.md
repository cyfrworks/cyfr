# cyfr-host: the composition root

> **Path:** `crates/cyfrd` · **Layer:** Composition root binary (`cyfrd`, one static binary, one process per open home) · **Language:** Rust · **CI lane:** Kernel fortress
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) §2, §7 · [Security](../SECURITY.md) · [Verification](../VERIFICATION.md) · [Arca](arca.md) §4.8 · [Canvas](canvas.md) · [Emissary](emissary.md) · [Enterprise](enterprise.md)

## 1. Purpose and non-goals

`cyfrd` turns a home directory on disk into a running home process and brings it cleanly back to disk on shutdown. It is the only crate that imports the rest of the workspace, doing so solely to wire modules together and supervise their lifecycle.

**Owns**

- Home description loading: reading, validating, and rejecting malformed or contradictory configurations.
- Startup sequencing: lease, migrations, declared restore, storage reserve, wiring, Gate opening, and listeners in strict order.
- Dependency wiring: instantiating every port implementation and passing it as an explicit constructor argument.
- Listeners and sealing each accepted connection with its ingress identity.
- Process supervision: `Scope`, the reserved runtime, and the stall watchdog.
- Graceful shutdown: draining connections, settling in-flight work, and releasing the lease.
- `cyfrd admin` commands invoked by the local `cyfr` CLI, plus the local admin socket that seven of them ask (`roster`, `dump`, `link-text`, `retry`, `dismiss`, `expect`, `link-moves`).
- Lifecycle status lines read by a hosting supervisor.

**Never owns**

- Product rules, database tables, or catalog operations. Any conditional branch about a person, shared thread, or run belongs in a domain crate, not `cyfrd`.
- HTTP or WebSocket routes. Emissary owns every route; `cyfrd` hands it accepted connections.
- A second home. No home ID appears in any function signature past startup.
- TLS termination, certificates, or domain verification. A reverse proxy, `cyfr-link`, or `cyfr-hostd` terminates TLS upstream.
- Managing Teller's or Locus's processes. `cyfrd` connects only to the addresses provided in its description.

## 2. Layer, language, binary, and dependency rules

`cyfrd` compiles as a thin, statically linked binary with no `unsafe` code.

| Property | Value |
|---|---|
| Path | `crates/cyfrd`: `main.rs`, `description`, `opening`, `wiring`, `scope`, `listen`, `locus`, `outward`, `status`, `admin`, `gen/roster.rs` |
| Binary | `cyfrd`, static, no shared libraries, with the catalog digest from `contracts-gen` embedded. It reads the browser host's static assets from the Prism directory at startup and verifies the hashes of `/_k/<hash>.js` (kernel) and `/_app/<hash>/*` (application) ([Prism](prism.md) §2). |
| May depend on | Every shipped workspace crate except `teller`, and none of the development-only ones (`contracts-gen`, `workspace-check`, `cyfr-fixture`; [Architecture](../ARCHITECTURE.md) §2.2); `tokio`, `rustix`, `tracing` |
| Unsafe | `#![forbid(unsafe_code)]` |
| Release profile | `testkit` features trigger a compile error; `panic = "unwind"` (required by §4.3); debug symbols stored in a separate file |

Because `cyfrd` is the only crate that relinks whenever any other crate changes, it stays thin: concrete wiring, no heavy generics, and no domain logic beyond the pure checks listed in §6.

## 3. Public contracts and owned state

`cyfrd` owns no database tables and emits no outbox events. Its public interface consists of its CLI commands, home description schema, exit codes, and supervisor status lines.

### 3.1 Command line

The binary exposes `serve` for running a home and `admin` subcommands for local inspection and maintenance:

| Command | Prerequisites | Behavior |
|---|---|---|
| `cyfrd serve --description <path or fd:N>` | Valid description and home folder | Opens the home and serves until signaled to stop |
| `cyfrd admin schema` | None (no home, file, or lock) | Prints two compile-time lines: this release's migration fingerprint (`CYFR_SCHEMA=`) and release identifier (`CYFR_RELEASE=`) |
| `cyfrd admin holders` | Database file (read-only, without a lock) | Prints the active lease holder as `CYFR_LIVE_SLOTS=<json>` |
| `cyfrd admin roster` | Running home via its admin socket | Prints open state and activation ID as `CYFR_ROSTER=<json>` |
| `cyfrd admin dump` | Running home via its admin socket | Prints active scopes, queue depths, lane waits, and what whoever looks after the home is to know of it: whether its disk is nearly full, since when its rollback witness has not answered (`unwitnessed_since`), and what consumers of the outbox gave up on (`given_up`). Each has a line there with how many records, since when, what that leaves undone, and the first 20 by their number, kind, scope, time and reason, and whether they may be let go of. `seen_to` has the last 20 things that were done about such records and what came of them |
| `cyfrd admin retry --record <number>` | Running home via its admin socket | Has a record that was given up on tried again, by every consumer that gave up on it ([arca.md](arca.md) §4.4), and prints which. Refused (`78`) where nobody gave up on it |
| `cyfrd admin dismiss --record <number>` | Running home via its admin socket | Lets go of such a record for good and prints, for each consumer, what stays undone. Refused (`78`) where nobody gave up on it, while another consumer still has it, and always where something is being erased by it |
| `cyfrd admin link-text` | Running home via its admin socket | Prints the live link text as `CYFR_LINK_TEXT=` (empty line and exit `0` while `cyfr-link` has not reported a link yet; refused if no tunnel listener is configured; never logged or included in `roster`/`dump`) |
| `cyfrd admin expect [--whose <name>]` | Running home via its admin socket | Has a computer of whoever is named, by their name or their account, ask to be let in by the link for ten minutes ([sanctum.md](sanctum.md) §4.7), and prints `CYFR_EXPECTED=<json>`: whose, the link, the page that hands it out, and until when. With nobody named it is of the one person who is here. Where it is not plain who is meant it says who is here (`here`), or who has the name that was said, and expects nobody. Who shares a name with another, as it may be while one has gone from one to the other, goes by their account there. It lets nobody in. Refused if no tunnel listener is configured |
| `cyfrd admin link-moves` | Running home via its admin socket | Reads from standard input where the tunnel is about to be, since a list of processes shows arguments, tells the devices that are let in, gives those that are connected five seconds to say that they have it, and prints `CYFR_LINK_TOLD=<json>`: how many said so (`told`), and of all others, also of one whose connection only looks open, how many get it when they next come by another address (`later`) and how many have no other way (`by_hand`). Refused if no tunnel listener is configured, and while there is no link yet |
| `cyfrd admin restore-declare` | Exclusive access to the database file (takes the OS lock and refuses if a home is running) | Writes the restore marker and prints `CYFR_RESTORE_ID=` and `CYFR_RESTORE_DECLARED=`, pinned by `restore_barrier.json` |
| `cyfrd admin setup-link` | Exclusive access to the database file; for a home that is kept in object storage also its claim, and its Teller and its witness, which say the floor | Generates and prints a new setup link once. A home that is another node's (`76`), whose storage, Teller, or witness does not answer (`75`), that is older than what was served, whose restore is declared, or that was claimed before and is described without `replica` (`78`) gets none, and nothing of it changes |
| `cyfrd admin check` | Exclusive access to the database file | Verifies digests and invariants without modifying state |

`schema`, `holders`, `roster`, `link-text`, `expect`, `link-moves`, and `restore-declare` serve the local `cyfr` CLI's lifecycle and update workflows using stable `CYFR_*=` line prefixes. Because `cyfr update` queries a *running* container for its schema before stopping anything, `schema` must require no database file or lock.

**The admin socket** is `run/admin.sock` (§4.1), mode `0600`, owned by the home's user. `cyfrd` serves it and `cyfrd admin` calls it inside the same container or, on a hosting machine, under the same user. It answers only `roster`, `dump`, `link-text`, `retry`, `dismiss`, `expect`, and `link-moves` (`roster` and `dump` with counts, IDs, timestamps, and the home's own names and sentences for what failed; `link-text` with the live link credential held in memory, which is never logged and rejects embedded control characters). `retry` and `dismiss` take the number of a record, `expect` a name or none, and `link-moves` an address of 2 KiB at most, and nothing else is ever read from whoever asks. `retry` and `dismiss` are an operator's power over the home's own bookkeeping: neither names a person, reads what a record carries, or gives anybody a right. `expect` and `link-moves` give nobody one either: who knocks waits for their own person, and a device takes a new link only once the home has shown its lasting key there. The socket verifies the caller's UID, reaches no Gate, and speaks no HTTP—so it needs no network listener, is the same in self-hosted and hosted homes, and exposes nothing outside the machine. On a hosting machine nobody can ask for `dump`, `retry` or `dismiss` yet *(Not built yet)*: the description comes to the home by a pipe that it alone has read, and `cyfr-hostd` has no command for these.

### 3.2 The description

Home configuration is one closed, versioned JSON document pinned by `host_control.json`. Self-hosted homes read it from `<home>/home.json` (written by `cyfr`); hosted homes read it from file descriptor 3:

| Field | Description |
|---|---|
| `version`, `home_id` | Description schema version and home identifier |
| `folder` | Home data directory; must be owned by this process's user with mode `0700` |
| `listeners` | Any combination of `loopback`, `proxy`, `tunnel` (requiring 64-lowercase-hex `secret` whenever present), and `home`, each with its address or descriptor, and all but `tunnel` with the hostnames it serves: the tunnel's are the home's private name, which its lasting key gives, and `cyfr-link.localhost` for link control |
| `ways` | Where a browser elsewhere opens the home, an `https` address each and left out where there is none: `browser` from anywhere, `network` inside its operator's own network. Its devices, and whoever is invited, are told them |
| `trusted_proxies` | Trusted upstream proxy addresses (for `proxy` listeners only) |
| `teller` | Path to Teller's socket (Teller's directory is never named here because `cyfrd` has no use for it) |
| `locus` | The runtime's address and service, the file that names whom the home takes for its Locus, the one secret the two know each other by, and optionally where its builds and backends roles are; or absent (a home without Locus still opens, and refuses runs, builds, and programs) |
| `directory`, `directory_roots`, `account_poll_ms`, `account_freshness_ms` | Account directory address, optional pinned PEM root certificates for it, and optional shorten-only poll/freshness bounds (`2–300 s`, `10–86,400 s`, `freshness >= 3 × poll`, `hosted: false`) |
| `prism`, `seed` | Built Prism static asset directory and shipped seed entries directory |
| `telegram_api`, `discord_api`, `discord_gateway`, `whatsapp_api`, `chat_socket_roots`, `status_fd` | Optional chat API/Gateway base URL overrides, optional PEM root certificates for the dedicated chat-socket TLS client alone (`hosted: false`), and optional status pipe descriptor number (default `5` when hosted) |
| `blobs` | Local path, or an S3 location and its machine credential |
| `replica` | For a home kept in object storage as well: the relay's `socket`, the id of the `node` this is, optionally the `standby` that may take the home over, and `takeover`, the version of the claim in whose place this node may ([Arca](arca.md) §4.10) |
| `private_hosts` | Private addresses allowed by the operator |
| `limits` | Capacity ceilings |
| `witness` | Path to the socket of whoever hosts the home and is its rollback witness (`witness_wire.json`), distinct from every other socket named; absent, Teller is the witness ([Arca](arca.md) §4.9). `cyfr-hostd` names one for every home |
| `place` | Path to the socket at which whoever hosts the home gives it a place on a node that runs virtual machines (`place_wire.json`), distinct from every other socket named; absent, the home has the one Locus of `locus` alone (§4.10) |

Contradictions are refused by name: a `proxy` listener without trusted proxy addresses, a `loopback` listener on a public address, or a hostname served by two listeners. No environment variable overrides any field in the description.

### 3.3 Exit codes

`cyfrd` exits with distinct status codes so supervisors can choose between stopping, backing off, retrying, or requiring human action:

| Code | Meaning | Supervisor action |
|---|---|---|
| 0 | Closed cleanly | Leave it closed, or start it when requested |
| 70 | Runtime fault: lease lost (its file is another opening's, this process stood still or its file was not written for 14 s, a change panicked twice, or its close could not be written), escalated panic, watchdog stall, unfollowed release (`release_unfollowed`), or detected corruption | Restart with backoff |
| 75 | Transient failure: another opening holds the lease, this one took longer to open than its lease lasts, Teller or the rollback witness did not answer, or the object storage a home is kept in did not answer, or did not acknowledge a commit within 15 s | Retry |
| 76 | Claim lost: the claim in object storage names another node ([Arca](arca.md) §4.10) | Leave it closed and report it—retrying is wrong because the home is or may be open elsewhere |
| 78 | Refused configuration or barrier: invalid description, incompatible release schema, mutated shipped release (`release_changed`), restore bar set, a file behind its floor or its witness, a witness of another home's, a file behind its claim, a claim over its size limit, a claimed home described without `replica` or with no whole copy to be had, or a restore that cannot commit | Do not restart; an operator must act. A hosting node goes by two of these itself: `host_control.json` pins the words by which it knows that the file is an old one (`rolled_back`, `behind`; [enterprise.md](enterprise.md) §4.7) |

Exit code `78` matches the code pinned by `restore_barrier.json`. So are the words, in its `homes`, by which `cyfr restore` tells of a home that `admin` ends on whether it may be replaced: a database that does not read or holds nothing, a home that is half there, and one of another schema.

### 3.4 Status lines

On a hosting machine, `cyfrd` writes one JSON object per line to descriptor 5: `ready` with its activation ID, `busy`, `idle` with its next wake time, and `exit` with its next wake time and highest generation ([Enterprise](enterprise.md) §3.3). Elsewhere there is no pipe and nothing is written.

**When the reader of that pipe is gone, so is the supervisor.** The home drains as on `SIGTERM` and exits `0`. No home runs on unsupervised, and a restarting `cyfr-hostd` finds every home closed or closing ([Enterprise](enterprise.md) §4.4).

## 4. Core mechanics and invariants

### 4.1 Folders

Home data, Teller key material, and runtime sockets live in three sibling folders so neither OS user traverses a directory owned by the other:

```
<place>/                its parent: the machine's, mode 0711
  home/                 the home's user, 0700
    home.json             the description (self-hosted)
    home.db               and its log
    blobs/  reserve  lock
    replicated            only of a home that was ever claimed in object storage
  teller/               the teller's user, 0700. cyfrd cannot open it
    keyring.json  floor  policy.json
  run/                  the machine's, the home's group, 1770: each side makes its own socket
                        and cannot take the other's away
    teller.sock           the teller's, 0660
    admin.sock            cyfrd's, 0600
    http.sock             hosting only
    replica.sock          hosting only: cyfr-hostd's relay to object storage, 0600
    witness.sock          hosting only: whoever hosts the home, as its rollback witness, 0600
    place.sock            hosting only, on a node that places homes: where the home asks for a place, 0600
```

`run/` maps to `/run/cyfr` inside the shipped image. Teller's user belongs to the home's group solely to reach this folder; because `home/` is mode `0700`, group membership exposes nothing else to Teller.

`<place>` is `./data` in a Compose directory and `<root>/homes/<home_id>` on a hosting machine ([Enterprise](enterprise.md) §3.2). The link socket stays in the volume shared with `cyfr-link`.

### 4.2 Opening

Startup runs 16 ordered steps; each step finishes before the next, and any failure exits with the code from §3.3 having admitted nothing:

```
 1  limits: core 1, not dumpable, no new privileges; the panic hook that logs no text
 2  read the description; refuse unknown, contradictory or unsafe values
 3  refuse while the restore bar stands (CYFR_RESTORE_INCOMPLETE)
 4  ask the teller for its floor (probe), and the rollback witness for its numbers
 5  open the file and read its row. Behind either in generation or authority_rev, with no restore declared → 78, and nothing is written
 6  take the lease at max(row, floor, witness) + 1; start renewal on the reserved runtime
 7  migrations, in layer order
 8  teller hello(generation, authority_rev): the floor rises; older openings are refused from here on
 9  the storage reserve and its latch
10  Foundation::new(store, cap)
11  a restore is declared → Foundation::restore: one transaction, the marker cleared by its own commit
    then the rollback witness records this opening and every reduction so far, and answers before the next step
12  clients, then port adapters, then Foundation::open and the domains, the roster, Emissary (§4.6)
13  settle what the last opening left: open attempts, turns, builds, cards, staged blobs
14  outbox consumers, schedules; startup release follow (`sanctum.athanor.follow`) drains to quiescence before opening listeners (changed shipped bytes/WIT → `78`; parked fill consumer → `70`; quota/low-disk skips cleanly)
15  open the gate; bind listeners and hand them to Emissary
16  status `ready`
```

- **No early exposure:** Until step 15, nothing outside can reach the home. A health probe finds no listener rather than a home reporting itself unhealthy.
- **Floor check before lease (step 5 before step 6):** Taking the lease raises the generation; refusing a rolled-back file after raising it would let it pass on the next launch.
- **Replication claim:** A home that is described with `replica` is claimed in object storage between steps 5 and 6 ([Arca](arca.md) §4.10). If the claim is another node's, it exits `76` with nothing written. A home with no file fetches it first. One whose commits stay unacknowledged for 15 s exits `75`, and claims again to reopen.
- **Witness after restore (end of step 11):** A restore raises `authority_rev`, so the witness is told once, of all of it. Teller, where it is the witness, has it from step 8 and is greeted again only if a restore raised it since.
- **Lease before Teller advance (step 8 after step 6):** Teller never serves a generation that the database file does not hold.
- **Storage reserve before restore (step 9 before step 11):** Checking the reserve first lets a restore on a full disk detect the state. Because restore only reduces authority, the depleted latch allows it, and a `Depleted` home has already released its reserve file to free space. If its single transaction still cannot commit, the marker stands, nothing changes, and startup exits `78` naming the space required.
- **Restore before wiring (step 11 before step 12):** No domain or port is ever built over authority that a restore is about to revoke. Because restore needs no outbound ports, Sanctum separates construction into `Foundation` and `open` ([Sanctum](sanctum.md) §3.3).

### 4.3 `Scope`: supervision

All long-lived tasks and outbound effects inside `cyfrd` run under a structured supervision tree built on `Scope`:

```rust
pub struct Scope { /* name, parent, children, a cancellation token, a restart policy */ }
impl Scope {
    pub fn child(&self, name: &'static str, policy: Policy) -> Scope;
    pub fn run<F, Fut>(&self, name: &'static str, task: F)
    where F: Fn(Token) -> Fut + Send + Sync + 'static, Fut: Future<Output = Exit> + Send + 'static;
    pub fn effect<T, Fut>(&self, name: &'static str, work: Fut) -> Handle<T>
    where Fut: Future<Output = T> + Send + 'static, T: Send + 'static;
    pub async fn close(self, deadline: Duration) -> Closed;
}
pub enum Policy { Never, OnFault { max: u32, within: Duration }, Always { backoff: Backoff } }
```

- **Single spawn path:** `tokio::spawn`, `std::thread::spawn`, and `JoinSet` are on Clippy's disallowed list everywhere outside `scope.rs`, Arca's writer, and the reserved runtime. Lower crates never see `Scope`; they receive `prima::task::Tasks`, an object-safe trait implemented by `Scope`, so domains can spawn tasks without naming `cyfrd`.
- **Long-lived tasks (`run`):** Restart policy defines how faults are handled. Past its restart limit, the fault escalates to the parent scope; past the root scope, the process exits `70`.
- **Must-finish effects (`effect`):** An effect is owned by the scope rather than the caller, so dropping the `Handle` stops waiting without canceling the effect. Every outbound request, Teller job, and state-changing Locus call runs in an `effect`.
- **Ordered close:** Closing cancels children in reverse startup order, waits for each up to its deadline, and reports any dropped effects. A dropped effect is recorded as `uncertain` in its owner's journal.
- **Panic isolation:** A panic ends only its task. Any lock held during the panic becomes poisoned so untrusted state is never reused, and the owning scope restarts.

### 4.4 The two runtimes

`cyfrd` isolates lease maintenance and shutdown control from general workload traffic across two Tokio runtimes:

| Runtime | Threads | Runs |
|---|---|---|
| Work | One per CPU core, up to 8 | Everything else |
| Reserved | One dedicated OS thread | Lease renewal, admin socket, supervisor status, signals, shutdown, and watchdog *(5 s periodic revocation sweep not built yet)* |

- **Blocking pool:** CPU-bound work taking more than a millisecond—hashing a blob, parsing a component, inspecting a canvas asset, rendering a page of history—runs on a bounded blocking pool.
- **Stall watchdog:** The watchdog posts a task to the work runtime every second and measures latency. Late by `2 s`, it logs all running scopes. Late past the lease's belief margin, it exits `70`: a home that cannot execute its own tasks must not continue assuming it owns the database file.

### 4.5 Listeners

`cyfrd` binds up to four listener types, sealing each accepted connection with its ingress before handing it off:

| Ingress | Bound to | Serves |
|---|---|---|
| `Loopback` | A loopback address (`127.0.0.1` or `::1`) | The CLI and a browser on this machine |
| `Proxy` | The edge network's fixed address | The home's domain or tailnet name |
| `Tunnel` | A Unix socket in the volume shared with `cyfr-link` | Link peers and link control |
| `HomeSocket` | Descriptor 4 from `cyfr-hostd` | A hosted home's single hostname |

`cyfrd` accepts connections, seals the ingress and peer into an `AcceptedIngress`, and hands it to Emissary. Any crate may inspect `prima::Ingress`, but only `listen.rs` can construct `AcceptedIngress` ([Prima](prima.md) §3.1)—request bytes cannot alter it, and Emissary cannot forge one. `run/admin.sock` stays inside `cyfrd`. Every accept loop bounds open connections per ingress and per peer: 1,024 of a listener and 512 of one peer, unless the description's `limits` say otherwise. A peer is an address or an OS user, so a proxy, `cyfr-link`, and `cyfr-hostd` are one each; Emissary counts the clients behind them ([Emissary](emissary.md) §4.11).

### 4.6 Wiring

All workspace crates wire together in one straight-line function (~1 page) matching [Architecture](../ARCHITECTURE.md) §4.2, with nothing initialized lazily afterward:

```rust
fn home(base: Foundation, d: &Description, tasks: Arc<dyn Tasks>) -> Result<Home, Stop> {
    let quota   = base.quota();
    let custody = Custody::new(&d.teller);
    let locus   = Arc::new(LocusClient::new(d.locus));          // its `LocusDial` is `locus::Dial` (§4.10)
    let outward = Arc::new(Outward::new(d.egress.clone())?);    // implements `sanctum::OutwardHttp`
    let (sending, receiving) = mailbox();                       // the two halves of `Handlers`

    let sanctum = Arc::new(base.open(Ports {
        catalog:   gen::catalog(),                              // the generated table of operations and streams the Gate admits
        entries:   Arc::new(compendium::ports::Facts),          // reads through the transaction it is handed
        tools:     Arc::new(opus::ports::ToolTable),            // the same
        fences:    Arc::new(OwnersFences),                      // opus::ports::Fences and aqua::ports::Fences
        handlers:  Arc::new(sending),
        directory: Arc::new(PinnedDirectory::new(d.directory.clone(), &d.directory_roots)?),
        custody, tasks: tasks.clone(),
    }));
    let compendium = Arc::new(Compendium::new(sanctum.clone(), Arc::new(BuildClient::new(locus.clone())), outward.clone(), quota.clone()));
    let opus       = Arc::new(Opus::new(sanctum.clone(), compendium.clone(), locus, d.egress.clone(), outward, quota.clone()));
    let canvas     = Arc::new(Canvas::new(sanctum.clone(), files_port, Arc::new(aqua::ports::Threads)));   // canvas::Files, canvas::OwnThreads
    let aqua        = Arc::new(Aqua::new(sanctum.clone(), compendium.clone(), opus.clone(), canvas.clone(), quota));
    let aqua_memory = Arc::new(AquaMemory::new(sanctum.clone(), opus.clone(), Arc::new(CaptureBridge)));
    let roster      = Roster::new(receiving, &sanctum, &compendium, &opus, &canvas, &aqua, &aqua_memory);
    let emissary    = Emissary::new(sanctum, opus, bridges(), tasks);
    Ok(Home { roster, emissary, /* … */ })
}
```

- `SecurityCap` moves into `Foundation::new`, and `open` consumes `Foundation`; there is one holder from first line to last.
- `OwnersFences` (`crates/cyfrd/src/fences.rs`) implements `sanctum::ExecutionFences` over the stateless `opus::ports::Fences` and `aqua::ports::Fences`. From the row that holds an execution's live fence it answers `holds`, `read_scopes`, and `place`: a turn's own thread and the one shared thread it was asked beside, which is Aqua's to answer ([Sanctum](sanctum.md) §3.3, [Canvas](canvas.md) §4.5).
- `aqua::ports::Threads` answers `canvas::OwnThreads` and a stateless `cyfrd` adapter over `opus::Files::at` answers `canvas::Files`, both through the `AthanorRead` of the caller's own transaction. Both are required arguments of `Canvas::new`: a missing port fails compilation ([Canvas](canvas.md) §3.4). Canvas is built after Opus (via its `Files` adapter) and before Aqua, whose `aqua.wake` takes what a person pressed with `Canvas::take_told`.
- `CaptureBridge` is a stateless adapter in `cyfrd` implementing `aqua_memory::CaptureSource` by forwarding to `aqua::ports::Capture`, preserving zero Cargo dependency between `crates/aqua` and `crates/aqua-memory` ([Aqua](aqua.md) §3.3).
- The generated roster binds each operation and stream to its handler; any one lacking a handler is a compile error in `cyfrd`. A `keyed` call made again reaches its owner's repeat handler as a `Repeat<O>`. The `canvas` family is bound like any other: its five operations, its two streams, and `Canvas::apply_repeat` and `Canvas::act_repeat` ([Canvas](canvas.md) §3.1–§3.3).
- Emissary is given no Canvas. It serves the family by name through the roster and has no canvas route: `canvas.asset` is answered at the HTTP door alone, as the catalog's `door: http` says ([Emissary](emissary.md) §4.4).
- The outbox registry is closed over every domain's `ConsumerSpec` ([Arca](arca.md) §4.4). `canvas.purge` is one of the five purge consumers `sanctum.purge` waits for on an athanor and one of the four on a shared thread, and `aqua.wake` consumes `canvas.acted`.
- The catalog digest and the release identifier are compile-time constants of `cyfrd`. Emissary sends them as `catalog` and `release` in every `ready` ([Emissary](emissary.md) §4.2).
- Domains sit behind `Arc<dyn …>` in the roster, so no handler's concrete types leak into other crates, and editing one domain relinks `cyfrd` without recompiling its neighbors.

### 4.7 Closing

`SIGTERM`, supervisor pipe closure, a lost lease or claim, and an escalated fault all enter a single shutdown path, differing only in how much may still be written:

```
 stop accepting → emissary drains: streams end `closing`, requests finish (10 s)
   → stop starting: schedules, consumers, turns, runs
   → settle: runs and turns to a durable state; teller jobs finish or are marked uncertain (15 s)
   → compute the next wake: earliest of a due schedule, a pending outbox record, an expiry that must be told
   → checkpoint, release the lease, write last_close → status `exit` → 0
```

- **Total bound:** `30 s`, fitting inside the `40 s` grace period configured in Compose today. A home kept in object storage then has up to `10 s` more to have its last commits acknowledged. If they are not, it exits `75`, and its next opening on this node sends them.
- **Zero writes after lease loss:** If the lease is lost, nothing is written. All scopes are canceled and the process exits; the next opening settles unfinished state.
- **Idle status:** A home is `idle` when no connection is open, no run, turn, session, build, or Teller stream is live, no consumer is behind, and no copy to object storage is being made. Its next wake is the earliest of what is due, the next such copy among it. `cyfr-hostd` decides whether to close it; a home never closes itself for being idle.

### 4.8 Telemetry

Structured logs write via `tracing` to standard error as JSON lines, with spans carrying IDs and classifications ([Security](../SECURITY.md) §13). Metrics are exposed as counters and histograms at `/api/health/metrics` on the `Loopback` ingress alone. `cyfrd admin dump` prints active scopes, queue depths, lane waits, and home notices for a running home. There is no remote shell into a home and no debug operation in the catalog.

### 4.9 Edge cases

`cyfrd` handles missing peers, disk pressure, and shutdown interrupts as follows:

| Case | Behavior |
|---|---|
| Teller is not up yet | Step 4 waits `10 s`, then exits `75` |
| Locus is not up | Home opens normally and dials until it is; a run waits 10 s for it and is refused then |
| Locus restarts | The home is on it again within seconds; what it no longer runs ends as `runner_exited` |
| Account directory is unreachable | Home opens normally; Sign-in freshness rules apply |
| Disk is full at opening | If migrations are due, exits `78` naming the space required; with none due, opens in `Depleted` state |
| `SIGTERM` received twice | Second signal skips the remaining drain and settles immediately |
| Started twice by mistake | Second instance finds the OS lock held by a live process and exits `75` |
| New release opens the file, then old release opens it | Older release encounters an unknown migration and exits `78` |

### 4.10 The way to Locus

`locus.rs` implements `opus::ports::LocusDial`: the home's one connection to its Locus's runtime, and a connection to the builds or the backends role for each question that is asked ([Opus](opus.md) §4.11). Nothing of Locus connects to a home.

- **Pinned.** The file `identities` names (`locus_homes.json`) says each Locus's Ed25519 key. It is read at every dial, since a Locus writes it as it starts; without it nothing is dialed. A certificate is taken only for a key that is named. Its names, dates, and issuer mean nothing and are not read.
- **Proved.** TLS 1.3 alone, ALPN `cyfr-locus/6`, Ed25519 as the only signature scheme. `rustls` verifies the handshake's signature under the certificate's key, so whoever shows a Locus's certificate without its private key is refused before the home has said anything.
- **Certified.** A role that has no key of the Locus's is taken by a certificate that one of those keys signed, for that role's name and at that time, and by no other (`locus_homes.json`'s `certificates`). ALPN is `http/1.1`. `rustls` checks it as it does any server's, with the name and the key of each Locus as its trust anchors.
- **Fresh.** No session is resumed and no early data is sent. The hello is made over the bytes TLS exports for this connection, and is worth nothing on another.
- **Placed.** `place.rs` implements `opus::ports::LocusPlaces` where the description has a `place`: it asks at that socket, a connection for each question, for a place and for its end ([enterprise.md](enterprise.md) §4.9). An answer is taken only for the handle and the node that were asked for. The Locus of a place is dialed in the same way, by the key that the answer names instead of the file's. What it is known by is dropped with the place, and `cyfrd` tells its Teller nothing of it: whose word a Teller takes is root's to say.
- **Said once.** Why no Locus is reached, or a role of it and where it was looked for, goes to standard error when it changes, not at every dial. A role that does not take the connection within 4 seconds is said so, since a port that a firewall holds shut answers nothing.

## 5. Security rules

Every change to `cyfrd` must maintain six security invariants:

1. `cyfrd` runs as the home's user with zero capabilities, `no_new_privs`, a read-only root filesystem, and only `home/` and `run/` writable.
2. Description secrets (the Locus secret, machine S3 credentials) are wrapped in `Secret<T>` as they are parsed. The description file is mode `0400`, or delivered via an inherited pipe descriptor read once to EOF (keeping `#![forbid(unsafe_code)]`; the supervisor closes its write end immediately after writing).
3. No environment variable, CLI argument, header, or request alters the description. The restore bar is the sole environment variable read, and it can only refuse startup.
4. The OS process list shows only a path or file descriptor number and nothing else.
5. `cyfrd admin` runs locally as the home's user; it is unreachable through the API, and its socket answers that UID alone.
6. A release build with `testkit` features enabled fails to compile, and no command or setting injects state. Real-stack proofs prepare a home offline with a dedicated helper binary before `cyfrd` opens it ([Verification](../VERIFICATION.md) §4.7).

## 6. Testing and speed budget

`cyfrd` runs in the **kernel fortress** CI lane; every fast-lane pull request also builds and boots `cyfrd` once, since a relink is what a product change costs here:

| Check | Budget | How |
|---|---|---|
| Description: every accepted and refused case of `host_control.json` | < 1 s | Pure unit tests |
| Whom the home takes for its Locus: a pinned key, another, a copied certificate without its key, another scheme or protocol, TLS 1.2, no identities; and for a role of it: its certificate, one of another role, Locus or time, and the Locus's own | < 1 s | A TLS server in the test's own process |
| `Scope`: restart limits, escalation, close order, effect outliving its caller | < 1 s | Paused-time tests |
| Next wake and idle detection | < 1 s | Pure unit tests |
| Opening order | < 10 s | Temporary home folder with `testkit` components recording when each step touched them; each step fails once to prove nothing after it ran |
| Kill at every step of opening and closing | Subsystem, < 60 s | Real `cyfrd` and Teller child processes |
| Real start: wake to first answer, private memory | Measured on host | Timing benchmarks against the 150 ms wake and 25 MB memory budgets |
| Shipped stack | Shipped-stack proofs | `tests/release-boot`, `tests/compose-proof`, `tests/link-proof` |

## 7. Test doubles and integration contracts

`cyfrd` publishes narrow task traits, test fixtures, and a compiling wiring skeleton so sibling modules build and test concurrently:

- **For every crate:** `prima::task::Tasks` and a test implementation on paused time, so domains write and test background tasks without `Scope`.
- **For Emissary:** A `testkit` listener that delivers in-memory connections sealed with any `Ingress` a test specifies.
- **For `cyfr-hostd`:** `host_control.json`, read by both `cyfr-hostd`'s fake home and `cyfrd`'s fake host.
- **For the command line:** A stub `cyfrd admin` printing the `CYFR_*=` output lines so CLI tests need no live home.
- **Incremental wiring:** `wiring::home` compiles with `testkit` parts behind the `testkit` feature so each crate can be swapped in independently during development; release builds forbid `testkit` (§2, §5). Canvas's part is `canvas::testkit::FakeCanvas`, the real scene rules over memory behind the handler trait ([Canvas](canvas.md) §7).
- **Fixtures as files:** `tests/fixtures/canvas_assets/` is read by path from Rust and TypeScript, so no crate depends on another for it and the dependency roster gains no test edge.
