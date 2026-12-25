// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Arca as a domain uses it: everything here is what another crate can
//! reach.

use arca::{
    Access, AthanorGrant, Consumer, ConsumerSpec, Delivered, Domain, DomainSpec, Head, Lane,
    OutboxRecord, PurgeCap, Reaction, RecordKind, ScopedRead, ScopedTx, SeatCheck, SecurityCap,
    Shape, StandingRev, Statements, StoreError, TableScope, WriteTx, testkit,
};
use prima::{AthanorId, PersonId, Refusal, Revision, ScopeId, SharedThreadId};

static_assertions::assert_not_impl_any!(SecurityCap: Clone, Default);
static_assertions::assert_not_impl_any!(AthanorGrant<'static>: Clone, Default);
static_assertions::assert_not_impl_any!(SeatCheck<'static>: Clone, Default);
static_assertions::assert_not_impl_any!(PurgeCap<'static>: Clone, Default);
static_assertions::assert_not_impl_any!(WriteTx<'static>: Clone, Default);
static_assertions::assert_not_impl_any!(Delivered<'static>: Clone, Default);

/// A domain of every kind of table and statement there is.
enum NoteTables {}

arca::domain! {
    NoteTables, prefix = "note_", after = ["sanctum_"];
    migrations = "migrations/";
    tables {
        note_items: Either,
        note_books: Athanor,
        note_cursors: Home,
        note_parked: Home,
    }
    blobs { note_items.body_blob }
    search { note_fts = fts5 over note_items (body) }
}

arca::statements! { NoteTables;
    PAGE = query "SELECT n.seq FROM own_note_items n WHERE n.seq > :after ORDER BY n.seq";
    ADD = insert note_items (seq, body);
    EDIT = update note_items set "body = :body" where "seq = :seq";
    DROP = delete note_items where "seq = :seq";
    FIND = search note_fts for ":words" in "own_note_items n" limit 50;
    PLACE = query "SELECT c.seq FROM note_cursors c WHERE c.consumer = :consumer";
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
    assert_eq!(NoteTables::TABLES[0].scope, TableScope::Either);
    assert_eq!(NoteTables::BLOBS, [("note_items", "body_blob")]);
    assert_eq!(NoteTables::SEARCH[0].table, "note_items");
    let names: Vec<_> = NoteTables::ALL
        .iter()
        .map(|statement| statement.name)
        .collect();
    assert_eq!(names, ["PAGE", "ADD", "EDIT", "DROP", "FIND", "PLACE"]);
    assert_eq!(
        ADD.statement().shape,
        Shape::Insert {
            table: "note_items",
            columns: &["seq", "body"]
        }
    );
    assert_eq!(PAGE.statement().name, "PAGE");
    assert_eq!(DomainSpec::of::<NoteTables>().statements.len(), 6);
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
#[should_panic(expected = "another opening's transaction")]
async fn a_capability_is_good_in_its_own_opening_alone() {
    let clock = testkit::clock();
    let (here, elsewhere) = (testkit::opening(&clock), testkit::opening(&clock));
    let athanor = ids().0;
    let own = here.store.read(move |tx| {
        let grant = AthanorGrant::mint(
            &here.cap,
            tx,
            athanor,
            Access::Own,
            StandingRev(Revision(1)),
        );
        assert_eq!(grant.athanor(), athanor);
        Ok::<_, StoreError>(here.cap)
    });
    let cap = own.await.unwrap();
    let other = elsewhere.store.read(move |tx| {
        tx.security(&cap);
        Ok::<_, StoreError>(())
    });
    let _ = other.await;
}

const CHANGED: RecordKind = RecordKind::new("note.changed");

/// What another part of the home would do about a change of a note.
struct Copier;

impl Consumer for Copier {
    type Domain = NoteTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "note.copier",
        subscribes: &[CHANGED],
        cursors: "note_cursors",
        parked: "note_parked",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        assert!(record.is(CHANGED));
        let own: bool = record.read()?;
        // Its own rows of the home are reached without anyone's right.
        tx.home::<NoteTables>().signal(Head::of(CHANGED));
        Ok(if own { Reaction::Done } else { Reaction::Again })
    }
}

#[tokio::test]
async fn a_consumer_is_handed_a_record_in_the_transaction_of_its_reaction() {
    testkit::check_consumer::<Copier>();
    let store = testkit::store();
    let heard = store.signal(Head::of(CHANGED));
    let scope = ScopeId::Athanor(ids().0);
    let react = |payload: serde_json::Value| {
        store.write(Lane::Normal, move |tx| {
            let record = OutboxRecord {
                kind: CHANGED,
                source_id: "note_1".to_owned(),
                source_revision: Revision(3),
                payload,
            };
            let record = testkit::delivered(tx, Some(scope), record);
            assert_eq!(
                (record.scope(), record.source_id()),
                (Some(scope), "note_1")
            );
            assert_eq!(format!("{record:?}"), "record 1 of note.changed");
            Copier.react(tx, &record)
        })
    };
    assert_eq!(react(true.into()).await, Ok(Reaction::Done));
    assert_eq!(react(false.into()).await, Ok(Reaction::Again));
    assert_eq!(*heard.borrow(), 2);
    let unreadable = react("neither".into()).await;
    assert_eq!(unreadable.unwrap_err().class, prima::Class::Corrupt);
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
