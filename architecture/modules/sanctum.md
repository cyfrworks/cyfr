# Sanctum: decisions and the gate

> **Path:** `crates/sanctum` · **Layer:** Layer 1 (Rust library inside `cyfrd`) · **Language:** Rust · **CI lane:** Kernel fortress (two review rounds)
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) §5 · [Security](../SECURITY.md) (rules enforced here) · [Verification](../VERIFICATION.md) · [Arca](arca.md) · [Prima](prima.md) · [Teller](teller.md) · [Canvas](canvas.md) · [Prism](prism.md) · [Contracts](contracts.md)

## 1. Purpose and non-goals

Sanctum answers one authorization question for the entire home: **may this caller perform this action, here, now?** Every table, witness, and check it holds exists to answer that question.

**Owns**

- Identity as the home relies on it: sign-in, sessions, device admission, the door (allow/deny rules and invitations), and account key freshness.
- Tenancy: each person's single athanor, plus the standings that act on their behalf when they are not present.
- Shared threads as membership scopes: which threads exist, who holds a seat in each, and the `SeatCheck` witness proving membership.
- Paired chat channels: pairing, account binding, and permission ceilings.
- Vault metadata, sealed credential envelopes, and shares.
- Every authority-bearing card—regardless of which component raised it or which surface displays it—and all standing answers.
- The Gate, the compiled catalog table it evaluates, and the decision audit record.
- `Custody`, the sole client of Teller.

**Never owns**

- Plaintext credentials or any key capable of decrypting them.
- Thread contents. Messages and tiles belong to Aqua, a thread's canvas belongs to Canvas, and files belong to Opus. Sanctum holds the seats, and those domains query Sanctum for membership.
- Runs, catalog entries, or assistant turns.
- Network listeners. Emissary terminates protocols and hands Sanctum caller proofs.
- Card rendering. Sanctum stores and settles card records; Prism's system surface, a chat bridge, or the command line renders them.
- Account key custody. Account keys live at the directory and on user devices; Sanctum holds what is public of the person's account as it was last verified (`prima::identity::State`), and no private key and no recovery code.

## 2. Layer, language, binary, and dependency rules

Sanctum sits at Layer 1 inside `cyfrd`, holds the sole `arca::SecurityCap`, and forbids all `unsafe` code.

| Property | Value |
|---|---|
| Path | `crates/sanctum` |
| Linked into | `cyfrd` |
| May depend on | `arca`, `prima`; `tokio` (`sync`, `net` for the Teller socket), `ed25519-dalek`, `p256`, `sha2` |
| Must not depend on | `compendium`, `opus`, `canvas`, `aqua-core`, `aqua`, `aqua-memory`, `emissary`, `teller`, or any HTTP client or server |
| Unsafe | `#![forbid(unsafe_code)]` |
| Exclusive | Sole holder of `arca::SecurityCap`; the only module that opens Teller's socket |

Sanctum fetches the account directory log through a transport port supplied by `cyfrd`, keeping HTTP dependencies out of the crate.

## 3. Public contracts and owned state

### 3.1 The gate

Every admitted operation and stream passes through `Gate`, which converts caller proofs into single-use typed tokens scoped to the active transaction.

```rust
pub enum Caller {                         // built by Sanctum from proofs Emissary, opus or aqua present
    Anonymous(Ingress),
    Person(PersonCaller),                 // session or device certificate, at an address
    Standing(StandingCaller),             // key, schedule, webhook, feed, channel: always one person's
    Run(RunCaller),                       // an open attempt, with its fence
    Turn(TurnCaller),                     // a turn's open step, with its fence
}

impl Gate {
    pub async fn admit<O: Operation>(&self, caller: &Caller, raw: RawCall) -> Result<Admitted<O>, GateRejection>;
    /// Admits and runs a call through its first-execution or read-only repeat handler (`<action>_repeat`), recording the decision outcome.
    pub async fn answer<O, F, R>(&self, caller: &Caller, raw: RawCall, first: F, repeat: R) -> Outcome;
    pub async fn open<S: Stream>(&self, caller: &Caller, subject: RawSubject) -> Result<Grant<S>, Refusal>;
    /// By name, from any plane. The handlers stand behind the `Handlers` port (§3.3).
    pub async fn dispatch(&self, caller: &Caller, name: OpName, raw: RawCall) -> Outcome;
    /// Type-erased stream subscription by name (e.g., Emissary opening `thread.events` without naming Aqua).
    pub async fn subscribe(&self, caller: &Caller, name: StreamName, subject: RawSubject, after: Option<Seq>) -> Result<Subscription, Refusal>;
}
// `GateRejection` / `Outcome` carry the raised `CardId` alongside `Class::ConfirmationRequired` when fresh confirmation is required (§4.10).
// `PersonCaller` preserves originating session identity (`SessionId`), expiry, and revocation state for `/sync ready`.
// For an already-started asynchronous Run or Turn continuing after its originating browser session ends,
// `RunClaim` and `TurnClaim` carry the originating `Option<StandingId>` (checked at Gate admission and
// re-verified in `Admitted::enter`, while external channel ceilings remain specific to `Caller::Standing`),
// `Sanctum::enter_execution` and `Sanctum::seat_execution` (§4.2) mint transaction-branded witnesses
// strictly against live `ExecutionFences`, live person/athanor, live originating `Option<StandingId>`,
// and (for shared threads) live seat—decoupled from ephemeral browser cookies—and
// `Sanctum::watch_execution(person, standing) -> Token` wakes waiting runners via post-commit cancellation
// whenever the person is denied/archived or the originating standing is suspended/revoked (not on browser sign-out).

pub struct Admitted<O: Operation> { /* private */ }
impl<O: Operation> Admitted<O> {
    pub fn args(&self) -> &O::Args;
    pub fn person(&self) -> PersonId;     // whose rights these are. Every caller has exactly one
    pub fn key(&self) -> Option<&CallKey>; // caller-scoped `(person, idem)` key for `replay: keyed` operations
    pub fn execution(&self) -> Option<Execution>;
    pub fn session(&self) -> Option<&Session>;
    /// The caller's own athanor, re-verifying live standing, session, and execution fence in `tx`.
    pub fn enter<'x>(&self, tx: &impl Tx<'x>) -> Result<AthanorGrant<'x>, Refusal>;
    /// The person's live seat in an open shared thread, re-verifying live standing, session, and execution fence in `tx`.
    pub fn seat<'x>(&self, tx: &impl Tx<'x>, thread: SharedThreadId) -> Result<SeatCheck<'x>, Refusal>;
    /// Fails for a turn that was not asked to act in `thread`, read under its live fence in `tx` (§4.12).
    pub fn acts_in<'x>(&self, tx: &impl Tx<'x>, thread: ThreadRef) -> Result<(), Refusal>;
    /// Where a turn may act, read under its live fence in `tx`. None for a person's call (§4.12).
    pub fn place<'x>(&self, tx: &impl Tx<'x>) -> Result<Option<Place>, Refusal>;
    /// Says that the answer draws on `scope` beside the rows the call reached (§4.12).
    pub fn drew_on(&self, scope: ScopeId);
    pub fn consume_confirmation(&self, tx: &WriteTx<'_>) -> Result<Confirmed, Refusal>;
}   // `enter` and `seat` serve a write and a read alike, and their answers are good in `tx` alone

/// A turn's own thread, and the one shared thread it was asked beside, if any.
pub struct Place { /* private: thread, beside */ }

/// Read-only replay handle handed to `<action>_repeat` for an already-completed keyed call (`replay: keyed`).
/// Cannot open a write transaction; retrieves the original result from caller-scoped rows by `CallKey { person, key }`.
/// `read` gives the rows the first call reached only while the right it stood on stands in `tx`, the live seat of a
/// shared thread included; `acts_in` fails as `Admitted::acts_in` does (§4.12).
pub struct Repeat<O: Operation> { /* private: args, person, key, read(&ReadTx), acts_in(&ReadTx, ThreadRef), unanswerable */ }

/// Bound at admission to the parsed subject, resolved scope, revisions, and session/standing/seat revocation (`Ends { revoked, at }`).
/// Exposes read-only (`Grant::read(&ReadTx<'x>)`, never `&WriteTx`) scoped access for the admitted scope alone, checking live revocation.
pub struct Grant<S: Stream> { /* private: subject, scope, revoked, ends, read(&ReadTx) */ }
```

### 3.2 The rest of the surface

Beyond the Gate, Sanctum exposes focused domain facades for tenancy, credentials, cards, flow checks, and Teller custody.

```rust
pub struct Foundation;    // the first stage: store and capability, no port. Restore and quota live here (§3.3)
pub struct People;        // admission, administrators, denial, erasure
pub struct SharedThreads; // make, pair, rename, add, remove, leave; people as a set for the flow check
pub struct Standings;     // mint, suspend, re-enable, revoke; hold(tx, id) -> StandingLive<'x>. Others keep an id, never a right
pub struct Reactions;     // enter(tx, record): what a consumer may touch; purge(tx, record) -> PurgeCap<'x>
pub struct Vault;         // put, narrow, revoke; answers envelopes to Custody alone
pub struct Flow;          // clear(tx, said) -> Clearance<'x>: may this be said here, now? (§4.11)
pub mod cards;            // check(caller, Line) -> Allowed | Asked(CardId) | Refused; stands(tx, &Allowed); registry(&Admitted<O>, entry) -> Allowed; registry_bare(&Admitted<O>); raise; settle; leave; withdraw; forgets
pub mod writes;           // Writes::all, Writes::behind: what a write would leave in a file, as its card shows it
pub struct Custody;       // send, disclose, mask, verify, exchange, socket (seal is crate-private): the teller's one client

impl Standings {
    /// Joins the caller's transaction. Live now, or refused.
    pub fn hold<'x>(&self, tx: &WriteTx<'x>, id: StandingId) -> Result<StandingLive<'x>, Refusal>;
}
pub struct StandingLive<'x> { /* the person, the ceiling, and `grant(): &AthanorGrant<'x>` */ }

impl Custody {
    /// Is this body signed with this standing's shared secret? Asked before any transaction.
    pub async fn verify(&self, of: StandingId, scheme: MacScheme, body: &[u8], given: &PresentedMac)
        -> Result<Verified, Refusal>;
}
pub struct Verified { /* private: the standing and the body's digest. Not Clone */ }
```

`Allowed` and `Confirmed` can be constructed only inside `cards`, and `Allowed` is not `Clone`. `Custody::send` and `Custody::disclose` take `Allowed` by value, ensuring one yes authorizes at most one call. What carries no credential goes by the port `OutwardHttp`, which `cyfrd` implements, and never by Teller.

### 3.3 Two stages and ports

Sanctum initializes in two stages because declared restore must execute before any domain or listener exists, and because its outbound ports are implemented in layers above it.

```rust
/// Stage one. Takes the capability; needs no port.
impl Foundation {
    pub fn new(store: Store, cap: SecurityCap) -> Foundation;
    pub fn quota(&self) -> Arc<dyn arca::Quota>;
    pub async fn restore(&self, id: RestoreId) -> Result<Restored, RestoreError>;   // §4.13
    /// Stage two. Consumes the foundation, so the capability has moved once and has one holder throughout.
    pub fn open(self, ports: Ports) -> Sanctum;
}
pub struct Ports {
    pub catalog: Catalog,
    pub entries: Arc<dyn EntryFacts>,       pub tools: Arc<dyn ToolProxy>,
    pub definitions: Arc<dyn Definitions>,
    pub fences: Arc<dyn ExecutionFences>,   pub handlers: Arc<dyn Handlers>,
    pub directory: Arc<dyn DirectoryTransport>,
    pub custody: Custody,                   pub tasks: Arc<dyn Tasks>,
}
```

Each port in `Ports` is supplied by a higher layer or by `cyfrd` during startup wiring:

| Port | Implemented by | Answers |
|---|---|---|
| `catalog` | Generated catalog table (`cyfrd`) | Closed set of generated operations and streams the Gate will admit |
| `EntryFacts` | `compendium::ports::Facts` | Which version of an entry its person uses, as code that asks: its manifest digest, and which tool it is; and whose each tool of one name is. Reads only through the `AthanorRead` it receives and holds no state |
| `ToolProxy` | `opus::ports::ToolTable` | The declaration of a tool offered by an external server, looked up by name. Reads only through the supplied transaction and holds no state |
| `Definitions` | `opus::ports::DefinitionTable` | What a change to something a person defined adds, and how each part of it stood, for its confirmation; or why that change cannot be made (§4.10). It is asked for the `program_definition` and `credential_issuance` rows of the confirmation table alone, and for what a schedule, a webhook, or a feed is called. Reads only through the supplied transaction and holds no state |
| `ExecutionFences` | `cyfrd` over stateless `opus::ports::Fences` and `aqua::ports::Fences` | `holds(&AthanorRead, Execution) -> Result<bool, Refusal>`: verifies that a claimed run attempt or turn step fence is still live inside the caller's transaction. From the same row, `read_scopes(rows, execution)` answers what the execution has drawn on so far, and `place(rows, execution)` answers a turn's own thread and its `beside` (§4.12) |
| `Handlers` | `cyfrd`'s roster | Routes an admitted call or stream subscription by name to its owning domain handler/stream source and returns the outcome |
| `DirectoryTransport` | `cyfrd` | Fetches raw account directory log bytes over the pinned transport, and what the registry at the same host says of the name an account holds (§4.7) |

For how these ports are constructed before the components they represent, see [Architecture](../ARCHITECTURE.md) §4.2.

### 3.4 Tables

Every Sanctum table lives in the `Security` scope, so no other crate can query it directly. Tables marked *athanor* or *thread* carry that owner's ID.

| Table | Holds |
|---|---|
| `sanctum_people` | Person identifier, administrator flag, state, `security_rev`, their account as it was last verified (`prima::identity::State`), last-read timestamp, outage pause level (`0` active, `1` externally reached standings paused, `2` all work paused), the home's last outbox record as the account was last closed, and who invited them where somebody did |
| `sanctum_names` | Person, the name their account holds at the registry (none for an account holding none), when the registry last answered of it, and when it was last asked |
| `sanctum_athanors` | *athanor*. Person (unique), state (`live`, `archived`, `purging`), `security_rev` |
| `sanctum_shared_threads` | *thread*. Kind (`group`, `pair`), title, `pair_of`, creator, state (`open`, `closed`, `purging`), `audience_rev`, `security_rev` |
| `sanctum_seats` | *thread*. Person, whether their Aqua receives messages from the thread, and whether they have archived it for themselves |
| `sanctum_door` | Allow and deny rules, plus invitations nobody has used (token hash and expiry). One whose time is up lets nobody in, is never listed, and is deleted by the hourly sweep |
| `sanctum_sessions` | Token hash, person, address, signing key ID, ingress, expiry, and when it is over at the latest on a computer that isn't its person's |
| `sanctum_devices` | Device key and its ID, person, name, what it calls itself since, certificate, the passkey that let it in last, state (let in, suspended, removed), when it was last here: let in, connected, given another certificate, at a window it opened, or last connected |
| `sanctum_link_peers` | Tunnel key, person, and the device of theirs that was let in through it last (§4.7) |
| `sanctum_ways` | One row: what the home's devices were last told of how it is reached, its addresses and its link, and when that last changed |
| `sanctum_standings` | *athanor*. Kind, state, reason, ceiling, `security_rev` |
| `sanctum_api_keys` | Standing, token hash, label |
| `sanctum_channels` | Standing, platform, bot account, external user ID, allow-once flag, and any pending pairing code stored as a hash |
| `sanctum_vault_entries` | *athanor*. Name, kind, provider, destination, place in a request, disclosable flag, state, revision |
| `sanctum_vault_envelopes` | *athanor*. Entry, revision, sealed bytes (multiple revisions coexist while an active attempt's disclosure references an older revision) |
| `sanctum_shares` | *athanor* (the owner's). Entry (a credential of the owner's vault), audience (a person, a shared thread's seated members, or everyone in the home), caps, state, revision |
| `sanctum_share_uses` | *athanor* (the owner's). Share, person, day, usage count |
| `sanctum_cards` | *athanor*. Every authority card: kind, requester and its call number, the version that asks and the tool it is, digest, preview, how what it is of stood as it was asked, audience revision for an `aloud` line, revision, state, verdict, by which device, session or chat it was answered, which key signed it, deadline |
| `sanctum_answers` | *athanor*. What is always allowed: caller, line, credential or share, expiry (`until`). The caller is a tool, whichever version of it asks, the definition a signature was given for, or any |
| `sanctum_disclosures` | *athanor*. Attempt, entry, revision, field—written before the disclosed value leaves |
| `sanctum_decisions` | Actor, operation, scope, refusal, what an answered call came to, idempotency key, the digest of the arguments where the call holds that key (which is what says that it does), persisted `read_scopes` for keyed replay, start and end timestamps, and how many more calls of the same caller and name that ended alike the row counts (§4.1). What a call came to is the word its operation's contract has for the answer (`comes_to`, [Contracts](contracts.md)), and `decision.list` says it: `done`, `begun`, `asked`, `nothing` or `failed`. A call that only takes authority away has it in the commit that takes something, before its owner answered: `asked` where that only asks its person first, and else what every answer says that tells of a change. One the Gate refused is `refused`, one its owner refused `failed`, which does not say that nothing came of it, and one that may have had its effect, or has no word, `unknown`. Kept 30 days, by the one retention constant of §4.12 Each has two numbers: the home's, which holds it together inside and is told to nobody, and one of its person's own (`place`), by which `decision.list` tells and pages. What others do gives none of those, so nobody learns from their own decisions that somebody else did something, or when. |
| `sanctum_decision_places` | The last number that was given: the home's under no name, and each person's under theirs. None is given again, also once its decision is gone |
| `sanctum_settings` | Home settings, capacity caps, and their revision |
| `sanctum_cursors`, `sanctum_parked` | State for Sanctum's outbox consumers |

### 3.5 Events

For the complete list of outbox records and subscribers across the home, see [Arca](arca.md) §4.4. Sanctum emits and consumes the following records:

| Emits (outbox record) | When |
|---|---|
| `sanctum.athanor.made`, `sanctum.athanor.purging`, `sanctum.shared_thread.purging` | A person is admitted, or erasure begins for an archived athanor or a thread with no remaining readers |
| `sanctum.athanor.follow` | Startup finds a newer shipped release for an existing live athanor. Sanctum only emits it: `compendium.fill` and `aqua.fill` advance what follows the release |
| `sanctum.standing.changed` | A person's own standing in the home, or one of their derived standings, is suspended, re-enabled, or revoked |
| `sanctum.seat.changed` | A seat is granted or removed in a shared thread |
| `sanctum.person.resumed` | The account of a person whose work was paused is read again and believed (§4.7) |
| `sanctum.card.settled` | A card is settled, expires, or is withdrawn |
| `sanctum.authority.reduced` | Any commit that reduces authority (§4.15), in the home's own scope, with `(generation, authority_rev)` |

| Consumer | Subscribes to | Reaction |
|---|---|---|
| `sanctum.entry` | `compendium.entry.activated` | Withdraws what the version before waits for |
| `sanctum.run` | `opus.run.ended`, `opus.session.ended`, `aqua.turn.ended` | Withdraws open cards owned by the ended run, session, or turn; drops envelope revisions no active attempt references |
| `sanctum.purge` | `sanctum.athanor.purging`, `sanctum.shared_thread.purging` | Runs last. It waits until every other purge consumer of the record has passed it: `compendium.purge`, `opus.purge`, `canvas.purge`, `aqua.purge`, and `aqua.memory.purge` for an athanor, and the last four for a shared thread, where Compendium keeps nothing. Only then does it delete Sanctum's own rows and remove the athanor or shared thread. A consumer that parked the record has not passed it, and holds the barrier ([Arca](arca.md) §4.4) |
| `sanctum.witness` | `sanctum.authority.reduced` | Tells the home's witness how far the home has come and passes the record once the witness has it (§4.15) |

All other Sanctum mutations emit signals rather than durable outbox records—including changes to athanors, shared threads, shares, vault entries, and raised cards—because no domain owes an asynchronous reaction to them. Dependent state that must terminate atomically with its cause is removed in the same transaction: when an entry is removed, its owner calls into Sanctum to end its shares before committing.

## 4. Core mechanics and invariants

### 4.1 Admission

The ten admission steps are specified in [Security](../SECURITY.md) §4. Sanctum enforces them with the following implementation rules:

- The catalog table is a compile-time `match` over a generated enum; no operation can be registered at runtime. An external server's tool is not a catalog operation—calling one is, and `ToolProxy` supplies its schema.
- Steps 1 through 7 read from a single database snapshot, and who holds the call's key with them. A call that is made again under its key takes nothing on, so it is not held to the storage reserve, and is answered without a write. The same snapshot says whether the call used the signature it names already, and one that did is let on to step 9. Any other signature is looked at in a write, with what it was given for (§4.10), and a call without one has its card raised there. Steps 9 and 10 of a first call execute as a single write in the audit lane, which looks at the key again. Where that finds no room, a read goes on, and so does an answer to a card, to be told what its surface may not give: with no decision of its own it settles nothing, though there be room by then. What is unrecorded performs no database write, and holds no key.
- **What only takes authority away writes nothing before it is done** (`taken`). Step 10 is the last step of the transaction that takes something: `Core::enter` asks Arca for it (`WriteTx::before_commit`), so it holds for every owner in every crate. The row is written only if that transaction changed something, has already ended well, and holds the key, also after a restart. What waits to be unlocked has no row: a lock that ends it counts as a change all the same, and it goes with the commit, as a device's connections do. A second call under the key that comes meanwhile is answered `unavailable` and asked to come again. `room::only_takes_away` says which calls these are, from the declaration, the arguments, and for `system.settle` the card.
- **What ended with no row of its own is kept or counted** (`tally`): a refusal at any step or by the owner, of an unrecorded call too; a call that took nothing; and a subscription. A call whose caller goes before it is answered, or before its refusal is written, is counted too, once none of its transactions waits for the writer and if none of them wrote its row. A caller has 100 rows an hour for calls and 100 for subscriptions. Past those, and while nothing can be written, one row in memory for each name and way of ending counts them, and the hourly sweep writes it with `more`. The last sweep, as the home closes, waits for what is still to be written or counted, and writes in the control lane. It has five seconds for all of it from when the home is told to close, whatever the hourly sweep is at then. What it cannot write is lost, and `cyfrd` says so.
- How often anyone tries is counted in memory (`rates`), in windows of one minute, and no count is a row. Of those the home does not know, at most 4,096 are counted at once for each kind of try, and past that whoever tried least is forgotten. What a person types into a program is none of these: Opus holds an `Allowance` for each session, in calls and in bytes, in the same windows ([opus.md](opus.md) §4.10).
- Decoding uses `serde` with unknown fields denied, followed by schema bounds generated as code from the same contract file.
- A caller without a seat in a shared thread receives `not_found`, built from the same refusal value and read sequence as a nonexistent thread.

### 4.2 Standing, read twice

`Admitted` records the `security_rev` of every row admission relied on: the person, the athanor, and the standing. `Admitted::enter` re-reads those rows inside the caller's transaction, refuses the call if any revision changed, and only then mints an `AthanorGrant` carrying the verified revision. Any right that raises a revision as it is revoked therefore wins between admission and execution, though it be given again by then. The administrator's role raises none: what a person has open that is their own goes on as they are made an administrator, and as they are one no more. For a call declared `scope: home`, `enter` reads that its person administers the home at that moment, and refuses the call if they do not. One whose role was taken back and given again before the call commits may do it then.

Seat membership is never cached across transactions. `Admitted::seat` reads the seat row inside the active transaction and mints a `SeatCheck` for reads or writes alike. Both `AthanorGrant` and `SeatCheck` carry the transaction's lifetime brand and cannot be reused in another transaction ([Arca](arca.md) §3.1). A removed member sees nothing posted after their removal.

**Exactly eight witness-minting entry points mint a grant, a seat check, an ending or a purge capability—all defined in Sanctum, and each re-verifies live state inside the active transaction before minting.** Dedicated tests enforce this boundary, and no other crate can construct these witnesses:

| Function | Purpose | Reads in the caller's transaction |
|---|---|---|
| `Admitted::enter` | Access a call's own athanor | Person, athanor, standing, originating session (if session-authenticated), and execution fence (if run/turn plane) |
| `Admitted::seat` / `seats` | Access a shared thread, or every one the caller sits in | Seat row, thread state `open`, person, standing, and originating session/fence as above |
| `Repeat::enter` / `read` | Read the rows a keyed call reached, to answer it again | As `Admitted::enter`, and the live seat where the call was in a shared thread |
| `Sanctum::enter_execution` / `seat_execution` | Continue an already-started asynchronous run or turn independent of an ephemeral browser cookie session | Person, athanor (`Live`), originating `Option<StandingId>` (`Live` if present), live `ExecutionFences::holds` for the `RunClaim`/`TurnClaim`, and (for `seat_execution`) live seat in an `open` shared thread |
| `Standings::hold` | Scheduled or background execution with no person present (Opus calls this in the transaction that claims a due schedule, delivery, or feed to obtain the person, ceiling, and grant together) | Standing, owning person, athanor |
| `Reactions::enter` | Outbox consumer processing a record | Named athanor, or every current seat for a shared thread (returns nothing when no one is seated) |
| `Reactions::left` / `SharedThreads::due` | End what a person had begun in a shared thread, once a record says they lost their seat (`left`, which gives `Left::ending`) or its time is up (`due`) | The thread is there and is not being erased, the home knows the person, and the thing's own row says, in this transaction, that it is open, theirs, and older than the record or due. Whether they still sit there is not asked, so it mints no seat: an `EndingCap` ends that one thing as its owner declared it ([Arca](arca.md) §3.2), and opens nothing else |
| `Reactions::purge` | Purge consumer handling a `…purging` record | Confirms the scope's current state is `purging` |

Two additional read-only helpers return a standing's `Revision` without minting a grant:

| Function | Purpose | Reads in the caller's transaction |
|---|---|---|
| `Standings::acting` | Whoever keeps something made by a standing asks by which of its revisions it acts, if it does: one suspended and given back acts by a later one | Standing, owning person, athanor |
| `Standings::revision` | The same revision whether or not the standing acts. A turn's person is asked about a pause or a return at that revision, so that a yes is to the one they were shown and to no later one | Standing row only |

Domain crates never join against Sanctum's tables; they call one of these entry points.

**A purge is the only operation executed without a principal.** A shared thread is purged because no members remain (so no seat can be checked), and an archived athanor is erased unread. `Reactions::purge` therefore returns a `PurgeCap<'x>` rather than a grant: it names a single scope, lives for a single transaction, and authorizes a domain only to delete its rows in that scope ([Arca](arca.md) §4.4). It reads nothing, writes nothing, and reveals nothing to the consumer or to logs. No operation, administrator, or plane can request one.

For effects outside the database, the same re-verification runs in the transaction that commits the intent. Each subsequent host call from a run passes through `cards::check`, which re-reads the attempt's owning person.

### 4.3 Athanors

Every person admitted to a home has one private athanor that tracks their lifecycle in the home:

```
 person admitted ──► Live ──► Archived (the person is denied, or leaves) ──► Purging ──► gone
                       ▲            │
                       └── allowed ─┘   the athanor opens again; nothing that was revoked comes back
```

- An athanor is created with its person in a single transaction and belongs to them permanently. No operation transfers ownership, adds another member, or creates a second athanor for the same person.
- No operation takes an athanor ID as an argument; the athanor is always derived from the caller. The only cross-athanor mechanism is an explicit share (§4.6).
- An administrator can archive a person's athanor, inspect its storage size, and erase it unread after the retention period, but cannot open or read it. A yes to letting somebody in is to whom its administrator was shown: `door.allow` names the revision `door.list` gave them (`seen`), or 0 for an account nobody had come in by. Each admission and removal raises it, and so does an erasure as it begins and as it is over. Where they are at another by then, nobody is let in, nothing changes, and it is answered `changed`.
- Purging runs via `sanctum.athanor.purging` ([Arca](arca.md) §4.4): every domain deletes its own data first, and Sanctum deletes the athanor record last. The person stays known to the door, whose list then says `erased` of them: the home has nothing they kept any more. The disk of their programs is not waited for. Opus asks Locus to remove it once its own rows are gone, and asks again until Locus has ([Opus](opus.md)), so it may still be there while Locus is away. Whether they are let in is said apart from that: somebody let in again has nothing here until they sign in.

### 4.4 Shared threads

Shared threads come in two kinds—multi-person groups and two-person pairs—and close automatically when no eligible members remain:

```
 make(title) ──► Open ── the last person leaves, or a pair's person is denied ──► Closed
 pair(a, b)  ──► Open ◄────────── the same two pair again ─────────────────────── (pairs only)
```

- **Peer equality:** Every seated member has equal rights to rename the thread, add a member of the home, remove a member, or leave. There is no owner, moderator, or role hierarchy.
- **Pairs:** A pair connects two specific people and is created once for that couple. Its membership never changes while both remain admitted to the home.
- **Closing is an effect, never an action:** Nothing one person does closes a shared thread for everyone else. Archiving only marks that person's own seat.
- **Automatic purge:** A closed thread with no remaining readers is erased after the retention period via `sanctum.shared_thread.purging`. A closed pair stays while either member still stands in the home, because it reopens if both become admitted again.
- **No thread principal:** A shared thread holds no vault entries, standings, schedules, or runs, and no assistant speaks on its behalf. Everything that happens in a shared thread is performed by a seated person or by their own Aqua.
- **Strict seat enforcement:** `Shared`-scoped rows in every domain are read, added, and changed exclusively through a `SeatCheck`, and there is no administrator bypass. Two things are done without a seat, and neither reads a row to anyone: something a person had begun is ended once they left or its time is up (`EndingCap`, §4.2), and a purged thread's rows are deleted (`PurgeCap`).
- **Made whole, told by id:** `shared_thread.create` seats whoever it names in the commit that makes the thread, or makes none. A row of `shared_thread.list` counts everyone seated and names up to eight of the others (`shared_threads::OTHERS`), by id; of a pair that is the other one.
- **Capacity caps:** Limits on threads a person may create, seats per thread, and pairs per person are enforced inside the writing transaction against the thread row.
- **Assistant participation switch:** Each seat carries a boolean switch controlling whether messages posted in the thread are forwarded to that person's Aqua.

### 4.5 Standings

A single table and state machine governs every delegated standing—API keys, schedules, webhooks, feeds, and paired channels—that acts when its person is not present:

```
             person denied · athanor archived · restore · the person's own pause
   Active ─────────────────────────────────────────────────────────────► Suspended(reason)
     ▲                                                                        │
     └────────── the person re-enables it (a fresh confirmation after a restore)
     └── revoke ──► Revoked (final)
```

- **Reference-only storage:** Every schedule, webhook, feed, API key, and channel stores only a `standing_id` and no cached rights. Opus claims a due schedule by calling `Standings::hold` in the claiming transaction, so suspending a standing touches no Opus table.
- **Webhook and chat push verification:** A webhook's signing secret is stored as a `signing` envelope owned by its standing, so Opus names the standing and never sees the secret. Outside any transaction, `Custody::verify` asks Teller to verify the raw payload signature and returns `Verified`. Then, in a single transaction, Opus calls `Standings::hold`, confirms the two standings match, records the delivery, and starts downstream work. An invalid signature returns `unauthenticated`; an unreachable Teller returns `unavailable` so the sender can retry. Chat platform pushes use the same verification path.
- **Single-person ownership:** Every standing belongs to one athanor and therefore one person. When the person leaves or is denied, a single `UPDATE` suspends all of their standings. Standings are never transferred; another person who wants the same schedule creates their own.
- **Computed effective rights:** A standing's effective rights are `person ∩ ceiling`, computed on every use and never stored. Writing into a shared thread also requires a live `SeatCheck` for that person on each write.

### 4.6 Shares

A share is one owner's explicit grant to use a single credential of their vault, and is the only way anything inside one person's athanor can be used by someone else. The audience's own yes can select it for a run of theirs; Teller attaches it directly, and no caller sees the plaintext. The run is the caller's in every other way: nobody enters the owner's athanor by a share, and no `AthanorGrant` is minted for one.

- **Audience:** One person, the members currently seated in one shared thread, or everyone admitted to the home. Thread membership is evaluated live on every use.
- **A thread share needs its owner's seat:** Only someone seated in a thread shares with it, and the share is used only while they sit there. The commit that takes their seat away, by whoever's hand, ends it for good: a thread that closes has no shares left, and neither a new seat nor a pair that reopens brings one back.
- **Asked for by names:** The card of `share.create` and of `share.audience` calls the credential what its owner calls it, a person by the name they hold, and a thread by its kind, who sits there and its title between quotes, with no id among them. They are the words the pages choose them by, and what reads alike is told apart by the same rule: letters are compared composed, threads say when they were begun (in UTC, where a page has the reader's own time), and what is alike still has a number, by the order of the ids. A credential's name stands between quotes too, wherever it is among other words, on every card and page (`called::quoted`, `names.ts`): beside where it goes, before what becomes of it, before its id, or in a list, where one with a comma in it is one name. By itself, in a fact, a row or a field, it stands as it is. It has its number by its name alone, behind the quotes, and a page that offers it says beside that where it goes, as the card does in facts of their own. Every other card cleans the name the same way (`called::name`). `called.rs` and the pages' `names.ts` are both held to `contracts/vectors/names.json`, and what nobody sees in a text, or what turns it around, is `prima::words::is_unseen` here. A fact with a thread's title in it is marked as somebody's text. A title, or a name between quotes, is said as far as 120 characters go, with a sign where it goes on, on the pages and on the card alike, and what is said is what is compared: two threads whose titles read alike by that are told apart as if they were called the same. Hosts and paths are never shortened: the vault takes no more of them, and no longer ones, than a card has room for (`prima::dest`). Of a group the card says that whoever joins later can use the credential too, and it says how often it may be used in a day. A change of audience says whom the share was with until now, and the limits it goes on with.
- **One with a person ends as they go:** The commit that removes somebody, or closes what they have here because their account was closed, ends every share that is with them by name, whoever made it, with the standing answers that name it (`shares::revoke_with`). Its owner sees it as revoked, as any that ended, and shares anew with whoever comes back. So no share is with somebody the home lets in no more. A share with a thread or with everyone goes on without them.
- **Shared as it was shown:** That confirmation shows where the credential goes, too, and with which methods and paths. It holds for just that, as every confirmation does (§4.10): for the credential as it stands and is called, for whom it is with and was with as the card calls them, for everybody who sits in a thread among them, named there or not, for the share's revision where there is one, for the seat its owner has in the thread it is shared with, and for one person as they were let in. Where the credential was renamed, entered anew, or narrowed since, somebody it names goes by another name, whoever sits in that thread is another, its title is another, the share changed, its owner left that thread and is back, or the one it is with was removed and is back, they are asked anew. What it is shared to are the ids, and once it is made it is with whoever sits there at each use.
- **Checked again as it is sent:** An allowed request that attaches a shared credential remembers its share and the revision it was at. As the request is sent (§4.9), that very share, its audience, and both seats are read again, and it is refused where any of them is gone or the share changed in between, even back to what it was. No other share takes its place, and the use, counted as it was allowed, is not counted twice.
- **Single owner:** A share never outlives its owner's standing, and only its owner can modify or revoke it. Shared threads cannot own shares.
- **Vault sharing restrictions:** A credential can be shared only when runs attach it to their requests as it is (an API key), it is not disclosable, and its destination names HTTP methods and paths below `/`: naming no path and naming `/` are every path, and neither is shared. An OAuth account, a bundle, and everything a run never sends are refused. Sharing a reagent, to run as its owner, is *(Not built yet)*. A share never discloses secrets.
- **Usage caps:** Daily caps apply per person and across all users combined. An omitted cap means unlimited; zero disables use.
- **What its audience reads of it:** Whose it is, what its owner calls it, its kind and its hosts (`share.list`), as they are when it is read, which the owner's card says before they sign. Its paths, its methods, its place in a request and its id are not told, and what it holds is read by nobody. A page has 32 shares, so that it is one frame with every host of each.
- **Owner visibility:** The owner can view how often each person used the share, but cannot read what it was used for.
- **The owner's account:** Closing it ends every share its person made. Once it was read longer ago than it is believed for, nobody uses their shares until it is read again, whether or not the owner's own work goes on (§4.7). The transaction of each use decides that by the time, so it waits for no poll.
- **Transaction-scoped use:** Every offer and use reads the share row, its current audience, its credential, and its owner's standing inside the active transaction, taking the owner strictly from that row and never from an argument.

### 4.7 Sign-in

Sign-in, invitations, device certificates, cryptographic proofs, and freshness rules are pinned to the test vectors: `sign_in.json`, `identity.json`, `directory_wire.json`, `device.json`, `device_cert.json`, `device_unlock.json`, and `login_directory.json`. Every session, every device and every signed card keeps which key it stands by. A passkey that is taken off its account ends what stands by it on the home's next read of the directory log.

- **One device codec.** `cyfr-device/v1`, certificates, proofs, unlock, and the login directory are `prima::device` ([Prima](prima.md) §3.6). Sanctum is the home's end and Prism's native host the device's, and both read that one implementation. Sanctum keeps what a home stores of a device: its key, whose it is, the passkey that let it in, its certificate, and its state. No account lists a device.
- **A browser** signs in on the account pages and exchanges the return for its session cookie (`sign_in.json`). Whoever was removed is told so (`removed`), and whether what they kept is still there, is being erased or was, whichever way they come: only once a key of their account has signed, and without who removed them. An account whose log does not follow is told as that and not as a wrong signature, since a log is public: `account_newer` where it has a kind of entry that this release does not know, for which the home has to be updated, and `account_unfollowed` where nothing does.
- **On a computer that isn't theirs** (`borrowed`) a person says so as they ask what to sign. The home keeps that with the question, so neither the browser nor the account's pages carry it along, and the session that the answer opens has a last moment (`at_latest`), four hours later. Until then it goes on with its pages: each word of one over its socket has it end ten minutes from then, which is written once a minute at the most (`People::is_open`), as a device's renewal does for what the device unlocked. So it ends about ten minutes after its last page is closed, which leaves time to sign something on the account's pages. Within those a browser that brings its pages back goes on with it, and not after. Where the home's clock was put back by more than a minute it is over, for good, as soon as it is next looked at, since by that clock it would go on for longer. `session.list` says when it is over at the latest. Any other session has its 14 days from the beginning, and is not prolonged by use.
- **A hello says which device it is, and not whose.** A device says hello with its public key, what it calls itself and what it may have brought, a setup token or an invitation, and proves the key by signing that it came here so (`device.json`). The home looks the key up among its own rows. It reads no account, writes nothing, tells nobody, and uses nothing up that was brought. A device that is let in goes on as by a renewal of its certificate. Any other waits, and hears why it is not in and that a passkey on that device lets it in, which is all it shows. Whose it was is not said, nor what it ended by. A home that nobody has set up answers a hello without its setup token with just that (`not_set_up`).
- **A device is let in by a passkey, there, and by nothing else** (`letting`), whoever's it is: somebody's who is new here, and one that is new to somebody the home knows, was removed, or was put out by a restore. The device asks for what is signed (`let_in`), with 32 bytes of its own app's. The home names itself as the device came to it, the device's key, those bytes, a number of its own, five minutes, and whether the device was removed here (`sign_in.json`). The passkey signs that, and the device says the answer. The home counts the try, finds the question it is of, reads the account, and holds the answer to both. One commit then takes the question, lets the person in, by what the device brought where they need it, and keeps the device with its key, its person, its name and that passkey. Whoever signed is whose the device is. One that is somebody's here already, in or out, is nobody else's.
- **From then on the row counts** and no account is asked which devices there are. It is read at each connection, each renewal and each session that the device opens, and as what it signed is settled, allowed and done. The device ends, and with it what was allowed once on it, as its person removes it here, as the passkey that let it in is taken off the account, by itself or as everything is replaced, as the account closes, and as its person is let in no more. Only a passkey brings it back, there. It comes back under the name its person knew it by, and what it calls itself since stands beside that.
- **What is asked waits in one memory** (`questions`), a browser's sign-in as a device's, and both are answered by one check and one commit (`Arrival`). It is this opening's alone and holds 1,024 questions. A question is good for its time and once. A device has one, the last it asked for, and it is the device's, not the connection's: one whose person took longer says hello again and then the answer. A wrong answer takes its question along. One that could not be judged, since the directory did not answer, leaves it. And no answer counts that was asked for before the home learned that its passkey was taken off the account, though the account lists it again, or that its person was let in no more. So neither order of an answer and a removal lets anything in that stays.
- **Whoever is signed in elsewhere is told of it.** A device that was let in raises a card that only tells (`News`, §4.10): its code, what it calls itself and when (`asked_at`, a time that each place says by its own clock), and that whoever did not do that removes it there and takes the passkey off their account. A host of Prism's removes the device from the card by `pairing.remove`, signed for as ever. The device itself has no such card, nor does any session of its, so it cannot put that away. Every other has it, one that is let in later too: whoever comes back on a new computer, after somebody else let one in, hears of that there. The card says that a device was let in, and neither that it is another one nor whose it is: a browser on that very computer may show it, and it may have been somebody else who used the passkey. It names the device it is of (`device`, its key and the name its person knows it by), which is on the key that removes it. It ends as the device is removed or let in anew, or after 30 days. And it is written down as what its person did (`device.let_in`), which nobody can call.
- **A device that is let in no more** is refused as any other that is not, by one refusal (`device_not_let_in`) that says nothing more, where it connects or renews its certificate. It says hello then, and hears with its key proved that it is no longer let in here, or that this CYFR was restored.
- **A session ends itself alone.** `session.end` takes the session it is asked in, by its name, and no other: another of the same person's is refused like one there is none of (`not_this_session`). Another place is signed out by `session.revoke`, and every one but the session it is asked in by `session.revoke_others`, each under its person's signature and on a card of whoever began it (§4.10). What was allowed once there and is not done yet goes with it, and stays where somebody signs out there themselves. The card names each place as its person knows it, by the device that opened it or as a browser, with the address and since when. Of the second it names ten, and how many more: whichever there are by the time it is done are ended. A paired device opens a session again by itself, and a browser can with a passkey, which both cards say.
- **A sign-in ends with its address.** Each session says at which address it was opened and lets in nobody at any other. As the home opens, and before anybody is let in, every session that was opened at an address this opening does not have is ended for good (`Sanctum::settle`, `ways.rs`): it is listed nowhere, and lets nobody in where the address comes back. An address is the home's as it is told of it (`ways` in `home.json`), whole, with its scheme and its port: behind somebody's proxy another port is another address, and a browser that came by one the home is not told of signs in again after each start. A name that a listener answers to counts by itself only where no address is told for it. By its link the home has one name for life while the link is on, and a link made anew leaves that as it is. What was opened at this computer's own names stays. A device stays let in and opens its next session wherever it comes to. An address changes only as the home is opened anew, so this holds whoever changed it, and also where the change was broken off and gone on with. It says nothing of an address that went and came back between two openings: the home never was without it. All of them end in one transaction, or the home does not open; it looks among the sessions that have not ended alone, however many have. Those whose time is over end with them, at whichever address, so that none goes on by a clock that is put back. It is a reduction like any other, so a file of before it is refused as an old one, and a declared restore has ended every session already, at whichever address.
- **`session.changes` says that the sessions of a person are others, and never which.** It is a projection of one empty item: as the stream opens, and again whenever they are others. A sign-in, a device that opens a session, and every end of one before its time raise `sanctum.session.changed` within the person’s athanor, in the commit that does it, so nobody hears of another’s. An end as the home opens raises none: nobody reads the stream yet. Whoever hears it reads `session.list`. Only the kernel of a page reads the stream, and no chat does. It ends with the session it is read in, and each look asks for that session again in its own transaction, so it never tells its reader of that end as a change. A session whose time ran out is no change: `session.list` leaves it out from then on, and the stream says nothing of it until something else of that person’s changes.
- **A native client** is let in by its device's channel, as above. `session.unlock` then issues the one-use ticket that its host redeems at `POST /auth/device/complete`. Who is signed in to the app itself is between its host and the account pages ([Prism](prism.md) §4.2), and the home takes no part in that.
- **Which home this is** (`whose`) is shown to whoever asks, at the start of each connection (`home_proof.json`). The key a home is known by, for life and at every address, is Teller's ([teller.md](teller.md) §4.10). Sanctum draws another for each opening, keeps it in memory, has Teller vouch for it, and answers by it. Teller's word lasts a day and the next is asked for after six hours, so a Teller that is silent for a while costs nothing: it is left alone for a minute, and the last word goes on. With none that is good the home answers nobody which one it is.
- **How the home is reached** (`ways`) is where a browser opens it, as its description says ([cyfr-host](cyfr-host.md) §3.2), and the link that `cyfr-link` brought. Each device that is let in is told all of it, with when it last changed, so that no older word replaces a newer: a restored home begins later than its snapshot said, and leads nowhere until it knows where it is reached. Whoever makes an invitation or expects a computer gets a link for each way that is on. A link that is gone for a moment, as while `cyfr-link` starts again, is no change. No way that leads to the home's own computer is told.
- **Who reaches the home through the link** (`link`) is read from its rows at each request, by the installation that `cyfr-link` names:
  - **One that is listed** reaches all of the home, for as long as its person and the device it is listed for are let in. An installation is one person's, and that device's of theirs that was let in through it last. A device has one installation, the last it came through.
  - **It is kept as its device is out,** because it was removed, its passkey was taken off the account, or a restore suspended it. Whatever else is open, it may then ask which home this is and say a device's hello, and nothing else. So whoever holds that computer comes back in there by a passkey that the account has by then, and nobody has to open anything. While its account is closed it counts as a stranger's, from when the home has read that, and it is kept again should the account be open again. Once its person is let in no more it is listed no longer.
  - **No device of anybody else's is let in through it.** Whoever answers for one with a passkey of another account there is refused before any directory is asked of that account (`installation_anothers`), and is not told whether the home knows them. Two people may use one browser, so somebody else may sign in at one there. An installation says how far whoever comes by it reaches, and never who they are: they are that by their own session. It stays its person's, and goes as their device does.
  - **The door for one person's computer** is opened for ten minutes by that person (`pairing.expect`), by an administrator for them (`door.expect`), or on the server (`cyfr access link expect`, [cyfr-host](cyfr-host.md) §3.1). While it is open any installation may say hello, since a hello does not say whose the device is. So an open door is for whoever may come in by themselves, and lets nobody in: each needs a passkey, and the home looks at whose it is as that is used. A device of that person's comes in. So does somebody new whom a rule of the home's allows or who brings an invitation, whomever the door was opened for. One of anybody else the home knows is told that none is expected (`device_not_expected`), but while an invitation is open, which opens the link to theirs too. The first of theirs that is let in closes the door, as do the ten minutes, whoever opened it, and a home that starts again: it is kept in memory alone. Whether it is open still is asked in that same commit, however long the passkey took. While it is, `pairing.expected` tells that person so, since when, and whether they, an administrator or whoever runs the server opened it. No name is told: who administers the home is told to administrators. An administrator opens it for somebody who is let in here and for nobody else, six times a day at the most, and nobody but the person puts its end off. Each who opens it does so by their own word: an administrator is told nothing of a person's own opening and ends none, and the person ends them all. A device that comes by an installation of its person's, or at an address of the home's, needs no door and closes none.
  - **A new link** comes with a new tunnel key, or with another relay, which leaves the key. The home is told where its tunnel is about to be (`link-moves`), and tells the devices that are connected before the old one ends. It counts a device among those that have it once that device says so of this very link (`has_ways`), by whichever of its channels. Any other hears of it at an address of the home's, or its person gives it the new link. What lets an installation in is its own key, so each that is listed is so at the new link too.
  - **A stranger** is refused, but while an invitation or a setup token is open, or somebody's computer is expected: then it may ask which home this is and where accounts live, and say a device's hello, and nothing else. There are 16 such installations at once and 8 connections of theirs, 2 for each, which asks 30 times a minute at the most. One that is kept is none of them: it has 2 connections of its own to say hello by, whoever else comes. Either leaves after 30 seconds where its device is not let in by then. It may come again, says hello by the same key, and what it was asked is good for as long as it was.
  - **A device that waits** keeps its connection for a minute, and for five from when it asked for what its person signs, or for as long as the link leaves it there. It says nothing else meanwhile. Of one device the connection that began last counts. Each is numbered as the first thing that is done for it, whichever way it came, so nothing that is read for it makes it later, and one of which nothing comes holds off none. By which installation a device comes goes by that order too, also where it says so over a channel at an address (`tunnel`): what is heard of an older connection, after a later one has said another, is refused (`came_again`), and nothing of it is written.
  - **A setup token** that nobody has used opens the link for an hour after it was made, since through the link whoever has it comes from anywhere. Where nobody is set up, any number may come so, by a device's hello and nothing else. Where people are there already it opens as an invitation does, to as many strangers: it is the way back in where no administrator is left. That it is open lets nobody in, and what makes an administrator is the token itself. At the home's other addresses it stays good, and `cyfr setup-link` makes another.
- The home polls the account directory log of every admitted person who is paused or whom something here stands on—a live session, a device that is let in, a standing that acts, a live share, an invitation nobody has used, or the live OAuth client an administrator keeps—every 5 minutes by default (optional shorten-only `account_poll_ms` down to 2 s in `home.json`, `hosted: false`) through `DirectoryTransport`, verifies every entry itself, and rejects any log that is shorter than or forks from the head it already holds (preserving monotonic `read_at` timestamps on equal heads). Reading new entries past the held sequence records every `remove_key` and `recover` transition, so a passkey removed and re-added between polls—or one relisted by a recovery—still ends the sessions and devices it had let in before that transition, and every answer it is asked for before it.
- **Names.** An account holds one name at the registry beside its directory (`directory_wire.json`, `handles`), and `sanctum_names` keeps what the home last read of it.
  - **One queue, one question.** A name is due when its person may be seated, the home follows their account log at that moment (whoever the directory is polled for, above), and the registry never answered of them or answered 24 hours ago or longer (`names::LASTS_MS`). The `sanctum.names` task looks when the home starts, when a session opens, and at the directory poll interval. A looking lists at most 100 due people (`names::MOST`), whoever was asked of longest ago first, and asks the same question of each again at the moment before its request: whoever left, or is followed no more, is not asked of and keeps the stored name. Nobody else is told to the registry. Any two requests are at least one second apart (`names::PACE_MS`), also from one looking to the next. A request without an answer, a refused or malformed one among them, leaves the stored name, puts its person last in the order, and holds up nobody behind it; after three in a row (`names::GIVES_UP`) the looking ends and the task rests a whole interval, whoever comes in meanwhile.
  - **Who comes in.** Every commit that opens a session, `Arrival::lets_in` for a browser or a device and the redeeming of a device's ticket, has the name of its person count as never answered where the home has none for them. So they are due at once, and stay due until the registry answers of them.
  - **What counts as an answer.** `DirectoryTransport::name` answers the registry's bytes with the host that was asked, or that the registry refused with `404` and the code `HANDLE_NOT_FOUND`, which alone takes a stored name away. Sanctum keeps a name only from an answer with exactly the `cyfr-handle/v1` fields that names that host as its registry, the asked account as its identifier, a directory address that reads as one, and a name of the registry's shape (`registry_wire.json`, `answers`). Everything else, a bare `404` among it, leaves the stored name as it is.
  - **Who is listed.** `shared_thread.everyone` tells everyone the names of whoever is let in. `athanor.get` tells its caller their own name beside who they are, from the same reading, and whether the registry has answered of them yet (`name_read`), so that a host can say who is signed in without reading everybody and never says of a newcomer that their account holds no name. It tells them who invited them too (`invited_by`), a person by their id, whom they name as they name everybody (`shared_thread.everyone`): the home keeps that of whoever comes in by an invitation (`sanctum_people.invited_by`), and says nobody where that person is let in no more or their athanor does not live. Beside that, who administers the home it tells to administrators alone ([SECURITY.md](../SECURITY.md) §2.2). The account of whoever is signed in is told to the kernel alone (`session.whose`, `kernel_only`), which says them by it on the host's line; no page reads it. `door.list` tells an administrator the name of each person the home knows, as it last read it, so that they know whom they let back in or erase, and the card of a change to one of them that is signed for says that name, with the account beside it where two had the same. The card of a share calls whom it is with by the names everyone reads, to its owner alone, and so does a card that asks before something is said or a file is offered in a shared thread: it tells whoever is asked who reads there and whom the file is to, where their page or the chat it was begun from shows the card. No other operation and no stream says one, and where a shared thread's title stands (`SharedThreads::title`, which `tiles.changes` hands to a canvas) there is what someone wrote, or "Two people" for a pair nobody titled: neither a name nor an account. It answers the id and name of everyone who may be seated: admitted, with a live athanor, the test `shared_thread.add` and `shared_thread.pair` apply (`live::whose`). An account its directory closed stays listed, with the name last read, for as long as the home admits it; a directory that cannot be reached changes nothing. Neither it nor `shared_thread.list` nor `shared_thread.people` answers anybody's account identifier: seats are told by id. A name is never an argument and never decides a call.
- If the directory remains unreachable past the 24-hour freshness window (optional shorten-only `account_freshness_ms` down to 10 s with `freshness >= 3 × poll`), a person with any public session or device pauses all work (except authority-reducing operations, and ending what goes on) until the directory is read again, while a person who has none, or whose sessions and devices are strictly local-only, pauses what others reach (API keys, paired chats, webhooks, and what they share) and continues local loopback sessions, schedules, and feeds. Local-only is what came to `localhost`, a name below it or a loopback address (`prima::net::is_this_computer`). The name a home has by its link ends as those do and is none of them: it is the tunnel's listener's alone. What a proxy passed on is taken at none of them ([emissary.md](emissary.md) §4.1).
- When the configured account directory answers HTTP `410` with bounded JSON `{"error":"gone"}`, Sanctum atomically closes the person's active access in a single control transaction (ending sessions, devices, live work, every share they made and every one made with them by name, every unused invitation they gave, every call they signed for or allowed once that was not made yet, and every provider sign-in they had begun, setting `paused = All`, `read_at = 0`, and `closed_after` to the home's last outbox record, and refusing cached-key fallback everywhere including localhost). A closed account administers nothing: it is left out of administrator counts, and an OAuth client its person stored serves nobody while it is closed. An unsigned `410 {"error":"gone"}` can end access, never grant it; an in-flight reading closure counter published via `WriteTx::after_commit` ensures overlapping pre-closure readings, concurrent first admissions, and stale WAL reader snapshots cannot reopen the closed account. If the directory later serves a valid signed log for the account, a fresh verified read heals the closed state (a deliberate choice instead of an irreversible local tombstone). `closed_after` stays: work whose record is no later is over, and no reading, no restart, no late delivery and no clock takes it up again. `Sanctum::may_go_on` says so of what would begin, and every entry on the claim of a turn, a run, a session of a program or a build asks the same of what asked for it, before it asks whether the account can be read just now, so that what is over is told as over and does not wait (`ExecutionFences::asked_by`).

### 4.8 Channels

Paired chat channels follow a four-step lifecycle:

1. `channel.pair` (`replay: never`, requiring fresh confirmation) mints a standing of kind `channel` in state `Suspended(unpaired)` and a single-use pairing code stored exclusively as a SHA-256 hash, valid for 10 minutes and at most 5 tries. Calling `channel.pair` again for the same person, platform, and bot atomically replaces and invalidates any existing pending unpaired standing/code in the same commit (leaving already-paired channels untouched), so at most one pending code is live at a time. When a pending code expires or exhausts its 5 tries, the unpaired standing ends so bridges stop carrying it.
2. Emissary verifies the platform's signature and calls `Channels::redeem(platform, bot, external user, code)`, committing the binding, activation, and redeeming platform message ID in a single transaction (so replaying the pairing update never starts an Aqua turn). Re-pairing the same `(platform, bot, chat, user)` atomically ends any earlier paired channel for that same chat so messages are never duplicated.
3. Incoming messages arrive as `Caller::Standing` for the person who paired the channel and route to **their own** Aqua. A channel is one person's private chat with their own athanor; an unpaired sender yields no caller.
4. A chat goes by the tokens it was paired with only as its bridge uses them, which is asked at each use ("Where it goes in a request", §4.9). `channel.list` says `token_unfit` of one that is active and silent for that: the token ended, waits since a restore, or was replaced by one that goes elsewhere. Once it is replaced by one that fits, the chat goes on by itself.
5. Each channel kind enforces a constant permission ceiling ([Security](../SECURITY.md) §10), checked at step 6 of admission and, for card settlements, against the table in §4.10.

### 4.9 The vault

Sanctum owns vault metadata, sealed envelopes, and intake coordination, delegating all cryptographic operations to Teller:

| Operation | Behavior | Teller call | Fresh confirmation |
|---|---|---|---|
| `vault.intake` | Answers `{home, athanor, kid, public_key}`: Teller's current intake key, and whose vault a secret sealed to it goes in. A host asks for every seal | `hello` | No |
| `vault.put` | Takes `{entry, revision, name, kind, provider?, client?, destination?, placement?, disclosable, sealed: {kid, enc, ciphertext}}` in one call; creates an entry or a new revision, committing the envelope and row together | `seal` | `credential_entry` |
| `vault.providers` | The providers the home has a client at, which is where an account can be connected | None | No |
| `vault.authorize` | Takes `returns` (`browser` or `native`) beside the entry it connects, and answers `authorizing {entry, url, expires_at}`. Starts a provider grant, which the callback completes to create or update an OAuth entry (below) | `exchange` | `credential_entry` |
| `vault.update` | Renames an entry, sets a default, or **narrows** what it is bound to: its destination, or whether code may see it, which it only turns off | `rewrap` when narrowing | No |
| `vault.revoke` | Ends the entry, its shares, all standing answers naming it, and every card that asks to use it, a borrower's among them. Nobody answered those no: whoever asked asks again, and is told that no credential fits | None | No (`reduces_authority`) |
| `vault.list` | Returns vault entry metadata, with whether each can be shared as it is or once it is narrowed (`shares::shareable`, the rule `share.create` refuses by), and of one entry all of it: a client's ID and addresses and an account's scopes too; no plaintext read-back operation exists | None | No |

`vault.intake`, `vault.put`, and `vault.authorize` are `kernel_only`: only a trusted host's own code calls them, from its secret page ([Prism](prism.md) §4.7).

- **The trusted host's own page seals.** The same code does on both hosts, for every kind a person can enter, and `teller_intake.json` holds it to the message ([Teller](teller.md) §4.3). The host generates the entry ID upfront so it knows the complete binding before sealing.
- **The binding is not the arguments.** `vault.put` rebuilds the binding **from the call's own arguments**—`entry`, `revision`, `kind`, `destination`, `placement`, and `disclosable`, with `home` and `athanor` as the home itself knows them, `Destination::nowhere()` for what is sent nowhere, and `oauth` from `client` for an `oauth_client` alone—and sends both to Teller. `name`, `provider`, and `client` are arguments alone. If what the host sealed for and what was sent differ by a single byte, Teller refuses to open it.
- The confirmation preview carries the binding digest, ensuring what the person signs, what they saw, and what Sanctum stores are identical. The card calls it what it is of, the limits sealed with the secret: the name, the provider, and a client's sign-in page are signed for and are not in it.
- A card says the paths of a credential as they are matched: each path and all below it, however it was spelled, and every path as soon as one of them lets every one through. What a run is always allowed is said as what its manifest and the credential both let through (`Destination::both`): hosts, methods, and paths.
- **Leave is for a credential as it was entered.** A standing answer and an answer for one use, a run's and a turn's alike, hold for the credential their person was asked about. One that was replaced, narrowed or connected again since is another: a call that was let out with the one before is refused, and the next asks anew. An account whose tokens were only renewed is the same one, unless its provider lets it do something else since: whoever has leave is refused as its token is handed over, whichever call renewed it, and its person is asked anew. One rule holds both kinds of leave: what the credential is bound to, what it may do and when its person last entered it.
- Replacing a secret creates a new revision of the same entry under the same binding, unless the person also changed what it is bound to. An `oauth` account is replaced by no `vault.put`, which is refused before its person is asked to sign and again in the commit: it is connected again.
- **Where it goes in a request.** `placement` is the one place a credential goes in (`prima::placement`), and the card shows it as it is bound. What the home sends with its requests says one (`placement_unsaid`): an `api_key`, whether or not code may see it, a `chat`, a `registry`, and an `oauth` account. A `bundle` and a `signing` secret, which are sent nowhere, and an `oauth_client`, whose secret Teller sends itself, have none (`placement_refused`). A credential fits a run's line only where the manifest has it go in that very place, and a tool server, a program's provider, a registry, and a chat's bridge are each given only one that goes where they read it, at every use. What is refused for that names the place that is needed, and has its person give the credential again. One stored to go elsewhere in a request ends its shares, as one stored to go to another address does.
- **A rotated intake key.** `vault.intake` asks Teller each time and keeps no answer. Sanctum decides nothing by `kid` itself: it hands every `vault.put` to `seal`, and [Teller](teller.md) §4.3 says how long a message opens and what becomes of one that comes too late.
- **An `oauth` entry is never sealed by a host.** Teller seals what it redeemed.
- **Asked again as it goes out.** A run's request waits between the yes to it and its sending, for a renewal and for its host to be looked up. The transaction that records it as sent asks `Cards::stands` whether what was allowed may still be attached, a person's own credential and a shared one alike: it is live, nobody entered it anew, authorized it again, or narrowed it since, its provider lets it do what it did, and a share it was allowed by stands as it was (§4.6). An account whose tokens another call renewed meanwhile, as the same, goes out with the new ones. One that could not be renewed, because its provider could not be asked, goes out with the token it has if the request is over before that ends (`Vault::renewed_for`, `Allowed::lasts`). Where the provider may have been asked in that attempt, it does not go. What an earlier renewal came to is not kept: the next request tries again, and its token goes for as long as it lasts where the provider cannot be asked just then. What may be spent by that is what renews the token, and not the token. What a program or a tool server sends has its leave given anew in the transaction after the lookup, and a registry's is given for each request.
- **What each kind is for** decides what is stored of it. Anything else is refused before its person is asked to sign:

  | `kind` | Where it is sent | Whether code may see it |
  |---|---|---|
  | `api_key` | Where its person says, attached to requests | As its person says |
  | `bundle` | Nowhere: no request is given one | Always: that is what it is for |
  | `chat`, `registry` | Where its person says | Never |
  | `signing` | Nowhere: signatures are compared with it | Never |
  | `oauth_client` | Where its provider trades it | Never |

- **The card says what becomes of it.** A `vault.put` shows who can read what is stored: nobody, or code its person allows on a card, which can send it anywhere that code may reach, whatever addresses it is bound to. A client's card says that it serves everyone in the home. An account's card shows the client's sign-in page, the address its tokens come from, and whether its person or an administrator set the two, and is bound to that client as it is: it holds for no other, and not for the same one once it was changed.
- **A replacement shows what stands there now.** The card of a `vault.put` or a `vault.authorize` at a later revision names the credential whose place is taken, and says what becomes of it: CYFR no longer uses the old secret once it is done, and code that read it may still have it; an account stays until its person has signed in. It shows each thing that will be otherwise as it was until now, kind and client included. It says where the credential was held back since a restore and is put in use by this, where it is used first no more, where what is shared of it ends, and how many accounts have to be connected again because their client is another. It holds for just that, as every confirmation does (§4.10). A name is compared as it is kept, and not as a card can show it. For an account that is the callback's last write as well: one that was renamed while its person was at the provider's page keeps its name, and the sign-in is refused. It is refused too where the client that was signed for changed or serves nobody by then.
- **What has it goes on.** The card names each tool server and program that has the credential, with each way it uses it, and the one signature gives it the new one for that use: it goes on, a program goes on only where the new one may be sent, or it stops, because the new one is of a kind that cannot serve it, goes elsewhere in a request than it is read, may not be sent where a tool server is, leaves a program no model to ask, or has no such field: a bundle has to be asked for one by name, and a key is one secret. What the card says stops is given nothing, and its yes ends: whatever goes on, and nothing else, is opened with the new one. Which fields a bundle has is sealed with it, so of one the card says that it goes on if the new one has that field. The card holds for the very tool servers and programs that it names, as their person signed for each: one that was changed since is asked about again. Of a program's key the card says what the program can ask with the new one, and what of that it could not before: what it asks is its owner's to say, as it is where a tool server is (`Definitions::signed`), and one function says what of that a credential may go with (`deck::asks_with`), for the card, for what is kept, and for what is refused. It answers for what the credential is; whether that is in use now is asked beside it, in one place, for whatever is given one (`deck::own_entry`). More than 64 of them, servers and programs together, or more than 64 ways that come to one end, are refused before the card, and so are fewer whose names are more than the card holds beside all else it says. A narrowing by `vault.update` asks for each again.
- **Webhooks and chats go on by themselves.** A webhook whose senders sign with a credential and a paired chat that goes by it name the credential itself, so the signature gives them nothing. The card says which go on, where all that each goes by serves it then, and which stop, a webhook by its title. It names as many as it has room for and counts the rest, is bound to every one of them, and is refused for no number of them. One that lacks something else either way is on no card: nothing changes for it.
- **Nobody signs for what the vault refuses as it stands.** A revision that is not the next, a name that is taken (a name in upper case and in lower is one, as a manifest that names a credential reads it), a client that no administrator stores, an account at a provider the home has no client at, and more scopes than a card names (64 of 255 characters, 2,048 in all) are refused before a card is raised, and again in the commit. A provider that allows an account more than that connects none and renews none: its person connects it again.
- **Used first.** Making a credential the default takes that from those it can stand in for, and from no other: one request can go with both, by its host, method and path and in the same place of it, or code may be shown both, or both are the home's client. Both say the same provider, or neither says one. A credential that is narrowed in the same call is compared as it is narrowed.

**Provider grants.** `vault.authorize` connects an account its person signs in to at a provider. One shape serves both hosts, pinned by `oauth_return.json`, and the provider's registered redirect is the home's own `/auth/oauth/callback` at the address they are signed in at ([Prism](prism.md) §4.8, [Emissary](emissary.md) §4.8). Whoever is signed in by the home's link is sent back to an address of the home's that a browser opens, since nothing answers on their computer at the name it has by its link; where the home has none, that is refused before a card is raised (`no_browser_address`):

- **What the pending grant holds.** Its person, the `session_id` that asked, the entry, the provider client, the digest of what its card said of the account that is there, and its expiry, 10 minutes after it was asked. `returns` is said by `state` alone.
- **`state`** is `n.` for a native grant or `b.` for a browser one, followed by 32 random bytes as 43 characters of unpadded base64url: 45 characters, none of which a URL escapes. Sanctum stores its SHA-256 hash, and it is good once.
- **PKCE.** Teller makes the verifier at `begin` and never releases it; the provider URL in `authorizing` carries only the challenge ([Teller](teller.md) §4.5).
- **What the callback checks.** `POST /auth/oauth/callback {state, code}` arrives under a session. Sanctum requires that the posting session is the session that asked, that the grant is pending and unexpired, and that the `state` is unused. Anything else is refused, and the grant stays pending until it expires. One transaction finds all of that so, with the session still standing, and spends the grant. Only then does Teller redeem the code with the verifier. A grant that was asked for since, for the same entry, stands: what the older return comes to is dropped, and the account is as it was until the newer one is brought back.
- **A grant is bound to the session that asked.** A return posted under any other session, a new one of the same person included, completes nothing, and the grant expires unredeemed.

### 4.10 Cards

A **card** is CYFR asking a person to decide something only they may authorize, or telling them something that they must not miss (`News`). `sanctum::cards` is the sole owner of every authority-bearing card: it raises them, stores them, streams them, enforces who may settle them and how, and settles them. No other crate or screen may implement a separate authorization prompt.

| Kind | Raised by | Question asked |
|---|---|---|
| `Line` | Opus (for a run's guarded host call), Aqua (for a turn's guarded step), or Canvas (an `aloud` line for a turn's batch that would widen a shared thread's audience, §4.11) | May this call proceed? |
| `Ask` | Opus (when a reagent calls `ask`) | May the reagent perform the specific action it describes? |
| `FreshConfirmation` | Gate (at step 8 of admission) | Sign for this sensitive change. |
| `News` | `Foundation::restore`, and Sanctum as a device is let in (§4.7) | None: it tells its person something, and is dismissed. |

These four are every kind there is. `contracts/authority.json` names who raises each, and a surface shows a card of no other kind.

Every card follows one lifecycle state machine:

```
 raise ──► Open ── settle ──► Settled(verdict) ── used once ──► Spent
             │                     └── allow always ──► a standing answer
             ├── its deadline ──► Expired
             ├── its asker is gone (run, turn) ──► Withdrawn
             └── nobody is watching ──► Left ── settle ──► Settled
```

- **Commit before stream:** Raising a card commits its row inside the requester's transaction and emits the `sanctum.card.raised` signal. The `system.cards` stream on the system lane reads those rows and delivers them to every surface that person has open; surfaces connecting later catch up from the open rows.
- **Card payload and untrusted text:** A card holds its kind, owning person, requester, digest of what is asked, a preview of at most 32 labeled facts of at most 512 characters each, revision, and deadline. Prompt wording comes strictly from the catalog or manifest; external text lives in a dedicated untrusted field and is rendered inert.
- **What is asked is shown whole:** The arguments of an outside tool, what a schedule or a feed starts with, the shape a feed's results hold to, an entry's changed defaults, and what is said where others read stand on the card to the last character, in as many facts as they take. So does the name of a tool, the path of a file or a folder, and what "Always allow covers" says: whatever the catalog admits as one of them can be asked about, up to a path of 1,024 bytes. One function writes all of it down, `cards::spelled`: a text stands as it is read, in the usual spelling of its letters (NFC), with what nobody would see in it spelled out as a code, and so with a space at either end. One that is itself spelled otherwise says so behind it, with the last letters of its digest. So two that read alike and are not the same never stand on a card, or in an answer for good, alike. What is asked about, compared and kept is always the text itself. The list of what nobody sees (`prima::words::is_unseen`) is for showing and no reason to refuse a name; what ends a line, or has what is around it read in another order, is in no tool's name and no line of a reagent's, and is refused before anybody is asked. A text that takes more than one fact says so in the label of each that goes on ("File, continued"), so one never reads as two, and a chat is shown all of such a text or none of it. A file offered from a turn stands there by its whole path, each by itself. What a turn does to something that only an id names, a schedule or a note into a thread of its person's, is said there and in the answer for good by what that is called too (`Doing::Operation`, `called`), and the answer is for the id, whatever it is called later. What a reagent would do is bounded by what it wrote, 4,096 characters, and has room for 6,144 once it is spelled out; an answer for good is asked before the room on a card is. Where the card has no room for all of it none is raised, and the caller is refused as `line_not_shown`. A standing answer lets such a call on, since it is for whatever the tool is called with.
- **What a write would leave in a file is read on its card** (`sanctum::writes`, `Card.writes`), whether a turn or a run writes it. The home makes it of the very bytes that the card's digest is of. A text stands there line by line as the letters it has, and where there is a file already, so do the lines that are removed, with three that stay on either side of each change. 65,536 bytes as JSON writes them, in 600 parts, are the most, since a card is carried in one frame of `/sync` whatever it shows. What is written goes before what it replaces: where there is no room for all that changes, what is new stands first, as much as fits, and then of the old what there is room for. What changes comes before what surrounds it: the lines that stay have what room is left by all of that, the nearest first, and one that does not fit is folded to its count. What is not seen there is said beside it (`beside`): how many characters of each are not shown, how many are invisible, letters in an unusual form, other line endings, a last line that is not ended, and what is written where that is not text. Where nothing is compared it says why, of the side it is so of: the new text is too large, or the file there now is, is not text, could not be read, or is another each time it is looked at. That keeps nobody from writing over it. A surface shows all this right above the answers. Of what is only added to a file nothing that stands before it is shown or read: the yes is for adding it at the end, whatever is there by then. No card of a write is raised without what that would leave (`WRITE_NOT_SHOWN`): whoever asks is told so as the card is to be raised, and only then reads the file that is there, for the person alone and at the revision that the card is held to. So a write that is allowed already is made without any of this, whoever asks is told nothing of the file and has not read it, and with another file there by then the question is another. None of this is part of what is asked: a yes is to the bytes, and *Always allow* says what it covers as it does of every line. A chat is told the title, and that the rest is shown in CYFR alone.
- **What is kept only while a card waits:** A fact its asker marks as passing (`FactKind::Passing`), which the path of a request is, goes from the card's row as the card is settled, expires, or is withdrawn. So do what an ask would do and what a write would leave in a file, which goes too where the run that asked is over: nobody can allow that run anything. Whoever reads that change is told none of it, and no decision, answer, notice or log has it. A backup or a replica that is taken while a card waits holds what is on it, as it holds everything of that moment.
- **What is not shown is said:** A card that leaves out something of what is asked says so in a fact of its own (`Fact::hidden`), on every surface. Its person allows that in CYFR, where they can look into the run. In a chat *allow once* is neither among its verdicts nor taken at settlement.
- **In a chat, in one message:** `prima::chat` says what a platform is sent for a card and what one message of it with buttons holds (`Platform::text`, `card`, `holds_card`), for the bridges and for Sanctum. Whether one message holds what a card asks is of the card alone: whatever its person lets the chat answer since, and wherever they are signed in, a revision that it was shown stays what it was. The line that says what CYFR is for, how long the card may be answered (`Below::left_ms`, in whole minutes of what is left as it is sent) and its address stand below what is asked, and go with a card that has room for them: the address goes first, then the time. A card that takes more may arrive in part, with its buttons and without what they answer. Such a chat is told what is asked as far as one message holds it, that there is more, and where it is answered; *allow once* is neither among its verdicts nor taken at settlement. An external channel has no platform here, and splits nothing of ours.
- **What a change of a definition shows**: What the change adds stands first, each part of it whole and apart from the next. Then come the rest, with what leaving an argument out allows said as well, and how each part that changes stood until now. What stays or stood may be shortened to one fact; what is added never is. The thing's owner says all of this for the revision the change was made from, through `Definitions`, and a change it would refuse is refused before anyone signs. A credential its person took back, or changed, is given again only by a card that says so. Each credential the change gives stands there by its name and its ID, with what it is given for: the variable and the field that is shown there, the provider and the address, or the server's address. The signature gives the program or the server what its card said, and nothing else: as the change is made, Sanctum writes the same line of what is asked for now, by the functions the card was written by (`cards::credential_shown`, `cards::credential_sent`, `cards::one_of_several`), and looks for all of it where the card has that: a server's address and its credential stand each in a place of its own, and what is said anywhere else is neither. So of two credentials of one name only the one that was on the card is given. Of each, the card is held to how that stood then: which secret its person entered or which account they authorized, and all they said of it. An account whose tokens were only renewed stands as it did.
- **A confirmation holds for the thing as it was shown.** The card of a change to a definition, of a credential that takes another's place, of an account that is connected and of what is shared keeps one digest of how all that stood then, what it said and what it cannot show as it is kept. The digest is compared as the call is let in: a card that waits for what is another thing by now is withdrawn, one that was signed for it lets nothing on, and another card is raised for what is there. It is compared once more in the transaction that makes the change, which writes nothing where it is another.
- **What is removed takes its cards with it:** As a definition is removed, each confirmation that waits for it is withdrawn, and one that was signed and not used lets nothing on (`Cards::removed`).
- **Single settlement operation:** Any card settles via `system.settle {card, revision, verdict}`, with `signed` beside a *sign*. The first settlement wins; a later attempt returns `conflict` with the recorded verdict.
- **Strict ownership:** Only the person who owns the run, turn, or change may settle the card (for a shared resource, that is its owner). Nobody else—including an administrator—can view or settle it.
- **What only takes away is asked of whoever began it.** A confirmation of an operation that only takes authority away keeps who alone is asked it (`asked_of`): the device it was begun on, whichever session of it answers, or the one session of a browser that no device unlocked. It is in nobody else's stream, and whatever anybody else does with it finds no such card (`deck::is_asked_of`): it may be the very device that is to go ([Security](../SECURITY.md) §6.2). The decision of a call that waits for such a signature, and of an answer to such a card, is written down as any is, and keeps the card (`Alone`): `decision.list` says it to its beginner alone until that card was used, was called off, or ran out (`CardRow::goes_on`), and then to everyone of theirs. Nor does a number or a place show it that is left out: what a person is told everywhere has places a fixed step apart, among their decisions and among the changes to cards, and what one alone is told has its places between those. Each device or session that is told something alone has a row of its own there: a place goes on from the last that this one was told, and never from another's (`tables::place_alone`), so that whoever asks for something of their own again and again, and compares, learns of nothing that was asked between. The step is drawn, since a place is one change's alone and those rows lie beside each other. Whoever else asks for the same change is asked on a card of their own.
- **One action, one card:** A person is never asked twice for the same action by the same device or session.
- **Whoever hears that a card is over hears where, and how things stand.** A card that was answered says on which device, in a browser at which address, or in which chat (`answered_on`), by the name its person knows it by. A confirmation that nobody signed, called off or out of time, says how things stand now (`undone`): whether the device is let in, read as it is told, since another card may have done the same meanwhile, and otherwise that nothing was changed.
- **A card of a device begins with its code,** by which its person finds it in the list wherever it is not let in, and which its own app shows (`prima::device::shown_code`): the first 16 hexadecimal digits of its `kid`, in groups of four (`device.json`, `codes`). It has the whole key under it: what a device calls itself stands for neither.
- **The card that removes a device says what stays.** It names what that had let in, up to five by name: only a key that is gone from the account takes with it what it had let in (§4.7). And it says in how many other browsers its person signed in themselves: the home does not know on which computer a browser is, and the card says so.
- **A card that only tells may be kept from a place** (`kept_from`): the one it tells of. It is in no stream there, and whoever settles it from there finds no such card. Each change of it takes a place as what everyone is told does. So the one it is kept from finds a place left out as it is raised and as it ends, and learns no more by that than that its person was told of it. Every other place puts it away for itself alone (`put_away`): there it was dismissed, and everywhere else it waits as it did, for whoever let that device in may be signed in beside it.

**Who may settle what.** `contracts/authority.json` lists every legal `(card, surface, verdict)` triple. Anything absent from the list is refused here and nowhere else:

| Card | Prism: the system surface of either trusted host | Chat channel | API key / `cyfr` CLI |
|---|---|---|---|
| `Line`, neither `secret` nor `once_only` | deny, allow once, allow always | deny; allow once if its person enabled that for the channel | deny |
| `Line`, `secret` | deny, allow once, allow always | deny | deny |
| `Line`, `once_only` | deny, allow once | deny | deny |
| `Ask` | deny, allow once, allow always | deny | deny |
| `FreshConfirmation` | cancel; sign | cancel | cancel |
| `News` | dismiss | none | none |

**A version that nobody chose asks on `line_once`, whatever it asks.** `cards::Code` says who asks: the manifest of the very version, and the tool it is, by which every standing answer to it is kept and found. A version that was never chosen names no tool. `contracts/authority.json` (`unchosen`) has the card its lines and asks are answered on in place of their own, a chat may only deny it, and *allow always* is refused as `version_not_chosen`. As a version is chosen, the cards that wait for any version of its entry name the tool that is now, or none, at another revision and in that transaction (`Cards::chosen`): those of the chosen one take *allow always* as any does, and those of a later one do no more. The standing answers of a tool of which no version is chosen any more end in the same transaction, and as the entry is switched off or removed those of every tool that has a version of it do (`Cards::ends`). The rule and its reasons are [Security](../SECURITY.md) §6.1's.

**`once_only` is a restriction on a `Line`, not a kind.** A turn's call to an operation whose `turn_card` is `once_only` raises a `Line` that carries it ([Contracts](contracts.md) §3.2). Such a line is never answered *allow always* on any surface and leaves no standing answer; only Prism may allow it, once; and a chat channel may only deny it, whether or not its person enabled *allow once* there. `entry.activate` is restricted the same way where the entry is a scroll, and is a line like any other for a reagent or a tincture: `contracts/authority.json` names the operation and the entry kind (`once_only.entries`), and a line that names no entry is held to the stricter rule ([Security](../SECURITY.md) §6.1).

The browser host (the kernel document) and the native host (`prism-host`) are one surface with one row of verdicts: a session and a device certificate answer alike. Whenever a chat channel or API key cannot settle a card, Sanctum provides a link to a surface where the person can. Surfaces render cards and relay verdicts; a surface displaying a disallowed button gains nothing but a refusal. Sanctum holds this ceiling whatever a client sends.

**Who signs.** A *sign* carries a signature over the card's stored record (`confirmation.json`). The native host signs with the device key, after its own presence check for that one decision, and the home checks that by the key it keeps of the device. For a browser the account pages sign, with the person's passkey. A browser session alone signs nothing ([Prism](prism.md) §4.6, §4.9). The card keeps which key signed, and that key is asked about again as the change is allowed and in the commit that makes it: a device that is let in no more by then, or a passkey the account lists no more, has signed for nothing.

**Inside Prism, a host settles cards and the application cannot.** A host's own calls and the calls it carries for the application reach the home over the host's one socket, so the home cannot tell them apart on the wire. Instead, `system.settle`, `system.cards`, and every operation taking a secret, a sharing audience, or a channel pairing are marked `kernel_only` in the catalog, and each host refuses to carry a `kernel_only` name from the application, from a generated list embedded in it ([Prism](prism.md) §3.1, §4.7; [Contracts](contracts.md) §3.2).

**While storage is depleted,** a card can still be denied or canceled, and a signature is accepted for a change that itself reduces authority. Nothing else settles ([Arca](arca.md) §4.6).

**Lines and asks.** Evaluating a guarded host call or turn step follows a deterministic check before raising a card:

```
 check(line) ── its own card was refused, or ran out ──► Refused
      ├── always allowed, still fits ──► Allowed, and its own card is answered by that
      ├── its own card was allowed once, unused ──► Allowed, and used
      ├── its own card waits ──► that card
      └── otherwise ──► a card: Open if someone watches, else Left, and the caller is told `asked`
```

- **One place decides a step** (`deck::refused_by`, `deck::done_by_always`), whoever asks: what is said where others read is decided in the same order by `Flow::clear` (§4.11). The card of a step is the one that was made for it last, whatever becomes of an older one. In every order of answers, of time, and of who reads there, what was last said of a step is done, and nothing is done that was last denied; `sanctum::testing::orders` is that rule written down, and holds a write, a move, what is said, a canvas, and a run's use of a tool to it.
- **What is always allowed answers every card that it covers.** As its person says so, each other card of theirs that waits for what this lets the same tool do is answered by it in the same write, and whoever waits there goes on. What covers a card is all that stands by then together: one that takes two answers, the two places of a move or two sources of what is said, and has one of them from before, is answered with the other. A card that a run left is withdrawn, since nobody waits for that one. So nobody can say no by then to what is done, and no yes is left over. What is asked about each time waits on.
- Each guarded call has a sequential number within its attempt or turn. Each use a run makes of a tool server's tool is a step of its own as well, though its runner gives it no number: the same is one step from its card until its answer was used, or its refusal was told, and the next is another (`toolservers/allowed.rs`). Which step a use is stands from its first look until it is sent: one that was begun before a refusal is under it, whoever was told of that. Repeating the same number with the same digest returns what was decided; repeating it with a different digest is refused.
- **An `Open` card waits for five minutes** (`WAITS_MS`), whoever asks: a run, a turn, or a call that needs a signature. That is by the home's clock, and its person is shown until when. Setting a card aside stops none of it, nor does what its person asks their Aqua meanwhile ([aqua.md](aqua.md) §4.4).
- **No answer is no permission, and no "no" either.** A card that ran out was answered by nobody: its record says `expired`, and whoever asked is told that (`CardAnswer::Nobody`) and goes on without what it asked about. The same question under the same number is refused as `line_unanswered` from then on, and so is what a turn asks again: a turn's number for a question is the question's own, so nobody is asked twice by one turn. A turn that comes later, or another number of the run, asks anew. What its person said no to on the card of a call, or left without an answer there, comes before what they always allow, also where they said that afterwards: the card of a call is the answer to it.
- **What is taken back takes each yes that it covers.** With a standing answer goes what its person allowed once and nobody used yet, where that answer would have let it on too: for a folder, also what lies in a folder below it.
- **What was allowed once is of its place, and what was signed is of its key.** The card keeps by which device, session or chat it was answered (`answered_through`). As a device or a session is ended from elsewhere, the passkey that opened it is taken off the account, or a chat is disconnected, paired anew, paused or may allow nothing more, what was allowed once there and nobody used yet ends (`deck::lapse_at`), and whoever asked asks again. A chat that goes on after a pause, or may allow again, brings none of it back. What was signed for is done for as long as its key signs for its person, in whichever session. As a passkey is taken off, what it signed for and nobody did ends, and so does every card that waits for a signature: one that was made before, and is handed in once the account lists that passkey again, is for no card any more. Often it is by a signature that the home hears of this, from somebody who took a passkey off and confirms something here at once. So a signature is checked against the account as it was just read before anything of that is kept. What was read is then kept with all that it ends in one commit (`people::signed_by`), and the yes follows in a second. The card that was just signed waits on for it, unless the key that made the signature is gone by this reading, or was in between.
- **What was allowed once has a time as well.** A run uses it within two minutes (`USE_MS`), as a signature is used. A turn makes the call it was for again as it goes on, and another turn of its thread may go on before it, for an hour: so what a turn was allowed is good for an hour (`TURN_USE_MS`), and ends as soon as that call was made again, used or not (`Cards::made`). What ends or bounds it otherwise is the same for both: one use, the very thing that was asked about as it is now, by its digest, the turn or attempt that asked, and whatever takes an answer back.
- **Nobody is asked who would not have the five minutes.** A run says by when an answer comes too late (`Line::until`, [opus.md](opus.md) §4.2): it is over then, or the turn it is of. Where a card would be open past that, none is raised, and the run is told as if nobody had answered. A turn's own card has no such time, since it gives its turn a fresh hour. What is always allowed is let on all the same.
- **A card ends though nobody looks.** The `sanctum.cards` task ends each open card at its time, while the home's storage is depleted too. A home that rests is due to be opened again as the first open card ends (`Sanctum::next_wake`), so a turn that waits there hears of it.
- A card whose time is over has expired whatever would withdraw it, its run's end among it: that is asked in the transaction that ends it. A `Left` card waits for its person; for an unwatched run, raising it as `Left` (`Cards::check_unwatched`) and ending the run commit together in one transaction opened by Opus and joined by Sanctum. So a run is over by the time its person reads what it asked: *allow once* is neither among the verdicts of its card nor taken at settlement (`asker_over`), since nobody is there to use it, and what they always allow holds from the next run on. That answer also withdraws every other card a run left that it decides: the same code asked, the answer lets it on by the rule the next call is let on by, nothing refuses it, and a credential stands as that card showed it. The next call may be asked about another credential all the same, where one was marked to be used first since. A card that is open stays, since its run waits, and so does one of a turn. A turn waits for its answer and goes on by it, and keeps *allow once*.
- **A card says who asks.** A reagent asks by its own reference and version. In a turn one of its person's crew asks, and the turn's owner says which (`ExecutionFences::of_the_crew`): what its person called that one as the turn began, and whether it answers as their Aqua. So *Asked by* is the name alone, such as “Ada”, whoever of them is their Aqua, and *Your Aqua* where nobody says. The name is its person's own text on a line that the home vouches for. It stands between marks, on one line, cut where it is long, and without what nobody sees (`words::quoted`), so it reads as a name and as nothing else the line could say. Their own pages alone are told it. A chat is told that their Aqua asks, or one of their crew, since others may read there, and what it may allow goes by what it is told. What is always allowed to one of a crew is allowed to all of them, as they go by one code (`asking::aqua`), and the card says so (*Always allow counts for*), as does the list of what is always allowed.
- **What began by itself is named.** The card of whatever a schedule, a webhook, or a feed began says which it is by its title, which the thing's owner knows (`Definitions::called`), and a card that was left says when it was asked. The title is somebody's text: no chat is told it. What its person began in CYFR themselves says so to a chat alone (`Asked from`): on their own pages it is no news.
- **What waits for a person already is not asked again.** Where a card of an earlier run that nobody watches waits, and is to its person what the next such run's would be, that run ends at this card, which stays as it was, and none is raised. It is that where it says the same to the last word, the schedule, webhook, or feed that began it included, and what *Always allow* would cover is the same, of the same code and with the credential as it stands. What differs in the call and stands on no card, such as what is behind a page's `?` or what a file is to hold, makes no other card: nothing is allowed once to a run that is over. A turn has a card of its own, since it goes on by the answer.
- **Strict `Ask` contract:** An `Ask` returns to the reagent only what `wit/host.wit` defines—`allowed`, `denied`, or `none` (covering `invalid` or `unavailable`). Its card displays the manifest's declared action, the reagent's one-line summary, and the exact operation payload in full. The reagent offers no custom choices.
- **Credential ranking:** A credential card selects the highest-ranked matching vault entry from the person's own entries and entries shared with them (ranked by: matching manifest provider, the person's default (§4.9), owned before shared, then entry name) and names any other matching entries as alternatives; the person can change which entry takes precedence via `vault.update`. Where a standing answer allows one of them, that one is used and nobody is asked, unless their own default ranks before it and has no answer yet: then the card is about the default, and nothing is sent with either until they answer it. A provider or a name alone never has a card raised where an answer stands, so storing another credential stops nothing that runs. Where none fits, the caller is told what would: the kind of request, the host, and the place in the request it names, and nothing of what is there.

**Confirmations.** A caller needing confirmation receives `confirmation_required` and the card ID. Once signed, the caller replays the exact same call naming the card, and the signature is consumed in the transaction that commits the change. A call whose digest differs from the card's digest gets a new card. A call that names a card its person refused is refused itself (`card_refused`), as often as it comes and on whichever device they said so. Whoever wants it after all asks anew, naming no card. Card, signature, and key are of the person and of the call, and of no session: what was asked for in one is signed for and made again in the next, as after a device was locked.

**What is not a card.** A form a person fills in (entering a new secret, pairing a chat, or selecting share recipients) is a host page on the system surface ([Prism](prism.md) §4.7); submitting it is an ordinary call to Gate, which raises a `FreshConfirmation` if required. What a person does with a control on a canvas is `canvas.act`: it settles nothing, and no canvas node holds a card's ID. A failed run or file offer is its owner's domain fact, shown where that owner's facts appear. A coding program's own question belongs to its own thread and authorizes nothing in CYFR.

### 4.11 Speaking where others can read

**The commit transaction decides.** Everything a run or turn writes into a shared thread—a message, a tile, a canvas batch, or a file offer—is cleared inside the writing transaction against the people seated there at that moment. An earlier check may guide phrasing, but lets nothing through on its own.

```rust
impl Flow {
    /// `said`: the scopes read, the caller's digest, and the digest of exactly what is being written.
    pub fn clear<'x>(&self, tx: &SharedTx<'_, 'x>, said: &Said) -> Result<Clearance<'x>, Refusal>;
}
pub enum Clearance<'x> { Cleared(Cleared<'x>), Wider(Widening), Refused(Refusal) }
pub struct Widening { pub thread: SharedThreadId, pub sources: ScopeSet, pub audience_rev: Revision }
```

- `Flow::clear` reads the thread's seats inside that transaction and asks `prima::flow::wider` (the single pure flow rule) which source scopes some seated reader could not have opened themselves.
- **`Cleared<'x>` is a witness** minted exclusively by `Flow::clear` and valid only within that transaction. It carries the thread and the content digest it was made for, and the domain function that writes compares both before it writes. Every domain function that writes to a shared thread on behalf of a run or turn takes one. A person's direct action takes none, because they chose to speak.
- **`Wider` writes nothing.** The writing domain raises one `Line` card of kind `aloud` through `sanctum::cards`, showing what would be said, the source scopes, and who is seated in the thread, while recording the caller, the source set, the thread, the content digest, and the **audience revision**. Its caller is answered `asked` and waits. Aqua, Opus, and Canvas raise such lines, and `contracts/authority.json` names them.
- **One decision covers one thing.** A yes on a card answers exactly the question the card asked: the same content digest, the same caller, the same thread, the same source set, and the audience as it stood. `Flow::clear` compares the sources of the write with the sources the card showed for equality, never for inclusion: a write that draws on other sources, more or fewer, is another question and asks again. So do changed content, another caller, and another audience.
- **The card shows all of it, or none is raised.** The raiser hands over the complete disclosure of what it would write, and Sanctum puts its own facts first: where, who reads there, and what was drawn on. Everybody who reads there is named, as a share's card names people and whoever is asked as "You", in as many facts as that takes, and the thread is called as it is there. Where one card has no room for all of them none is raised, and the refusal says how many they are (`audience_not_shown`). What is asked is bound to the thread and its audience revision, and not to what anybody is called: it is asked anew once somebody else is seated. If the rest does not fit what is left of the card's 32 facts of 512 characters, `cards` raises nothing and refuses the raiser, which answers its caller in fixed words that name the card's limit (`disclosure_too_long` for a canvas batch, [Canvas](canvas.md) §4.6). Nothing is cut short, summarized, or counted in place of being shown.
- **One write asks once.** A write is cleared whole: one `canvas.apply` batch raises at most one `aloud` line, whatever it holds.
- **Audience revision:** Each shared thread holds an `audience_rev` that increments whenever someone is seated. A person who joins between the card and the write creates a new audience, requiring a fresh card: a yes was for those who read there then. A refusal stays one whoever joins, and so does a card that ran out. Where a turn asks anew for that reason, the card that still waits for the old audience is withdrawn (`deck::supersede`), so that one card is about the step. Nobody said no to it: what waits there is told that it is gone, asks again, and has the new card. Once nobody else reads there, nobody is asked: the step is done, a card that waits for it is gone, and a yes to one use of it is used (`deck::done_unasked`). Someone leaving only narrows the audience and prompts nothing.
- **Standing answers:** A standing `aloud` answer names one source scope, one shared thread, the caller, and the audience revision—for example, "always share output from my athanor in Studio with the people seated there now." A write whose every widening source a live standing answer covers raises no card. It goes on after somebody leaves, and ends as somebody is seated, also one who sat there before. Its person reads that first, then which thread it is, and what it draws on: as many sources as there is room for, and how many more it is for.
- Writes into a person's own athanor never trigger this check, because only they can read there.

### 4.12 A turn's place, repeats, and kept answers

A live seat says that a person may be in a thread. It does not say that this turn was asked to act there, or that a call made again may read what the first one wrote. The Gate answers both for an owner. Canvas holds every one of its handlers to them ([Canvas](canvas.md) §4.5), and so do `file.offer`, `file.withdraw`, and `tile.list`.

**Where a turn may act.**

- **The place is Aqua's fact, read under the fence.** `ExecutionFences::place(rows, execution)` answers a turn's own thread and the one shared thread it was asked beside, from the same row that holds its live fence, as `read_scopes` does. `aqua::ports::Fences` answers it.
- **`Admitted::place(tx)`** gives that place to a handler inside its own transaction. A person's call has none: a person may name any own thread, or a shared thread they sit in.
- **The owner asks before it opens.** A handler whose operation names a thread calls `Admitted::acts_in(tx, thread)`, which compares it with the place, and only then takes the `AthanorGrant` or the `SeatCheck`. It is asked before anything else is answered, what the call itself lacks included. A turn that names any other thread is answered `not_found`, whatever seats its person has. `schedule.set` alone does not ask it: a note a turn schedules goes into whichever own thread of its person's it names, once they said yes on a card that names the thread. A turn that ended, or whose step was taken over, fails its fence first, and a seat lost since admission fails the last check.
- **Reading what is said in a shared thread is let more widely.** `SharedThreads::hears` also lets a turn in where its person has their Aqua listen, though it was asked elsewhere: `tile.list` and `file.offers` ask that of a shared thread, and where its person sits there and does not have their Aqua listen, the turn is told so (`aqua_not_listening`). `memory.recall` checks `SharedThreads::aqua_listens` itself and leaves out any shared thread (other than the one the turn was asked beside) where its person does not have their Aqua listen, without a word.
- **`place` mints nothing.** It is a fact read under the fence, not a witness, so the eight entry points of §4.2 stand.

**A repeat is let in as the first call was.** A `keyed` call made again under its key reaches its owner as a `Repeat<O>`, which only reads:

- `Repeat::acts_in(tx, thread)` fails as `Admitted::acts_in` does, under the turn's live fence in the snapshot that reads the kept answer.
- `Repeat::read(tx)` gives the rows the first call reached only while the right it stood on stands in `tx`. For a shared thread that is the caller's live seat.
- A call that was refused is refused so again to whoever made it. For another turn its key is taken, since that turn may have been asked elsewhere.
- What a step of the Gate met before the owner had the call, as a store that could not be read, is refused at that step and never as the owner's own (`stage`), so whoever is told can tell the last word from none. The same holds of a call that was done and is made again, where its kept answer cannot be read just then.
- A turn that ended, another turn of the same person that was asked elsewhere, and a seat lost since the first call therefore get what a first call would: a refusal, and nothing of the kept answer.

**What a call is told from.** A handler calls `Admitted::drew_on` for every scope that what it tells its caller draws on. The Gate records those with the call's completion and gives them with whatever the call is told, a card's ID answered as `asked` and a refusal included (`Answered::read`, `GateRejection::read`), so a turn's or a run's `read_scopes` take them in before it is told. An answer also draws on the rows the call reached. A refusal is told from what its owner said and nothing else, since the call may have got to none of those rows, so an owner says it **before** it may refuse for what it found. Only the home's own callers have that of a refusal: no surface writes it.

**One key, one retention.**

- **What a repeat is told from** is what the first call was, and beside that whatever its owner looks at as it is by then, which it names by `Repeat::drew_on` before it answers or refuses.
- **One constant.** The Gate keeps a `keyed` call's decision record, with its key and `read_scopes`, for 30 days. Whoever repeats a call without knowing what came of the first says when that was (`RawCall::first_at`): 30 days after it, with no row left that holds the key, the call is `answer_lost` and not a new one. That is Sanctum's one idempotency-retention constant, and an owner keeps its answers to keyed calls by the same one (`canvas_answers`, [Canvas](canvas.md) §3.5).
- **If the kept answer goes first,** a repeat is `uncertain`. **If the Gate's record goes first,** the key is free: the next call under it is a first call, and its answer replaces the row its owner kept.
- **What a crash leaves is `uncertain`.** The Gate writes that a call ended, and what its answer was read from, after the handler's commit. If `cyfrd` ends between the two, the handler's write stands and the Gate cannot vouch for its answer: a repeat is refused as `uncertain`, and no owner answers in the Gate's place (§4.14). A call that only takes authority away has its ending in the handler's commit (§4.1), and leaves nothing uncertain.

### 4.13 Declared restore

`Foundation::restore` executes as a single transaction in the control lane. `cyfrd` runs it after checking the storage reserve and before constructing any port, domain, or listener ([cyfr-host](cyfr-host.md) §4.2). The transaction:

- terminates every session, open card, unused settled confirmation or yes, pairing code, and invitation;
- suspends every standing with reason `restore`—keys, schedules, webhooks, feeds, and paired channels alike;
- revokes every share and deletes every standing answer;
- marks every vault entry `suspended`, so credential attachment refuses until its owner re-enables it with fresh confirmation, and forgets a first sign-in to an account that was never finished;
- **leaves people, door rules, shared threads, and seats exactly as recorded in the snapshot;**
- raises every `security_rev` and advances the home's `authority_rev` past both its stored value and the witness's value (the lease generation was already raised past everything known when the lease was taken);
- suspends each device that was let in, whose installation of `cyfr-link` is kept for it to say hello by;
- raises one `News` for each person who has suspended items to review, visible to that person alone, and for an administrator wherever anybody else is let in: theirs lists everyone who is, also where nothing of theirs was suspended;
- records the restore ID **and clears the restore marker as its final statement.**

**All or nothing.** Because the restore marker is a row in the same database file, it clears in the same commit as everything above, or not at all. If the transaction cannot commit—for example, on a full disk even after releasing the reserve file—the marker stands, nothing changes, and startup fails with remediation steps so the next opening retries cleanly.

**What acts by itself.** A schedule, a webhook, a feed, and a chat act again by `system.reenable`, which their person signs for on the Security page, one by one. The card calls each by its kind and its name, with its ID only where another of that kind has the same name, and names every credential it does nothing without that is suspended or gone. Of a schedule, a webhook, or a feed its owner says all that acts again (`Definitions::shows`): when, and which function of which reagent, in the version in use, given what, and what a feed holds to, or what is written in which thread. A long text goes on in as many facts as it takes; of what has no room even then the card says how much there is. It holds for all of it, for the revision it was set at, and for that very version: set otherwise since, it is asked about anew, also after it was signed. Nobody is asked to sign for one whose reagent is not in use or whose one time has passed.

**The account is read first.** What the snapshot had read of an account's log lets nobody in from elsewhere: a key may have been taken off it since. The restore marks every account as unread, and the first time the directory answers for one clears it; no two clocks are compared. Until then nobody of that account signs in at an address others reach, whoever administers the home among them, by a browser or by a device, whether the restore put that out, it waited before, they had removed it or it is new since. Each is told `account_unread_since` while the snapshot's own reading is recent enough to be gone by otherwise, and `directory_unread` once it is not, as anyone is told then. At an address that only the home's own computer answers at (`prima::net::is_this_computer`) an account that was not closed goes on by what the snapshot had read, since whoever comes by it has that computer anyway, and what a key opened there that turns out to be gone ends as the account is read.

**A suspended device.** A device the snapshot let in is put out, whichever way it came to the home, and is `suspended` from the time of the restore. The installation it came through is kept. What becomes of it is its person's to say:

- **It waits.** It says hello again, at the home's own address or through its installation, hears that this CYFR was restored, and waits as any other does (§4.7). It has no certificate, sees nothing, and signs nothing. A setup token it brings counts once its person's passkey lets it in, and no sooner.
- **Its person lets it back in there,** with a passkey, once: no other way is needed for somebody whose only way to the home is that installation. `pairing.remove` takes it away, and it is one that was removed from then on.
- **Its installation is kept for that person.** Nobody else comes in through it. Somebody new who was invited is refused there, and their invitation is still good at another. One of somebody the home lets in no more is kept for nobody: the restore drops it.
- **What ends a device ends a suspended one,** as in a home that was never restored: the passkey that had let it in taken away, though it is listed again, a recovered account, and a closed one. It is one that was removed from then on.
- **Its person is told of it.** `session.list` answers it as `suspended`, before every device that is only history, and their checklist names it or says which page has them all. A device they removed here after the snapshot was taken is such a one: the home cannot tell. They know a device by the name they let it in by; what it calls itself since stands beside that (`calls_itself`).

**What a restore cannot know.** Someone removed after the snapshot was taken is a member again in the restored file. Restore leaves them with no session, key, device, share, or channel, but the restored door still admits them if they sign in again, and their seats remain intact when they do. Without an external membership log—the rollback witness records *that* authority was reduced since the snapshot, not *from whom*—the home cannot detect post-snapshot removals automatically. Consequently, the administrator is shown everyone currently admitted so they can remove anyone who should no longer have access. An optional override suspending every non-administrator account until explicitly re-admitted is deferred *(Not built yet)*.

### 4.14 Edge cases

Sanctum handles concurrent revocations, races, and outages according to the following rules:

| Case | Rule |
|---|---|
| Person is denied while their run is open | Next host call is refused; the run settles as `cancelled` |
| Two members remove each other concurrently | One write commits first; the second sees its seat gone and is refused |
| A credential ends, or the share it was allowed by ends or changes, while an allowed request is not yet sent | The transaction that records it as sent refuses it; the run is told that the request failed, since its yes is used up, and that no credential fits |
| A credential is entered anew, authorized again, or narrowed in that time | Refused there too; the run is told that the request failed and that the credential changed, and its next request is decided anew |
| What is shared changes, or its owner loses their seat and has one again, before a signed share is made | The signature lets nothing on, and a fresh card is raised; a change as late as the commit is refused there (`confirmation_outdated`) |
| Share ends while a card that names it waits | Answering allows nothing: whoever asked is told no credential fits, and *always allow* leaves no standing answer |
| Member is removed while their Aqua is writing to the thread | The write checks the seat inside its own transaction and is refused |
| Last two members leave simultaneously | The first commit leaves one member; the second commit closes the thread |
| Confirmation arrives after its target record changed | Digest differs; refused, and a fresh card is raised |
| Share owner narrows the vault entry | Share continues at the narrower destination; any standing answer that no longer fits prompts again |
| Teller is down | `vault.list` works; attach, disclose, and seal return `unavailable`; the run's host call fails without corrupting the run's state |
| Idempotency key is reused after a crash | Decision row has no completion: answered `uncertain`, unless the operation is replay-safe |
| A keyed call is repeated by another turn of the same person, after its turn ended, or after its seat was lost | The repeat is refused as a first call would be, and reads nothing of the kept answer (§4.12) |
| A provider's return is posted under another session than the one that asked | Refused; the grant stays pending until it expires (§4.9) |
| A card's disclosure does not fit the card | No card is raised; the raiser is refused and writes nothing (§4.11) |

### 4.15 Counting what is taken away

Every commit that takes authority away counts itself once and emits `sanctum.authority.reduced` in the same transaction (`RowsMut::reduces`), so that no older file can bring it back once the witness was told ([Arca](arca.md) §4.8–§4.9). Three rules say which commits those are, and the first two rely on nobody who writes a handler:

- **By operation.** `Core::enter` counts every transaction that a call enters whose arguments and declaration only take authority away (`room::only_takes_away`), if it changes anything. An owner writes only in a transaction it entered so, whichever crate it is in: `run.stop` and `entry.deactivate` are counted as `door.deny` is.
- **By row.** Each change of Sanctum's own rows is compared with the row it replaces (`witness/takes.rs`): a person let in, an administrator, a session, a device, a standing, a chat's *allow once*, a credential's destination or its place in a request, a share, a seat, a door rule, an invitation, a setup token, a link installation, a standing answer, a card that allows something once, a cap of the home's settings. So what no operation asked for is counted too: an account that its directory closed, a key that is gone from it, a code that was used, an answer to code that is no longer active. A key that an account no longer lists is counted as the home reads that, though nothing the key had opened is left to end. A card is counted where it is denied or canceled, and where what it allowed once is used or its time is cut short: an older file would allow it once more.
- **By owner.** What an operation takes from an owner's own rows is seen by that owner alone, where the declaration does not say it. It says so in its transaction (`Admitted::takes_away`), which changes nothing of how the call is admitted: Compendium for an entry that is removed while it is on, and Opus for a program with another command, fewer hosts, or less of a kept folder, and for a tool server at another address or with fewer tools.

What ends at its own time (a session, a code, a card) is no reduction: an older file has the same time in it.

`sanctum.witness` tells the `Witness` port that `cyfrd` supplies, and passes a record once the witness has it. While the witness does not take it, `Sanctum::notices` says since when, and whether it does not answer or refuses this home. Nothing waits for it.

## 5. Security rules

Every change to Sanctum must maintain seven security invariants:

1. `Admitted`, `Allowed`, `Confirmed`, and `Grant` each have one constructor inside `crates/sanctum`, and none implements `Clone`.
2. `SecurityCap` moves into `Foundation::new`, moves with it into `Sanctum`, and never leaves the crate. No function returns it or a `SecurityTx`.
3. Tokens and pairing codes are stored exclusively as SHA-256 hashes and compared in constant time. Every token has at least 128 bits of entropy, except short-lived single-use pairing codes, which are tried at most five times.
4. No function discloses why a shared thread, person, or entry is missing to a caller who is not authorized to see it.
5. Administrator status never yields an `AthanorGrant` or a `SeatCheck`; no such code path exists.
6. A decision record is written before the handler runs, for every operation the catalog marks `recorded`. If it cannot be written, the operation is refused. Two kinds are written otherwise. One that only takes authority away is recorded in the transaction that takes something, or not at all if it took nothing (§4.1). One that a home with no room lets in all the same, a read, is recorded by how it ended. A pure read the catalog marks unrecorded is admitted without a record. `canvas.tell` is such a read: what it tells reaches the other seated screens only as an ephemeral `canvas.presence` item, and neither the admission nor the delivery leaves a record ([Security](../SECURITY.md) §1.3 item 16). Being unrecorded covers an admission alone: a refusal to an authenticated caller is recorded whatever the operation and whoever refused it, by a row of its own or in the count of one.
7. Adding a capability, line kind, permission ceiling, or `fresh` confirmation row requires updating [Security](../SECURITY.md) first.

## 6. Testing and speed budget

Sanctum runs in the **kernel fortress** CI lane with two mandatory review rounds, governed by the following test budgets:

| Check | Budget | How |
|---|---|---|
| Rules: callers × ceilings × operations; cards × verdicts × surfaces; answer matching, with an `aloud` card held to equal sources; a disclosure at and past the card's bound; standing, share, and card state machines | < 1 s | Pure table-driven functions reading all of `contracts/authority.json` |
| `cargo test -p sanctum` | < 10 s | `arca::testkit`, a fake Teller, and a fake directory. Includes a turn's place for a first call and a repeat (its own thread, the one beside, any other, an ended turn, a lost seat); a keyed call after the retention, with either row gone first; and a provider grant returned under the asking session, another session, expired, and with a spent `state`, for both `returns` |
| Compile-fail | Within crate budget | Rejects calling a handler with raw args, using `Allowed` twice, building `Admitted` outside `sanctum`, reusing `SeatCheck` or `AthanorGrant` in another transaction, minting `AthanorGrant` in a domain, or building `Sanctum` without consuming `Foundation` |
| Property | Within crate budget | Verifies a person never has a second athanor, no sequence grants another person's `AthanorGrant`, every open thread has at least one seat, revoking never adds a right, and `enter` refuses after any `security_rev` increment |
| Vectors | Within crate budget | All identity, sign-in, and device vector files listed in §4.7, with `confirmation.json` and `oauth_return.json` |
| Conformance | Subsystem, < 60 s | Every operation × every caller kind: admitted or refused exactly as the catalog specifies |

## 7. Test doubles and integration contracts

Every domain crate compiles against Sanctum's public contract and tests against `sanctum::testing`:

- **Stable public contract:** `Caller`, `Admitted` with `place` and `drew_on`, `Repeat` with `place` and `read`, `Allowed`, `Grant`, `Gate` signatures, `Flow::clear` with `Said` and `Cleared`, outbound ports, the retention constant, event kinds, and YAML definitions for Sanctum's operation families.
- **`sanctum::testing`:**
  - `AllowGate` and `RefuseGate`, which return real `Admitted<O>` values or real refusals so domain handlers are written once, with a scripted place for a turn's call and its repeat;
  - `people()`, a fixture home with an administrator and three people, two in a pair and all three seated in one shared thread;
  - `FakeCustody`, which answers `send` from a script and records requested attachments by entry name;
  - `lines(script)`, which allows, asks, or denies calls in scripted order, settles raised cards on cue, and refuses a card whose disclosure it cannot show.
- **Isolated module integration:** Emissary tests against `Gate::dispatch` with `AllowGate`. Aqua and Opus test against `cards::check` with `lines(script)`. Canvas tests against `AllowGate`, `RefuseGate`, `lines(script)`, and a scripted place. Compendium implements `EntryFacts` without Sanctum's engine present.
