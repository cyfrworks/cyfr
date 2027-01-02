# Aqua: one person's assistant

> **Path:** `crates/aqua-core`, `crates/aqua`, `crates/aqua-memory` · **Layer:** L2 domain (three independent crates) · **Language:** Rust · **CI lane:** `fast-product.yml`
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) · [Security](../SECURITY.md) · [Verification](../VERIFICATION.md) · [Opus](opus.md) · [Compendium](compendium.md) · [Sanctum](sanctum.md) · [Arca](arca.md) · [Canvas](canvas.md)

## 1. Purpose and non-goals

Aqua is a single person's assistant, split into three independent Rust crates at the top of L2—`crates/aqua-core` (pure decision core), `crates/aqua` (execution shell and thread/crew persistence), and `crates/aqua-memory` (Memory capture, publication, and recall)—so routine changes to assistant behavior stay tightly localized and touch nothing below them. Every assistant acts for exactly one person—who answers for everything it reads, spends, and says—while people collaborate in shared threads, each through their own Aqua under their own seat.

**Owns**

- A person's own threads, plus the content of every thread (own or shared): messages, tiles, and attachments.
- Turns and their steps, in own threads only, where a model's proposal becomes a committed decision.
- The crew: the soul, a person's crew members, their immutable revisions, and notes.
- `aqua::Aloud`: everything a person's Aqua says or places in a shared thread on that person's behalf.
- Memory: what happened and what is known, captured from the outbox and recalled under the person's current rights.

**Never owns**

- **Lower-layer coupling.** No table in `arca`, no row in `sanctum`, no default entry in the CLI catalog, and no code in Locus names any Aqua crate—neither does `emissary`, and `aqua` and `aqua-memory` never depend on each other.
- **Authority or credentials.** A turn's tool list grants nothing; Sanctum's Gate admits every call, and Aqua sees vault entry names, never secret material.
- **Execution.** Any reagent Aqua runs is an ordinary Opus run; any program brain is an Opus session. What a program says in one answer, or before it calls something, is held to 1 MiB: past that the turn fails (`program_said_too_much`) and the program is ended.
- **Shared thread metadata.** A shared thread's identity, kind (pair or group), title, and members belong solely to Sanctum. Aqua stores no row for a shared thread: it keys content by thread ID and accesses it only through a `SharedTx`.
- **What a thread's canvas holds.** The document, its assets, and what people did with its controls belong to [Canvas](canvas.md). A turn reads and draws it with ordinary tool calls.
- **The UI or cards.** `sanctum::cards` alone spawns, stores, formats, and settles every card that carries authority.

## 2. Layer, language, binary, and dependency rules

Aqua sits at the top of L2 as three independent, fast-iterating Rust crates linked into `cyfrd` (no separate processes), all running in `fast-product.yml` and enforcing `#![forbid(unsafe_code)]`:

| Crate | Owns | May depend on | Must not depend on |
|---|---|---|---|
| `crates/aqua-core` | Pure decision core: `Scope`, `TurnState`, `TurnEvent`, `Decision`, `step`, total `BrainToolCall` parser, capture value types (`CapturedMessage`, `CapturedTurn`) | **`prima` only** | `arca`, `sanctum`, `compendium`, `opus`, `canvas`, `aqua`, `aqua-memory`, `emissary`, `cyfrd`, `teller`, any I/O, clock, async, or SQLite crate |
| `crates/aqua` | Execution shell and thread/crew persistence: `aqua::engine`, `Threads`, `Messages`, `Turns`, `Crew`, `Notes`, `Tiles`, `Aloud`, `aqua::ports::{Threads, Fences, Capture}`, seed loader (`crates/aqua/src/seed.rs`), `crates/aqua/migrations/`, catalog families `thread`, `message`, `crew`, `note`, `tile`, consumers `aqua.fill`, `aqua.wake`, `aqua.work`, `aqua.card`, `aqua.standing`, `aqua.seat`, `aqua.next`, `aqua.purge` | `aqua-core`, `canvas`, `opus`, `compendium`, `sanctum`, `arca`, `prima` | **`aqua-memory`**, `emissary`, `cyfrd`, `teller`, any HTTP or SQLite crate directly |
| `crates/aqua-memory` | Memory capture, publication, and recall: `Memory` facade, `aqua_memory::CaptureSource` port, `crates/aqua-memory/migrations/`, tables `aqua_memory_*`, catalog family `memory`, consumers `aqua.memory`, `aqua.memory.publish`, and `aqua.memory.purge` | `aqua-core`, `opus`, `sanctum`, `arca`, `prima` | **`aqua`**, **`canvas`**, **`compendium`**, `emissary`, `cyfrd`, `teller`, any HTTP or SQLite crate directly |

```text
crates/aqua-core     pure: types, `step`, total `BrainToolCall` parser, `CapturedMessage`/`CapturedTurn`. Depends on `prima` alone.
crates/aqua          the shell: performs core's decisions through opus, compendium, sanctum's Gate, and arca; answers canvas's `OwnThreads`.
crates/aqua-memory   Memory: outbox capture, fenced publication, and scoped recall via arca, sanctum, opus, and `CaptureSource`.
```

Because `crates/aqua` and `crates/aqua-memory` share zero Cargo dependency in either direction, the two crates collaborate exclusively through `cyfrd`-wired seams: a turn in `crates/aqua` recalls Memory via `CallTool` through `Gate::admit` on the `turn` plane (dispatched by `cyfrd`'s roster to `crates/aqua-memory`), and `crates/aqua-memory` reads committed Aqua messages and turns during outbox capture via its stateless `aqua_memory::CaptureSource` port (bridged by `cyfrd::CaptureBridge` to `aqua::ports::Capture`, preserving Arca's crate-private `AquaTables` statement ownership). The `aqua` → `canvas` edge carries two things: `aqua::ports::Threads` implements `canvas::OwnThreads`, and `aqua.wake` takes what a person pressed from `canvas::Canvas::take_told` (§4.11). Reading and drawing never use it: they are `CallTool` through the Gate. Downward calls go strictly through each lower crate's public facade. Both persistence crates declare their own crate-private `arca::Domain` markers (`AquaTables` in `crates/aqua` and `AquaMemoryTables` in `crates/aqua-memory`), reach SQLite exclusively through Arca's transaction handles—`WriteTx<'lease>`, `AthanorTx`, `SharedTx` (opened by Arca only against Sanctum's `SeatCheck`), and `PurgeTx`—and spawn tasks via `prima::task::Tasks`.

## 3. Public contracts and owned state

### 3.1 Facades

`crates/aqua` exposes seven facade structs covering threads, messages, turns, crew, notes, tiles, and shared-thread output, while `crates/aqua-memory` exposes the `Memory` facade:

```rust
// crates/aqua
pub struct Threads;  pub struct Messages;  pub struct Turns;   // Turns alone writes aqua_turns, aqua_steps
pub struct Crew;     pub struct Notes;     pub struct Tiles;
pub struct Aloud;    // a turn's own step speaking or placing in a shared thread

// crates/aqua-memory
pub struct Memory;   // recall, list, forget
pub enum CaptureScope<'a, 'x> {
    Athanor(&'a arca::AthanorGrant<'x>),
    Shared(&'a arca::SeatCheck<'x>),
}
pub trait CaptureSource: Send + Sync {
    fn message<'x>(&self, tx: &arca::WriteTx<'x>, scope: CaptureScope<'_, 'x>, id: MessageId)
        -> Result<Option<CapturedMessage>, Refusal>;
    fn turn<'x>(&self, tx: &arca::WriteTx<'x>, grant: &arca::AthanorGrant<'x>, id: TurnId)
        -> Result<Option<CapturedTurn>, Refusal>;
}

// crates/aqua::ports::Capture (stateless read helpers executing `AquaTables` statements under the caller's tx)
impl ports::Capture {
    pub fn message<'x>(tx: &arca::WriteTx<'x>, grant: &arca::AthanorGrant<'x>, id: MessageId)
        -> Result<Option<CapturedMessage>, Refusal>;
    pub fn shared_message<'x>(tx: &arca::WriteTx<'x>, seat: &arca::SeatCheck<'x>, id: MessageId)
        -> Result<Option<CapturedMessage>, Refusal>;
    pub fn turn<'x>(tx: &arca::WriteTx<'x>, grant: &arca::AthanorGrant<'x>, id: TurnId)
        -> Result<Option<CapturedTurn>, Refusal>;
}

impl Messages {
    pub fn post(tx: &AthanorTx, op: &Admitted<ops::MessageSend>, msg: NewMessage)
        -> Result<MessageId, Refusal>;
}
impl Aloud {
    // `clear` is the witness `sanctum::Flow::clear(tx, &said)` made in this same transaction: both carry
    // the brand 'x, so a clearance from another transaction does not type-check. It names the thread and
    // the digest of exactly `line`; `say` recomputes both and refuses a mismatch.
    pub fn say<'x>(tx: &SharedTx<'_, 'x>, clear: sanctum::Cleared<'x>, step: &OpenStep, line: NewMessage)
        -> Result<MessageId, Refusal>;
}
impl Memory {
    pub fn recall(own: &AthanorRead, seated: &[SharedRead], query: &RecallQuery)
        -> Result<Vec<MemoryHit>, Refusal>;
}
```

Every effect requires an `Admitted<Op>`. Own threads are accessed with an `AthanorTx`, while shared threads require a `SharedTx` whose `SeatCheck` is verified in the same snapshot as the read or write it guards. No API operation starts a turn directly; posting a message or consuming an outbox record starts one.

### 3.2 Operations

Six operation families span the two persistence crates—one file each in `contracts/catalog/` ([contracts.md](contracts.md) §4.6):

- **`crates/aqua`** owns five families (`thread`, `message`, `crew`, `note`, `tile`), generating `crates/aqua/src/gen/<family>.rs`.
- **`crates/aqua-memory`** owns one family (`memory`), generating `crates/aqua-memory/src/gen/memory.rs`.

`cyfrd` installs both crates' handlers into the dispatch roster (`Roster::new`) so Emissary invokes them by name without referencing any Aqua crate, and `crates/aqua` recalls Memory during a turn via `CallTool` through `Gate::admit` on the `turn` plane. `message.send` is deduplicated in `crates/aqua` by its `idem` key within its thread.

**`message.send` carries what its author points at.** `pointing?` is a `prima::canvas::Pointing` ([canvas.md](canvas.md) §4.10), accepted from a person and refused from a channel. It is of the canvas of the thread the message names, also when the message is sent `aside`. It is stored with the message and comes back in `thread.events`.

**A person's page says by which clock a message is sent.** `zone?` of `message.send` is how far that clock is from UTC, in minutes. What a chat or a script says of one counts for nothing: neither knows its person's. It is stored with a message in its person's own thread, one sent `aside` included, and is told to their Aqua alone: a message in a shared thread keeps none, and no answer or stream says it. A turn is told of every message in its transcript when it was sent (`Message::said`), and by whose clock: by its person's; by the clock its cron line goes by for what a schedule says, which `opus.schedule.fired` names, and that this is not known to be theirs; or in UTC, and that theirs is not known. A note is of the time it fired, however late Aqua hears of it. All that stands beside the message and is the same each time the message is told, so the next turn's request begins with the words of the one before, and a provider that keeps a request's beginning can use it.

**`thread.changes` says that a person's lists may not be as they were.** It is a projection of one item, a number: one as the stream opens, and one more after each change in the scopes the lists are of. It names no thread and no person, and says neither what changed nor whether anything did; whoever hears a number reads `thread.list`, `shared_thread.list`, and `thread.unread`, by the right they have then. A number too many costs one reading, and never a wrong list. Nothing is read to make one. The stream watches the person's athanor (`aqua.thread.listed`, and `sanctum.shared_thread.changed` for how they sit in a thread, which is theirs alone) and each shared thread they have a seat in (`sanctum.shared_thread.changed`, and `aqua.thread.listed` for what is said and put there) by one counter (`arca::Watch`), so what a change costs does not grow with the threads they sit in. Which threads those are is read again only as `sanctum.seat.changed` rises within their athanor. What happens in a thread they do not sit in wakes nothing of theirs, and what has changed by the time a number is made is told by that one. It ends with the session it was opened in, and with the person's right.

**What is unread is kept by the home, for each person alone.** `aqua_seen` holds in the person's own athanor the last place they have seen of a thread, their own or one they sit in, so that it is the same on each of their devices; no row, stream, or answer of a shared thread says how far anybody has read. `thread.seen` moves it forward, never back, and never past what is there. `thread.unread` names the threads with something after that place, each with the place of the last of it, in pages and by the right their reader has then: in one's own, what one's Aqua or the home said, a tile it put down, or that it could not answer; in a shared one, what somebody else or their Aqua said or put there. What a turn says and puts in its person's own thread counts once the turn has ended. A seat taken away leaves the place where it was, and is no way back in: without a seat the thread is not looked at.

A message needs words or a file. `message.send` takes an empty body with one or more attachments and refuses a blank one without attachments as `message_empty`. An attachment-only message gives the brain the attached filenames. A text-only channel gets a prompt to write something if it sends a blank message.

### 3.3 Ports implemented

Aqua's persistence crates participate in four stateless ports (three implemented for lower layers, plus `aqua_memory::CaptureSource` bridged by `cyfrd` between `crates/aqua-memory` and `crates/aqua`):

| Port | Declared by | Implemented by | What it answers |
|---|---|---|---|
| `canvas::OwnThreads` | Canvas | `aqua::ports::Threads` (`crates/aqua`) | Whether an ID names a thread of this person's own, and whether it is archived, read through the `arca::AthanorRead` of the caller's own transaction. An archived thread's canvas can be read and takes no write |
| `sanctum::ExecutionFences` | Sanctum | `aqua::ports::Fences` (`crates/aqua`), joined with Opus's by `cyfrd` | From the row that holds a turn's live fence: whether the step still holds, its `read_scopes`, and its `place`—the turn's own thread, and the one shared thread it was asked beside |
| `aqua_memory::CaptureSource` | `crates/aqua-memory` | `cyfrd::CaptureBridge` forwarding to `aqua::ports::Capture` (`crates/aqua`) | Reads committed Aqua message or turn content (`CapturedMessage` / `CapturedTurn` in `crates/aqua-core`, carrying committed text, kind, and `source_scopes`) synchronously inside the capturing `arca::WriteTx<'x>` using a transaction-branded `CaptureScope<'_, 'x>` (`Athanor(&AthanorGrant<'x>)` or `Shared(&SeatCheck<'x>)`)—never a bare ID—preserving both Arca's crate-private `AquaTables` ownership and zero Cargo dependency between `aqua` and `aqua-memory` |
| `arca::ConsumerSpec` | Arca | `crates/aqua` and `crates/aqua-memory` | Declares each crate's outbox consumers and cursor tables independently (§3.5) |

### 3.4 Owned tables

Each persistence crate declares its own crate-private `arca::Domain` marker and owns its own `migrations/` directory registered with Arca ([arca.md](arca.md) §3.2). In `Either`-scoped tables, `scope_id` identifies either an athanor or a shared thread, never both; because a shared thread's ID serves as both its scope and its thread ID ([arca.md](arca.md) §3.1), a single table and query shape handle rows in both contexts.

**`crates/aqua` (`AquaTables`, `prefix = "aqua_"`, `crates/aqua/migrations/`):**

| Table | Scope | Holds |
|---|---|---|
| `aqua_threads` | `Athanor` | Own threads only: ID, kind (`daily`, `workspace`, `crew`), title, day, archived flag, and the place up to which its person stopped it (`stopped_at`) |
| `aqua_messages` | `Either` | Thread, seq, author (person, crew member, server), body, `pointing`, the `zone` of the clock it was sent by where that is known, origin surface, the standing that said it and by which revision, `idem`, the place of the home's record that asked for it, whether it `waits` though what came after it was answered (§4.4), plus `turn_id` and `source_scopes` when written by Aqua. In a person's own thread also who of their crew wrote it (`member`), what that one was `called` and whether it spoke `as_aqua`, and, where the home says in an Aqua's place that no turn can begin, why (`unbegun`) |
| `aqua_turns` | `Athanor` | Thread, state (with how each card that it ended at was settled since, beside the call that waits there, and `is_settled` where any was), the message it answers and those it began with before that (`began_with`), who of the crew answers it (`member`), what they were `called` and whether they answer `as_aqua`, their revisions, admitted standing and its revision, `read_scopes`, the shared thread it was asked beside, fence, the places among the home's records of what asked for it and of the last one as it began ([arca.md](arca.md) §4.4), end reason, the chat it was stopped from (`stopped_by`), and program session tracking (`brain_program`, `brain_session`, `brain_began`, `brain_posts`, `brain_heard`, `brain_unheard`, `brain_missed`), and what thought for it as that was when it began (`thinks_with`) |
| `aqua_live` | `Home` | Single active turn carrier fence per own thread (CAS-enforced) |
| `aqua_settled` | `Athanor` | Early card settlements, and the place of a yes among the home's records, held while an in-flight call may yet record its card; swept once no call is in flight |
| `aqua_steps` | `Athanor` | Turn, seq, decision taken, idempotency key, outcome (`pending`, `done`, `uncertain`), and the reference of a picture it looked at |
| `aqua_crew`, `aqua_crew_revisions` | `Athanor` | A person's soul, rules, and crew members, and which member is their Aqua (`is_aqua`, one at most); immutable revisions of each one's title, text, tool list, model options, and face |
| `aqua_notes` | `Athanor` | Body, source turn or person, `source_scopes`, and `gone` tombstone flag (clearing body and `source_scopes` while preserving note numbers and keyed replay) |
| `aqua_tiles` | `Either` | Tiles: thread, kind, title and text, what it asks and the choices it gives, what it holds, where it is in or after another, which turn or person wrote it, revision, `source_scopes` |
| `aqua_attachments` | `Either` | Message, blob reference, name, media type, size |
| `aqua_seen` | `Athanor` | How far its person has seen a thread, their own or one they sit in: the place of the last thing that was in their view |
| `aqua_outbox_cursors` | `Home` | One row per `crates/aqua` consumer: the outbox position processed |
| `aqua_parked` | `Home` | Outbox records a `crates/aqua` consumer failed ten times, retained until resolved ([arca.md](arca.md) §4.4) |

**`crates/aqua-memory` (`AquaMemoryTables`, `prefix = "aqua_memory_"`, `crates/aqua-memory/migrations/`):**

| Table | Scope | Holds |
|---|---|---|
| `aqua_memory_items` | `Either` | Scope where learned, kind, text, source event, `sources` (reference to `aqua_memory_sources`), revision, published lease fence |
| `aqua_memory_sources` | `Either` | Distinct `source_scopes` sets numbered monotonically per scope; unreferenced sets are reclaimed on forget or overwrite |
| `aqua_memory_forgotten` | `Either` | Tombstones for waiting turns forgotten before their terminal end, deleted once the turn ends for good |
| `aqua_memory_fts`, `aqua_memory_vectors` | `Either` | Projections of `aqua_memory_items` under the same `scope_id`: an FTS5 index; item, embedder ID, and vector |
| `aqua_memory_outbox_cursors` | `Home` | One row per `crates/aqua-memory` consumer (`aqua.memory`, `aqua.memory.publish`, `aqua.memory.purge`): the outbox position processed |
| `aqua_memory_parked` | `Home` | Outbox records a `crates/aqua-memory` consumer failed ten times, retained until resolved ([arca.md](arca.md) §4.4) |

`source_scopes` records the `read_scopes` of the step that wrote the row, preserving provenance across storage: loading a message, tile, note, or Memory item into a turn adds both the row's own scope and its `source_scopes` to that turn's `read_scopes`. A shared-thread write (`SayAloud` or shared `PutTiles`) that has been cleared for that thread's audience by `sanctum::Flow` records `{Shared(thread)}` as its `source_scopes`, so every seated member can read and remember what was intentionally disclosed there without leaking the author's private scope provenance.

A shared thread's metadata row belongs to Sanctum. The canvas of every thread, own or shared, belongs to Canvas, keyed by the thread's ID.

### 3.5 Outbox records and signals

Only reactions that must execute reliably use outbox records with a named consumer and cursor. Notifications that simply prompt a reader to re-read use Arca's in-memory `Signal`, which carries no payload. The canonical list of records and consumer names lives in [arca.md](arca.md) §4.4.

`crates/aqua` emits the following outbox records and signals (`crates/aqua-memory` emits none):

| Emits | Channel | Consumed by |
|---|---|---|
| `aqua.message.posted` | outbox | `aqua.memory` and `aqua.memory.publish` (`crates/aqua-memory`) |
| `aqua.turn.ended` | outbox | `aqua.next`; `aqua.memory` and `aqua.memory.publish` (`crates/aqua-memory`); `sanctum.run` (to withdraw the turn's open cards) |
| `aqua.tile.changed`, `aqua.thread.listed` within its athanor, and each stream's head | `Signal` only | None: active stream subscribers re-read the row |

Eleven outbox consumers run across the two persistence crates—eight in `crates/aqua` and three in `crates/aqua-memory`:

| Consumer | Crate | Reads | Reaction |
|---|---|---|---|
| `aqua.fill` | `crates/aqua` | `sanctum.athanor.made`, `sanctum.athanor.follow` | Seeds a new athanor's soul and rules; in an existing one, brings each that nobody changed up to the release (§4.8) |
| `aqua.wake` | `crates/aqua` | `opus.schedule.fired`, `opus.webhook.received`, `canvas.acted` | Posts the note as it was when the trigger fired, where it was to go then; one that names no thread is said under Today, in the Daily thread of the day the trigger fired, with what it was written from (`Opus::take_note`)—or, for a press on an own thread's canvas, a note of what the person did (§4.11)—and starts a turn |
| `aqua.work` | `crates/aqua` | `opus.run.ended`, `compendium.build.ended` | Delivers the outcome to the waiting turn (program session exit is observed directly by the turn's live carrier) |
| `aqua.card` | `crates/aqua` | `sanctum.card.settled` | Feeds `CardSettled` to the waiting turn, or starts a new turn for a card settled after its original turn ended |
| `aqua.standing` | `crates/aqua` | `sanctum.standing.changed` | Stops the turns that had begun under a standing when it was suspended or revoked |
| `aqua.seat` | `crates/aqua` | `sanctum.seat.changed` | Ends the turns that person had begun beside the thread when they lost the seat; recall requires no deletion (§4.10) |
| `aqua.next` | `crates/aqua` | `aqua.turn.ended`, `sanctum.person.resumed`, `sanctum.standing.changed` | Begins the turn its thread holds next, if none goes on there; what waits behind something whose standing was suspended or revoked; once a person's account is read again, all that waited of theirs (§4.4) |
| `aqua.purge` | `crates/aqua` | `sanctum.athanor.purging`, `sanctum.shared_thread.purging` | Deletes every `AquaTables` row and blob reference for that scope under Arca's `PurgeCap<'x>`, then advances its cursor in `aqua_outbox_cursors`. Because the capability is deletion-only, bound to this transaction, reads no content, and needs no `SeatCheck`, a shared thread with no seated members is purged cleanly |
| `aqua.memory` | `crates/aqua-memory` | `aqua.message.posted`, `aqua.turn.ended`, `opus.run.ended` | Calls `sanctum::Reactions::enter(tx, record)` inside the capturing `WriteTx<'x>` for a transaction-branded witness (skipping cleanly when a shared thread has no seated members or the source row is already purged), reads committed content and `source_scopes` through `CaptureSource` for Aqua records or Opus's scoped facade for `opus.run.ended` (capturing failures/uncertain ordinary runs and bounded top-level schedule/webhook results while skipping completed ordinary/model runs, sub-runs, and feeds), writes raw rows into `aqua_memory_items`, and advances `aqua_memory_outbox_cursors` in one transaction |
| `aqua.memory.publish` | `crates/aqua-memory` | `aqua.message.posted`, `aqua.turn.ended`, `opus.run.ended` | Waits behind `aqua.memory`'s cursor (waking on capture commit or parked capture), embeds outside any transaction, and commits FTS5 and vector rows fenced by lease fence and base revision |
| `aqua.memory.purge` | `crates/aqua-memory` | `sanctum.athanor.purging`, `sanctum.shared_thread.purging` | Deletes every `AquaMemoryTables` row (items, source sets, tombstones, FTS5 entries, vectors) and blob reference for that scope under Arca's `PurgeCap<'x>`, then advances `aqua_memory_outbox_cursors` |

Every consumer reaction and its cursor update commit in one transaction. A reaction passes a record whose thread, turn, or standing is gone; one that cannot be read is an error, and the record is owed again. Outbox records grant no authority. Aqua does not consume a card-raised event: the turn learns the card ID directly from the call that raised it.

## 4. Core mechanics and invariants

### 4.1 Threads

Aqua distinguishes three kinds of own threads from Sanctum-owned shared threads:

| Kind | Row | Reached with | Turns |
|---|---|---|---|
| `daily` | `aqua_threads`, in an athanor | `AthanorTx` | Yes; one per day; default target for a paired channel |
| `workspace` | `aqua_threads`, in an athanor | `AthanorTx` | Yes; long-lived |
| `crew` | `aqua_threads`, in an athanor | `AthanorTx` | Yes; a thread with one crew member |
| Shared thread | Sanctum's, not Aqua's | `SharedTx`, on a `SeatCheck` | **Never** |

Every thread is a stateful surface with messages, files, tiles, and a canvas. A shared thread has equal seated members, no execution principal, and no assistant of its own. Messages posted there, and controls pressed on its canvas, are stored and delivered without starting a turn: turns exist exclusively in own threads, enforced by type.

Each own thread has a single runner and at most one live turn. Every step commits only while both the turn's fence and the home's lease hold, verified inside the committing `WriteTx`.

### 4.2 The pure core

All turn logic, the total `BrainToolCall` parser, and the pure capture value types (`CapturedMessage`, `CapturedTurn` carrying committed text, kind, and `source_scopes`) live inside the standalone `crates/aqua-core` crate, centered on a single pure, deterministic state transition function:

```rust
pub enum Scope { Athanor(AthanorId), Shared(SharedThreadId) }

pub struct TurnState {
    pub phase: Phase,                 // Idle | AwaitBrain | AwaitTool | AwaitCard | Ended
    pub beside: Option<SharedThreadId>,
    pub offered: ToolList,
    pub read_scopes: ScopeSet,        // only grows
    pub pending: Vec<PendingCall>,
    pub held: Option<HeldWrite>,      // a shared write waiting on its `aloud` card
    pub budget: TurnBudget,
    pub transcript: Transcript,
}

pub enum TurnEvent {
    UserMessage(Message),             // with the `Pointing` its author sent, if any
    BrainDelta(Delta), BrainToolCall(ToolCall), BrainDone(BrainEnd),
    ToolResult { call: CallId, result: ToolOutcome, read: ScopeSet },   // text, and at most one picture by reference
    CardRaised { call: CallId, card: CardId, read: ScopeSet },          // the raising call's own answer, and what it was worked out from
    CardSettled { call: CallId, outcome: Settlement },
    WriteHeld { call: CallId, widening: Widening },    // the writing transaction refused: wider audience
    ScheduleFired(ScheduleNote), SetAside, Stop, Timeout, Recovered(Vec<StepRecord>),
}

pub enum Decision {
    CallBrain(BrainRequest),
    CallTool(ToolCall),
    PostMessage(NewMessage),          // in its own thread
    SayAloud { thread: SharedThreadId, line: NewMessage },
    PutTiles(TilesSpec),              // tiles, in its own thread or a shared one
    RequestScopeCard(Widening),       // ask sanctum to raise the `aloud` card for a held write
    Wait(WaitFor),
    EndTurn(EndReason),
}

pub fn step(state: &TurnState, event: TurnEvent) -> (TurnState, Vec<Decision>);
```

`step` is total and deterministic: it uses no clock (time arrives as `Timeout`), no randomness, and no I/O. It holds no seat list and evaluates no audience: seats are always verified where the write commits (§4.7). **What a card was raised from is read before the wait.** On `CardRaised` the core joins `read` to `read_scopes` first and decides `Wait` after, so the turn holds those sources whether its person says yes, says no, or never answers. Because `crates/aqua-core` depends on `prima` alone, its rules compile and run independently of `crates/aqua` and `crates/aqua-memory`.

### 4.3 The shell

`aqua::engine` in `crates/aqua` runs one loop per own thread: read an event, call `aqua_core::step`, persist the new state and each decision as an `aqua_steps` row, commit, and then execute the decisions. Each decision's idempotency key travels with its downstream call so retries remain idempotent at the owning module:

| Decision | Performed by | Answers |
|---|---|---|
| `CallBrain` | A model reagent (`opus::Runs::start` of `r:local.openai`, `r:local.openrouter`, or any reagent exporting the chat function in `model_chat.json`, at the version its person uses unless the member's brain names one exactly), or a message over Opus's brain wire to the member's program session | `BrainDelta`, `BrainToolCall`, `BrainDone` |
| `CallTool` | `Gate::admit` on the `turn` plane, then the owning module's handler via `cyfrd`'s dispatch roster (including `canvas.read` and `canvas.apply` against Canvas, and Memory recall against `crates/aqua-memory`, preserving zero Cargo dependency between `aqua` and `aqua-memory`) | `ToolResult`, or `CardRaised` followed by `CardSettled` |
| `PostMessage` | `Messages::post`, inside the same transaction as the step | None |
| `SayAloud`, `PutTiles` in a shared thread | `Aloud`, in one `SharedTx` with the clearance of §4.7 | Committed, or `WriteHeld` |
| `RequestScopeCard` | `sanctum::cards` raises the `aloud` `Line` card; Aqua stores nothing | `CardRaised`, then `CardSettled` |
| `EndTurn` | Terminal write, `aqua.turn.ended`, and release of all resources held by the turn | None |

### 4.4 Turn state machine

A turn transitions through the following phases:

```
Idle ──UserMessage | ScheduleFired──▶ AwaitBrain
AwaitBrain ──BrainToolCall──▶ AwaitTool          (one or several calls)
AwaitBrain ──BrainDone──▶ Ended(answered)
AwaitTool ──ToolResult (all in)──▶ AwaitBrain
AwaitTool ──CardRaised──▶ AwaitCard
AwaitTool ──WriteHeld──▶ AwaitCard               (decides RequestScopeCard, then Wait)
AwaitCard ──CardSettled(allow)──▶ AwaitTool      (what waited is made again, and checked again)
AwaitCard ──CardSettled(deny)──▶ AwaitBrain      (the brain is told it was denied)
AwaitCard ──CardSettled(unanswered)──▶ AwaitBrain  (the brain is told that nobody answered in time)
AwaitCard ──SetAside──▶ Ended(waiting)      (its person said or answered something else)
non-terminal ──Stop──▶ Ended(stopped)       non-terminal ──budget spent──▶ Ended(budget)
non-terminal ──Timeout(turn)──▶ Ended(timeout)
```

Terminal `Ended(_)` states are absorbing and accept no further transitions. An unwatched turn that reaches an uncovered line ends as `waiting`; Sanctum's card outlasts the turn, and settling the card starts a new turn from the transcript. Ending a turn settles all runs it started.

**What a person says next ends no turn that waits for them.** A turn that does nothing but wait at a card is set aside (`TurnEvent::SetAside`) as its person says something else in its thread, from wherever they say it, and what they said has a turn of its own at once. It ends as `waiting`, as one does that nobody watches, but its cards stay open with the time they have. `thread.events` tells the two kinds of wait apart: a turn that goes on and does nothing else is `waiting`, and can be stopped, and one that is over but for its cards is `paused`. Each change of what is seen has a place of its own, so that a page which is open is told of it as well. Nothing of a paused turn runs, so Prism offers no *Stop* for it. Of both Prism says that they wait for an answer, with *Answer*, which has the card asked that its person put off, and of a paused one it does so for as long as it waits, whatever was answered after it. A turn that has something else under way beside its card is `working`. Their answer, or the end of that time, has it go on once its thread is free, and before a turn there that only waits for them too. One that waits at a card and has something else under way is set aside as soon as that has ended. Each turn that begins in the thread meanwhile is told what was asked and is not finished, and that it is not to be asked for again: of the last 20 that wait in the thread those whose person was there to be asked, with what waits and the first 300 characters of what each was asked. Where several messages were asked together they share those, at least 60 each. What a schedule says, a build that ends, and a control that is pressed set nothing aside. One that was asked beside a shared thread ends as it is to go on, if its person sits there no more.

**Each card has its own outcome.** A turn may wait at several cards. What its person says at one is kept with the call that waits there (`PendingCall::settled`), and says nothing of the others. As the turn goes on, a call that was refused, or that nobody answered for, is told the brain as that, each that was allowed is made, and each of the others goes on waiting at its card: it is not made again before that is answered, also where its person always allows the same by then. So a yes that was given is carried out, whatever was said at the card beside it, and in whichever order the two are heard. What a turn was told of its card and does not have, as where a release kept one answer of them all, it learns from the card itself (`Turns::learns`). **The same asked twice in one answer of the brain is one step** (`TurnState::seconds`), whatever stands for it: the first call is made, or asked about, and each other that asks the very same comes to what that one does, done, refused, or not known. So it is done once at most, also where its person always allows it. The same in a later answer, or in another turn, is another step, and each call of a program is an answer of its own. Where two calls are worded otherwise, whoever does them says whether they are the same, by the card that both come to (`Turns::shared`): the second is one step with the first then too, also where that card was answered, and its yes used, before the second was heard of.

**After a stop, only a yes has what waits at a card go on.** Stopping a thread ends the turn that goes on there, with its cards, and leaves those that wait at a card as they are, set aside or left by a turn that nobody watched. A yes given in its time still has such a turn go on. A no, a card that runs out, and one that is withdrawn do not: the brain is not asked, and the thread says in the home's own words what was not done, which file where it was of one, whether it was not allowed, nobody answered, or what it needed is no longer there, and what it was for (`Turns::leaves_off`). Where several messages were asked together nobody knows which of them it was for, and nothing is said of that. The turn is over then, unless another of its cards waits still or how that was settled is not heard yet: that one has a word of its own, or its yes has the turn go on. That is so of every card its person had not said yes to by then, also of one that was over before the stop and whose turn waited for the thread.

The one-hour deadline runs from the start of the turn. When a card their turn itself is waiting on is answered, or runs out after its five minutes ([sanctum.md](sanctum.md) §4.10), the whole turn gets a fresh hour, including any other calls it still has in flight, and a yes has it go on from the place that has among the home's records. Both are so too where the answer is quicker than the step that says it waits (`aqua_settled`). Of one that ran out the brain is told that its person said neither yes nor no, to say what is left undone, and not to ask again by itself. Should it ask for the same all the same, that is refused without a card for as long as the turn goes on. A live turn taken up when its home starts again also gets a fresh hour. If a card holds only a run started by the turn, that wait counts toward the turn's deadline. Such a run is over with its turn, so in the last five minutes of the hour it asks nobody any more, and goes on as if nobody had answered ([opus.md](opus.md) §4.2). The deadline ends a wait for the brain or a tool, and Aqua checks it again in the transaction that would accept the answer or make the next write.

**Stop-versus-reply ordering (first committed terminal event wins).** Terminal `Ended(_)` states accept no further events and emit zero decisions (no stray `PostMessage`, no `CallTool`, and no unexpected log):

- `AwaitBrain + Stop -> Ended(stopped)`: any subsequent late `BrainDone` or `BrainToolCall` is an idempotent no-op with zero stray reply or unexpected log.
- `AwaitBrain + BrainDone -> Ended(answered)`: any subsequent late `Stop` is an idempotent no-op preserving the committed reply with zero unexpected log.
- In `crates/aqua`'s engine runner, if a `Stop` signal is already pending before a racing brain result commits its step transaction, the runner feeds `Stop` first (`Ended(stopped)` and settles the run cleanly); once `BrainDone` has committed, a late `Stop` observes `Ended(answered)` quietly. The runner stops waiting on a program exchange as soon as the turn's fence closes, including while the program acknowledges a post or reply.

**Ending a turn begins nothing.** `thread.stop` only takes away (`reduces_authority: true`), so neither a spent allowance nor a depleted disk refuses it. It, `aqua.standing`, `aqua.seat`, and the engine giving a turn up all end a turn on Arca's `Control` lane and start none. `aqua.next` then begins what the thread holds next—a turn whose card was settled meanwhile, or what was said and is not answered—on the `Normal` lane, which waits while the disk is depleted. A step that lands an answer begins the next turn in its own commit. What begins spends no allowance of its own: the message or the yes that asked for it was counted when it came.

**A stop holds back all the thread was told by then,** whether or not a turn is live: the place is kept with the thread. None of it begins a turn; it is told to the turn that answers what the person says next. A turn whose card they said yes to is no part of that, and goes on.

**What is asked is answered by a turn that was told it.** A turn takes the oldest of the messages that wait for an answer which its brain can be told whole at once (`brain::Takes`): a model within the 262,144 bytes that `run.start` takes, and a program within as many of context. Only those count as answered, and the rest wait for the next turn. What is taken along besides has what the first of them leaves, and at most half of it all: what is not finished in the thread, and then what was said where the turn is asked beside. Both are chosen whole and the newest first, 20 of each at most. Where something is left out of either, for its size or its number, or of what a program is told from before, the brain is told so, and to say so if it is asked about that. A program that goes on with its session counts as having heard what a post held that it took, and no more: what was left out of it (`brain_missed`), and what was said and never posted, is told it next. A turn has read, of a shared thread, what it was told of it, and of what waits in its own all that the turn had read that chose it.

**One place asks whether a turn may begin.** `Turns::begin` asks `Sanctum::may_go_on` for the person and the standing that asked, in the transaction that begins the turn. Whose standing acts no more has it ended unanswered, and what comes after it is next. Whose account cannot be read ([sanctum.md](sanctum.md) §4.7) has it wait as it is, and so does a turn that is under way: its carrier leaves it, a home that opens passes it by, and `aqua.next` takes both up on `sanctum.person.resumed`. Ending a turn asks neither.

**A turn that fails says why.** `thread.events` carries, with `failed`, one of the closed reasons of `Unanswered` in `contracts/catalog/thread.yaml`. `crates/aqua/src/unanswered.rs` alone reads it from how the turn ended; the words of a provider, a program, or a reagent are in none of them. A program that failed for a reason with no word of its own there is told of in the home's sentence for that refusal (`says`, beside `program_failed` alone, and only where it says more than that it did not answer), on a screen and in a chat alike. `nothing_runs` and `fault` stand for many causes: `Aqua::unexplained` counts those turns by the home's own name for each, and `cyfrd` writes that name to its log. A model that was not asked since its person said no to its key, or did not answer the card for it, is told as that (`said_no`, `nobody_allowed`), whatever its reagent answered. Prism holds one entry for each, with what its person can do next (`web/prism/app/src/unanswered.ts`), and a chat is told it in the same words. Where whoever does not run the CYFR can do another thing about it, as with a key that is missing, the entry says so to them. Where a key is shared with them that goes to another address than their Aqua's model is asked at, the application says that in its place, to whoever reads it, by what it reads of their shares already: which key, who shares it, where it goes, where the model is asked, and the way to *Your Aqua* (`web/prism/app/src/keyed.ts`). A chat is told neither who administers a CYFR nor what is shared with its person, so it has one sentence of its own there that holds for all of them: nobody who runs the CYFR is sent to themselves, no guest is told to do what only its owner can, and whoever was lent a key reads that it works once the model's address is the one it is for.

**What has to wait holds up nobody else.** `Turns::begin` takes the oldest that may go on, of the settled turns first and then of what was said. A message it passes over, a chat's while its person's directory is unread, is marked on its own row (`waits`): it is told to no other turn, a later answer does not count as its answer, and it is answered in its place once it may be. A stop holds it back with the rest, also one that comes as its turn has just begun, and a program is told it then with what the person says next. A turn that is under way and has to wait does keep its thread: what is said behind it is answered once the account is read, or once the person says more or stops it.

**What can never go on lets the next go on.** A standing that is suspended or revoked while what it asked waits in a thread has `aqua.next` look at that thread again, also where no turn is live. An account that was closed ends all that was asked by then, whoever reads the account since. Each message and each turn keeps the place, among the home's outbox records, of what asked for it: the message itself, the schedule or webhook that fired, the turn that ordered a build, or the person's yes on a card. `may_go_on` refuses for good what is no later than the closing ([sanctum.md](sanctum.md) §4.7). No clock is asked, and a record that is heard late has the place it was given: a yes from before the closing takes up nothing. A no, or a card that is withdrawn or runs out, is no asking: the turn keeps its own place. A carrier that was handed the turn before and begins after is refused at its first step, and ends it. What its person says, or allows on a card, after the closing begins as any other, and is told what is over as something said before.

### 4.5 Crash recovery

When a home starts up, each own thread whose turn is non-terminal receives `Recovered(steps)`. Any `done` step is replayed into state without re-executing its side effect. A `pending` step whose run is written down waits for that run. A `pending` read, message post with its idempotency key, or brain call is executed again under the same key. A `pending` tool call goes by its operation's `replay`: `safe` is made again, `keyed` as below, and `never` is not. Every step that is not made again is marked `uncertain`: the brain is told the outcome is unknown, and the action is never repeated silently. Whenever nobody knows whether a tool call was done, after a restart or not, the person is told so in the thread too, once and in fixed words that name the operation, whatever the brain says of it.

**A keyed call is made again only while its key is kept.** Every call of a step, a model's run among them, goes to the Gate with the time the step was written (`RawCall::first_at`). The Gate keeps a key for the 30-day idempotency retention window ([sanctum.md](sanctum.md) §4.12); past it the key is free and the same would be done twice, so the Gate lets the call in no more, in the very write that would admit it, and the step is `uncertain`. A model's run that is refused so ends the turn as `model_unsure`. The Gate refuses whoever may not ask now before it looks at the key, as one who has left the shared thread the call reached: of a call that may have been made before, that says nothing of the first, and the step is `uncertain` too. The step itself says whether it may have been: its call is marked as handed out (`aqua_steps.handed_out`) in a commit of its own before it goes, and no clock is asked. Within the window, the Gate says what that key is:

| What the Gate has of the key | What comes of it |
|---|---|
| Nothing, within the 30-day window | The first call never reached the Gate; it runs as the first call |
| That the first call ended, and the kept owner answer is still retained | A repeat, which only reads and gives the kept answer |
| That the first call ended, but the kept owner answer expired, or that it was let in and not that it ended | `uncertain`, also when the batch committed. Nothing is done again; after a `canvas.apply` the brain reads the canvas, where the revision and its writer say whether it was drawn |

### 4.6 Authority inside a turn

- **Standing lifecycle.** A turn is admitted under its person's standing and records it; a standing change terminates it at its next step, and a scheduled turn does not start once its creator's standing was suspended, also where it was given back since. What waits for its thread to be free, or at a card, keeps the revision of the standing that asked for it: once that was suspended it is not answered, given back since or not, and what was said by different revisions is never answered as one (`sanctum::Sanctum::may_go_on`). What an older release left waiting names no revision and goes on by the right there is, until `aqua.standing` hears that this one was lost.
- **Offer vs. admission.** The brain is offered only the tools listed on the crew member's tool list. That list is merely an offer: every `CallTool` passes through `Gate::admit`.
- **Runs.** A turn lists, reads, and stops any run of its person, one that a schedule or another turn started among them: it acts for that person, and a stop asks nobody. What it is told of a run, by a stop too, brings that run's `read_scopes` into the turn's own.

### 4.7 Acting in a shared thread

A person's Aqua acts for them in a shared thread strictly under their live seat, standing, vault, shares, and consent cards:

- It reads only shared threads in which its person is currently seated, each read through a `SharedRead` backed by a `SeatCheck`.
- Nothing leaves an athanor for a shared thread except lines the person says aloud, what they draw and press on its canvas, and what their Aqua says, places, or draws there during an active step of a standing turn.
- `read_scopes` grows with every `ToolResult`, every `CardRaised`, every recall, and every stored row loaded (§3.4).
- **A program's session keeps its sources.** A program remembers all it was told in its session, also what no message of the thread says. Before a turn hears anything of a program that goes on with a session, the `read_scopes` of every turn that was in it are added to its own, a turn that goes on from a card included. A session is one by the step that began it (`brain_began`) and not by what its program calls it: one begun in place of one that is gone has none of its sources, whatever its name, and no turn goes on with a session that was said to be gone, or whose name its program has given to a new one, also while the turn waited for it. A session is its program's: a turn that another program thinks for begins one anew, though that program calls one the same. Another session of the program's may write to this one, and it may have read anything a program was told. So where one wrote, or may have (`BrainSaid::Written` and `Woke`, [opus.md](opus.md) §4.10), the turn has read what every turn had that a program thought for. That is stored before anything the program says next is heard, a call above all: what it calls is judged by what the turn has read by then. A turn has read the same where its program was asked and something else than what the program said ends the turn, as a stop or its time does: what it said last, and what it was told, is not known. That is stored with the end of the turn. And so has a turn that goes on with a session whose last process was not heard out (`BrainBegan::unheard`, [opus.md](opus.md) §4.10): a program at rest may have been written to as well, and whoever listened to it may have left before they could store what it said, be it for the same turn that is taken up again.
- **What a turn is told from is stored before it is used.** What a model's reagent drew on to say which pictures it takes is in the turn's `read_scopes` before the model is asked, so the run that asks it starts with that too. What the scrolls were written from that a program is given is there before the turn hears the program (`Brain::drew_on`).
- A question asked beside a shared thread sets `beside`. That turn—and all work it starts—reaches only that thread: it posts to no other thread, draws on no other shared canvas, and its Memory items carry that thread's scope.

**The commit is the authority.** Every `SayAloud` and shared `PutTiles` commits in a single transaction that verifies all three checks in the same snapshot:

1. The writer's live seat: the `SharedTx<'_, 'x>` opens only against a `SeatCheck`.
2. The thread's live seat set and current audience revision.
3. `sanctum::Flow::clear(tx, &said)`, where `said` holds the turn's `read_scopes`, the caller, and the digest of the exact payload being written. It returns either `Cleared<'x>` (valid for this transaction alone) or the full `Widening { thread, sources, audience_rev }` payload.

If any seated member cannot open one of the sources, the write succeeds only when a settled `aloud` card covers all of those sources in that thread at that audience revision. Otherwise, nothing is written: the core receives `WriteHeld(Widening)`, emits `RequestScopeCard` and `Wait`, and after `CardSettled(allow)` retries and re-checks the write. A member who joined in the meantime increments the audience revision, prompting the person again; a member who left only narrows the audience, so the revision does not rise and no prompt is needed. If the writer lost their own seat, check 1 fails whatever was allowed before.

This enforces Sanctum's contract ([sanctum.md](sanctum.md) §4.11); Aqua adds the compile-time guarantee that every shared write requires the `Cleared<'x>` produced in its own transaction. A batch drawn on a shared canvas is held to the same three checks by Canvas, in Canvas's transaction (§4.11).

### 4.8 Crew, soul, and rules

**Aqua is a role that one of the crew has.** What an Aqua is told (the soul), what it may use, and what it keeps, its notes and its memory, are its own and stay as the role goes from one to another. It has no model and no program: it thinks with those of whoever has it (`is` in `crew.list`). `crew.make_aqua` gives it to another, from whoever was seen to have it: where somebody else has it by then nothing is done (`changed`). That asks for no card, since it gives nobody a right. Whoever is added to the crew while nobody has it, and not as one who is retired, has it from then on. Whoever has it is not retired before another has it, and nobody who is retired is given it.

- **While the Aqua is nobody, what is said to it waits.** The message is kept, and the home says so in the place where it was asked, a chat in that chat, once of each question for each reason. What it says names the reason (`waits: nobody`) for a page to lead on from. `crew.set` and `crew.make_aqua` look again, so it is answered without being asked a second time.
- **A turn has who it began with.** It keeps the member whose brain it has (`member`, `as_aqua`) and the revisions it began at, and goes on with them whoever has the role by then. The next begins with whoever has it.
- **Each is told who it is.** Before anything else a turn says the title of whoever answers it, and whether as their person's Aqua: then it is called by either name. Whoever has the role has threads of its own beside that, as any of the crew, and is told there that it is not Aqua in them: it answers as itself, with its own text after the soul and the rules, and its own tools. One who reads `crew.list` in a turn is told which of them it is (`you`). Where others of them answered in its thread before it, it is told that those answers are not its own, and by whom they are. Beside a shared thread it is told that the others there know it as its person's Aqua, and not by its name.
- **A thread keeps who it was.** Each message, tile and turn in a person's own thread says who of the crew it is by, what they were called then, and whether they spoke as Aqua (`by`). It stays so as the role goes on, and as they are called otherwise or retired. In a shared thread nothing of that is written or told: what somebody's crew is called is their own to read.
- **A member has a name and a title.** The `name` is what every call and every row means it by, for good; nobody is shown it. The `title` is what its person calls it, in their own words and letters, and may be changed like the rest. It is kept as it is read (`sanctum::usual`): on one line, without what nobody sees, each letter in its usual spelling, and no longer than that may be written. Two who are not retired are not called the same, in capitals or not, and nobody as the Aqua or the rules are.

`aqua.fill` gives each athanor what the release tells of Aqua, read by `aqua::seed::Shipped` (`crates/aqua/src/seed.rs`): the soul from `seed/aqua/aqua.md`, without the settings before it, and the rules from `seed/aqua/rules.md`. Both are text in rows, so they cost nobody storage, and a person who is full is brought them all the same. A home that is opened without a release brings nothing and owes nothing: the first opening with one owes it to every athanor. Each records the digest it shipped with. **What nobody changed follows the release; what a person changed is kept, and the new one is offered beside it.** That goes for each part by itself: whoever chose the tools alone is told the next release's words. `crew.inspect` answers one of the crew, or the rules, whole: it leaves out what nobody chose, and says beside it what this release has there. `crew.set` replaces the whole, and reads what is left out as chosen by nobody, so that a `set` of nothing puts the soul or the rules back as they came. A member comes with no release: it has a title and a model or a program of its person's choice, and its own text may be empty. **A member's face is part of that whole** (`avatar`): the names of the parts and colours its person chose from the set the release ships (`skills/avatars/set.json` of the scroll every athanor begins with, read by `aqua::seed::Faces` from the version Compendium loaded), and no drawing and no colour of one's own. Aqua judges what a `set` changes, as it is written: a palette, a light, a slot, a part or a colour that is none of the set's is refused, as is a slot filled twice, and in a home that ships no set every name is none of the set's. What stood already and comes back unchanged is not judged again, so a face that names what a later release ships no more stops nothing: it is kept through every other change, its other slots are changed one by one, and what is gone can be taken off. What is worn is kept in the order of the set's slots, so that the same face is the same revision. It is a revision as any change is, kept beside it (`aqua_crew_revisions.avatar`); `crew.list` and `crew.inspect` say it, and left out the face is by the name again. A face is put into nothing that a turn is told of its own accord. A person's Aqua has its own face, and the rules have none. The page of one's Aqua says of a member whose brain names one version of a reagent that a later one is here. Where a later version is in use, it has them go by that: it shows what changes, and sends what `crew.inspect` said with the version alone taken out, and `in_use`, the digest of the manifest of the version it showed. The home holds that against the version in use in the transaction that writes, and answers `changed` where another is in use by then or none; one that was built anew with the same manifest is not told apart. A person's own text is given up only for the release's words they were shown: `crew.set` names that release, and one that came since is answered `changed`. A text is their own as they chose it, also where it reads as the release's does, and then stays through the next one. Each crew member points to an immutable revision, and every edit that changes something creates a new revision. In the thread of one who is retired, or was never there, the person's Aqua answers what is said from then on; `thread.list` says so of the thread as the member stands now (`retired`), and each turn of `thread.events` names who answers that one. A turn that is under way as they are retired goes on with the revision it began with, also once a card it waits for is settled. The page asks for that anew when such a thread is opened and when the home is back in reach, and sends nothing in it until it is known who answers. One who is there and cannot be read, or whose revision is not found, is answered for by nobody: what is said there is refused, and what was accepted before stays due. What a turn came to is written whatever goes wrong in beginning the next one: each beginning is a part of the transaction by itself (`WriteTx::apart`), undone alone. What was asked stays due, whoever asked is told once and where they asked it, a chat in that chat, with the reason (`waits: not_begun`), and no other thread waits for it; `crew.set` looks again.

**When one of the crew last answered with what it thinks with now** is in `crew.list` (`answered_at`): the time, as itself or as Aqua, and nothing of what was said. A turn keeps what thinks for it as it begins (`thinks_with`): the reagent and the model, or the program and which of its accounts it may be signed in to ([opus.md](opus.md) §4.10), whichever of its models it takes. The last message counts that a turn answered by the same has posted: one that its person stopped, and that ended by their no to what it waited for, has answered nothing. So nothing is said once the program may be signed in as another, or a turn ended since it said that nobody is, until that member answers anew, and nothing while somebody is at its terminal. A turn that began before that and is answered after it says nothing either. It is how a page knows that a program works which cannot say whether it is signed in. Whether the vault has a key for a model is not in it.

**A scroll is an entry, and none of the crew's.** The Compendium keeps the scrolls a person uses, and Opus mounts them for a program that thinks ([opus.md](opus.md) §4.10). A model alone is given none. Aqua finds, activates, and switches off entries by the `entry` family's operations, `entry.deactivate` among those a person's Aqua may use until they say otherwise. The scroll that ships, `s:local.cyfr`, holds `avatars`, `builder`, `canvas`, `capability-acquisition`, `packs`, `planner`, `research`, and `web`: `canvas` teaches reading, drawing, and making 3D with the operations of [canvas.md](canvas.md), and `builder` teaches writing a reagent, with the reagent guide beside it. No text that ships names an entry the release does not seed ([compendium.md](compendium.md) §4.9).

### 4.9 Tiles, cards, notes, attachments, and schedules

A tile and a card are two things, with two owners:

- **Tiles** belong to `crates/aqua` (`tile` family, `aqua_tiles`): content a person's Aqua places in a thread, with declared acts and published state, carrying no authority. User actions on a tile arrive as operations through the Gate. A canvas node may show one by its ID; whoever draws that node reads the tile from Aqua under their own right to the thread.
- **Cards** belong to Sanctum: Aqua never spawns, stores, formats, renders, or settles them. When a tool call requires one, the Gate, Opus, or Canvas asks Sanctum to raise it; `crates/aqua` calls `sanctum::cards` only for the `aloud` card of its own held write. In both cases, `crates/aqua-core` decides `Wait` and resumes on `sanctum.card.settled`.

Neither Opus nor Canvas calls Aqua directly. A schedule bound to a thread commits `opus.schedule.fired`, a press on an own thread's canvas commits `canvas.acted`, and `aqua.wake` posts the note and starts the turn in the same transaction that advances its cursor.

### 4.10 Memory

Memory lives in its own independent crate, `crates/aqua-memory`, with its own `AquaMemoryTables` marker (`prefix = "aqua_memory_"`), its own migrations (`crates/aqua-memory/migrations/`), and zero Cargo dependency on `crates/aqua` or `crates/compendium`. Each memory item's scope is where it was learned: either the person's athanor or the shared thread where it was said. Its two index tables carry the same `scope_id`—a single projection of the items rather than a per-reader copy—declared in `crates/aqua-memory/migrations/`. Its FTS5 shadow tables must pass Arca's authorizer, as specified in [arca.md](arca.md) §4.3.

1. **Capture.** Inside the capturing `WriteTx<'x>`, `aqua.memory` calls `sanctum::Reactions::enter(tx, record)` to obtain a transaction-branded witness (`AthanorGrant<'x>` or `SeatCheck<'x>`), skipping cleanly and advancing its cursor when a shared thread has no seated members or the source row is already purged. For `aqua.message.posted` and `aqua.turn.ended`, it reads `CapturedMessage` (under `CaptureScope`) or `CapturedTurn` (under `AthanorGrant<'x>`, because turns exist only in own threads) via its stateless `aqua_memory::CaptureSource` port (bridged by `cyfrd::CaptureBridge` to `aqua::ports::Capture`); for `opus.run.ended`, it calls `opus::Runs::get(&tx.athanor(&grant), run_id)` ([opus.md](opus.md) §3.1) and captures the committed outcome summary and `read_scopes` from `RunView` (skipping cleanly if the run row is already purged). It then inserts raw rows into `aqua_memory_items` with their `source_scopes` and advances `aqua_memory_outbox_cursors` atomically in that same transaction. Capture is durable before it is fast: nothing is summarized or embedded on the write path.
2. **Publication.** `aqua.memory.publish` trails `aqua.memory`'s cursor as its own consumer, distills and embeds items outside any transaction, and publishes each item and its index rows fenced by the committing transaction's lease fence and base revision.
3. **Recall.** Opens the caller's `AthanorRead`, plus a `SharedRead` for each live seat returned by Sanctum's `Admitted::seats(tx)` whose person lets their Aqua listen in that thread. The one thread a turn was asked beside is read whatever that says, since its person asked about it. It then filters provenance before applying candidate limits (via the smaller of visible or hidden source sets in `aqua_memory_sources`), and merges ranks in memory. Any athanor item whose `source_scopes` includes a scope the caller cannot currently open is dropped. During a turn, `crates/aqua` invokes recall via `CallTool` through `Gate::admit` on the `turn` plane (dispatched by `cyfrd`'s roster to `crates/aqua-memory`); everything returned by recall is added to the turn's `read_scopes`, including its `source_scopes`.
4. **Seat loss** requires no deletion: without a live seat, no `SharedRead` can open, immediately cutting off that thread's items and causing any personal items derived from it to be filtered out by rule 3.
5. **Forgetting.** `memory.forget` deletes a single item and its index rows (reclaiming any unreferenced `aqua_memory_sources` row, and recording a temporary tombstone in `aqua_memory_forgotten` only while a waiting turn has not reached its terminal end). When `thread` is omitted, the person may always forget their own athanor item regardless of source thread seats; forgetting a shared-thread item requires a live seat and removes it for everyone in that thread. Purging an athanor or shared thread deletes all of its rows through `aqua.memory.purge` under `PurgeCap<'x>`.

**Default:** embeddings are generated by a model reagent run under the same consent rules as any other run *(Not built yet; alpha recall uses FTS5 full-text search)*. **Override:** a local embedder linked into `cyfrd`. A home with neither retains FTS5 full-text recall. Full-text recall finds a word whole, or by how it begins where four letters of it or more are given. Writing that puts nothing between its words, as Chinese and Japanese do, is one word to it from one mark to the next, so a word in the midst of such a text is not found.

### 4.11 The canvas

Aqua's part in a thread's canvas is what a turn asks of it, what a person's message points at, what a press wakes, and how a brain is shown a picture. The document and its rules are [canvas.md](canvas.md)'s.

**A turn draws with ordinary tool calls.** `canvas.read` and `canvas.apply` are `CallTool` on the `turn` plane, with no decision or event of their own:

- **A brain never writes a thread ID.** Its form of both operations, and of `file.offer` and `file.withdraw`, which it has where its turn was asked beside a shared thread and always says `beside` to, has `beside: true` in place of `thread`. Without it, the core fills in the turn's own thread, also when the turn was asked beside another. With it, the core fills in the shared thread of `beside`; a turn that has none is refused before the Gate. Canvas checks the thread again, against the turn's `place` under its live fence (§3.3). `tile.list` takes either: `beside: true`, or the ID of a shared thread its person has their Aqua listen in. With neither it lists the tiles of the turn's own thread. `file.offers` takes either too, and one of the two: no files are offered in a turn's own thread.
- **A newer canvas is an answer.** `changed` comes back as a `ToolResult`: nothing was drawn, and the brain reads again and decides again.
- **A shared canvas may ask first.** When Canvas finds a wider audience, it writes nothing, raises one `aloud` line for the whole batch, and answers `asked`. The core gets `CardRaised { call, card, read }`. After `CardSettled(allow)` it makes the call again as a new step, with a new key and the same content, and Canvas decides afresh.

**Pointing.** The brain gets a message's `Pointing` as data beside the words. The core reads its shape and resolves nothing: the turn asks `canvas.read` what still holds. A message sent `aside` points at the shared thread's canvas, so its turn asks with `beside: true`.

**A press wakes the presser's own Aqua, in their own thread alone.** `aqua.wake` takes the `Told` of a `canvas.acted` record ([canvas.md](canvas.md) §4.8) in the transaction that passes it, and posts a home note naming the person, the control's label as they read it, who drew it, and the values, quoted as data. The note carries the `Told`'s `source_scopes` and opens the turn as a `UserMessage`. In a shared thread nobody's Aqua is woken: the act stands on its node, attributed to who pressed it, and a turn asked beside the thread reads it there.

**Pictures.** `file.look` ([opus.md](opus.md) §4.13) lets a turn see a picture in its person's files, such as a generator's preview:

- **A turn keeps a reference**: path, revision, and hash, and never the bytes. A result has at most one, and a request carries only the newest of the turn; an older one is named in words.
- **The bytes are read as the brain is asked**, through `opus::Files::at` and Arca. A model reagent gets the result as text, then a user message with the home's words naming that call and one `prima::model::Block::Image`. A program brain gets the same two in its `BrainPost`, as `BrainBlock::Text` and `BrainBlock::File`.
- **It counts toward the 262,144 bytes `run.start` takes.** To make room, the model request drops any leading replies whose trigger fell outside the history window, then the oldest whole exchanges. An exchange starts with a person's message or a home note and keeps the context beside that trigger and what came of it. The pending messages and their calls and results stay together. When a turn answers after omitting a person's earlier messages, Aqua says so once just before the reply. If there is still no room, the picture is left out and the result says so.
- **What cannot be shown is said.** A model whose `media_types` lack the picture's kind, and a file that changed or went since, are each named in the result, and nothing is shown in the picture's place.

## 5. Security rules

- **No forged witnesses.** Neither `crates/aqua` nor `crates/aqua-memory` constructs `Admitted<Op>`, `SeatCheck`, `Cleared`, or `Secret<T>`, or holds `SecurityCap`; `trybuild` tests in each crate enforce every rule. `crates/aqua-core` depends on `prima` alone and cannot even name persistence or authority witnesses.
- **Gate-mediated effects.** Every effect outside a crate's own tables—including Memory recall from a turn—requires Gate admission on the `turn` plane. Refusals return to the brain as a `ToolResult`, never as an empty response.
- **Untrusted model output.** Model output is parsed into `BrainToolCall` by a total parser in `crates/aqua-core`; any unparseable tool call is refused.
- **Strict principal isolation.** No code path allows one person's turn to use another person's seat, vault, or standing answers.
- **Commit-time audience verification.** Every write into a shared thread is judged inside its committing transaction against the live seat set, never against a seat list observed earlier by `crates/aqua-core`.
- **Nobody else wakes an Aqua.** A press starts a turn only for the person who made it, in a thread of their own. What its note quotes is data: anything the turn then does passes the Gate.
- **Containment.** A bug in any Aqua crate cannot widen authority: the Gate, Arca's scoping, and Teller enforce the boundary independently.

## 6. Testing and speed budget

Test suites across all three crates verify pure turn logic, in-memory engine and Memory behavior, catalog conformance, and compile-time witness invariants:

| Suite | Command | Budget |
|---|---|---|
| Rules (pure core) | `cargo test -p aqua-core` | under 1 s |
| Shell and thread store (Arca's in-memory home and §7 doubles) | `cargo test -p aqua` | under 10 s |
| Memory (capture, publication, recall, purge on Arca's in-memory home) | `cargo test -p aqua-memory` | under 10 s |
| Conformance (generated catalog examples) | `cargo test -p aqua --test aqua conformance::` · `cargo test -p aqua-memory --test aqua_memory conformance::` | under 60 s |
| Compile-fail | `cargo test -p aqua --test compile_fail` · `cargo test -p aqua-memory --test compile_fail` | in each crate's budget |

No test in `aqua-core`, `aqua`, or `aqua-memory` starts Locus, Docker, or a browser. One suite of `crates/aqua` (`tests/aqua/timed.rs`) has a home keep the time a transaction has where it is served (`arca::testkit::keeps_time`, [arca.md](arca.md) §4.2): with each statement slowed (`arca::testkit::slows`), the first message of a home and one said after twenty-four others are said at the first asking. Every other has a home that lets a transaction take as long as it takes. Rule tests in `crates/aqua-core` are table-driven rows of `(state, event)` paired with expected outcomes, asserting both stop-versus-reply orderings (`Stop` first followed by late `BrainDone` or late `BrainToolCall` yielding `Ended(stopped)` with zero stray reply or unexpected log, and `BrainDone` first followed by late `Stop` yielding `Ended(answered)` preserving the committed reply with zero unexpected log). Property tests verify that `step` never panics, terminal states accept no events, `read_scopes` never shrinks, a held write is never retried before `CardSettled(allow)`, and no turn waits on a card before it holds the card's sources. Crate tests in `crates/aqua` assert both stop-versus-reply engine orderings (including pending `Stop` winning ahead of an uncommitted brain result, and late `Stop` after a committed reply), mutate a shared thread's seats between decision and commit to prove the write is refused, and prove that a `canvas.acted` record handled twice posts one note and that an act on a shared canvas starts no turn.

## 7. Test doubles and integration contracts

`crates/aqua` and `crates/aqua-memory` build concurrently against test doubles from lower layers until each owning crate lands (`crates/aqua-core` needs only `prima`):

| Needs | Used by | Builds against until the owner lands |
|---|---|---|
| `opus::Runs`, `opus::Programs` | `aqua`, `aqua-memory` | `opus::testkit`, scripted from `model_chat.json` and `brain_wire.json` |
| Sanctum's Gate, cards, seats, and flow clearance | `aqua`, `aqua-memory` | `sanctum::testing` (`AllowGate`, `RefuseGate`, `lines(script)`) |
| Arca | `aqua`, `aqua-memory` | Arca's in-memory home |
| Compendium's builds | `aqua` | `compendium::testkit` |
| Canvas's operations, `Told`, and a scripted `asked` | `aqua` | `canvas::testkit::FakeCanvas` |
| `aqua_memory::CaptureSource` | `aqua-memory` | `aqua_memory::testkit::FakeCaptureSource` (in-memory scripted `CapturedMessage`/`CapturedTurn` map honoring `CaptureScope`) |

`crates/aqua` publishes the five catalog files with operations, for `thread`, `message`, `crew`, `note`, and `tile`, and `tiles.yaml`, which has the stream `tiles.changes`, along with `aqua::testkit` (a scripted thread store behind Aqua's handlers), and `crates/aqua-memory` publishes `memory.yaml` along with `aqua_memory::testkit`, so Prism's application and the chat gateway can generate their calls independently.
