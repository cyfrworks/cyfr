# Arca: the persistence toolkit

> **Path:** `crates/arca` · **Layer:** Layer 1 · **Language:** Rust (library in `cyfrd`) · **CI lane:** Kernel fortress
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) §6 · [Security](../SECURITY.md) §3 · [Verification](../VERIFICATION.md) · [Prima](prima.md) · [Sanctum](sanctum.md) · [Canvas](canvas.md)

## 1. Purpose and non-goals

Arca gives every domain crate everything required to store its data safely—scoped transactions, leases, outbox delivery, blobs, migrations, and storage reserves—while storing no product data of its own.

**Owns**

- The home's SQLite file: opening, its single writer thread, its read connection pool, and its pragmas.
- The lease on that file, its monotonic generation, and its write fence.
- The typed transaction handles (`WriteTx`, `AthanorTx`, `SharedTx`, `SecurityTx`, `ReadTx`, and `PurgeTx`) and the `SeatCheck`, `AthanorGrant`, and `PurgeCap` witnesses they require.
- The durable outbox, the closed consumer registry, and in-memory head signals.
- Content-addressed blobs: staging, publishing, reading whole or by piece, and collecting immutable bytes on local disk.
- The claim, log, and copies of a home that is kept in object storage as well, reached over a relay whose key the home never holds.
- The storage reserve monitor and depletion latch.
- The migration runner and static/authorizer checks proving every domain touches only its own tables.

**Never owns**

- Product tables. Threads, runs, entries, sessions, and vault rows live in the domain that owns them; any pull request adding a product column to Arca is rejected.
- Authorization decisions about people. Arca verifies that a grant or seat check was minted; Sanctum decides whether to mint it.
- Plaintext credentials or keys capable of decrypting them.
- An event bus, scheduler, or cache of domain data.
- A second database engine. There is no Postgres adapter and no SQL dialect abstraction.

## 2. Layer, language, binary, and dependency rules

Arca encapsulates SQLite and object storage behind domain-safe types:

| Property | Value |
|---|---|
| Path | `crates/arca` |
| Layer | Layer 1 |
| Language | Rust |
| Linked into | `cyfrd` |
| Allowed dependencies | `prima`, `rusqlite` (bundled SQLite with `hooks`, `backup`, and `blob` features), `rustix`, `serde_json` (outbox payloads), `tokio` (sync primitives only) |
| Forbidden dependencies | Any other workspace crate, `serde_json` outside outbox payloads, any HTTP server |
| Unsafe code | `#![forbid(unsafe_code)]` |
| Exclusive dependencies | `rusqlite` may appear in no other crate's manifest, and `object_store` in none (workspace check) |

`rusqlite::Connection`, `Transaction`, and `Row` never appear in a public signature. Domains see only `Stmt`, `Params`, and `Record`.

## 3. Public contracts and owned state

### 3.1 Types

Process-level store handle, opening result, and write lanes:

```rust
pub struct Opening {            // answered once per process by Store::open
    pub store: Store,           // Clone; the handle every part is given
    pub cap: SecurityCap,       // not Clone; bound to this opening's identity; cyfrd hands it to Sanctum alone
    pub lease: LeaseKeeper,     // cyfrd runs its renewal on the reserved runtime
    pub standing: FileStanding, // Fresh | Continued | RestoreDeclared(id)
}
pub enum OpenError { Held, Late, RolledBack { row: Option<Mark>, floor: Mark }, UnknownMigration,
                     Elsewhere, Unreached, ClaimTooLarge, Unclaimed, Behind, Unrestorable, /* … */ }
pub enum LeaseLost { Taken, StoodStill, Unrenewed, GaveUp, Unreleased, Claimed, Unshipped } // §4.1, §4.10

impl Store {
    pub async fn write<T, E, F>(&self, lane: Lane, f: F) -> Result<T, E>
    where F: for<'x> FnOnce(&WriteTx<'x>) -> Result<T, E> + Send + 'static,
          T: Send + 'static, E: From<StoreError> + Send + 'static;

    pub async fn read<T, E, F>(&self, f: F) -> Result<T, E>
    where F: for<'x> FnOnce(&ReadTx<'x>) -> Result<T, E> + Send + 'static, /* as above */;

    pub fn blobs(&self, quota: Arc<dyn Quota>) -> Blobs;
    pub fn signal(&self, head: Head) -> watch::Receiver<u64>;
    pub fn generation(&self) -> Generation;
    pub async fn mark(&self) -> Result<Mark, StoreError>;   // (generation, authority_rev), as committed (§4.9)
    pub fn reserve(&self) -> ReserveState;      // Ok | Depleted, from memory
}

pub enum Lane { Control, Normal, Audit }

impl Blobs {                    // outside any transaction; a `BlobRef` comes from a row its caller could open (§4.5)
    pub async fn read(&self, blob: &BlobRef) -> Result<Vec<u8>, Refusal>;                // whole, held to its digest
    pub async fn piece(&self, blob: &BlobRef, index: u32) -> Result<Vec<u8>, Refusal>;   // one 128 KiB piece, held to its own hash
}
```

**Branded transaction lifetimes.** Every transaction receives a fresh invariant lifetime brand (`for<'x>`), and every witness minted inside it carries that brand, so no two transactions can ever share a witness—even when their lifetimes overlap:

```rust
pub struct WriteTx<'x> { /* private: only the writer thread builds one, after checking the lease */ }
pub struct ReadTx<'x>  { /* private: one snapshot */ }
pub trait Tx<'x>       { /* sealed: WriteTx and ReadTx; exposes read_athanor(&AthanorGrant<'x>) */ }

/// "In this transaction, this athanor may be entered." Carries the standing the transaction read.
pub struct AthanorGrant<'x> { athanor: AthanorId, standing: StandingRev, /* brand 'x */ }
/// "In this transaction, this person sits in this open shared thread."
pub struct SeatCheck<'x>    { thread: SharedThreadId, person: PersonId, standing: StandingRev, /* brand 'x */ }

/// "In this transaction, this one thing this person had begun in this shared thread may be ended." It is no seat.
pub struct EndingCap<'x, D> { end: &'static End<D>, thread: SharedThreadId, person: PersonId, thing: String, /* brand 'x */ }

/// "In this transaction, what is left of this one scope may be deleted." It opens nothing.
pub struct PurgeCap<'x>     { scope: ScopeId, /* brand 'x */ }

impl<'x> AthanorGrant<'x> { pub fn mint(_: &SecurityCap, tx: &impl Tx<'x>, /* … */) -> Self; }
impl<'x> SeatCheck<'x>    { pub fn mint(_: &SecurityCap, tx: &impl Tx<'x>, /* … */) -> Self; }
impl<'x, D: Domain> EndingCap<'x, D> {   // None unless `tx` finds the thing there, open and theirs
    pub fn due(_: &SecurityCap, tx: &WriteTx<'x>, end: &'static End<D>, whose: (SharedThreadId, PersonId), thing: &str) -> Result<Option<Self>, StoreError>;
    pub fn begun(/* the same, and the revision of the thread it must be older than */) -> Result<Option<Self>, StoreError>;
}
impl<'x> PurgeCap<'x>     { pub fn mint(_: &SecurityCap, tx: &WriteTx<'x>, scope: ScopeId) -> Self; }

impl<'x> WriteTx<'x> {
    pub fn athanor(&self, grant: &AthanorGrant<'x>) -> AthanorTx<'_, 'x>;
    pub fn shared(&self, seat: &SeatCheck<'x>) -> SharedTx<'_, 'x>;
    pub fn end<D: Domain>(&self, cap: EndingCap<'x, D>) -> Result<(), StoreError>;   // that thing, as its `end` statement says, and nothing else
    pub fn home<D: Domain>(&self) -> HomeTx<'_, 'x, D>;              // domain-owned `Home` tables (cursors, bridge offsets)
    pub fn security(&self, cap: &SecurityCap) -> SecurityTx<'_, 'x>;
    pub fn purge(&self, cap: &PurgeCap<'x>) -> PurgeTx<'_, 'x>;      // §4.4: deletes, and nothing else
    pub fn now(&self) -> WallTime;               // read once per transaction
    pub fn has_changed(&self) -> bool;                              // whether any row was changed so far
    pub fn before_commit(&self, name: &'static str, f: impl for<'y> FnOnce(&WriteTx<'y>) -> Result<(), StoreError> + 'static);
                                                                    // the last step of the transaction, once under a name (§4.2)
    pub fn after_commit(&self, f: impl FnOnce() + Send + 'static);   // writer-thread post-commit hook (discarded on rollback/timeout/panic)
    pub fn apart<T, E: From<StoreError>>(&self, work: impl FnOnce() -> Result<T, E>) -> Result<T, E>;   // a part that is undone alone where it fails
}
impl<'x> ReadTx<'x> {                            // the same doors, for reading
    pub fn athanor(&self, grant: &AthanorGrant<'x>) -> AthanorRead<'_, 'x>;
    pub fn shared(&self, seat: &SeatCheck<'x>) -> SharedRead<'_, 'x>;
    pub fn home<D: Domain>(&self) -> HomeRead<'_, 'x, D>;
    pub fn security(&self, cap: &SecurityCap) -> SecurityRead<'_, 'x>;
    pub fn now(&self) -> WallTime;               // read once per transaction
}
// `SecurityTx::reduces()` counts its transaction as one that takes authority away (§4.9): once, however often it is said.
// Outbox `Delivered<'x>` records are Arca-issued (private constructor, not Clone) and share the consumer transaction's invariant lifetime `'x` (`Consumer::react<'x>(&WriteTx<'x>, &Delivered<'x>)`) so consumer reactions cannot be spoofed or cached past commit. `ConsumerSpec { name, subscribes, cursors, parked, undone }` freezes each domain's consumer metadata.

/// Sealed: `AthanorTx`, `SharedTx` and their reading twins. Code that serves a person's own
/// thread and a shared one alike takes `&impl ScopedRead` or `&impl ScopedTx`.
pub trait ScopedRead {
    fn scope(&self) -> ScopeId;
    fn now(&self) -> WallTime;
    fn one<D: Domain, R: Record>(&self, q: &'static Query<D>, p: impl Params) -> Result<Option<R>, StoreError>;
    fn many<D: Domain, R: Record>(&self, q: &'static Query<D>, p: impl Params) -> Result<Vec<R>, StoreError>;
}
pub trait ScopedTx: ScopedRead {
    fn run<D: Domain>(&self, c: &'static Change<D>, p: impl Params) -> Result<Changed, StoreError>;
    fn emit(&self, event: OutboxRecord) -> Result<Seq, StoreError>;
    fn publish_blob(&self, staged: StagedBlob, held_by: HolderId, charge: Charge) -> Result<BlobRef, StoreError>;
    fn release_blob(&self, held_by: HolderId) -> Result<(), StoreError>;
}

/// Not a `ScopedRead` and not a `ScopedTx`. No statement of a domain's runs through it.
impl PurgeTx<'_, '_> {
    /// Deletes up to `limit` rows of this scope from every tenant table `D` declared, and their blob rows.
    pub fn rows<D: Domain>(&self, limit: u32) -> Result<Purged, StoreError>;     // More | Done
}
```

The lifetime brand and private constructors catch witness misuse before code compiles:

| Misuse | Caught by |
|---|---|
| Using a `SeatCheck` or `AthanorGrant` from one open transaction inside a concurrent transaction | Compile error |
| Returning a `SeatCheck` or `AthanorGrant` from its closure or caching it for a later transaction | Compile error |
| Constructing either witness without `SecurityCap` | Compile error |
| Reading or writing through an `EndingCap` | Compile error (it opens no transaction view; `WriteTx::end` takes it, once) |
| Reading or executing normal writes through a `PurgeCap` | Compile error (`PurgeTx` exposes only `rows`) |
| Minting a witness without reading seat or standing state first | Sanctum's own tests: Sanctum owns both minting paths, and each reads before minting ([sanctum.md](sanctum.md) §4.2) |

Elsewhere in these documents, `AthanorTx`, `SeatCheck`, and `PurgeCap` are written without their lifetime parameters.

**Two tenancy scopes, one key rule.** Every tenant row belongs either to a person's athanor or to a shared thread—never both—and its primary key starts with its owner column: `athanor_id` in an `Athanor` table, `shared_thread_id` in a `Shared` table, and `scope_id` in an `Either` table holding both prefixes (`ath_…` or `sth_…`). An `Either` table lets rows such as messages and cards share a single schema and query across personal and shared threads.

### 3.2 What a domain provides

Each domain crate declares its tables, embedded migrations, blob-holding columns, full-text indexes, and static SQL statements under a crate-private marker type:

```rust
// In crates/aqua. The marker is crate-private, so no other crate can name an Aqua statement.
pub(crate) enum AquaTables {}

arca::domain! {
    AquaTables, prefix = "aqua_", after = ["sanctum_", "compendium_", "opus_"];
    migrations = "migrations/";                 // embedded, ordered, checksummed
    tables {
        aqua_messages: Either,                  // rows of an athanor or of a shared thread
        aqua_notes: Athanor, /* … */            // rows of an athanor alone
        aqua_outbox_cursors: Home,
    }
    blobs { aqua_messages.body_blob }           // columns that keep a blob alive
    sources { aqua_notes (body) from source_scopes, /* … */ }     // words, and what they were written from
    sourceless { aqua_threads: "A person names their threads.", /* … */ }
}

arca::statements! { AquaTables;
    // A query names a tenant table only as `own_<table>`: that table's rows of this scope, and no others.
    MESSAGES_PAGE = query "SELECT m.seq, m.author, m.body FROM own_aqua_messages m
                           WHERE m.thread_id = :thread AND m.seq > :after ORDER BY m.seq LIMIT :limit";
    // A change has one of three shapes. Arca writes the owner's part.
    ADD_MESSAGE   = insert aqua_messages (thread_id, seq, author, body);
    EDIT_NOTE     = update aqua_notes set "body = :body, revision = revision + 1"
                                      where "note_id = :note AND revision = :seen";
    DROP_NOTE     = delete aqua_notes where "note_id = :note";
}

arca::statements! { OpusTables;
    // How something in a shared thread ends: whose it is, the first of them who began it, the state it leaves and
    // the one it ends in by itself, since which revision of the thread it is there and until when, and the blob it keeps.
    END_OFFER = end opus_file_offers by offer_id of (sender, recipient)
        from state "offered" to "ended" since thread_rev until expires_at
        letting go of snapshot held by holder;
}

// In crates/aqua-memory. Its own crate-private marker keeps Memory's tables and FTS index isolated from crates/aqua.
pub(crate) enum AquaMemoryTables {}

arca::domain! {
    AquaMemoryTables, prefix = "aqua_memory_", after = ["sanctum_", "opus_"];
    migrations = "migrations/";
    tables {
        aqua_memory_items: Either,
        aqua_memory_sources: Either,
        aqua_memory_forgotten: Either,
        aqua_memory_vectors: Either,
        aqua_memory_outbox_cursors: Home,
        aqua_memory_parked: Home,
    }
    search { aqua_memory_fts = fts5 over aqua_memory_items (text) }   // §4.3
}

arca::statements! { AquaMemoryTables;
    // A search goes through a full-text index. Arca writes the join, so only own rows come back.
    RECALL = search aqua_memory_fts for ":words" in "own_aqua_memory_items i" limit 50;
}
```

Valid table scopes are `Athanor`, `Shared`, `Either`, `Home`, and `Security`; enforcement details follow in §4.3.

**`Shared` tables and `:seat` binding.** `Shared` holds rows that exist specifically between participants—such as Opus's `opus_file_offers` keyed by `(shared_thread_id, offer)`, reached by either party through their own seat. Because not every row in a shared thread is visible to every participant, `SharedTx` and `SharedRead` automatically bind `:seat` to the `PersonId` from their `SeatCheck`. A query such as `:seat IN (sender, recipient)` restricts access to the active caller, and no caller can rebind `:seat`.

**How something ends is declared.** An `end` statement is the one way a row is ended for somebody who may not sit in its thread any more. Arca writes the lookup and the change from it, so an `EndingCap` is given only for a row the same transaction finds open: one that its beginner's time is up for (`due`), or one that either of its people had there before they left (`begun`). Ending it moves that one thing out of its open state, lets go of the blob it kept, and touches nothing else. Someone who does sit there ends their own by the same statement through `SharedTx::end`, and says as what.

### 3.3 Tables

Arca owns eight `STRICT` SQLite tables, none of which are readable by domain statements:

| Table | Contents |
|---|---|
| `leases` | Single row (`id = 1`): `activation`, `generation`, `fence`, `boot_id`, `expires_boot_ms`, `expires_wall_ms`, `release`. `fence` rises with every write of it, which in a home kept in object storage is every commit |
| `outbox` | `seq` (monotonic, never reused), `scope_id` (or `NULL` for home scope), `kind`, `source_id`, `source_revision`, `payload` (JSON), `at`; unique on `(kind, source_id, source_revision)` |
| `outbox_again` | `(consumer, seq)`: records that a consumer is owed though its cursor is past them, since whoever looks after the home had them tried again |
| `outbox_log` | What became of each record that a consumer gave up on: `consumer`, `seq`, `kind`, `scope_id`, `what` (`parked`, `retried`, `passed`, `dismissed`), `reason`, `at`. Nothing the record carries. Kept 30 days, and for as long as the record is parked |
| `blobs` | One row per **holder** of stored bytes: `(scope_id, digest, held_by)` primary key, `charged_to` (an athanor), `size`, `pieces` (the SHA-256 of each 128 KiB piece, in order), `state` (`staged`, `live`, `dropping`), `staged_by` (activation), `at`; underlying bytes are one object per `(scope_id, digest)` |
| `storage_reserve` | One row per filesystem root written by the home: `root`, `mark_bytes`, `reserve_bytes`, `held_bytes` (bytes promised to staged blobs) |
| `server_meta` | Home-level metadata: `home_id`, `created_at`, `authority_rev`, `restore_marker`, `last_restore_id`, `last_close` |
| `migrations` | `(domain, number)` primary key, `digest`, `release`, `at` |

Home-owned blobs use the nil scope. Blobs are never shared across scopes even when their digests match: cross-scope deduplication would reveal whether another tenant holds identical bytes. Placing a file, picture, or model in a shared thread copies its bytes into that thread's scope.

### 3.4 Events

Arca emits no domain events of its own; it stores and delivers outbox records emitted by every domain crate.

## 4. Core mechanics and invariants

### 4.1 The lease

Single-writer ownership of the home's SQLite file is enforced by a time-bounded lease and monotonic generation counter:

| Parameter | Value |
|---|---|
| Lease length | 15 s |
| Renewal interval | Every 5 s, on the reserved runtime, before every lane of the writer (§4.2) |
| Belief margin | 1 s: the holder stops trusting its local lease belief 1 s before the row's expiry |
| Clock for belief | `CLOCK_BOOTTIME`, read **before** issuing the write; advances across host suspend, unlike `Instant` |

Lease acquisition, renewal, clean release, and terminal loss follow a one-way failure transition:

```
           take: expired, or holder proven dead
  (none) ───────────────────────────────────────►  Held(generation g)
                                                     │  renew every 5 s: fence += 1
        ◄── release: clean close, row freed ─────────┤
                                                     │  renewal finds another activation,
                                                     ▼  or the deadline has passed
                                                   Lost ──► the process exits. It never renews again
```

- **Monotonic generation on every opening.** Every opening—including a clean restart—advances `generation` to `max(row.generation, floor) + 1`, where `floor` is the highest generation recorded outside the database: Teller's floor ([teller.md](teller.md) §4.2) and the rollback witness's (§4.9).
- **Fast dead-holder takeover.** A holder is proven dead when the claimant acquires the OS lock on `<home>/lock` and the lease row's `boot_id` matches the current kernel boot. In that case, takeover proceeds immediately without waiting for expiry. On another host, or without the OS lock, only expiry authorizes takeover.
- **In-transaction lease verification.** `WriteTx` begins `IMMEDIATE`, reads the lease row, verifies its activation and generation match, and checks that the lease has not reached the 1-second belief margin before expiry (`SECURITY.md` §14). Reads (`ReadTx`) and renewals stop at the same belief margin, anchored to the persisted lease expiry. Any mismatch or margin crossing rolls back and returns `NotOwner`. Because verification lives inside the transaction boundary, unverified writes cannot exist.
- **Belief is an optimization, never the guarantee.** Checking in-memory lease standing lets the Gate reject requests early, but only the SQLite transaction decides whether a write commits.
- **Outward generation stamping.** `generation` is stamped onto worker assignments and Teller jobs. Teller directly refuses stale generations, Locus refuses a stale opening's stream and ends what it ran once a later one says hello ([opus.md](opus.md) §4.11), and CYFR verifies `generation` and `activation` inside every transaction performing a host call's effect ([opus.md](opus.md) §4.2). `fence` is never stamped externally; it exists solely to prevent two concurrent writers of the lease row from interleaving.

### 4.2 The writer

One dedicated OS thread owns the sole SQLite write connection and executes closures queued by callers:

1. **The lease comes first.** Its renewal waits in a slot of its own, which the writer takes before anything else. What the shipping thread asks of a home kept in object storage (§4.10) has the next slot, before every lane. Each asks for one thing at a time, so at most one waits in each, and no number of queued changes delays them.
2. **Strict lane priority.** Queues drain strictly in order: `Control`, then `Normal` with `Room` among it, then `Audit`. `Audit` has a bounded queue; when full, the record is refused and its owner decides what becomes of it. Sanctum refuses the operation, or counts what it was a record of. It records what takes authority away in `Control`, with the change itself, so a full `Audit` lane holds none of that up ([sanctum.md](sanctum.md) §4.1).
3. **Synchronous closures.** Every write closure is `FnOnce` and synchronous. Because it cannot `.await`, it cannot be canceled mid-transaction, hold a lock across an async point, or perform network I/O.
4. **Bounded deadlines.** A transaction has two times. Each statement has 250 ms from when it begins, or the higher budget a call declared (2 s at most): SQLite's progress handler stops one that still runs then, and looks once in 1,000 steps of a statement, counted over all its runs. The transaction has 2 s from when it begins, whatever was declared: no statement's time goes past that, one that is not at its end by then begins no further statement, and the writer checks the total elapsed time, the closure's own Rust execution included, before committing. A transaction that was stopped either way is rolled back, its post-commit signals are suppressed, and it returns `Timeout` regardless of whether the closure returned `Ok` or `Err`. One that comes to its end within the 2 s is committed as one of a few milliseconds is, though its many short statements took longer than a quarter second together: a home does for the first time what it does faster ever after, a slow one is slow at every statement, and undoing finished work gives the writer back none of the time it took. What it read is still so as it commits, late or not: whether the home is this opening's is asked there, by the lease the transaction began under and by the claim (§4.1). The home's log says each transaction that took longer than a statement has, its commit or its undoing included, once and after that: what it was, how long it took of that time, the last statement of its own that it began, and what came of it (`arca: a write (Write, Normal) took 312 ms of 250 ms, at aqua_ADD_TURN: written`), with nothing of a row in it; also of one that lost the home meanwhile, and of one that panicked. A thread of the log's own writes the line, so a log that nobody reads, or that cannot be written, changes no answer and holds up nobody: 64 lines wait at most, and one that finds no room is lost. A lease renewal therefore waits for at most the closure that is running, 2 s as for the longest budget there is (and for the shipping thread's while it waits for the storage), and for that one's commit: safely inside the 5 s renewal period of a 15 s lease that its holder takes for lost 1 s before it ends, unless the disk holds the commit. A commit is the disk's and has no time of Arca's: a home whose commit outlasts its lease gives itself up (§4.1).
5. **Drop-safe callers.** Awaiting a write only awaits its result; dropping the caller's future never cancels the queued closure.
6. **Post-commit signals and hooks.** In-memory signals and lightweight `WriteTx::after_commit` hooks (such as Sanctum's session and right-revocation token cancellations) fire on the writer thread strictly after SQLite commits, before the next write and before answering the caller—even if the caller's future was dropped—and are discarded on refusal, rollback, timeout, panic, or commit failure. Closures never publish signals or cancellations directly.

**The last step.** `WriteTx::before_commit` runs a closure once everything else of the transaction is done and before it commits. What it writes commits with the rest or not at all, and where it fails nothing does. It runs once under a name, however often it is asked for, and `WriteTx::has_changed` tells it whether any row was changed by then.

**A part by itself.** `WriteTx::apart` does its closure within a savepoint. Where that fails, its rows, records, signals, hooks, claims on blobs and its place in the authority mark are undone, `has_changed` says nothing of it, and everything before it stays to be committed; one may be done inside another. That goes for a part that is refused for the storage quota too. It saves nothing of a transaction that SQLite has ended or whose time is up, and answers with that.

**Pragmas and checkpointing.** Arca sets and verifies six pragmas on open: `journal_mode=WAL`, `synchronous=FULL`, `foreign_keys=ON`, `trusted_schema=OFF`, `secure_delete=ON`, and `temp_store=MEMORY`, and disables SQLite's automatic checkpointing (`wal_autocheckpoint=0`). Arca queues explicit WAL checkpoints in the `Normal` lane (behind `Control` renewals) at a single point (`Engine::fold`), which for a home kept in object storage waits until everything in the journal is acknowledged there (§4.10).

**Readers.** A small pool of read-only connections serves `ReadTx` snapshots. Any read observing a lost lease returns `NotOwner`: a home that no longer owns its database file refuses to serve from it.

### 4.3 Statement ownership and scope

Three mechanisms guarantee at compile time and startup—rather than through manual review—that every domain touches only its own tables within one tenant scope:

**Crate-private statement ownership.** `Query<D>` and `Change<D>` carry the domain's crate-private marker type `D`, so no crate can execute another domain's statements.

**Scoped read views and authorizer.** For each tenant table, Arca creates a temporary view `own_<table>` on every connection containing only rows belonging to the active transaction's scope. Every query prepares under SQLite's authorizer, which identifies the exact view accessed and enforces four rules:

- Tenant tables may be read **only through `own_<table>`**.
- Lower-layer domain tables may be read only via their declared *exported key* columns, through their views.
- `Home` tables are readable only by their owning domain; `Security` tables are accessible only through `SecurityTx` / `SecurityRead`.
- `ATTACH`, `PRAGMA`, DDL statements, and unregistered SQL functions are unconditionally denied.

This covers joins, subqueries, `UNION`s, `WITH` clauses, and bare `count(*)` uniformly: any query naming the underlying table directly fails to prepare. Because SQLite's authorizer does not report columns matched by `USING` or `NATURAL` joins and a CTE (`WITH own_<table> AS (...)`) can shadow a scoped view name, Arca additionally enforces a statement-name rule rejecting `NATURAL`/`USING` joins against tenant tables and forbidding CTE names that collide with `own_<table>` views (each defense tested independently). Because the view is a simple equality predicate, SQLite folds it into the query plan and uses the owner-prefixed primary key.

**Composed write statements.** Domains never write raw `INSERT`, `UPDATE`, or `DELETE` SQL; they supply table, columns, and conditions, and Arca generates the full statement:

| Shape | Clause added by Arca |
|---|---|
| `insert` | Prepends the owner column and bound scope value; listing the owner column manually is refused |
| `update` | Wraps the predicate as `owner = scope AND (…)` and forbids updating the owner column |
| `delete` | Wraps the predicate as `owner = scope AND (…)` |

Because predicates and value expressions can contain subqueries, Arca prepares each fragment independently as a read query over `own_<table>` under the authorizer rules before composing the final statement.

**Scoped full-text search.** Indexes declared with `search { … }` (§3.2) are maintained atomically by Arca in the same transaction as table writes, ensuring row purges also purge index entries. Index tables and FTS5 shadow tables are private to Arca and blocked from direct queries because FTS5 spans all tenants and ranks globally. A `search` statement specifies the index, search terms, and a query over `own_<table>`; Arca joins them so only rows belonging to the active scope return, and the global ranking score is used solely for ordering—never returned to callers.

**Startup and test verification.** Every statement prepares both when the home opens and in sub-second domain unit tests via `arca::testkit::check::<D>()`. Any violation blocks opening and names the offending statement. The same check rejects:

- Any tenant table whose primary key does not start with its owner column, or whose foreign key into another tenant table omits the owner column.
- Any foreign key pointing upward across layers, or any `CASCADE` crossing domain boundaries.
- Any table missing its domain prefix or `STRICT`.

`testkit::check::<D>()` then executes every query against a seeded database containing two athanors and two shared threads with otherwise identical rows, failing if any query leaks a row across scopes. This catches bugs in Arca's view definitions as well as domain SQL.

**What Arca does not prove.** Scope enforcement does not verify that the caller is authorized to enter a given athanor; Sanctum re-verifies authorization inside the same transaction ([sanctum.md](sanctum.md) §4.2).

### 4.4 The outbox and the signals

Cross-domain notifications use one of two mechanisms based on a single rule: **would system state break if the process crashed before the other component heard?**

| Property | Outbox record | Signal |
|---|---|---|
| Purpose | A durable reaction that must happen | Notifying a reader to re-query |
| Representation | Database row committed atomically with its cause | In-memory counter: this head advanced |
| Crash behavior | Never lost | Always lost, safely: the reader queries current rows when it reconnects |
| Consumer requirement | Named consumer with its own durable cursor | None |

**Closed build-time registry.** A record kind with no registered consumer fails to build, and a consumer subscribing to an unemitted kind fails to build. `cyfrd` validates both sides from each domain's `ConsumerSpec`.

**Durable outbox records.** The table below is the complete catalog of all 19 durable outbox record kinds. Each domain spec describes its internal handler; this table pins who must react:

| Kind | Committed when | Consumers and required actions |
|---|---|---|
| `sanctum.athanor.made` | A person is admitted | `compendium.fill` stores and activates the seed entries, but what its person removed by the time it is heard of · `aqua.fill` seeds the soul and the rules · `opus.usage` writes down whose athanor it is, if that is there still, so its work is counted |
| `sanctum.athanor.follow` | Startup detects a newer shipped release for an existing live athanor | `compendium.fill` advances release-following seed entries (exiting `78` if a shipped version's bytes/WIT mutated in place) · `aqua.fill` updates an unmodified soul and rules |
| `sanctum.athanor.purging` | Erasure of an archived athanor begins | `compendium.purge`, `opus.purge`, `canvas.purge`, `aqua.purge`, and `aqua.memory.purge` each delete all of their rows in that scope using a `PurgeCap` · `sanctum.purge` waits until all five pass the record, then deletes its own rows and the athanor last |
| `sanctum.shared_thread.purging` | Erasure of a shared thread with no remaining members begins | `opus.purge`, `canvas.purge`, `aqua.purge`, and `aqua.memory.purge` do the same for that shared thread, where Compendium keeps nothing · `sanctum.purge` waits until all four pass the record, then deletes its own rows and the thread last |
| `sanctum.standing.changed` | A person's home standing or delegated standing is suspended, re-enabled, or revoked | `opus.standing` stops the runs and sessions that had begun by it, and arms again the schedule or feed of one given back · `opus.trigger` deletes the schedule, webhook, or feed of a standing revoked for good · `aqua.standing` stops the turns that had begun by it · `aqua.next` begins what waited behind one |
| `sanctum.seat.changed` | A seat in a shared thread is granted or removed | `aqua.seat` ends the turns that person had begun beside the thread · `opus.offer` closes open file offers between people who no longer share a thread |
| `sanctum.person.resumed` | The account of a person who was paused is read again | `aqua.next` begins and takes up what waited of theirs |
| `sanctum.card.settled` | A card is settled, expires, or is withdrawn | `opus.card` resumes or ends the waiting attempt · `aqua.card` resumes the waiting turn, or starts one for a left card |
| `compendium.entry.activated` | Another entry version becomes active | `sanctum.entry` withdraws what the version before waits for |
| `compendium.entry.deactivated` | An entry is switched off and keeps its versions | `opus.entry` suspends schedules, webhooks, and feeds running it |
| `compendium.entry.removed` | An entry is removed from an athanor | `opus.entry` suspends schedules, webhooks, and feeds running it |
| `compendium.build.ended` | A build order terminates | `aqua.work` delivers the outcome to the waiting turn |
| `opus.run.ended` | A run settles | `sanctum.run` withdraws its open cards and drops unreferenced envelope revisions · `aqua.work` delivers the outcome to the waiting turn · `aqua.memory` captures it · `aqua.memory.publish` publishes it |
| `opus.session.ended` | A program session ends | `sanctum.run` cleans up as above |
| `opus.schedule.fired` | A schedule bound to a thread fires (a schedule bound to a reagent starts its run directly and emits nothing) | `aqua.wake` posts the note and starts the turn |
| `opus.webhook.received` | A webhook bound to a thread receives a delivery | `aqua.wake` posts the note and starts the turn |
| `canvas.acted` | On an own thread's canvas, a person presses a button, sends a form, or moves a slider or toggle that tells (an act on a shared canvas emits no record) | `aqua.wake` takes what was done, posts it as a home note, and starts the turn |
| `aqua.message.posted` | A message commits | `aqua.memory` captures it · `aqua.memory.publish` publishes it |
| `aqua.turn.ended` | A turn reaches a terminal state | `sanctum.run` withdraws its open cards · `aqua.next` begins the turn its thread holds next · `aqua.memory` captures it · `aqua.memory.publish` publishes it |
| `sanctum.authority.reduced` | A commit removes or narrows authority | `sanctum.witness` tells the home's witness how far the home has come, and passes the record once the witness has it (§4.9) |

**Build-time outbox completeness.** `cyfrd` enforces the complete closed outbox graph at build time against every domain's `ConsumerSpec`: every emitted record kind must have its registered consumers, and every consumer subscription must match an emitted kind. Any unconsumed record or unemitted subscription fails the build.

**In-memory signals.** Streams, UI pages, and chat bridges watch 14 dedicated head counters—`sanctum.athanor.changed`, `sanctum.session.changed`, `sanctum.shared_thread.changed`, `sanctum.share.changed`, `sanctum.vault.changed`, `sanctum.card.raised`, `compendium.entry.published`, `opus.run.started`, `opus.run.events`, `opus.offer.changed`, `opus.schedule.changed`, `canvas.changed`, `aqua.card.changed`, and `aqua.thread.listed`—plus the head counter for every outbox record kind listed above. `Head::within(scope)` is the same signal for one scope alone: it is raised by itself, beside the other or in its place, and wakes nobody who watches another scope. `Store::watch` watches any number of heads, of a scope or of none, by one counter. Taking a head up, letting it go, and raising it are done under one lock, so a watch misses nothing that rises after it began, and a head is held for as long as somebody watches it and no longer.

**Synchronous same-transaction effects.** Effects that must occur atomically with their cause execute directly in the same transaction via a call to the lower-layer owner rather than through the outbox or signals: removing an entry ends its shares, and ending a turn stops its runs.

**Emissary offsets.** Emissary owns rows (chat-platform offsets keyed by a channel standing, holding no content) and consumes no outbox records; it deletes stale offset rows whenever it observes that their standing is gone.

**Delivery and purge rules:**

- **Atomic emission.** `emit` writes inside the caller's transaction so the record commits atomically with its cause. Outbox rows are immutable once written, and payloads carry IDs and revisions—never user content.
- **A record is heard late.** What it tells of may have changed again by then, so a consumer acts on what was so when the record was made, and never on newer rows in its place. A row that has to be told from what came later keeps `ScopedTx::last_record`, the place of the home's last record as it began: a record of a later place says what happened since. So a right that was lost and given back ends what had begun before the loss alone. What waits to be done by a standing keeps the revision it acted by (`sanctum::Standings::acting`) and is done by no other. What an older release left names no revision: it is of the right as that stands once its consumer has heard all there is of it, which `WriteTx::last_told` says of that right alone (what it gave up on, or is to be handed again, it has not heard), so an update stops nothing whose right was never lost. No clock decides any of this. Content a reaction needs is kept in its owner's row, which the consumer takes in the transaction that passes the record.
- **Consumer-owned cursors.** Each consumer stores its cursor in its own table and commits both its reaction and cursor advance in one transaction, giving each consumer effectively-once database semantics even under retries. External side effects commit their intent with the cursor and execute afterward.
- **Ordered retry and parking.** Consumers process records strictly in `seq` order and retry failures with backoff. After 10 consecutive failures, the consumer moves the record into its own `parked` table and advances its cursor, so one poisoned record does not stall the queue. The home logs it once, for each consumer with how many, since when, why, what that leaves undone, and the whole command that lists them, and once more for what still stands as it opens. `cyfrd admin dump` lists them ([cyfr-host.md](cyfr-host.md) §3.1). As a home opens, it lets go by itself of what a consumer gave up on, or was to be handed again, that this release does not have or that does not hear that kind any more (`Store::dismiss_unheard`): nobody could do anything about it. The log says so once. What is left undone is a sentence each `ConsumerSpec` declares (`undone`). Why is a name that the home's code has as a constant (`Reason::declared`), and `unnamed` for any other: a name that was read from somewhere could be somebody's own words.
- **A parked record is seen to by whoever looks after the machine, and by nobody else.** `Store::retry` hands it again to every consumer that gave up on it, before whatever each has not passed yet, with ten tries as before. The consumer hears it after records that came later, which is as late as any record is heard, and what came since stays as it is. `Store::dismiss` lets go of it for all of them: what they had to do is not done and will not be. It is refused while another consumer still has the record, since one that waits for the others would take them to be through with it. It is refused for good where something is being erased by the record (`RecordKind::erasing`, the two `…purging` kinds): its scope would stay half erased, open to nobody and erased by nothing, so such a record can only be tried again. A scope that is erased takes along what was given up on there and what was to be tried again (`WriteTx::forgets_parked`, in the commit that deletes the scope's own row), and a consumer writes nothing down of a scope that is gone by the time it hears of it. Both commit in the `Control` lane, as what is tried again may be what gives a full disk its room back, and both are written to `outbox_log` in the same commit, as is what comes of a retry. That is the audit of what an operator did here: a decision of the Gate is a person's, and an operator is none of the home's people.
- **Blind, seatless purges.** Because purges run after the last member has left, no caller seat exists and purge consumers must not inspect deleted data. Inside each purge transaction, Sanctum verifies the scope's state is `purging` and mints a `PurgeCap` ([sanctum.md](sanctum.md) §4.2). Through `PurgeTx::rows`, Arca deletes rows from every tenant table declared by the domain in foreign-key-safe order. The domain supplies no predicate, reads no data, and receives only `More` or `Done`. Purges run in bounded transaction batches and advance the cursor on the final batch; external artifacts (such as a user's disk in Locus) are deleted using the scope ID carried in the record.
- **Purge barrier.** `sanctum.purge` treats a consumer as finished only when its cursor has passed the purge record and the record is neither parked nor owed again. Where one gave up on it, `sanctum.purge` gives up too; a retry has both go on.
- **Retention and pruning.** Arca prunes a record once every consumer for its kind has passed it and its age exceeds the 7-day retention window. Parked records are kept until they are seen to, and those tried again until they are passed. An owner that deletes what a record names asks `WriteTx::is_owed` first.
- **Cursor-based catch-up.** Consumers starting, reconnecting, or lagging simply resume from their stored cursor without a separate replay protocol.

### 4.5 Blobs

**Stored bytes and holder claims are modeled separately.** Bytes live as one immutable object per `(scope, digest)`, while each `blobs` row represents one holder's claim (`held_by`: message, file, offer, canvas asset, or entry version) and billing account (`charged_to`):

```
 stage ──► staged ──publish (in the holder's transaction)──► live ──release──► dropping ──► row gone
              └── the opening that staged it has ended ──────────────────────────┘
                                             the object goes when its last row does
```

- **Atomic content-addressed writes.** Bytes are hashed while streaming to a temporary file, fsynced, and renamed to `blobs/<scope>/<digest>`. If the object already exists in that scope, the bytes are not rewritten, while the new holder still receives its own `blobs` row.
- **Reading by piece.** `stage` hashes each piece of 131,072 bytes as it hashes the whole, and `blobs` keeps that list beside the digest. `Blobs::piece` reads one piece from disk, holds it to its own hash, and returns it; the last piece is what is left. Nothing else is read or hashed, so a 20 MB model read to the end is 153 pieces and 20 MB of reading. A piece whose bytes changed on disk is `Corrupt`, a blob nobody holds any more is `NotFound`, and an index past the last piece is `InvalidArgument`. Neither `piece` nor `read` decides anything about people: whoever opened the row that names the blob held the right to it.
- **Independent billing per holder.** Two participants offering identical files in a shared thread create two holder rows—`(thread, digest, offer A)` charged to the first member and `(thread, digest, offer B)` charged to the second. Settling offer A releases only A's row and charge while leaving B's offer intact; the underlying object is deleted only when the final holder row is released.
- **Transactional lifecycle.** `publish_blob` transitions a holder row to `live` inside the transaction storing the domain reference, and `release_blob` drops it inside the transaction removing that reference.
- **Schema-driven garbage collection.** The collector deletes objects with no remaining `blobs` rows and rows whose declaring domain column no longer references them, deriving holder columns strictly from `domain!` declarations.
- **Up-front space reservation.** `stage` reserves bytes in `storage_reserve.held_bytes` first so two concurrent large uploads cannot both pass space checks for space that fits only one.
- **Object storage.** Blobs are read from local disk alone. For a home that is kept in object storage as well, `stage` also stores the bytes there before it answers (§4.10).
- **Scope vs. payer.** The scope governs who can read the bytes; the payer (`charged_to`) is the owning athanor for personal scopes, or the contributing member's athanor for shared threads. An offered file snapshot lives in the shared thread's scope and charges the sender; the accepted copy lives in the recipient's athanor and charges the recipient.
- **Quota accounting.** The writer reads the payer's ceiling from Sanctum's quota policy in the transaction that charges the bytes. The displayed total and the quota each sum declared row bytes, live blob charges, and held stagings. An abandoned staging stops counting in both as soon as its last holder drops it. The writer also counts outstanding blob reservations when admitting growth. Callers that temporarily hold two copies reserve both upfront and receive a single `Charge` token so the second write can spend what it reserved. An absent ceiling means unlimited. A zero ceiling refuses new blob reservations and ordinary charged row writes.

**What words were written from.** A turn or a run may write anything it had read, so what it writes is kept with that ([SECURITY.md](../SECURITY.md) §7). A domain therefore declares each of its tenants' tables in one of two places. `sources { table (words, …) from column }` names the columns that hold what somebody wrote or named, and the one that says from what; a table whose words may be written from different things, as what a file says and what it is called, names each with its own. `sourceless { table: "why" }` says why a table has none: a person alone writes it, it holds numbers, or its words are another row's to answer for. `testkit::check` fails for a table that is in neither, for a list of words or a reason that is empty, for a column that is a word itself or whose type holds no sources, and for a statement that writes some of those words and is not given their sources with them: an update that leaves that column as it was, or puts what is always the same there, gives none. It reads each statement as the planner does. It cannot tell two things: a new column of words in a table that is declared already, which whoever adds one names there, and whether what a statement is given is all that the words are from, which the tests of each place hold.

**Bytes in rows.** A domain declares `row_bytes { table.stored_bytes }` for an athanor table. The column declares `INTEGER NOT NULL CHECK (stored_bytes >= 0)` and holds the number of bytes charged for that row. The statement that stores the data also supplies its byte count. The charge belongs to the row's athanor. Deletes, cascades, and purges release the charge in the transaction that removes the row.

- For an insert or update, obtain `blobs.allowance(payer).await` before the write transaction, then call `rows.run_charged(change, params, RowQuota::Within(&allowance))`. The writer checks any increase against the same ceiling as blobs, using the settings as this transaction sees them. It sums the payer's bytes once for the batch and adjusts that temporary total as rows and blobs change. A write over the quota rolls back the transaction with `storage_quota_reached`.
- For a write that ends work or takes authority away, call `rows.run_charged(change, params, RowQuota::Ending)` on the Control lane. The bytes count even when the payer exceeds the allowance.
- A second column, `row_bytes { table.stored_bytes yields yields_bytes }`, says how many of a row's bytes give way as their payer needs the room. They count in the displayed total, and take no room from what is charged for. The domain that declared them deletes as many as `StorageAllowance::past` says its payer stores over the ceiling.

### 4.6 The storage reserve

Arca maintains a preallocated reserve file on each filesystem root so authority reductions can still commit even when disk space is exhausted:

| State | Entry condition | Gate admits |
|---|---|---|
| `Ok` | Every root has at least `mark_bytes` free and the reserve file is intact | All operations |
| `Depleted` | Any root drops below `mark_bytes`, a statfs reading fails, or the reserve file is missing | Reads, operations that only reduce authority, and those that give room back (`gives_room`) while more than `Marks::kept` is free |

- **Trip before release.** The depletion latch flips to `Depleted` before the reserve file is deleted so the reclaimed disk space is available strictly for revocation commits and their WAL growth.
- **Hysteresis against flapping.** Returning to `Ok` requires `mark_bytes` **plus** the reserve size so reclaimed space never falsely looks like healthy headroom.
- **In-memory latch.** The latch is computed at startup and refreshed every 5 s in memory. `storage_reserve` stores thresholds and staged byte promises, never the latch itself, because the exact moment the latch flips is when database writes may begin failing.
- **Exempt operations.** Lease renewals and whatever is written in the `Control` lane (revocations, shutdown writes, and declared restore transitions, which only reduce authority, what an operator does about a parked record, §4.4, and how far a bot's queue was read, without which a no from a chat would come again) bypass the depletion latch. `Normal` and `Audit` do not. What is written in the `Room` lane deletes what its person keeps and takes no authority away. It waits among what is `Normal`, and is done while the latch is turned as long as more is free than half of the reserve (`Marks::kept`, 32 MiB) and the most one write takes after a look at the disk (`Marks::write`, 16 MiB). It looks as it begins, every hundred steps of a statement, and before it commits; what would go past that is stopped and undone. So what is kept for taking authority away is never touched: what is deleted is written to the journal first, and a file may give its bytes back only when it is collected. Each transaction asks as it begins and again before it commits, so what waited while the disk filled up is not written.
- **Card settlement rules.** `system.settle` is judged by verdict and card: *deny* and *cancel* are always admitted, *allow* is rejected while depleted, and a confirmation signature is admitted only if the underlying operation itself has `reduces_authority: true`.
- **No false revocations.** If a revocation still fails to commit despite the reserve, CYFR returns an error; it never reports a right as revoked unless the revocation committed durably.

### 4.7 Migrations

Schema evolution is strictly forward-only and verified by digest at every opening:

- Each domain embeds ordered `migrations/NNNN_name.sql` files at build time. Arca applies pending migrations after acquiring the lease and before opening the Gate, domain by domain in layer order, committing each migration atomically with its `migrations` row.
- Any recorded migration whose digest mismatches the current release refuses startup, as does any recorded migration number unknown to this release (preventing an older binary from opening a newer database).
- Migrations never roll backward; recovering from a faulty release restores the pre-update snapshot taken by `cyfr update`.
- Migrations contain SQL only. Any schema change requiring decryption, network calls, or runtime exceeding its declared budget indicates a flawed design.
- Shipped migrations are immutable. Each release archives the digest of every one and the database they make, and `update-proof` holds the tree to the last release's (`tests/update-proof/archived.sh`).

### 4.8 Opening

`Store::open` executes a fixed startup sequence so rollback detection runs before any write touches the database:

```
 open the file, take the OS lock → read the row → behind the floor, no marker: refuse, nothing written
   → take the lease, raise the generation (commit) → run migrations
   → integrity check of Arca's own tables → derive the reserve latch → Opening
```

`Store::open` receives the floor—the greatest `generation` and the greatest `authority_rev` that Teller and the witness know of—and returns `FileStanding` (`Fresh`, `Continued`, or `RestoreDeclared` when a restore marker is present). For `RestoreDeclared`, `cyfrd` executes Sanctum's restore transition before the Gate opens ([cyfr-host.md](cyfr-host.md) §4.2). A file that trails the floor in **either** number, with no restore marker, returns `OpenError::RolledBack` **before writing anything**, because acquiring the lease would advance the generation past the floor and hide the rollback on the next attempt. Arca detects and reports rollback; it never alters anyone's rights itself.

**Rollback detection coverage.** The generation changes only at startup. `authority_rev` adds coverage within one opening, for every reduction the witness (§4.9) has acknowledged. *Hosted* is a home that is told of a `witness`:

| Restored state (without a declared restore) | Hosted | Self-hosted |
|---|---|---|
| Database alone, from before the last opening | Refused | Refused |
| Database alone, from earlier in the same opening, before an **acknowledged** reduction | Refused | Refused |
| Database alone, from earlier in the same opening, before an **unacknowledged** reduction | **Not seen**: the record of it rolls back too | **Not seen** |
| Database and Teller's folder, from before the last opening | Refused: the witness records every opening's generation | **Not seen** |
| Database and Teller's folder, from the same opening, before an acknowledged reduction | Refused | **Not seen** |
| Anything, when no authority was reduced since and no new opening occurred | Not seen (and nothing is revived) | Not seen (and nothing is revived) |
| Everything, including the witness | Not seen | Not seen |

A *reduction* is any commit that takes authority away. `crates/cyfrd/tests/unit/rollback.rs` opens a home for every row of this table—including the **Not seen** rows—with a hosting witness and with `cyfr-teller` itself, so later changes never assume guarantees that do not exist.

### 4.9 The witness

The rollback witness stores two monotonically non-decreasing numbers per home (`prima::Mark`): the highest opening **generation** and the highest acknowledged **`authority_rev`**, a `server_meta` counter raised once in every commit that takes authority away.

- **Every opening.** Before acquiring the lease, the home reads both numbers and refuses startup without writing if the file trails either value. Otherwise it takes the lease at `max(own, floor, witness) + 1`, reports `(generation, authority_rev)`, and waits for acknowledgment **before the Gate opens**, ensuring the witness tracks every opening independently of reductions.
- **Every reduction.** `SecurityTx::reduces` raises `authority_rev` inside the commit that takes something away, and Sanctum emits `sanctum.authority.reduced` with it ([sanctum.md](sanctum.md) §4.15). `sanctum.witness` tells the witness how far the home is by now, which the witness stores durably as the greater of each value before it acknowledges; the consumer passes a record only once the witness has it. One acknowledgment passes every record that was owed by then.
- **Acknowledgment boundary.** Between a reduction's local commit and the witness's acknowledgment (normally milliseconds), the reduction is active locally but not yet protected against rollback.
- **Crash recovery of pending reductions.** If the home crashes before acknowledgment, the file's `authority_rev` exceeds the witness's stored value. This is not a rollback: the next opening reports the higher `authority_rev` and waits for acknowledgment before opening the Gate, and `sanctum.witness` then passes the covered records without asking again.
- **Declared restores.** A declared restore advances both counters past all prior values: the lease takes `max(own, floor, witness) + 1` for `generation`, and the restore transaction sets `authority_rev` to `max(own, witness) + 1`. Startup reports both and waits for acknowledgment so the restored database is accepted going forward while any older snapshot is refused.
- **A home that is had aside** (`Store::open_aside`) counts no reduction, as it raises no generation by itself: a number that rose there could hide that the file is old.
- **User visibility and availability.** A revocation is *done* at local commit and *protected against rollback* upon witness acknowledgment. If the witness becomes unreachable while the home is running, no revocation waits for it. The home raises a home notice for as long as it is so (`Sanctum::notices`): `cyfrd` logs its beginning and its end, and `cyfrd admin dump` says since when (`unwitnessed_since`). A home that owes its witness something does not rest. If the witness is unreachable during startup, opening waits up to 10 s, together with all it asks of Teller, and then exits `75`.

The witness depends on how the home is described:

| Description | Witness |
|---|---|
| With `witness` | Whoever hosts the home, over `run/witness.sock`; `witness_wire.json` pins the wire. `cyfr-hostd` keeps both numbers in its own database, describes every home so, and has them go ahead of a home to another node ([enterprise.md](enterprise.md) §4.8) |
| Without | Teller's folder via `hello`. There is no off-host store to detect both folders being restored simultaneously, and the table above states that limit explicitly |

### 4.10 The claim and the log

A home may be kept in its hosting group's object storage as well as on its own disk, so that another node can have it. Two copies of a SQLite file share no lease row, so the local lease alone cannot stop two nodes from opening the same home. What stops them is one record in the storage both can reach.

**The home holds no key to the storage.** Whoever starts the home relays to it over `run/replica.sock` ([enterprise.md](enterprise.md) §4.8), and `replica_wire.json` pins that wire. Every key a home can name is its own.

**The claim** is the record at the key `claim`, in canonical JSON:

```
 { home, write, generation, owner, open, retired, offered_to?, standby?,
   fresh?,                                                  there was nothing of the home yet
   at?:   { seq, chain, bytes, generation, fence },          how much of the log is there
   base?: { seq, chain, bytes, pieces, made_at },            the copy that the log goes on from
   runs:  [ { generation, from, to } ] }                     which opening wrote each segment since
```

It is the only fence. S3 conditions apply to one key, so no claim can keep a stale node from writing other keys; instead, a segment or a copy belongs to the home only once this record names it. What a node that lost the home still writes is named by nothing and is swept.

- **It has one form.** A reader writes what it read again and takes it only if the bytes are the same, so the home and `cyfr-hostd` never read one record as two. Anything else at the key is no claim, and the home does not open by it.
- **It fits its readers.** The home and `cyfr-hostd` read and write claims of at most 64 KiB. Above 32 KiB an opening claims the home and takes a private SQLite snapshot, including its committed journal, before it opens the writer. The snapshot replaces the log through the claim's current segment. If storage does not answer, the opening exits with `Unreached` (`75`) and the supervisor tries again. A copy that needs operator action, such as a missing live blob, exits with `ClaimTooLarge` (`78`). A full disk reports the space required. A failed copy keeps the claim's runs for the next try. This applies to an opening on the owner, to a handover, and to a takeover.
- **Every change is one conditional write** in the place of the version its writer read (`If-Match`, or `If-None-Match: *` for the first). `write` is random each time, so no version ever comes back.
- **A write nobody heard of is never settled by reading alone,** since it may still land later. It is written again in the place of the same version, and only one of them can be there. If an earlier one is found to have landed, the claim counts from when *that* write began.

| Right | Node | What it needs |
|---|---|---|
| Owns | `owner` | `offered_to` is unset, and the home is not `retired` |
| Offered | `offered_to` | Nothing more: the owner handed it over, and cannot open it again. `cyfr-hostd` writes it for a home that has closed ([enterprise.md](enterprise.md) §4.8) |
| Takes over | `standby` | It was told that this very version of the claim has stood unchanged for longer than an owner goes on without writing it. A copy that is being made does not matter: the one before stays whole until the record names the next. `cyfr-hostd` watches the claim and says so (`replica.takeover`), and names the `standby` that each opening writes ([enterprise.md](enterprise.md) §4.8) |

Any other node opens nothing, writes nothing, and exits `76`. An opening takes `max(file, floor, claim) + 1` as its generation, where the floor is the greater of Teller's and the witness's (§4.9).

**Opening a home that is kept there.** `Store::open` and `Store::open_aside` do this under the OS lock, before the file changes:

1. Read the claim. If it cannot be read in 10 s, exit `75`; it is never taken for won.
2. Where this node has no `home.db`, or has the home by *offered* or *takes over*, fetch the copy and the log up to `at`, hold every piece to its digest and the log to its chain, fetch every live blob, and rename the file into place. A fetch that was cut short goes on where it was. A claim below the floor is refused before anything is fetched, and a fetched file that is, before a blob is written, a journal is removed or the file is renamed: whatever is here stays as it is, and nothing is put where nothing was.
3. Refuse, with nothing written, a claim or a file below Teller's floor, a file behind `at`, and whoever has the home aside while a restore of it is declared, which is looked for on this disk before the claim is even read. A node that has the home by *offered* or *takes over* is refused in the same way (`RestoreDeclared`) before anything is fetched: what was restored here is not written over by what another node hands on. A declared restore lifts the first two for the opening that serves it. A file that is exactly at `at` may be of an earlier generation than the floor: the opening that was served last may have had nothing acknowledged, and any node would have the same from the storage. It may not have a lower `authority_rev`: what was taken away and told of is given back to nobody for having been lost.
4. Write the claim with the new generation. For a long claim, finish the snapshot and name it in the claim before taking the lease. Take the lease at exactly the claim's generation, whatever lease a dead holder left in the file. If the claim changed since it was read, start again from step 1. The change may be this node's own last write, sent by an opening that was killed and landed late.

**A home with no file is new only where its claim says so.** `fresh` is set by the claim of an opening that found no file and no claim, and is gone once anything is acknowledged. Without it, a home that has neither a file nor a copy has lost them, and is refused (`Unrestorable`): one that was populated before it was first claimed never comes back empty.

**How far a file is** is its lease row's `(generation, fence)`. In a home that is kept there every commit raises `fence`, so of two files of one home the greater has more of it, down to a single commit, and `at` carries the pair of the last commit it covers.

A home that was claimed once has a file `replicated` in its folder and opens in no other way: without a claim, `Store::open` and `Store::open_aside` refuse it (`Unclaimed`), so nothing is committed that the log would not have. A declared restore begins another history, with a copy of its own; until that copy is whole the home cannot be had from the storage.

**The log.** What is committed is read from SQLite's journal and sent as segments: the last image of each changed page.

- **The writer reads the journal**, between two transactions, and only the writer folds it. A frame counts by SQLite's own recovery rule: the salts of the journal's head, the running checksum, and a commit frame after it. A journal that began anew before all of it was read is an error that ends the opening, never a segment. So is one that ends, by that rule, before the last frame SQLite says it committed: a disk changed it, and what is missing is not taken for sent. Each page is held to what its frame hashed to as it was found committed, on every try, so what a disk changes between two tries is never sent.
- **Folding waits for acknowledgment.** `Engine::fold` folds only a journal of which everything is acknowledged. So the file alone never holds a change the storage lacks, and an opening after a crash sends what is in the journal and continues the same log without a new copy. If writers leave no quiet moment, past 64 MiB the writer waits for one shipment, at most 2 s.
- **Acknowledgment is the claim.** Segments go first, then one write of the claim moves `at`. Shipments are at least a second apart. Where the storage says that something is at a segment's key already, it is read back, and counts only if it is that segment.
- **Blobs go before the rows that name them.** `stage` stores a blob in the storage as well before it answers, so no transaction can publish one the storage lacks, and no acknowledged segment refers to a missing blob.

**Two deadlines, 15 s each,** on `CLOCK_BOOTTIME`, checked in `Engine::owns` by every transaction beside the lease:

| Clock | Starts | Moved by |
|---|---|---|
| Claim | When the last write of the claim that landed *began* | Every write of the claim: a shipment, or one every 5 s while there is nothing to ship |
| Commit | At the oldest commit that is not acknowledged | Its acknowledgment, and nothing else |

Writing the claim never gives an unshipped commit more time, and an acknowledgment that is heard of after a deadline gives nobody the home back. Past either deadline, or once the claim is another's, the opening reads and commits nothing more, and does not recover. Renewals of the local lease are not commits in this sense: they concern this machine alone, and travel with the next shipment.

**Copies.** A new copy starts when the last is 7 days old, when the log since it is as long as the file (16 MiB at least), or at 10,000 segments or 64 openings.

- It is made on its own thread from the live file, in 4 MiB pieces named by their digests, so unchanged pieces are not sent again and an interrupted copy resumes.
- The file may be folded into meanwhile: the copy counts from the last full fold before it began, and the log after that place holds every page that changed since. Shipping, folding, and the claim therefore never wait for a copy.
- A copy that lacks a blob somebody holds is never named: a blob that is missing or damaged on this disk keeps the copy before, and the home tries again. The failed-copy log and `cyfrd admin dump` show the claim's current size, the size above which a copy must succeed before the home serves, and the time of the last successful copy from the claim. A copy carries the time it began uploading, which is when its retention interval starts.
- After a copy, and daily, whatever is 24 hours old and referred to by nothing is deleted. Erased content leaves the storage within a copy plus 24 hours, however often the home opened and closed in between.
- **No key is used twice.** A deletion that nobody heard of may still be done long after. So each piece and each blob is put at a key that ends in a mark of its own (the opening's generation and a count), also when the same bytes were there before; the list of a copy names its pieces with their marks, and of a blob's keys the greatest is the last. What is there already is counted on only where it is listed and nobody can have deleted it: pieces of the named copy, anything younger than 24 hours, and blobs of the history the home is in.
- `Store::upkeep` says whether the home is at a copy or a sweep, and when it is to be next: 7 days after the last copy was made, and, where something was too young to delete, as soon as the oldest of it is old enough, or a day after that copy where that comes first. `cyfrd` does not rest during the one and reports the other as its next wake, so a home that is closed most of the time is opened for it. One that failed is tried again a minute later, and later each time up to an hour; the home is at work during each try and rests between two, and one that closed is due again within the hour.

**Limits.**

- Whoever has the home next lacks what was not acknowledged: about a second normally, at most 15 seconds. Until its first copy is whole a home cannot be had from the storage at all.
- Whoever can read the storage reads the home's database and blobs. Vault secrets stay sealed, because their keys are Teller's.
- A node whose disk was cloned has that node's identity, lease, and rollback witness. Only the claim tells the two apart: once one of them has written it, the other's next write of it fails.

Transfer payloads and what a node must hold before accepting or taking over are specified in [enterprise.md](enterprise.md) §4.8.

### 4.11 Edge cases

Arca specifies deterministic handling for clock shifts, crashes, disk exhaustion, and transaction faults:

| Case | Behavior |
|---|---|
| Laptop suspended past lease expiry | `CLOCK_BOOTTIME` advances, local belief expires, the next write fails with `NotOwner`, and the process exits for restart |
| Wall clock stepped backward | Same-boot comparisons rely on `CLOCK_BOOTTIME`; across reboots, wall expiry applies and the OS lock proves dead holders on the same host |
| Crash between blob rename and `blobs` row commit | Leaves an unreferenced object that the collector sweeps |
| Crash between commit and post-commit signal | Outbox consumers recover from their cursors; readers query current rows on reconnect |
| Object storage is silent for 15 s | The opening commits and reads nothing more, and the process exits `75`. What was committed is in the journal, and the next opening here sends it |
| A restore is declared here of a home that another node hands to this one | Refused with `78`, and neither the file nor the claim changes: the operator decides which of the two the home is |
| Another node took the home over | The next write of the claim fails, the opening ends at once, and the process exits `76` |
| A commit's frames change on the disk before they are sent | The opening ends and exits `75`. That commit is lost here as well: the next opening recovers the journal up to the one before |
| Killed while a copy is made | The copy before stays whole. The next opening makes one, and sends only the pieces that are not there |
| Disk full during a normal write | Transaction rolls back, caller receives `Unavailable`, and the reserve latch trips on the next check |
| Write closure panics | Writer catches the panic, rolls back, returns `Internal`, and increments a counter; a second panic in the same statement within one minute terminates the process |
| Athanor erased while its user's messages and drawings stand in a shared thread | Everything placed in the shared thread remains; it belonged to the thread's scope from the moment it was placed |

## 5. Security rules

Arca enforces seven security invariants across its Rust API and filesystem layout:

1. `WriteTx`, `AthanorTx`, `SharedTx`, `SecurityTx`, `AthanorGrant`, `SeatCheck`, and `SecurityCap` expose no public constructors and never implement `Clone`, `Default`, or `Deserialize`. Both `mint` functions require `&SecurityCap`.
2. `SecurityCap` is constructed once per process and moved by `cyfrd` directly into Sanctum's constructor; a second instance cannot exist.
3. No public API returns a raw SQLite connection, raw SQL statement, or raw table name.
4. All SQL text is a compile-time constant; there is no API constructing a `Query` or `Change` from a runtime `String`.
5. Errors include the static statement name and SQLite error code, never bound parameter values.
6. The database file, blobs, and reserve file have mode `0600` inside directories of mode `0700` owned by the home's UID. Opening refuses any directory readable by another user.
7. Ciphertext columns are opaque bytes to Arca; the crate holds no keys and has no decryption code paths.

Key persistence threats and their structural mitigations:

| Threat | Mitigation |
|---|---|
| A paused process wakes and overwrites its successor | Lease verified inside every `WriteTx` |
| A domain bug reads another person's athanor in a join or subquery | Tenant tables are accessible only through scope-filtered `own_<table>` views |
| A removed member continues reading or writing a shared thread | `SeatCheck` is lifetime-branded to the single transaction or read snapshot that minted it |
| A domain queries security tables | SQLite authorizer blocks access, and `SecurityCap` is unreachable |
| SQL injection | Compile-time constant SQL and bound parameters exclusively |
| Rollback to an older database snapshot | Refused below the generation floor or the acknowledged `authority_rev` within the guarantees of §4.8, and by a single commit behind the claim (§4.10) |
| A node commits after another took the home over | Two deadlines checked in every transaction, both shorter than a takeover waits (§4.10) |

## 6. Testing and speed budget

Arca's verification suite spans sub-second pure unit tests through multi-process crash testing:

| Check | Budget | Execution |
|---|---|---|
| Unit tests: lease, storage reserve, and collector rules | < 1 s | Pure functions over a fake clock; no files |
| `cargo nextest run -p arca` | < 10 s | Isolated in-memory and temporary-file databases per test |
| Compile-fail (`trybuild`) | Included in crate handoff | Constructing `WriteTx` externally; escaping `AthanorTx`, `SeatCheck`, or `AthanorGrant` from its closure; reusing either witness across concurrent transactions (including a read inside a write); executing an Aqua statement from Opus; opening `SecurityTx` without `SecurityCap` |
| Property tests | Included in crate handoff | `proptest` over the pure lease model verifying that every interleaving of take, renew, release, suspend, and write permits at most one active writer |
| Replication tests | < 15 s | A stand-in for the storage at a real socket that loses, delays, contradicts, and leaves writes unheard; a model of two nodes over the real claim code in which both never hold the home at once, with a control that waits too briefly; and a kill at every write of shipping and of fetching a home back |
| Crash tests | Subsystem, < 60 s | Child process killed at every write point, reopened, and checked against every §4 invariant |
| `testkit::check::<D>()` | < 1 s per domain | Prepares every statement under §4.3 rules, then runs every query across two athanors and two shared threads in each domain's own tests |
| Arca scoping regression cases | < 1 s | Planted invalid statements that must fail preparation: bare tenant tables in joins, subqueries, `UNION`, `WITH`, `count(*)`, `UPDATE` predicates, `UPDATE` value expressions, and direct FTS5 index queries |
| Blob piece tests | < 1 s | The pieces of a blob join to its whole; a byte changed on disk fails its own piece and no other; a released blob and an index past the end are refused; reading every piece reads each byte once |
| Purge tests | < 1 s | Verifies `PurgeTx` deletes all rows of a target scope across all declared tables without touching other scopes, and that `check` catches undeclared tables |

**CI lane:** kernel fortress. Arca is path-gated: any change here runs every domain's `testkit` check and the crash suite before merge.

## 7. Test doubles and integration contracts

Every domain crate compiles against Arca's stable public surface (§3.1–§3.2) and tests against `arca::testkit`:

- **Stable API boundary.** The types of §3.1 and macros of §3.2 isolate domains from storage engine internals; signature changes to this boundary are workspace-wide contract changes.
- **Built-in `arca::testkit`.** Provides an in-memory SQLite `Store` enforcing the same statement ownership and scope isolation as production: `testkit::store::<(AquaTables, …)>()` returns a migrated in-memory `Store` in under 5 ms; `testkit::athanor(tx)` and `testkit::seated(tx, thread, person)` mint test witnesses; `testkit::clock()` exposes a controllable test clock; and `testkit::check::<D>()` validates domain schemas and statements.
- **Time in a test.** A home of the kit lets a transaction take as long as it takes: a test on a busy machine is slow and not wrong. `testkit::keeps_time(store)` gives one the two times of a home that is served, for the few tests that say of their home what those are there for, `testkit::slows(store, by)` has each statement of a home take that much longer, as on a machine that is slow all through, `testkit::runs_over(store, others)` has one come to nothing for its time, whatever it took, and `testkit::says_to(store, sink)` has a home say its log's lines where a test hears them, or where nobody can write them.
- **Release guard.** `testkit` lives behind a Cargo feature that `cyfrd`'s release build refuses to enable.
