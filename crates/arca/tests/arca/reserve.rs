// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home still does once its disk is nearly full.

use std::sync::Arc;

use arca::testkit::{MARK, look_at_disk};
use arca::{OpenError, Quota, ReserveState, StorageCeiling};
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;

use super::*;

const DEPLETED: prima::Reason = prima::Reason::new("storage_depleted");

struct Unlimited;

impl Quota for Unlimited {
    fn ceiling(&self, _payer: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        Box::pin(async { Ok(CapacityCeiling::Unlimited.into()) })
    }
}

fn open(folder: &Folder, clock: &Clock) -> Result<Opening, OpenError> {
    testkit::opening_in(folder, None, DOMAINS, clock)
}

async fn write(store: &Store, lane: Lane, seq: i64) -> Result<(), StoreError> {
    let done = store.write(lane, move |tx| {
        add(&tx.athanor(&testkit::athanor(tx, ids().0)), seq, "a note")
    });
    done.await
}

#[tokio::test]
async fn a_home_keeps_room_until_the_disk_needs_it_and_makes_it_again() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = open(&folder, &clock).unwrap();
    let store = &opening.store;
    let kept = folder.join("reserve");
    let length = || kept.metadata().ok().map(|file| file.len());
    assert_eq!((store.reserve(), length()), (ReserveState::Ok, Some(MARK)));
    for (free, state, there) in [
        (MARK, ReserveState::Ok, true),
        (MARK - 1, ReserveState::Depleted, false),
        // What the file gave back is no room.
        (2 * MARK - 1, ReserveState::Depleted, false),
        (2 * MARK, ReserveState::Ok, true),
        (MARK, ReserveState::Ok, true),
    ] {
        clock.leave_free(free);
        look_at_disk(store);
        let found = (store.reserve(), length().is_some());
        assert_eq!(found, (state, there), "with {free} free");
    }
    // One that somebody deleted holds nothing, though there be room.
    std::fs::remove_file(&kept).unwrap();
    look_at_disk(store);
    assert_eq!(store.reserve(), ReserveState::Depleted);
    clock.leave_free(2 * MARK);
    look_at_disk(store);
    assert_eq!((store.reserve(), length()), (ReserveState::Ok, Some(MARK)));
}

const MIB: u64 = 1 << 20;

/// What is kept for taking authority away is there through the whole of a write that
/// gives room back, and not before it and after it alone: what it deletes is written
/// to the journal first. One that would take of that is stopped and undone, and one
/// part after another goes for as long as there is room.
#[tokio::test]
async fn what_gives_room_back_never_takes_what_is_kept_for_taking_authority_away() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_with_its_reserve(&folder.0, DOMAINS, &clock).unwrap();
    let opening = admitted(opening).await;
    let store = &opening.store;
    let body = "x".repeat(40 * 1024);
    for from in (0..600).step_by(100) {
        let body = body.clone();
        let wrote = store.write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&testkit::athanor(tx, ids().0));
            (from..from + 100).try_for_each(|seq| add(&rows, seq, &body))
        });
        wrote.await.unwrap();
    }
    // But for the reserve's own file, which it lets go of.
    let used = || -> u64 {
        let files = std::fs::read_dir(&folder.0).unwrap().map(Result::unwrap);
        let files = files.filter(|file| file.file_name() != "reserve");
        files.map(|file| file.metadata().unwrap().len()).sum()
    };
    let fills = |free: u64| {
        let holds = used() + free;
        clock.holds(&folder.0, holds);
        look_at_disk(store);
        assert_eq!(store.reserve(), ReserveState::Depleted);
        holds
    };
    let deletes = |from: i64, to: i64| {
        store.write(Lane::Room, move |tx| {
            let rows = tx.athanor(&testkit::athanor(tx, ids().0));
            (from..to).try_for_each(|seq| {
                let row = [("seq", Value::Integer(seq))];
                rows.run(DROP, row).map(drop)
            })
        })
    };
    let left = || store.read(|tx| notes(&tx.athanor(&testkit::athanor(tx, ids().0))));

    // All of it at once is more than there is room for beside what is kept.
    let holds = fills(49 * MIB);
    assert_eq!(deletes(0, 600).await, Err(StoreError::Depleted));
    assert!(holds - used() > 32 * MIB, "{} are free", holds - used());
    assert_eq!(left().await.unwrap().len(), 599);

    // In parts it goes as far as the room does, and never into what is kept.
    let holds = fills(56 * MIB);
    let mut gone = 0;
    for from in (0..600).step_by(50) {
        match deletes(from, from + 50).await {
            Ok(()) => gone += 50,
            Err(why) => assert_eq!(why, StoreError::Depleted),
        }
        assert!(holds - used() > 32 * MIB, "{} are free", holds - used());
    }
    assert!(gone > 0);
    write(store, Lane::Control, 1_000).await.unwrap();
}

/// The same in a home of a folder and in one of none.
#[tokio::test]
async fn a_depleted_home_takes_authority_away_and_takes_on_nothing() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let placed = admitted(open(&folder, &clock).unwrap()).await;
    let in_memory = home(&clock).await;
    for mut opening in [placed, in_memory] {
        clock.leave_free(2 * MARK);
        let store = opening.store.clone();
        let blobs = store.blobs(Arc::new(Unlimited));
        let charge = blobs.charge(ids().0, 1).await.unwrap();
        write(&store, Lane::Normal, 1).await.unwrap();
        let owed = store.write(Lane::Normal, move |tx| {
            let grant = testkit::athanor(tx, ids().0);
            tx.athanor(&grant).emit(changed("a", serde_json::json!({})))
        });
        owed.await.unwrap();

        clock.leave_free(MARK - 1);
        look_at_disk(&store);
        assert_eq!(
            write(&store, Lane::Normal, 2).await,
            Err(StoreError::Depleted)
        );
        let refused = |why: Refusal| why.reason;
        let staged = blobs.stage(athanor_scope(), &charge, vec![1]).await;
        assert_eq!(staged.err().map(refused), Some(DEPLETED));
        let charged = blobs.charge(ids().0, 1).await;
        assert_eq!(charged.err().map(refused), Some(DEPLETED));
        // What others are owed is owed until there is room, however often
        // it is asked for.
        for _ in 0..2 * arca::MAX_FAILURES {
            let heard = store.deliver(&Arc::new(Copier)).await;
            assert_eq!(heard, Err(StoreError::Depleted));
        }
        // What takes away, and the lease. What is written down of anything
        // else is no reason to use what is left.
        write(&store, Lane::Control, 3).await.unwrap();
        assert_eq!(
            write(&store, Lane::Audit, 4).await,
            Err(StoreError::Depleted)
        );
        opening.lease.renew().await.unwrap();
        assert_eq!(store.collect().await, Ok(0));
        // And all of it is read.
        let read = store.read(|tx| notes(&tx.athanor(&testkit::athanor(tx, ids().0))));
        assert!(read.await.unwrap().ends_with(&[3]));

        clock.leave_free(2 * MARK);
        look_at_disk(&store);
        write(&store, Lane::Normal, 5).await.unwrap();
        let heard = store.deliver(&Arc::new(Copier)).await;
        assert!(matches!(heard, Ok(arca::Delivery::Passed(_))), "{heard:?}");
        assert!(blobs.stage(athanor_scope(), &charge, vec![1]).await.is_ok());
        opening.lease.release().await.unwrap();
    }
}

#[tokio::test]
async fn a_restore_ends_on_a_disk_that_is_nearly_full() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let first = open(&folder, &clock).unwrap();
    first.lease.release().await.unwrap();
    let restore = prima::RestoreId::mint(1, [4; 10]);
    let declare = format!("UPDATE server_meta SET restore_marker = '{restore}'");
    testkit::by_hand(&folder, &declare);
    clock.leave_free(0);
    let opening = open(&folder, &clock).unwrap();
    // It let go of what the last one kept before it wrote anything.
    assert!(!folder.join("reserve").exists());
    assert_eq!(opening.store.reserve(), ReserveState::Depleted);
    let cap = opening.cap;
    let restored = opening.store.write(Lane::Control, move |tx| {
        tx.security(&cap).reduces()?;
        tx.security(&cap).restored(restore)
    });
    assert_eq!(restored.await, Ok(()));
    opening.lease.release().await.unwrap();
    clock.leave_free(2 * MARK);
    let next = open(&folder, &clock).unwrap();
    assert_eq!(next.standing, arca::FileStanding::Continued);
    assert_eq!(next.store.reserve(), ReserveState::Ok);
}

/// A home whose disk has less than two marks free opens, and does not take
/// the reserve it has for one it could make.
#[tokio::test]
async fn an_opening_finds_the_latch_from_the_disk_and_the_file() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    for (free, state) in [
        // There is none yet, and no room for one.
        (2 * MARK - 1, ReserveState::Depleted),
        (2 * MARK, ReserveState::Ok),
        // It is there, and holds its room.
        (MARK, ReserveState::Ok),
        (MARK - 1, ReserveState::Depleted),
        // It is not there any more.
        (MARK, ReserveState::Depleted),
    ] {
        clock.leave_free(free);
        let opening = open(&folder, &clock).unwrap();
        assert_eq!(opening.store.reserve(), state, "with {free} free");
        opening.lease.release().await.unwrap();
    }
    // Half of one is none, and neither is one the disk gave no room for.
    let short = |file: std::fs::File| file.set_len(MARK / 2).unwrap();
    let hollow = |file: std::fs::File| file.set_len(MARK).unwrap();
    for made in [&short as &dyn Fn(_), &hollow] {
        let file = folder.join("reserve");
        let _ = std::fs::remove_file(&file);
        written(&file, "");
        made(std::fs::File::options().write(true).open(&file).unwrap());
        clock.leave_free(MARK);
        let opening = open(&folder, &clock).unwrap();
        assert_eq!(opening.store.reserve(), ReserveState::Depleted);
        // One that has it is made in its place once there is room.
        clock.leave_free(2 * MARK);
        look_at_disk(&opening.store);
        assert_eq!(opening.store.reserve(), ReserveState::Ok);
        use std::os::unix::fs::MetadataExt as _;
        assert!(file.metadata().unwrap().blocks() * 512 >= MARK);
        opening.lease.release().await.unwrap();
    }
}

/// The file is whoever's the home is. One that lost it learns that by itself,
/// and until then neither takes the other's away nor puts one of its own.
#[tokio::test]
async fn an_opening_that_lost_the_home_is_not_at_the_others_reserve() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let stale = open(&folder, &clock).unwrap();
    clock.pass_ms(15_000);
    let next = open(&folder, &clock).unwrap();
    let kept = folder.join("reserve");
    let same = || {
        use std::os::unix::fs::MetadataExt as _;
        kept.metadata().ok().map(|file| (file.ino(), file.len()))
    };
    let before = same();
    assert!(before.is_some());
    clock.leave_free(0);
    look_at_disk(&stale.store);
    assert_eq!(same(), before);
    // The other has not looked, and has what it counts on.
    assert_eq!(next.store.reserve(), ReserveState::Ok);
    look_at_disk(&next.store);
    assert_eq!(
        (next.store.reserve(), same()),
        (ReserveState::Depleted, None)
    );
    // Nor does it make one where the other has let go of it.
    clock.leave_free(4 * MARK);
    look_at_disk(&stale.store);
    assert_eq!(
        (stale.store.reserve(), same()),
        (ReserveState::Depleted, None)
    );
    let left = std::fs::read_dir(&*folder).unwrap();
    let left = left.map(|file| file.unwrap().file_name().into_string().unwrap());
    assert!(!left.into_iter().any(|name| name.starts_with("reserve")));
    look_at_disk(&next.store);
    assert_eq!(next.store.reserve(), ReserveState::Ok);
}

/// What stops whatever a right had started goes on, with its place, and what
/// does anything else waits.
#[tokio::test]
async fn a_consumer_that_only_takes_authority_away_goes_on_when_depleted() {
    /// Deletes the note a record names.
    struct Stops;
    impl Consumer for Stops {
        type Domain = NoteTables;
        const SPEC: ConsumerSpec = ConsumerSpec {
            name: "note.stops",
            ..Copier::SPEC
        };
        const REDUCES_AUTHORITY: bool = true;

        fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
            let rows = testkit::athanor(tx, ids().0);
            let named = record
                .source_id()
                .parse()
                .map_err(|_| StoreError::Internal)?;
            let gone = tx.athanor(&rows).run(DROP, seq(named))?;
            if gone.0 == 0 {
                return Err(StoreError::Internal.into());
            }
            Ok(Reaction::Done)
        }
    }
    let domains = [
        PEOPLE,
        DomainSpec::of::<NoteTables>()
            .emitting(&[CHANGED])
            .consuming(&[Copier::SPEC, Stops::SPEC]),
    ];
    let (folder, clock) = (Folder::new(), testkit::clock());
    let placed = testkit::opening_in(&folder, None, &domains, &clock)
        .unwrap()
        .store;
    let in_memory = testkit::opening_with_domains(&clock, &domains).store;
    let (stops, copies) = (Arc::new(Stops), Arc::new(Copier));
    for store in [placed, in_memory] {
        clock.leave_free(2 * MARK);
        look_at_disk(&store);
        for seq in [1, 2] {
            write(&store, Lane::Normal, seq).await.unwrap();
            let owed = store.write(Lane::Normal, move |tx| {
                let grant = testkit::athanor(tx, ids().0);
                let record = changed(&seq.to_string(), serde_json::json!({}));
                tx.athanor(&grant).emit(record)
            });
            owed.await.unwrap();
        }
        clock.leave_free(MARK - 1);
        look_at_disk(&store);
        for passed in [1, 2] {
            assert_eq!(store.deliver(&copies).await, Err(StoreError::Depleted));
            let stopped = store.deliver(&stops).await;
            assert_eq!(stopped, Ok(arca::Delivery::Passed(prima::Seq(passed))));
        }
        // Its place is kept with what it did.
        assert_eq!(store.deliver(&stops).await, Ok(arca::Delivery::Idle));
        let left = store.read(|tx| notes(&tx.athanor(&testkit::athanor(tx, ids().0))));
        assert_eq!(left.await, Ok(vec![]));
        // One it fails at is tried as often, and given up on there as well.
        let owed = store.write(Lane::Control, |tx| {
            let grant = testkit::athanor(tx, ids().0);
            tx.athanor(&grant).emit(changed("9", serde_json::json!({})))
        });
        owed.await.unwrap();
        for _ in 1..arca::MAX_FAILURES {
            let failed = store.deliver(&stops).await;
            assert!(
                matches!(failed, Ok(arca::Delivery::Failed(..))),
                "{failed:?}"
            );
        }
        let parked = store.deliver(&stops).await;
        assert_eq!(parked, Ok(arca::Delivery::Parked(prima::Seq(3))));
        // The other hears of all of them once there is room.
        clock.leave_free(2 * MARK);
        look_at_disk(&store);
        for passed in [1, 2, 3] {
            let heard = store.deliver(&copies).await;
            assert_eq!(heard, Ok(arca::Delivery::Passed(prima::Seq(passed))));
        }
    }
}

/// The disk fills up while a transaction is at work.
#[tokio::test]
async fn a_write_that_ends_on_a_depleted_disk_is_not_kept() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let store = open(&folder, &clock).unwrap().store;
    for (lane, seq, kept) in [
        (Lane::Normal, 1, Err(StoreError::Depleted)),
        (Lane::Control, 2, Ok(())),
        (Lane::Audit, 3, Err(StoreError::Depleted)),
    ] {
        clock.leave_free(2 * MARK);
        look_at_disk(&store);
        assert_eq!(store.reserve(), ReserveState::Ok);
        let (at_work, working) = std::sync::mpsc::channel();
        let (free, held) = std::sync::mpsc::channel::<()>();
        let writes = store.clone();
        let write = tokio::spawn(async move {
            let write = writes.write(lane, move |tx| {
                add(&tx.athanor(&testkit::athanor(tx, ids().0)), seq, "a note")?;
                at_work.send(()).unwrap();
                let _ = held.recv();
                Ok::<_, StoreError>(())
            });
            write.await
        });
        let (looks, full) = (store.clone(), clock.clone());
        // The latch turns though the writer is busy, and the file goes after.
        let look = std::thread::spawn(move || {
            working.recv().unwrap();
            full.leave_free(MARK - 1);
            look_at_disk(&looks);
        });
        let trips = async {
            while store.reserve() == ReserveState::Ok {
                tokio::task::yield_now().await;
            }
        };
        soon(trips).await;
        drop(free);
        assert_eq!(write.await.unwrap(), kept, "{lane:?}");
        look.join().unwrap();
    }
    let read = store.read(|tx| notes(&tx.athanor(&testkit::athanor(tx, ids().0))));
    assert_eq!(read.await, Ok(vec![2]));
}
