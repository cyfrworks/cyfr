// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home still does once its disk is nearly full.

use std::sync::Arc;

use arca::testkit::{MARK, look_at_disk};
use arca::{OpenError, Quota, ReserveState};
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;

use super::*;

const DEPLETED: prima::Reason = prima::Reason::new("storage_depleted");

struct Unlimited;

impl Quota for Unlimited {
    fn ceiling(&self, _payer: AthanorId) -> BoxFuture<'_, Result<CapacityCeiling, Refusal>> {
        Box::pin(async { Ok(CapacityCeiling::Unlimited) })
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
        // What takes away, what is written down of it, what others are owed
        // of it, and the lease.
        write(&store, Lane::Control, 3).await.unwrap();
        write(&store, Lane::Audit, 4).await.unwrap();
        let heard = store.deliver(&Arc::new(Copier)).await;
        assert!(matches!(heard, Ok(arca::Delivery::Passed(_))), "{heard:?}");
        opening.lease.renew().await.unwrap();
        assert_eq!(store.collect().await, Ok(0));
        // And all of it is read.
        let read = store.read(|tx| notes(&tx.athanor(&testkit::athanor(tx, ids().0))));
        assert!(read.await.unwrap().ends_with(&[3, 4]));

        clock.leave_free(2 * MARK);
        look_at_disk(&store);
        write(&store, Lane::Normal, 5).await.unwrap();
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
    let restored = opening
        .store
        .write(Lane::Control, move |tx| tx.security(&cap).restored(restore));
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
    // Half of one is none.
    std::fs::write(folder.join("reserve"), "short").unwrap();
    let opening = open(&folder, &clock).unwrap();
    assert_eq!(opening.store.reserve(), ReserveState::Depleted);
}
