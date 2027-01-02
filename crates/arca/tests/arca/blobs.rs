// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Bytes that are kept for whoever holds them, and for no longer.

use std::os::unix::fs::PermissionsExt as _;
use std::sync::Arc;

use arca::{
    BlobRef, Blobs, Changed, Charge, EndingCap, HolderId, PIECE_BYTES, PurgeTx, Purged, Quota,
    RowBytes, RowQuota, SharedTx, StagedBlob, StorageCeiling,
};
use prima::digest::Digest;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;
use prima::{Class, Reason};

use super::*;

/// The same for everyone.
struct Ceiling(CapacityCeiling);

impl Quota for Ceiling {
    fn ceiling(&self, _payer: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        Box::pin(async { Ok(self.0.into()) })
    }
}

pub(super) fn blobs(store: &Store, ceiling: CapacityCeiling) -> Blobs {
    store.blobs(Arc::new(Ceiling(ceiling)))
}

fn unlimited(store: &Store) -> Blobs {
    blobs(store, CapacityCeiling::Unlimited)
}

fn holder(name: &str) -> HolderId {
    HolderId(name.to_owned())
}

fn reason<T>(refused: Result<T, Refusal>) -> (Class, Reason) {
    let why = refused.err().expect("it is refused");
    (why.class, why.reason)
}

/// Stages `bytes` in `scope`, charged to `payer`.
pub(super) async fn stage(
    blobs: &Blobs,
    scope: ScopeId,
    payer: AthanorId,
    bytes: &[u8],
) -> (StagedBlob, Charge) {
    let charge = blobs.charge(payer, bytes.len() as u64).await.unwrap();
    let staged = blobs.stage(scope, &charge, bytes.to_owned()).await;
    (staged.unwrap(), charge)
}

const MISSING: (Class, Reason) = (Class::NotFound, Reason::new("blob_not_found"));
const FULL: (Class, Reason) = (Class::Forbidden, Reason::new("storage_quota_reached"));

pub(super) enum PaidRows {}

impl Domain for PaidRows {
    const PREFIX: &'static str = "paid_";
    const AFTER: &'static [&'static str] = &["sanctum_"];
    const MIGRATIONS: &'static [Migration] = &[Migration {
        name: "0001_paid",
        sql: "
            CREATE TABLE paid_limit (bytes INTEGER PRIMARY KEY) STRICT;
            CREATE TABLE paid_books (
                athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
                book INTEGER NOT NULL,
                PRIMARY KEY (athanor_id, book)
            ) STRICT;
            CREATE TABLE paid_notes (
                athanor_id TEXT NOT NULL REFERENCES sanctum_athanors (athanor_id),
                note INTEGER NOT NULL,
                book INTEGER NOT NULL,
                stored_bytes INTEGER NOT NULL CHECK (stored_bytes >= 0),
                yields_bytes INTEGER NOT NULL DEFAULT 0 CHECK (yields_bytes >= 0),
                PRIMARY KEY (athanor_id, note),
                FOREIGN KEY (athanor_id, book) REFERENCES paid_books (athanor_id, book)
                    ON DELETE CASCADE
            ) STRICT;",
    }];
    const TABLES: &'static [Table] = &[
        Table {
            name: "paid_limit",
            scope: TableScope::Home,
        },
        Table {
            name: "paid_books",
            scope: TableScope::Athanor,
        },
        Table {
            name: "paid_notes",
            scope: TableScope::Athanor,
        },
    ];
    const ROW_BYTES: &'static [RowBytes] = &[RowBytes {
        table: "paid_notes",
        column: "stored_bytes",
        yields: Some("yields_bytes"),
    }];
    const SEARCH: &'static [arca::SearchIndex] = &[];
}

arca::statements! { PaidRows;
    READ_LIMIT = query "SELECT bytes AS n FROM paid_limit";
    DROP_LIMIT = delete paid_limit where "1";
    SET_LIMIT = insert paid_limit (bytes);
    PAID_BOOK = insert paid_books (book);
    PAID_NOTE = insert paid_notes (note, book, stored_bytes);
    RESIZE_NOTE = update paid_notes set "stored_bytes = :stored_bytes" where "note = :note";
    NOTE_YIELDS = update paid_notes set "yields_bytes = stored_bytes" where "note = :note";
    DROP_NOTE = delete paid_notes where "note = :note";
    DROP_BOOK = delete paid_books where "book = :book";
}

pub(super) async fn home_with_row_bytes() -> Opening {
    const DOMAINS: &[DomainSpec] = &[PEOPLE, NOTES, DomainSpec::of::<PaidRows>()];
    let opening = admitted(testkit::opening_with_domains(&testkit::clock(), DOMAINS)).await;
    mine(&opening.store, |rows| {
        for book in [1, 2] {
            rows.run(PAID_BOOK, [("book", Value::Integer(book))])?;
        }
        Ok(())
    })
    .await
    .unwrap();
    opening
}

pub(super) fn paid_note(note: i64, book: i64, bytes: i64) -> [(&'static str, Value<'static>); 3] {
    [
        ("note", Value::Integer(note)),
        ("book", Value::Integer(book)),
        ("stored_bytes", Value::Integer(bytes)),
    ]
}

pub(super) async fn stored(store: &Store, cap: &Arc<SecurityCap>, payer: AthanorId) -> u64 {
    let cap = cap.clone();
    store
        .read(move |tx| tx.security(&cap).stored(payer))
        .await
        .unwrap()
}

struct CurrentLimit;

impl Quota for CurrentLimit {
    fn ceiling(&self, _payer: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        let ceiling = StorageCeiling::in_transaction(|tx| {
            let limit: Option<Num> = tx.home::<PaidRows>().one(READ_LIMIT, ())?;
            Ok(limit.map_or(CapacityCeiling::Unlimited, |Num(bytes)| {
                CapacityCeiling::At(bytes.try_into().unwrap())
            }))
        });
        Box::pin(async { Ok(ceiling) })
    }
}

#[tokio::test]
async fn row_bytes_use_the_limit_in_the_writing_transaction() {
    let Opening { store, cap, .. } = home_with_row_bytes().await;
    let cap = Arc::new(cap);
    let payer = ids().0;
    let blobs = store.blobs(Arc::new(CurrentLimit));
    let allowance = Arc::new(blobs.allowance(payer).await.unwrap());
    let limit = |bytes| {
        store.write(Lane::Control, move |tx| {
            let rows = tx.home::<PaidRows>();
            rows.run(DROP_LIMIT, ())?;
            rows.run(SET_LIMIT, [("bytes", Value::Integer(bytes))])?;
            Ok::<_, StoreError>(())
        })
    };
    let add = |bytes| {
        let allowance = allowance.clone();
        mine(&store, move |rows| {
            rows.run_charged(
                PAID_NOTE,
                paid_note(1, 1, bytes),
                RowQuota::Within(&allowance),
            )
        })
    };

    limit(10).await.unwrap();
    assert_eq!(add(11).await, Err(StoreError::StorageQuota));
    limit(0).await.unwrap();
    assert_eq!(add(0).await, Err(StoreError::StorageQuota));
    assert_eq!(reason(blobs.charge(payer, 0).await), FULL);
    store
        .write(Lane::Control, move |tx| {
            tx.athanor(&testkit::athanor(tx, payer)).run_charged(
                PAID_NOTE,
                paid_note(1, 1, 3),
                RowQuota::Ending,
            )
        })
        .await
        .unwrap();
    assert_eq!(stored(&store, &cap, payer).await, 3);
}

/// What gives way is counted as any other, and takes no room from what is
/// charged for: with it there the payer is past their ceiling by so much as has
/// to go. What does not give way still does.
#[tokio::test]
async fn row_bytes_that_give_way_leave_their_room_to_what_comes() {
    let Opening { store, cap, .. } = home_with_row_bytes().await;
    let (cap, payer) = (Arc::new(cap), ids().0);
    let limited = blobs(&store, CapacityCeiling::At(10));
    let allowance = Arc::new(limited.allowance(payer).await.unwrap());
    let ends = |note, bytes| {
        store.write(Lane::Control, move |tx| {
            let rows = tx.athanor(&testkit::athanor(tx, payer));
            rows.run_charged(PAID_NOTE, paid_note(note, 1, bytes), RowQuota::Ending)
        })
    };
    let past = async || {
        let (of, too) = (allowance.clone(), allowance.clone());
        let read = store.read(move |tx| of.past(tx)).await.unwrap();
        let written = store.write(Lane::Control, move |tx| too.past(tx));
        assert_eq!(written.await.unwrap(), read);
        read
    };
    ends(1, 3).await.unwrap();
    ends(2, 6).await.unwrap();
    assert_eq!(reason(limited.charge(payer, 2).await), FULL);
    let gives_way = store.write(Lane::Control, move |tx| {
        let rows = tx.athanor(&testkit::athanor(tx, payer));
        let note = [("note", Value::Integer(2))];
        rows.run_charged(NOTE_YIELDS, note, RowQuota::Ending)
    });
    gives_way.await.unwrap();
    assert_eq!(reason(limited.charge(payer, 8).await), FULL);
    // What is charged for and not stored puts nobody past it.
    let charge = limited.charge(payer, 7).await.unwrap();
    assert_eq!((stored(&store, &cap, payer).await, past().await), (9, 0));
    // Nor what is staged, though it counts until it is let go of.
    let staged = limited.stage(athanor_scope(), &charge, b"a video".to_vec());
    let staged = staged.await.unwrap();
    assert_eq!((stored(&store, &cap, payer).await, past().await), (16, 0));
    drop((staged, charge));
    let within = allowance.clone();
    let adds = |bytes| {
        let within = within.clone();
        mine(&store, move |rows| {
            rows.run_charged(PAID_NOTE, paid_note(3, 1, bytes), RowQuota::Within(&within))
        })
    };
    assert_eq!(adds(8).await, Err(StoreError::StorageQuota));
    adds(7).await.unwrap();
    assert_eq!((stored(&store, &cap, payer).await, past().await), (16, 6));
    // Without a ceiling nobody is past it, and with none of it all is.
    for (ceiling, past) in [
        (CapacityCeiling::Unlimited, 0),
        (CapacityCeiling::At(0), 16),
    ] {
        let allowance = blobs(&store, ceiling).allowance(payer).await.unwrap();
        let read = store.read(move |tx| allowance.past(tx)).await;
        assert_eq!(read, Ok(past));
    }
}

#[test]
fn row_bytes_need_a_nonnegative_column_constraint() {
    const TABLES: &[Table] = &[Table {
        name: "paid_items",
        scope: TableScope::Athanor,
    }];
    const BYTES: &[RowBytes] = &[RowBytes {
        table: "paid_items",
        column: "stored_bytes",
        yields: None,
    }];
    const UNCHECKED: &[Migration] = &[Migration {
        name: "0001_paid",
        sql: "CREATE TABLE paid_items (
            athanor_id TEXT NOT NULL, stored_bytes INTEGER NOT NULL,
            PRIMARY KEY (athanor_id)
        ) STRICT;",
    }];
    let domain = DomainSpec {
        migrations: UNCHECKED,
        tables: TABLES,
        row_bytes: BYTES,
        statements: &[],
        ..DomainSpec::of::<PaidRows>()
    };
    let why = testkit::unfit(&[PEOPLE, domain]).expect("the byte column needs a CHECK");
    assert!(why.contains("paid_items") && why.contains("CHECK"), "{why}");
}

#[tokio::test]
async fn row_bytes_reject_negative_charges_in_all_write_modes() {
    let Opening { store, cap, .. } = home_with_row_bytes().await;
    let payer = ids().0;
    let allowance = unlimited(&store).allowance(payer).await.unwrap();
    let rejected = mine(&store, move |rows| {
        rows.run_charged(PAID_NOTE, paid_note(1, 1, -1), RowQuota::Within(&allowance))
    })
    .await;
    assert_eq!(rejected, Err(StoreError::Internal));
    let rejected = store
        .write(Lane::Control, move |tx| {
            tx.athanor(&testkit::athanor(tx, payer)).run_charged(
                PAID_NOTE,
                paid_note(1, 1, -1),
                RowQuota::Ending,
            )
        })
        .await;
    assert_eq!(rejected, Err(StoreError::Internal));
    assert_eq!(stored(&store, &Arc::new(cap), payer).await, 0);
}

#[tokio::test]
async fn row_bytes_and_blob_admission_agree_on_abandoned_staging() {
    let Opening { store, cap, .. } = home_with_row_bytes().await;
    let cap = Arc::new(cap);
    let payer = ids().0;
    let blobs = blobs(&store, CapacityCeiling::At(10));
    let (staged, charge) = stage(&blobs, athanor_scope(), payer, b"0123456789").await;
    drop(charge);
    assert_eq!(stored(&store, &cap, payer).await, 10);
    assert_eq!(reason(blobs.charge(payer, 1).await), FULL);

    let allowance = Arc::new(blobs.allowance(payer).await.unwrap());
    let add = || {
        let allowance = allowance.clone();
        mine(&store, move |rows| {
            rows.run_charged(PAID_NOTE, paid_note(1, 1, 10), RowQuota::Within(&allowance))
        })
    };
    assert_eq!(add().await, Err(StoreError::StorageQuota));
    drop(staged);
    assert_eq!(stored(&store, &cap, payer).await, 0);
    assert!(blobs.charge(payer, 10).await.is_ok());
    add().await.unwrap();
    assert_eq!(stored(&store, &cap, payer).await, 10);
}

#[tokio::test]
async fn row_bytes_admit_a_batch_of_256_run_events() {
    let Opening { store, cap, .. } = home_with_row_bytes().await;
    let cap = Arc::new(cap);
    let payer = ids().0;
    let unlimited = unlimited(&store);
    for chunk in 0..30 {
        let allowance = unlimited.allowance(payer).await.unwrap();
        mine(&store, move |rows| {
            for event in chunk * 1000..(chunk + 1) * 1000 {
                rows.run_charged(
                    PAID_NOTE,
                    paid_note(event, 1, 100),
                    RowQuota::Within(&allowance),
                )?;
            }
            Ok(())
        })
        .await
        .unwrap();
    }
    let add_events = async |first, limit| {
        let allowance = blobs(&store, CapacityCeiling::At(limit))
            .allowance(payer)
            .await
            .unwrap();
        store
            .write_within(
                Lane::Normal,
                std::time::Duration::from_millis(250),
                move |tx| {
                    let rows = tx.athanor(&testkit::athanor(tx, payer));
                    for event in first..first + 256 {
                        rows.run_charged(
                            PAID_NOTE,
                            paid_note(event, 1, 100),
                            RowQuota::Within(&allowance),
                        )?;
                    }
                    Ok(())
                },
            )
            .await
    };
    let after = 3_000_000 + 256 * 100;
    add_events(30_000, after).await.unwrap();
    assert_eq!(stored(&store, &cap, payer).await, after);
    assert_eq!(
        add_events(30_256, after + 255 * 100).await,
        Err(StoreError::StorageQuota)
    );
    assert_eq!(stored(&store, &cap, payer).await, after);
}

#[tokio::test]
async fn row_bytes_reuse_bytes_released_in_the_same_transaction() {
    let Opening { store, cap, .. } = home_with_row_bytes().await;
    let cap = Arc::new(cap);
    let payer = ids().0;
    let blobs = blobs(&store, CapacityCeiling::At(10));
    let (staged, charge) = stage(&blobs, athanor_scope(), payer, b"blob").await;
    let allowance = blobs.allowance(payer).await.unwrap();
    mine(&store, move |rows| {
        let limit = RowQuota::Within(&allowance);
        rows.run_charged(PAID_NOTE, paid_note(1, 1, 6), limit)?;
        drop((staged, charge));
        rows.run_charged(PAID_NOTE, paid_note(2, 2, 4), RowQuota::Within(&allowance))?;
        rows.run(DROP_BOOK, [("book", Value::Integer(1))])?;
        rows.run_charged(PAID_NOTE, paid_note(3, 2, 6), RowQuota::Within(&allowance))?;
        Ok(())
    })
    .await
    .unwrap();
    assert_eq!(stored(&store, &cap, payer).await, 10);
}

#[tokio::test]
async fn row_bytes_share_the_blob_limit_and_roll_back_on_refusal() {
    let Opening { store, cap, .. } = home_with_row_bytes().await;
    let cap = Arc::new(cap);
    let payer = ids().0;
    let blobs = blobs(&store, CapacityCeiling::At(10));
    keep(&blobs, &store, 1, b"blob").await.unwrap();
    let promised = blobs.charge(payer, 3).await.unwrap();
    let allowance = blobs.allowance(payer).await.unwrap();
    let refused = mine(&store, move |rows| {
        let _ = rows.run_charged(PAID_NOTE, paid_note(1, 1, 4), RowQuota::Within(&allowance));
        Ok(())
    })
    .await;
    assert_eq!(reason(refused.map_err(Refusal::from)), FULL);
    assert_eq!(stored(&store, &cap, payer).await, 4);
    drop(promised);

    let allowance = blobs.allowance(payer).await.unwrap();
    mine(&store, move |rows| {
        rows.run_charged(PAID_NOTE, paid_note(1, 1, 4), RowQuota::Within(&allowance))?;
        Ok(())
    })
    .await
    .unwrap();
    assert_eq!(stored(&store, &cap, payer).await, 8);
    assert_eq!(stored(&store, &cap, other()).await, 0);
    assert_eq!(reason(blobs.charge(payer, 3).await), FULL);

    let allowance = blobs.allowance(payer).await.unwrap();
    mine(&store, move |rows| {
        let params = [
            ("note", Value::Integer(1)),
            ("stored_bytes", Value::Integer(1)),
        ];
        rows.run_charged(RESIZE_NOTE, params, RowQuota::Within(&allowance))?;
        Ok(())
    })
    .await
    .unwrap();
    assert_eq!(stored(&store, &cap, payer).await, 5);
    assert!(blobs.charge(payer, 5).await.is_ok());
}

#[tokio::test]
async fn row_bytes_roll_back_a_replacement_when_the_caller_catches_the_refusal() {
    let Opening { store, cap, .. } = home_with_row_bytes().await;
    let cap = Arc::new(cap);
    let payer = ids().0;
    let allowance = unlimited(&store).allowance(payer).await.unwrap();
    mine(&store, move |rows| {
        rows.run_charged(PAID_NOTE, paid_note(1, 1, 1), RowQuota::Within(&allowance))
    })
    .await
    .unwrap();

    for limit in [1, 0] {
        let allowance = blobs(&store, CapacityCeiling::At(limit))
            .allowance(payer)
            .await
            .unwrap();
        let refused = mine(&store, move |rows| {
            rows.run(DROP_NOTE, [("note", Value::Integer(1))])?;
            let replacement =
                rows.run_charged(PAID_NOTE, paid_note(1, 1, 2), RowQuota::Within(&allowance));
            assert_eq!(replacement, Err(StoreError::StorageQuota));
            Ok(())
        })
        .await;
        assert_eq!(refused, Err(StoreError::StorageQuota), "ceiling {limit}");
        assert_eq!(stored(&store, &cap, payer).await, 1);
    }
}

#[tokio::test]
async fn row_bytes_leave_storage_on_delete_cascade_and_purge() {
    let Opening { store, cap, .. } = home_with_row_bytes().await;
    let cap = Arc::new(cap);
    let payer = ids().0;
    let allowance = unlimited(&store).allowance(payer).await.unwrap();
    mine(&store, move |rows| {
        for (note, book) in [(1, 1), (2, 1), (3, 2)] {
            rows.run_charged(
                PAID_NOTE,
                paid_note(note, book, 3),
                RowQuota::Within(&allowance),
            )?;
        }
        Ok(())
    })
    .await
    .unwrap();
    assert_eq!(stored(&store, &cap, payer).await, 9);

    mine(&store, |rows| {
        rows.run(DROP_NOTE, [("note", Value::Integer(1))])
    })
    .await
    .unwrap();
    assert_eq!(stored(&store, &cap, payer).await, 6);
    mine(&store, |rows| {
        rows.run(DROP_BOOK, [("book", Value::Integer(1))])
    })
    .await
    .unwrap();
    assert_eq!(stored(&store, &cap, payer).await, 3);

    let for_purge = cap.clone();
    store
        .write(Lane::Control, move |tx| {
            let gone = PurgeCap::mint(&for_purge, tx, athanor_scope());
            tx.purge(&gone).rows::<PaidRows>(20)
        })
        .await
        .unwrap();
    assert_eq!(stored(&store, &cap, payer).await, 0);
}

#[tokio::test]
async fn row_bytes_are_counted_even_when_the_home_ends_work_over_quota() {
    let Opening { store, cap, .. } = home_with_row_bytes().await;
    let cap = Arc::new(cap);
    let payer = ids().0;
    let blobs = blobs(&store, CapacityCeiling::At(1));
    let no_quota = mine(&store, |rows| rows.run(PAID_NOTE, paid_note(1, 1, 3))).await;
    assert_eq!(no_quota, Err(StoreError::Internal));
    let wrong = blobs.allowance(other()).await.unwrap();
    let not_theirs = mine(&store, move |rows| {
        rows.run_charged(PAID_NOTE, paid_note(1, 1, 3), RowQuota::Within(&wrong))
    })
    .await;
    assert_eq!(not_theirs, Err(StoreError::Internal));
    let not_ending = mine(&store, |rows| {
        rows.run_charged(PAID_NOTE, paid_note(1, 1, 3), RowQuota::Ending)
    })
    .await;
    assert_eq!(not_ending, Err(StoreError::Internal));

    store
        .write(Lane::Control, move |tx| {
            tx.athanor(&testkit::athanor(tx, payer)).run_charged(
                PAID_NOTE,
                paid_note(1, 1, 3),
                RowQuota::Ending,
            )
        })
        .await
        .unwrap();
    assert_eq!(stored(&store, &cap, payer).await, 3);
    assert_eq!(reason(blobs.charge(payer, 1).await), FULL);
}

/// Two people who sit in one thread, each with an athanor to pay from.
fn members() -> [(PersonId, AthanorId); 2] {
    [(ids().2, ids().0), (PersonId::mint(1, [8; 10]), other())]
}

fn thread_scope() -> ScopeId {
    ScopeId::Shared(ids().1)
}

/// A home with a folder, which is gone with it.
struct Placed {
    folder: Folder,
    clock: Clock,
    opening: Opening,
}

impl Placed {
    async fn new() -> Self {
        let (folder, clock) = (Folder::new(), testkit::clock());
        let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
        let opening = admitted(opening).await;
        Self {
            folder,
            clock,
            opening,
        }
    }

    async fn again(self) -> Self {
        let Self {
            folder,
            clock,
            opening,
        } = self;
        opening.lease.release().await.unwrap();
        let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
        Self {
            folder,
            clock,
            opening,
        }
    }

    /// The next opening, where the rows of `which` list no piece, as those
    /// that were stored before any did.
    async fn unlisted(self, which: &str) -> Self {
        let Self {
            folder,
            clock,
            opening,
        } = self;
        opening.lease.release().await.unwrap();
        drop(opening.store);
        testkit::by_hand(&folder, &format!("UPDATE blobs SET pieces = x'' {which}"));
        let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
        Self {
            folder,
            clock,
            opening,
        }
    }

    fn store(&self) -> &Store {
        &self.opening.store
    }

    /// Every file of a blob there is, whole or not.
    fn files(&self) -> Vec<String> {
        files_of(&self.folder)
    }
}

/// The files in `blobs`, each by its folder and its name.
pub(super) fn files_of(folder: &Path) -> Vec<String> {
    let mut found = Vec::new();
    for scope in std::fs::read_dir(folder.join("blobs")).unwrap() {
        let scope = scope.unwrap();
        for file in std::fs::read_dir(scope.path()).unwrap() {
            let names = [scope.file_name(), file.unwrap().file_name()];
            found.push(names.map(|name| name.into_string().unwrap()).join("/"));
        }
    }
    found.sort();
    found
}

fn file(scope: ScopeId, bytes: &[u8]) -> String {
    format!("{scope}/{}", Digest::of(bytes).hex())
}

/// Writes a note that refers to what was staged, held by `note-<seq>`.
pub(super) fn attach(
    rows: &impl ScopedTx,
    seq: i64,
    staged: StagedBlob,
    charge: Charge,
) -> Result<BlobRef, StoreError> {
    let name = format!("note-{seq}");
    let blob = rows.publish_blob(staged, holder(&name), charge)?;
    refer(rows, seq, blob, &name)?;
    Ok(blob)
}

fn refer(rows: &impl ScopedTx, seq: i64, blob: BlobRef, name: &str) -> Result<(), StoreError> {
    let row = [
        ("seq", Value::Integer(seq)),
        ("body", Value::Text("")),
        ("body_blob", Value::Text(&blob.digest.to_string())),
        ("holder", Value::Text(name)),
    ];
    rows.run(ATTACH, row).map(drop)
}

/// Has that note refer to nothing.
fn unrefer(rows: &impl ScopedTx, seq: i64) -> Result<(), StoreError> {
    let row = [
        ("seq", Value::Integer(seq)),
        ("body_blob", Value::Null),
        ("holder", Value::Null),
    ];
    rows.run(REFER, row).map(drop)
}

/// Deletes that note, and lets go of what it held.
pub(super) fn detach(rows: &impl ScopedTx, number: i64) -> Result<(), StoreError> {
    rows.run(DROP, seq(number))?;
    rows.release_blob(holder(&format!("note-{number}")))
}

/// Charges for `bytes`, stages them and attaches them to a note of `mine`.
async fn keep(blobs: &Blobs, store: &Store, seq: i64, bytes: &[u8]) -> Result<BlobRef, Refusal> {
    let mine = ids().0;
    let charge = blobs.charge(mine, bytes.len() as u64).await?;
    let staged = blobs.stage(athanor_scope(), &charge, bytes.to_owned());
    let staged = staged.await?;
    let kept = store.write(Lane::Normal, move |tx| {
        let grant = testkit::athanor(tx, mine);
        attach(&tx.athanor(&grant), seq, staged, charge)
    });
    Ok(kept.await?)
}

async fn mine<T: Send + 'static>(
    store: &Store,
    f: impl for<'t, 'x> FnOnce(&arca::AthanorTx<'t, 'x>) -> Result<T, StoreError> + Send + 'static,
) -> Result<T, StoreError> {
    let done = store.write(Lane::Normal, move |tx| {
        f(&tx.athanor(&testkit::athanor(tx, ids().0)))
    });
    done.await
}

async fn ours<T: Send + 'static>(
    store: &Store,
    who: PersonId,
    f: impl for<'t, 'x> FnOnce(&SharedTx<'t, 'x>) -> Result<T, StoreError> + Send + 'static,
) -> Result<T, StoreError> {
    let done = store.write(Lane::Normal, move |tx| {
        f(&tx.shared(&testkit::seated(tx, ids().1, who)))
    });
    done.await
}

#[tokio::test]
async fn what_a_row_holds_is_read_back_until_it_is_let_go_of() {
    let placed = Placed::new().await;
    let in_memory = home(&testkit::clock()).await;
    for store in [placed.store(), &in_memory.store] {
        let blobs = unlimited(store);
        let kept = keep(&blobs, store, 1, b"a file").await.unwrap();
        assert_eq!((kept.scope, kept.size), (athanor_scope(), 6));
        assert_eq!(kept.digest, Digest::of(b"a file"));
        // What the row says is all there is to find it by.
        let said: Option<Body> = mine(store, |rows| rows.one(ATTACHED, seq(1)))
            .await
            .unwrap();
        assert_eq!(said, Some(Body(kept.digest.to_string())));
        assert_eq!(blobs.read(&kept).await.unwrap(), b"a file");
        assert_eq!(store.collect().await, Ok(0));
        assert_eq!(blobs.read(&kept).await.unwrap(), b"a file");

        let elsewhere = BlobRef {
            scope: thread_scope(),
            ..kept
        };
        let missing = (Class::NotFound, Reason::new("blob_not_found"));
        assert_eq!(reason(blobs.read(&elsewhere).await), missing);
        mine(store, |rows| detach(rows, 1)).await.unwrap();
        // Nobody reads it from then on, though its bytes are there still.
        assert_eq!(reason(blobs.read(&kept).await), missing);
        assert_eq!(store.collect().await, Ok(1));
        assert_eq!(store.collect().await, Ok(0));
    }
    assert_eq!(placed.files(), [""; 0]);
}

#[tokio::test]
async fn a_blob_is_for_its_homes_user_alone_and_leaves_nothing_beside_it() {
    let placed = Placed::new().await;
    let store = placed.store();
    keep(&unlimited(store), store, 1, b"a file").await.unwrap();
    let kept = file(athanor_scope(), b"a file");
    assert_eq!(placed.files(), [kept.as_str()]);
    let blobs = placed.folder.join("blobs");
    let mode = |path: &Path| path.metadata().unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(&blobs), 0o700);
    assert_eq!(mode(blobs.join(&kept).parent().unwrap()), 0o700);
    assert_eq!(mode(&blobs.join(&kept)), 0o600);
}

/// Both offer the very same bytes. There is one file, each is charged for
/// it, and it goes with whichever offer ends last.
#[tokio::test]
async fn bytes_two_members_hold_stay_until_both_let_go_in_either_order() {
    const BYTES: &[u8] = b"the same photograph";
    let size = BYTES.len() as u64;
    let bytes = file(thread_scope(), BYTES);
    for first in [0, 1] {
        let placed = Placed::new().await;
        let in_memory = home(&testkit::clock()).await;
        for (store, on_disk) in [(placed.store(), true), (&in_memory.store, false)] {
            // Enough for this once, and for nothing else.
            let blobs = blobs(store, CapacityCeiling::At(size));
            let mut kept = None;
            for (seq, (person, payer)) in (0..).zip(members()) {
                let charge = blobs.charge(payer, size).await.unwrap();
                assert_eq!((charge.payer(), charge.bytes()), (payer, size));
                let staged = blobs.stage(thread_scope(), &charge, BYTES.to_owned());
                let staged = staged.await.unwrap();
                let offered = ours(store, person, move |rows| attach(rows, seq, staged, charge));
                kept = Some(offered.await.unwrap());
            }
            let kept = kept.unwrap();
            let full = (Class::Forbidden, Reason::new("storage_quota_reached"));
            for (_, payer) in members() {
                assert_eq!(reason(blobs.charge(payer, 1).await), full);
            }
            for (left, who) in [(1, first), (0, 1 - first)] {
                assert_eq!(blobs.read(&kept).await.unwrap(), BYTES);
                if on_disk {
                    assert_eq!(placed.files(), [bytes.as_str()]);
                }
                let seq = i64::try_from(who).unwrap();
                let (person, payer) = members()[who];
                ours(store, person, move |rows| detach(rows, seq))
                    .await
                    .unwrap();
                // Its own payer has the room again, and the other not.
                assert!(blobs.charge(payer, size).await.is_ok());
                let (_, others) = members()[1 - who];
                let still = blobs.charge(others, size).await.is_err();
                assert_eq!(still, left == 1, "{who} let go");
                assert_eq!(store.collect().await, Ok(1 - left));
            }
            if on_disk {
                assert_eq!(placed.files(), [""; 0]);
            }
        }
    }
}

#[tokio::test]
async fn one_charge_covers_both_copies_of_a_move_and_no_third() {
    let store = home(&testkit::clock()).await.store;
    let blobs = blobs(&store, CapacityCeiling::At(12));
    let payer = ids().0;
    let mut charge = blobs.charge(payer, 12).await.unwrap();
    // The payer has nothing left while it is held, though nothing is stored.
    let full = (Class::Forbidden, Reason::new("storage_quota_reached"));
    assert_eq!(reason(blobs.charge(payer, 1).await), full);
    let second = charge.part(6).unwrap();
    assert_eq!((charge.bytes(), second.bytes()), (6, 6));
    let custody = blobs.stage(athanor_scope(), &charge, b"a file".to_vec());
    let custody = custody.await.unwrap();
    // It was for these two, and is not good for more.
    let uncharged = (Class::Internal, Reason::new("storage_not_charged"));
    let third = blobs.stage(athanor_scope(), &charge, b"x".to_vec()).await;
    assert_eq!(reason(third), uncharged);
    assert_eq!(reason(charge.part(1)), uncharged);
    let accepted = mine(&store, move |rows| attach(rows, 1, custody, charge));
    accepted.await.unwrap();
    assert_eq!(reason(blobs.charge(payer, 1).await), full);
    let placed = blobs.stage(athanor_scope(), &second, b"a file".to_vec());
    let placed = placed.await.unwrap();
    let completed = mine(&store, move |rows| {
        attach(rows, 2, placed, second)?;
        detach(rows, 1)
    });
    completed.await.unwrap();
    // The one that is left is charged once.
    assert_eq!(reason(blobs.charge(payer, 7).await), full);
    assert!(blobs.charge(payer, 6).await.is_ok());
    assert_eq!(store.collect().await, Ok(0));
}

#[tokio::test]
async fn a_payer_is_charged_no_more_than_their_ceiling_whoever_asks_at_once() {
    let store = home(&testkit::clock()).await.store;
    let payer = ids().0;
    let limited = blobs(&store, CapacityCeiling::At(10));
    let (one, two) = tokio::join!(limited.charge(payer, 6), limited.charge(payer, 6));
    assert_eq!(one.is_ok() as u8 + two.is_ok() as u8, 1);
    // Each payer has a ceiling of their own.
    assert!(limited.charge(other(), 10).await.is_ok());
    // What nobody drew is given back.
    drop((one, two));
    assert!(limited.charge(payer, 10).await.is_ok());
    assert!(limited.charge(payer, 11).await.is_err());
    assert!(limited.charge(payer, u64::MAX).await.is_err());
    // At zero nothing may start, however small.
    let none = blobs(&store, CapacityCeiling::At(0));
    assert!(none.charge(payer, 0).await.is_err());
    assert!(unlimited(&store).charge(payer, 1 << 30).await.is_ok());
}

/// It would be collected as if it had been let go of.
#[tokio::test]
async fn a_blob_no_row_refers_to_is_not_published() {
    let store = home(&testkit::clock()).await.store;
    let blobs = unlimited(&store);
    let staged = |bytes: &'static [u8]| {
        let blobs = &blobs;
        async move {
            let charge = blobs.charge(ids().0, bytes.len() as u64).await.unwrap();
            let staged = blobs.stage(athanor_scope(), &charge, bytes.to_owned());
            (staged.await.unwrap(), charge)
        }
    };
    let (lost, charge) = staged(b"lost").await;
    let published = mine(&store, move |rows| {
        rows.publish_blob(lost, holder("nobody"), charge)
    });
    assert_eq!(published.await, Err(StoreError::Internal));
    // One of another scope refers to its own scope's and not to this.
    let (lost, charge) = staged(b"lost").await;
    let published = store.write(Lane::Normal, move |tx| {
        let theirs = testkit::athanor(tx, other());
        refer(&tx.athanor(&theirs), 1, lost.blob(), "nobody")?;
        let grant = testkit::athanor(tx, ids().0);
        tx.athanor(&grant)
            .publish_blob(lost, holder("nobody"), charge)
    });
    assert_eq!(published.await, Err(StoreError::Internal));
    // One that says it is another's is not this holder's.
    let (lost, charge) = staged(b"lost").await;
    let published = mine(&store, move |rows| {
        refer(rows, 1, lost.blob(), "somebody")?;
        rows.publish_blob(lost, holder("nobody"), charge)
    });
    assert_eq!(published.await, Err(StoreError::Internal));
    // One that is let go of in the same transaction needs none.
    let (brief, charge) = staged(b"brief").await;
    let published = mine(&store, move |rows| {
        rows.publish_blob(brief, holder("brief"), charge)?;
        rows.release_blob(holder("brief"))
    });
    assert_eq!(published.await, Ok(()));
    assert_eq!(store.collect().await, Ok(2));
}

#[tokio::test]
async fn what_was_staged_is_published_where_and_for_whom_it_was_and_nowhere_else() {
    let clock = testkit::clock();
    let (here, elsewhere) = (home(&clock).await.store, home(&clock).await.store);
    let blobs = unlimited(&here);
    let of = async |payer: AthanorId| {
        let charge = blobs.charge(payer, 1).await.unwrap();
        let staged = blobs.stage(athanor_scope(), &charge, b"a".to_vec());
        (staged.await.unwrap(), charge)
    };
    // In another scope.
    let (staged, charge) = of(ids().0).await;
    let wrong = ours(&here, ids().2, move |rows| attach(rows, 1, staged, charge));
    assert_eq!(wrong.await, Err(StoreError::Internal));
    // In another opening.
    let (staged, charge) = of(ids().0).await;
    let wrong = mine(&elsewhere, move |rows| attach(rows, 1, staged, charge));
    assert_eq!(wrong.await, Err(StoreError::Internal));
    // On another's charge, of what each may pay for.
    let (staged, _own) = of(ids().0).await;
    let others = blobs.charge(other(), 1).await.unwrap();
    let wrong = mine(&here, move |rows| attach(rows, 1, staged, others));
    assert_eq!(wrong.await, Err(StoreError::Internal));
    // As what it is called while nobody holds it.
    let (staged, charge) = of(ids().0).await;
    let wrong = mine(&here, move |rows| {
        rows.publish_blob(staged, holder("staged:x"), charge)
    });
    assert_eq!(wrong.await, Err(StoreError::Internal));
    // The control.
    let (staged, charge) = of(ids().0).await;
    let right = mine(&here, move |rows| attach(rows, 1, staged, charge));
    assert!(right.await.is_ok());
}

#[tokio::test]
async fn a_transaction_that_comes_to_nothing_holds_and_lets_go_of_nothing() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let kept = keep(&blobs, store, 1, b"kept").await.unwrap();
    let undone = mine(store, |rows| {
        detach(rows, 1)?;
        Err::<(), _>(StoreError::Unavailable)
    });
    assert!(undone.await.is_err());
    let charge = blobs.charge(ids().0, 4).await.unwrap();
    let staged = blobs.stage(athanor_scope(), &charge, b"lost".to_vec());
    let staged = staged.await.unwrap();
    // Somebody has it still.
    assert_eq!(store.collect().await, Ok(0));
    let undone = mine(store, move |rows| {
        attach(rows, 2, staged, charge)?;
        Err::<(), _>(StoreError::Unavailable)
    });
    assert!(undone.await.is_err());
    assert_eq!(store.collect().await, Ok(1));
    assert_eq!(placed.files(), [file(athanor_scope(), b"kept")]);
    assert_eq!(blobs.read(&kept).await.unwrap(), b"kept");
}

/// Whoever stages and stops waiting leaves nothing that stays.
#[tokio::test]
async fn a_staging_nobody_waits_for_is_collected() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let charge = blobs.charge(ids().0, 4).await.unwrap();
    let mut staging = Box::pin(blobs.stage(athanor_scope(), &charge, b"left".to_vec()));
    let begun =
        std::future::poll_fn(|cx| std::task::Poll::Ready(staging.as_mut().poll(cx).is_pending()));
    begun.await;
    drop(staging);
    // It ends by itself, and the collector finds it whenever that is.
    let gone = async { while store.collect().await != Ok(1) {} };
    soon(gone).await;
    assert_eq!(placed.files(), [""; 0]);
}

/// What was staged for a payer is theirs to pay for while somebody has it, and
/// no longer: whatever came to nothing leaves its room to the next, though it
/// is on the disk until it is collected.
#[tokio::test]
async fn a_staging_nobody_has_is_charged_to_nobody() {
    let placed = Placed::new().await;
    let (store, payer) = (placed.store(), ids().0);
    let limited = blobs(store, CapacityCeiling::At(10));
    let left = stage(&limited, athanor_scope(), payer, b"it is left").await;
    assert_eq!(reason(limited.charge(payer, 1).await), FULL);
    drop(left);
    assert_eq!(placed.files().len(), 1, "nobody has collected it");
    let kept = stage(&limited, athanor_scope(), payer, b"what stays").await;
    assert_eq!(reason(limited.charge(payer, 1).await), FULL);
    assert_eq!(store.collect().await, Ok(1));
    drop(kept);
}

#[tokio::test]
async fn a_holder_that_holds_the_same_bytes_again_is_charged_once() {
    let store = home(&testkit::clock()).await.store;
    let blobs = blobs(&store, CapacityCeiling::At(10));
    let bytes = || b"12345".to_vec();
    for round in 0..3 {
        let charge = blobs.charge(ids().0, 5).await.unwrap();
        let staged = blobs.stage(athanor_scope(), &charge, bytes()).await;
        let staged = staged.unwrap();
        let again = mine(&store, move |rows| {
            // Let go of or not, before it is held again.
            if round == 1 {
                rows.release_blob(holder("file"))?;
            }
            let blob = rows.publish_blob(staged, holder("file"), charge)?;
            if round == 0 {
                refer(rows, 1, blob, "file")?;
            }
            Ok(blob)
        });
        let blob = again.await.unwrap();
        assert_eq!(store.collect().await, Ok(0));
        assert_eq!(blobs.read(&blob).await.unwrap(), bytes());
    }
    assert!(blobs.charge(ids().0, 5).await.is_ok());
    assert!(blobs.charge(ids().0, 6).await.is_err());
}

#[tokio::test]
async fn the_collector_finds_what_no_row_holds_however_it_came_to_be() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let kept = keep(&blobs, store, 1, b"kept").await.unwrap();
    // A domain that deleted its row and did not say what the row held.
    keep(&blobs, store, 2, b"forgotten").await.unwrap();
    mine(store, |rows| rows.run(DROP, seq(2)).map(drop))
        .await
        .unwrap();
    // What an opening staged that is gone.
    let charge = blobs.charge(ids().0, 5).await.unwrap();
    let staged = blobs.stage(athanor_scope(), &charge, b"stale".to_vec());
    std::mem::forget(staged.await.unwrap());
    drop((charge, blobs));
    // What it was writing then, and what it wrote and had no row for.
    let folder = placed.folder.join("blobs");
    std::fs::write(folder.join("staging/half"), "ha").unwrap();
    let stray = folder.join(file(thread_scope(), b"stray"));
    made(stray.parent().unwrap());
    written(&stray, "stray");
    assert_eq!(placed.files().len(), 5);
    let placed = placed.again().await;
    let store = placed.store();
    assert_eq!(placed.files().len(), 4);
    assert_eq!(store.collect().await, Ok(3));
    assert_eq!(placed.files(), [file(athanor_scope(), b"kept")]);
    assert!(!stray.parent().unwrap().exists());
    assert_eq!(unlimited(store).read(&kept).await.unwrap(), b"kept");
}

/// More than one page of rows and of files, half of which are held.
#[tokio::test]
async fn the_collector_goes_through_all_there_is_a_little_at_a_time() {
    let store = home(&testkit::clock()).await.store;
    let blobs = unlimited(&store);
    const MANY: i64 = 600;
    let mut kept = Vec::new();
    for number in 0..MANY {
        kept.push(
            keep(&blobs, &store, number, &number.to_le_bytes())
                .await
                .unwrap(),
        );
    }
    assert_eq!(store.collect().await, Ok(0));
    let half = mine(&store, |rows| {
        (0..MANY).step_by(2).try_for_each(|number| {
            // Said of some, and left to be found of others.
            if number % 4 == 0 {
                detach(rows, number)
            } else {
                rows.run(DROP, seq(number)).map(drop)
            }
        })
    });
    half.await.unwrap();
    assert_eq!(store.collect().await, Ok(300));
    for (number, blob) in kept.iter().enumerate() {
        assert_eq!(blobs.read(blob).await.is_ok(), number % 2 == 1, "{number}");
    }
}

/// More than the collector looks at in one go is let go of by one of two that
/// hold it. None of that is deleted, and it does not end there.
#[tokio::test]
async fn what_others_still_hold_keeps_the_collector_from_nothing() {
    const SHARED: i64 = 70;
    const ALONE: i64 = 70;
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    for number in 0..SHARED {
        let bytes = number.to_le_bytes();
        for holder in [number, 1_000 + number] {
            keep(&blobs, store, holder, &bytes).await.unwrap();
        }
    }
    for number in 0..ALONE {
        let bytes = (2_000 + number).to_le_bytes();
        keep(&blobs, store, 2_000 + number, &bytes).await.unwrap();
    }
    let all = mine(store, |rows| {
        let alone = 2_000..2_000 + ALONE;
        (0..SHARED).chain(alone).try_for_each(|it| detach(rows, it))
    });
    all.await.unwrap();
    assert_eq!(store.collect().await, Ok(ALONE as u64));
    assert_eq!(placed.files().len(), SHARED as usize);
    assert_eq!(store.collect().await, Ok(0));
}

#[tokio::test]
async fn a_purge_lets_go_of_a_scopes_blobs_and_of_no_others() {
    let placed = Placed::new().await;
    let store = &placed.store().clone();
    let blobs = unlimited(store);
    for number in 0..5 {
        keep(&blobs, store, number, &[number as u8]).await.unwrap();
    }
    let (person, payer) = members()[0];
    let charge = blobs.charge(payer, 1).await.unwrap();
    let staged = blobs.stage(thread_scope(), &charge, vec![1]).await.unwrap();
    let theirs = ours(store, person, move |rows| attach(rows, 1, staged, charge));
    let theirs = theirs.await.unwrap();
    let mut cap = placed.opening.cap;
    let mut rounds = 0;
    loop {
        let round = store.write(Lane::Control, move |tx| {
            let gone = PurgeCap::mint(&cap, tx, athanor_scope());
            let purge: PurgeTx<'_, '_> = tx.purge(&gone);
            Ok::<_, StoreError>((purge.rows::<NoteTables>(3)?, cap))
        });
        let (purged, back) = round.await.unwrap();
        (cap, rounds) = (back, rounds + 1);
        if purged == Purged::Done {
            break;
        }
    }
    // Five rows and five blobs, three at a time.
    assert_eq!(rounds, 4);
    assert_eq!(store.collect().await, Ok(5));
    let left = files_of(&placed.folder);
    assert_eq!(left, [file(thread_scope(), &[1])]);
    assert_eq!(blobs.read(&theirs).await.unwrap(), [1]);
}

#[tokio::test]
async fn bytes_the_disk_changed_are_not_given_out() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let kept = keep(&blobs, store, 1, b"as it was").await.unwrap();
    let on_disk = placed.folder.join("blobs").join(&placed.files()[0]);
    std::fs::write(&on_disk, b"as it is ").unwrap();
    let corrupt = (Class::Corrupt, Reason::new("store_corrupt"));
    assert_eq!(reason(blobs.read(&kept).await), corrupt);
    std::fs::remove_file(&on_disk).unwrap();
    assert_eq!(reason(blobs.read(&kept).await), corrupt);
}

#[tokio::test]
async fn bytes_the_disk_cannot_read_say_read_and_not_save() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let bytes = b"as it was";
    let kept = keep(&blobs, store, 1, bytes).await.unwrap();
    let on_disk = placed.folder.join("blobs").join(&placed.files()[0]);
    std::fs::remove_file(&on_disk).unwrap();
    std::fs::create_dir(&on_disk).unwrap();
    let unreadable = Refusal::new(
        Class::Unavailable,
        Reason::new("store_unavailable"),
        "This CYFR couldn't read that right now. Try again in a moment.",
    );
    assert_eq!(blobs.read(&kept).await.unwrap_err(), unreadable);
    assert_eq!(blobs.piece(&kept, 0).await.unwrap_err(), unreadable);
    let charge = blobs.charge(ids().0, bytes.len() as u64).await.unwrap();
    let unsaved = Refusal::new(
        Class::Unavailable,
        Reason::new("store_unavailable"),
        "This CYFR couldn't save that right now. Try again in a moment.",
    );
    assert_eq!(
        blobs
            .stage(athanor_scope(), &charge, bytes.to_vec())
            .await
            .err(),
        Some(unsaved)
    );
}

const CORRUPT: (Class, Reason) = (Class::Corrupt, Reason::new("store_corrupt"));
const PAST_THE_END: (Class, Reason) = (Class::InvalidArgument, Reason::new("blob_piece_unknown"));

/// Two whole pieces and 77 bytes, no piece like another.
fn three_pieces() -> Vec<u8> {
    let length = 2 * PIECE_BYTES + 77;
    (0..length)
        .map(|at| (at / PIECE_BYTES * 100 + at % 97) as u8)
        .collect()
}

#[tokio::test]
async fn the_pieces_of_a_blob_join_to_its_whole() {
    assert_eq!(PIECE_BYTES, 131_072);
    let placed = Placed::new().await;
    let in_memory = home(&testkit::clock()).await;
    let whole = three_pieces();
    for store in [placed.store(), &in_memory.store] {
        let blobs = unlimited(store);
        let kept = keep(&blobs, store, 1, &whole).await.unwrap();
        let mut joined = Vec::new();
        for (index, length) in [PIECE_BYTES, PIECE_BYTES, 77].into_iter().enumerate() {
            let piece = blobs.piece(&kept, index as u32).await.unwrap();
            assert_eq!(piece.len(), length);
            joined.extend(piece);
        }
        assert!(joined == whole);
        for past in [3, 4, u32::MAX] {
            assert_eq!(reason(blobs.piece(&kept, past).await), PAST_THE_END);
        }

        // One that ends where a piece does has no empty one after it, and an
        // empty one has none.
        let even = keep(&blobs, store, 2, &whole[..PIECE_BYTES]).await.unwrap();
        assert!(blobs.piece(&even, 0).await.unwrap() == whole[..PIECE_BYTES]);
        assert_eq!(reason(blobs.piece(&even, 1).await), PAST_THE_END);
        let empty = keep(&blobs, store, 3, b"").await.unwrap();
        assert_eq!(reason(blobs.piece(&empty, 0).await), PAST_THE_END);

        // Held by another too, it is read until both let go.
        let again = keep(&blobs, store, 4, &whole).await.unwrap();
        assert_eq!(again, kept);
        mine(store, |rows| detach(rows, 1)).await.unwrap();
        assert_eq!(blobs.piece(&kept, 2).await.unwrap().len(), 77);
        mine(store, |rows| detach(rows, 4)).await.unwrap();
        for index in [0, 3] {
            assert_eq!(reason(blobs.piece(&kept, index).await), MISSING);
        }
        let elsewhere = BlobRef {
            scope: thread_scope(),
            ..even
        };
        assert_eq!(reason(blobs.piece(&elsewhere, 0).await), MISSING);
    }
}

/// A home whose blobs were stored before any row listed their pieces: they
/// are none of them corrupt, and are read whole. Whoever holds the same bytes
/// again lists their pieces for everyone who does.
#[tokio::test]
async fn what_was_stored_before_pieces_is_read_in_them_once_it_is_held_again() {
    const UNLISTED: (Class, Reason) = (Class::InvalidArgument, Reason::new("blob_not_in_pieces"));
    let placed = Placed::new().await;
    let whole = three_pieces();
    let (kept, alone) = {
        let (store, blobs) = (placed.store(), unlimited(placed.store()));
        let kept = keep(&blobs, store, 1, &whole).await.unwrap();
        keep(&blobs, store, 2, &whole).await.unwrap();
        (kept, keep(&blobs, store, 3, b"alone").await.unwrap())
    };
    // As the migration leaves the rows it finds.
    let placed = placed.unlisted("").await;
    let store = placed.store();
    let blobs = unlimited(store);
    for blob in [&kept, &alone] {
        assert_eq!(reason(blobs.piece(blob, 0).await), UNLISTED);
    }
    assert!(blobs.read(&kept).await.unwrap() == whole);
    // Where it ends is known without a list.
    assert_eq!(reason(blobs.piece(&kept, 3).await), PAST_THE_END);

    // Staged, and held by nobody yet, it says nothing for those who do.
    let (staged, charge) = stage(&blobs, athanor_scope(), ids().0, &whole).await;
    assert_eq!(reason(blobs.piece(&kept, 0).await), UNLISTED);
    mine(store, move |rows| attach(rows, 4, staged, charge))
        .await
        .unwrap();
    let is_read = async || {
        for (index, piece) in whole.chunks(PIECE_BYTES).enumerate() {
            assert!(blobs.piece(&kept, index as u32).await.unwrap() == piece);
        }
    };
    is_read().await;
    // The holders that listed none have the list after it lets go.
    for holder in [4, 1] {
        mine(store, move |rows| detach(rows, holder)).await.unwrap();
        store.collect().await.unwrap();
        is_read().await;
    }
    // Whoever holds other bytes is given no list of these.
    assert_eq!(reason(blobs.piece(&alone, 0).await), UNLISTED);
}

/// Two hold the same bytes and one of them lists no piece of theirs, first
/// the one whose row comes first and then the other.
#[tokio::test]
async fn a_holder_that_lists_no_piece_hides_no_list_of_anothers() {
    let whole = three_pieces();
    for unlisted in ["note-1", "note-2"] {
        let placed = Placed::new().await;
        let kept = {
            let (store, blobs) = (placed.store(), unlimited(placed.store()));
            keep(&blobs, store, 1, &whole).await.unwrap();
            keep(&blobs, store, 2, &whole).await.unwrap()
        };
        let of = format!("WHERE held_by = '{unlisted}'");
        let placed = placed.unlisted(&of).await;
        let blobs = unlimited(placed.store());
        for (index, piece) in whole.chunks(PIECE_BYTES).enumerate() {
            let read = blobs.piece(&kept, index as u32).await;
            assert!(read.unwrap() == piece, "{unlisted} {index}");
        }
    }
}

/// Everything of the file but one piece is another, and there is far more of
/// it than any memory takes: reading or hashing the rest would show.
#[tokio::test]
async fn one_piece_is_read_and_held_to_its_hash_and_nothing_of_the_rest() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let whole = three_pieces();
    let kept = keep(&blobs, store, 1, &whole).await.unwrap();
    let on_disk = placed.folder.join("blobs").join(&placed.files()[0]);
    let second = PIECE_BYTES..2 * PIECE_BYTES;

    let mut changed = vec![0; whole.len()];
    changed[second.clone()].copy_from_slice(&whole[second.clone()]);
    std::fs::write(&on_disk, &changed).unwrap();
    let file = std::fs::File::options().write(true).open(&on_disk).unwrap();
    file.set_len(1 << 40).unwrap();
    assert!(blobs.piece(&kept, 1).await.unwrap() == whole[second.clone()]);
    for index in [0, 2] {
        assert_eq!(reason(blobs.piece(&kept, index).await), CORRUPT);
    }

    // One byte of a piece fails that piece and no other.
    for at in [0, PIECE_BYTES, 2 * PIECE_BYTES - 1, whole.len() - 1] {
        let mut changed = whole.clone();
        changed[at] ^= 1;
        std::fs::write(&on_disk, &changed).unwrap();
        for index in 0..3 {
            let read = blobs.piece(&kept, index as u32).await;
            if index == at / PIECE_BYTES {
                assert_eq!(reason(read), CORRUPT);
            } else {
                assert!(read.unwrap() == whole.chunks(PIECE_BYTES).nth(index).unwrap());
            }
        }
    }

    // A file cut short has the pieces before the cut.
    std::fs::write(&on_disk, &whole[..PIECE_BYTES + 1]).unwrap();
    assert!(blobs.piece(&kept, 0).await.is_ok());
    assert_eq!(reason(blobs.piece(&kept, 1).await), CORRUPT);
    assert_eq!(reason(blobs.piece(&kept, 2).await), CORRUPT);
    std::fs::remove_file(&on_disk).unwrap();
    assert_eq!(reason(blobs.piece(&kept, 0).await), CORRUPT);
}

/// An opening that lost the home neither stages, reads nor deletes.
#[tokio::test]
async fn an_opening_that_lost_the_home_is_no_longer_at_its_blobs() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let kept = keep(&blobs, store, 1, b"kept").await.unwrap();
    keep(&blobs, store, 2, b"gone").await.unwrap();
    mine(store, |rows| detach(rows, 2)).await.unwrap();
    let charge = blobs.charge(ids().0, 1).await.unwrap();
    placed.clock.pass_ms(15_000);
    let clock = &placed.clock;
    let next = testkit::opening_in(&placed.folder, None, DOMAINS, clock).unwrap();
    let lost = (Class::NotOwner, Reason::new("home_not_owned"));
    let staged = blobs.stage(athanor_scope(), &charge, vec![1]).await;
    assert_eq!(reason(staged), lost);
    assert_eq!(reason(blobs.read(&kept).await), lost);
    assert_eq!(store.collect().await, Err(StoreError::NotOwner));
    assert_eq!(placed.files().len(), 2);
    // The one that has it does.
    assert_eq!(next.store.collect().await, Ok(1));
    assert_eq!(unlimited(&next.store).read(&kept).await.unwrap(), b"kept");
}

/// Whoever lets go of what a row of theirs still refers to would find it gone.
#[tokio::test]
async fn what_a_row_still_refers_to_is_not_let_go_of() {
    let placed = Placed::new().await;
    let in_memory = home(&testkit::clock()).await;
    for store in [placed.store(), &in_memory.store] {
        let blobs = unlimited(store);
        let (staged, charge) = stage(&blobs, athanor_scope(), ids().0, b"a").await;
        // In the transaction that published it, and in a later one.
        let both = mine(store, move |rows| {
            attach(rows, 1, staged, charge)?;
            rows.release_blob(holder("note-1"))
        });
        assert_eq!(both.await, Err(StoreError::Internal));
        store.collect().await.unwrap();
        let kept = keep(&blobs, store, 1, b"a").await.unwrap();
        let later = mine(store, |rows| rows.release_blob(holder("note-1")));
        assert_eq!(later.await, Err(StoreError::Internal));
        assert_eq!(store.collect().await, Ok(0));
        assert_eq!(blobs.read(&kept).await.unwrap(), b"a");
        // Of a row that is there and refers to nothing any more, it may.
        let gone = mine(store, |rows| {
            unrefer(rows, 1)?;
            rows.release_blob(holder("note-1"))
        });
        assert_eq!(gone.await, Ok(()));
        assert_eq!(store.collect().await, Ok(1));
        assert_eq!(reason(blobs.read(&kept).await), MISSING);
    }
}

/// Both offered the same, and one offer is deleted without a word of its blob.
#[tokio::test]
async fn a_holder_that_is_gone_is_charged_no_more_whoever_holds_the_same() {
    const BYTES: &[u8] = b"the same photograph";
    let size = BYTES.len() as u64;
    for first in [0, 1] {
        let store = home(&testkit::clock()).await.store;
        let blobs = blobs(&store, CapacityCeiling::At(size));
        let mut kept = None;
        for (seq, (person, payer)) in (0..).zip(members()) {
            let (staged, charge) = stage(&blobs, thread_scope(), payer, BYTES).await;
            let offered = ours(&store, person, move |rows| {
                attach(rows, seq, staged, charge)
            });
            kept = Some(offered.await.unwrap());
        }
        let kept = kept.unwrap();
        for (who, deleted) in [(first, 0), (1 - first, 1)] {
            let (person, payer) = members()[who];
            assert_eq!(reason(blobs.charge(payer, 1).await), FULL);
            let gone = seq(i64::try_from(who).unwrap());
            let gone = ours(&store, person, move |rows| rows.run(DROP, gone));
            assert_eq!(gone.await, Ok(arca::Changed(1)));
            assert_eq!(store.collect().await, Ok(deleted));
            assert!(blobs.charge(payer, size).await.is_ok(), "{who} is charged");
            let left = blobs.read(&kept).await;
            assert_eq!(left.is_ok(), deleted == 0);
        }
    }
}

/// A row that comes to refer to it again holds nothing by that: nobody was
/// charged for it, and what its payer had back may be spent.
#[tokio::test]
async fn what_was_let_go_of_is_held_again_by_being_published_alone() {
    let store = home(&testkit::clock()).await.store;
    let blobs = blobs(&store, CapacityCeiling::At(4));
    let old = keep(&blobs, &store, 1, b"old ").await.unwrap();
    mine(&store, |rows| detach(rows, 1)).await.unwrap();
    let new = keep(&blobs, &store, 2, b"new ").await.unwrap();
    let again = mine(&store, move |rows| refer(rows, 1, old, "note-1"));
    again.await.unwrap();
    assert_eq!(reason(blobs.read(&old).await), MISSING);
    assert_eq!(store.collect().await, Ok(1));
    assert_eq!(reason(blobs.read(&old).await), MISSING);
    assert_eq!(blobs.read(&new).await.unwrap(), b"new ");
    assert_eq!(reason(blobs.charge(ids().0, 1).await), FULL);
    // Whoever has the room for it publishes it, before the collector comes
    // or after.
    for collects in [false, true] {
        mine(&store, |rows| detach(rows, 2)).await.unwrap();
        if collects {
            store.collect().await.unwrap();
        }
        let (staged, charge) = stage(&blobs, athanor_scope(), ids().0, b"old ").await;
        let held = mine(&store, move |rows| {
            unrefer(rows, 1)?;
            rows.publish_blob(staged, holder("note-2"), charge)?;
            refer(rows, 2, old, "note-2")
        });
        held.await.unwrap();
        store.collect().await.unwrap();
        assert_eq!(blobs.read(&old).await.unwrap(), b"old ");
        assert_eq!(reason(blobs.charge(ids().0, 1).await), FULL);
    }
}

/// As a collector leaves it that was killed between the file and its rows.
#[tokio::test]
async fn a_row_that_outlived_its_file_is_never_held_again() {
    let placed = Placed::new().await;
    let store = placed.store();
    let kept = keep(&unlimited(store), store, 1, b"kept").await.unwrap();
    mine(store, |rows| detach(rows, 1)).await.unwrap();
    let on_disk = placed.folder.join("blobs").join(&placed.files()[0]);
    std::fs::remove_file(on_disk).unwrap();
    let placed = placed.again().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let again = mine(store, move |rows| refer(rows, 1, kept, "note-1"));
    again.await.unwrap();
    assert_eq!(reason(blobs.read(&kept).await), MISSING);
    store.collect().await.unwrap();
    assert_eq!(reason(blobs.read(&kept).await), MISSING);
    // Published again it is there again, whatever was left of it.
    mine(store, |rows| rows.run(DROP, seq(1)).map(drop))
        .await
        .unwrap();
    keep(&blobs, store, 1, b"kept").await.unwrap();
    assert_eq!(blobs.read(&kept).await.unwrap(), b"kept");
}

/// Nobody can publish it any more, so nobody is charged for it either.
#[tokio::test]
async fn what_the_last_opening_staged_is_charged_to_nobody_in_the_next() {
    let placed = Placed::new().await;
    let blobs_then = blobs(placed.store(), CapacityCeiling::At(4));
    let left = stage(&blobs_then, athanor_scope(), ids().0, b"left").await;
    assert_eq!(reason(blobs_then.charge(ids().0, 1).await), FULL);
    // As one that is killed leaves it: nothing of it is let go of.
    std::mem::forget(left);
    drop(blobs_then);
    let placed = placed.again().await;
    let store = placed.store();
    // Before anyone collects, and its bytes go with that.
    let blobs = blobs(store, CapacityCeiling::At(4));
    drop(blobs.charge(ids().0, 4).await.unwrap());
    assert_eq!(placed.files().len(), 1);
    assert_eq!(store.collect().await, Ok(1));
    assert_eq!(placed.files(), [""; 0]);
}

/// What the home's row says is held on the disk, looked at from outside.
#[tokio::test]
async fn a_charge_nobody_used_is_not_held_on_the_disk() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let held = || {
        let file = rusqlite::Connection::open(placed.folder.join("home.db")).unwrap();
        let held = "SELECT held_bytes FROM storage_reserve";
        file.query_row(held, [], |row| row.get::<_, i64>(0))
            .unwrap()
    };
    let charge = blobs.charge(ids().0, 7).await.unwrap();
    assert_eq!(held(), 7);
    drop(charge);
    store.collect().await.unwrap();
    assert_eq!(held(), 0);
    // And by whoever charges next.
    drop(blobs.charge(ids().0, 7).await.unwrap());
    let next = blobs.charge(ids().0, 2).await.unwrap();
    assert_eq!(held(), 2);
    drop(next);
}

#[tokio::test]
async fn what_was_not_published_is_not_read() {
    let placed = Placed::new().await;
    let in_memory = home(&testkit::clock()).await;
    for store in [placed.store(), &in_memory.store] {
        let blobs = unlimited(store);
        let (staged, charge) = stage(&blobs, athanor_scope(), ids().0, b"early").await;
        let blob = staged.blob();
        assert_eq!(reason(blobs.read(&blob).await), MISSING);
        let undone = mine(store, move |rows| {
            attach(rows, 1, staged, charge)?;
            Err::<(), _>(StoreError::Unavailable)
        });
        assert!(undone.await.is_err());
        // Its bytes are there, before the collector comes and after.
        assert_eq!(reason(blobs.read(&blob).await), MISSING);
        assert_eq!(store.collect().await, Ok(1));
        assert_eq!(reason(blobs.read(&blob).await), MISSING);
    }
}

#[tokio::test]
async fn a_charge_is_good_in_its_opening_and_for_its_payers_own() {
    let placed = Placed::new().await;
    let uncharged = (Class::Internal, Reason::new("storage_not_charged"));
    let limited = |store: &Store| blobs(store, CapacityCeiling::At(4));
    let old = limited(placed.store()).charge(ids().0, 4).await.unwrap();
    let placed = placed.again().await;
    let store = placed.store();
    let blobs = limited(store);
    keep(&blobs, store, 1, b"full").await.unwrap();
    let past = blobs.stage(athanor_scope(), &old, b"more".to_vec()).await;
    assert_eq!(reason(past), uncharged);
    // Nor is it published with there.
    mine(store, |rows| detach(rows, 1)).await.unwrap();
    let (staged, _new) = stage(&blobs, athanor_scope(), ids().0, b"more").await;
    let past = mine(store, move |rows| attach(rows, 2, staged, old));
    assert_eq!(past.await, Err(StoreError::Internal));
    // Nobody else pays for what is in a person's own.
    let theirs = blobs.charge(other(), 1).await.unwrap();
    let wrong = blobs.stage(athanor_scope(), &theirs, vec![1]).await;
    assert_eq!(reason(wrong), uncharged);
    // Each does in a thread they sit in, and in their own.
    assert!(blobs.stage(thread_scope(), &theirs, vec![1]).await.is_ok());
    let theirs = blobs.charge(other(), 1).await.unwrap();
    let own = blobs.stage(ScopeId::Athanor(other()), &theirs, vec![1]);
    assert!(own.await.is_ok());
}

/// It is counted by the writer, whenever that comes to it.
#[tokio::test]
async fn a_charge_nobody_waits_for_is_given_back() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = blobs(store, CapacityCeiling::At(10));
    let (at_work, working) = tokio::sync::oneshot::channel();
    let (free, held) = std::sync::mpsc::channel::<()>();
    let stuck = store.write(Lane::Normal, move |_| {
        at_work.send(()).unwrap();
        let _ = held.recv();
        Ok::<_, StoreError>(())
    });
    let stuck = async { stuck.await.unwrap() };
    let asks = async {
        working.await.unwrap();
        let mut asked = Box::pin(blobs.charge(ids().0, 10));
        let waits =
            std::future::poll_fn(|cx| std::task::Poll::Ready(asked.as_mut().poll(cx).is_pending()));
        assert!(waits.await);
        drop(asked);
        drop(free);
    };
    tokio::join!(stuck, asks);
    // This is asked for after it, and done after it.
    let charge = blobs.charge(ids().0, 10).await.unwrap();
    assert_eq!(reason(blobs.charge(ids().0, 1).await), FULL);
    drop(charge);
    assert!(blobs.charge(ids().0, 10).await.is_ok());
}

/// The disk has room for one of the two, or for both and for nothing else.
#[tokio::test]
async fn a_move_has_the_disks_room_for_both_its_copies_or_does_not_begin() {
    use arca::testkit::MARK;
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let payer = ids().0;
    let no_room = (Class::Unavailable, Reason::new("storage_depleted"));
    placed.clock.leave_free(MARK + 4);
    assert_eq!(reason(blobs.charge(payer, 8).await), no_room);
    // Nothing is held for one that was refused.
    drop(blobs.charge(payer, 4).await.unwrap());
    placed.clock.leave_free(MARK + 8);
    let mut charge = blobs.charge(payer, 8).await.unwrap();
    assert_eq!(reason(blobs.charge(other(), 1).await), no_room);
    let second = charge.part(4).unwrap();
    let staged = blobs.stage(athanor_scope(), &charge, b"one ".to_vec());
    let staged = staged.await.unwrap();
    // Those are written, and are none of what is free any more.
    placed.clock.leave_free(MARK + 4);
    assert_eq!(reason(blobs.charge(other(), 1).await), no_room);
    let first = mine(store, move |rows| attach(rows, 1, staged, charge));
    first.await.unwrap();
    let staged = blobs.stage(athanor_scope(), &second, b"two ".to_vec());
    let staged = staged.await.unwrap();
    let both = mine(store, move |rows| attach(rows, 2, staged, second));
    assert!(both.await.is_ok());
}

/// The bytes of another holder are found changed as the same come again.
#[tokio::test]
async fn bytes_the_disk_changed_are_written_again_for_whoever_brings_them() {
    let placed = Placed::new().await;
    let store = placed.store();
    let blobs = unlimited(store);
    let first = keep(&blobs, store, 1, b"as it was").await.unwrap();
    let on_disk = placed.folder.join("blobs").join(&placed.files()[0]);
    std::fs::write(&on_disk, b"as it is ").unwrap();
    let second = keep(&blobs, store, 2, b"as it was").await.unwrap();
    for blob in [first, second] {
        assert_eq!(blobs.read(&blob).await.unwrap(), b"as it was");
    }
    assert_eq!(placed.files().len(), 1);
}

/// What the last opening staged is there still, and the clock shows the same.
#[tokio::test]
async fn the_same_bytes_are_staged_again_in_the_next_opening() {
    let placed = Placed::new().await;
    let before = placed.opening.store.activation();
    let blobs = unlimited(placed.store());
    let left = stage(&blobs, athanor_scope(), ids().0, b"twice").await;
    drop((left, blobs));
    let placed = placed.again().await;
    let store = placed.store();
    assert_ne!(store.activation(), before);
    let kept = keep(&unlimited(store), store, 1, b"twice").await.unwrap();
    assert_eq!(store.collect().await, Ok(0));
    assert_eq!(unlimited(store).read(&kept).await.unwrap(), b"twice");
}

/// What there is of each ask in the thread: its state, and what it holds.
fn asks(tx: &WriteTx<'_>) -> Vec<String> {
    let rows = tx.shared(&testkit::seated(tx, ids().1, ids().2));
    let asks: Vec<Body> = rows.many(ASKS, ()).unwrap();
    asks.into_iter().map(|ask| ask.0).collect()
}

/// A home where the first of the two members asked the other three things, one
/// after another, each with a picture of its own and each an hour longer.
async fn asking() -> (Opening, Clock) {
    let clock = testkit::clock();
    let opening = home(&clock).await;
    let blobs = unlimited(&opening.store);
    let [(asker, payer), (asked, _)] = members();
    for (at, ask) in (1..).zip(["one", "two", "three"]) {
        let (staged, charge) = stage(&blobs, thread_scope(), payer, ask.as_bytes()).await;
        let due = i64::try_from(clock.now().0).unwrap() + at * HOUR_MS;
        let asks = opening.store.write(Lane::Normal, move |tx| {
            let rows = tx.shared(&testkit::seated(tx, ids().1, asker));
            let blob = rows.publish_blob(staged, holder(ask), charge)?;
            let (blob, people) = (
                blob.digest.to_string(),
                [asker, asked].map(|it| it.to_string()),
            );
            let row = [
                ("ask", Value::Text(ask)),
                ("asker", Value::Text(&people[0])),
                ("asked", Value::Text(&people[1])),
                ("state", Value::Text("open")),
                ("begun_at", Value::Integer(at)),
                ("due_at", Value::Integer(due)),
                ("picture", Value::Text(&blob)),
                ("holder", Value::Text(ask)),
            ];
            rows.run(ASK, row).map(drop)
        });
        asks.await.unwrap();
    }
    (opening, clock)
}

const HOUR_MS: i64 = 60 * 60 * 1_000;

/// Leave to end something is given for what is found in that transaction: once
/// its time has come to whoever began it, and before that to either of its two
/// for what was there since before they left. It is for that one thing, whose
/// picture goes with it, and what is beside it keeps its own.
#[tokio::test]
async fn one_thing_is_ended_as_its_persons_and_nothing_beside_it() {
    let ([(asker, payer), (asked, _)], thread) = (members(), ids().1);
    let (Opening { store, cap, .. }, clock) = asking().await;
    clock.advance_ms(u64::try_from(HOUR_MS).unwrap());
    let done = store.write(Lane::Normal, move |tx| {
        let kept = |cap: &SecurityCap| tx.security(cap).read().stored(payer);
        let due = |at, thing| EndingCap::due(&cap, tx, CLOSE, at, thing).map(|it| it.is_some());
        let elsewhere = SharedThreadId::mint(1, [6; 10]);
        assert_eq!(due((thread, asker), "one"), Ok(true));
        for (at, thing) in [
            // Its time has not come, there is none, or it is not theirs to end.
            ((thread, asker), "two"),
            ((thread, asker), "none"),
            ((thread, asked), "one"),
            ((elsewhere, asker), "one"),
        ] {
            assert_eq!(due(at, thing), Ok(false), "{at:?} {thing}");
        }
        let left = |person, thing, before: u64| {
            let of = (thing, Revision(before));
            let cap = EndingCap::begun(&cap, tx, CLOSE, (thread, person), of);
            cap.map(|cap| cap.is_some())
        };
        let stranger = PersonId::mint(1, [9; 10]);
        for person in [asker, asked] {
            assert_eq!(left(person, "two", 3), Ok(true));
            // It was not there yet as they left.
            assert_eq!(left(person, "two", 2), Ok(false));
        }
        assert_eq!(left(stranger, "two", 3), Ok(false));

        let all = kept(&cap)?;
        let one = EndingCap::due(&cap, tx, CLOSE, (thread, asker), "one")?.unwrap();
        assert_eq!((one.thread(), one.person()), (thread, asker));
        tx.end(one)?;
        assert_eq!(asks(tx), ["one over", "three open three", "two open two"]);
        assert_eq!(kept(&cap)?, all - "one".len() as u64);
        // It is over, and is ended once.
        assert_eq!(due((thread, asker), "one"), Ok(false));
        let of = ("two", Revision(3));
        let two = EndingCap::begun(&cap, tx, CLOSE, (thread, asked), of)?.unwrap();
        tx.end(two)?;
        assert_eq!(asks(tx), ["one over", "three open three", "two over"]);
        assert_eq!(kept(&cap)?, "three".len() as u64);
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();
}

/// Whoever sits there ends what is theirs as they say, and once: never as what
/// it is already, and nothing that is of two others.
#[tokio::test]
async fn whoever_sits_there_ends_what_is_theirs_and_as_they_say() {
    let [(asker, _), (asked, _)] = members();
    let (Opening { store, .. }, _) = asking().await;
    let done = store.write(Lane::Normal, move |tx| {
        let ends = |person, thing, state| {
            let rows = tx.shared(&testkit::seated(tx, ids().1, person));
            rows.end(CLOSE, thing, state)
        };
        let beside = PersonId::mint(1, [9; 10]);
        assert_eq!(ends(beside, "one", "taken"), Ok(Changed(0)));
        assert_eq!(ends(asked, "one", "open"), Ok(Changed(0)));
        assert_eq!(asks(tx).len(), 3);
        assert_eq!(ends(asked, "one", "taken"), Ok(Changed(1)));
        assert_eq!(ends(asker, "one", "over"), Ok(Changed(0)));
        assert_eq!(asks(tx), ["one taken", "three open three", "two open two"]);
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();
}
