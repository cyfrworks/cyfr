# Opus: runs, programs, and Locus

> **Path:** `crates/opus` · **Layer:** L2 domain · **Language:** Rust · **CI lane:** `kernel-fortress.yml`
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) · [Security](../SECURITY.md) · [Verification](../VERIFICATION.md) · [Compendium](compendium.md) · [Sanctum](sanctum.md) · [Teller](teller.md) · [Arca](arca.md) · [Aqua](aqua.md) · [Canvas](canvas.md)

## 1. Purpose and non-goals

Opus owns execution: every reagent run, every program session, and every background trigger that starts work when no person is present.

**Owns**

- Run admission, attempts, outcomes, budgets, holds, and every decision required by a guest's host call.
- Schedules, webhooks, feeds, and external tool servers through a single MCP client.
- Programs, their sessions, and their kept folders.
- Files: each person's file tree, a file as it stands at one revision, what a picture is before a turn sees it, and every file offer from snapshot to landed copy (§4.13).
- `opus::locus`, the only code in `cyfrd` that speaks a Locus wire protocol, and the usage record.

**Never owns**

- **Authorization.** The Gate, seats, standings, and standing answers belong to [Sanctum](sanctum.md).
- **Cards.** `sanctum::cards` alone raises, stores, formats, streams, and settles every card. Opus requests a card, parks the attempt, and resumes when it settles.
- **Credential material.** Only [Teller](teller.md) decrypts credentials; Opus issues orders through `sanctum::Custody`.
- **Entries, turns, or isolation.** Entries belong to [Compendium](compendium.md), turns belong to [Aqua](aqua.md) (which Opus never calls), and runtime isolation belongs to Locus.
- **Shared threads.** Nothing executes inside a shared thread; the only Opus state stored there is an open file offer.

## 2. Layer, language, binary, and dependency rules

Opus sits in the L2 domain layer, linked into `cyfrd` with no direct access to Aqua, Emissary, Teller, or any WASM engine:

| Property | Value |
|---|---|
| Layer | L2 domain |
| Language | Rust |
| Path | `crates/opus` |
| Binary | Linked into `cyfrd` |
| CI lane | `kernel-fortress.yml` |
| May depend on | `compendium`, `sanctum`, `arca`, `prima` |
| Must not depend on | `aqua-core`, `aqua`, `aqua-memory`, `canvas`, `emissary`, `cyfrd`, `teller` (reached only through `sanctum::Custody`), any WASM engine |
| Posture | `#![forbid(unsafe_code)]` |

Module visibility enforces three internal rings:

```
opus::core     pure: state machines, budgets, schedule times. No I/O, no clock
opus::locus    the wires: the home's stream, host calls, builds, backends, brain. No table
opus::{runs, host, builds, schedules, webhooks, feeds, toolservers, programs, files, usage}   drivers: commit, then act
```

`opus::locus` is `pub(crate)`. `LocusEndpoint` is where a Locus is and what the two know each other by: what dials its runtime (`ports::LocusDial`, which `cyfrd` implements), the runtime's id, the one secret the home and that Locus share, and where the builds and the programs role are. `LocusClient` holds it with the stream there is now, and every call to a Locus goes through one. `opus::Loci` has them all and says which an athanor's work goes to (§4.16): the home's own, from its description, and where whoever hosts the home gives it places (`ports::LocusPlaces`, which `cyfrd` implements too), one for each node it has a place on. A Locus of a person's own is *(Not built yet)*.

## 3. Public contracts and owned state

### 3.1 Facade

Opus exposes facade structs for runs, webhooks, files, background triggers, programs, and usage:

```rust
pub struct Runs;
impl Runs {
    pub async fn start(&self, op: Admitted<RunStart>) -> Result<RunId, Refusal>;
    pub async fn stop(&self, op: Admitted<RunStop>) -> Result<Stopped, Refusal>;
    pub fn get(&self, tx: &AthanorTx, id: RunId) -> Result<Option<RunView>, Refusal>;   // includes committed outcome summary and read_scopes (used by aqua.memory on opus.run.ended)
    pub fn events(&self, tx: &AthanorTx, id: RunId, after: Seq) -> Result<Vec<RunEvent>, Refusal>;
}
pub struct Webhooks;
impl Webhooks {
    pub async fn receive(&self, slug: &str, body: Vec<u8>, headers: Vec<(String, String)>)
        -> Result<Received, Refusal>;          // Received::New | Received::Already
}
pub struct Files;      // the tree, and offers: offer, accept, decline, withdraw (§4.13)
impl Files {
    /// One file as it stands, inside the caller's transaction. The grant is the authority: no `Admitted<FileRead>`.
    pub fn at(&self, rows: &AthanorRead<'_, '_>, path: &str) -> Result<FileAt, Refusal>;
    /// What a picture is, for the turn that is about to be shown it. Never its bytes.
    pub async fn look(&self, op: Admitted<FileLook>) -> Result<FileLookAnswer, Refusal>;
}
pub struct FileAt { pub blob: BlobRef, pub revision: Revision, pub size: u64, pub drew_on: ScopeSet }
pub struct Schedules;  pub struct Feeds;  pub struct ToolServers;  pub struct Programs;  pub struct Usage;
```

Any driver that spawns a background task accepts `&dyn prima::task::Tasks`; nothing in Opus names `cyfrd`'s `Scope`.

Opus owns eight operation families, one file each in `contracts/catalog/` ([contracts.md](contracts.md) §2): `run.yaml` (start, stop, get, list, events), `schedule.yaml`, `webhook.yaml`, `feed.yaml`, `program.yaml`, `toolserver.yaml`, `file.yaml` (list, read, look, write, move, delete, offer, offers, accept, decline, withdraw), and `usage.yaml`. `file.look` is on the `turn` plane alone. The `build` family belongs to Compendium; Opus only executes its build orders (§4.12).

### 3.2 Ports

Opus integrates with Compendium, Sanctum, Arca, and `cyfrd` through explicit ports:

| Port | Direction | Purpose |
|---|---|---|
| `compendium::BuildRunner` | Opus implements | Executes a build order on Locus's builds role |
| `sanctum::ToolProxy` | Opus implements | Resolves tools from an external tool server during admission |
| `sanctum::Definitions` | Opus implements | Says what a change to a program or a tool server adds and how it stood, for its confirmation |
| `arca::ConsumerSpec` | Opus implements | Declares Opus's outbox consumers and their cursors |
| `sanctum::OutwardHttp` | Opus calls, `cyfrd` implements | Sends unattached outbound HTTP requests for external tool servers without credentials |

Each port is held as `Arc<dyn …>`, so async methods return boxed futures to stay object-safe.

### 3.3 Tables

Opus registers its tables with `arca::domain!` under the `opus_` prefix, with migrations in `crates/opus/migrations/`. Each table has exactly one Arca scope—`Athanor`, keyed by `athanor_id` first, unless marked otherwise:

| Table | Holds |
|---|---|
| `opus_runs` | Entry version, manifest and artifact digests, what its person had changed of the defaults, function, origin, principal, `started_by`, parent, root, state (including any card it waits on), `read_scopes`, the thread of the turn it came of or else the first 4 KiB of its input, outcome |
| `opus_attempts` | `(run, generation)`, member, state, credential-holder flag |
| `opus_uncertain` | A post of a run that asks somebody else, written down before it is sent. One whose answer came is `known`; of any other nobody knows what came of it |
| `opus_live` (`Home`) | The attempt each run has open, or that ended of late, by the run alone: whose it is, by which standing and opening, its claim, lease, and deadline, and what its close was answered |
| `opus_trees` (`Home`) | Every run tree by its root's ID: whose it is, how many bytes of events it has stored, how far the sweep is with it, and when it looks at it next |
| `opus_kept` | One row for each run tree that is over: the bytes kept of it, charged to its athanor, and how many of them give way |
| `opus_run_events` | `(run, seq)`: the run's masked, bounded event stream |
| `opus_lines`, `opus_pins`, `opus_rates`, `opus_holds` | What a run tree works with: guarded calls by number, address pins, rate windows, and budget holds. All of it is deleted once the tree's root has ended |
| `opus_schedules`, `opus_fires` | A schedule, its `standing_id` and its `source_scopes`; unbroken spans of fired `due_at` timestamps so no time fires twice across clock steps |
| `opus_schedule_occurrences` | The last times that schedules of the athanor came due, with the run each started or why it started none |
| `opus_due` (`Home`) | When each schedule and feed is next due, by its standing alone, for whoever looks with nobody's rows entered |
| `opus_webhooks`, `opus_deliveries` | A webhook and its `standing_id`; one unique row per `(webhook, delivery id)`, serving as the sole record of a delivery |
| `opus_slugs` (`Home`) | Which webhook an address is of, for whoever sends to it |
| `opus_armed` | The revision of its standing by which a schedule's or feed's next time, or that it has none, was last decided |
| `opus_notes` | What a schedule or webhook bound to a thread said as it fired, where it goes, by which revision of its standing, and from what it was written (`source_scopes`), until `aqua.wake` takes it or that right is gone |
| `opus_feeds` | A feed binding (grammar pinned by `feed.json`), its `standing_id` and its `source_scopes` |
| `opus_feed_results` | The place of the last result that any feed of the athanor kept, so that none is given twice |
| `opus_definitions` | The last revision given to a program, a tool server, a schedule, or a feed of the athanor |
| `opus_tool_servers`, `opus_tools` | An external tool server connection, its tool-list digest, and its state; each tool as its server last declared it |
| `opus_tool_asks` (`Home`) | When each server is asked again what it offers, for whoever asks with nobody's rows entered |
| `opus_programs`, `opus_sessions` | Program definitions, with which of its accounts each may be signed in to (`account_no`); sessions with their generation, way, and kept folder ID |
| `opus_attached` (`Home`) | The sessions that are open, or that the backends role is still to be told to end, by their own ID |
| `opus_folders` (`Home`) | Every folder a program keeps, by its own ID. What the backends role has and this does not name is removed there |
| `opus_unheard` | `(program, process key)` → session: the process that goes on with a thread's brain, until it is known to have been heard out (§4.10) |
| `opus_disks` | Where the athanor's disk is, a node of the hosting group or the home's own Locus, and the disk's identity and last checkpoint as its Locus last signed for them (§4.16) |
| `opus_disks_left` (`Home`) | The nodes that may have a folder or a disk which is nobody's any more, until each has none, with a revision that rises with each that is left there |
| `opus_files` | `(athanor_id, path)` → blob, size, digest, revision, and `source_scopes`, which is what whoever wrote it had read, `name_scopes`, which is what its name was chosen from, and `folder_scopes`, which is what the name of each folder on its path was, one after the other: the person's file tree under `data/` |
| `opus_file_trees` | Of an athanor's files as a whole: the last revision it gave, and the execution by which what its person accepted goes on while they are away |
| `opus_file_sweeps` (`Home`) | The offers that are open and the acceptances that are not complete, with when each is due, for whoever sees to them with nobody's rows entered |
| `opus_file_offers` (`Shared`) | `(shared_thread_id, offer)`: sender, recipient, name, size, original digest, snapshot blob, state, expiry, and `source_scopes`, which only its sender's queries find |
| `opus_file_receipts` | In the recipient's athanor: custody blob, state, chosen and issued path, completer claim, and `source_scopes`, the thread it was offered in |
| `opus_usage` (`Home`) | Memory usage aggregated by person, kind, program name, and day |
| `opus_usage_athanors`, `opus_usage_reports` (`Home`) | The athanors the home has and whose each is, without which nothing is counted; how far the report of each role was read |
| `opus_cursors`, `opus_parked` (`Home`) | Consumer cursors and parked records |

### 3.4 Events

The canonical event list lives in [arca.md](arca.md) §4.4: a record goes into the outbox only when a named consumer with a cursor must react, while a change that only wakes a reader raises Arca's in-memory signal. Opus emits four outbox records:

| Outbox record Opus emits | Consumers |
|---|---|
| `opus.run.ended` | `sanctum.run` withdraws its open cards; `aqua.work` delivers the outcome to the waiting turn; `aqua.memory` captures it and `aqua.memory.publish` publishes it |
| `opus.session.ended` | `sanctum.run` withdraws its open cards. A turn whose brain it was learns of the end from the session itself, not from this record ([aqua.md](aqua.md) §3.5) |
| `opus.schedule.fired` | `aqua.wake` for schedules bound to a thread. Schedules bound to a reagent start their run in the same transaction and emit no outbox record |
| `opus.webhook.received` | `aqua.wake` for webhooks bound to a thread. Webhooks bound to a reagent start their run in the same transaction and emit no outbox record |

Signal-only notifications (not persisted in the outbox): `opus.run.started`, `opus.run.events`, `opus.offer.changed`, and program status changes.

Opus runs seven outbox consumers:

| Opus's consumer | Of | Reaction, committed with its cursor |
|---|---|---|
| `opus.card` | `sanctum.card.settled` | Resumes or terminates the parked attempt |
| `opus.standing` | `sanctum.standing.changed` | Stops the runs and sessions that had begun by a standing when it was suspended or revoked; what began since it was given back goes on. Deletes what was said before by a right that was gone (`opus_notes`). Arms the schedule, webhook, or feed of one given back: due at the first time after that, unless its person has set it since |
| `opus.trigger` | `sanctum.standing.changed` | Deletes what is kept of a schedule, webhook, or feed whose standing was revoked for good, a bounded number of rows at a time |
| `opus.usage` | `sanctum.athanor.made` | Writes down the new athanor and its person, so its work is counted from then on (§4.14) |
| `opus.offer` | `sanctum.seat.changed` | Ends open file offers between people who no longer sit in the same thread |
| `opus.entry` | `compendium.entry.deactivated`, `compendium.entry.removed` | Suspends schedules, webhooks, and feeds that invoke the entry, whichever version they name. One that is active again by then changes nothing. Until it is heard, nothing starts all the same: a schedule, webhook, or feed is dispatched, and one given back is armed, only where the entry has an active version in that very transaction |
| `opus.purge` | `sanctum.athanor.purging`, `sanctum.shared_thread.purging` | Deletes every row and blob reference of the purged athanor—or a shared thread's offers, snapshots, and charge references—under Arca's `PurgeCap<'x>` for that scope: a deletion-only capability bound to the consumer's transaction that reads no content, writes nothing else, and requires no `SeatCheck`, so a shared thread with no seated members is still purged cleanly |

## 4. Core mechanics and invariants

### 4.1 Admission

`Runs::start` accepts `Admitted<RunStart>` and nothing weaker. A single write transaction re-verifies the standing, resolves `compendium::Entries::runnable`, acquires budget holds, and inserts the run and its first attempt. Dispatch occurs only after the transaction commits.

- **Written down for certain, or not at all.** A transaction that was refused for its time was undone ([arca.md](arca.md) §4.2): a statement of it was stopped, or it was not at its end by two seconds. The ones a run begins with are done again, five times at most and 100 ms apart, before whoever asked is refused: the Gate keeps what an owner refused, and the same key is refused so for good.
- **Single-person principal.** A run's principal is always one person in their own athanor—using their standing, vault, shares, and standing answers. Its cards go to that person regardless of what triggered the run.
- **Initiator tracking.** `started_by` records who initiated the run: the principal, or a standing belonging to them.
- **Defaults as they were.** The run's row keeps what its person had changed of the entry's defaults, and every host call of the run is held to that, its hosts included. A change made while it runs is of later runs. `run.get` shows it. The run has read what the defaults were written from before it does anything, and so has each child that starts with some.
- **The same build throughout.** The row keeps the digests of the manifest and the artifact. A host call, and a child that is handed over again, go on only while the entry still holds that build under its name (`Entries::began`).
- **Origin is informational.** `origin` (`interactive`, `programmatic`, `schedule`, `webhook`) is recorded for auditability and grants no authority.
- **Shared-thread questions.** A question asked beside a shared thread executes as a run in the asker's own athanor.

### 4.2 Run and attempt

Runs and their attempts follow explicit state machines:

```
run      admitted ─► running ⇄ parked(card) ─► ended(completed | failed | stopped | lapsed | uncertain)

attempt  assigned ─► attached ─► open ─► closed(complete | fail | exited | lost)
```

- **Generation fencing.** A run has at most one open attempt. Each attempt has a durable **generation** included in every host call and verified inside the transaction performing the effect; calls from an older generation receive `ended`.
- **Activation fencing.** Every host call also names its **member** (the issuing activation). On startup, a new activation closes the previous activation's open attempts as `lost` before opening its Gate.
- **A closed account.** A run and a session of a program each keep the place of what asked for them among the home's outbox records (`opus_live.record`, `opus_attached.record`). One whose person's account was closed after that goes on no more, also where the account is served again by then (`ExecutionFences::asked_by`, [Sanctum](sanctum.md) §4.7): a run is ended as `authority_ended` at its next host call, its first among them. A session ends before anything is started for it, as its process begins, or as somebody next uses it, and takes no place of one that is opened anew. Files that a person accepted are theirs from then on, and are put in their places once the account is served again.
- **The time a person takes is not the run's.** A run has the time its manifest gives it (`caps.limits.timeout`) for its own work. While it waits at a card its time stands still, and so does that of every run that waits for it, up to the root: once the card is answered, or ran out after its five minutes ([sanctum.md](sanctum.md) §4.10), each has what was left. Its runner counts that (`apps/locus/runner/src/time.rs`), and it knows of the wait by the answers to its own calls, `asked` and `pending`. A run that goes on beside it stands still for nobody. Nothing holds back what else the waiting run does meanwhile, so a run may use the time it waits. **It is the one clock a guest has for how long something takes:** `cyfr:host/clock`'s `sleep`, and WASI's monotonic clock with every wait on it, stand still where the run's time does (`imports/clock.rs`), so a deadline that a reagent sets itself does not give up on a person. WASI's wall clock is the real one.
- **How long it may wait.** All its waits together are 30 minutes at the most (`AT_CARDS_MS`), as long as the longest run may work, so that a run and its waits take no longer than a turn's hour, and a place at a Locus is held for no longer. The home hands out each run with a `deadline` that much past its own time, and a child with none past its parent's. No card is raised that would be open past the `deadline`, so a run that used up its own time is asked for no more once it waited for 25 minutes. Nor is one that would be open past the hour of the turn the run is of, as that hour stands when the run asks (`ports::RunReaders::waits_until`), since the run is over with its turn. In either case the run is told that nobody answered. A run that waited nearly all of that may lose some of its own time at the end.
- **What holds a run to its time.** Its runner ends it, and says by what it was over: its own time, which it names, its waits, or the run that called it. A runner that stops renewing its lease has its run ended by the home after 180 s. One that goes on renewing and does not keep its run's time is ended by Locus's service, `LOCUS_RUNTIME_WATCHDOG_GRACE_MS` past the `deadline`, and an hour and that grace after the start at the latest: up to 30 minutes later than the run's own time, since the service does not know of its waits.
- **Uncertain outcomes.** Every host call carries a retry class (`host_api.json`: `idempotent`, `keyed`, `outcome`, or `never`). After a crash, a `never` call's effect is recorded as unknown and is never retried silently. A run that its runner stopped is `uncertain`, but for one stopped at its time with nothing in doubt that it asked for, which is `failed`. In doubt is a request that may have been sent and has no answer, whether or not it has ended, a call whose answer was lost, and whatever a child of its leaves in doubt, one that was stopped at its work among them. A request that surely did not go out is none, as one whose connection was never made, nor is one that was answered with more than may be read, or one that waits at a card. A certificate that does not verify ends a request by the name that one sent and failed has too, so it counts as in doubt. The runner decides it once, as it closes: the home, and the run that waits for this one, go by the same close. What the home knows of a request stays known, whatever its runner could not tell.
- **What its person did not allow.** As a run ends that returned nothing it was asked for, its row keeps what its last guarded call came to, where that was their no or no answer (`Runs::not_allowed`). The turn that asked its model by that run says so, and not what the reagent made of it: nobody asked the provider.
- **What a reagent failed with.** Why a run `failed` whose reagent did is one sentence of the home's, that it did not finish or that it ran out of time (`run_timed_out`), and after it what was said of it: at most 400 bytes of what its runner closed it with, without what nobody sees, and quoted as JSON. A reagent can have a part in that, so it stands as what was said on every surface and never as CYFR's word, and nothing in it can end the quotation.
- **A returned error.** A run is `completed` when its function returned, whatever it returned. Where the version that ran declares that its function returns a `result`, `answered` says which case it was, `ok` or `err`, decided once as the run closes; `run.get`, `run.list`, `run.stop`, `run.events`, and `runs.changes` all carry it, so a reagent's own refusal is told apart from work that was done. What a function of any other type returns is no case, however it reads.
- **What it was called with.** The beginning of a run's input, 4 KiB at most, is kept with it and told to its person alone: whole by `run.get`, and its first 200 characters among other runs. A turn is told none of it. A run that a turn started, and every run that one asks for, keeps the turn's own thread in place of its input: what a turn calls with can be what others said in a shared thread, and would outlast its person's seat there.
- **Retention.** Opus's own sweep looks every 30 seconds, for up to 2 seconds, after each tree whose root has ended (`kept.rs`). Each person has their turn, a piece at a time, so that what one ran puts off nothing of another's; those the home knows are gone through 64 at a time. First the tree lets go of what it worked with. It then waits until nobody has its end to read any more: every consumer has passed the `opus.run.ended` records of its runs and none has one parked (`WriteTx::is_owed`), and no turn waits for it (`ports::RunReaders`), however long the home was off. For ten minutes more it is `told`: whoever was just told of the end may still be about to read it or to say that they wait. It is kept for 30 days from when nobody had it to read, as long as a call's key is known, unless quota pressure removes it earlier ("Giving way", below), whether or not its person starts anything more; where somebody has its end to read again by then, it waits as before and its 30 days begin anew. Then no read shows it, and its events, inputs, outputs, uncertain posts, and schedule occurrences are deleted in pieces of at most 256 rows, of whichever kinds they are, and at most 1 MiB of events, inputs, and outputs, except that a single row with more goes with no other bytes in its commit. Each piece is a commit of its own that the next goes on from. The sweep enters a person's rows as an execution open in that transaction alone; what is of a person the home lets in no more is tried again each hour, and of a tree that is `told` every ten minutes. A schedule, feed, or webhook names the run it last started only while that run is kept. What is kept of a tree is charged to its person's storage by one row in `opus_kept`: what its runs were called with, the changed defaults among it, said, and returned, counted once as the sweep first has it over, and given back in the commit from which no read shows it. Runs from before a home kept such rows are counted in the same way after it opens.
- **Giving way.** While a person stores more than they may (`caps.athanor_bytes`), the sweep has their finished trees go before their 30 days are up, before it looks at anything else of theirs. The order their ends were first written down in, whatever a clock said, decides which goes first, and when it was last read whether it may go: none goes that still runs, whose end somebody has yet to read (also where a consumer gave up on that record), that a turn waits for, or whose end was told or any of whose runs was read by `run.get` or `run.events` within the last ten minutes. Readings hold a tree for no longer than an hour from the first of them, whichever of its runs each is of and however far apart they are; then it goes in its turn. One is a first again once nobody has read the tree for an hour. The same holds where its 30 days are up, which a reading puts off by so much and does not begin anew. The home keeps in memory who read what, so in the first ten minutes after it opens nothing gives way and nothing whose time is up goes. A home that starts anew more often than that frees nothing until it has run for ten minutes. As many go as bring the person back under their limit, each with what it was charged for in the same commit. What is charged for or staged and not in place yet counts for nothing there, as it may come to nothing. What can go takes no room from their files (`yields_bytes`), so a file is refused only once no finished run is left that can, and the person is over their limit until the next round of the sweep where a file needed that room. What each person stores is added up in a read of its own, and one of whom it does not come in time is passed over until the next round. No start is refused for storage. While the Gate still holds the call's idempotency key (or the caller supplies a `first_at` past retention), a repeated `run.start` whose run is gone starts nothing and is refused as `answer_lost`; once the Gate's record has expired and no aged `first_at` is given, the key is free again ([Sanctum](sanctum.md) §4.12). A person without a limit is touched by none of this.
- **What a tree says.** The events a tree stores come to 16 MiB in all, counted as they are stored, after masking and with the home's own. A tree with more to say ends there: its root is `failed` with `said_too_much`, and the runs under it are stopped, whatever its guest does.
- **Call refusals.** The runner closes a call refused at the JSON boundary with a closed reason. Opus records it and names it in `run.get` and `run.list`, and Prism pairs it with what the caller can do next.
- **Settling.** `core::close` terminates a run's descendants and releases all holds inside the same transaction that commits the terminal outcome.

### 4.3 Budgets

Five limits are told apart, and none stands for another. The capacity ceiling and the depth cap are types of Prima's ([prima.md](prima.md) §3.4):

| Meaning | Set by |
|---|---|
| Resource limit (`max_memory_bytes`, `timeout`) | The manifest's `caps.limits` |
| Platform ceiling: the maximum any manifest may request | The release |
| Capacity ceiling: concurrent work allowed on this machine | The operator |
| Depth cap: maximum nesting depth for `invoke` | The release |
| Invocation budget: children, 4,096 emits, four fetches, eight redirects, and one sleep | The root run |

Holds are accounted against the root run, so child runs spend from their root run's budget.

### 4.4 Host calls

Every import in `wit/host.wit` arrives as a host call on an open attempt, over the home's stream to its Locus (§4.11):

| Import | Host calls (`host_api.json`) | Opus decides | Card when uncovered |
|---|---|---|---|
| `http.send` | `egress_pin`, `take_rate` | Manifest egress, rate limit, and private-address policy; resolves and pins address | `Line`: address |
| `http.send` with `connection` | `attached_fetch` | Same as above, then the attempt, the credential, and any share it was allowed by, read again in the transaction that records it as sent, then `Custody::send` | `Line`: credential at its address |
| `storage.*` | `storage` | Manifest paths and actions (`replace` needs both `read` and `write`); bytes routed through Arca | `Line`: path and act (`replace` is a write) |
| `secrets.get`, `secrets.token` | `secret_get`, `oauth_token` | Need or provider is declared and disclosable | `Line`: secret, per call |
| `events.emit` | `push_deltas` | Payload size, emit budget, masking, and sequence numbering | None |
| `ask.ask` | `question_ask`, `question_wait` | Action is listed in the manifest's `asks` | `Ask`, always |
| `invoke.run` | `admit_child`, `release_child` | Declared dependency, depth cap, and budget; spawns child as its own run. A child that names a credential is refused | The child's own, asked by it through all that it was started by |
| `invoke.tool` | `tool_call` | Refused, and the run's events say `tool_undeclared`: a manifest has no way to name an operation *(Not built yet)* | None |
| `clock.sleep` | none | Enforced by the runner itself, one active sleep at a time | None |
| lifecycle | `attach`, `renew`, `fetch_artifact`, `complete`, `fail`, `runner_exited`, `record_denial` | Fence and generation | None |

**What a guest is given besides.** A runner calls a function with the call document that the assignment's digest is of: `function`, `args`, and `defaults` where the version has any. The guest finds those defaults in its environment as `CYFR_DEFAULTS`, one JSON object. The environment holds nothing else, and none of it is ever a secret: a credential is attached to a request or asked for by `secrets`, and reaches a run in no other way.

Any call outside the manifest's declarations is refused without prompting and recorded.

**A write that depends on what was read.** `storage.replace` names the SHA-256 of the bytes the guest read, and writes only where the file still holds them. Opus holds it to that before anybody is asked, and again in the transaction that uses the person's answer and writes. Where the file holds something else by then, or is gone, the guest is answered `none`: the file stays as it is, nobody is asked, and a yes that was given is not used. The same bytes saved again are no change. Whether a file holds something is a thing learned by reading it. So this is answered only to a run whose last answered read of that path was allowed and made, by its person's yes or a standing answer, as the read's own line says. Any other run is refused (`storage_denied`) with no card and told to read the file first, and one that is refused a read has to be let read the path again. What the file drew on joins the run's `read_scopes` whatever the answer, and so does what is written over it. `storage.write` replaces whatever is there: a person who was asked about it is asked again where the file changed meanwhile.

**What a guest is told of a call that came to nothing** is one of three (`cyfr:host/types.error`), and a guest asks again by it:

- **`storage.*`** goes by the class of the home's refusal, through Prima's one mapping (`Class::guest_case`), and each case has a shape of its own on the wire, which the runner reads back (`guest_error.json`'s `cases`). `refused` is a call of which nothing was done: the home would not or could not decide it, its attempt was over, or it ended while its person was waited for. `failed` was begun and could not be finished, such as a read of a file whose bytes are gone or do not come from the disk, or an append behind one, or it met an outage once what its person allowed was used up, also as the home writes down what a run has read, before it is told any of it. An outage before anything was begun is `refused`, a transaction that took too long among them. `uncertain` had no answer, or one that nobody can vouch for.
- **`secrets.get` and `secrets.token`** are `refused` for what the home could not do until the transaction that uses up the person's yes has committed: nothing was begun and no yes was used up, and the next call is asked about like any other. From then on whatever it comes to is `failed`, also where the teller will not show the credential or the provider no longer renews the account: the token may be under renewal by then, which can use up the refresh token, and the person is asked anew. The message says so where they have to connect the account again. Whether that transaction committed can itself be unknown, which is `uncertain`.
- **A request with a `connection`** is `failed` in the same way once its person's yes is used up, where its account is not renewed, or its credential was taken back or changed while the host was looked up. It is told as one error frame, as a request that Teller did not send. An address the home does not send to is `refused`, whenever that is found, as it is for a request without a credential.

**Cards belong to Sanctum.** When no standing answer covers a guarded call, Opus asks `sanctum::cards` to raise a `Line` card (or an `Ask` card for `ask.ask`) with the call facts (attempt, call, the code that asks, and requested action) and parks the attempt on the returned card ID. Sanctum formats the card, streams it on `system.cards`, and settles it via `system.settle` after verifying the answering surface. Opus resumes on `sanctum.card.settled` and re-reads the answer inside the transaction that performs the call. An unwatched run terminates as `lapsed` at an uncovered line, while its card waits for its person. The next one whose card would read and cover the same ends at that very card.

### 4.5 Egress

- Opus resolves a hostname only after policy permits it, and pins the resolved IP address. What is known of a host as it is written is judged before its person is asked, and nobody is asked about a request that is refused all the same: that it is an address itself, in any spelling a lookup reads as one (`127.1`, `0x7f000001`), or `localhost` or a name below it. A name below `localhost` that the operator listed is looked up as any other, and `localhost` itself is reached by nobody, listed or not. The run's events say `private_ip_blocked` of such a request, as of one whose name leads to such an address once it is looked up, and either counts against the run's rate. A tool server at such an address is refused before its card is made (§4.9), and so is a program's key for a provider there. Every HTTP redirect triggers a fresh policy check and a fresh address pin.
- Resolved addresses are judged by Prima's single pure function, `net::judge`, exactly as specified in [prima.md](prima.md) §4 and [SECURITY.md](../SECURITY.md). Unspecified, loopback, link-local, multicast, broadcast, documentation, cloud metadata, and the home's own control-plane ranges are **always refused** before any allow rule: neither a manifest nor a person's answer can admit them. Private or unique-local addresses pass only when listed in the operator's policy (`CYFR_PRIVATE_EGRESS_TARGETS`); no yes ever widens that list.

### 4.6 Credentials and masking

Opus never holds a `Secret<T>`.

- **Attached request.** The manifest's `attach` says where in a request the credential goes, and a credential fits only where it is bound to go there. The card shows that place. Opus calls `Custody::send` with the vault entry, pinned address, and request, and names no place. Teller verifies the destination, attaches the credential where its binding says, sends the request, and streams back the masked response.
- **Disclosure.** Opus commits the attempt's credential-holder flag first, then calls `Custody::disclose` for the key its runner named, with the Locus's signature for that. Teller returns the secret sealed to that key as the answer to this one call, and Opus relays it unopened.
- **Credential-holder restriction.** Once an attempt becomes a credential holder, it may invoke no further reagents or tools.
- **A request's card.** It names the host, with the scheme and the port where they are not HTTPS and 443, and the page: the path to its last letter, and, where a query stands behind the `?`, that one does and never what it says, since a query often holds what nobody should read. A paired chat is told the same. The path is on the card for as long as that waits, and is written down nowhere else. A credential that the attempt was shown is on no card. A request that carries none of the home's (`egress_pin`) is asked about all the same where its path holds one, and the card says that the path is not shown. One that has a credential attached (`attached_fetch`) is refused for it, since that credential has a place of its own, and so is either with one in the host's name. The card of an attached request says which kind of request it is as well. The other does not name its kind when it asks, and its card says nothing of that.
- **Masking.** A credential holder's emitted events, and what it returned or failed with, pass through Teller's mask stream before storage. What it failed with does so as it came, and once more without what nobody sees. Where the mask cannot be had, nothing of them is kept: the run says so of what it returned, and nothing but the home's own sentence of what it failed with.
- **Files.** Before the person of a credential holder is asked about a write, Teller looks through what the run brings, and nobody is asked about what holds a credential. Where that is added to a file, Teller looks through where the two meet after its person was asked, and before any of it is stored: through the 49,151 bytes on either side that one form could be in, the longest form a credential may have less one. What stood further back was looked through when it was written, or is not of this run. Where masking would change what was looked through, the write is refused as `storage_denied`, nothing is stored, and the run's events say `file_holds_credential`. A file is not masked: that would break one that is no text. Where Teller cannot look, nothing is written. This holds the whole value in each form Teller looks for, wherever pieces of it meet in one file: a first piece that stays, halves in two files, and a value the run encodes itself are outside it.
- **Recipient-only sealing.** Opus has no key that opens what it relays, and Teller seals to none it could name itself ([teller.md](teller.md) §4.6). A program's environment goes the same way, to the key the backends service greeted the home with. An environment that has no credential in it is sent as it is: nobody's secret is in it.

### 4.7 Reading across scopes

A scope is either an athanor or a shared thread. Each run tracks `read_scopes` and inserts a scope before bytes from it reach the guest: a storage read adds its athanor, and a tool response or child run result adds every scope it drew on.

- Writing into a shared thread whose seated members cannot all read every scope in `read_scopes` requires explicit consent first via Sanctum's `Line` card naming both. Both the principal's own athanor and another shared thread with different members count as such scopes.
- The check is re-evaluated at the point of effect: the write commits as the principal under a `SharedTx<'_, 'x>` with the `Cleared<'x>` produced by `sanctum::Flow::clear` in that exact transaction over the live seat set. A lost seat refuses the write. **Someone who joined since the prior answer widens the audience, requiring a fresh prompt; someone who left only narrows it, requiring none** ([sanctum.md](sanctum.md) §4.11).
- The underlying rule is a single pure function, `prima::flow::wider`, which `Flow::clear` applies to what a turn writes where others read. A run writes nothing there. A run starts with its person's athanor and with everything that whatever asks for it has read: a child run with its parent's `read_scopes`, and a run that a turn starts with its turn's. It starts with all that its entry was written from as well (`Runnable.sources`).

### 4.8 Schedules, webhooks, and feeds

Each trigger stores its own `standing_id` owned by its person (and no permissions of its own); [Sanctum](sanctum.md) owns the standing row. Each acts inside its person's athanor and stops when that trigger's standing is suspended or revoked (including when its person leaves or is denied, or on declared restore; disconnecting an unrelated chat channel does not kill schedules the person created). Opus cannot read Sanctum's tables directly; instead, it claims a fire or delivery only inside a transaction where Sanctum—taking Opus's `&WriteTx`—confirms the standing is live via `sanctum::Standings::hold(&tx, standing_id) -> Result<StandingLive, Refusal>` ([ARCHITECTURE.md](../ARCHITECTURE.md) §4.4). Suspending a standing therefore requires no writes to Opus's tables.

- **What is set says what it was written from.** A turn writes a title, a note, and what a reagent is given from all it has read, so `schedule.set` and `feed.set` keep the turn's `read_scopes` with them, in the same transaction, and nothing for what a person sets. What was there before stays among it whatever is said anew, and a turn that pauses one, or has it go on again, is among what that is from. Whoever is told of one, by a list, a change, a change that is asked for again, or a refusal, has read that, and whoever is told that a list goes on has read that of the next. A run it starts begins with it, and the note it says carries it into its thread. A webhook is a person's alone to set.
- **Schedules.** `core::next_fire` is pure. Fires are tracked as unbroken `due_at` spans so no time fires twice across clock steps; a reagent target starts a run directly, while a thread target keeps its note in `opus_notes` as it is at that moment and emits `opus.schedule.fired`, so a later edit changes nothing of what was said (`Opus::take_note`). A due time and a note are of the revision of the standing they were made by (`opus_armed`, `opus_notes`): once that was suspended, the time is not claimed and the note not said, though the standing was given back before anybody looked. A due time that an older release left names none. It is not claimed as it is: the home arms it as it opens, at the very time it has, once `opus.standing` has heard all there is of that standing. Nobody has to set it again. A fire that an older release told, and that nobody had taken yet, has no words kept with it and is not said. Missed fires collapse to one; scheduled times fire even while an earlier run of the same schedule is still active. `cyfrd` reports the earliest `due_at` so a hosted home can be woken on time ([enterprise.md](enterprise.md)). A person has at most 128 schedules, webhooks, and feeds together, and every one that is saved counts, paused and finished ones too (`trigger_limit`): one is deleted to make room.
- **Webhooks.** Opus alone owns delivery deduplication and receipt. Emissary reads the request body within its size bound and calls `Webhooks::receive` without keeping any delivery table. Opus verifies the MAC over the raw bytes through `sanctum::Custody` before opening a transaction, then runs one transaction containing `Standings::hold`, the `opus_deliveries` insert, and either the run start or `opus.webhook.received`. A repeated delivery ID trips the unique constraint, returns `Already`, and performs no side effect. The MAC does not cover the ID, so the same body under another ID is another delivery ([SECURITY.md](../SECURITY.md) §1.3). Only headers listed in `wit/host.wit` are forwarded. Nobody signs for a webhook that is not made: how its deliveries say who sent them, what it starts and that there is room for it is judged before the card by the function that makes it, and what they are signed with by Sanctum.
- **After a restore.** Every standing starts suspended, so nothing fires and Opus notifies no one. The `News` card belongs to Sanctum and is presented only to its subject.
- **Feeds.** A feed binds a reagent function's output to a declared stream, governed by `feed.json`. It runs one at a time, and what a run returned is kept in the transaction that ends the run, when it fits the shape the feed declares. It stays with the version of its reagent that was in use, or named, when it was set, whichever is in use later. `feed.list` answers when a feed last kept a result and what its last run came to (`came_to`), so that one that keeps nothing any more is not shown as one that does. A run that asked its person ends as it asks (`lapsed`), and waits for them in its card; one that is no longer kept is `gone`, and `unstarted` is only where none began. Setting a feed otherwise stops the run it has.
- **Changing a schedule or a feed.** `schedule.set` and `feed.set` replace the whole of one from what `schedule.inspect` or `feed.inspect` answered: everything it is set to, with what it is given and the version a feed runs, the revision that goes back as `seen`, and whether it is paused, which goes back as `seen_paused`. Whoever changes it gives it another revision. Both are held to in the transaction that changes it: a form that is older, or that told its person it is paused when it goes on by now, is refused (`schedule_changed`, `feed_changed`), and so is one that would end a feed made anew under the same name. What is so already changes nothing, whichever revision it names, so the same call is safe to send again. A schedule keeps the time it is due at unless its time is what changes, also one that has come and that nobody has started yet. A change of a feed clears what it last returned. `exact` says whether every number it is given comes back from whoever keeps numbers as doubles: a page changes nothing that does not.
- **Pausing and resuming are said alone.** `schedule.pause`, `schedule.resume`, `feed.pause`, and `feed.resume` say whether one goes on, and `set` never does: a change of one that is paused leaves it paused. A pause only takes away (`reduces_authority: true`), so neither a spent allowance, a depleted disk, nor a function that is gone refuses it. Whether one is paused is read from its standing: a single time that passed in a pause is paused, and not over. It is not resumed: its person gives it another time first (`schedule_over`).
- **What a turn asks for is shown whole.** Its person is asked about each ([sanctum.md](sanctum.md) §4.10), and the card has what is started, what it is given, the shape a feed holds to, and what becomes of its last result. When a schedule starts stands there in words, with its zone and the line after it, where the line says no more than a time of every day, of Monday to Friday or of one weekday, or a minute of every hour (`fire::often`); any other line stands as it is. A note that names no thread is for Today, a place of its own: an answer for good to it holds on every day, and none that was given for some day's thread is one to it. `schedule.set` takes no Daily thread by its ID (`thread_of_a_day`), but leaves one that was set so where it is. Before one goes on again it has all of what goes on. A yes to pause or resume is to that one as it was set, at the revision its standing had then (`Standings::revision`), and one for good is for that one alone, not for whatever has its name later. What has no room on a card is asked of nobody and refused (`line_not_shown`): its person sets it themselves.

### 4.9 Outside tool servers

A single MCP client serves every external tool server, whether connected over a URL or via a program speaking MCP. Tools are exposed only after `ToolProxy` resolves them at admission. Authentication tokens live in the vault and are attached by Teller; URL tool servers without a credential are dialed by `cyfrd` through `sanctum::OutwardHttp` under Prima's address policy. An answer that goes past a bound on its bytes, values, or depth ends the wait for it at once, whether the reader or what carried the answer counted it: a use says that the server answered more than CYFR reads, and stays uncertain, since the tool may have acted. A program that answered so goes on for its other callers, and one whose line outgrows what a line may be is ended ([locus.md](locus.md)).

`toolserver.update` replaces the whole of a server. What a person changes begins from `toolserver.inspect`, which answers its address or program, the credential attached to it by its entry with its header and template, the tools it may offer, and its revision.

Nobody signs for a server, or for a program (§4.10), that would be refused once they had. `Definitions::shows` asks before the card is made what the change is made by afterwards, through the same functions: the name and that it is free, how many there may be, how the rest is said, a server's address or program, and, through `fits`, whether Sanctum would give it each credential it names, and of a bundle whether the field is named.

- **Revisions.** An athanor gives each new revision once, to one program, server, schedule, or feed (`opus_definitions`). Pre-existing schedules and feeds from an older home start together at revision 1, and every new or edited one takes a higher revision from `opus_definitions`; one that is removed and made anew under its name therefore gets a higher revision, so nothing that was opened or signed for the first changes the second.
- **What the card shows** (`sanctum::Definitions`): each tool the change lets in, whole, between quotes and as a fact of its own, before those that were let in already; "Every tool it offers" where none is named; that a credential is sent alone where nothing stands around it; and the tools, the address or program, and the credential with its header and template as they were until now, each where the change makes it another. A credential that is given again after its person took it back says so.

- **Asking what it offers.** Each time a server is asked has a number in its rows (`opus_tool_asks`), given in the transaction that finds the server and the program it is, and is of those alone. What comes of it is kept unless something of a later one is kept already, so of several at once the last stays, and one that comes to nothing costs no other its answer. `toolserver.check` goes by those rows alone: it reads them each second and before any refusal, and answers once its own asking or a later one was kept, or as `server_changed` once the server is another. An asking hears its server for 15 seconds at most, and what came of it is kept and answered at once after that. A program that has not answered its greeting by then is kept as failing for `starting`, and is asked again as any that fails: it may take five minutes to start. The commit that writes down that it ended by its own fault, or was given up, makes that `program`, whether or not anybody waits. One that was given up stays so while it is started once more, until it answers or its person changes it. How a server was greeted is what whoever began that last found, for a look or for a use of a tool: one that ends late neither puts its own session in the place of a later one nor clears that.

Disconnecting a server takes back every answer about its tools with it, withdraws the cards that wait on them, and ends what was allowed once and not used (`Cards::removed`). Whatever is connected by that name later is asked about as any. What runs of the program behind a server, for its tools, ends once no other server is that program, whether the server was disconnected or is somewhere else now. The program stays, with its folder.

### 4.10 Programs

A program is a user-defined command in an athanor that runs inside Locus using one of three communication ways:

| Way | Wire | Driver |
|---|---|---|
| Terminal | Backends session stream | none |
| MCP | Opus's MCP client | none |
| Brain | Brain wire (`brain_wire.json`) | `cyfr-claude-code`, `cyfr-codex`, `cyfr-acp` (Antigravity, OpenCode, Grok Build) |

The driver table lives in `apps/locus/keeper/internal/drivers/drivers.json`.

A program that names hosts may ask for others, and sees only a name there is not. Locus says in the answers to `recv` and `output` which hosts a process asked for by name and did not reach, and why (`refused_hosts`): it is none of the program's, or it has no IPv4 address. Opus keeps the last 16 of a program until it is changed, also once its sessions have ended, for as long as the home is open, and `program.refusals` tells them to its person with the reason of each, and with the program's revision they are of: a session of the program as it was before was refused none of them. The answer that opens a session says which revision it runs, for as long as the program is at that. It is offered on the `external` plane alone: a refused name is text the program chose.

Aqua's use of a browser is *(Not built yet)*. A row of `opus_programs` whose `way` is `browser` is listed with no way: it is neither opened nor changed (`program_no_use`), and its person removes it.

- **Definitions.** `program.update` replaces all of a program but how it is used, and begins from `program.inspect`, which answers all of it with its revision (§4.9). A program without a list of hosts may reach every public one, and its card says so: an empty list does not read. The card of a change shows each variable, key, and host once: what is new first, a changed command too, then each credential that is given again after its person took it back or changed it, under whatever name, then what stays. Behind that it says how each part that changes was, with what a person wrote there between quotes: the text or credential of a variable, the credential and address of a key, and the names of those that are gone. That is shortened where the card has no room for it. What cannot be run as it is written is refused before anyone signs; whether each credential may be given is decided as it is given.
- **Typing at a terminal.** `program.session` opens a program's terminal and ends any session of a program, each recorded and under a key. `program.input` gives the terminal what is typed there and its size. What is typed may be a secret, so it is not recorded ([SECURITY.md](../SECURITY.md) §1.3); it is none of its person's calls of a minute, and is never sent a second time, so a lost answer is `uncertain`. Each session takes 1,200 such calls and 4 MiB in a minute (`TYPED`), and refuses what is past that with `rate_limited`. The session is looked for in memory first: of one that is not their own and goes on nothing more is asked, neither of a row nor of what was brought, and whoever names it is told that it has ended (`session_ended`), whether it did, is somebody else's, or never was. Who may type is then asked at every call, as it is for any other act on the session, by a read: a key that is pressed waits for no writer. The size that was told last holds, whoever told it, and `program.output` says it to nobody.
- **Installing.** `program.install` has a brain's driver run its program's own updater, or its maker's installer where the program is missing, for the program at the revision its person saw (`program_changed` for any other). What it runs is its maker's and not what the person signed for, so its process is opened `apart`: it has the folder the program keeps and the hosts it may reach, and no work folder, packs, variable, or provider key. That asks for no fresh signature: any session of the program may replace the code in that folder already, with the same hosts, so installing gives nobody more. A program without a kept folder has none (`program_keeps_no_folder`). It answers what came of it, with the program's own words apart. One that failed may have left another version in the folder all the same, so the answer names the one that is there now, where the program does. A person signs in to such a program at a terminal that runs its maker's own sign-in (`sign_in` in the opening, with the revision they saw, held to the same rules in the transaction that opens it), beside the terminal every program has. There is one such sign-in of a program at a time: another that is still open, as of a page that was loaded anew, ends in the transaction that opens the next.
- **While it is being installed** the home knows that by itself: the installation is a session it holds, in memory alone. It goes on until Locus says that its process is gone, whatever it said by then and whoever gave it up, since what runs there writes in the program's folder. `program.status` says `installing` until then, also as a program is brought up to date, and asks the program nothing. Nothing else of the program begins: a question, another installation, a terminal and a brain are each refused (`program_being_installed`) in the transaction that would open it, so none slips in between. A turn that was to think with it ends, and its thread and the chat it came from say by the program's name that it is being installed or updated, and to write again after that (`program_installing`, `thread.yaml`). What runs of the program as somebody has it installed writes in that folder too, and the same transaction decides on it. While somebody is at its terminal, or a turn has it, the installation is refused and ends nothing, also where either is only being opened (`program_in_use`, which says what helps). What rests and each question to it are ended, and the installer is handed out once Locus says that every process there is gone, within the time that the installation has; called off meanwhile, it is over at once. Whoever asked is told that it is being installed. It is the home that installs it: the work is a task of its own (`opus.program_install`), and once its session is open it goes on by that session's right and not by its caller's. So whoever closes the page or the app that asked for it, or signs out, ends nothing of it. Its answer comes once its process is gone, or 30 seconds after it was done where Locus does not say so. It ends with the program, with its person's place in the home, as somebody closes its session, or with the home, which waits for none of it. Of one that the home's own end cut off nothing goes on: the program is asked again, and says what there is.
- **Asking how it stands.** `program.status` and `program.models` ask a brain's driver, as the person's program is defined, in a process of its own for some seconds. They need no signature, and are recorded as `toolserver.check` is, since each starts something.
  - **What a question does.** It runs the program for some seconds with its own folders, the one it keeps and its person's `/work`, in which it may write as at every turn: it renews its own sign-in in the one it keeps, and a credential of its person's vault that has run out is renewed for it as for any use. It asks no model, since what it asks a provider with a key of its person's may only be read there (`GET` below its models), and it is listed nowhere.
  - **Who has the answer.** Whoever asks the same of a program while it is being asked has that answer, and no second process starts: fifty at once are one. What is the same is the program, its revision, and what was last done to it: it was changed, emptied or installed, or somebody was at its terminal. Each of them is let in once more, by their own right, as they are given it, and it is still of the program as it is then. Where that became another meanwhile it is asked anew, once, and after that they are told that it was changed (`program_changed`). A refusal is for the one who asked, the program's own too, and the next of those who wait asks for themselves.
  - **What holds somebody back.** Each is one of the 16 sessions a program has at the most, for which a brain at rest makes room and a terminal that somebody has open does not, and one that ends badly holds the program back as any does. All of it has one time, which its driver has for it and a minute: the wait for room, and for whoever asked before, counts too. One that says nothing until then is given up (`brain_silent`), which says nothing of how the program stands. To whoever looks at the program a question is no session: its row says that it is there for one (`once`), it takes the place of none that ended, `program.list` leaves it out, nothing signals that the program changed, and the row goes as the session ends.
  - **What a program says has one way to a person** (`core::told`): why it did not do something, here and as it is installed, what its models are called, and its plan. What a terminal reads and nobody sees is taken out of it, then every credential that its spelling tells, by the header it stands in among the rest (`prima::net::is_credential`, which Teller goes by too), and every mail address is masked in all of it, and only then is one line taken and cut. So no cut and no line that is left out takes away what said that the rest is a secret. What is used and not only shown, a model's id or a plan, is told as it is or not at all. A bare key that nothing stands before, and a name, are words like any other and are not known for what they are. Its record keeps none of this.
  - **A list of models waits for nothing after it.** A driver of a program that names its models only in a session makes one of its own, answers with what that says at once, and has the program delete the session after. Each driver gives its program 15 seconds, and says then that the program did not list its models in time (`models_wait_ms` in `contracts/vectors/brain_wire.json`).
  - **A refusal keeps its kind** (`why`). Its driver says by itself that the program needs a sign-in, is missing, too old, or cannot be run, and a page offers what helps by that and never by the program's words.
  - **What is offered** is what `program.install` would do: nothing for a program that keeps no folder, whatever its driver says. `revision` says in both answers which program it was.
- **Signing in is done in the program's own terminal.** `program.session` with `sign_in` has the driver put its program in its own place there, by the words its vendor documents for a login, and nothing of CYFR reads what is said. Antigravity's login leaves out what it asks a person first, its colours, its terms and whether it trusts its folder, so its sign-in is its own start, which leads through all of it. That one does not end by itself: its person closes it.
- **Which account it may be signed in to.** Some programs cannot say whether they are signed in, and none is asked as whom. So the home keeps what it knows by itself: how often whom the program is signed in as may have become another (`account_no`), one more in the commit in which the program is changed, its folder is emptied, somebody leaves its terminal, whatever they did there, or a turn ends since the program said that nobody is signed in (`Programs::is_signed_out`). While somebody is at its terminal there is no number at all: they may sign out there at any moment, and nobody hears of it. What was seen of the program at one number says nothing of it at the next, and no clock is asked. `Programs::account` answers it to Aqua, beside which program it is, so that one that is made anew under the same name is another too. Aqua says by it since when a crew member's answer counts ([aqua.md](aqua.md) §4.8). A credential of its person's vault that is given another value is not in it.
- **Sessions.** Each session belongs to one person on their disk and carries a durable generation; calls from an older generation are refused. One that waits goes on across its VM's sleep only by its Locus's word that the VM is the same (§4.17).
- **A brain is heard out, or whoever goes on with its session is told that it was not.** Another session of the program's may write to one at any time: as it rests, or in the middle of a turn. Where the program says so, its driver tells it before anything that may follow from it (`written`, `BrainSaid::Written`): Claude Code says each message to a session as its model is given it. The home takes the careful side where nobody says so: a program that began something by itself as it rested (`woke`), and one that calls before it took a post of its work, may have been written to, and a driver says the same of a call it cannot place. `opus_unheard` names the process of a thread's brain from before it is asked for, in the transaction that writes its session down. The row goes with an end at which nothing was left to hear: the program waited for its next work, or for what a call came to that it made for the home, had begun nothing by itself, all it said was read (what its turn could not store goes back as unread, `Brain::unhears`), and it ended by itself or was ended here; or its program was never asked to begin, which leaves the session as it was. Any other end leaves the row, and the next start on that session says so (`BrainBegan::unheard`): the program woke at rest, its turn was stopped, what runs it started again, or the home closed on it. Nothing has to be written at such an end, so none is forgotten where it cannot be. What reaches a program at rest in the very moment the home ends it, before its driver said that it woke, is known to nobody.
- **A brain goes on with the session it was started on.** A driver that is started on a session of its program's answers with that one, by its name, or that it is gone. One that answers with another, or with a new one in its place, has broken the wire: the program is ended, and the turn is told that it failed.
- **A start that is cut short.** Everybody who asks a server of tools that does not run waits for one start of it. Where that ends by no fault of the program's, as when the program is changed or its service starts again, it is made again of the program as it is by then, wherever the start stood, also while it waited for the greeting to be answered or told the program that it may begin. So whoever asked before a change costs whoever asks after it nothing. It is started three times at the most for one greeting, and whoever asks waits no longer than for any answer. A program that ends by itself as it starts is not started again for that asking.
- **Errors.** What a server of tools wrote to its standard error comes from Locus with the word that its process ended (`recv`): the last 8,192 bytes, masked, so it is of that process and of none that began since. Of a program that is given a credential it passes Teller's mask for the session too before it is held, and where that fails nobody is shown it (`unshown`). It is held in memory for `program.errors` until the program ends by itself again, is removed, or this CYFR stops. Of a program that keeps a folder Locus says its size alone.
- **Kept folders.** `program.folder` says which folder a program keeps now and how much is in it, as Locus measured it while something of the program as it is now runs, and never what. `program.empty` takes that folder's id back as `seen`, so a second one of the same leaves the next folder alone. It ends the program's sessions and gives it another folder, forgives how it ended before, and is done though the disk is nearly full; the folder it had is removed at Locus afterwards. A full one is run in again once it was emptied or given more room. A kept folder belongs to the person inside Locus and is accessed by the control plane only for snapshot and restore; a program's own sign-in state lives there.
- **Provider keys.** A brain's definition may name, for each provider (`anthropic`, `openai`, `xai`), a vault entry and the provider's base address (`keys`). Its person signs for the pair, as for a tool server's credential, and the entry need not be disclosable. One whose methods and paths hold nothing by which a model of that provider is asked (`Provider::asks`) is refused (`credential_asks_no_model`), on the page and by the home; where they hold some of what a program asks it, the card that its person signs says which, and so does that of a replacement. `programs/keys.rs` passes on what the program asks:
  - **The program asks its driver.** The driver is told the providers' names alone. It listens on `127.0.0.1` under a token drawn for that driver process, and starts the program with that address and token by the program's own documented setting (`internal/drivers/keyrelay`; the variables each driver sets are in `drivers.json`). A caller without the token is turned away. The status says `account: key`, so a sign-in in the kept folder is optional.
  - **Opus decides each request.** The driver passes on a method, a path, headers, and a body, and never a host. Opus takes only the methods and paths by which a model is asked or the models are listed, drops every credential and framing header, and appends the path to the address that was signed for. It finds the session, the definition, the standing answer, and the entry good in one transaction, resolves and pins the host, finds all of it good again, and calls `Custody::send`. What comes back is masked by Teller and streamed to the driver as it comes.
  - **Bounds.** A session has 8 requests out at once, each body at most 32 MiB. The home holds 128 MiB of bodies, and 32 MiB of any one person's, so a body that is announced and never sent keeps nobody else waiting. Neither side sends more of a body than the other asked for. A session with a key is read by a task of its own (`opus.program_keys`), so its requests go on while a turn waits for its person.
  - **Ends.** A request ends with its session. Each time any authority in the home is reduced, every request under way is decided again, and one whose key was revoked or taken back is cut off. A key entered anew is refused until its person confirms the program again.
  - **Which programs.** Claude Code asks Anthropic, OpenAI Codex asks OpenAI, OpenCode asks all three, and Grok Build asks xAI. Grok uses a sign-in of its own before any key, so a signed-in Grok is not run with one, and says so. Antigravity takes a key only by a line in its own settings file, so it is given none.
  - If Grok Build's removal of a model-listing session is cut off as its driver is closed, the empty session stays in Grok's own folder.
- **Pictures.** A `BrainPost` is a list of blocks. A picture its turn looked at (§4.13) goes as `BrainBlock::File { media_type, bytes }`, after the text that names it and held to the same 128 KiB; the brain wire writes it as its `image` block.
- **Scrolls.** A brain session mounts the scrolls its person uses read-only, each at `/run/cyfr/scrolls/<mount>/` (`cyfr` for `s:local.cyfr`). Opus asks `compendium::ports::Scrolls` ([compendium.md](compendium.md) §3.2) in its own read transaction, with the `AthanorGrant` of the session's person, and names the set by its files' digests and paths. Locus, which calls each one a pack, keeps every set under that name; one it does not have is handed over a part at a time, each scroll unpacked from its archive and held to the digests its row lists. A scroll removed on the way has the rows read again. A session at rest goes on only while its set is the one its person uses.
- **Questions and tools.** A program can send Aqua its internal prompts over the brain wire. Aqua answers a permission prompt with a one-time rejection if offered, or declines when the prompt allows it. A form, whatever it asks for and whether its driver could read that or not, comes without its fields, since nobody fills one in: it is declined where the program documents a way to, and the turn goes on. It records each kind of denial once in the turn's own thread, without quoting the program. A withdrawn prompt takes no reply and the turn can go on. A prompt with neither answer, a refusal while it is still open, or a program that cancels its turn after taking the denial ends the CYFR turn as `program_permission_denied`. An open prompt and its reply acknowledgment keep the session's 30-minute silence timeout. Internal prompts never become cards. Any CYFR tool the program invokes returns through the Gate on the `turn` plane.

### 4.11 Locus wires

`opus::locus` is the sole Locus wire implementation, verified against shared vector files read by both ends. The home dials its Locus's runtime and keeps one authenticated stream to it; nothing of Locus ever connects to a home ([ARCHITECTURE.md](../ARCHITECTURE.md) §5.7). It asks the other two roles over HTTPS, one connection for each question. A Locus may be other homes' too, so whatever is asked is asked as this home:

| Role | Connection | Vectors |
|---|---|---|
| Runtime | The home's stream, `cyfr-locus/7` | `locus_stream.json`, `worker_api.json`, `worker_auth.json`, `wire_json.json`, `instance_wire.json`, `authority_wire.json`, `locus_pool.json`, `locus_roles.json`, `host_api.json`, `guest_error.json` |
| Builds | Client, over TLS | `locus_builds.json` |
| Backends | Client, over TLS | `locus_backends.json` |

A home running without Locus starts normally and refuses `run`, `build`, and `program` operations.

**One secret, one key for each role.** Everything is signed under a key made from the home's one secret for the role that is asked (`prima::locus::worker::Root`, `locus_homes.json`). The header of each request over HTTPS names the home first, and a body names an athanor as the home knows it: the role puts the home before it. A Locus that does not know the home, or cannot say, is an unavailable one, and is asked again.

**Whom it asks.** Neither of the other two roles holds a key of its Locus's. Each shows a certificate that the Locus made for that role, and the home takes a connection to it by nothing else ([SECURITY.md](../SECURITY.md) §11). Each question has a connection of its own and none is kept: on one machine a handshake takes some 0.8 ms of both ends' processors together (a question of 300 bytes: 0.17 ms in the clear, 0.95 ms with it, 0.055 ms on a connection that is kept), and between two it adds one round trip. Who answers and does not prove to be the role puts the home's place there in doubt (§4.16).

**The stream.** Opus speaks TLS to nobody: `ports::LocusDial`, which `cyfrd` implements ([cyfr-host.md](cyfr-host.md) §4.10), makes the connection and hands over its bytes and the 32 bytes TLS exports for it alone. `locus::keep` says hello under the home's runtime key and those bytes, and `locus::stream` carries the stream on:

- **Both ways at once.** The home asks `start`, `kill`, and `pool`; the runtime asks each host call and reports `runner_exited`. Each is an exchange of its own, and an answer reaches only who asked. What one sends goes out in turn with the others.
- **Nothing here outgrows its credit.** Either end holds at most 4 MiB that nobody has read. Each of the exchanges that may be open (512 of either end's) has 2 KiB of that to itself, so one that nobody reads holds up no other however many stand still; one that is read on is lent more, up to 256 KiB, out of what is left. Credit is given back as bytes are read. No more is answered at once than may be open, a frame is heard whole within 10 seconds, and an end that takes nothing of what it is sent for 15 seconds, or for which 1 MiB of answers and questions waits, loses the stream.
- **Silence and return.** The home pings every 5 s, gives up a stream it hears nothing on for 10 s, and dials again after 100 ms to 5 s with jitter. A kill waits for a dial that is under way, and is refused at once where the last one failed. A start waits up to 10 s for the home to be on its Locus, whatever the last dial came to, and its runner has its time to claim it from when it is given out. A stop of the run ends that wait, and nobody waits where nobody dials, as in a home that closes: what a page or a turn asked for is over at once, and a request over HTTP that is under way then is waited for first, 10 s at most.
- **What is lost with it.** Every open exchange. A start whose answer is lost ends its run as uncertain; one that was never sent, as unavailable. A runner that waits for no answer, or whose stream is over, has its call let go of (`Call::gone`).
- **What a returning Locus no longer has.** Its welcome names the attempts it holds. An attempt that a runner had before, and whose runner has none among them, ends at once as `runner_exited` with all that runner had, rather than at the end of its lease. Where no Locus takes the home for 15 s, all of them end so: by then a Locus has ended whatever it ran for a home it does not hear.
- **No answer is an answer.** A call that may have acted and cannot say so cancels its exchange, and its runner tells its guest that nobody knows.

### 4.12 Builds

Opus implements `compendium::BuildRunner`: Compendium owns the `build` family and its tables, while Opus owns the wire protocol.

`run(order)` transmits the build order per `locus_builds.json` and returns either the artifact with its digest or the builds role's refusal. Compendium performs post-build verification. Build execution is replay-safe.

### 4.13 Files and file offers

`opus_files` stores a person's file tree under `data/`. User `file` operations and reagent `storage` calls operate on the same rows, with optimistic revision checks on every write and Arca quota checks before storing bytes. Both take a path by one rule, `FilePath` and `FolderPath` of `core/files.rs`: at most 32 names of 240 bytes each, and 1,024 bytes in all, with the slash that a folder's ends in. A run that names any other path is answered `storage_denied`, and nobody is asked. Each file keeps what whoever wrote it had read, and beside that what its name was chosen from: what whoever wrote it first had read, or whoever moved it last. New bytes are from whoever writes them, what goes behind the bytes there are is from what those are from as well, as they are when it is written, and the name stays what it was chosen from until the file is called something else. A folder has no row: what its name was chosen from is kept with every file in it, so whatever is put into a folder that is there takes that on, by a write or a move, and it is gone only with the last file or once the folder is called something else. Each file keeps that for each folder on its own path apart, and so takes on nothing of a folder beside or below. A folder is listed with what everything in it is from. Reading, copying, or looking at it from a run or turn adds that and its athanor to the reader's `read_scopes`. So does being refused for it, as one that changed, is in the way, or is not what was asked for: whoever is told that is told that the file is there.

**One file as it stands.** `Files::at` is for a caller that copies a file elsewhere, such as Canvas bringing in a model. It is synchronous and reads through the `AthanorRead` of the caller's own transaction, so that grant is its whole authority. It returns the blob, revision, size, and what the file drew on; the caller reads the bytes from Arca outside the transaction. One that is not there is refused as `not_found`. A caller that saw it at a revision compares the two itself, once it has named what the file drew on. It pins nothing: a caller asks again in the transaction that commits its copy.

**What a write brings is before whoever is asked about it.** Where a card is to be raised for `file.write` from a turn, or for `storage.write` or `storage.replace` from a run that somebody watches, the file that is there is read, up to 256 KiB of it, and the card has what the write would leave (`files::asks::Brings`, [sanctum.md](sanctum.md) §4.10). It is held to the revision that was read: where the file is another as the card is raised, it is read and compared again, and one that is another each time is asked about with that said. Nothing is read for a write that is allowed already or whose card waits, nor for one that only adds. What is read for the card is no read of the turn's or the run's: it joins none of its scopes, and neither is told of it, nor that the file keeps changing. A run that nobody watches is over as it asks, and hands over none.

**Deleting a folder.** `file.list {folder, whole: true}` also answers with all of the folder, `{files, size, digest}`, whose digest is of the revision of each file in it. `file.delete {path, whole}` takes that digest back and refuses with `folder_changed` where the folder is another by then. Both are for the person themself: a turn is refused with `whole`, and its card asks about all of the folder. Prism says how many files go before it deletes a folder, and deletes that one alone.

**Looking at a picture.** `file.look {path, seen?}` tells a turn what a picture is before its brain is shown it: `{revision, blob, media_type, size, width, height}`.

- It is a `read` on the `turn` plane alone, with `turn_card: none`.
- It takes a PNG, JPEG, or WebP of at most 128 KiB and 2,048 pixels an edge, decided from the header; anything else is refused. `cyfrd` decodes no pixel.
- With `seen`, a file at another revision is refused as `stale`.
- It answers with no bytes. Aqua reads those as it asks its brain, at most one picture a request, as `prima::model::Block::Image` for a model reagent or `BrainBlock::File` for a program ([aqua.md](aqua.md) §4.11).

**A file reaches another person only through an offer they explicitly accept.** An offer is not a card; it is a user-visible fact displayed on the Files pages ([sanctum.md](sanctum.md) §4.10):

```
 offer ──► offered ──accept──► accepted      receipt: received ─► published ─► completed
              ├──decline──► declined
              ├──withdraw──► withdrawn
              └──expiry · a lost seat · purge──► ended
```

- **Storage and visibility.** An offer names a single recipient and lives as a row in the shared thread both people sit in, written under the sender's `SharedTx` where Sanctum also verifies the recipient is seated. Each party accesses it through their own seat. Every statement constrains the caller to the offer's sender or recipient, so no other member can read it and outsiders have no access. A turn offers files, and takes an offer back, only in the shared thread it was asked beside. Files posted in thread messages are Aqua attachments, not file offers.
- **What an offer says.** A turn chooses which files it offers from all it has read. So its offer is cleared for the thread with the turn's `read_scopes` beside what the files drew on, and its row keeps both, for its sender alone.
- **Immutable snapshot.** `offer` copies each file immediately into an immutable blob in the shared thread's scope, one row per file. Subsequent edits or deletions of the original file do not affect the offer.
- **Content deduplication vs. quota charges.** The physical blob is keyed by `(scope_id, digest)` and stored once regardless of how many offers reference it. Each offer holds its own charge reference—`(scope_id, digest, offer_id, charged_to)`—managed by [Arca](arca.md). If two seated members offer identical bytes in the same thread, each is charged independently; when one offer ends, only that sender's charge is released, and the underlying blob is deleted only when the last reference is removed.
- **Custody-first acceptance.** Acceptance moves custody to the recipient first so a departing sender cannot strand the transfer: (1) check the recipient's quota once for twice the file size and copy the snapshot to a custody blob in the recipient's athanor; (2) in one transaction, conditionally transition the offer `offered → accepted`, insert the `received` receipt in the recipient's athanor, and release the snapshot; (3) publish to `<folder>/<offer id>[-n]/<name>` in the recipient's file tree using conditional create so nothing is ever overwritten, as a file from the thread it was offered in, and of nothing its sender had read elsewhere, which is not the recipient's to be told; (4) mark the receipt `completed` and release the custody blob.
- **Single-owner publication.** A completer claims the receipt for a short lease and records the destination path before writing. A stale completer is rejected on its next row write and publishes nothing. A background receipts sweep finishes crashed publications from the recorded path exactly once.
- **Terminal transitions.** Decline, withdrawal, expiry, a lost seat, and purge each release the offer's charge reference and return the sender's quota, updating the offer's rows in one fixed order.
- **Quota accounting.** Sender: charged the file size at offer creation and credited back on any terminal state. Recipient: charged the file size once upon acceptance. Everyone else: zero charge. A quota refusal writes nothing and leaves the offer open.

### 4.14 Usage

A report names each counter's home and athanor. One that has anything of another home's, or of an athanor by no id of one, is read as none at all: nothing of it is kept, and the same page is asked for again.

**Each node has its own.** What a node of the hosting group counted is kept under the role and the node (`backends@<node_id>`), as is how far its report was read: two that call their starts by one name have two rows, and what one says raises nothing of another's. A node is heard only on athanors whose disk is on it (§4.16), which is written down before anything of them runs there and stays so once the place is let go of. The most counters a day has of a role, 16,384, is for each node by itself, so none can fill the day of another. The home's own Locus is heard on everybody of the home. Each is read on beside the others, and one that is slow to answer keeps none waiting.

The administrator reads aggregate usage by person, kind, and day, never a program's name and never content; a person sees others' usage only as a single combined total.

### 4.15 Generators

A generator is a reagent that turns a script and its named parameters into files: a measured part, a prop, a character. It exports `generator#make`, whose form is in [canvas.md](canvas.md) §4.12. Opus runs it like any other reagent, under the same admission, budgets, and lines, and knows nothing of what its files are for.

- **An offline generator is contained by its manifest, not by trust.** It declares no egress, credential, `ask`, or dependency, and storage under one folder of `data/`. `cyfr-runner` has no network, Opus refuses what the manifest does not declare (§4.4), and the run's limits bound its time and memory. One that calls a service is an ordinary reagent with ordinary `http` and `credential` lines.
- **Its results are the person's files.** It writes a `.glb` or `.vrm`, a preview picture, and optional `.step` and `.stl` through `storage`, each charged and revisioned like any other write. The turn that started it looks at the preview with `file.look` and decides what becomes of the rest.
- **Sculta is one of them, and never part of CYFR.** It is a headless solid modeler under GPL-3.0-or-later, carried inside an entry a person pulls. It runs on Locus alone, as an offline generator; no binary, image, or seed of CYFR's contains it.

### 4.16 Which Locus

A home has a Locus of its own, or none. A home whose description has a `place` is given places beside that, on nodes of the hosting group that run VMs ([enterprise.md](enterprise.md) §4.9). Without one, everything goes to the home's own Locus.

| Work | Goes to |
|---|---|
| A program, and what it keeps | The node its athanor's disk is on. An athanor that has none yet is placed on whichever node has room |
| A run or a build, which keep nothing between them | The home's own Locus. Where the home has none, the node of its athanor |

- **A disk is on one node, and its athanor goes nowhere else.** The node is written to `opus_disks` before anything of the athanor runs there, and is named in every later question. If that node is full, is not to be had, or is no longer placed on, the program is refused, as `no_place` where it is only full, and nothing is begun elsewhere: there it would find an empty disk. An athanor whose folders the home's own Locus keeps stays with that one.
- **What there is to build with is only looked at.** Where the home has no Locus of its own, `build.toolchains` asks the node of the caller's athanor while that has a place, and one that is not in doubt. It uses no place, asks for none, and leaves a doubt for the next build. Of anybody else it says `unknown`: where their builds will go is settled as the first of them does, and no other's node is told of.
- **Nobody is named.** The handle a place is asked for by is `h_` and random digits, drawn for each. Whose it is, only this process knows.
- **A place is held while it is used.** It is let go of 60 seconds after the last of the athanor's programs, runs, and builds there ended, and so is one where nothing began. The last of a node's goes with `last`, which ends what the home is known by there. A home that closes lets go of them all, within 2 seconds. A place that was had for nobody, since its athanor was erased meanwhile or the answer was not heard, goes back at once. Where neither the answer nor the node is known, it lasts until the home closes.
- **A place is asked for again where its node may know the home no more.** A node that lost what it knew the home by, or was given another secret for it, refuses what the home signs. Whichever role says so puts every place there in doubt: the programs' service with `unauthorized`, the builds role with `unknown_home` or `bad_mac`, the stream with the same two, and either role as it refuses to say what it counted (`401`). So does a greeting that comes to nothing, and a build that is cut short: a role that knows a home no more ends its builds so, without a word. A program is opened by the very client it was made ready by. Where the place was had anew meanwhile, or the program was let go of with that, it is made ready again before it is first asked for. The next use of a place in doubt asks for it first, and one where something goes on is asked for within 10 seconds. Behind another secret is another part of the node's Locus, which runs nothing the home began before: the home greets the programs' service there before it asks it for anything, and its sessions on that node end as `restarted` with that, whether or not the service itself did, and its runs there end as those do that a returning Locus no longer has (§4.11).
- **A home's own node is one of them** where that runs VMs. The home is known there by its own secret, so it is the home's own Locus, on the one stream there is to it, which no end of a place ends.
- **Each node has its own of everything.** Its own keys, stream, greeting, leases, and usage. One that is lost takes nothing of another's with it, and a Locus speaks only for the runs, the programs, and the usage of athanors that are placed with it. That holds of its service's starts too: two that call theirs by one name are two, and what one says of its own ends nothing at the other.
- **What is nobody's is removed where it is.** A program that is deleted and an athanor that is erased leave their node in `opus_disks_left`, in the transaction that drops their rows. The home takes a place there and has the node remove it, again until the node has none. What is left there meanwhile raises the row's revision, and the row goes only at the revision it was read at. Whichever Locus it is, it is asked which disks it has: one whose athanor is there no more is removed whole, also where no folder is left on it, and of any other each folder that no program keeps. A disk whose name is no athanor's stays, and the home's log names it. So the home's own Locus, for which nothing is written down, is rid of them after the home's next opening too.

### 4.17 A program whose VM slept

A program that waits for its next work may sleep with its VM ([locus.md](locus.md) §6). So may one whose service the home did not hear for a while. Before either is given anything, the home opens its lifetime again (`programs::resume`). The service answers once the VM runs, with what the Locus signed of it (`prima::locus::attested`): the disk's identity, the sequence of the last checkpoint made with it, and which VM it is.

The session goes on only if all of this holds:

1. The service has the same process, by the same session.
2. The signature is that of the Locus that greeted the home, for this home and athanor, this start of the service, this opening of the home, and the `nonce` that the home drew for this one `open`.
3. The VM and the disk are the ones that the session began with.
4. The sequence is no lower than the last one, of this session or of any other of the athanor (`opus_disks`).

Anything else ends the session, as `unattested`, and is told to its person. The next session begins its program anew, with whatever the disk has. An answer that does not come ends nothing: the session waits, is given nothing, and is asked for again. A lease that is renewed wakes no VM, and a home that hears its service again asks what each VM is (`status`) until it is told, one question at a time and with every lease renewed meanwhile, so a session whose VM is another is over at once. No such answer spares a session being found again: its VM may sleep after it.

A session that begins takes the disk as it is said to be then, except that no session begins with the disk of `opus_disks` at an earlier checkpoint than is written there. A node whose disks were put back from an older copy therefore runs nothing for the athanors whose VMs slept since that copy, and nothing here lifts that. A program outside of a VM is said nothing of and never sleeps. That is no answer for an athanor that has a place on a node, or whose programs were said to run in a VM at that start of the service: a session of which nothing is said is `unattested` then.

A process may have ended before anything was said of its VM (`ended`). Of a brain or a server of tools nothing is heard then: its session is over before it is spoken with, as `unattested`, or as the program's own end where its athanor's programs are not known to run in a VM. A terminal is given nothing, and shows what was left, which is asked for without waiting and is at most the 8 MiB a service keeps. If it has more, or five times neither more nor its end, it is `unattested` too.

A session outlives neither its keeper and its service nor the opening of its home.

## 5. Security rules

- **Effects require a witness.** Every state-changing function takes `Admitted<Op>` or an `AttemptFence` constructed exclusively by `host::verify`; `trybuild` tests enforce this.
- **Stale owners do nothing:** no work dispatched, no credential accessed, no result written, and no file overwritten.
- **One owner for every card.** Opus maintains no card table, wording, or stream and settles no cards.
- **Guest claims carry no identity.** Athanor, person, and run identity come exclusively from the sealed assignment.
- **No plaintext secrets.** No type in Opus contains `Secret<T>`; stored events are masked before persistence.
- **Bounds are types.** No operator capacity setting can relax a security bound.
- **What is held is counted by what it takes.** JSON from outside is read to a number of values that its reader names: 262,144 in a line of a brain's driver, a message of a tool server, a host call, or an answer of a program's service. Whoever sends one is held to the same number, so that what is past it costs that one call and not the session: a brain's driver turns the call down in words its program reads, the runner tells its guest where a call's arguments or an output go past 196,608 values or its arguments past 126 levels, and the keeper passes on no call the home would not read. The runner builds no tree of a guest's document, whose room is counted by its text; a guest's call keeps nothing past its first step that its room does not count, its answer included, until the guest has it. What a brain said that nobody asked for yet is held to 16 MiB of memory: what its texts and lists occupy, and every place of the queue, whether or not anything is in it. It is counted before it is kept: what would go past that is neither kept nor handed on, and ends the program once what came before it was read. What is kept of a brain that uses a provider key, on its way there, is counted so to 8 MiB: it is read on only while the longest line there is, and the place it takes, still fit. A home that takes it slowly is waited for, and ends no session. A brain has at most 1,024 calls, questions, and runs of its own tools open at once, 16 of them questions; one more ends its session (`driver:too_large`). Of a tool server's list each tool is kept as its own bounded declaration as its page is read, and no page after that.
- **A call that is made again is known for one without looking at any other.** The nonce of each host call is held for the 60 seconds in which its header may verify, and whether that still verifies is asked again as the nonce is written down, at the same time that the others are let go of by. That time never goes back, though the home's clock may be set back. Of what guests ask, 32,768 are held of one attempt and 262,144 of the home. A call past either is answered `unavailable` under its attempt's keys, and nothing is done for it or held of it. What no guest asks is counted apart, so that a run is not lost for what it or another asked: each attempt has a share of its own from its claim until its close or the end of its lease, 128 calls to give back children that were not started, 16 to claim and renew, and 16 to close. A home has 2,048 shares, which is 327,680 calls, and claims no attempt it has none for. Of a call of an attempt that has ended nothing is held, since it changes nothing.
- **Nothing lands unaccepted.** No operation initiated by one person writes a file into another person's athanor; acceptance writes only into the accepting person's own tree.
- **A VM is what its Locus signs that it is.** No session goes on in one that is not shown to be where the session was left (§4.17), and no program begins on another node than its disk's (§4.16).
- **Mutual authentication.** The home takes only a Locus its identities name, Locus only a home whose hello verifies on that connection, and every host call is verified under its attempt's keys before its body is read.

## 6. Testing and speed budget

Opus separates pure state-machine verification, wire-vector checks, in-memory driver tests, crash-recovery tests, and full-stack container proofs:

| Level | What | Budget | Command |
|---|---|---|---|
| Rules | `opus::core`: transitions, park and resume, `close`, budgets, `read_scopes`, egress rules, `next_fire`, retry classes, what a picture's header says, and offer/receipt machines (pure) | under 1 s | `cargo test -p opus --lib core` |
| Wires | Every vector file in §4.11, verified byte-for-byte | under 5 s | `cargo test -p opus --lib locus` |
| Stream | Every byte of any exchanges at once reaches its own; credit, a stalled exchange, a cancel, a lost and a silent stream, and a Locus that comes back with less | under 5 s | `cargo test -p opus stream` |
| Crate | Drivers on `arca::testkit`, `compendium::testkit::Shelf`, `FakeLocus`, and `sanctum::testing` | under 10 s | `cargo test -p opus` |
| Conformance | Catalog examples across every caller | under 60 s | `cargo test -p opus --test conformance` |
| Crash | Kill between commit and effect at every step | fortress | [VERIFICATION.md](../VERIFICATION.md) |
| Real stack | `tests/approval-proof`, `tests/file-offer-proof`, `tests/locus-runtime-image`, `tests/locus-backends-image`, and `tests/builder-image` with `tests/wasm` guests | CI | Fortress |

CI lane: `kernel-fortress.yml`. Only the real-stack suites launch containers.

## 7. Test doubles and integration contracts

Published so downstream modules can build in parallel:

- **Facade types** from §3.1, `Files::at` and `FileAt` among them, frozen.
- **`opus::testkit::FakeLocus`.** An in-process Locus double replaying the vector files: takes the home's hello at the other end of its stream, accepts `start` calls, executes scripted guest host calls, closes with any outcome in `host_api.json`, and scripts program sessions and brain turns. Aqua and Emissary test against it without containers.
- **`opus::testkit::Scripted`.** A scripted `Runs` double.
- **`BuildRunner`**, verified against `FakeLocus`'s builds role; Compendium tests against its `FakeBuilds`, allowing either crate to land first.
- **Custody, cards, standings, and seats** come directly from `sanctum::testing`; Opus writes no duplicate test doubles for them.
