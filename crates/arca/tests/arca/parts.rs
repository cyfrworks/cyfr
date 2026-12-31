// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A part of a transaction (`WriteTx::apart`): what a failed one leaves, which
//! is nothing, and what no part can save.

use std::cell::RefCell;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use arca::{Changed, Delivery, HolderId, RowQuota};
use prima::limits::CapacityCeiling;

use super::blobs::{
    PAID_NOTE, attach, blobs, detach, home_with_row_bytes, paid_note, stage, stored,
};
use super::*;

const FAILED: StoreError = StoreError::Unavailable;

/// Runs `f` as one transaction, on one athanor's rows and with all there is of it.
async fn does<T: Send + 'static>(
    store: &Store,
    f: impl for<'t, 'x> FnOnce(&'t WriteTx<'x>, &arca::AthanorTx<'t, 'x>) -> Result<T, StoreError>
    + Send
    + 'static,
) -> Result<T, StoreError> {
    let done = store.write(Lane::Normal, move |tx| {
        f(tx, &tx.athanor(&testkit::athanor(tx, ids().0)))
    });
    done.await
}

async fn left(store: &Store) -> Vec<i64> {
    let read = store.read(|tx| notes(&tx.athanor(&testkit::athanor(tx, ids().0))));
    read.await.unwrap()
}

/// What `work` comes to as a part that fails once all of it is done.
fn fails<T>(
    tx: &WriteTx<'_>,
    work: impl FnOnce() -> Result<T, StoreError>,
) -> Result<(), StoreError> {
    let failed = tx.apart(|| work().and(Err::<(), _>(FAILED)));
    assert_eq!(failed, Err(FAILED));
    Ok(())
}

// What a failed part leaves.

/// A part of a transaction that fails leaves nothing: no row, no record, and
/// nothing to tell or to do last. All that was done before it, and after,
/// commits. One inside another falls with that, and stands by itself where that
/// goes on.
#[tokio::test]
async fn a_part_that_fails_is_undone_alone() {
    let store = home(&testkit::clock()).await.store;
    let told = Arc::new(Mutex::new(Vec::new()));
    let tells = told.clone();
    let athanor = ids().0;
    let done = store.write(Lane::Normal, move |tx| {
        let grant = testkit::athanor(tx, athanor);
        let mine = tx.athanor(&grant);
        let does = |number: i64, name: &'static str| {
            add(&mine, number, "a")?;
            mine.emit(changed(name, serde_json::json!({})))?;
            let tells = tells.clone();
            tx.after_commit(move || tells.lock().unwrap().push(number));
            tx.before_commit(name, move |tx| {
                let mine = tx.athanor(&testkit::athanor(tx, athanor));
                add(&mine, number + 10, "last")
            });
            Ok::<_, StoreError>(())
        };
        does(1, "one")?;
        let failed = tx.apart(|| {
            does(2, "two")?;
            tx.apart(|| does(3, "three"))?;
            Err::<(), _>(StoreError::Internal)
        });
        assert_eq!(failed, Err(StoreError::Internal));
        assert_eq!(notes(&mine)?, [1]);
        tx.apart(|| {
            let inner = tx.apart(|| does(4, "four").and(Err::<(), _>(StoreError::Internal)));
            assert_eq!(inner, Err(StoreError::Internal));
            does(5, "five")
        })?;
        // A key that was given back is free.
        does(2, "two")
    });
    done.await.unwrap();
    let mut stays = left(&store).await;
    stays.sort_unstable();
    assert_eq!(stays, [1, 2, 5, 11, 12, 15]);
    assert_eq!(*told.lock().unwrap(), [1, 5, 2]);
    let mut owed = Vec::new();
    while let Delivery::Passed(seq) = store.deliver(&Arc::new(Copier)).await.unwrap() {
        owed.push(seq.0);
    }
    assert_eq!(owed.len(), 3);
}

#[tokio::test]
async fn a_failed_part_raises_no_signal() {
    const HEAD: Head = Head::new("note.first");
    const OTHER: Head = Head::new("note.other");
    let store = home(&testkit::clock()).await.store;
    let (heard, other) = (store.signal(HEAD), store.signal(OTHER));
    let records = store.signal(Head::of(CHANGED));
    does(&store, |tx, mine| {
        mine.signal(HEAD);
        fails(tx, || {
            mine.signal(HEAD);
            mine.signal(OTHER);
            tx.apart(|| {
                mine.signal(OTHER);
                Ok::<_, StoreError>(())
            })?;
            mine.emit(changed("one", serde_json::json!({})))
        })?;
        mine.signal(HEAD);
        Ok(())
    })
    .await
    .unwrap();
    assert_eq!(
        (*heard.borrow(), *other.borrow(), *records.borrow()),
        (2, 0, 0)
    );
}

/// What was published in it is nobody's, and is charged to nobody once it is
/// collected. What was let go of in it is held as before, bytes and all.
#[tokio::test]
async fn a_failed_part_neither_holds_nor_lets_go_of_a_blob() {
    let Opening { store, cap, .. } = home(&testkit::clock()).await;
    let (cap, payer) = (Arc::new(cap), ids().0);
    let blobs = blobs(&store, CapacityCeiling::At(100));
    let (staged, charge) = stage(&blobs, athanor_scope(), payer, b"kept").await;
    let kept = does(&store, move |_, mine| attach(mine, 1, staged, charge));
    let kept = kept.await.unwrap();
    let (staged, charge) = stage(&blobs, athanor_scope(), payer, b"undone").await;
    let (alone, its_charge) = stage(&blobs, athanor_scope(), payer, b"alone").await;
    let undone = staged.blob();
    does(&store, move |tx, mine| {
        fails(tx, || {
            attach(mine, 2, staged, charge)?;
            // No row refers to it, which no transaction may commit.
            mine.publish_blob(alone, HolderId("nobody".to_owned()), its_charge)?;
            detach(mine, 1)
        })?;
        add(mine, 3, "after")
    })
    .await
    .unwrap();
    assert_eq!(left(&store).await, [1, 3]);
    store.collect().await.unwrap();
    assert_eq!(blobs.read(&kept).await.unwrap(), b"kept");
    assert_eq!(
        blobs.read(&undone).await.unwrap_err().class,
        prima::Class::NotFound
    );
    assert_eq!(stored(&store, &cap, payer).await, 4);
    // All of the room is there again: nothing is promised for either.
    assert!(blobs.charge(payer, 96).await.is_ok());
}

/// A blob that was let go of before a part, and whose row a failed part gave
/// something else, is held to the row as it is.
#[tokio::test]
async fn what_was_claimed_before_a_failed_part_is_still_held_to_its_row() {
    let store = home(&testkit::clock()).await.store;
    let blobs = blobs(&store, CapacityCeiling::Unlimited);
    let (staged, charge) = stage(&blobs, athanor_scope(), ids().0, b"kept").await;
    does(&store, move |_, mine| attach(mine, 1, staged, charge))
        .await
        .unwrap();
    let refused = does(&store, |tx, mine| {
        mine.release_blob(HolderId("note-1".to_owned()))?;
        fails(tx, || mine.run(DROP, seq(1)))
    });
    assert_eq!(refused.await, Err(StoreError::Internal));
    assert_eq!(left(&store).await, [1]);
}

/// The authority mark is where it was, and what is taken away after it is
/// counted once, as if there had been no part.
#[tokio::test]
async fn a_failed_part_takes_no_authority() {
    let Opening { store, cap, .. } = home(&testkit::clock()).await;
    let cap = Arc::new(cap);
    let before = store.mark().await.unwrap().authority_rev;
    let counted = |first: bool, last: bool| {
        let cap = cap.clone();
        does(&store, move |tx, _| {
            let takes = || {
                tx.security(&cap)
                    .reduces()
                    .map(|mark| mark.map(|it| it.authority_rev))
            };
            let first = first.then(takes).transpose()?.flatten();
            let within = RefCell::new(None);
            fails(tx, || {
                *within.borrow_mut() = takes()?;
                Ok(())
            })?;
            let last = last.then(takes).transpose()?.flatten();
            Ok((first, within.into_inner(), last))
        })
    };
    let mark = async || store.mark().await.unwrap().authority_rev;
    assert_eq!(
        counted(false, false).await,
        Ok((None, Some(before + 1), None))
    );
    assert_eq!(mark().await, before);
    let after = Some(before + 1);
    assert_eq!(counted(false, true).await, Ok((None, after, after)));
    assert_eq!(mark().await, before + 1);
    // It is counted already, and stays so.
    let after = Some(before + 2);
    assert_eq!(counted(true, true).await, Ok((after, None, None)));
    assert_eq!(mark().await, before + 2);
}

/// Of what the index holds in memory until it is written, too.
#[tokio::test]
async fn nothing_of_a_failed_part_is_found_by_its_words() {
    let store = home(&testkit::clock()).await.store;
    let finds = |mine: &arca::AthanorTx<'_, '_>, word| -> Result<Vec<Num>, StoreError> {
        mine.many(FIND, [("words", Value::Text(word))])
    };
    does(&store, |_, mine| add(mine, 1, "oak")).await.unwrap();
    does(&store, move |tx, mine| {
        add(mine, 2, "elm")?;
        fails(tx, || {
            add(mine, 3, "ash")?;
            mine.run(
                EDIT,
                [("seq", Value::Integer(1)), ("body", Value::Text("ash"))],
            )?;
            assert_eq!(finds(mine, "ash")?.len(), 2);
            mine.run(DROP, seq(2))
        })?;
        assert_eq!(finds(mine, "ash")?, []);
        assert_eq!(
            (finds(mine, "oak")?, finds(mine, "elm")?),
            (vec![Num(1)], vec![Num(2)])
        );
        add(mine, 3, "yew")
    })
    .await
    .unwrap();
    does(&store, move |_, mine| {
        for (word, found) in [
            ("ash", vec![]),
            ("oak", vec![Num(1)]),
            ("elm", vec![Num(2)]),
        ] {
            assert_eq!(finds(mine, word)?, found);
        }
        assert_eq!(finds(mine, "yew")?, [Num(3)]);
        Ok(())
    })
    .await
    .unwrap();
}

/// The writer follows what somebody stores in a table of its own beside the
/// rows, which is undone with them: the next charge has just the room there is.
#[tokio::test]
async fn a_failed_part_leaves_the_sum_of_stored_bytes() {
    let Opening { store, cap, .. } = home_with_row_bytes().await;
    let (cap, payer) = (Arc::new(cap), ids().0);
    let blobs = blobs(&store, CapacityCeiling::At(10));
    for (first, last, comes_to) in [
        (Some(4), 6, Ok(())),
        (None, 10, Ok(())),
        (Some(4), 7, Err(StoreError::StorageQuota)),
    ] {
        let allowance = blobs.allowance(payer).await.unwrap();
        let done = does(&store, move |tx, mine| {
            let within = || RowQuota::Within(&allowance);
            if let Some(first) = first {
                mine.run_charged(PAID_NOTE, paid_note(1, 1, first), within())?;
            }
            fails(tx, || {
                mine.run_charged(PAID_NOTE, paid_note(2, 1, 5), within())
            })?;
            mine.run_charged(PAID_NOTE, paid_note(3, 1, last), within())
        });
        assert_eq!(done.await.map(drop), comes_to, "{first:?} {last}");
        let all = if comes_to.is_ok() { 10 } else { 0 };
        assert_eq!(stored(&store, &cap, payer).await, all);
        does(&store, |_, mine| {
            for note in 1..=3 {
                mine.run(super::blobs::DROP_NOTE, [("note", Value::Integer(note))])?;
            }
            Ok(())
        })
        .await
        .unwrap();
    }
}

/// One that is refused for the room there is stands or falls by itself too.
#[tokio::test]
async fn a_part_that_is_refused_for_its_bytes_is_undone_alone() {
    let Opening { store, cap, .. } = home_with_row_bytes().await;
    let (cap, payer) = (Arc::new(cap), ids().0);
    for (limit, is_passed_over) in [(10, false), (0, false), (20, true)] {
        let blobs = blobs(&store, CapacityCeiling::At(limit));
        let allowance = blobs.allowance(payer).await.unwrap();
        let limit_over = i64::try_from(limit).unwrap() + 1;
        let done = does(&store, move |tx, mine| {
            add(mine, limit.try_into().unwrap(), "before")?;
            let within = RowQuota::Within(&allowance);
            let refused = tx.apart(|| {
                let refused = mine.run_charged(PAID_NOTE, paid_note(1, 1, limit_over), within);
                // Whoever makes nothing of it is refused all the same.
                if is_passed_over {
                    Ok(())
                } else {
                    refused.map(drop)
                }
            });
            assert_eq!(refused, Err(StoreError::StorageQuota));
            Ok(())
        });
        assert_eq!(done.await, Ok(()), "with room for {limit}");
        assert_eq!(stored(&store, &cap, payer).await, 0);
    }
    assert_eq!(left(&store).await, [10, 20]);
}

/// Whoever asks before the commit whether anything was changed is told of what
/// will be kept.
#[tokio::test]
async fn a_failed_part_changed_nothing() {
    let Opening { store, cap, .. } = home(&testkit::clock()).await;
    let (cap, before) = (Arc::new(cap), store.mark().await.unwrap());
    let changed = does(&store, move |tx, mine| {
        // As Sanctum counts a call that only takes away.
        tx.before_commit("test.taken", move |tx| {
            if tx.has_changed() {
                tx.security(&cap).reduces()?;
            }
            Ok(())
        });
        fails(tx, || add(mine, 1, "undone"))?;
        Ok(tx.has_changed())
    });
    assert_eq!(changed.await, Ok(false));
    assert_eq!(store.mark().await.unwrap(), before);
    let changed = does(&store, |tx, mine| {
        add(mine, 1, "kept")?;
        fails(tx, || add(mine, 2, "undone"))?;
        Ok(tx.has_changed())
    });
    assert_eq!(changed.await, Ok(true));
}

/// A panic is counted at the statement of its domain that ran last, whether or
/// not a part began or ended since.
#[tokio::test]
async fn a_part_is_no_statement_that_a_panic_is_counted_at() {
    for within in [true, false] {
        let store = home(&testkit::clock()).await.store;
        let panics = |first: fn(&arca::AthanorTx<'_, '_>)| {
            does(&store, move |tx, mine| -> Result<(), StoreError> {
                first(mine);
                tx.apart(|| {
                    assert!(!within, "half way");
                    Ok::<_, StoreError>(())
                })?;
                panic!("after it");
            })
        };
        let count = |mine: &arca::AthanorTx<'_, '_>| drop(mine.one::<_, Num>(COUNT, ()));
        let list = |mine: &arca::AthanorTx<'_, '_>| drop(notes(mine));
        assert_eq!(panics(count).await, Err(StoreError::Internal));
        assert_eq!(panics(list).await, Err(StoreError::Internal));
        // Two accidents at two statements, and the opening goes on.
        let goes_on = does(&store, |_, mine| add(mine, 1, "a")).await;
        assert_eq!(goes_on, Ok(()), "within: {within}");
    }
}

// What no part can save.

mod ends {
    use super::{Domain, Migration, Table, TableScope};

    pub(super) enum Ends {}

    impl Domain for Ends {
        const PREFIX: &'static str = "ends_";
        const AFTER: &'static [&'static str] = &[];
        // SQLite ends the whole transaction of whoever writes a number twice,
        // as it does by itself where a write finds no room.
        const MIGRATIONS: &'static [Migration] = &[Migration {
            name: "0001_rows",
            sql: "CREATE TABLE ends_rows (n INTEGER NOT NULL, UNIQUE (n) ON CONFLICT ROLLBACK) STRICT",
        }];
        const TABLES: &'static [Table] = &[Table {
            name: "ends_rows",
            scope: TableScope::Home,
        }];
        const SEARCH: &'static [arca::SearchIndex] = &[];
    }

    arca::statements! { Ends;
        PUT = insert ends_rows (n);
        SPIN = update ends_rows
            set "n = (WITH RECURSIVE e (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM e) SELECT max(i) FROM e)"
            where "n = :n";
        LOOKS = query "WITH RECURSIVE e (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM e) SELECT count(*) AS n FROM e";
        ALL = query "SELECT r.n FROM ends_rows r ORDER BY r.n";
    }
}
use ends::{ALL, Ends, LOOKS, PUT, SPIN};

/// How the transaction ends within a part.
#[derive(Debug, Clone, Copy, PartialEq)]
enum How {
    /// By SQLite, at a statement that failed.
    Undone,
    /// For its time: at a write, at a read, and between two statements.
    Writes,
    Reads,
    Waits,
}

impl How {
    const ALL: [Self; 4] = [Self::Undone, Self::Writes, Self::Reads, Self::Waits];

    fn why(self) -> StoreError {
        match self {
            Self::Undone => StoreError::Constraint { statement: "PUT" },
            Self::Writes | Self::Reads | Self::Waits => StoreError::Timeout,
        }
    }

    fn ends(self, tx: &WriteTx<'_>) -> Result<(), StoreError> {
        let rows = tx.home::<Ends>();
        let one = [("n", Value::Integer(1))];
        match self {
            Self::Undone => rows.run(PUT, one).map(drop),
            Self::Writes => rows.run(SPIN, one).map(drop),
            Self::Reads => rows.many::<Num>(LOOKS, ()).map(drop),
            Self::Waits => {
                std::thread::sleep(Duration::from_millis(60));
                Ok(())
            }
        }
    }
}

fn put(tx: &WriteTx<'_>, n: i64) -> Result<Changed, StoreError> {
    tx.home::<Ends>().run(PUT, [("n", Value::Integer(n))])
}

fn ending() -> Store {
    testkit::opening_with_domains(&testkit::clock(), &[DomainSpec::of::<Ends>()]).store
}

/// Whoever says that all is well after a part in which the transaction ended is
/// told why it did, and nothing of it is kept, told or raised: not what was
/// done before the part, in it, or after it.
#[tokio::test]
async fn a_transaction_that_ended_in_a_part_comes_to_nothing() {
    const HEAD: Head = Head::new("ends.changed");
    for how in How::ALL {
        for says_well in [false, true] {
            let store = ending();
            let (heard, told) = (store.signal(HEAD), Arc::new(Mutex::new(0)));
            let tells = told.clone();
            let done = store.write_within(Lane::Normal, Duration::from_millis(50), move |tx| {
                put(tx, 1)?;
                tx.home::<Ends>().signal(HEAD);
                tx.after_commit(move || *tells.lock().unwrap() += 1);
                let part = tx.apart(|| {
                    let ended = how.ends(tx);
                    if says_well { Ok(()) } else { ended }
                });
                if how != How::Waits {
                    assert_eq!(part, Err(how.why()), "{how:?} {says_well}");
                    // Nothing more is done in it, by itself or as a part.
                    assert_eq!(put(tx, 2), Err(how.why()));
                    let mut begun = false;
                    let more = tx.apart(|| {
                        begun = true;
                        Ok::<_, StoreError>(())
                    });
                    assert_eq!((more, begun), (Err(how.why()), false));
                }
                Ok::<_, StoreError>(())
            });
            assert_eq!(done.await, Err(how.why()), "{how:?} {says_well}");
            assert_eq!((*heard.borrow(), *told.lock().unwrap()), (0, 0), "{how:?}");
            let kept = store.read(|tx| tx.home::<Ends>().many::<Num>(ALL, ()));
            assert_eq!(kept.await, Ok(vec![]), "{how:?}");
            // The writer goes on.
            let next = store.write(Lane::Normal, |tx| put(tx, 3));
            assert_eq!(next.await, Ok(Changed(1)), "{how:?}");
        }
    }
}

/// The same of one inside another, whatever the outer one makes of it.
#[tokio::test]
async fn a_transaction_that_ended_in_a_part_of_a_part_comes_to_nothing() {
    for how in [How::Undone, How::Writes, How::Reads] {
        let store = ending();
        let done = store.write_within(Lane::Normal, Duration::from_millis(50), move |tx| {
            put(tx, 1)?;
            let outer = tx.apart(|| {
                put(tx, 2)?;
                let inner = tx.apart(|| how.ends(tx));
                assert_eq!(inner, Err(how.why()), "{how:?}");
                // It goes on as if only that had failed.
                Ok::<_, StoreError>(())
            });
            assert_eq!(outer, Err(how.why()), "{how:?}");
            Ok::<_, StoreError>(())
        });
        assert_eq!(done.await, Err(how.why()), "{how:?}");
        let kept = store.read(|tx| tx.home::<Ends>().many::<Num>(ALL, ()));
        assert_eq!(kept.await, Ok(vec![]), "{how:?}");
    }
}

/// Whoever asked for the part is told that nothing was saved, and not what the
/// part made of it: it would go on as if all before the part still stood.
#[tokio::test]
async fn a_part_says_that_the_transaction_ended_whatever_its_work_says() {
    for how in [How::Undone, How::Writes, How::Reads] {
        let store = ending();
        let said = Arc::new(Mutex::new(None));
        let says = said.clone();
        let done = store.write_within(Lane::Normal, Duration::from_millis(50), move |tx| {
            put(tx, 1)?;
            // It has a word of its own for whatever goes wrong.
            let part = tx.apart(|| how.ends(tx).map_err(|_| StoreError::NotOwner));
            *says.lock().unwrap() = Some(part);
            Ok::<_, StoreError>(())
        });
        assert_eq!(done.await, Err(how.why()), "{how:?}");
        assert_eq!(*said.lock().unwrap(), Some(Err(how.why())), "{how:?}");
    }
}
