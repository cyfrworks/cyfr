// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Arca as a domain uses it: everything here is what another crate can
//! reach.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

#[path = "arca/aside.rs"]
mod aside;
#[path = "arca/blobs.rs"]
mod blobs;
#[path = "arca/crash.rs"]
mod crash;
#[path = "arca/opening.rs"]
mod opening;
#[path = "arca/outbox.rs"]
mod outbox;
#[path = "arca/parked.rs"]
mod parked;
#[path = "arca/parts.rs"]
mod parts;
#[path = "arca/properties.rs"]
mod properties;
#[path = "arca/replica.rs"]
mod replica;
#[path = "arca/reserve.rs"]
mod reserve;
#[path = "arca/scoping.rs"]
mod scoping;
#[path = "arca/writer.rs"]
mod writer;

use std::fs::Permissions;
use std::os::unix::fs::PermissionsExt as _;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};

use arca::testkit::{self, Clock};
use arca::{
    AthanorGrant, Consumer, ConsumerSpec, Delivered, Domain, DomainSpec, EitherRead, Export, Head,
    Lane, Migration, Opening, OutboxRecord, PurgeCap, Reaction, Record, RecordKind, Row,
    ScopedRead, ScopedTx, SeatCheck, SecurityCap, Shape, StandingRev, Statements, Store,
    StoreError, Table, TableScope, Tx as _, Value, Watch, WriteTx,
};
use prima::{AthanorId, PersonId, Refusal, Revision, ScopeId, SharedThreadId};

static_assertions::assert_not_impl_any!(SecurityCap: Clone, Default);
static_assertions::assert_not_impl_any!(AthanorGrant<'static>: Clone, Default);
static_assertions::assert_not_impl_any!(SeatCheck<'static>: Clone, Default);
static_assertions::assert_not_impl_any!(PurgeCap<'static>: Clone, Default);
static_assertions::assert_not_impl_any!(WriteTx<'static>: Clone, Default);
static_assertions::assert_not_impl_any!(Delivered<'static>: Clone, Default);
static_assertions::assert_not_impl_any!(arca::ReadTx<'static>: Clone, Default);
static_assertions::assert_not_impl_any!(arca::AthanorTx<'static, 'static>: Clone, Default);
static_assertions::assert_not_impl_any!(arca::SharedTx<'static, 'static>: Clone, Default);
static_assertions::assert_not_impl_any!(arca::SecurityTx<'static, 'static>: Clone, Default);
static_assertions::assert_not_impl_any!(arca::Charge: Clone, Default);
static_assertions::assert_not_impl_any!(arca::StagedBlob: Clone, Default);
// None is read from a wire either.
static_assertions::assert_not_impl_any!(SecurityCap: serde::de::DeserializeOwned);
static_assertions::assert_not_impl_any!(AthanorGrant<'static>: serde::Deserialize<'static>);
static_assertions::assert_not_impl_any!(SeatCheck<'static>: serde::Deserialize<'static>);
static_assertions::assert_not_impl_any!(arca::Charge: serde::de::DeserializeOwned);

/// A domain of every kind of table and statement there is but Sanctum's.
enum NoteTables {}

arca::domain! {
    NoteTables, prefix = "note_", after = ["sanctum_"];
    migrations = "migrations/";
    tables {
        note_items: Either,
        note_books: Athanor,
        note_tags: Either,
        note_marks: Either,
        note_offers: Shared,
        note_asks: Shared,
        note_cursors: Home,
        note_parked: Home,
    }
    blobs { note_items.body_blob held_by holder, note_asks.picture held_by holder }
    sourceless {
        note_items: "A test's own rows.",
        note_books: "A test's own rows.",
        note_tags: "A test's own rows.",
        note_marks: "A test's own rows.",
        note_offers: "A test's own rows.",
        note_asks: "A test's own rows.",
    }
    search { note_fts = fts5 over note_items (body) }
}

arca::statements! { NoteTables;
    PAGE = query "SELECT n.seq, n.body FROM own_note_items n WHERE n.seq > :after ORDER BY n.seq";
    BODY = query "SELECT n.body FROM own_note_items n WHERE n.seq = :seq";
    // Every way to name another table in a query.
    AROUND = query "WITH tagged AS (SELECT t.seq, count(*) AS tags FROM own_note_tags t GROUP BY t.seq)
        SELECT n.seq, coalesce(g.tags, 0) AS tags, (SELECT count(*) FROM own_note_marks) AS marks
        FROM own_note_items n LEFT JOIN tagged g ON g.seq = n.seq
        WHERE EXISTS (SELECT 1 FROM own_note_items) OR n.seq IN (SELECT m.seq FROM own_note_marks m)
        UNION ALL SELECT max(a.seq), 0, 0 FROM own_note_items a JOIN own_note_items b ON b.answers = a.seq
        ORDER BY 1";
    COUNT = query "SELECT count(*) AS n FROM own_note_items";
    ADD = insert note_items (seq, answers, body);
    EDIT = update note_items set "body = :body" where "seq = :seq";
    // A value and a condition that each look at other rows.
    BUMP = update note_items
        set "body = (SELECT max(b.body) FROM own_note_items b), answers = NULL"
        where "seq = :seq AND EXISTS (SELECT 1 FROM own_note_tags t WHERE t.seq = note_items.seq)";
    ANSWER = update note_items set "answers = :answers" where "seq = :seq";
    DROP = delete note_items where "seq = :seq";
    DROP_UNTAGGED = delete note_items where "seq NOT IN (SELECT t.seq FROM own_note_tags t)";
    TAG = insert note_tags (seq, tag);
    MARK = insert note_marks (seq, mark);
    FIND = search note_fts for ":words" in "own_note_items n" limit 50;
    FIND_BUT = search note_fts for ":words" in "own_note_items n" where "n.seq <> :but" limit 1;
    BOOK = insert note_books (book, title);
    BOOKS = query "SELECT b.book, b.title FROM own_note_books b ORDER BY b.book";
    OFFER = insert note_offers (offer, sender, recipient);
    OFFERS = query "SELECT o.offer FROM own_note_offers o WHERE :seat IN (o.sender, o.recipient)
        ORDER BY o.offer";
    WITHDRAW = delete note_offers where "offer = :offer AND sender = :seat";
    ASK = insert note_asks (ask, asker, asked, state, begun_at, due_at, picture, holder);
    ASKS = query "SELECT t.ask || ' ' || t.state || coalesce(' ' || t.holder, '') AS body
        FROM own_note_asks t ORDER BY t.ask";
    CLOSE = end note_asks by ask of (asker, asked) from state "open" to "over"
        since begun_at until due_at letting go of picture held by holder;
    PLACE = query "SELECT c.seq FROM note_cursors c WHERE c.consumer = :consumer";
    PARKED = query "SELECT p.seq FROM note_parked p WHERE p.consumer = :consumer ORDER BY p.seq";
    // What a note of any scope says of the person who asks, and of whom.
    SEATED = query "SELECT n.seq, :seat AS body FROM own_note_items n ORDER BY n.seq";
    ATTACH = insert note_items (seq, body, body_blob, holder);
    // What it refers to, and whose that is, both of which may be nothing.
    REFER = update note_items set "body_blob = :body_blob, holder = :holder" where "seq = :seq";
    WITHDRAW_ALL = delete note_offers where "1";
    ATTACHED = query "SELECT n.body_blob AS body FROM own_note_items n WHERE n.seq = :seq";
}

/// The domain below it, which has the tables every tenant's row refers to.
enum People {}

impl Domain for People {
    const PREFIX: &'static str = "sanctum_";
    const AFTER: &'static [&'static str] = &[];
    const MIGRATIONS: &'static [Migration] = &[Migration {
        name: "0001_people",
        sql: "CREATE TABLE sanctum_athanors (athanor_id TEXT NOT NULL PRIMARY KEY) STRICT",
    }];
    const TABLES: &'static [Table] = &[Table {
        name: "sanctum_athanors",
        scope: TableScope::Security,
    }];
    const EXPORTS: &'static [Export] = &[Export {
        table: "sanctum_athanors",
        key: &["athanor_id"],
    }];
    const SEARCH: &'static [arca::SearchIndex] = &[];
}

arca::statements! { People;
    ADMIT = insert sanctum_athanors (athanor_id);
    ADMITTED = query "SELECT count(*) AS n FROM sanctum_athanors";
    LEAVE = delete sanctum_athanors where "athanor_id = :athanor_id";
}

const PEOPLE: DomainSpec = DomainSpec::of::<People>();
const NOTES: DomainSpec = DomainSpec::of::<NoteTables>()
    .emitting(&[CHANGED])
    .consuming(&[Copier::SPEC]);
const DOMAINS: &[DomainSpec] = &[PEOPLE, NOTES];

/// A home with both, in which `ids` are admitted.
async fn home(clock: &Clock) -> Opening {
    let opening = testkit::opening_with_domains(clock, DOMAINS);
    admitted(opening).await
}

async fn admitted(opening: Opening) -> Opening {
    let admit = move |tx: &WriteTx<'_>, cap: &SecurityCap| {
        for athanor in [ids().0, other()] {
            let athanor = athanor.to_string();
            let row = [("athanor_id", Value::Text(&athanor))];
            tx.security(cap).run(ADMIT, row)?;
        }
        Ok::<_, StoreError>(())
    };
    let Opening { cap, .. } = opening;
    let (sent, cap) = opening
        .store
        .write(Lane::Normal, move |tx| {
            Ok::<_, StoreError>((admit(tx, &cap), cap))
        })
        .await
        .unwrap();
    sent.unwrap();
    Opening { cap, ..opening }
}

/// A folder of a test's own, gone with it.
struct Folder(std::path::PathBuf);

impl Folder {
    fn new() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let name = format!(
            "home-{}-{}",
            std::process::id(),
            MADE.fetch_add(1, Ordering::Relaxed)
        );
        Self(Path::new(env!("CARGO_TARGET_TMPDIR")).join(name))
    }
}

/// Makes a folder or writes a file as a home's are: for its user alone,
/// whatever this process was started with leaves open.
fn made(at: &Path) {
    std::fs::create_dir(at).unwrap();
    std::fs::set_permissions(at, Permissions::from_mode(0o700)).unwrap();
}

fn written(at: &Path, bytes: impl AsRef<[u8]>) {
    std::fs::write(at, bytes).unwrap();
    std::fs::set_permissions(at, Permissions::from_mode(0o600)).unwrap();
}

impl std::ops::Deref for Folder {
    type Target = Path;

    fn deref(&self) -> &Path {
        &self.0
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        // One that nothing was opened in is not there.
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// What `wait` comes to, which is soon or never.
async fn soon<T>(wait: impl Future<Output = T>) -> T {
    let patience = std::time::Duration::from_secs(20);
    let came = tokio::time::timeout(patience, wait).await;
    came.expect("what the test waits for never comes")
}

/// The numbers and texts of a row, as they come.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Num(i64);

impl Record for Num {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        ["seq", "n", "book", "offer"]
            .iter()
            .find_map(|name| row.integer(name).ok())
            .map(Self)
            .ok_or(StoreError::Internal)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Body(String);

impl Record for Body {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        row.text("body").map(|body| Self(body.to_owned()))
    }
}

/// A transaction of `lane` that the writer is at, once it comes to it, until it
/// is let go of.
struct Holds {
    begun: tokio::sync::oneshot::Receiver<()>,
    go: std::sync::mpsc::Sender<()>,
    done: tokio::task::JoinHandle<Result<(), StoreError>>,
}

impl Holds {
    fn the_writer(store: &Store, lane: Lane) -> Self {
        Self::then(store, lane, |_| Ok(()))
    }

    /// The same, which does `work` once it is let go of.
    fn then(
        store: &Store,
        lane: Lane,
        work: impl for<'x> FnOnce(&WriteTx<'x>) -> Result<(), StoreError> + Send + 'static,
    ) -> Self {
        let (at_work, begun) = tokio::sync::oneshot::channel();
        let (go, held) = std::sync::mpsc::channel();
        let store = store.clone();
        let done = tokio::spawn(async move {
            let holds = store.write(lane, move |tx| {
                let _ = at_work.send(());
                let _ = held.recv();
                work(tx)
            });
            holds.await
        });
        Self { begun, go, done }
    }

    async fn ends(self) {
        drop(self.go);
        soon(self.done).await.unwrap().unwrap();
    }
}

/// How many jobs wait for the writer in `places`.
fn waiting(store: &Store, places: &[&str]) -> usize {
    let all = store.waits().into_iter();
    let there = all.filter(|(name, _)| places.contains(name));
    there.map(|(_, waits)| waits.jobs).sum()
}

/// Answers once `jobs` of them do.
async fn waits_in(store: &Store, places: &[&str], jobs: usize) {
    soon(async {
        while waiting(store, places) < jobs {
            tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        }
    })
    .await;
}

fn seq(seq: i64) -> [(&'static str, Value<'static>); 1] {
    [("seq", Value::Integer(seq))]
}

/// Adds a note, which answers none.
fn add(rows: &impl ScopedTx, seq: i64, body: &str) -> Result<(), StoreError> {
    let row = [
        ("seq", Value::Integer(seq)),
        ("answers", Value::Null),
        ("body", Value::Text(body)),
    ];
    rows.run(ADD, row).map(drop)
}

/// The numbers of the notes `rows` shows.
fn notes(rows: &impl ScopedRead) -> Result<Vec<i64>, StoreError> {
    let found: Vec<Num> = rows.many(PAGE, [("after", Value::Integer(0))])?;
    Ok(found.into_iter().map(|Num(seq)| seq).collect())
}

fn athanor_scope() -> ScopeId {
    ScopeId::Athanor(ids().0)
}

/// Someone else's athanor.
fn other() -> AthanorId {
    AthanorId::mint(1, [9; 10])
}

fn ids() -> (AthanorId, SharedThreadId, PersonId) {
    (
        AthanorId::mint(1, [1; 10]),
        SharedThreadId::mint(1, [2; 10]),
        PersonId::mint(1, [3; 10]),
    )
}

#[test]
fn a_domain_declares_its_tables_and_statements() {
    testkit::check::<NoteTables>();
    testkit::check::<People>();
    assert_eq!(NoteTables::TABLES[0].scope, TableScope::Either);
    assert_eq!(
        NoteTables::BLOBS,
        [("note_items", "body_blob"), ("note_asks", "picture")].map(|(table, digest)| {
            arca::BlobColumn {
                table,
                digest,
                holder: "holder",
            }
        })
    );
    assert_eq!(NoteTables::SEARCH[0].table, "note_items");
    let names: Vec<_> = NoteTables::ALL
        .iter()
        .map(|statement| statement.name)
        .collect();
    assert_eq!((names.len(), names[0], names[4]), (32, "PAGE", "ADD"));
    assert_eq!(
        ADD.statement().shape,
        Shape::Insert {
            table: "note_items",
            columns: &["seq", "answers", "body"]
        }
    );
    assert_eq!(PAGE.statement().name, "PAGE");
    assert_eq!(NOTES.statements.len(), 32);
}

#[tokio::test]
async fn a_witness_opens_its_own_scope() {
    let (athanor, thread, person) = ids();
    let store = testkit::store();
    let scopes = store.write(Lane::Normal, move |tx| {
        let grant = testkit::athanor(tx, athanor);
        let seat = testkit::seated(tx, thread, person);
        let (own, shared) = (tx.athanor(&grant), tx.shared(&seat));
        assert_eq!(shared.person(), person);
        Ok::<_, StoreError>((own.scope(), shared.scope()))
    });
    assert_eq!(
        scopes.await,
        Ok((ScopeId::Athanor(athanor), ScopeId::Shared(thread)))
    );
}

#[tokio::test]
async fn a_signal_rises_once_its_transaction_commits() {
    const HEAD: Head = Head::new("note.changed");
    let athanor = ids().0;
    let store = testkit::store();
    let heard = store.signal(HEAD);
    let write = |commits: bool| {
        store.write(Lane::Normal, move |tx| {
            tx.athanor(&testkit::athanor(tx, athanor)).signal(HEAD);
            if commits {
                Ok(())
            } else {
                Err(StoreError::Internal)
            }
        })
    };
    assert_eq!(write(false).await, Err(StoreError::Internal));
    assert_eq!(*heard.borrow(), 0);
    assert_eq!(write(true).await, Ok(()));
    assert_eq!(*heard.borrow(), 1);
}

/// What is of one scope wakes whoever watches that scope, and nobody else.
#[tokio::test]
async fn a_signal_of_one_scope_rises_for_whoever_watches_that_one() {
    const HEAD: Head = Head::new("note.changed");
    let (athanor, thread, _) = ids();
    let [own, shared] = [ScopeId::Athanor(athanor), ScopeId::Shared(thread)];
    let store = testkit::store();
    let everywhere = store.signal(HEAD);
    let mut heard = [own, shared].map(|scope| {
        let mut watch = store.watch();
        watch.of([HEAD.within(scope)]);
        watch
    });
    let writes = async |scope| {
        let written = store.write(Lane::Normal, move |tx| {
            tx.athanor(&testkit::athanor(tx, athanor))
                .signal(HEAD.within(scope));
            Ok::<_, StoreError>(())
        });
        written.await.unwrap();
    };
    writes(own).await;
    assert_eq!(heard.each_mut().map(Watch::has_risen), [true, false]);
    assert_eq!(*everywhere.borrow(), 0);
}

#[tokio::test]
async fn a_transaction_reads_the_clock_once() {
    let clock = testkit::clock();
    let store = testkit::opening(&clock).store;
    let moved = clock.clone();
    let times = store.read(move |tx| {
        let first = tx.now();
        moved.advance_ms(5);
        Ok::<_, StoreError>((first, tx.now()))
    });
    assert_eq!(times.await, Ok((testkit::EPOCH, testkit::EPOCH)));
    assert_eq!(clock.now().0, testkit::EPOCH.0 + 5);
}

#[tokio::test]
async fn a_scopes_rows_say_when_their_transaction_began() {
    let (athanor, thread, person) = ids();
    let clock = testkit::clock();
    let store = testkit::opening(&clock).store;
    let moved = clock.clone();
    let read = store.read(move |tx| {
        // The rows are opened later, and say when the transaction was.
        moved.advance_ms(5);
        let (grant, seat) = (
            testkit::athanor(tx, athanor),
            testkit::seated(tx, thread, person),
        );
        let either = [
            EitherRead::Athanor(tx.athanor(&grant)),
            EitherRead::Shared(tx.shared(&seat)),
        ];
        let [own, shared] = either.map(|rows| rows.now());
        Ok::<_, StoreError>([
            tx.now(),
            tx.athanor(&grant).now(),
            tx.shared(&seat).now(),
            own,
            shared,
        ])
    });
    assert_eq!(read.await, Ok([testkit::EPOCH; 5]));

    // The next begins at its own time, and what it writes and what it reads
    // are of the same.
    let (began, moved) = (clock.now(), clock.clone());
    let written = store.write(Lane::Normal, move |tx| {
        moved.advance_ms(5);
        let (grant, seat) = (
            testkit::athanor(tx, athanor),
            testkit::seated(tx, thread, person),
        );
        Ok::<_, StoreError>([
            tx.now(),
            tx.athanor(&grant).now(),
            tx.shared(&seat).now(),
            tx.read_athanor(&grant).now(),
        ])
    });
    assert_eq!(written.await, Ok([began; 4]));
    assert_eq!(began.0, testkit::EPOCH.0 + 5);
}

#[tokio::test]
async fn a_capability_is_good_in_its_own_opening_alone() {
    let clock = testkit::clock();
    let (here, elsewhere) = (testkit::opening(&clock), testkit::opening(&clock));
    let athanor = ids().0;
    let own = here.store.read(move |tx| {
        let grant = AthanorGrant::mint(&here.cap, tx, athanor, StandingRev(Revision(1)));
        assert_eq!(grant.athanor(), athanor);
        Ok::<_, StoreError>(here.cap)
    });
    let cap = own.await.unwrap();
    // It is a defect, and what it was used for is not done.
    let other = elsewhere.store.read(move |tx| {
        tx.security(&cap);
        Ok::<_, StoreError>(())
    });
    assert_eq!(other.await, Err(StoreError::Internal));
}

const CHANGED: RecordKind = RecordKind::new("note.changed");

/// What another part of the home does about a change of a note: it keeps
/// how many it heard of as a note of the same scope.
struct Copier;

impl Consumer for Copier {
    type Domain = NoteTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "note.copier",
        subscribes: &[CHANGED],
        cursors: "note_cursors",
        parked: "note_parked",
        undone: "The note is not kept.",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        outbox::copy(tx, record)
    }
}

fn changed(source: &str, payload: serde_json::Value) -> OutboxRecord {
    OutboxRecord {
        kind: CHANGED,
        source_id: source.to_owned(),
        source_revision: Revision(1),
        payload,
    }
}

#[test]
fn a_record_nobody_consumes_is_found_and_so_is_a_consumer_of_none() {
    const OTHER: RecordKind = RecordKind::new("note.gone");
    let notes = DomainSpec::of::<NoteTables>();
    let whole = notes.emitting(&[CHANGED]).consuming(&[Copier::SPEC]);
    assert_eq!(arca::unheard(&[whole]), Vec::<String>::new());
    assert_eq!(
        arca::unheard(&[
            notes.emitting(&[CHANGED, OTHER]),
            notes.consuming(&[Copier::SPEC])
        ]),
        ["note.gone has no consumer"]
    );
    assert_eq!(
        arca::unheard(&[notes.consuming(&[Copier::SPEC])]),
        ["note.copier waits for note.changed, which nobody emits"]
    );
}
